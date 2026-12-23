#!/usr/bin/env bash
# Builds build/DevSweep.app (release, ad-hoc signed).
# Usage: scripts/build-app.sh [--install]   --install copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="build/DevSweep.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/DevSweep" "$APP/Contents/MacOS/DevSweep"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# The Claude Code plugin, installed from inside the app by "Connect".
mkdir -p "$APP/Contents/Resources/claude-marketplace"
cp -R .claude-plugin agent-plugins "$APP/Contents/Resources/claude-marketplace/"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/DevSweep.app"
  cp -R "$APP" "$HOME/Applications/"
  echo "Installed to ~/Applications/DevSweep.app"
fi
