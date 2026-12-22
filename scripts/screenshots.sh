#!/usr/bin/env bash
# Builds StageCam (Debug) for the iPad Simulator and captures clean documentation screenshots
# into docs/screenshots/. Requires Xcode 26+ with an iPad simulator on iOS 26+.
#   scripts/screenshots.sh
set -euo pipefail
cd "$(dirname "$0")/.."

out_dir="docs/screenshots"
mkdir -p "$out_dir"

udid=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"SimRuntime\.iOS-([0-9]+(?:-[0-9]+)*)$", runtime)
    if not m:
        continue
    version = tuple(int(part) for part in m.group(1).split("-"))
    if version[0] < 26:
        continue
    for d in devices:
        if d.get("isAvailable") and "iPad mini" in d["name"]:
            rank = (version, 1 if d.get("state") == "Booted" else 0)
            if best is None or rank > best[0]:
                best = (rank, d["udid"])
if best is None:
    for runtime, devices in json.load(sys.stdin)["devices"].items():
        m = re.search(r"SimRuntime\.iOS-([0-9]+(?:-[0-9]+)*)$", runtime)
        if not m:
            continue
        version = tuple(int(part) for part in m.group(1).split("-"))
        if version[0] < 26:
            continue
        for d in devices:
            if d.get("isAvailable") and d["name"].startswith("iPad"):
                rank = (version, 1 if d.get("state") == "Booted" else 0)
                if best is None or rank > best[0]:
                    best = (rank, d["udid"])
print(best[1] if best else "")
')

if [[ -z "$udid" ]]; then
  echo "screenshots: no available iPad simulator on iOS 26 or later." >&2
  exit 1
fi

echo "== Building Debug app for simulator ($udid)"
trap 'xcrun simctl status_bar "$udid" clear >/dev/null 2>&1 || true' EXIT

xcodebuild -project StageCam.xcodeproj -scheme StageCam -configuration Debug \
  -destination "id=$udid" -quiet build

target_build_dir=$(xcodebuild -project StageCam.xcodeproj -scheme StageCam -configuration Debug \
  -destination "id=$udid" -showBuildSettings | awk -F ' = ' '/ TARGET_BUILD_DIR = / { print $2; exit }')
app_path="$target_build_dir/StageCam.app"
bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_path/Info.plist")

echo "== Booting simulator and installing $bundle_id"
xcrun simctl boot "$udid" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl status_bar "$udid" override \
  --time "9:41" \
  --dataNetwork wifi \
  --wifiMode active \
  --wifiBars 3 \
  --batteryState charged \
  --batteryLevel 100
xcrun simctl ui "$udid" appearance dark
xcrun simctl install "$udid" "$app_path"

# Stage AI-generated small-club demo stills into the Debug Simulator container's tmp/demo-stills/
# so --screenshot-demo woodstock renders realistic multi-angle framing without bundling any demo
# images into Release builds. Clear stale files first so partial sets fall back cleanly.
app_data_dir=$(xcrun simctl get_app_container "$udid" "$bundle_id" data)
rm -rf "$app_data_dir/tmp/demo-stills"
if [[ -f "$out_dir/demo-stills/cam1-wide.jpg" \
   && -f "$out_dir/demo-stills/cam2-medium.jpg" \
   && -f "$out_dir/demo-stills/cam3-stage-right.jpg" \
   && -f "$out_dir/demo-stills/cam4-stage-left.jpg" ]]; then
  mkdir -p "$app_data_dir/tmp/demo-stills"
  cp "$out_dir/demo-stills/cam1-wide.jpg" \
     "$out_dir/demo-stills/cam2-medium.jpg" \
     "$out_dir/demo-stills/cam3-stage-right.jpg" \
     "$out_dir/demo-stills/cam4-stage-left.jpg" \
     "$app_data_dir/tmp/demo-stills/"
fi

capture_scene() {
  local scene="$1"
  local file="$2"
  echo "== Capturing $file (scene=$scene)"
  xcrun simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
  xcrun simctl launch "$udid" "$bundle_id" --screenshot-demo "$scene" >/dev/null
  sleep 2.5
  xcrun simctl io "$udid" screenshot "$out_dir/$file" >/dev/null
}

capture_scene ready woodstock-ready.png
capture_scene recording woodstock-recording.png
capture_scene woodstock woodstock-mosaic.png
capture_scene preferences preferences.png

xcrun simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
ls -lh "$out_dir"/*.png
echo "screenshots: OK"
