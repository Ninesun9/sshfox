package controller

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"sshfoxwin/internal/domain"
	"sshfoxwin/internal/transport"
)

// 启动时重建摘要与待执行索引。队列锁只覆盖状态变化，网络和模型请求不持锁。
type queue struct {
	mu      sync.Mutex
	dir     string
	recent  map[string][]summary
	pending map[string]summary
}
type record struct {
	Task       task
	State, Log string
	Created    int64
	// 本期转入运行态前同时保存下期编号和时间，重启只补建同一个编号。
	NextID string `json:",omitempty"`
	NextAt int64  `json:",omitempty"`
}
type summary struct {
	ID, State, Title string
	At               int64
	Weekly           bool
	Created          int64
	project          string
}

func openQueue(dir string) (*queue, error) {
	q := &queue{dir: dir, recent: map[string][]summary{}, pending: map[string]summary{}}
	files, e := os.ReadDir(dir)
	if e != nil {
		return nil, e
	}
	var running []record
	for _, f := range files {
		id, ok := strings.CutSuffix(f.Name(), ".json")
		if !ok || !valid.MatchString(id) {
			continue
		}
		r, e := q.get(id)
		if e != nil {
			return nil, e
		}
		if r.State == "running" {
			running = append(running, r)
			continue
		}
		// 兼容旧版本留下的取消标记。
		if r.State == "queued" {
			if _, err := os.Stat(filepath.Join(dir, id+".stop")); err == nil {
				r.State = "cancelled"
				if e = q.put(r); e != nil {
					return nil, e
				}
				continue
			} else if !os.IsNotExist(err) {
				return nil, err
			}
		}
		q.index(r)
	}
	for _, r := range running {
		if e = q.ensureNext(r); e != nil {
			return nil, e
		}
		r.State = "unknown"
		r.Log += "服务重启，未重复执行。"
		if e = q.put(r); e != nil {
			return nil, e
		}
	}
	return q, nil
}
func (q *queue) index(r record) {
	j := r.Task
	title := []rune(strings.Join(strings.Fields(j.Goal), " "))
	row := summary{j.ID, r.State, string(title[:min(24, len(title))]), j.At, j.Weekly, r.Created, j.Project}
	delete(q.pending, j.ID)
	if r.State == "queued" {
		q.pending[j.ID] = row
		return
	}
	rows := q.recent[j.Project]
	for i, v := range rows {
		if v.ID == j.ID {
			rows = append(rows[:i], rows[i+1:]...)
			break
		}
	}
	rows = append(rows, row)
	sort.Slice(rows, func(i, k int) bool { return rows[i].Created > rows[k].Created })
	q.recent[j.Project] = rows[:min(16, len(rows))]
}
func (q *queue) put(r record) error {
	b, e := json.Marshal(r)
	if e != nil {
		return e
	}
	p := filepath.Join(q.dir, r.Task.ID+".json")
	if e = os.WriteFile(p+".tmp", b, 0600); e != nil {
		return e
	}
	if e = os.Rename(p+".tmp", p); e != nil {
		return e
	}
	q.index(r)
	return nil
}
func (q *queue) get(id string) (r record, e error) {
	if !valid.MatchString(id) {
		return r, errors.New("任务编号无效")
	}
	b, e := os.ReadFile(filepath.Join(q.dir, id+".json"))
	if e != nil {
		return r, e
	}
	if json.Unmarshal(b, &r) != nil || r.Task.ID != id || !valid.MatchString(r.Task.Project) {
		return record{}, fmt.Errorf("任务记录无效 %s", id)
	}
	return r, nil
}
func (q *queue) rows(project string, plansOnly bool) []summary {
	rows := []summary{}
	for _, v := range q.pending {
		if v.project != project {
			continue
		}
		if plansOnly {
			if v.At == 0 {
				continue
			}
			v.Title = "待执行计划"
		}
		rows = append(rows, v)
	}
	sort.Slice(rows, func(i, k int) bool { return rows[i].Created > rows[k].Created })
	if !plansOnly {
		rows = append(rows, q.recent[project]...)
	}
	return rows[:min(16, len(rows))]
}
func (q *queue) ensureNext(r record) error {
	if r.NextID == "" {
		return nil
	}
	if !r.Task.Weekly || r.NextAt <= r.Task.At || !valid.MatchString(r.NextID) {
		return errors.New("后续计划无效")
	}
	next := r.Task
	next.ID, next.At = r.NextID, r.NextAt
	existing, e := q.get(next.ID)
	if os.IsNotExist(e) {
		return q.put(record{Task: next, State: "queued", Created: time.Now().UnixNano()})
	}
	if e != nil {
		return e
	}
	if existing.Task.Project != next.Project || existing.Task.At != next.At || existing.Task.Goal != next.Goal {
		return errors.New("后续计划编号冲突")
	}
	return nil
}
func (q *queue) claim(now time.Time) (record, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	var first summary
	for _, row := range q.pending {
		if row.At > now.Unix() || now.Sub(time.Unix(0, row.Created)) < 12*time.Second {
			continue
		}
		if first.ID == "" || row.Created < first.Created {
			first = row
		}
	}
	if first.ID == "" {
		return record{}, nil
	}
	r, e := q.get(first.ID)
	if e != nil {
		return record{}, e
	}
	if r.State != "queued" {
		return record{}, errors.New("任务状态已变化")
	}
	if r.Task.Weekly {
		const week = 7 * 86400
		r.NextID = domain.NewID()
		r.NextAt = r.Task.At + ((now.Unix()-r.Task.At)/week+1)*week
	}
	r.State = "running"
	if e = q.put(r); e != nil {
		return record{}, e
	}
	if e = q.ensureNext(r); e != nil {
		return record{}, e
	}
	return r, nil
}
func (a *controller) handle(c net.Conn) {
	c.SetDeadline(time.Now().Add(5 * time.Second))
	var j task
	if json.NewDecoder(io.LimitReader(c, transport.MaxFleetRequest)).Decode(&j) != nil || !valid.MatchString(j.Project) {
		return
	}
	// 单管理员管理通道只能按注册项目取消和列出计划。无执行授权时不返回目标、日志和节点指标。
	if _, ok := a.Grants[j.Project]; !ok {
		return
	}
	if j.Mode != "plans" && j.Mode != "cancel" && len(a.visible(j, true)) == 0 {
		return
	}
	result := a.query(j)
	if result == nil {
		return
	}
	b, e := json.Marshal(result)
	if e != nil {
		return
	}
	if len(b) > transport.MaxFleetResponse {
		b = []byte(`{"Error":"总管响应超过 1 MiB，请缩小范围或从服务器读取归档"}`)
	}
	c.Write(b)
}
func (a *controller) query(j task) any {
	q := a.queue
	q.mu.Lock()
	defer q.mu.Unlock()
	if j.Mode == "plans" {
		return map[string]any{"nodes": map[string]beat{}, "jobs": q.rows(j.Project, true), "plansOnly": true}
	}
	if j.Mode == "status" {
		return map[string]any{"nodes": a.visible(j, false), "jobs": q.rows(j.Project, false)}
	}
	if !valid.MatchString(j.ID) {
		return nil
	}
	r, e := q.get(j.ID)
	if e != nil && !os.IsNotExist(e) {
		return nil
	}
	if e == nil && r.Task.Project != j.Project {
		return nil
	}
	if j.Mode == "cancel" && e == nil && r.Task.At > 0 {
		if r.State == "cancelled" {
			return j.ID
		}
		if r.State == "queued" {
			r.State = "cancelled"
			if q.put(r) == nil {
				return j.ID
			}
		}
		return nil
	}
	if j.Mode == "report" && e == nil && r.State == "done" {
		b, err := os.ReadFile(filepath.Join(q.dir, "reports", j.Project, j.ID+".md"))
		if err == nil {
			return string(b)
		}
		return nil
	}
	if j.Mode == "read" && e == nil {
		return map[string]string{"log": r.Task.Goal + "\n" + r.Log, "state": r.State}
	}
	if j.Mode != "submit" || len(j.Goal) > 1200 || strings.TrimSpace(j.Goal) == "" {
		return nil
	}
	kind := transport.FleetKind(j.Goal)
	if j.Kind != "" && j.Kind != kind {
		return nil
	}
	j.Kind = kind
	if j.At < 0 || j.At > time.Now().AddDate(1, 0, 0).Unix() || j.Weekly && (j.At == 0 || kind != "geo") {
		return nil
	}
	if e == nil {
		if r.Task.At == j.At && r.Task.Weekly == j.Weekly && r.Task.Goal == j.Goal {
			return j.ID
		}
		return nil
	}
	pending := 0
	for _, row := range q.pending {
		if row.project == j.Project {
			pending++
		}
	}
	if pending >= 8 {
		return map[string]string{"Error": "项目已有 8 个排队任务，请先处理已有计划"}
	}
	if q.put(record{Task: j, State: "queued", Created: time.Now().UnixNano()}) == nil {
		return j.ID
	}
	return nil
}
func (a *controller) loop() {
	for {
		time.Sleep(2 * time.Second)
		r, e := a.queue.claim(time.Now())
		if e != nil {
			// 持久化失败时暂停派发，由服务管理器重启并核对下一期。
			fmt.Fprintln(os.Stderr, "队列写入失败，停止派发", e)
			os.Exit(7)
		}
		if r.Task.ID == "" {
			continue
		}
		log := func(msg string, args ...any) {
			r.Log += time.Now().UTC().Format(time.RFC3339) + " " + fmt.Sprintf(msg, args...) + "\n"
			a.queue.mu.Lock()
			defer a.queue.mu.Unlock()
			if err := a.queue.put(r); err != nil {
				fmt.Fprintln(os.Stderr, "保存执行记录失败", err)
				os.Exit(7)
			}
		}
		log("总管已开始 · %s", a.Model)
		if a.execute(r.Task, log) {
			r.State = "done"
			if transport.FleetKind(r.Task.Goal) == "inspect" {
				log("资源分析完成，未执行计算")
			} else {
				log("核验通过")
			}
		} else {
			r.State = "failed"
			log("任务未完成，请检查上方记录")
		}
	}
}
