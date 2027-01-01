//go:build windows && desktoptest

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"testing"
	"time"

	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
)

// 独立桌面验收进程：复用正式界面和 App，不进入生产构建，也不读取用户配置。
func TestDesktopSmoke(t *testing.T) {
	if os.Getenv("SSHFOX_DESKTOP_TEST") != "1" {
		t.Skip("只由 scripts/check-desktop.ps1 显式启动")
	}
	// Go 测试运行在新 goroutine，需为这个线程单独初始化 COM。
	goruntime.LockOSThread()
	defer goruntime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()
	server := testserver.Start(t)
	app := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	fixture := filepath.Join("build", "desktop-smoke")
	if err := os.MkdirAll(fixture, 0700); err != nil {
		t.Fatal(err)
	}
	fixture, _ = filepath.Abs(fixture)
	source := filepath.Join(fixture, "界面上传检查.bin")
	target := filepath.Join(fixture, "自动下载检查.bin")
	payload := bytes.Repeat([]byte("SSHFox 本机 SFTP 验收\x00\xff\n"), 16384)
	if err := os.WriteFile(source, payload, 0600); err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	opts := desktopOptions(app)
	opts.Title = "SSHFox · 本机验收"
	autoClose := os.Getenv("SSHFOX_DESKTOP_AUTOCLOSE") == "1"
	opts.StartHidden = autoClose
	opts.OnDomReady = func(ctx context.Context) {
		uiReady := make(chan string, 1)
		if autoClose {
			runtime.EventsOnce(ctx, "smoke:ready", func(args ...interface{}) { uiReady <- fmt.Sprint(args[0]) })
			runtime.WindowExecJS(ctx, `(async()=>{
				try{
					const app=window.go.main.App;
					const snap=await app.NodeChanges(0);
					if(snap.version!==0 || await app.FleetKind('计算整数和')!=='sum'||!document.getElementById('fleet-mode'))throw Error('前端或接口未就绪');
					window.runtime.EventsEmit('smoke:ready','ok');
				}catch(e){window.runtime.EventsEmit('smoke:ready',String(e))}
			})()`)
		}
		go func() {
			fail := func(err error) {
				select {
				case result <- err:
				default:
				}
				runtime.Quit(ctx)
			}
			if autoClose {
				select {
				case message := <-uiReady:
					if message != "ok" {
						fail(fmt.Errorf("前端验收失败 %s", message))
						return
					}
				case <-time.After(20 * time.Second):
					fail(fmt.Errorf("前端未就绪"))
					return
				}
			}
			host := server.Host
			host.Name = "本机 SSH / SFTP 验收"
			h, err := app.SaveHost(host)
			if err != nil {
				fail(err)
				return
			}
			auth := transport.Auth{Password: "test-password"}
			r, err := app.ConnectHost(h.ID, auth, 100, 30)
			if err != nil || r.Fingerprint != server.Fingerprint {
				fail(fmt.Errorf("指纹校验失败：%v", err))
				return
			}
			if err = app.ConfirmHostKey(r.Token); err != nil {
				fail(err)
				return
			}
			r, err = app.ConnectHost(h.ID, auth, 100, 30)
			if err != nil {
				fail(err)
				return
			}
			files, err := app.fileService(r.SessionID)
			if err != nil {
				fail(err)
				return
			}
			if err = files.Mkdir("/示例目录"); err != nil {
				fail(err)
				return
			}
			writer, err := files.CreateExclusive("/欢迎.txt")
			if err != nil {
				fail(err)
				return
			}
			writer.Write([]byte("你好，Windows！\n这里是本机临时 SFTP 服务。\n"))
			writer.Close()
			writer, err = files.CreateExclusive("/示例目录/子目录说明.txt")
			if err != nil {
				fail(err)
				return
			}
			writer.Write([]byte("目录导航检查\n"))
			writer.Close()
			// 让正式页面通过 GetState 恢复会话，并自行调用 StartTerminal。
			app.emit("sessions:changed", nil)
			if err = app.TerminalInput(r.SessionID, base64.StdEncoding.EncodeToString([]byte("双向回显检查：你好 Windows！\r\n"))); err != nil {
				fail(err)
				return
			}
			job, err := app.startTransfer(r.SessionID, "upload", "自动上传.bin", int64(len(payload)), func(ctx context.Context, f *transport.Files, progress func(int64), cleanup func(string)) error {
				return upload(ctx, f, source, "/自动上传.bin", progress, cleanup)
			})
			if err != nil {
				fail(err)
				return
			}
			info, err := awaitTransfer(app, job)
			if err != nil {
				fail(err)
				return
			}
			if info.Status != "completed" {
				fail(fmt.Errorf("上传失败：%+v", info))
				return
			}
			job, err = app.startTransfer(r.SessionID, "download", "自动下载检查.bin", int64(len(payload)), func(ctx context.Context, f *transport.Files, progress func(int64), _ func(string)) error {
				return download(ctx, f, "/自动上传.bin", target, progress)
			})
			if err != nil {
				fail(err)
				return
			}
			info, err = awaitTransfer(app, job)
			if err != nil {
				fail(err)
				return
			}
			if info.Status != "completed" {
				fail(fmt.Errorf("下载失败：%+v", info))
				return
			}
			got, err := os.ReadFile(target)
			if err != nil || !bytes.Equal(got, payload) {
				fail(fmt.Errorf("往返内容不一致：%v", err))
				return
			}
			if err = app.TerminalInput(r.SessionID, base64.StdEncoding.EncodeToString([]byte("SFTP 自动上传 / 下载校验通过。\r\n"))); err != nil {
				fail(err)
				return
			}
			t.Logf("DESKTOP_AUTOCHECK PASS: %d bytes, SHA256 %x; fixture=%s", len(got), sha256.Sum256(got), fixture)
			result <- nil
			if autoClose {
				runtime.Quit(ctx)
			}
		}()
		go func() {
			select {
			case <-ctx.Done():
			case <-time.After(10 * time.Minute):
				runtime.Quit(ctx)
			}
		}()
	}
	if err := wails.Run(opts); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-result:
		if err != nil {
			t.Fatal(err)
		}
	default:
		t.Fatal("窗口在自动协议检查完成前关闭")
	}
}
