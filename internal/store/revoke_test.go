package store

import (
	"path/filepath"
	"sshfoxwin/internal/domain"
	"strings"
	"testing"
)

func TestRevokeShareAfterDeletingSource(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hosts.json")
	s := Open(path)
	for _, id := range []string{"source", "dest"} {
		if _, e := s.Save(domain.Host{ID: id, Name: id, Address: id, Username: "test", AuthKind: "password", Port: 22}); e != nil {
			t.Fatal(e)
		}
	}
	owner, e := s.SaveProject(Project{Name: "甲", Company: "甲", Grants: map[string]string{"source": "shared", "dest": "shared"}})
	if e != nil {
		t.Fatal(e)
	}
	reader, e := s.SaveProject(Project{Name: "乙", Company: "乙", Grants: map[string]string{"dest": "export"}})
	if e != nil {
		t.Fatal(e)
	}
	digest := strings.Repeat("a", 64)
	var ds []Dataset
	for _, name := range []string{"报告", "摘要"} {
		d, e := s.SaveData(owner.ID, Dataset{Name: name, Source: "source", Path: "/tmp/" + name, Targets: []string{"dest"}, Shares: []string{reader.ID}})
		if e != nil {
			t.Fatal(e)
		}
		if e := s.RecordCopy(owner.ID, d.ID, Replica{Host: "dest", Digest: digest}); e != nil {
			t.Fatal(e)
		}
		ds = append(ds, d)
	}
	if e := s.Delete("source"); e != nil {
		t.Fatal(e)
	}
	d := ds[0]
	d.Shares = nil
	if _, e = s.SaveData(reader.ID, d); e == nil {
		t.Fatal("修改了别人的资源")
	}
	if _, e = s.SaveData(owner.ID, d); e != nil {
		t.Fatal(e)
	}
	s = Open(path)
	if s.CanExport(reader.ID, owner.ID, d.ID, "dest", digest) == nil || s.CanExport(reader.ID, owner.ID, ds[1].ID, "dest", digest) != nil {
		t.Fatal("撤销范围错误")
	}
	if _, e = s.SaveData(owner.ID, ds[0]); e == nil {
		t.Fatal("缺少主源授权时增加了共享")
	}
}
