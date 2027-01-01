package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
	"testing"
	"time"
)

func TestNodeIndependent(t *testing.T) {
	a, _, initial := connectedApp(t)
	defer a.shutdown(context.Background())
	a.CloseTerminal(initial)
	id := a.GetState().Hosts[0].ID
	_, err := a.ConnectNode(id, transport.Auth{Password: "test-password"})
	if err != nil {
		t.Fatal(err)
	}
	if len(a.GetState().Sessions) > 0 {
		t.Fatal("节点不应自动打开终端")
	}
	r, e := a.OpenNodeTerminal(id)
	if e != nil {
		t.Fatal(e)
	}
	if e = a.StartTerminal(r.SessionID); e != nil {
		t.Fatal(e)
	}
	a.CloseTerminal(r.SessionID)
	at := a.NodeStates()[id].At
	a.RefreshNode(id)
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline) && a.NodeStates()[id].At <= at; {
		time.Sleep(15 * time.Millisecond)
	}
	if state := a.NodeStates()[id]; !state.Online || state.Data == nil || state.At <= at {
		t.Fatal(state)
	}
	if a.RememberLogin(id) == nil {
		t.Fatal("不能保存密码")
	}
	snapshot := a.NodeChanges(0)
	if snapshot.Version == 0 || !snapshot.Nodes[id].Online {
		t.Fatal("未发布在线快照")
	}
	if err = a.ResetHostKey(id); err != nil || len(a.NodeStates()) > 0 {
		t.Fatal("重置后应断开节点")
	}
	empty := a.NodeChanges(snapshot.Version)
	if empty.Version == snapshot.Version || len(empty.Nodes) != 0 || a.NodeChanges(empty.Version).Nodes != nil {
		t.Fatal("未同步空快照或重复发送")
	}
}
func TestProtectedNodeRestart(t *testing.T) {
	s := testserver.Start(t)
	file := filepath.Join(t.TempDir(), "hosts.json")
	a := NewApp(file)
	h := s.Host
	h.AuthKind = "key"
	h.KeyPath = s.EncryptedKey(t)
	h, e := a.SaveHost(h)
	if e != nil {
		t.Fatal(e)
	}
	auth := transport.Auth{Passphrase: "fixture-passphrase"}
	first, e := a.ConnectNode(h.ID, auth)
	if e != nil || first.Fingerprint != s.Fingerprint {
		t.Fatal(first, e)
	}
	if e = a.ConfirmHostKey(first.Token); e != nil {
		t.Fatal(e)
	}
	if _, e = a.ConnectNode(h.ID, auth); e != nil {
		t.Fatal(e)
	}
	if e = a.RememberLogin(h.ID); e != nil {
		t.Fatal(e)
	}
	job, err := a.SubmitJob("", h.ID, "/tmp", "echo fixture")
	if err != nil || job == "" {
		t.Fatal(job, err)
	}
	a.shutdown(context.Background())
	b := NewApp(file)
	defer b.shutdown(context.Background())
	blob, e := os.ReadFile(b.loginPath(h.ID))
	if e != nil || bytes.Contains(blob, []byte(auth.Passphrase)) {
		t.Fatal("未保护凭据", e)
	}
	if _, e = b.ConnectSaved(h.ID); e != nil {
		t.Fatal(e)
	}
	if !b.NodeStates()[h.ID].Online || len(b.GetState().Sessions) != 0 {
		t.Fatal("恢复失败")
	}
	jobs, err := b.RemoteJobs("", h.ID)
	if err != nil || jobs[job] != "done" {
		t.Fatal(jobs, err)
	}
	logText, err := b.JobOutput("", h.ID, job)
	if err != nil || logText != "fixture\n" {
		t.Fatal(err)
	}
	if _, err = b.JobOutput("", h.ID, "../"); err == nil {
		t.Fatal("无效编号")
	}
	modified := b.GetState().Hosts[0]
	modified.Username = "other"
	if _, e = protectLogin(modified, blob, true); e == nil {
		t.Fatal("授权跨账号生效")
	}
	if e = b.ForgetLogin(h.ID); e != nil || len(b.AutoHosts()) != 0 {
		t.Fatal(e)
	}
}
