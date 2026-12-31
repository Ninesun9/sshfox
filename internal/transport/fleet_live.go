//go:build livecheck

package transport

import (
	"context"
	"crypto/sha256"
	"fmt"
	"regexp"
	"time"
)

func (c *Client) UpgradeFleet(ctx context.Context, b, registry []byte) error {
	if len(b) < 1000000 {
		return fmt.Errorf("程序无效")
	}
	_, e := c.requestWithin(ctx, `set -eu
umask 077
cd /usr/local/bin
command -v python3 >/dev/null
test -f sshfox-controller
test -f /etc/sshfox-controller/model.json
tmp=$(mktemp .controller-XXXXXX)
trap 'rm -f "$tmp"' EXIT
cat > "$tmp"
test "$(sha256sum "$tmp" | cut -d ' ' -f1)" = "`+fmt.Sprintf("%x", sha256.Sum256(b))+`"
chmod 755 "$tmp"
mv "$tmp" sshfox-controller.next
`, string(b), 2*time.Minute)
	if e != nil {
		return e
	}
	if registry == nil {
		_, e = c.requestWithin(ctx, `set -eu
cd /usr/local/bin
cp -p sshfox-controller sshfox-controller.previous
trap 'mv sshfox-controller.previous sshfox-controller; systemctl restart sshfox-controller' EXIT
mv sshfox-controller.next sshfox-controller
systemctl restart sshfox-controller
sleep 2
systemctl is-active --quiet sshfox-controller
test -S /run/sshfox-controller/control
trap - EXIT`, "", 40*time.Second)
		return e
	}
	_, e = c.requestWithin(ctx, `set -eu
umask 077
cd /etc/sshfox-controller
f=/usr/local/bin/sshfox-controller
test ! -e model.json.before-v2
test ! -e "$f.before-v2"
python3 -c 'import sys,json
cfg=json.load(open("model.json"))
cfg["Fleet"]=json.load(sys.stdin)
with open("model.next","x") as out: json.dump(cfg,out)'
cp -p model.json model.json.before-v2
cp -p "$f" "$f.before-v2"
rollback(){ cp -p model.json.before-v2 model.json; cp -p "$f.before-v2" "$f.rollback"; mv "$f.rollback" "$f"; systemctl restart sshfox-controller; }
trap rollback EXIT
mv model.next model.json
mv "$f.next" "$f"
systemctl restart sshfox-controller
sleep 2
systemctl is-active --quiet sshfox-controller
test -S /run/sshfox-controller/control
test "$(find /run/sshfox-controller -name '*.pub' | wc -l)" = 5
trap - EXIT`, string(registry), 40*time.Second)
	return e
}
func (c *Client) FleetPublic(ctx context.Context, id string) (string, error) {
	if !regexp.MustCompile("^[0-9a-f]{32}$").MatchString(id) {
		return "", fmt.Errorf("编号无效")
	}
	return c.jobRequest(ctx, "cat /run/sshfox-controller/"+id+".pub", "")
}
func (c *Client) Enroll(ctx context.Context, pub string) (string, error) {
	if !regexp.MustCompile("^ssh-ed25519 [A-Za-z0-9+/]{68}$").MatchString(pub) {
		return "", fmt.Errorf("公钥格式错误")
	}
	return c.requestWithin(ctx, `set -eu
umask 022
d=/var/lib/sshfoxprobe
if getent passwd sshfoxprobe >/dev/null; then
 test "$(getent passwd sshfoxprobe | cut -d: -f6)" = "$d"
 test -f "$d/.managed-by-sshfox"
else
 test ! -e "$d"
 useradd --system --home-dir "$d" --no-create-home --shell /bin/sh --password '*' sshfoxprobe
 install -d -m 755 "$d" "$d/.ssh"
 touch "$d/.managed-by-sshfox"
fi
test "$(id -u sshfoxprobe)" != 0
cd "$d"
test "$(stat -c '%u:%a' .)" = "0:755"
test "$(stat -c '%u:%a' .ssh)" = "0:755"
cat > probe.new <<'SCRIPT'
#!/bin/sh
set -eu
export PATH=/usr/bin:/bin LC_ALL=C
case "$SSH_ORIGINAL_COMMAND" in
 sample) echo "$(nproc) $(cut -d' ' -f1 /proc/loadavg) $(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)" ;;
 sum) awk 'BEGIN{for(i=1;i<=10000;i++)s+=i;print s}' ;;
 even) awk 'BEGIN{for(i=2;i<=10000;i+=2)s+=i;print s}' ;;
 *) exit 126 ;;
esac
SCRIPT
chmod 755 probe.new
mv probe.new probe
printf '%s\n' 'restrict,command="/var/lib/sshfoxprobe/probe" `+pub+` sshfox-controller' >.ssh/key.new
chmod 644 .ssh/key.new
mv .ssh/key.new .ssh/authorized_keys
if command -v restorecon >/dev/null; then restorecon -R "$d"; fi
id sshfoxprobe`, "", 30*time.Second)
}

func (c *Client) ReadGEOEvidence(ctx context.Context, project, id string) (string, error) {
	valid := regexp.MustCompile("^[0-9a-f]{32}$")
	if !valid.MatchString(project) || !valid.MatchString(id) {
		return "", fmt.Errorf("编号错误")
	}
	return c.jobRequest(ctx, "cat /var/lib/sshfox-controller/reports/"+project+"/"+id+".json", "")
}
