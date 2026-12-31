package store

import (
	"os"
	"path/filepath"
	"testing"
)

func TestProjectAccess(t *testing.T) {
	file := filepath.Join(t.TempDir(), "hosts.json")
	s := Open(file)
	h, e := s.Save(exampleHost())
	if e != nil {
		t.Fatal(e)
	}
	if s.Authorize("", h.ID, true) != nil {
		t.Fatal("旧配置应在个人空间可用")
	}
	save := func(company, name, mode string) (Project, error) {
		return s.SaveProject(Project{Company: company, Name: name, Grants: map[string]string{h.ID: mode}})
	}
	p, e := save("甲", "GEO", "private")
	if e != nil {
		t.Fatal(e)
	}
	if _, e = save("乙", "FDE", "private"); e == nil {
		t.Fatal("跨企业专属访问")
	}
	if _, e = save("乙", "FDE", "shared"); e == nil {
		t.Fatal("专属资源被共享")
	}
	if _, e = save("甲", "GEO", "private"); e == nil {
		t.Fatal("重复项目")
	}
	if s.Authorize("", h.ID, true) == nil {
		t.Fatal("个人调度越界")
	}
	p.Grants[h.ID] = "shared"
	if _, e = s.SaveProject(p); e != nil {
		t.Fatal(e)
	}
	q, e := save("乙", "FDE", "observe")
	if e != nil {
		t.Fatal(e)
	}
	s = Open(file)
	if s.Authorize(q.ID, h.ID, true) == nil || s.Authorize(q.ID, h.ID, false) != nil || s.Authorize(p.ID, h.ID, true) != nil {
		t.Fatal("共享权限错误")
	}
	h.Username = "changed"
	if _, e = s.Save(h); e != nil || s.Authorize(p.ID, h.ID, true) == nil {
		t.Fatal("变更账号后仍可访问")
	}
}
func TestProjectInvalidFile(t *testing.T) {
	file := filepath.Join(t.TempDir(), "hosts.json")
	os.WriteFile(file, []byte(`{"version":2,"hosts":[],"projects":[{"id":"bad"}]}`), 0600)
	s := Open(file)
	if _, e := s.Save(exampleHost()); e == nil || s.Warning() == "" {
		t.Fatal("损坏配置未锁定")
	}
}
