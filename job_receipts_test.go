package main

import (
	"context"
	"os"
	"path/filepath"
	"sshfoxwin/internal/store"
	"sshfoxwin/internal/testserver"
	"sshfoxwin/internal/transport"
	"testing"
)

func TestUnconfirmedJobSurvivesRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hosts.json")
	a := NewApp(path)
	s := testserver.Start(t)
	h := attachFixture(t, a, s, "")
	p, e := a.SaveProject(store.Project{Company: "甲", Name: "A", Grants: map[string]string{h.ID: "shared"}})
	if e != nil {
		t.Fatal(e)
	}
	q, e := a.SaveProject(store.Project{Company: "乙", Name: "B", Grants: map[string]string{h.ID: "shared"}})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = a.SubmitJob(p.ID, h.ID, "/tmp", "回执丢失"); e == nil {
		t.Fatal("不应确认")
	}
	a.shutdown(context.Background())
	b := NewApp(path)
	defer b.shutdown(context.Background())
	if _, e = b.ConnectNode(h.ID, transport.Auth{Password: "test-password"}); e != nil {
		t.Fatal(e)
	}
	jobs, e := b.RemoteJobs(p.ID, h.ID)
	if e != nil || len(jobs) != 1 {
		t.Fatal(jobs, e)
	}
	for id, status := range jobs {
		if !fleetID.MatchString(id) || status != "unknown" {
			t.Fatal(id, status)
		}
	}
	other, e := b.RemoteJobs(q.ID, h.ID)
	if e != nil || len(other) != 0 {
		t.Fatal(other, e)
	}
}
func TestNoDispatchWithoutReceipt(t *testing.T) {
	root := t.TempDir()
	a := NewApp(filepath.Join(root, "hosts.json"))
	defer a.shutdown(context.Background())
	h := attachFixture(t, a, testserver.Start(t), "")
	if e := os.WriteFile(filepath.Join(root, "pending-jobs"), nil, 0600); e != nil {
		t.Fatal(e)
	}
	if _, e := a.SubmitJob("", h.ID, "/tmp", "echo fixture"); e == nil {
		t.Fatal("未登记就派发")
	}
	if e := os.Remove(filepath.Join(root, "pending-jobs")); e != nil {
		t.Fatal(e)
	}
	if jobs, e := a.RemoteJobs("", h.ID); e != nil || len(jobs) != 0 {
		t.Fatal(jobs, e)
	}
}
