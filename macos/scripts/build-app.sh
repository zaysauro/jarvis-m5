#!/bin/zsh
# Builds JARVIS M5.app (release) into ./build and signs it ad hoc for local use.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product JarvisM5
swift build -c release --product jarvisctl

APP=build/JARVIS\ M5.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/JarvisM5 "$APP/Contents/MacOS/JarvisM5"
cp .build/release/jarvisctl build/jarvisctl
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Sidecar/jarvis_audio.py Sidecar/jarvis_tts.py Sidecar/jarvis_mail.py "$APP/Contents/Resources/"

# Signature: ad hoc by default. Set JARVIS_SIGN_IDENTITY to a development certificate
# (security find-identity -v -p codesigning) so macOS keeps the microphone grant across rebuilds.
# A local, git-ignored .signing-identity file can hold it too.
[ -z "${JARVIS_SIGN_IDENTITY:-}" ] && [ -f .signing-identity ] && JARVIS_SIGN_IDENTITY=$(cat .signing-identity)
codesign --force --sign "${JARVIS_SIGN_IDENTITY:--}" --identifier com.jarvism5.app --entitlements Resources/JarvisM5.entitlements "$APP"
codesign --verify --verbose=1 "$APP"
echo "Built: $APP"
