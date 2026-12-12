#!/bin/zsh
# Builds AudioSplit.app (engine + dashboard + Chrome helper + bundled extension), signs it
# ad-hoc, installs it to /Applications and creates a DMG.
#   scripts/build-app.sh            build + install
#   scripts/build-app.sh --no-install
set -euo pipefail
ROOT="${0:A:h:h}"
OUT="$ROOT/build"
APP="$OUT/AudioSplit.app"
VERSION="0.2.0"
INSTALL=1; [[ "${1:-}" == "--no-install" ]] && INSTALL=0

echo "› building Swift (release)…"
swift build -c release --package-path "$ROOT/macOS" --product AudioSplit >/dev/null
swift build -c release --package-path "$ROOT/macOS" --product audiosplit-nm-host >/dev/null
BIN="$(swift build -c release --package-path "$ROOT/macOS" --show-bin-path)"

echo "› building Chrome extension…"
(cd "$ROOT/chrome-extension" && { [[ -d node_modules ]] || npm install --no-audit --no-fund >/dev/null; } && node build.mjs >/dev/null)

echo "› assembling bundle…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AudioSplit" "$APP/Contents/MacOS/AudioSplit"
cp "$BIN/audiosplit-nm-host" "$APP/Contents/MacOS/audiosplit-nm-host"
cp -R "$ROOT/chrome-extension/dist" "$APP/Contents/Resources/chrome-extension"
rm -f "$APP/Contents/Resources/chrome-extension/"*.map

ICONSET="$OUT/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
swift "$ROOT/scripts/make-icon.swift" "$OUT/icon-1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$OUT/icon-1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$OUT/icon-1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AudioSplit</string>
  <key>CFBundleDisplayName</key><string>AudioSplit</string>
  <key>CFBundleIdentifier</key><string>com.audiosplit.app</string>
  <key>CFBundleExecutable</key><string>AudioSplit</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>AudioSplit captures the sound of the apps you choose so it can play each one on a different speaker or headphones. Audio stays on this Mac and is never recorded.</string>
  <key>NSHumanReadableCopyright</key><string>AudioSplit — local per-tab audio routing</string>
</dict></plist>
PLIST

echo "› signing (ad-hoc)…"
codesign --force --sign - "$APP/Contents/MacOS/audiosplit-nm-host"
codesign --force --sign - --identifier com.audiosplit.app "$APP"
codesign --verify --strict "$APP"

if (( INSTALL )); then
  echo "› installing to /Applications…"
  pkill -INT -x audiosplitd 2>/dev/null || true
  pkill -x AudioSplit 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/AudioSplit.app
  cp -R "$APP" /Applications/
fi

echo "› DMG…"
rm -f "$OUT/AudioSplit.dmg"
STAGE="$OUT/dmg"; rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -volname AudioSplit -srcfolder "$STAGE" -ov -format UDZO "$OUT/AudioSplit.dmg" >/dev/null
rm -rf "$STAGE"
echo "✓ $APP"
echo "✓ $OUT/AudioSplit.dmg"
(( INSTALL )) && echo "✓ installed /Applications/AudioSplit.app"
