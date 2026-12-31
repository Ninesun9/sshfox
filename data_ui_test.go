//go:build windows && desktoptest

package main

import (
	"context"
	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/runtime"
	"golang.org/x/sys/windows"
	"os"
	"path/filepath"
	goruntime "runtime"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
	"testing"
	"time"
)

func TestDataUI(t *testing.T) {
	if os.Getenv("SSHFOX_DATA_UI") != "1" {
		t.Skip()
	}
	goruntime.LockOSThread()
	defer goruntime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()
	a := NewApp(filepath.Join(t.TempDir(), "hosts.json"))
	r, h := testserver.Start(t), testserver.Start(t)
	r.LinkFixture(t, h)
	b, c := testserver.Start(t), testserver.Start(t)
	r.Host.Name = "中继"
	h.Host.Name = "家庭节点"
	b.Host.Name = "副本甲"
	c.Host.Name = "副本乙"
	opts := desktopOptions(a)
	opts.Title = "SSHFox · 数据副本验收"
	old := opts.OnStartup
	opts.OnStartup = func(ctx context.Context) {
		old(ctx)
		relay := attachFixture(t, a, r, "")
		src := attachFixture(t, a, h, relay.ID)
		x := attachFixture(t, a, b, "")
		y := attachFixture(t, a, c, "")
		p, e := a.SaveProject(store.Project{Company: "临时测试", Name: "数据验收", Grants: map[string]string{relay.ID: "shared", src.ID: "private", x.ID: "shared", y.ID: "shared"}})
		if e != nil {
			panic(e)
		}
		if e = a.dataSession(ctx, p.ID, src.ID, func(f *transport.Files) error {
			w, e := f.CreateExclusive("/sample.csv")
			if e != nil {
				return e
			}
			if _, e = w.Write([]byte("item,amount\nexample,123\n")); e != nil {
				return e
			}
			return w.Close()
		}); e != nil {
			panic(e)
		}
		if _, e = a.SaveDataset(p.ID, store.Dataset{Name: "测试行业周报", Source: src.ID, Path: "/sample.csv", Targets: []string{x.ID, y.ID}}); e != nil {
			panic(e)
		}
		go func() {
			select {
			case <-ctx.Done():
			case <-time.After(4 * time.Minute):
				runtime.Quit(ctx)
			}
		}()
	}
	if e := wails.Run(opts); e != nil {
		t.Fatal(e)
	}
	if len(a.Projects()[0].Data[0].Copies) != 2 {
		t.Fatal("未完成同步")
	}
}
