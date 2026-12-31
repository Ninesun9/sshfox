package store

import (
	"errors"
	"maps"
	"regexp"
	"sshfoxwin/internal/domain"
	"strings"
)

// 企业名在同一工作台内唯一。项目 ID 固定，改名不会改变远端作业目录。
type Project struct {
	Data    []Dataset         `json:"data,omitempty"`
	ID      string            `json:"id"`
	Company string            `json:"company"`
	Name    string            `json:"name"`
	Grants  map[string]string `json:"grants"`
}

var projectID = regexp.MustCompile("^[0-9a-f]{32}$")
var denied = errors.New("当前项目未获该节点的操作授权")

func validateProjects(ps []Project, hosts []domain.Host) error {
	known := map[string]bool{}
	for _, h := range hosts {
		known[h.ID] = true
	}
	ids := map[string]bool{}
	names := map[[2]string]bool{}
	owners := map[string]string{}
	for _, p := range ps {
		key := [2]string{p.Company, p.Name}
		if !projectID.MatchString(p.ID) || ids[p.ID] || names[key] || p.Grants == nil {
			return errors.New("项目重复或配置无效")
		}
		for _, v := range key {
			if v == "" || len(v) > 160 || strings.TrimSpace(v) != v || strings.ContainsAny(v, "\r\n\x00") {
				return errors.New("请填写有效企业和项目名称")
			}
		}
		ids[p.ID] = true
		names[key] = true
		for _, d := range p.Data {
			if !validData(d) {
				return errors.New("数据目录无效")
			}
		}
		for id, mode := range p.Grants {
			if !known[id] {
				return errors.New("节点已移除")
			}
			owner := ""
			switch mode {
			case "private":
				owner = p.Company
			case "shared", "observe", "export":
			default:
				return denied
			}
			if prev, ok := owners[id]; ok && prev != owner {
				return errors.New("企业专属节点不能跨企业授权或同时作为共享节点")
			}
			owners[id] = owner
		}
	}
	return nil
}

func copyProjects(ps []Project) []Project {
	out := make([]Project, len(ps))
	for i, p := range ps {
		p.Grants = maps.Clone(p.Grants)
		p.Data = append([]Dataset(nil), p.Data...)
		for j, d := range p.Data {
			p.Data[j] = cloneDataset(d)
		}
		out[i] = p
	}
	return out
}
func (s *Store) Projects() []Project {
	s.mu.Lock()
	defer s.mu.Unlock()
	return copyProjects(s.projects)
}
func (s *Store) SaveProject(p Project) (Project, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p.Data = nil
	p.Name = strings.TrimSpace(p.Name)
	p.Company = strings.TrimSpace(p.Company)
	next := copyProjects(s.projects)
	if p.ID == "" {
		p.ID = domain.NewID()
		next = append(next, p)
	} else {
		found := false
		for i, old := range next {
			if old.ID == p.ID {
				if old.Company != p.Company {
					return p, errors.New("项目不能转移至其他企业")
				}
				p.Data = old.Data
				next[i] = p
				found = true
				break
			}
		}
		if !found {
			return p, errors.New("项目不存在")
		}
	}
	if err := validateProjects(next, s.hosts); err != nil {
		return p, err
	}
	return p, s.write(s.hosts, next)
}

// 空项目仅表示个人空间，已分配的节点不再隐式进入个人调度池。
func (s *Store) Authorize(project, id string, execute bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.loadErr != nil {
		return s.loadErr
	}
	for _, p := range s.projects {
		mode := p.Grants[id]
		if mode == "" {
			continue
		}
		if project == "" {
			return denied
		}
		if project == p.ID && (allowed(p, id) || (!execute && mode == "observe")) {
			return nil
		}
	}
	if project != "" {
		return denied
	}
	for _, h := range s.hosts {
		if h.ID == id {
			return nil
		}
	}
	return denied
}
