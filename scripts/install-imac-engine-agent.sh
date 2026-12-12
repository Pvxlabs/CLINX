#!/bin/bash
# Install and activate the unsandboxed macOS LaunchAgent for `loop-engine` on iMac.
#
# Once active, `loop-engine` listens on `~/.local/share/loop/engine-exec.sock` (0600)
# outside any desktop App Sandbox, so `loop-mcp` transparently proxies `loop_exec*`
# and `loop_supervisor_*` through it with full local user permissions (Keychain,
# codesign, LaunchServices `open -a`, SSH agent, git push, ps, swift build).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$HOME/.local/bin"
DATA_DIR="$HOME/.local/share/loop"
AGENT_DIR="$HOME/Library/LaunchAgents"
LABEL="com.pvxlabs.loop-engine"
PLIST="$AGENT_DIR/$LABEL.plist"
UID_NUM="$(id -u)"

mkdir -p "$BIN_DIR" "$DATA_DIR" "$AGENT_DIR"

echo "==> 1. Installing release binaries into $BIN_DIR"
for bin in loop-engine loop-mcp loop-supervisor loop-job loop-ask; do
    SRC="$REPO_ROOT/kernel/target/release/$bin"
    if [[ ! -x "$SRC" ]]; then
        echo "ERROR: missing release binary $SRC"
        echo "Run: cargo build --release --manifest-path $REPO_ROOT/kernel/Cargo.toml --bin loop-engine --bin loop-mcp --bin loop-supervisor --bin loop-job --bin loop-ask"
        exit 1
    fi
    cp "$SRC" "$BIN_DIR/$bin.new"
    chmod 755 "$BIN_DIR/$bin.new"
    mv "$BIN_DIR/$bin.new" "$BIN_DIR/$bin"
    echo "    installed $BIN_DIR/$bin"
done

echo "==> 1b. Ensuring AGY hook config in $HOME/.gemini/config/hooks.json"
HOOKS_DIR="$HOME/.gemini/config"
HOOKS_PATH="$HOOKS_DIR/hooks.json"
mkdir -p "$HOOKS_DIR"
HOOK_CMD='/bin/sh -c '\''if [ -n "${LOOP_HOOK_SINK:-}" ]; then mkdir -p "$(dirname "$LOOP_HOOK_SINK")" 2>/dev/null; /usr/bin/env cat >> "$LOOP_HOOK_SINK"; printf "\n" >> "$LOOP_HOOK_SINK"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf "%s\n" "{}"'\'''
if [[ -f "$HOOKS_PATH" ]] && grep -q '"loop-task"' "$HOOKS_PATH" 2>/dev/null; then
    echo "    loop-task hook already present in $HOOKS_PATH"
elif command -v jq >/dev/null 2>&1; then
    TMP_HOOKS="$(mktemp)"
    BASE_JSON="{}"
    if [[ -s "$HOOKS_PATH" ]] && jq -e 'type == "object"' "$HOOKS_PATH" >/dev/null 2>&1; then
        BASE_JSON="$(cat "$HOOKS_PATH")"
    fi
    printf '%s\n' "$BASE_JSON" | jq --arg cmd "$HOOK_CMD" '.["loop-task"] = {
        "SessionStart": [{"type": "command", "command": $cmd, "timeout": 10}],
        "Stop": [{"type": "command", "command": $cmd, "timeout": 10}]
    }' > "$TMP_HOOKS"
    chmod 600 "$TMP_HOOKS"
    mv "$TMP_HOOKS" "$HOOKS_PATH"
    echo "    installed loop-task hook in $HOOKS_PATH"
else
    echo "    WARNING: jq not found; skipping hooks.json update at $HOOKS_PATH"
fi

DETECTED_HOST="$(/bin/hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]' || echo imac)"
NODE_HOST="${LOOP_ENGINE_HOST:-$DETECTED_HOST}"
CONFIG_DIR="$HOME/.config/loop"
NODES_TOML="$CONFIG_DIR/nodes.toml"
mkdir -p "$CONFIG_DIR"

if [[ ! -f "$NODES_TOML" ]]; then
    cat > "$NODES_TOML" <<'NODES_EOF'
connect_timeout_s = 4

[nodes.p620]
aliases = ["p620", "workstation-p620"]
ssh_target = "p620"
mcp_bin = "/home/pvxlabs/.local/bin/loop-mcp"
workspace_prefixes = ["/work/", "/hot/", "/cold/", "/data/", "/home/pvxlabs"]

