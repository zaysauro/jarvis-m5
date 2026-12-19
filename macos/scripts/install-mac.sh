#!/bin/zsh
# Builds JARVIS M5, installs it in /Applications and (optionally) pins it to the Dock.
#   ./scripts/install-mac.sh            build + install
#   ./scripts/install-mac.sh --dock     build + install + add to the Dock
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
DEST="/Applications/JARVIS M5.app"
pkill -x JarvisM5 2>/dev/null && sleep 1 || true
rm -rf "$DEST"; ditto "build/JARVIS M5.app" "$DEST"
echo "Installed: $DEST"
if [[ "${1:-}" == "--dock" ]]; then
  if defaults read com.apple.dock persistent-apps 2>/dev/null | grep -q "JARVIS%20M5.app"; then
    echo "Already in the Dock."
  else
    defaults write com.apple.dock persistent-apps -array-add \
      "<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>file://${DEST// /%20}/</string><key>_CFURLStringType</key><integer>15</integer></dict></dict></dict>"
    killall Dock
    echo "Pinned to the Dock."
  fi
fi
open "$DEST"
