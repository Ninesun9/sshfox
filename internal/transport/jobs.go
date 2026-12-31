package transport

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"sshfoxwin/internal/domain"
	"strings"
	"time"
)

var validJob = regexp.MustCompile("^[a-zA-Z0-9-]{1,64}$")

func quoteDir(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }

func (c *Client) jobRequest(parent context.Context, script, input string) (string, error) {
	return c.requestWithin(parent, script, input, 15*time.Second)
}
func (c *Client) requestWithin(parent context.Context, script, input string, limit time.Duration) (string, error) {
	ctx, cancel := context.WithTimeout(parent, limit)
	defer cancel()
	type result struct {
		value string
		err   error
	}
	ch := make(chan result, 1)
	go func() {
		s, e := c.ssh.NewSession()
		if e != nil {
			ch <- result{"", e}
			return
		}
		defer s.Close()
		if ctx.Err() != nil {
			return
		}
		stop := context.AfterFunc(ctx, func() { s.Close() })
		defer stop()
		var out limitedOutput
		s.Stdin = strings.NewReader(input)
		s.Stdout = &out
		err := s.Run(script)
		ch <- result{out.buf.String(), err}
	}()
	select {
	case <-ctx.Done():
		return "", errors.New("请求中断，请刷新远端记录，避免重复提交")
	case r := <-ch:
		return r.value, r.err
	}
}

// 保持 Swift 作业目录结构。命令经标准输入传入，只在远端由用户指定的账号运行。
func launchScript(id, dir string) string {
	return `set -eu
umask 077
cd ` + quoteDir(dir) + `
if test -f "$HOME/.sshfox/bin/sshfox-node-v1"; then
 exec "$HOME/.sshfox/bin/sshfox-node-v1" submit "${SSHFOX_SCOPE:-}" "` + id + `"
fi
command -v nohup >/dev/null
d="$HOME/.sshfox/jobs/` + id + `"
mkdir -p "$HOME/.sshfox/jobs"
mkdir "$d"
cat > "$d/command.sh"
nohup sh -c 'd=$1; sh "$d/command.sh"; code=$?; echo "$code" > "$d/exit-code"' sh "$d" </dev/null > "$d/stdout.log" 2>&1 &
echo "$!" > "$d/pid"
echo "` + id + `"`
}

// 个人空间沿用原目录，项目路径仅使用本机生成的固定编号。
func scopedScript(project, script string) string {
	if project == "" {
		return script
	}
	if !validJob.MatchString(project) {
		return "exit 1"
	}
	return strings.ReplaceAll(script, "$HOME/.sshfox/jobs", "$HOME/.sshfox/projects/"+project+"/jobs")
}
func (c *Client) LaunchJob(ctx context.Context, project, dir, cmd string) (string, error) {
	if !strings.HasPrefix(dir, "/") || strings.ContainsAny(dir, "\x00\r\n") || len(dir) > 4096 || strings.ContainsRune(cmd, 0) || strings.TrimSpace(cmd) == "" || len(cmd) > 65536 {
		return "", errors.New("需要绝对工作目录和有效的 Shell 命令")
	}
	id := domain.NewID()
	out, e := c.jobRequest(ctx, scopedScript(project, "SSHFOX_SCOPE="+quoteDir(project)+"\n"+launchScript(id, dir)), cmd+"\n")
	if e != nil || strings.TrimSpace(out) != id {
		return "", fmt.Errorf("未确认作业 %s，请核对目录与权限并刷新记录，勿重复提交", id)
	}
	return id, nil
}

const listScript = `cd "$HOME/.sshfox/jobs" 2>/dev/null || exit 0
ls -1t | head -n 90 | while IFS= read -r id; do
 test -d "$id" || continue
 case "$id" in *[!A-Za-z0-9-]*) continue;; esac
 d="./$id"
 status=unknown
 if test -f "$d/exit-code"; then
  code=$(head -c 4 "$d/exit-code")
  case "$code" in 0) status=done;; ''|*[!0-9]*) ;; *) status=failed-$code;; esac
 elif test -f "$d/pid"; then
  pid=$(head -c 12 "$d/pid")
  case "$pid" in ''|0|*[!0-9]*) ;; *) kill -0 "$pid" 2>/dev/null && status=running;; esac
 fi
 echo "$id $status"
done`

func (c *Client) ListJobs(ctx context.Context, project string) (map[string]string, error) {
	out, err := c.jobRequest(ctx, scopedScript(project, listScript), "")
	if err != nil {
		return nil, err
	}
	result := map[string]string{}
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) == 2 && validJob.MatchString(f[0]) {
			result[f[0]] = f[1]
		}
	}
	return result, nil
}
func (c *Client) JobOutput(ctx context.Context, project, id string) (string, error) {
	if !validJob.MatchString(id) {
		return "", errors.New("作业编号无效")
	}
	return c.jobRequest(ctx, scopedScript(project, `tail -c 8000 "$HOME/.sshfox/jobs/`+id+`/stdout.log"`), "")
}
