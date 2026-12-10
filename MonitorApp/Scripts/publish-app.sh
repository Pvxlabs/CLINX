#!/usr/bin/env bash
# Publish a signed Loop.app bundle to the P620 internal release channel.
#
# The client polls GET /v1/app/latest and downloads GET /v1/app/download, so the
# remote directory always contains two fixed files:
#   Loop.zip (containing Loop.app)
#   latest.json
#
# Usage: ./MonitorApp/Scripts/publish-app.sh ["更新说明"]
# Env:   LOOP_RELEASE_HOST / LOOP_RELEASE_HOST (default p620)
#        LOOP_RELEASE_DIR / LOOP_RELEASE_DIR   (default ~/.local/share/loop/releases)
#        LOOP_SYNC_APPLICATIONS=1               sync /Applications/Loop.app
#        LOOP_SKIP_APPLICATIONS_SYNC=1          never touch /Applications
#        LOOP_SKIP_REMOTE_UPLOAD=1              build & optionally install locally without uploading
set -euo pipefail

RELEASE_HOST="${LOOP_RELEASE_HOST:-${LOOP_RELEASE_HOST:-p620}}"
RELEASE_DIR="${LOOP_RELEASE_DIR:-${LOOP_RELEASE_DIR:-~/.local/share/loop/releases}}"
NOTES="${1:-}"
SIGNING_IDENTITY="${LOOP_SIGNING_IDENTITY:-Loop Local Development}"

MONITOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$MONITOR_DIR/.." && pwd)"
BUILD_NUM="$(date -u +%Y%m%d%H%M)"
SHORT_SHA="$(git -C "$ROOT" rev-parse --short HEAD)"
VERSION="$(date -u +%Y.%m.%d)-${SHORT_SHA}"
PUBLISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if ! command -v swift >/dev/null 2>&1; then
    echo "缺少 swift：请在 macOS 上运行本脚本。" >&2
    exit 1
fi

echo "==> 构建 Loop (release) ${VERSION} / build ${BUILD_NUM}"
cd "$MONITOR_DIR"
swift build --disable-sandbox -c release
BIN_DIR="$(swift build --disable-sandbox -c release --show-bin-path)"
BINARY="$BIN_DIR/Loop"
if [ ! -x "$BINARY" ]; then
    BINARY="$MONITOR_DIR/.build/release/Loop"
fi
if [ ! -x "$BINARY" ]; then
    echo "未找到 release 二进制：$BIN_DIR/Loop" >&2
    exit 1
fi

APP="$MONITOR_DIR/.build/Loop.app"
rm -rf "$APP"
PLIST="$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$MONITOR_DIR/Info.plist" "$PLIST"
cp "$MONITOR_DIR/ThirdPartyNotices.txt" "$APP/Contents/Resources/ThirdPartyNotices.txt"

set_plist() {
    local key="$1" value="$2"
    /usr/libexec/PlistBuddy -c "Set :${key} ${value}" "$PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :${key} string ${value}" "$PLIST"
}
set_plist "CFBundleVersion" "$BUILD_NUM"
set_plist "CFBundleShortVersionString" "$VERSION"
set_plist "LOOPBuildCommit" "$SHORT_SHA"

cp "$BINARY" "$APP/Contents/MacOS/Loop"
chmod 755 "$APP/Contents/MacOS/Loop"

echo "==> 生成应用图标"
if swift "$MONITOR_DIR/Scripts/make-app-icon.swift" "$APP/Contents/Resources/AppIcon.icns"; then
    :
else
    echo "警告：应用图标生成失败，沿用默认图标。" >&2
fi

echo "==> 签名"
if security find-certificate -c "$SIGNING_IDENTITY" >/dev/null 2>&1; then
    codesign --force --deep --sign "$SIGNING_IDENTITY" --timestamp=none "$APP"
else
    echo "未找到证书 \"$SIGNING_IDENTITY\"，使用 ad-hoc 签名。" >&2
    codesign --force --deep --sign - "$APP"
fi
codesign --verify --strict "$APP"

SYNC_APPS="${LOOP_SYNC_APPLICATIONS:-${LOOP_SYNC_APPLICATIONS:-0}}"
SKIP_APPS="${LOOP_SKIP_APPLICATIONS_SYNC:-${LOOP_SKIP_APPLICATIONS_SYNC:-0}}"
if [ "$SKIP_APPS" != "1" ]; then
    if [ "$SYNC_APPS" = "1" ]; then
        echo "==> 同步更新 /Applications/Loop.app"
        rm -rf /Applications/Loop.app
        ditto "$APP" /Applications/Loop.app
    elif [ -d /Applications/Loop.app ]; then
        echo "提示：/Applications 下已存在应用；如需同步覆盖，设置 LOOP_SYNC_APPLICATIONS=1 后重跑。"
    fi
