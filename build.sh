#!/bin/bash
# Builds build/WorkflowTracker.app (menubar-only, ad-hoc signed).
# Usage: ./build.sh [install]
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
.build/release/GitWorkflowTracker --self-check

APP="build/WorkflowTracker.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/GitWorkflowTracker "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"

# App icon: compile the Icon Composer document so the system can draw every appearance
# (default, dark, clear, tinted). Info.plist names it via CFBundleIconName/CFBundleIconFile.
mkdir -p "$APP/Contents/Resources" .build/icon
xcrun actool AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon --platform macosx \
  --minimum-deployment-target 26.0 --output-partial-info-plist .build/icon/partial.plist >/dev/null
codesign --force --sign - "$APP"
echo "Built $APP"

# `./build.sh install` also replaces the copy in /Applications and relaunches it.
if [ "${1:-}" = "install" ]; then
  DEST="/Applications/WorkflowTracker.app"
  pkill -x GitWorkflowTracker || true
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  open "$DEST"
  echo "Installed $DEST"
fi
