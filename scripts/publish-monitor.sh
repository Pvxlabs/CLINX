#!/usr/bin/env bash
# Publish a signed CLINX Monitor bundle to the P620 internal release channel.
#
# The client polls GET /v1/app/latest and downloads GET /v1/app/download, so the
# remote directory always contains exactly two fixed files:
#   CLINX-Monitor.zip
#   latest.json
#
# Usage: ./scripts/publish-monitor.sh ["更新说明"]
# Env:   CLINX_RELEASE_HOST (default p620)
#        CLINX_RELEASE_DIR  (default ~/.local/share/clinx/releases)
#        CLINX_SYNC_APPLICATIONS=1  optional /Applications/CLINX.app sync
#        CLINX_SKIP_APPLICATIONS_SYNC=1  never touch /Applications
set -euo pipefail

RELEASE_HOST="${CLINX_RELEASE_HOST:-p620}"
RELEASE_DIR="${CLINX_RELEASE_DIR:-~/.local/share/clinx/releases}"
NOTES="${1:-}"
SIGNING_IDENTITY="CLINX Monitor Local Development"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_NUM="$(date -u +%Y%m%d%H%M)"
SHORT_SHA="$(git -C "$ROOT" rev-parse --short HEAD)"
VERSION="$(date -u +%Y.%m.%d)-${SHORT_SHA}"
PUBLISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if ! command -v swift >/dev/null 2>&1; then
    echo "缺少 swift：请在 macOS 上运行本脚本。" >&2
    exit 1
fi

echo "==> 构建 CLINXMonitor (release) ${VERSION} / build ${BUILD_NUM}"
cd "$ROOT/MonitorApp"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BINARY="$ROOT/MonitorApp/.build/release/CLINXMonitor"
if [ ! -x "$BINARY" ]; then
    BINARY="$BIN_DIR/CLINXMonitor"
fi
if [ ! -x "$BINARY" ]; then
    echo "未找到 release 二进制：$BIN_DIR/CLINXMonitor" >&2
    exit 1
fi

APP="$ROOT/MonitorApp/.build/CLINX.app"
PLIST="$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [ ! -f "$PLIST" ]; then
    cp "$ROOT/MonitorApp/Info.plist" "$PLIST"
fi

set_plist() {
    local key="$1" value="$2"
    /usr/libexec/PlistBuddy -c "Set :${key} ${value}" "$PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :${key} string ${value}" "$PLIST"
}
set_plist "CFBundleVersion" "$BUILD_NUM"
set_plist "CFBundleShortVersionString" "$VERSION"
set_plist "CLINXBuildCommit" "$SHORT_SHA"

cp "$BINARY" "$APP/Contents/MacOS/CLINXMonitor"
chmod 755 "$APP/Contents/MacOS/CLINXMonitor"

echo "==> 签名"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGNING_IDENTITY"; then
    codesign --force --deep --sign "$SIGNING_IDENTITY" --timestamp=none "$APP"
else
    echo "未找到证书 \"$SIGNING_IDENTITY\"，使用 ad-hoc 签名。" >&2
    codesign --force --deep --sign - "$APP"
fi
codesign --verify --strict "$APP"

if [ "${CLINX_SKIP_APPLICATIONS_SYNC:-0}" != "1" ] && [ -d /Applications/CLINX.app ]; then
    if [ "${CLINX_SYNC_APPLICATIONS:-0}" = "1" ]; then
        echo "==> 同步更新 /Applications/CLINX.app"
        rm -rf /Applications/CLINX.app
        ditto "$APP" /Applications/CLINX.app
    else
        echo "提示：/Applications/CLINX.app 已存在；如需同步，设置 CLINX_SYNC_APPLICATIONS=1 后重跑。"
        echo "      客户端顶栏一键更新会替换其当前运行位置，无需手动操作。"
    fi
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/clinx-publish.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
TMP_ZIP="$TMP_DIR/CLINX-Monitor.zip"
LATEST="$TMP_DIR/latest.json"

echo "==> 打包"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$TMP_ZIP"
SHA256="$(shasum -a 256 "$TMP_ZIP" | awk '{print $1}')"
SIZE_BYTES="$(stat -f%z "$TMP_ZIP")"

NOTES="$NOTES" python3 - "$LATEST" "$VERSION" "$BUILD_NUM" "$SHORT_SHA" \
    "$SHA256" "$SIZE_BYTES" "$PUBLISHED_AT" <<'PY'
import json
import os
import sys

path, version, build, commit, sha256, size, published = sys.argv[1:8]
manifest = {
    "schema_version": "1",
    "version": version,
    "build": int(build),
    "commit": commit,
    "sha256": sha256,
    "size_bytes": int(size),
    "published_at": published,
    "notes": os.environ.get("NOTES", ""),
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(manifest, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY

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

REMOTE_ZIP="$REMOTE_DIR/.CLINX-Monitor.zip.$$"
REMOTE_LATEST="$REMOTE_DIR/.latest.json.$$"
scp -q "$TMP_ZIP" "$RELEASE_HOST:$REMOTE_ZIP"
scp -q "$LATEST" "$RELEASE_HOST:$REMOTE_LATEST"
ssh "$RELEASE_HOST" "mv -f \"$REMOTE_ZIP\" \"$REMOTE_DIR/CLINX-Monitor.zip\" && mv -f \"$REMOTE_LATEST\" \"$REMOTE_DIR/latest.json\""

echo
echo "已发布 CLINX Monitor"
echo "  版本:   $VERSION (build $BUILD_NUM)"
echo "  commit: $SHORT_SHA"
echo "  大小:   $SIZE_BYTES bytes"
echo "  SHA256: $SHA256"
echo "  远端:   $RELEASE_HOST:$REMOTE_DIR/"
