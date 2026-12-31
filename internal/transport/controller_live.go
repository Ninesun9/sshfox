//go:build livecheck

package transport

import (
	"context"
	"crypto/sha256"
	"fmt"
	"regexp"
	"strings"
	"time"
)

const unit = `[Unit]
Description=SSHFox project controller
After=network-online.target
[Service]
DynamicUser=yes
RuntimeDirectory=sshfox-controller
RuntimeDirectoryMode=0700
StateDirectory=sshfox-controller
StateDirectoryMode=0700
UMask=0077
StandardInput=file:/etc/sshfox-controller/model.json
ExecStart=/usr/local/bin/sshfox-controller
Restart=on-failure
RestartSec=15
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
LimitCORE=0
MemoryMax=128M
[Install]
WantedBy=multi-user.target
`

func (c *Client) PutController(ctx context.Context, b, config []byte) error {
	_, e := c.requestWithin(ctx, `set -eu
umask 077
f=/usr/local/bin/sshfox-controller
test ! -e /etc/sshfox-controller
test ! -e /etc/systemd/system/sshfox-controller.service
tmp=$(mktemp /usr/local/bin/.sshfox.XXXXXX)
trap 'rm -f "$tmp"' EXIT
cat > "$tmp"
test "$(sha256sum "$tmp" | cut -d ' ' -f1)" = "`+fmt.Sprintf("%x", sha256.Sum256(b))+`"
chmod 755 "$tmp"
if test -e "$f"; then cmp "$f" "$tmp"; else ln "$tmp" "$f"; fi`, string(b), 2*time.Minute)
	if e != nil {
		return e
	}
	_, e = c.requestWithin(ctx, `set -eu
umask 077
mkdir /etc/sshfox-controller
cat >/etc/sshfox-controller/model.json
chmod 600 /etc/sshfox-controller/model.json
set -C
cat >/etc/systemd/system/sshfox-controller.service <<'UNIT'
`+unit+`UNIT
chmod 644 /etc/systemd/system/sshfox-controller.service
systemctl daemon-reload
systemctl enable --now sshfox-controller
`, string(config), 40*time.Second)
	return e
}
func (c *Client) ControllerState(ctx context.Context, rotate bool) (string, error) {
	cmd := ""
	if rotate {
		cmd = "systemctl restart sshfox-controller; sleep 1;"
	}
	return c.jobRequest(ctx, cmd+`systemctl is-active sshfox-controller; systemctl is-enabled sshfox-controller; stat -c '%a %U' /etc/sshfox-controller/model.json; systemctl show -p MainPID -p Result sshfox-controller; cat /run/sshfox-controller/lease.pub`, "")
}

const worker = `#!/bin/sh
set -eu
export PATH=/usr/bin:/bin LC_ALL=C
case "$SSH_ORIGINAL_COMMAND" in
 sample) echo "$(nproc) $(cut -d' ' -f1 /proc/loadavg) $(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)" ;;
 busy) exit 75 ;;
 sum) awk 'BEGIN{for(i=1;i<=10000;i++)s+=i;print s}' ;;
 even) awk 'BEGIN{for(i=2;i<=10000;i+=2)s+=i;print s}' ;;
 *) exit 126 ;;
esac
`

func (c *Client) TrialLease(ctx context.Context, pub string, remove bool) (string, error) {
	if !regexp.MustCompile("^ssh-ed25519 [A-Za-z0-9+/]{68}$").MatchString(pub) {
		return "", fmt.Errorf("无效公钥")
	}
	tag := fmt.Sprintf("sshfox-test-%x", sha256.Sum256([]byte(pub)))[:30]
	pre := `set -eu
umask 077
test ! -L /root/.ssh
cd /root/.ssh
test -f authorized_keys
test ! -L authorized_keys
f=/root/.sshfox/bin/` + tag + `
`
	if remove {
		return c.jobRequest(ctx, pre+`sed -i '/ `+tag+`$/d' authorized_keys
if grep -Fq ' `+tag+`' authorized_keys; then exit 1; fi
if test -f "$f"; then test "$(sha256sum "$f" | cut -d ' ' -f1)" = "`+fmt.Sprintf("%x", sha256.Sum256([]byte(worker)))+`" && rm -- "$f"; fi
echo cleared`, "")
	}
	return c.jobRequest(ctx, pre+`set -C
cat > "$f"
chmod 700 "$f"
end=$(date -u -d '+20 minutes' +%Y%m%d%H%M%SZ)
printf '\nrestrict,expiry-time="%s",command="%s" `+strings.TrimSpace(pub)+` `+tag+`\n' "$end" "$f" >> authorized_keys
echo "$end"`, worker)
}
