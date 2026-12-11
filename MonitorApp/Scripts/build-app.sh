#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
signing_identity="${LOOP_SIGNING_IDENTITY:-Loop Local Development}"
if ! security find-certificate -c "$signing_identity" >/dev/null 2>&1; then
    echo 'Missing signing certificate. Run Scripts/setup-local-signing.sh once, or set LOOP_SIGNING_IDENTITY.' >&2
    exit 1
fi
swift build -c release
binary_dir="$(swift build -c release --show-bin-path)"
app_dir="$PWD/.build/Loop.app"
rm -rf "$PWD/.build/Loop.app"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources" "$app_dir/Contents/Helpers"
cp "$binary_dir/Loop" "$app_dir/Contents/MacOS/Loop"
cp Info.plist "$app_dir/Contents/Info.plist"
build_num="${LOOP_BUILD_NUM:-$(date -u +%Y%m%d%H%M)}"
short_sha="${LOOP_SHORT_SHA:-$(git -C .. rev-parse --short HEAD 2>/dev/null || echo dev)}"
version="${LOOP_VERSION:-$(date -u +%Y.%m.%d)-${short_sha}}"
set_plist() {
    /usr/libexec/PlistBuddy -c "Set :$1 $2" "$app_dir/Contents/Info.plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$app_dir/Contents/Info.plist"
}
set_plist "CFBundleVersion" "$build_num"
set_plist "CFBundleShortVersionString" "$version"
set_plist "LOOPBuildCommit" "$short_sha"
cp ThirdPartyNotices.txt "$app_dir/Contents/Resources/ThirdPartyNotices.txt"

# Provider protocol, paired Node TLS/IPC, routing scope and request ledger run in Rust on this Mac.
# Build for the same native architecture as the Swift application; never copy
# a Linux release executable or inherit a stale helper from a previous bundle.
provider_target=$(rustc -vV | sed -n 's/^host: //p')
case "$provider_target" in
    aarch64-apple-darwin|x86_64-apple-darwin) ;;
    *) echo 'A native macOS Rust toolchain is required to build the Provider helper.' >&2; exit 1 ;;
esac
cargo build --release --locked --target "$provider_target" --manifest-path ../kernel/Cargo.toml --bin loop-provider --bin loop-node --bin loop-node-daemon --bin loop-build
# Resolve Cargo configuration with the native build tool. This preserves custom
# target directories without requiring Python, jq, or a fixed checkout layout.
provider_binary_dir=$(cargo run --quiet --release --locked --target "$provider_target" --manifest-path ../kernel/Cargo.toml --bin loop-build -- cargo-target-directory ../kernel/Cargo.toml)
# Remove only build-owned retired runtime files. loop-build is development
# tooling: it is not copied into the App or included in production releases.
"$provider_binary_dir/$provider_target/release/loop-build" native-monitor-resources .. "$app_dir/Contents/Resources"
for helper in loop-provider loop-node loop-node-daemon; do
    rm -f "$app_dir/Contents/Resources/$helper"
    cp "$provider_binary_dir/$provider_target/release/$helper" "$app_dir/Contents/Helpers/$helper"
    chmod 755 "$app_dir/Contents/Helpers/$helper"
    if [ "$helper" = loop-node ]; then
        test "$("$app_dir/Contents/Helpers/$helper" --network-contract)" = RUST_NODE_NETWORK_V1
        test "$("$app_dir/Contents/Helpers/$helper" --observation-contract)" = RUST_OBSERVATION_V1
        test "$("$app_dir/Contents/Helpers/$helper" --collector-contract)" = RUST_COLLECTOR_V1
        test "$("$app_dir/Contents/Helpers/$helper" --client-runtime-contract)" = RUST_CLIENT_RUNTIME_V1
        test "$("$app_dir/Contents/Helpers/$helper" --thin-runtime-contract)" = RUST_THIN_RUNTIME_V1
        test "$("$app_dir/Contents/Helpers/$helper" --device-runtime-contract)" = RUST_DEVICE_RUNTIME_V1
    fi
    if [ "$helper" = loop-node-daemon ]; then
        test "$("$app_dir/Contents/Helpers/$helper" --daemon-contract)" = RUST_NODE_DAEMON_V1
    fi
    codesign --force --sign "$signing_identity" --timestamp=none "$app_dir/Contents/Helpers/$helper"
    codesign --verify --strict "$app_dir/Contents/Helpers/$helper"
done
cp Scripts/LoopNodeService "$app_dir/Contents/Resources/LoopNodeService"
chmod 755 "$app_dir/Contents/Resources/LoopNodeService"

# OPAQUE enrollment, Ed25519 identity, DNS-SD and Collector now run in the
# signed Rust helpers. No Python interpreter, native wheel or pip install.

# App icon, drawn from the OP-inspired continuous-squircle black ring spec.
icon_path="$app_dir/Contents/Resources/AppIcon.icns"
echo "generating app icon…"
if swift Scripts/make-app-icon.swift "$icon_path" ".build/AppIcon-1024.png"; then
    :
else
    echo "warning: app icon generation failed; the bundle keeps the default icon" >&2
fi

# Keep the Keychain identity stable across rebuilds: certificate + bundle identifier,
# instead of the changing binary hash produced by ad-hoc signing.
codesign --force --sign "$signing_identity" --timestamp=none "$app_dir"
codesign --verify --strict "$app_dir"
echo "$app_dir"
