//go:build livecheck

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAgentNodes(t *testing.T) {
	mode := os.Getenv("SSHFOX_AGENT_CHECK")
	if mode == "" {
		t.Skip()
	}
	app := NewApp(filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox", "hosts.json"))
	t.Cleanup(func() { app.shutdown(context.Background()) })
	if mode == "survey" {
		ms, e := app.Models()
		if e != nil {
			t.Fatal(e)
		}
		for _, m := range ms {
			t.Log("模型", m.Model, m.Default)
		}
		for _, p := range app.Projects() {
			t.Log("项目", p.ID[:6])
			for i, h := range app.GetState().Hosts {
				t.Log(i, p.Grants[h.ID])
			}
		}
	}
	hs := app.GetState().Hosts
	if len(hs) != 6 {
		t.Fatal("请确认测试节点")
	}
	for _, h := range hs {
		t.Run(h.Name, func(t *testing.T) {
			t.Parallel()
			for _, p := range app.store.Projects() {
				if app.store.Authorize(p.ID, h.ID, true) != nil {
					continue
				}
				if _, e := app.ConnectSaved(h.ID); e != nil {
					t.Fatal(e)
				}
				ctx, c, e := app.jobNode(p.ID, h.ID, true)
				if e != nil {
					t.Fatal(e)
				}
				if mode == "install" || mode == "uninstall" {
					data, e := os.ReadFile("build/sshfox-node-v1.linux")
					if e != nil || len(data) < 10000 {
						t.Fatal("缺少节点程序")
					}
					if e = c.InstallAgent(ctx, data, mode == "uninstall"); e != nil {
						t.Fatal(e)
					}
					return
				}
				if mode == "survey" {
					v, e := app.MeasureNode(p.ID, h.ID)
					if e != nil {
						t.Fatal(e)
					}
					r, e := c.Sample(ctx)
					if e != nil {
						t.Fatal(e)
					}
					t.Log(h.Name, v, r.Cores, r.Load, r.MemoryKiB/1024, r.DiskKiB/1024)
					return
				}
				info, e := c.AgentCheck(ctx)
				t.Log(p.ID[:6], strings.Fields(info), e)
				if e != nil {
					t.Fatal(e)
				}
				return
			}
			t.Fatal("无项目执行权限")
		})
	}
}
