#!/bin/bash
# Installs everything the IDM browser extension needs, for the current user:
#   ~/Applications/IDM.app                         the app (minimal bundle, ad-hoc signed)
#   ~/Library/Application Support/IDM/bin/         the native messaging host
#   <browser>/NativeMessagingHosts/com.idm.bridge.json  for each Chromium browser found
# Then load BrowserExtension/chrome as an unpacked extension (see the output).
# Undo with Scripts/uninstall-browser-bridge.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST_NAME="com.idm.bridge"
BUNDLE_ID="com.idm.mac"
APP="$HOME/Applications/IDM.app"
SUPPORT="$HOME/Library/Application Support"
BIN_DIR="$SUPPORT/IDM/bin"
HOST_BIN="$BIN_DIR/idm-native-host"
MANIFEST="$ROOT/BrowserExtension/chrome/manifest.json"

echo "→ Building release binaries…"
swift build -c release --package-path "$ROOT" --product IDMApp >/dev/null
swift build -c release --package-path "$ROOT" --product idm-native-host >/dev/null
BUILD="$(swift build -c release --package-path "$ROOT" --show-bin-path)"

echo "→ Installing $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BUILD/IDMApp" "$APP/Contents/MacOS/IDM"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>IDM</string>
  <key>CFBundleExecutable</key><string>IDM</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1
# Make `open -b $BUNDLE_ID` (used by the host to start the app) find it.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"

echo "→ Installing native messaging host"
mkdir -p "$BIN_DIR"
cp "$BUILD/idm-native-host" "$HOST_BIN"
chmod 755 "$HOST_BIN"

# The manifest's public key fixes the extension ID: first 32 hex digits of
# SHA-256(key), with 0-9a-f mapped to a-p.
KEY="$(plutil -extract key raw -o - "$MANIFEST")"
EXT_ID="$(printf %s "$KEY" | base64 -D | shasum -a 256 | head -c 32 | tr '0-9a-f' 'a-p')"

BROWSERS=(
  "Google/Chrome"
  "Google/Chrome Beta"
  "Google/Chrome Dev"
  "Google/Chrome Canary"
  "Google/Chrome for Testing"
  "Chromium"
  "BraveSoftware/Brave-Browser"
  "Microsoft Edge"
  "Vivaldi"
)
installed=0
for browser in "${BROWSERS[@]}"; do
  [ -d "$SUPPORT/$browser" ] || continue
  dir="$SUPPORT/$browser/NativeMessagingHosts"
  mkdir -p "$dir"
  cat > "$dir/$HOST_NAME.json" <<JSON
{
  "name": "$HOST_NAME",
  "description": "IDM for Mac",
  "path": "$HOST_BIN",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXT_ID/"]
}
JSON
  echo "   registered with $browser"
  installed=$((installed + 1))
done
[ "$installed" -gt 0 ] || echo "   ⚠ no Chromium-based browser profile found under $SUPPORT"

cat <<DONE

✓ Installed. Last step, in Chrome:
  1. Open chrome://extensions
  2. Turn on "Developer mode" (top right)
  3. Click "Load unpacked" and choose:
     $ROOT/BrowserExtension/chrome
  4. Check the extension ID is $EXT_ID
  5. Click the extension's icon: it should say "Connected to IDM" once the app is running.
DONE
