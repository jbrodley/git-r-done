#!/bin/bash
# Builds build/Git-R-Done.app. Usage: ./build.sh [--install]  (--install copies to /Applications)
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Git-R-Done.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library GitRDone.swift -o "$APP/Contents/MacOS/GitRDone"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Git-R-Done</string>
  <key>CFBundleIdentifier</key><string>local.git-r-done</string>
  <key>CFBundleExecutable</key><string>GitRDone</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
codesign -s - --force "$APP"
[[ "${1:-}" == "--install" ]] && rm -rf /Applications/Git-R-Done.app && cp -R "$APP" /Applications/
echo "built $APP"
