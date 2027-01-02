#!/usr/bin/env bash
set -euo pipefail

mode="${1:-run}"
configuration="${SUGARBARN_BUILD_CONFIGURATION:-debug}"
app_name=SugarBarn
bundle_id=app.tangorai.sugarbarn
root="$(cd "$(dirname "$0")/.." && pwd -P)"
app="$root/dist/$app_name.app"
contents="$app/Contents"
binary="$contents/MacOS/$app_name"
legacy_app="$root/dist/Macosplorer.app"

stop_workspace_app() {
  local executable="$1" pid attempt
  while IFS= read -r pid; do
    [[ "$(ps -p "$pid" -o comm=)" == "$executable" ]] || continue
    kill "$pid" 2>/dev/null || true
    for attempt in {1..50}; do
      [[ "$(ps -p "$pid" -o comm=)" == "$executable" ]] || break
      sleep 0.1
    done
    if [[ "$(ps -p "$pid" -o comm=)" == "$executable" ]]; then
      printf 'Could not stop %s (PID %s)\n' "$executable" "$pid" >&2
      return 1
    fi
  done < <(pgrep -x "${executable##*/}" || true)
}

launch_workspace_app() {
  if [[ "$mode" == --telemetry || "${SUGARBARN_DIRECTORY_METRICS:-}" == 1 ]]; then
    /usr/bin/open -n --env SUGARBARN_DIRECTORY_METRICS=1 "$app"
  else
    /usr/bin/open -n "$app"
  fi
  /usr/bin/osascript -l JavaScript - "$app" <<'JXA'
ObjC.import('AppKit')

function run([path]) {
    const workspace = $.NSWorkspace.sharedWorkspace
    for (let attempt = 0; attempt < 60; attempt++) {
        const apps = workspace.runningApplications
        for (let index = 0; index < apps.count; index++) {
            const app = apps.objectAtIndex(index)
            if (!app.finishedLaunching || app.bundleURL.isNil() || ObjC.unwrap(app.bundleURL.path) !== path) continue
            if (app.hidden && !app.unhide) continue
            if (!app.active) {
                app.activateWithOptions($.NSApplicationActivateIgnoringOtherApps | $.NSApplicationActivateAllWindows)
            }
            return `Started ${path} (PID ${app.processIdentifier})`
        }
        delay(0.25)
    }
    throw new Error(`The workspace app did not finish launching: ${path}`)
}
JXA
}

cd "$root"
swift build -c "$configuration"
build_dir="$(swift build -c "$configuration" --show-bin-path)"
build_binary="$build_dir/$app_name"
stop_workspace_app "$binary"
stop_workspace_app "$legacy_app/Contents/MacOS/Macosplorer"
if [[ ! -e "$app" && -d "$legacy_app" ]]; then
  mv "$legacy_app" "$app"
  mv "$contents/MacOS/Macosplorer" "$binary"
  mv "$contents/Helpers/MacosplorerAskPass" "$contents/Helpers/SugarBarnAskPass"
  mv "$contents/Resources/Macosplorer_Macosplorer.bundle" "$contents/Resources/SugarBarn_SugarBarn.bundle"
fi
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$build_binary" "$binary"
mkdir -p "$contents/Helpers"
cp "$build_dir/SugarBarnAskPass" "$contents/Helpers/SugarBarnAskPass"
/usr/bin/codesign --force --sign - "$contents/Helpers/SugarBarnAskPass"
resource_bundle="SugarBarn_SugarBarn.bundle"
resource_destination="$contents/Resources/$resource_bundle"
mkdir -p "$resource_destination"
/usr/bin/rsync -a --delete "$build_dir/$resource_bundle/" "$resource_destination/"

icon_work="$(mktemp -d "${TMPDIR:-/tmp}/sugarbarn-icon.XXXXXX")"
trap 'rm -r "$icon_work"' EXIT
iconset="$icon_work/AppIcon.iconset"
mkdir "$iconset"
default_icon="$build_dir/$resource_bundle/AppIcons/01-sugar-barn.png"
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
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Folder</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.folder</string></array>
    </dict>
  </array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppleEventsUsageDescription</key><string>SugarBarn 需要控制访达，以显示所选项目的系统简介窗口。</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
/usr/bin/codesign --force --sign - --entitlements "$root/script/SugarBarn.entitlements" "$app"

case "$mode" in
  --build) printf '%s\n' "$app" ;;
  run|--verify) launch_workspace_app ;;
  --debug) lldb -- "$binary" ;;
  --logs)
    launch_workspace_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$app_name\""
    ;;
  --telemetry)
    launch_workspace_app
    /usr/bin/log stream --level info --signpost --style compact \
      --predicate "subsystem == \"$bundle_id\" OR (subsystem == \"com.sugarbarn\" AND category == \"Directory\")"
    ;;
  *) echo "usage: $0 [run|--build|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac
