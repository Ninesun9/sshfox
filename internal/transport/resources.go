package transport

import (
	"bytes"
	"context"
	"errors"
	"math"
	"strconv"
	"strings"
	"time"
)

// 每次只在独立通道执行固定的只读命令，不向终端注入按键。
const probe = `export LC_ALL=C
awk 'END{print NR==0 ? "invalid" : $1}' /proc/loadavg
awk '/^cpu[0-9]+ /{n++} END{print n+0}' /proc/stat
awk '/^MemAvailable:/{print $2}' /proc/meminfo
df -Pk / | awk 'NR==2{print $4}'
awk '/^cpu /{printf "cpu %.0f %.0f\n",$2+$3+$4+$5+$6+$7+$8+$9,$5+$6}' /proc/stat
awk -F: 'NR>2 && $1 !~ /^[ ]*lo$/ {split($2,a," ");rx+=a[1];tx+=a[9]} END{printf "net %.0f %.0f\n",rx,tx}' /proc/net/dev
if command -v nvidia-smi >/dev/null && command -v timeout >/dev/null; then
 timeout 3 nvidia-smi --query-gpu=index,utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null | awk -F, '{print "gpu",$1,$2,$3,$4}'
fi
true`

type counters struct {
	at                  time.Time
	total, idle, rx, tx float64
	net                 bool
}
type GPU struct {
	Index int     `json:"index"`
	Usage float64 `json:"usage"`
	Used  float64 `json:"used"`
	Total float64 `json:"total"`
}
type Resources struct {
	CPU       *float64 `json:"cpu"`
	Down      *float64 `json:"down"`
	Up        *float64 `json:"up"`
	GPUs      []GPU    `json:"gpus"`
	Load      float64  `json:"load"`
	Cores     int      `json:"cores"`
	MemoryKiB int64    `json:"memoryKiB"`
	DiskKiB   int64    `json:"diskKiB"`
}

type limitedOutput struct {
	buf bytes.Buffer
	max int
}

func (b *limitedOutput) Write(p []byte) (int, error) {
	limit := b.max
	if limit == 0 {
		limit = 8192
	}
	if len(p)+b.buf.Len() > limit {
		return 0, errors.New("响应过长")
	}
	return b.buf.Write(p)
}

func parseResources(raw string) (Resources, error) {
	bad := errors.New("无法读取 Linux 资源指标")
	f := strings.Fields(raw)
	if len(f) != 4 {
		return Resources{}, bad
	}
	load, e1 := strconv.ParseFloat(f[0], 64)
	cores, e2 := strconv.ParseInt(f[1], 10, 32)
	mem, e3 := strconv.ParseUint(f[2], 10, 53)
	disk, e4 := strconv.ParseUint(f[3], 10, 53)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || cores < 1 || load < 0 || math.IsNaN(load) || math.IsInf(load, 0) {
		return Resources{}, bad
	}
	return Resources{Load: load, Cores: int(cores), MemoryKiB: int64(mem), DiskKiB: int64(disk)}, nil
}

func (c *Client) Sample(parent context.Context) (Resources, error) {
	if !c.sampling.TryLock() {
		return Resources{}, errors.New("上次采集尚未完成")
	}
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	type result struct {
		data Resources
		err  error
	}
	done := make(chan result, 1)
	go func() {
		var response result
		defer func() { c.sampling.Unlock(); done <- response }()
		s, err := c.ssh.NewSession()
		if err != nil {
			response = result{err: errors.New("无法创建监控通道")}
			return
		}
		defer s.Close()
		if ctx.Err() != nil {
			response.err = ctx.Err()
			return
		}
		stop := context.AfterFunc(ctx, func() { s.Close() })
		defer stop()
		var out limitedOutput
		s.Stdout = &out
		if s.Run(probe) != nil {
			response = result{err: errors.New("采集失败，请检查执行权限")}
			return
		}
		data, err := c.decode(out.buf.String(), time.Now())
		response = result{data, err}
	}()
	select {
	case r := <-done:
		return r.data, r.err
	case <-ctx.Done():
		return Resources{}, ErrSampleTimeout
	}
}

func (c *Client) decode(raw string, now time.Time) (Resources, error) {
	lines := strings.Split(strings.TrimSpace(raw), "\n")
	if len(lines) < 4 {
		return parseResources(raw)
	}
	r, err := parseResources(strings.Join(lines[:4], " "))
	if err != nil {
		return r, err
	}
	next := counters{at: now}
	for _, line := range lines[4:] {
		f := strings.Fields(line)
		if len(f) < 3 || len(f) > 5 {
			continue
		}
		var v [4]float64
		valid := true
		for i, x := range f[1:] {
			n, e := strconv.ParseUint(x, 10, 53)
			if e != nil {
				valid = false
				break
			}
			v[i] = float64(n)
		}
		if !valid {
			continue
		}
		switch f[0] {
		case "cpu":
			if v[0] >= v[1] {
				next.total, next.idle = v[0], v[1]
			}
		case "net":
			next.rx, next.tx, next.net = v[0], v[1], true
		case "gpu":
			if len(f) == 5 && v[1] <= 100 && v[2] <= v[3] && v[3] > 0 {
				r.GPUs = append(r.GPUs, GPU{int(v[0]), v[1], v[2], v[3]})
			}
		}
	}
	prev := c.previous
	c.previous = next
	dt := now.Sub(prev.at).Seconds()
	if dt > 0 && dt <= 30 {
		total, idle := next.total-prev.total, next.idle-prev.idle
		if prev.total > 0 && total > 0 && idle >= 0 && idle <= total {
			usage := 100 * (total - idle) / total
			r.CPU = &usage
		}
		if next.net && prev.net && next.rx >= prev.rx && next.tx >= prev.tx {
			down, up := (next.rx-prev.rx)/dt, (next.tx-prev.tx)/dt
			r.Down, r.Up = &down, &up
		}
	}
	return r, nil
}

var ErrSampleTimeout = errors.New("采集超时或会话已关闭")
