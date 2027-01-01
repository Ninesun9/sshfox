package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"sshfoxwin/internal/transport"
	"strings"
)

var fleetID = regexp.MustCompile("^[a-f0-9]{32}$")

func (a *App) FleetKind(goal string) string { return transport.FleetKind(goal) }

// 管理通道只能访问固定总管接口。工作节点范围取本机授权与总管注册表交集。
func (a *App) FleetRequest(project, mode, id, goal string) (string, error) {
	if !fleetID.MatchString(project) {
		return "", errors.New("请先选择工作项目")
	}
	if mode != "status" && mode != "submit" && mode != "read" && mode != "report" && mode != "cancel" && mode != "schedule" {
		return "", errors.New("不支持的操作")
	}
	if mode != "status" && !fleetID.MatchString(id) {
		return "", errors.New("请求编号无效")
	}
	if mode == "submit" && (len(goal) > 1200 || strings.TrimSpace(goal) == "") {
		return "", errors.New("请将需求控制在 1200 字节内")
	}
	if mode != "submit" && mode != "schedule" {
		goal = ""
	}
	b, e := os.ReadFile(filepath.Join(filepath.Dir(a.loginDir), "controller.id"))
	if e != nil || !fleetID.Match(b) {
		return "", errors.New("未配置总管")
	}
	q := transport.FleetQuery{Project: project, Mode: mode, ID: id, Goal: goal, Scope: map[string]string{}}
	if mode == "schedule" {
		var v struct {
			Goal   string
			At     int64
			Weekly bool
		}
		if json.Unmarshal([]byte(goal), &v) != nil || v.At <= 0 {
			return "", errors.New("无效计划")
		}
		q.Goal = v.Goal
		q.At = v.At
		q.Weekly = v.Weekly
		q.Mode = "submit"
	}
	if q.Mode == "submit" {
		if len(q.Goal) > 1200 || strings.TrimSpace(q.Goal) == "" {
			return "", errors.New("请将需求控制在 1200 字节内")
		}
		q.Kind = transport.FleetKind(q.Goal)
	}
	run, found := false, false
	for _, p := range a.Projects() {
		if p.ID != project {
			continue
		}
		found = true
		for h, g := range p.Grants {
			if a.store.Authorize(project, h, false) != nil {
				continue
			}
			q.Scope[h] = g
			if a.store.Authorize(project, h, true) == nil {
				run = true
			}
		}
	}
	// 本机管理员撤销最后一项授权后仍可检查和取消本项目的计划，不能读取日志。
	if found && !run && mode == "status" {
		q.Mode = "plans"
	}
	if !found || (!run && q.Mode != "plans" && mode != "cancel") {
		return "", errors.New("当前项目没有任务执行权限")
	}
	a.mu.Lock()
	n := a.nodes[string(b)]
	if n == nil || n.ctx.Err() != nil || n.client == nil {
		a.mu.Unlock()
		return "", errors.New("总管未连接，请检查节点状态")
	}
	client, ctx := n.client, n.ctx
	a.mu.Unlock()
	return client.Fleet(ctx, q)
}
