#!/bin/zsh
# Builds the engine + native-messaging host and registers the host with Google Chrome
# for the current user. Safe to re-run.
set -euo pipefail
ROOT="${0:A:h:h}"
EXT_ID="$(cat "$ROOT/chrome-extension/.keys/extension-id.txt")"
SUPPORT="$HOME/Library/Application Support/AudioSplit"
BIN_DIR="$SUPPORT/bin"
HOSTS_DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"

echo "› building (release)…"
swift build -c release --package-path "$ROOT/macOS" >/dev/null
mkdir -p "$BIN_DIR" "$HOSTS_DIR"
chmod 700 "$SUPPORT"
cp "$ROOT/macOS/.build/release/audiosplit-nm-host" "$ROOT/macOS/.build/release/audiosplitd" "$BIN_DIR/"

cat > "$HOSTS_DIR/com.audiosplit.engine.json" <<JSON
{
  "name": "com.audiosplit.engine",
  "description": "AudioSplit engine handshake (local only)",
  "path": "$BIN_DIR/audiosplit-nm-host",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXT_ID/"]
}
JSON

echo "› installed native host for extension $EXT_ID"
echo "  host:     $BIN_DIR/audiosplit-nm-host"
echo "  manifest: $HOSTS_DIR/com.audiosplit.engine.json"
echo "  engine:   $BIN_DIR/audiosplitd"
