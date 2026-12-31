//go:build livecheck

package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

// 仅在显式指定项目时复核已托管的授权节点。只读列表，不下发作业。
func TestProjectConnections(t *testing.T) {
	id := os.Getenv("SSHFOX_TEST_PROJECT")
	if id == "" {
		t.Skip("未指定测试项目")
	}
	dir := os.Getenv("SSHFOX_DATA_DIR")
	if dir == "" {
		dir = filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox")
	}
	app := NewApp(filepath.Join(dir, "hosts.json"))
	defer app.shutdown(context.Background())
	saved := map[string]bool{}
	for _, host := range app.AutoHosts() {
		saved[host] = true
	}
	checked := 0
	for _, h := range app.GetState().Hosts {
		if !saved[h.ID] || app.store.Authorize(id, h.ID, false) != nil {
			continue
		}
		checked++
		t.Run(h.Name, func(t *testing.T) {
			if _, err := app.ConnectSaved(h.ID); err != nil {
				t.Fatal(err)
			}
			if _, err := app.MeasureNode(id, h.ID); err != nil {
				t.Fatal(err)
			}
			if app.store.Authorize(id, h.ID, true) == nil {
				if _, err := app.RemoteJobs(id, h.ID); err != nil {
					t.Fatal(err)
				}
			} else if _, err := app.RemoteJobs(id, h.ID); err == nil {
				t.Fatal("仅监控节点越权")
			}
		})
	}
	if checked == 0 {
		t.Fatal("没有可验证的已授权节点")
	}
}