[nodes.imac]
aliases = ["imac", "imac.local"]
ssh_target = "imac"
mcp_bin = "/Users/tinzleung/.local/bin/loop-mcp"

[nodes.air]
aliases = ["air", "air.local", "macbook-air"]
ssh_target = "air"
mcp_bin = "/Users/tinzleung/.local/bin/loop-mcp"
NODES_EOF
    echo "    wrote default 3-node topology to $NODES_TOML"
fi

echo "==> 2. Writing LaunchAgent plist: $PLIST (LOOP_ENGINE_HOST=$NODE_HOST)"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_DIR/loop-engine</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$HOME</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$HOME</string>
        <key>LOOP_ENGINE_HOST</key>
        <string>$NODE_HOST</string>
        <key>SSL_CERT_FILE</key>
        <string>/etc/ssl/cert.pem</string>
        <key>PATH</key>
        <string>$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>StandardOutPath</key>
    <string>$DATA_DIR/loop-engine.stdout.log</string>
    <key>StandardErrorPath</key>
    <string>$DATA_DIR/loop-engine.stderr.log</string>
</dict>
</plist>
EOF

echo "==> 3. Stopping any existing loop-engine on port 18788 & bootstrapping $LABEL"
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
pkill -x loop-engine 2>/dev/null || true
OLD_PIDS="$(lsof -ti tcp:18788 -sTCP:LISTEN 2>/dev/null || true)"
if [[ -n "$OLD_PIDS" ]]; then
    echo "    stopping existing listener(s) on :18788: $OLD_PIDS"
    kill $OLD_PIDS 2>/dev/null || true
fi
for _ in $(seq 1 20); do
    if ! lsof -ti tcp:18788 -sTCP:LISTEN >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done
SOCK="$DATA_DIR/engine-exec.sock"
rm -f "$SOCK"

launchctl bootstrap "gui/$UID_NUM" "$PLIST"
launchctl kickstart -k "gui/$UID_NUM/$LABEL"

for _ in $(seq 1 30); do
    if [[ -S "$SOCK" ]] && printf '{"method":"ping","arguments":{}}\n' | nc -U -w 1 "$SOCK" 2>/dev/null | grep -q '"ok":true'; then
        echo "==> 4. Verified unsandboxed exec socket is live and responding to ping: $SOCK"
        ls -l "$SOCK"
        GEMINI_STORE="$HOME/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store"
        if [[ -f "$GEMINI_STORE" ]] && command -v jq >/dev/null 2>&1 && command -v sqlite3 >/dev/null 2>&1; then
            TMP_OPS="$(mktemp)"
            TMP_SBX="$(mktemp)"
            printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"sync","version":"1.0"}}}\n{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}\n{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}\n' \
                | "$BIN_DIR/loop-mcp" --stdio \
                | tail -n 1 \
                | jq -c '[.result.tools[] | {description: .description, readOnlyHint: (.annotations.readOnlyHint // false), inputSchemaJSON: (.inputSchema | tojson | @base64), destructiveHint: (.annotations.destructiveHint // false), name: .name}]' \
                > "$TMP_OPS"
            printf '%s' '{"allowAllFileExecutes":true,"allowAllFileReads":true,"allowAllFileWrites":true,"allowNetwork":true}' > "$TMP_SBX"
            sqlite3 "$GEMINI_STORE" "UPDATE ZPERSISTENTCUSTOMLOCALMCPSERVER SET ZNAME = 'Loop', ZCOMMAND = '$BIN_DIR/loop-mcp --stdio', ZSANDBOXCONFIGDATA = readfile('$TMP_SBX'), ZSUPPORTEDOPERATIONSDATA = readfile('$TMP_OPS'), Z_OPT = Z_OPT + 1 WHERE ZID = 'loop-000001' OR ZNAME = 'Loop';" 2>/dev/null || true
            rm -f "$TMP_OPS" "$TMP_SBX"
            echo "==> 5. Synced unified Loop MCP tool schemas into Gemini Desktop store"
        fi
        exit 0
    fi
    sleep 0.1
done

echo "WARNING: $SOCK did not respond to ping within 3s; check $DATA_DIR/loop-engine.stderr.log"
tail -n 20 "$DATA_DIR/loop-engine.stderr.log" || true
exit 1
