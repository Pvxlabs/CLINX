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
python3 - <<'PY'
import json, os
path = os.path.expanduser("~/.gemini/config/hooks.json")
os.makedirs(os.path.dirname(path), exist_ok=True)
data = {}
if os.path.exists(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            loaded = json.load(f)
            if isinstance(loaded, dict):
                data = loaded
    except Exception:
        pass
cmd = "/bin/sh -c 'if [ -n \"${LOOP_HOOK_SINK:-}\" ]; then mkdir -p \"$(dirname \"$LOOP_HOOK_SINK\")\" 2>/dev/null; /usr/bin/env cat >> \"$LOOP_HOOK_SINK\"; printf \"\\n\" >> \"$LOOP_HOOK_SINK\"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf \"%s\\n\" \"{}\"'"
if "loop-task" not in data:
    data["loop-task"] = {
        "SessionStart": [{"type": "command", "command": cmd, "timeout": 10}],
        "Stop": [{"type": "command", "command": cmd, "timeout": 10}],
    }
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.chmod(path, 0o600)
    print("    installed loop-task hook in", path)
else:
    print("    loop-task hook already present in", path)
PY

echo "==> 2. Writing LaunchAgent plist: $PLIST"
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
        <string>imac</string>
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
    if [[ -S "$SOCK" ]] && python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1)
s.connect('$SOCK')
s.sendall(b'{\"tool\":\"ping\",\"args\":{}}\n')
resp = s.recv(1024).decode()
sys.exit(0 if '\"ok\":true' in resp else 1)
" 2>/dev/null; then
        echo "==> 4. Verified unsandboxed exec socket is live and responding to ping: $SOCK"
        ls -l "$SOCK"
        exit 0
    fi
    sleep 0.1
done

echo "WARNING: $SOCK did not respond to ping within 3s; check $DATA_DIR/loop-engine.stderr.log"
tail -n 20 "$DATA_DIR/loop-engine.stderr.log" || true
exit 1
