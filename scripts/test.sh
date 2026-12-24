#!/usr/bin/env bash
# Runs StageCamKit's tests on the Mac host (swift test) and on an iPad simulator (xcodebuild test).
#   scripts/test.sh
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/check-pin.sh

host_log=$(mktemp "${TMPDIR:-/tmp}/stagecam-host-test.XXXXXX")
sim_build_log=$(mktemp "${TMPDIR:-/tmp}/stagecam-sim-build.XXXXXX")
sim_log=$(mktemp "${TMPDIR:-/tmp}/stagecam-sim-test.XXXXXX")
trap 'rm -f "$host_log" "$sim_build_log" "$sim_log"' EXIT

echo "== swift test (macOS host)"
(cd StageCamKit && swift test) 2>&1 | tee "$host_log"

host_summary=$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
matches = re.findall(r"Test run with ([0-9]+) tests? in ([0-9]+) suites? passed", text)
if not matches:
    sys.exit(1)
tests, suites = matches[-1]
print(f"{tests} {suites}")
' "$host_log" || true)
if [[ -z "$host_summary" ]]; then
  echo "test.sh: expected Swift Testing summary on macOS host" >&2
  exit 1
fi
read -r host_tests host_suites <<<"$host_summary"

# Discover all StageCamKitTests suite types dynamically (union of `swift test list` and
# `@Suite` declarations so future iOS-only suites are never silently omitted).
suites=()
while IFS= read -r suite; do
  [[ -n "$suite" ]] && suites+=("$suite")
done < <(
  (cd StageCamKit && swift test list) | python3 -c '
import glob, re, sys
found = set()
for line in sys.stdin:
    line = line.strip()
    if line.startswith("StageCamKitTests.") and "/" in line:
        suite = line.split("/", 1)[0].split(".", 2)[1]
        if suite:
            found.add(suite)
for path in sorted(glob.glob("StageCamKit/Tests/StageCamKitTests/*.swift")):
    text = open(path, encoding="utf-8", errors="replace").read()
    for m in re.finditer(
        r"@Suite\([^\n]*\)\s*(?:@\w+\s*)*(?:public\s+|internal\s+)?(?:final\s+)?(?:struct|class|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*)",
        text,
    ):
        found.add(m.group(1))
for suite in sorted(found):
    print(suite)
'
)
if (( ${#suites[@]} == 0 )); then
  echo "test.sh: failed to discover any StageCamKitTests suites" >&2
  exit 1
fi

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

echo "Building StageCamKitTests once for iPad simulator ($udid)..."
if ! xcodebuild -project StageCam.xcodeproj -scheme StageCam -destination "id=$udid" -parallel-testing-enabled NO build-for-testing >"$sim_build_log" 2>&1; then
  tail -n 100 "$sim_build_log" >&2
  exit 1
fi

# Run Swift Testing suites in bounded batches so 3-core CI simulators never starve @MainActor
# across 40+ concurrent suites inside a single xctest process.
batch_size="${STAGECAM_SIM_SUITE_BATCH_SIZE:-6}"
if ! [[ "$batch_size" =~ ^[1-9][0-9]*$ ]]; then
  echo "test.sh: STAGECAM_SIM_SUITE_BATCH_SIZE must be a positive integer (got '$batch_size')" >&2
  exit 1
fi

total_suites=${#suites[@]}
sim_total_tests=0
sim_total_suites=0
batch_num=0
idx=0

while (( idx < total_suites )); do
  batch_num=$((batch_num + 1))
  only_args=()
  batch_names=()
  end=$((idx + batch_size))
  if (( end > total_suites )); then
    end=$total_suites
  fi
  while (( idx < end )); do
    only_args+=("-only-testing:StageCamKitTests/${suites[$idx]}")
    batch_names+=("${suites[$idx]}")
    idx=$((idx + 1))
  done

  echo "-- iPad simulator batch $batch_num (${#batch_names[@]} suites): ${batch_names[*]}"
  if ! xcodebuild -project StageCam.xcodeproj -scheme StageCam -destination "id=$udid" -parallel-testing-enabled NO "${only_args[@]}" test-without-building >"$sim_log" 2>&1; then
    echo "test.sh: iPad simulator batch $batch_num failed (${batch_names[*]})" >&2
    grep -E '^(✘|↳)|Restarting after unexpected|Early unexpected|fatal error:|Assertion failed|Test run with|Failing tests:' "$sim_log" | head -n 80 >&2 || true
    tail -n 80 "$sim_log" >&2
    exit 1
  fi

  grep -E '^(✔ Suite|✔ Test run|✘|↳)' "$sim_log" || true
  batch_summary=$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
matches = re.findall(r"Test run with ([0-9]+) tests? in ([0-9]+) suites? passed", text)
if not matches:
    sys.exit(1)
tests, suites = matches[-1]
print(f"{tests} {suites}")
' "$sim_log" || true)
  if [[ -z "$batch_summary" ]]; then
    echo "test.sh: expected Swift Testing passing summary for simulator batch $batch_num" >&2
    tail -n 40 "$sim_log" >&2
    exit 1
  fi
  read -r batch_tests batch_suites <<<"$batch_summary"
  if (( batch_tests < 1 || batch_suites < ${#batch_names[@]} )); then
    echo "test.sh: simulator batch $batch_num ran $batch_tests tests in $batch_suites suites, expected >= ${#batch_names[@]} suites" >&2
    tail -n 40 "$sim_log" >&2
    exit 1
  fi
  sim_total_tests=$((sim_total_tests + batch_tests))
  sim_total_suites=$((sim_total_suites + batch_suites))
done

echo "iPad simulator StageCamKitTests total: $sim_total_tests tests in $sim_total_suites suites passed across $batch_num batches (macOS host: $host_tests tests in $host_suites suites)."
if (( sim_total_tests < host_tests || sim_total_suites < host_suites )); then
  echo "test.sh: iPad simulator executed fewer tests/suites ($sim_total_tests/$sim_total_suites) than macOS host ($host_tests/$host_suites)" >&2
  exit 1
fi

echo "== xcodebuild test StageCamAppTests (iPad simulator)"
if ! xcodebuild -project StageCam.xcodeproj -scheme StageCam -destination "id=$udid" -parallel-testing-enabled NO -only-testing:StageCamAppTests test-without-building >"$sim_log" 2>&1; then
  echo "test.sh: iPad simulator StageCamAppTests failed" >&2
  grep -E '^(✘|↳)|Restarting after unexpected|Early unexpected|fatal error:|Assertion failed|Test run with|Failing tests:' "$sim_log" | head -n 80 >&2 || true
  tail -n 80 "$sim_log" >&2
  exit 1
fi
grep -E '^(✔ Suite|✔ Test run|✘|↳)' "$sim_log" || true
app_summary=$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
matches = re.findall(r"Test run with ([0-9]+) tests? in ([0-9]+) suites? passed", text)
if not matches:
    sys.exit(1)
tests, suites = matches[-1]
print(f"{tests} {suites}")
' "$sim_log" || true)
if [[ -z "$app_summary" ]]; then
  echo "test.sh: expected Swift Testing passing summary for StageCamAppTests" >&2
  tail -n 40 "$sim_log" >&2
  exit 1
fi
read -r app_tests app_suites <<<"$app_summary"
if (( app_tests < 1 || app_suites < 1 )); then
  echo "test.sh: StageCamAppTests ran $app_tests tests in $app_suites suites" >&2
  exit 1
fi
echo "iPad simulator StageCamAppTests: $app_tests tests in $app_suites suites passed."
echo "test: OK"
