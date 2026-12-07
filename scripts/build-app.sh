#!/usr/bin/env bash
# Builds "dist/Sound Mixer.app" (Apple Silicon). VERSION defaults to the latest git tag.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.1.0}"
APP="dist/Sound Mixer.app"

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/SoundMixer"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SoundMixer"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"

# Ad-hoc signature: enough for Apple Silicon to run it and for macOS to remember permissions.
codesign --force --deep --sign - "$APP"
echo "Built $APP ($VERSION)"
