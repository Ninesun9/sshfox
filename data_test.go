package main

import (
	"context"
	"os"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
	"strings"
	"testing"
)

func attachFixture(t *testing.T, a *App, s *testserver.Server, relay string) domain.Host {
	t.Helper()
	h := s.Host
	h.RelayID = relay
	h, e := a.SaveHost(h)
	if e != nil {
		t.Fatal(e)
	}
	auth := transport.Auth{Password: "test-password"}
	first, e := a.ConnectNode(h.ID, auth)
	if e != nil || first.Fingerprint != s.Fingerprint {
		t.Fatal(e, first)
	}
	if e = a.ConfirmHostKey(first.Token); e != nil {
		t.Fatal(e)
	}
	if _, e = a.ConnectNode(h.ID, auth); e != nil {
		t.Fatal(e)
	}
	h, _ = a.store.Host(h.ID)
	return h
}
func TestRelayAndReplicas(t *testing.T) {
	root := t.TempDir()
	a := NewApp(filepath.Join(root, "hosts.json"))
	defer a.shutdown(context.Background())
	relay := testserver.Start(t)
	home := testserver.Start(t)
	relay.LinkFixture(t, home)
	r := attachFixture(t, a, relay, "")
	h := attachFixture(t, a, home, r.ID)
	b := attachFixture(t, a, testserver.Start(t), "")
	c := attachFixture(t, a, testserver.Start(t), "")
	if e := a.DeleteHost(r.ID); e == nil {
		t.Fatal("中继依赖丢失")
	}
	q, e := a.SaveProject(store.Project{Company: "乙", Name: "研究", Grants: map[string]string{b.ID: "export"}})
	if e != nil {
		t.Fatal(e)
	}
	p, e := a.SaveProject(store.Project{Company: "甲", Name: "研究", Grants: map[string]string{h.ID: "private", b.ID: "shared", c.ID: "shared"}})
	if e != nil {
		t.Fatal(e)
	}
	text := strings.Repeat("样本数据", 10240)
	write := func(host, file, body string) {
		err := a.dataSession(a.ctx, p.ID, host, func(f *transport.Files) error {
			w, e := f.CreateExclusive(file)
			if e != nil {
				return e
			}
			if _, e = w.Write([]byte(body)); e != nil {
				return e
			}
			return w.Close()
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	write(h.ID, "/sample", text)
	d, e := a.SaveDataset(p.ID, store.Dataset{Name: "行业快照", Source: h.ID, Path: "/sample", Targets: []string{b.ID, c.ID}, Shares: []string{q.ID}})
	if e != nil {
		t.Fatal(e)
	}
	for range 2 {
		result, e := a.SyncDataset(p.ID, d.ID)
		if e != nil || len(result) != 2 {
			t.Fatal(result, e)
		}
		for _, v := range result {
			if !strings.HasPrefix(v, "已校验") {
				t.Fatal(result)
			}
		}
	}
	d, e = a.dataset(p.ID, d.ID)
	if e != nil || len(d.Copies) != 2 {
		t.Fatal(d, e)
	}
	digest := d.Copies[0].Digest
	if e = a.exportSnapshot(q.ID, p.ID, d.ID, c.ID, digest, filepath.Join(root, "denied")); e == nil {
		t.Fatal("未授权节点")
	}
	if _, err := a.RemoteJobs(q.ID, b.ID); err == nil {
		t.Fatal("仅导出授权越权执行")
	}
	restored := filepath.Join(root, "copy")
	if e = a.exportSnapshot(q.ID, p.ID, d.ID, b.ID, digest, restored); e != nil {
		t.Fatal(e)
	}
	if got, e := os.ReadFile(restored); e != nil || string(got) != text {
		t.Fatal("恢复不一致")
	}
	if e = a.exportSnapshot(q.ID, p.ID, d.ID, b.ID, digest, restored); e == nil {
		t.Fatal("覆盖已有文件")
	}
	d.Shares = nil
	if _, e = a.SaveDataset(p.ID, d); e != nil {
		t.Fatal(e)
	}
	if e = a.exportSnapshot(q.ID, p.ID, d.ID, b.ID, digest, filepath.Join(root, "revoked")); e == nil {
		t.Fatal("撤销后仍能读取")
	}
	var dest string
	e = a.dataSession(a.ctx, p.ID, b.ID, func(f *transport.Files) error {
		dir, e := dataDirectory(f, p.ID, d.ID, false)
		if e != nil {
			return e
		}
		dest = dir + "/" + digest
		return f.Remove(dest)
	})
	if e != nil {
		t.Fatal(e)
	}
	write(b.ID, dest, "corrupt")
	if e = a.exportSnapshot(p.ID, p.ID, d.ID, b.ID, digest, filepath.Join(root, "bad")); e == nil {
		t.Fatal("损坏副本被导出")
	}
	result, e := a.SyncDataset(p.ID, d.ID)
	if e != nil || !strings.HasPrefix(result[b.ID], "失败") || !strings.HasPrefix(result[c.ID], "已校验") {
		t.Fatal(result, e)
	}
	if e = a.dataSession(a.ctx, p.ID, h.ID, func(f *transport.Files) error { return f.Remove("/sample") }); e != nil {
		t.Fatal(e)
	}
	write(h.ID, "/sample", "第二版")
	if result, e = a.SyncDataset(p.ID, d.ID); e != nil || !strings.HasPrefix(result[b.ID], "已校验") || !strings.HasPrefix(result[c.ID], "已校验") {
		t.Fatal(e, result)
	}
	reopened := store.Open(filepath.Join(root, "hosts.json"))
	if reopened.Warning() != "" {
		t.Fatal(reopened.Warning())
	}
	found := false
	for _, project := range reopened.Projects() {
		if project.ID == p.ID && len(project.Data) == 1 && len(project.Data[0].Copies) == 4 {
			found = true
		}
	}
	if !found {
		t.Fatal("重开配置后副本记录不完整")
	}
	old := filepath.Join(root, "previous")
	if e = a.exportSnapshot(p.ID, p.ID, d.ID, c.ID, digest, old); e != nil {
		t.Fatal(e)
	}
	if got, e := os.ReadFile(old); e != nil || string(got) != text {
		t.Fatal("旧版本丢失")
	}
	attempts := home.AuthenticationAttempts()
	wrong := h
	wrong.TrustedKeys = map[string]string{}
	if _, e = a.dialNode(a.ctx, h, transport.Auth{Password: "test-password"}, func(k transport.HostKey) error { return verifyKnown(wrong, k) }); e == nil || home.AuthenticationAttempts() != attempts {
		t.Fatal("认证前未检查家庭端身份")
	}
	a.DisconnectNode(r.ID)
	if _, e = a.dialNode(a.ctx, h, transport.Auth{Password: "test-password"}, func(k transport.HostKey) error { return verifyKnown(h, k) }); e == nil {
		t.Fatal("中继离线后绕过中继")
	}
}