fi

if [ "${LOOP_SKIP_REMOTE_UPLOAD:-0}" = "1" ]; then
    echo "已完成本地构建：$APP"
    exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/loop-publish.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
TMP_ZIP="$TMP_DIR/Loop.zip"
LATEST="$TMP_DIR/latest.json"

echo "==> 打包"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$TMP_ZIP"
SHA256="$(shasum -a 256 "$TMP_ZIP" | awk '{print $1}')"
SIZE_BYTES="$(stat -f%z "$TMP_ZIP")"

NOTES="$NOTES" swift - "$LATEST" "$VERSION" "$BUILD_NUM" "$SHORT_SHA" \
    "$SHA256" "$SIZE_BYTES" "$PUBLISHED_AT" <<'SWIFT'
import Foundation

let args = CommandLine.arguments
let path = args[1]
let version = args[2]
let build = Int64(args[3]) ?? 0
let commit = args[4]
let sha256 = args[5]
let sizeBytes = Int64(args[6]) ?? 0
let publishedAt = args[7]
let notes = ProcessInfo.processInfo.environment["NOTES"] ?? ""

struct Manifest: Encodable {
    let schema_version: String
    let version: String
    let build: Int64
    let commit: String
    let sha256: String
    let size_bytes: Int64
    let published_at: String
    let notes: String
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
var data = try encoder.encode(Manifest(
    schema_version: "1",
    version: version,
    build: build,
    commit: commit,
    sha256: sha256,
    size_bytes: sizeBytes,
    published_at: publishedAt,
    notes: notes
))
data.append(0x0A)
try data.write(to: URL(fileURLWithPath: path), options: .atomic)
SWIFT

if [ "${LOOP_SKIP_LOCAL_RELEASE:-0}" != "1" ]; then
    LOCAL_RELEASE_DIR="${LOOP_LOCAL_RELEASE_DIR:-$HOME/.local/share/loop/releases}"
    mkdir -p "$LOCAL_RELEASE_DIR"
    cp "$TMP_ZIP" "$LOCAL_RELEASE_DIR/.Loop.zip.$$"
    cp "$LATEST" "$LOCAL_RELEASE_DIR/.latest.json.$$"
    mv -f "$LOCAL_RELEASE_DIR/.Loop.zip.$$" "$LOCAL_RELEASE_DIR/Loop.zip"
    mv -f "$LOCAL_RELEASE_DIR/.latest.json.$$" "$LOCAL_RELEASE_DIR/latest.json"
    echo "==> 已同步到本地发布通道: $LOCAL_RELEASE_DIR/"
fi

echo "==> 上传到 ${RELEASE_HOST}"
REMOTE_DIR_EXPR="${RELEASE_DIR/#\~/\$HOME}"
REMOTE_DIR="$(ssh "$RELEASE_HOST" "mkdir -p \"$REMOTE_DIR_EXPR\" && cd \"$REMOTE_DIR_EXPR\" && pwd" | tail -n 1)"
case "$REMOTE_DIR" in
    /*) ;;
    *)
        echo "无法解析远端发布目录：$RELEASE_DIR" >&2
        exit 1
        ;;
esac

REMOTE_ZIP="$REMOTE_DIR/.Loop.zip.$$"
REMOTE_LATEST="$REMOTE_DIR/.latest.json.$$"
scp -q "$TMP_ZIP" "$RELEASE_HOST:$REMOTE_ZIP"
scp -q "$LATEST" "$RELEASE_HOST:$REMOTE_LATEST"
ssh "$RELEASE_HOST" "mv -f \"$REMOTE_ZIP\" \"$REMOTE_DIR/Loop.zip\" && mv -f \"$REMOTE_LATEST\" \"$REMOTE_DIR/latest.json\""

echo
echo "已发布 Loop"
echo "  版本:   $VERSION (build $BUILD_NUM)"
echo "  commit: $SHORT_SHA"
echo "  大小:   $SIZE_BYTES bytes"
echo "  SHA256: $SHA256"
echo "  本地:   ${LOOP_LOCAL_RELEASE_DIR:-$HOME/.local/share/loop/releases}/"
echo "  远端:   $RELEASE_HOST:$REMOTE_DIR/"
