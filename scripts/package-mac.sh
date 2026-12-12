#!/usr/bin/env bash
# 打包 Mac 版 SSHFox：Developer ID 签名 → 公证 App → staple → 做 DMG → 签名 DMG → 公证 DMG → staple。
#
# 为什么不能直接用 Xcode「Run」出来的 App 打包：那是 Apple Development 证书签的，
# 只认开发者自己的设备；别人下载后 Gatekeeper 会报「Apple 无法验证…是否包含恶意软件」。
# 在 App Store 之外分发必须用 Developer ID Application 证书签名，并经过 Apple 公证。
#
# 一次性准备：
#   1. Xcode → Settings → Accounts → Manage Certificates → ＋ → Developer ID Application
#      （只有开发者账号的 Account Holder 能创建）
#   2. 在 appleid.apple.com 生成一个「App 专用密码」，然后保存公证凭据到钥匙串：
#        xcrun notarytool store-credentials sshfox-notary --apple-id <AppleID> --team-id F77N68HPKY
#
# 用法：
#   scripts/package-mac.sh                  # 完整流程，产物在 dist/SSHFox-<版本>.dmg
#   SKIP_NOTARIZE=1 scripts/package-mac.sh  # 只签名不公证（本机自测用，发给别人仍会被拦）
#   NOTARY_PROFILE=xxx scripts/package-mac.sh  # 换一个钥匙串里的公证凭据名
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TEAM_ID="F77N68HPKY"
SCHEME="SSHFoxMac"
APP_NAME="SSHFox"
NOTARY_PROFILE="${NOTARY_PROFILE:-sshfox-notary}"
SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"

BUILD_DIR="$ROOT/build/mac-release"
ARCHIVE="$BUILD_DIR/$APP_NAME.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
APP="$EXPORT_DIR/$APP_NAME.app"
DIST_DIR="$ROOT/dist"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31m错误：%s\033[0m\n' "$*" >&2; exit 1; }

# ---------- 前置检查 ----------
step "检查签名证书与公证凭据"
if ! security find-identity -v -p codesigning | grep -q "Developer ID Application:.*($TEAM_ID)"; then
  fail "钥匙串里没有 Team $TEAM_ID 的「Developer ID Application」证书。
在 Xcode → Settings → Accounts → Manage Certificates 里点 ＋ 创建（需要 Account Holder 权限）。
当前可用的签名身份：
$(security find-identity -v -p codesigning)"
fi
SIGN_IDENTITY="$(security find-identity -v -p codesigning | grep "Developer ID Application:.*($TEAM_ID)" | head -1 | sed -E 's/.*"(.*)"/\1/')"
echo "签名身份：$SIGN_IDENTITY"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  # history 只是一次无副作用的查询，用来确认凭据可用，免得构建十分钟后才发现
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || fail "公证凭据「$NOTARY_PROFILE」不可用。先运行：
  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <AppleID> --team-id $TEAM_ID"
fi

# ---------- 构建 ----------
if command -v xcodegen >/dev/null; then
  step "重新生成工程（mac/project.yml）"
  (cd "$ROOT/mac" && xcodegen generate)
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

step "Archive（Release）"
xcodebuild archive \
  -project "$ROOT/mac/SSHFoxMac.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates \
  | (command -v xcpretty >/dev/null && xcpretty || cat)

step "以 Developer ID 方式导出"
EXPORT_OPTIONS="$BUILD_DIR/ExportOptions.plist"
cat > "$EXPORT_OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>developer-id</string>
  <key>teamID</key>
  <string>$TEAM_ID</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>destination</key>
  <string>export</string>
</dict>
</plist>
EOF
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -exportPath "$EXPORT_DIR" \
  -allowProvisioningUpdates

[[ -d "$APP" ]] || fail "导出后没找到 $APP"

step "校验 App 签名"
codesign --verify --deep --strict --verbose=2 "$APP"
# 先存进变量再匹配：pipefail 下 `codesign | grep -q` 会因 grep 提前退出、codesign 收到 SIGPIPE 而误判失败
SIGN_INFO="$(codesign -dv --verbose=2 "$APP" 2>&1)"
[[ "$SIGN_INFO" == *"Authority=Developer ID Application"* ]] \
  || fail "导出的 App 不是 Developer ID 签名，检查 ExportOptions 与证书"
[[ "$SIGN_INFO" =~ flags=[^[:space:]]*runtime ]] \
  || fail "App 没开 Hardened Runtime，公证会被拒（mac/project.yml 里 ENABLE_HARDENED_RUNTIME）"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
DMG="$DIST_DIR/$APP_NAME-$VERSION.dmg"
echo "版本：$VERSION ($BUILD)"

# 公证一个文件并在失败时打印 Apple 返回的日志
notarize() {
  local file="$1"
  local out id status
  out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format plist)"
  id="$(/usr/libexec/PlistBuddy -c 'Print :id' /dev/stdin <<<"$out")"
  status="$(/usr/libexec/PlistBuddy -c 'Print :status' /dev/stdin <<<"$out")"
  echo "提交 ID：$id  状态：$status"
  if [[ "$status" != "Accepted" ]]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
    fail "公证未通过（$status），上面是 Apple 的日志"
  fi
}

# ---------- 公证 App ----------
# App 本身也要 staple：用户把它拖进「应用程序」后，离线首次打开也能通过校验。
if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  step "公证 App（通常几分钟）"
  ZIP="$BUILD_DIR/$APP_NAME.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  xcrun stapler staple "$APP"
fi

# ---------- DMG ----------
step "制作 DMG"
STAGE="$BUILD_DIR/dmg"
rm -rf "$STAGE" && mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"

step "签名 DMG"
codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  step "公证 DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"

  step "Gatekeeper 最终检查"
  spctl -a -vv -t open --context context:primary-signature "$DMG"
  spctl -a -vv -t exec "$APP"
fi

step "完成"
echo "$DMG"
[[ "$SKIP_NOTARIZE" == "1" ]] && echo "（未公证：发给别人仍会被 Gatekeeper 拦下）"
exit 0
