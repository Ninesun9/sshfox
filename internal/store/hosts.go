package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sync"
)

type Store struct {
	mu       sync.Mutex
	file     string
	hosts    []domain.Host
	projects []Project
	loadErr  error
}

type document struct {
	Projects []Project     `json:"projects"`
	Version  int           `json:"version"`
	Hosts    []domain.Host `json:"hosts"`
}

func Open(file string) *Store {
	s := &Store{file: file, hosts: []domain.Host{}}
	b, err := os.ReadFile(file)
	if errors.Is(err, os.ErrNotExist) {
		return s
	}
	if err != nil {
		s.loadErr = fmt.Errorf("无法读取主机配置，已禁止写入：%w", err)
		return s
	}
	var doc document
	if err = json.Unmarshal(b, &doc); err != nil || (doc.Version != 1 && doc.Version != 2 && doc.Version != 3) || (doc.Version >= 2 && doc.Projects == nil) || doc.Hosts == nil {
		s.loadErr = errors.New("主机配置损坏或版本不兼容，原文件已保留，已禁止写入")
		return s
	}
	seen := make(map[string]bool)
	for i := range doc.Hosts {
		h := &doc.Hosts[i]
		if h.ID == "" || seen[h.ID] || h.Validate() != nil {
			s.loadErr = errors.New("主机配置包含无效或重复记录，原文件已保留，已禁止写入")
			return s
		}
		seen[h.ID] = true
	}
	if err := validateProjects(doc.Projects, doc.Hosts); err != nil {
		s.loadErr = errors.New("项目配置损坏，已禁止写入")
		return s
	}
	if err := validateRelays(doc.Hosts); err != nil {
		s.loadErr = err
		return s
	}
	s.projects = doc.Projects
	s.hosts = doc.Hosts
	return s
}

func (s *Store) Warning() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.loadErr != nil {
		return s.loadErr.Error()
	}
	return ""
}

func clone(h domain.Host) domain.Host {
	keys := make(map[string]string, len(h.TrustedKeys))
	for k, v := range h.TrustedKeys {
		keys[k] = v
	}
	h.TrustedKeys = keys
	return h
}

func (s *Store) Hosts() []domain.Host {
	s.mu.Lock()
	defer s.mu.Unlock()
	result := make([]domain.Host, 0, len(s.hosts))
	for _, h := range s.hosts {
		result = append(result, clone(h))
	}
	return result
}

func (s *Store) Host(id string) (domain.Host, error) {
	for _, h := range s.Hosts() {
		if h.ID == id {
			return h, nil
		}
	}
	return domain.Host{}, errors.New("主机已不存在")
}

// 先成功落盘再发布内存状态，写失败时保留上次完整数据。
func (s *Store) commit(hosts []domain.Host) error {
	ps := copyProjects(s.projects)
	for _, old := range s.hosts {
		keep := false
		for _, h := range hosts {
			if h.RelayID == old.RelayID && h.ID == old.ID && h.Address == old.Address && h.Port == old.Port && h.Username == old.Username && h.AuthKind == old.AuthKind && h.KeyPath == old.KeyPath && (len(old.TrustedKeys) == 0 || len(h.TrustedKeys) > 0) {
				keep = true
				break
			}
		}
		if !keep {
			for _, p := range ps {
				delete(p.Grants, old.ID)
			}
		}
	}
	return s.write(hosts, ps)
}
func (s *Store) write(hosts []domain.Host, ps []Project) error {
	if s.loadErr != nil {
		return s.loadErr
	}
	if err := validateRelays(hosts); err != nil {
		return err
	}
	version := 1
	if len(ps) > 0 {
		version = 2
	}
	for _, p := range ps {
		if len(p.Data) > 0 {
			version = 3
		}
	}
	for _, h := range hosts {
		if h.RelayID != "" {
			version = 3
		}
	}
	b, err := json.MarshalIndent(document{Version: version, Hosts: hosts, Projects: ps}, "", "  ")
	if err != nil {
		return err
	}
	if err = os.MkdirAll(filepath.Dir(s.file), 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(s.file), ".hosts-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(f.Name(), s.file); err != nil {
		return err
	}
	s.projects = copyProjects(ps)
	s.hosts = hosts
	return nil
}

func (s *Store) Save(h domain.Host) (domain.Host, error) {
	if err := h.Validate(); err != nil {
		return h, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if h.ID == "" {
		h.ID = domain.NewID()
	}
	// 信任记录只能由 Trust/ResetTrust 修改，不接受来自界面的指纹。
	h.TrustedKeys = nil
	next := append([]domain.Host{}, s.hosts...)
	for i, old := range next {
		if old.ID == h.ID {
			if old.RelayID == h.RelayID && old.Address == h.Address && old.Port == h.Port {
				h.TrustedKeys = clone(old).TrustedKeys
			}
			next[i] = h
			return clone(h), s.commit(next)
		}
	}
	next = append(next, h)
	return clone(h), s.commit(next)
}

func (s *Store) Delete(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]domain.Host, 0, len(s.hosts))
	for _, h := range s.hosts {
		if h.ID != id {
			next = append(next, h)
		}
	}
	return s.commit(next)
}

func (s *Store) Trust(expected domain.Host, algorithm, fingerprint string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := append([]domain.Host{}, s.hosts...)
	for i, h := range next {
		if h.ID != expected.ID {
			continue
		}
		if h.RelayID != expected.RelayID || h.Address != expected.Address || h.Port != expected.Port || h.Username != expected.Username {
			return errors.New("主机配置已改变，请重新连接并核对指纹")
		}
		h = clone(h)
		if old := h.TrustedKeys[algorithm]; old != "" && old != fingerprint {
			return errors.New("主机指纹已变化，已拒绝覆盖")
		}
		h.TrustedKeys[algorithm] = fingerprint
		next[i] = h
		return s.commit(next)
	}
	return errors.New("主机已不存在")
}

func (s *Store) ResetTrust(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := append([]domain.Host{}, s.hosts...)
	for i, h := range next {
		if h.ID == id {
			h.TrustedKeys = nil
			next[i] = h
			return s.commit(next)
		}
	}
	return errors.New("主机已不存在")
}

func validateRelays(hosts []domain.Host) error {
	direct := map[string]bool{}
	for _, h := range hosts {
		if h.RelayID == "" {
			direct[h.ID] = true
		}
	}
	for _, h := range hosts {
		if h.RelayID != "" && !direct[h.RelayID] {
			return errors.New("中继节点缺失或形成嵌套，请先解除家庭节点的关联")
		}
	}
	return nil
}
