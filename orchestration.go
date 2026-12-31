package main

import (
	"context"
	"encoding/json"
	"errors"
	"sshfoxwin/internal/transport"
	"time"
)

// 工具只接受已接入节点的本地编号，目标站点固定，模型不能传入地址或脚本。
func (a *App) MeasureNode(project, id string) ([]int64, error) {
	ctx, c, e := a.jobNode(project, id, false)
	if e != nil {
		return nil, e
	}
	var values []int64
	for range 3 {
		v, err := c.ProbeRTT(ctx)
		if err != nil {
			return nil, errors.New("响应测试失败")
		}
		values = append(values, v)
	}
	return values, nil
}
func (a *App) MeasurePath(project, entry, exit string) ([]int64, error) {
	if entry == exit {
		return nil, errors.New("入口出口重复")
	}
	parent, c, e := a.jobNode(project, entry, true)
	if e != nil {
		return nil, e
	}
	if err := a.store.Authorize(project, exit, true); err != nil {
		return nil, err
	}
	n, e := a.onlineNode(exit)
	if e != nil {
		return nil, e
	}
	ctx, cancel := context.WithTimeout(parent, 48*time.Second)
	defer cancel()
	stop := context.AfterFunc(n.ctx, cancel)
	defer stop()
	if n.host.RelayID != "" {
		return nil, errors.New("家庭中继节点不可用作双跳出口")
	}
	result, e := c.CheckRoute(ctx, n.host, n.auth, func(k transport.HostKey) error { return verifyKnown(n.host, k) })
	if e != nil {
		return nil, errors.New("链路未通过验证")
	}
	return result, nil
}

func (a *App) NextAction(model, evidence string) (string, error) {
	if len(evidence) > 64000 || !json.Valid([]byte(evidence)) {
		return "", errors.New("任务上下文无效")
	}
	list, err := a.profiles()
	if err != nil {
		return "", err
	}
	for _, m := range list {
		if m.ID == model {
			return requestChat(a.ctx, m, []chatTurn{{"system", `你是 SSHFox 的只读任务编排器。根据目标、已完成步骤和实测证据，从 allowed 选择一个下一步工具。禁止命令。如果 allowed 是 ["plan"]，请将目标拆解为 tools 中的步骤，覆盖 required，仅返回 {"tool":"plan","steps":["resources","latency","matrix","verify","report"]}，无其他内容。其他情况按以下格式。只返回一个 JSON 对象 {"tool":"工具名","reason":"简短中文理由","entries":[主入口编号,备用入口编号],"exits":[主出口编号,备用出口编号]}。编号必须是整数。matrix 时选两个响应中位数低的入口，自动测到其余节点。verify 时选已成功测通的两入口与两个共同出口，四个节点各不相同，优先 HTTPS 快且稳定的组合，失败后调整组合。timesMs 依次是 SSH 建连及两次 HTTPS HEAD 时间。report 时只返回 {"tool":"report","reason":"中文结论"}，按节点编号说明结果、限制、失败和调整，不超过240字。模拟摘除不是生产故障。只依据数据，不推断带宽，不声称部署。`}, {"user", evidence}}, nil)
		}
	}
	return "", errors.New("模型不可用")
}
