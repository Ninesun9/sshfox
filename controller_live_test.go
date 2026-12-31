//go:build livecheck

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sshfoxwin/internal/transport"
	"strconv"
	"strings"
	"testing"
)

func TestControllerFleet(t *testing.T) {
	mode := os.Getenv("SSHFOX_FLEET")
	if mode == "" {
		t.Skip()
	}
	a := NewApp(filepath.Join(os.Getenv("LOCALAPPDATA"), "SSHFox", "hosts.json"))
	defer a.shutdown(context.Background())
	hosts := a.GetState().Hosts
	project := os.Getenv("SSHFOX_PROJECT")
	if len(hosts) != 6 || len(project) != 32 {
		t.Fatal("配置不符")
	}
	checkFleetIDs(t, hosts)
	for _, i := range []int{0, 1, 4, 5} {
		if a.store.Authorize(project, hosts[i].ID, true) != nil {
			t.Fatal("节点或授权变化", i)
		}
	}
	connect := func(i int) (context.Context, *transport.Client) {
		h := hosts[i]
		if _, e := a.ConnectSaved(h.ID); e != nil {
			t.Fatal(e)
		}
		ctx, c, e := a.jobNode(project, h.ID, true)
		if e != nil {
			t.Fatal(e)
		}
		return ctx, c
	}
	ctx, c := connect(1)
	if mode == "install" {
		var workers []map[string]any
		for _, i := range []int{0, 4, 5} {
			h := hosts[i]
			workers = append(workers, map[string]any{"Address": net.JoinHostPort(h.Address, strconv.Itoa(h.Port)), "Keys": h.TrustedKeys})
		}
		ms, e := a.profiles()
		if e != nil {
			t.Fatal(e)
		}
		for _, m := range ms {
			if m.Default && m.Model == "deepseek-flash" && strings.HasPrefix(m.Base, "https://") && m.Key != "" {
				cfg, _ := json.Marshal(map[string]any{"Model": m.Model, "Base": m.Base, "Key": m.Key, "Project": project, "Workers": workers})
				defer clear(cfg)
				b, e := os.ReadFile("build/sshfox-controller.linux")
				if e != nil {
					t.Fatal(e)
				}
				if e = c.PutController(ctx, b, cfg); e != nil {
					t.Fatal(e)
				}
				return
			}
		}
		t.Fatal("缺少已确认的模型")
	}
	info, e := c.ControllerState(ctx, mode == "rotate")
	head, pub, _ := strings.Cut(info, "ssh-ed25519 ")
	t.Log(head)
	if e != nil {
		t.Fatal(e)
	}
	if mode != "grant" && mode != "clear" {
		return
	}
	path := "build/controller-trial.pub"
	if mode == "grant" {
		if !strings.HasPrefix(head, "active\nenabled\n600 root\n") {
			t.Fatal("服务状态异常")
		}
		f, e := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
		if e != nil {
			t.Fatal(e)
		}
		fmt.Fprint(f, "ssh-ed25519 "+strings.TrimSpace(pub))
		f.Close()
	}
	b, e := os.ReadFile(path)
	if e != nil {
		t.Fatal(e)
	}
	for _, i := range []int{0, 4, 5} {
		cx, cl := connect(i)
		out, err := cl.TrialLease(cx, string(b), mode == "clear")
		t.Log(hosts[i].Name, out, err)
		if err != nil {
			t.Fail()
		}
	}
}
