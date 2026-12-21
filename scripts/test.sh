#!/usr/bin/env bash
# Runs MulticamKit's tests on the Mac host (swift test) and on an iPad simulator (xcodebuild test).
#   scripts/test.sh
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/check-pin.sh

echo "== swift test (macOS host)"
(cd MulticamKit && swift test)

echo "== xcodebuild test (iPad simulator, iOS 26 or later)"
# Newest available iPad on an iOS runtime >= 26 (the deployment target). Names like
# "iPad mini (A17 Pro)" contain parentheses, so parse JSON rather than the text listing.
udid=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"SimRuntime\.iOS-(\d+)-(\d+)", runtime)
    if not m or int(m.group(1)) < 26:
        continue
    version = (int(m.group(1)), int(m.group(2)))
    for d in devices:
        if d.get("isAvailable") and d["name"].startswith("iPad"):
            if best is None or version > best[0]:
                best = (version, d["udid"])
print(best[1] if best else "")
')
if [[ -z "$udid" ]]; then
  echo "No available iPad simulator on iOS 26 or later. Add one in Xcode > Window > Devices and Simulators," >&2
  echo "or install an iOS simulator runtime in Xcode > Settings > Components." >&2
  exit 1
fi
xcodebuild -project Multicam.xcodeproj -scheme Multicam -destination "id=$udid" -quiet test
echo "test: OK"
