#!/bin/sh
# 对真实 SSH 服务器跑 SFTP / 公共文件夹集成测试(tests/SSHFoxTests/SFTPIntegrationTests.swift)。
#
# 在本机起一个临时 sshd:只监听 127.0.0.1、只认一把临时生成的密钥、不改任何系统设置,
# 跑完即停。它只能登录当前用户,测试只在家目录下一个随机命名的目录里读写,结束时删掉。
#
# 用法:在仓库根目录执行 ./tests/run_sftp_integration.sh [端口,默认 2222]
# 需要先在 mac/ 里 xcodegen generate。服务端是 macOS 自带的 sftp-server;Linux 服务器上的表现
# 仍需在真机上用 App 验证(AGENTS.md 下一步 3c)。
set -eu
cd "$(dirname "$0")/.."
PORT="${1:-2222}"
DIR=$(mktemp -d)
cleanup() {
  [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
  rm -rf "$DIR"
}
trap cleanup EXIT INT TERM

ssh-keygen -q -t ed25519 -N '' -f "$DIR/hostkey"
ssh-keygen -q -t ed25519 -N '' -f "$DIR/clientkey"
cp "$DIR/clientkey.pub" "$DIR/authorized_keys"
chmod 600 "$DIR/authorized_keys"
SFTP_SERVER=/usr/libexec/sftp-server
[ -x "$SFTP_SERVER" ] || SFTP_SERVER=/usr/lib/openssh/sftp-server
cat > "$DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/hostkey
AuthorizedKeysFile $DIR/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
StrictModes no
UsePAM no
PidFile $DIR/sshd.pid
Subsystem sftp $SFTP_SERVER
EOF
/usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
sleep 1

TEST_RUNNER_SSHFOX_IT_HOST=127.0.0.1 \
TEST_RUNNER_SSHFOX_IT_PORT="$PORT" \
TEST_RUNNER_SSHFOX_IT_USER="$(id -un)" \
TEST_RUNNER_SSHFOX_IT_KEY="$DIR/clientkey" \
TEST_RUNNER_SSHFOX_IT_HOSTKEY="$(cut -d' ' -f1-2 "$DIR/hostkey.pub")" \
xcodebuild -project mac/SSHFoxMac.xcodeproj -scheme SSHFoxMac -destination 'platform=macOS' \
  -only-testing:SSHFoxMacTests/SFTPIntegrationTests test 2>&1 \
  | grep -E "error:|Test Case .*(passed|failed|skipped)|XCTAssert|Executed|TEST (SUCCEEDED|FAILED)"
