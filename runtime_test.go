package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
)

func connectedApp(t *testing.T) (*App, *testserver.Server, string) {
	t.Helper()
	server := testserver.Start(t)
	app := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	t.Cleanup(func() { app.shutdown(context.Background()) })
	return app, server, attachTestNode(t, app, server)
}
func attachTestNode(t *testing.T, app *App, server *testserver.Server) string {
	t.Helper()
	h, err := app.SaveHost(server.Host)
	if err != nil {
		t.Fatal(err)
	}
	r, err := app.ConnectHost(h.ID, transport.Auth{Password: "test-password"}, 100, 30)
	if err != nil || r.Fingerprint != server.Fingerprint {
		t.Fatal("首次握手失败", err)
	}
	if err = app.ConfirmHostKey(r.Token); err != nil {
		t.Fatal(err)
	}
	r, err = app.ConnectHost(h.ID, transport.Auth{Password: "test-password"}, 100, 30)
	if err != nil {
		t.Fatal(err)
	}
	return r.SessionID
}

func TestRejectedShellRemovesSessionAndEmitsClosed(t *testing.T) {
	app, server, id := connectedApp(t)
	server.RejectNextShell()
	events := make(chan string, 4)
	app.event = func(name string, _ any) {
		if name == "terminal:closed" {
			events <- name
		}
	}
	if err := app.StartTerminal(id); err == nil {
		t.Fatal("服务器拒绝 Shell 却成功启动")
	}
	if len(app.GetState().Sessions) != 0 {
		t.Fatal("失败的终端仍显示已连接")
	}
	select {
	case <-events:
	case <-time.After(time.Second):
		t.Fatal("界面未收到断开通知")
	}
	app.CloseTerminal(id)
	select {
	case <-events:
		t.Fatal("重复发送断开事件")
	default:
	}
}

func TestRenamePreservesTerminalAndRestorableState(t *testing.T) {
	app, _, id := connectedApp(t)
	if err := app.StartTerminal(id); err != nil {
		t.Fatal(err)
	}
	before := app.GetState()
	if len(before.Sessions) != 1 || !before.Sessions[0].Started {
		t.Fatal("不能恢复会话状态")
	}
	h := before.Hosts[0]
	h.Name = "新的显示名称"
	if _, err := app.SaveHost(h); err != nil {
		t.Fatal(err)
	}
	if len(app.GetState().Sessions) != 1 {
		t.Fatal("改显示名称断开了终端")
	}
	if err := app.TerminalInput(id, base64.StdEncoding.EncodeToString([]byte("rename-keeps-session\n"))); err != nil {
		t.Fatal(err)
	}
	h.Port++
	if _, err := app.SaveHost(h); err != nil {
		t.Fatal(err)
	}
	if len(app.GetState().Sessions) != 0 {
		t.Fatal("改端口后旧连接未释放")
	}
}

