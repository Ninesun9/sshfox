package controller

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
	"strings"
	"testing"
	"time"
)

func fixture(t *testing.T) (*controller, task) {
	t.Helper()
	q, e := openQueue(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	p, n := domain.NewID(), domain.NewID()
	j := task{ID: domain.NewID(), Project: p, Mode: "submit", Goal: "求和", Scope: map[string]string{n: "shared"}}
	a := &controller{queue: q, registry: registry{Nodes: []transport.Worker{{ID: n, Local: true}}, Grants: map[string]map[string]string{p: j.Scope}}, beats: map[string]beat{n: {Online: true, At: time.Now().Unix(), Cores: 4, Memory: 1024}}}
	return a, j
}
func TestVerifyComputation(t *testing.T) {
	a, j := fixture(t)
	for _, tc := range []struct {
		goal, out string
		ok        bool
	}{
		{"整数和", `{"reason":"缺字段"}`, false},
		{"求和", `{"node":null,"reason":"无编号"}`, false},
		{"实际计算1至10000", `{"node":0,"reason":"完成"}`, false},
		{"求和", `{"node":2,"reason":"越界"}`, false},
		{"负载巡检", `{"node":0,"reason":"负载低"}`, true},
		{"负载巡检", `{"node":1,"reason":"选机"}`, false},
		{"求和", `{"node":1,"reason":"可用"}`, true},
	} {
		j.Goal = tc.goal
		calls := 0
		a.modelReply = func(string) (string, error) {
			calls++
			if calls > 1 {
				return "", fmt.Errorf("总结中断")
			}
			return tc.out, nil
		}
		var logs []string
		ok := a.execute(j, func(s string, args ...any) { logs = append(logs, fmt.Sprintf(s, args...)) })
		if ok != tc.ok {
			t.Fatalf("%s %s %v", tc.goal, tc.out, logs)
		}
		if ok && tc.goal == "求和" {
			for _, want := range []string{"50005000", "25005000", "总结不可用"} {
				if !strings.Contains(strings.Join(logs, ""), want) {
					t.Fatal(logs)
				}
			}
		}
	}
	a.Nodes[0].Local = false
	a.request = func(transport.Worker, string) (string, int) { return "0", 0 }
	a.modelReply = func(string) (string, error) { return `{"node":1,"reason":"可用"}`, nil }
	if a.execute(j, func(string, ...any) {}) {
		t.Fatal("错误数值通过了核验")
	}
}
func call(t *testing.T, a *controller, j task) string {
	t.Helper()
	server, client := net.Pipe()
	defer client.Close()
	go func() { defer server.Close(); a.handle(server) }()
	if e := json.NewEncoder(client).Encode(j); e != nil {
		t.Fatal(e)
	}
	data, e := io.ReadAll(client)
	if e != nil {
		t.Fatal(e)
	}
	return string(data)
}
func TestRecoveryAndRevocation(t *testing.T) {
	for _, lost := range []bool{true, false} {
		a, j := fixture(t)
		now := time.Now()
		j.At = now.Add(-15 * 24 * time.Hour).Unix()
		j.Weekly = true
		j.Goal = "GitLab GEO 周报"
		ack := fmt.Sprintf("%q", j.ID)
		if call(t, a, j) != ack || call(t, a, j) != ack || len(a.queue.pending) != 1 {
			t.Fatal("重复派发")
		}
		r, e := a.queue.claim(now.Add(time.Minute))
		if e != nil || r.NextAt != j.At+21*86400 {
			t.Fatal(r, e)
		}
		dir := a.queue.dir
		if lost {
			if e := os.Remove(filepath.Join(dir, r.NextID+".json")); e != nil {
				t.Fatal(e)
			}
		}
		a.queue, e = openQueue(dir)
		if e != nil {
			t.Fatal(e)
		}
		old, e := a.queue.get(j.ID)
		if e != nil || old.State != "unknown" || len(a.queue.pending) != 1 {
			t.Fatal(old, e)
		}
		j.ID = r.NextID
		j.Scope = nil
		j.Mode = "plans"
		plans := call(t, a, j)
		if !strings.Contains(plans, r.NextID) || strings.Contains(plans, "GitLab") {
			t.Fatal(plans)
		}
		j.Mode = "read"
		if call(t, a, j) != "" {
			t.Fatal("无执行权读到了日志")
		}
		j.Mode = "cancel"
		other := j
		other.Project = domain.NewID()
		a.Grants[other.Project] = map[string]string{}
		if call(t, a, other) != "" {
			t.Fatal("取消了其他项目的任务")
		}
		if call(t, a, j) != fmt.Sprintf("%q", j.ID) || call(t, a, j) == "" {
			t.Fatal("取消未确认")
		}
		a.queue, e = openQueue(dir)
		if e != nil || len(a.queue.pending) != 0 {
			t.Fatal("重启后计划恢复", e)
		}
	}
}
func TestLargeStatusAndReport(t *testing.T) {
	a, j := fixture(t)
	for range 100 {
		id := domain.NewID()
		a.Nodes = append(a.Nodes, transport.Worker{ID: id})
		j.Scope[id] = "shared"
	}
	j.Mode = "status"
	out := call(t, a, j)
	if len(out) <= 8192 || !json.Valid([]byte(out)) {
		t.Fatal(len(out))
	}
	if e := a.queue.put(record{Task: j, State: "done"}); e != nil {
		t.Fatal(e)
	}
	j.Mode = "report"
	dir := filepath.Join(a.queue.dir, "reports", j.Project)
	if e := os.MkdirAll(dir, 0700); e != nil {
		t.Fatal(e)
	}
	for _, n := range []int{9000, transport.MaxFleetResponse} {
		body := strings.Repeat("x", n)
		if e := os.WriteFile(filepath.Join(dir, j.ID+".md"), []byte(body), 0600); e != nil {
			t.Fatal(e)
		}
		out = call(t, a, j)
		if n == 9000 && out != fmt.Sprintf("%q", body) || n > 9000 && !strings.Contains(out, "Error") {
			t.Fatal("报告边界校验失败", len(out))
		}
	}
}
func TestQueueSkipsHistoricalFiles(t *testing.T) {
	a, j := fixture(t)
	for i := range 30 {
		j.ID = domain.NewID()
		if e := a.queue.put(record{Task: j, Created: int64(i), State: "done"}); e != nil {
			t.Fatal(e)
		}
	}
	rows := a.queue.rows(j.Project, false)
	if len(rows) != 16 || rows[0].Created != 29 {
		t.Fatal(rows)
	}
	if e := os.WriteFile(filepath.Join(a.queue.dir, j.ID+".json"), []byte("broken"), 0600); e != nil {
		t.Fatal(e)
	}
	if _, e := a.queue.claim(time.Now()); e != nil {
		t.Fatal("空闲轮询重新读了历史", e)
	}
	if _, e := openQueue(a.queue.dir); e == nil {
		t.Fatal("重启未识别损坏记录")
	}
}
