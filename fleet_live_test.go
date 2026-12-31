//go:build livecheck

package main

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
	"strconv"
	"strings"
	"testing"
	"time"
)

// 只允许在显式指定的测试设备上运行，避免按显示名称误选主机。
func checkFleetIDs(t *testing.T, hosts []domain.Host) {
	t.Helper()
	ids := strings.Split(os.Getenv("SSHFOX_FLEET_IDS"), ",")
	if len(ids) != 6 || len(hosts) != len(ids) {
		t.Fatal("请按节点顺序设置 SSHFOX_FLEET_IDS")
	}
	for i, h := range hosts {
		if h.ID == "" || strings.TrimSpace(ids[i]) != h.ID {
			t.Fatal("测试节点不匹配", i)
		}
	}
}

func TestEnrollFleet(t *testing.T) {
	mode := os.Getenv("SSHFOX_ENROLL")
	if mode == "" {
		t.Skip()
	}
	a := NewApp(filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox", "hosts.json"))
	t.Cleanup(func() { a.shutdown(context.Background()) })
	hs := a.GetState().Hosts
	if len(hs) != 6 {
		t.Fatal("配置变化")
	}
	grants := map[string]map[string]string{}
	for _, p := range a.Projects() {
		grants[p.ID] = p.Grants
	}
	var nodes []map[string]any
	checkFleetIDs(t, hs)
	for i := range hs {
		h := hs[i]
		if len(h.TrustedKeys) == 0 {
			t.Fatal("节点变化", i)
		}
		nodes = append(nodes, map[string]any{"ID": h.ID, "Local": i == 1, "Address": net.JoinHostPort(h.Address, strconv.Itoa(h.Port)), "Keys": h.TrustedKeys})
	}
	hub := hs[1]
	if _, e := a.ConnectSaved(hub.ID); e != nil {
		t.Fatal(e)
	}
	ctx, c, e := a.jobNode(os.Getenv("SSHFOX_PROJECT"), hub.ID, true)
	if e != nil {
		t.Fatal(e)
	}
	if mode == "geo-proof" {
		project := os.Getenv("SSHFOX_REPORT_PROJECT")
		id, e := os.ReadFile("build/geo-" + project + ".id")
		if !fleetID.MatchString(project) || e != nil || !fleetID.Match(id) {
			t.Fatal("缺少报告编号")
		}
		if _, e = a.FleetRequest(project, "report", string(id), ""); e != nil {
			t.Fatal(e)
		}
		raw, e := c.ReadGEOEvidence(ctx, project, string(id))
		if e != nil || !json.Valid([]byte(raw)) {
			t.Fatal("数据读取失败", e)
		}
		if e = os.WriteFile("build/GitLab-GEO.json", []byte(raw), 0600); e != nil {
			t.Fatal(e)
		}
		t.Log("原始数据", len(raw))
		testID := domain.NewID()
		at := time.Now().Add(7 * 24 * time.Hour).Unix()
		body, _ := json.Marshal(map[string]any{"Goal": "GitLab GEO 周报（周期取消验收）", "At": at, "Weekly": true})
		if _, e = a.FleetRequest(project, "schedule", testID, string(body)); e != nil {
			t.Fatal(e)
		}
		status, e := a.FleetRequest(project, "status", "", "")
		_, cancel := a.FleetRequest(project, "cancel", testID, "")
		if cancel != nil {
			t.Fatal("取消失败", testID, cancel)
		}
		if e != nil || !strings.Contains(status, testID) || !strings.Contains(status, `"Weekly":true`) {
			t.Fatal("未找到周期任务")
		}
		time.Sleep(4 * time.Second)
		v, e := a.FleetRequest(project, "read", testID, "")
		if e != nil || !strings.Contains(v, "cancelled") {
			t.Fatal(v, e)
		}
		t.Log("每周任务已取消", testID)
		return
	}
	if mode == "update" {
		data, e := os.ReadFile("build/controller-v3.linux")
		if e != nil {
			t.Fatal(e)
		}
		if e = c.UpgradeFleet(ctx, data, nil); e != nil {
			t.Fatal(e)
		}
	}
	if mode == "upgrade" {
		data, e := os.ReadFile("build/controller-v3.linux")
		if e != nil {
			t.Fatal(e)
		}
		reg, _ := json.Marshal(map[string]any{"Nodes": nodes, "Grants": grants})
		if e = c.UpgradeFleet(ctx, data, reg); e != nil {
			t.Fatal(e)
		}
		if e = os.WriteFile(filepath.Join(filepath.Dir(a.loginDir), "controller.id"), []byte(hub.ID), 0600); e != nil {
			t.Fatal(e)
		}
	}
	if mode == "enroll" {
		for i, h := range hs {
			if i == 1 {
				continue
			}
			t.Run(h.Name, func(t *testing.T) {
				t.Parallel()
				pub, e := c.FleetPublic(ctx, h.ID)
				if e != nil {
					t.Fatal(e)
				}
				for id := range grants {
					if a.store.Authorize(id, h.ID, true) != nil {
						continue
					}
					if _, e = a.ConnectSaved(h.ID); e != nil {
						t.Fatal(e)
					}
					sub, worker, e := a.jobNode(id, h.ID, true)
					if e != nil {
						t.Fatal(e)
					}
					out, e := worker.Enroll(sub, strings.TrimSpace(pub))
					if e != nil {
						t.Fatal(e)
					}
					t.Log(out)
					return
				}
				t.Fatal("没有授权")
			})
		}
		return
	}
	for id, g := range grants {
		out, e := c.Fleet(ctx, transport.FleetQuery{Project: id, Mode: "status", Scope: g})
		if e != nil {
			t.Fatal(e)
		}
		var res struct {
			Nodes map[string]struct {
				At     int64
				Online bool
				Cores  int
				Memory int64
			}
		}
		if json.Unmarshal([]byte(out), &res) != nil {
			t.Fatal("无效响应")
		}
		for _, h := range hs {
			if b, ok := res.Nodes[h.ID]; ok {
				t.Log(id[:6], h.Name, b)
			}
		}
	}
}