func TestSFTPRefreshReconnectsWithoutDroppingTerminal(t *testing.T) {
	app, server, id := connectedApp(t)
	if err := app.StartTerminal(id); err != nil {
		t.Fatal(err)
	}
	if _, err := app.ListDirectory(id, ""); err != nil {
		t.Fatal(err)
	}
	c, _ := app.session(id)
	old := c.fileClient
	server.DisconnectFiles()
	deadline := time.NewTimer(2 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	for old.Alive() {
		select {
		case <-deadline.C:
			t.Fatal("未检测到 SFTP 断连")
		case <-tick.C:
		}
	}
	if _, err := app.ListDirectory(id, "/"); err != nil {
		t.Fatal("刷新未重建 SFTP", err)
	}
	if c.fileClient == old {
		t.Fatal("仍复用旧文件连接")
	}
	if err := app.TerminalInput(id, base64.StdEncoding.EncodeToString([]byte("sftp-reconnected\n"))); err != nil {
		t.Fatal("文件重连影响了终端", err)
	}
}

func TestClosingTerminalCancelsPendingSFTPHandshake(t *testing.T) {
	app, server, id := connectedApp(t)
	server.StallNextFiles()
	listed := make(chan error, 1)
	go func() { _, err := app.ListDirectory(id, ""); listed <- err }()
	select {
	case <-server.FileRequests:
	case <-time.After(2 * time.Second):
		t.Fatal("未开始 SFTP 握手")
	}
	closed := make(chan struct{})
	go func() { app.CloseTerminal(id); close(closed) }()
	select {
	case <-closed:
	case <-time.After(2 * time.Second):
		t.Fatal("关闭终端卡在未完成的 SFTP 握手")
	}
	select {
	case err := <-listed:
		if err == nil {
			t.Fatal("被取消的握手仍成功")
		}
	case <-time.After(time.Second):
		t.Fatal("SFTP 请求未结束")
	}
}

func waitTransfer(t *testing.T, app *App, id string) TransferInfo {
	t.Helper()
	info, err := awaitTransfer(app, id)
	if err != nil {
		t.Fatal(err)
	}
	return info
}

func awaitTransfer(app *App, id string) (TransferInfo, error) {
	deadline := time.NewTimer(15 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	for {
		app.mu.Lock()
		info := app.transfers[id].TransferInfo
		app.mu.Unlock()
		if info.Status != "running" {
			return info, nil
		}
		select {
		case <-deadline.C:
			return info, errors.New("传输没有结束")
		case <-tick.C:
		}
	}
}

func TestCancelLiveUploadCleansPartialAndKeepsTerminal(t *testing.T) {
	app, _, id := connectedApp(t)
	if err := app.StartTerminal(id); err != nil {
		t.Fatal(err)
	}
	local := filepath.Join(t.TempDir(), "upload.bin")
	if err := os.WriteFile(local, bytes.Repeat([]byte("test-payload"), 256*1024), 0600); err != nil {
		t.Fatal(err)
	}
	progress := make(chan struct{}, 1)
	resume := make(chan struct{})
	job, err := app.startTransfer(id, "upload", "upload.bin", 0, func(ctx context.Context, f *transport.Files, _ func(int64), cleanup func(string)) error {
		return upload(ctx, f, local, "/cancelled.bin", func(int64) {
			select {
			case progress <- struct{}{}:
				<-resume
			default:
			}
		}, cleanup)
	})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-progress:
	case <-time.After(5 * time.Second):
		t.Fatal("上传未推进")
	}
	app.CancelTransfer(job)
	close(resume)
	if got := waitTransfer(t, app, job); got.Status != "cancelled" {
		t.Fatal("取消状态错误", got)
	}
	dir, err := app.ListDirectory(id, "/")
	if err != nil || len(dir.Entries) != 0 {
		t.Fatal("取消后仍有半成品", dir, err)
	}
	if err = app.TerminalInput(id, base64.StdEncoding.EncodeToString([]byte("after-cancel\n"))); err != nil {
		t.Fatal("取消传输影响终端", err)
	}
}

func TestLargeSFTPRoundTrip(t *testing.T) {
	if testing.Short() {
		t.Skip("跳过大文件验证")
	}
	app, _, id := connectedApp(t)
	files, err := app.fileService(id)
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	source := filepath.Join(root, "large.bin")
	target := filepath.Join(root, "roundtrip.bin")
	f, err := os.Create(source)
	if err != nil {
		t.Fatal(err)
	}
	block := bytes.Repeat([]byte("中文\x00\xff0123456789"), 65536)
	want := sha256.New()
	var total int64
	for total < 100*1024*1024 {
		if _, err = f.Write(block); err != nil {
			t.Fatal(err)
		}
		want.Write(block)
		total += int64(len(block))
	}
	f.Close()
	if err = upload(context.Background(), files, source, "/large.bin", func(int64) {}, nil); err != nil {
		t.Fatal(err)
	}
	if err = download(context.Background(), files, "/large.bin", target, func(int64) {}); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(got)
	if int64(len(got)) != total || !bytes.Equal(sum[:], want.Sum(nil)) {
		t.Fatal("大文件往返大小或 SHA256 不一致")
	}
	t.Logf("SFTP round-trip: %d bytes, SHA256 %x", total, sum)
}

func TestResourcesOnSession(t *testing.T) {
	a, _, id := connectedApp(t)
	if err := a.StartTerminal(id); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		r, err := a.SampleResources(id)
		if err != nil || r.Cores != 8 || r.Load != 1.25 || r.MemoryKiB != 4194304 || r.DiskKiB != 10485760 || len(r.GPUs) != 1 || r.GPUs[0].Usage != 65 {
			t.Fatal(r, err)
		}
	}
	a.CloseTerminal(id)
	if _, err := a.SampleResources(id); err == nil {
		t.Fatal("断开后仍能采集")
	}
}

func TestConcurrentNodeSamples(t *testing.T) {
	a, _, one := connectedApp(t)
	two := attachTestNode(t, a, testserver.Start(t))
	results := make(chan error, 2)
	for _, id := range []string{one, two} {
		if err := a.StartTerminal(id); err != nil {
			t.Fatal(err)
		}
		go func() { _, err := a.SampleResources(id); results <- err }()
	}
	for range 2 {
		if err := <-results; err != nil {
			t.Fatal(err)
		}
	}
	a.CloseTerminal(one)
	if _, err := a.SampleResources(two); err != nil {
		t.Fatal(err)
	}
}
