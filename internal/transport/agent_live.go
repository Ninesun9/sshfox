//go:build livecheck

package transport

import (
	"context"
	"crypto/sha256"
	"fmt"
	"strings"
	"time"
)

func (c *Client) AgentCheck(ctx context.Context) (string, error) {
	return c.jobRequest(ctx, `set -eu
uname -sm
systemctl --version | head -1
ssh -V 2>&1
command -v python3
command -v sha256sum
if test -e /etc/sshfox-controller; then echo existing; fi
id -u
cat /proc/1/comm
command -v systemd-run
command -v sha256sum
echo "$HOME"
if test -e "$HOME/.sshfox/bin/sshfox-controller"; then echo existing; fi`, "")
}

// 部署仅在显式验收构建中可用，拒绝覆盖已有版本。
func (c *Client) InstallAgent(ctx context.Context, data []byte, remove bool) error {
	digest := fmt.Sprintf("%x", sha256.Sum256(data))
	script := `set -eu
umask 077
test "$(uname -sm)" = "Linux x86_64"
test "$(id -u)" = 0
test "$(cat /proc/1/comm)" = systemd
command -v systemd-run >/dev/null
test ! -L "$HOME/.sshfox"
d="$HOME/.sshfox/bin"
test ! -L "$d"
mkdir -p "$d"
f="$d/sshfox-node-v1"
test ! -L "$f"
check(){ test "$(sha256sum "$1" | cut -d ' ' -f1)" = "` + digest + `"; }
`
	if remove {
		script += `check "$f" && rm -- "$f" && echo removed`
		data = nil
	} else {
		script += `if test ! -e "$f"; then
 tmp=$(mktemp "$d/.install.XXXXXX")
 trap 'rm -f -- "$tmp"' EXIT
 cat > "$tmp"
 check "$tmp"
 chmod 700 "$tmp"
 ln "$tmp" "$f"
fi
check "$f" && test -x "$f" && echo verified`
	}
	out, err := c.requestWithin(ctx, script, string(data), 2*time.Minute)
	if err != nil {
		return err
	}
	if strings.TrimSpace(out) != "verified" && strings.TrimSpace(out) != "removed" {
		return fmt.Errorf("未确认部署结果")
	}
	return nil
}

// 校验来自 Agent 的起止记录，防止把旧版 nohup 结果当作验收成功。
func (c *Client) AgentTimes(ctx context.Context, project, id string) (string, error) {
	if !validJob.MatchString(id) {
		return "", fmt.Errorf("编号无效")
	}
	return c.jobRequest(ctx, scopedScript(project, `cd "$HOME/.sshfox/jobs/`+id+`" && cat started finished`), "")
}
