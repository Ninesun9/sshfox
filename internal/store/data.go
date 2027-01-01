package store

import (
	"errors"
	"path"
	"regexp"
	"slices"
	"sshfoxwin/internal/domain"
	"strings"
)

// 目录只保存定位信息和已校验版本，不存文件正文。
type Dataset struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Source  string    `json:"source"`
	Path    string    `json:"path"`
	Targets []string  `json:"targets"`
	Shares  []string  `json:"shares"`
	Copies  []Replica `json:"copies"`
}
type Replica struct {
	Host    string `json:"host"`
	Digest  string `json:"digest"`
	Bytes   int64  `json:"bytes"`
	Checked int64  `json:"checked"`
}

var digestID = regexp.MustCompile("^[a-f0-9]{64}$")

func cloneDataset(d Dataset) Dataset {
	d.Targets = slices.Clone(d.Targets)
	d.Shares = slices.Clone(d.Shares)
	d.Copies = slices.Clone(d.Copies)
	return d
}
func validData(d Dataset) bool {
	if !projectID.MatchString(d.ID) || d.Name == "" || len(d.Name) > 160 || d.Source == "" || !path.IsAbs(d.Path) || path.Clean(d.Path) != d.Path || strings.ContainsAny(d.Path, "\x00\r\n") {
		return false
	}
	for _, c := range d.Copies {
		if !digestID.MatchString(c.Digest) || c.Host == "" || c.Bytes < 0 {
			return false
		}
	}
	return true
}
func allowed(p Project, h string) bool { return p.Grants[h] == "private" || p.Grants[h] == "shared" }
func (s *Store) SaveData(project string, d Dataset) (Dataset, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ps := copyProjects(s.projects)
	for i, p := range ps {
		if p.ID != project {
			continue
		}
		d.Name = strings.TrimSpace(d.Name)
		d.Copies = nil
		if d.ID == "" {
			d.ID = domain.NewID()
		} else {
			idx := slices.IndexFunc(p.Data, func(old Dataset) bool { return old.ID == d.ID })
			if idx < 0 {
				return d, denied
			}
			old := p.Data[idx]
			// 归档主源可能已下线。只缩减共享名单时不要求重新取得主源或目标执行权。
			if d.Name == old.Name && d.Source == old.Source && d.Path == old.Path &&
				slices.Equal(d.Targets, old.Targets) && len(d.Shares) < len(old.Shares) {
				for _, id := range d.Shares {
					if !slices.Contains(old.Shares, id) {
						return d, denied
					}
				}
				old.Shares = slices.Clone(d.Shares)
				ps[i].Data[idx] = old
				return old, s.write(s.hosts, ps)
			}
			if old.Source != d.Source || old.Path != d.Path {
				return d, errors.New("变更来源请新建数据资源")
			}
			d.Copies = old.Copies
			ps[i].Data = slices.Delete(ps[i].Data, idx, idx+1)
		}
		if !validData(d) || !allowed(p, d.Source) {
			return d, errors.New("请检查数据名称、主源权限和绝对文件路径")
		}
		seen := map[string]bool{d.Source: true}
		for _, id := range d.Targets {
			if seen[id] || !allowed(p, id) {
				return d, denied
			}
			seen[id] = true
		}
		for _, id := range d.Shares {
			if id == project || !slices.ContainsFunc(ps, func(q Project) bool { return q.ID == id }) {
				return d, denied
			}
		}
		ps[i].Data = append(ps[i].Data, d)
		return d, s.write(s.hosts, ps)
	}
	return d, denied
}
func (s *Store) RecordCopy(project, data string, c Replica) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ps := copyProjects(s.projects)
	for i, p := range ps {
		if p.ID == project && allowed(p, c.Host) {
			for j, d := range p.Data {
				if d.ID == data && allowed(p, d.Source) && slices.Contains(d.Targets, c.Host) {
					d.Copies = slices.DeleteFunc(d.Copies, func(v Replica) bool { return v.Host == c.Host && v.Digest == c.Digest })
					d.Copies = append(d.Copies, c)
					if !validData(d) {
						return denied
					}
					ps[i].Data[j] = d
					return s.write(s.hosts, ps)
				}
			}
		}
	}
	return denied
}

// 导出授权不授予远端执行权。所属项目仍须持有该节点的实际访问权限。
func (s *Store) CanExport(project, owner, id, host, digest string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.loadErr != nil {
		return s.loadErr
	}
	var reader, resource bool
	for _, p := range s.projects {
		if p.ID == project {
			reader = allowed(p, host) || p.Grants[host] == "export"
		}
		if p.ID != owner || !allowed(p, host) {
			continue
		}
		for _, d := range p.Data {
			if d.ID == id && (owner == project || slices.Contains(d.Shares, project)) {
				resource = slices.ContainsFunc(d.Copies, func(c Replica) bool { return c.Host == host && c.Digest == digest })
			}
		}
	}
	if !reader || !resource {
		return denied
	}
	return nil
}
