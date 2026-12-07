#!/usr/bin/env bash
# Packs dist/Sound Mixer.app into a DMG (for people) and a ZIP (for the in-app updater).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:?set VERSION}"
APP="dist/Sound Mixer.app"
NAME="SoundMixer-$VERSION-macos-arm64"

ditto -c -k --keepParent "$APP" "dist/$NAME.zip"
# The in-app updater refuses archives whose SHA-256 does not match this file.
(cd dist && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")

STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Sound Mixer" -srcfolder "$STAGE" -ov -format UDZO "dist/$NAME.dmg"
rm -rf "$STAGE"
echo "Packaged dist/$NAME.zip and dist/$NAME.dmg"
