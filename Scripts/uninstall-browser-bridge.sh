#!/bin/bash
# Removes what install-browser-bridge.sh installed. Your download list
# (~/Library/Application Support/IDM/downloads.json) and downloaded files are kept.
# Remove the extension itself from chrome://extensions.
set -euo pipefail
SUPPORT="$HOME/Library/Application Support"
APP="$HOME/Applications/IDM.app"

for manifest in "$SUPPORT"/*/NativeMessagingHosts/com.idm.bridge.json "$SUPPORT"/*/*/NativeMessagingHosts/com.idm.bridge.json; do
  [ -f "$manifest" ] && rm "$manifest" && echo "removed $manifest"
done
rm -rf "$SUPPORT/IDM/bin" && echo "removed $SUPPORT/IDM/bin"
if [ -d "$APP" ]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" || true
  rm -rf "$APP" && echo "removed $APP"
fi
