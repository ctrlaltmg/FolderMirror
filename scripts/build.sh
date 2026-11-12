#!/bin/zsh
# Builds build/FolderMirror.app (ad-hoc signed).
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release --product FolderMirror
BIN="$(swift build -c release --show-bin-path)/FolderMirror"

APP=build/FolderMirror.app
rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FolderMirror"
cp Resources/Info.plist "$APP/Contents/Info.plist"

swift scripts/make-icon.swift build/AppIcon.iconset >/dev/null
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - --options runtime --identifier io.github.foldermirror "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
