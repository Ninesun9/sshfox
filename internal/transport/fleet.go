package transport

import (
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"
)

type Worker struct {
	ID      string
	Local   bool
	Address string
	Keys    map[string]string
}

const MaxFleetResponse = 1 << 20
const MaxFleetRequest = 128 << 10

type FleetQuery struct {
	Project, ID, Mode, Goal string
	Kind                    string
	At                      int64
	Weekly                  bool
	Scope                   map[string]string
}

var sumRequest = regexp.MustCompile(`求和|整数和|偶数和|1\s*(?:至|到|[-~])\s*(?:10000|10,000|一万)|\bsum\b`)

// 计算和采样是两种不同的交付。类别在确认前确定，模型只负责选机或分析。
func FleetKind(goal string) string {
	g := strings.ToLower(goal)
	if strings.Contains(g, "geo") && (strings.Contains(g, "周报") || strings.Contains(g, "报告")) {
		return "geo"
	}
	if sumRequest.MatchString(g) {
		return "sum"
	}
	return "inspect"
}

func (c *Client) Fleet(ctx context.Context, q FleetQuery) (string, error) {
	b, e := json.Marshal(q)
	if e != nil {
		return "", e
	}
	if len(b) > MaxFleetRequest {
		return "", errors.New("项目节点过多，请缩小请求范围")
	}
	out, e := c.requestBounded(ctx, "/usr/local/bin/sshfox-controller request", string(b), 15*time.Second, MaxFleetResponse)
	if e != nil || !json.Valid([]byte(out)) {
		if q.Mode == "cancel" {
			return "", errors.New("取消未确认，请刷新计划状态")
		}
		if q.Mode != "submit" {
			return "", errors.New("总管回读失败或返回不完整，请检查连接与总管版本")
		}
		return "", errors.New("总管未确认，请刷新检查，勿重复提交")
	}
	var failure struct{ Error string }
	if json.Unmarshal([]byte(out), &failure) == nil && failure.Error != "" {
		return "", errors.New(failure.Error)
	}
	return out, nil
}
