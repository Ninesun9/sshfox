package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path"
	"sort"
	"sshfoxwin/internal/transport"
	"strings"
)

func (a *App) fileService(id string) (*transport.Files, error) {
	c, err := a.session(id)
	if err != nil {
		return nil, err
	}
	c.fileMu.Lock()
	defer c.fileMu.Unlock()
	a.mu.Lock()
	closed := c.closed
	a.mu.Unlock()
	if closed {
		return nil, errors.New("连接已关闭")
	}
	if c.files != nil {
		if c.fileClient.Alive() {
			return c.files, nil
		}
		c.files.Close()
		c.fileClient.Close()
		c.files = nil
		c.fileClient = nil
	}
	host, err := a.store.Host(c.host.ID)
	if err != nil {
		return nil, err
	}
	client, err := a.dialNode(c.ctx, host, c.auth, func(k transport.HostKey) error { return verifyKnown(host, k) })
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(c.ctx, func() { client.Close() })
	files, err := client.Files()
	stopped := stop()
	if err == nil && (!stopped || c.ctx.Err() != nil) {
		files.Close()
		client.Close()
		return nil, context.Canceled
	}
	if err != nil {
		client.Close()
		return nil, err
	}
	c.fileClient = client
	c.files = files
	return files, nil
}

type FileEntry struct {
	Name     string `json:"name"`
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	IsDir    bool   `json:"isDir"`
	IsLink   bool   `json:"isLink"`
	Modified string `json:"modified"`
}
type Directory struct {
	Path    string      `json:"path"`
	Entries []FileEntry `json:"entries"`
}

func remotePath(p string) (string, error) {
	if !strings.HasPrefix(p, "/") || strings.ContainsRune(p, 0) {
		return "", errors.New("请输入绝对路径，例如 /home/用户名")
	}
	return path.Clean(p), nil
}
func (a *App) ListDirectory(id, p string) (Directory, error) {
	f, err := a.fileService(id)
	if err != nil {
		return Directory{}, err
	}
	if p == "" {
		p, err = f.Home()
	} else {
		p, err = remotePath(p)
	}
	if err != nil {
		return Directory{}, err
	}
	infos, err := f.ReadDir(p)
	if err != nil {
		return Directory{}, fmt.Errorf("目录读取失败：%w", err)
	}
	result := Directory{Path: p, Entries: []FileEntry{}}
	for _, info := range infos {
		result.Entries = append(result.Entries, FileEntry{info.Name(), path.Join(p, info.Name()), info.Size(), info.IsDir(), info.Mode()&os.ModeSymlink != 0, info.ModTime().Format("2006-01-02 15:04")})
	}
	sort.Slice(result.Entries, func(i, j int) bool {
		x, y := result.Entries[i], result.Entries[j]
		if x.IsDir != y.IsDir {
			return x.IsDir
		}
		return strings.ToLower(x.Name) < strings.ToLower(y.Name)
	})
	return result, nil
}
