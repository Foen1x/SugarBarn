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
build_dir="$(swift build --show-bin-path)"
build_binary="$build_dir/$app_name"
pkill -x "$app_name" >/dev/null 2>&1 || true
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$build_binary" "$binary"
mkdir -p "$contents/Helpers"
cp "$build_dir/MacosplorerAskPass" "$contents/Helpers/MacosplorerAskPass"
/usr/bin/codesign --force --sign - "$contents/Helpers/MacosplorerAskPass"
resource_bundle="Macosplorer_Macosplorer.bundle"
resource_destination="$contents/Resources/$resource_bundle"
mkdir -p "$resource_destination"
/usr/bin/rsync -a --delete "$build_dir/$resource_bundle/" "$resource_destination/"

icon_work="$(mktemp -d "${TMPDIR:-/tmp}/macosplorer-icon.XXXXXX")"
trap 'rm -r "$icon_work"' EXIT
iconset="$icon_work/AppIcon.iconset"
mkdir "$iconset"
default_icon="$build_dir/$resource_bundle/AppIcons/C-drop-stack.png"
for size in 16 32 128 256 512; do
  /usr/bin/sips -z "$size" "$size" "$default_icon" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  doubled=$((size * 2))
  /usr/bin/sips -z "$doubled" "$doubled" "$default_icon" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$app_name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$app_name</string>
  <key>CFBundleDisplayName</key><string>$app_name</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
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
