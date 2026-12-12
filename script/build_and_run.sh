#!/usr/bin/env bash
set -euo pipefail

mode="${1:-run}"
app_name=Macosplorer
bundle_id=io.github.llmstudy.macosplorer
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/dist/$app_name.app"
contents="$app/Contents"
binary="$contents/MacOS/$app_name"

cd "$root"
swift build
build_binary="$(swift build --show-bin-path)/$app_name"
pkill -x "$app_name" >/dev/null 2>&1 || true
mkdir -p "$contents/MacOS"
cp "$build_binary" "$binary"
mkdir -p "$contents/Helpers"
cp "$(dirname "$build_binary")/MacosplorerAskPass" "$contents/Helpers/MacosplorerAskPass"
/usr/bin/codesign --force --sign - "$contents/Helpers/MacosplorerAskPass"
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$app_name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$app_name</string>
  <key>CFBundleDisplayName</key><string>$app_name</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
/usr/bin/codesign --force --sign - "$app"

case "$mode" in
  run) /usr/bin/open -n "$app" ;;
  --debug) lldb -- "$binary" ;;
  --logs)
    /usr/bin/open -n "$app"
    /usr/bin/log stream --info --style compact --predicate "process == \"$app_name\""
    ;;
  --telemetry)
    /usr/bin/open -n "$app"
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$bundle_id\""
    ;;
  --verify)
    /usr/bin/open -n "$app"
    for _ in {1..15}; do
      if pgrep -x "$app_name" >/dev/null; then exit 0; fi
      sleep 1
    done
    echo "$app_name did not launch" >&2
    exit 1
    ;;
  *) echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac
