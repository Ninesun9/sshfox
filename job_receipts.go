package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
	"strings"
)

// 仅在本机保存随机编号。记录绑定项目和实际连接，改名后仍可恢复。
func (a *App) receiptDir(project, id string, c *transport.Client) (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := a.nodes[id]
	if n == nil || n.client != c || n.ctx.Err() != nil {
		return "", errors.New("节点连接已变化")
	}
	h := n.host
	h.Name = ""
	b, err := json.Marshal([]any{project, h})
	if err != nil {
		return "", err
	}
	return filepath.Join(filepath.Dir(a.loginDir), "pending-jobs", fmt.Sprintf("%x", sha256.Sum256(b))), nil
}

func reserveReceipt(base string) (string, error) {
	id := domain.NewID()
	if e := os.MkdirAll(base, 0700); e != nil {
		return "", fmt.Errorf("无法登记作业，尚未派发：%w", e)
	}
	f, e := os.OpenFile(filepath.Join(base, id), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		return "", fmt.Errorf("无法登记作业，尚未派发：%w", e)
	}
	if e = f.Close(); e != nil {
		return "", e
	}
	return id, nil
}

func trackedJobs(ctx context.Context, c *transport.Client, project, base string) (map[string]string, error) {
	entries, e := os.ReadDir(base)
	if e != nil && !os.IsNotExist(e) {
		return nil, e
	}
	var tracked []string
	for _, entry := range entries {
		if entry.Type().IsRegular() && fleetID.MatchString(entry.Name()) {
			tracked = append(tracked, entry.Name())
		}
	}
	jobs, e := c.ListJobs(ctx, project, tracked...)
	if e != nil {
		return nil, e
	}
	for _, id := range tracked {
		if jobs[id] == "done" || strings.HasPrefix(jobs[id], "failed-") {
			_ = os.Remove(filepath.Join(base, id))
		}
	}
	return jobs, nil
}
