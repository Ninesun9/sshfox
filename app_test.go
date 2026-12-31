package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"

	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
)

func TestAppRequiresConfirmationAndRejectsChangedKey(t *testing.T) {
	s := testserver.Start(t)
	app := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	defer app.shutdown(context.Background())
	h, err := app.SaveHost(s.Host)
	if err != nil {
		t.Fatal(err)
	}
	result, err := app.ConnectHost(h.ID, transport.Auth{Password: "test-password"}, 100, 30)
	if err != nil || result.Status != "trust_required" || result.Fingerprint != s.Fingerprint {
		t.Fatalf("未发出真实指纹确认：%+v %v", result, err)
	}
	if s.AuthenticationAttempts() != 0 {
		t.Fatal("确认前已认证")
	}
	if err = app.ConfirmHostKey(result.Token); err != nil {
		t.Fatal(err)
	}
	if err = app.ConfirmHostKey(result.Token); err == nil {
		t.Fatal("重复使用了确认令牌")
	}
	result, err = app.ConnectHost(h.ID, transport.Auth{Password: "test-password"}, 100, 30)
	if err != nil || result.SessionID == "" {
		t.Fatal("确认后未能连接", err)
	}
	if err = app.StartTerminal(result.SessionID); err != nil {
		t.Fatal(err)
	}
	dir, err := app.ListDirectory(result.SessionID, "")
	if err != nil || dir.Path != "/" {
		t.Fatal("独立 SFTP 连接失败", dir, err)
	}
	app.CloseTerminal(result.SessionID)
	// 直接制造已保存指纹不符，验证应用拒绝连接且不给覆盖令牌。
	app.store.ResetTrust(h.ID)
	app.store.Trust(h, "ssh-ed25519", "SHA256:changed")
	result, err = app.ConnectHost(h.ID, transport.Auth{Password: "test-password"}, 100, 30)
	if err == nil || result.Status == "trust_required" {
		t.Fatal("密钥变化被当作首次连接", result, err)
	}
}
func TestUploadDownloadAndNoOverwrite(t *testing.T) {
	s := testserver.Start(t)
	client, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(k transport.HostKey) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	f, err := client.Files()
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	root := t.TempDir()
	local := filepath.Join(root, "source.txt")
	payload := bytes.Repeat([]byte("你好\x00file\n"), 50000)
	os.WriteFile(local, payload, 0600)
	progress := func(int64) {}
	if err = upload(context.Background(), f, local, "/file.txt", progress, nil); err != nil {
		t.Fatal("上传失败", err)
	}
	os.WriteFile(local, []byte("do not overwrite"), 0600)
	if err = upload(context.Background(), f, local, "/file.txt", progress, nil); err == nil {
		t.Fatal("覆盖了远端同名文件")
	}
	target := filepath.Join(root, "download.txt")
	if err = download(context.Background(), f, "/file.txt", target, progress); err != nil {
		t.Fatal("下载失败", err)
	}
	got, _ := os.ReadFile(target)
	if !bytes.Equal(got, payload) {
		t.Fatal("下载内容不一致")
	}
	files, _ := f.ReadDir("/")
	if len(files) != 1 {
		t.Fatal("残留了临时文件", len(files))
	}
}
func TestCancelledUploadCleansTemporaryFile(t *testing.T) {
	s := testserver.Start(t)
	client, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(transport.HostKey) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	f, err := client.Files()
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	local := filepath.Join(t.TempDir(), "source.txt")
	os.WriteFile(local, bytes.Repeat([]byte("x"), 1024*1024), 0600)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err = upload(ctx, f, local, "/cancelled.txt", func(int64) {}, nil); err == nil {
		t.Fatal("取消未报错")
	}
	files, _ := f.ReadDir("/")
	if len(files) != 0 {
		t.Fatal("取消后残留文件")
	}
}
func TestDownloadFailurePreservesExistingLocalFile(t *testing.T) {
	s := testserver.Start(t)
	client, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(transport.HostKey) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	f, err := client.Files()
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	w, _ := f.CreateExclusive("/file.txt")
	io.WriteString(w, "new")
	w.Close()
	local := filepath.Join(t.TempDir(), "existing.txt")
	os.WriteFile(local, []byte("old"), 0600)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err = download(ctx, f, "/file.txt", local, func(int64) {}); err == nil {
		t.Fatal("取消未报错")
	}
	b, _ := os.ReadFile(local)
	if string(b) != "old" {
		t.Fatal("下载失败损坏了原文件")
	}
}

func TestUploadCommitCannotOverwriteNewlyAppearedFile(t *testing.T) {
	s := testserver.Start(t)
	client, err := transport.Dial(context.Background(), s.Host, transport.Auth{Password: "test-password"}, func(transport.HostKey) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	f, err := client.Files()
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	local := filepath.Join(t.TempDir(), "source.txt")
	os.WriteFile(local, []byte("new"), 0600)
	err = upload(context.Background(), f, local, "/race.txt", func(int64) {
		w, e := f.CreateExclusive("/race.txt")
		if e != nil {
			t.Fatal(e)
		}
		io.WriteString(w, "keep")
		w.Close()
	}, nil)
	if err == nil {
		t.Fatal("提交时覆盖了新出现的文件")
	}
	r, _ := f.Open("/race.txt")
	b, _ := io.ReadAll(r)
	r.Close()
	if string(b) != "keep" {
		t.Fatal("原内容丢失")
	}
	files, _ := f.ReadDir("/")
	if len(files) != 1 {
		t.Fatal("失败后残留半成品")
	}
}
