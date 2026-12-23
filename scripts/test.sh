#!/usr/bin/env bash
# Runs StageCamKit's tests on the Mac host (swift test) and on an iPad simulator (xcodebuild test).
#   scripts/test.sh
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/check-pin.sh

echo "== swift test (macOS host)"
(cd StageCamKit && swift test)

echo "== xcodebuild test (iPad simulator, iOS 26 or later)"
# Newest available iPad on an iOS runtime >= 26 (the deployment target), preferring an already-booted
# device on that runtime. Names like "iPad mini (A17 Pro)" contain parentheses, so parse JSON.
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
        if d.get("isAvailable") and d["name"].startswith("iPad"):
            rank = (version, 1 if d.get("state") == "Booted" else 0)
            if best is None or rank > best[0]:
                best = (rank, d["udid"])
print(best[1] if best else "")
')
if [[ -z "$udid" ]]; then
  echo "No available iPad simulator on iOS 26 or later. Add one in Xcode > Window > Devices and Simulators," >&2
  echo "or install an iOS simulator runtime in Xcode > Settings > Components." >&2
  exit 1
fi
sim_log=$(mktemp "${TMPDIR:-/tmp}/stagecam-sim-test.XXXXXX")
trap 'rm -f "$sim_log"' EXIT
if ! xcodebuild -project StageCam.xcodeproj -scheme StageCam -destination "id=$udid" test >"$sim_log" 2>&1; then
  grep -E '^(✘|↳)|Restarting after unexpected|Early unexpected|fatal error:|Assertion failed|Test run with|Failing tests:' "$sim_log" | head -n 80 >&2 || true
  tail -n 80 "$sim_log" >&2
  exit 1
fi
grep -E '^(◇|✔|✘|↳|Test Suite)' "$sim_log" || true
if ! grep -Eq 'Test run with [1-9][0-9]* tests? in [1-9][0-9]* suites? passed' "$sim_log"; then
  echo "test.sh: expected Swift Testing summary with >= 1 passing test on iPad simulator" >&2
  tail -n 40 "$sim_log" >&2
  exit 1
fi
echo "test: OK"
