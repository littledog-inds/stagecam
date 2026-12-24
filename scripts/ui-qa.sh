#!/usr/bin/env bash
# Runs StageCam's automated XCUITest layout geometry, clipping, accessibility, and functional
# interface QA suite (`StageCamUITests`) on iPad mini and/or iPhone Simulator, compiling once
# via `build-for-testing` and executing `test-without-building` per isolated simulator.
#
# Usage:
#   scripts/ui-qa.sh [--device ipad|iphone|both] [--output /tmp/stagecam-ui-qa-screenshots]
#                    [--only StageCamUITests/...] [--iphone-only StageCamUITests/...]
#                    [--derived-data /path/to/DerivedData]
set -euo pipefail
cd "$(dirname "$0")/.."

device_mode="${STAGECAM_UI_QA_DEVICE:-ipad}"
out_dir="${STAGECAM_UI_QA_OUT:-/tmp/stagecam-ui-qa-screenshots}"
only_testing="${STAGECAM_UI_QA_ONLY:-StageCamUITests}"
iphone_only_testing="${STAGECAM_UI_QA_IPHONE_ONLY:-}"
derived_data_dir="${STAGECAM_UI_QA_DERIVED_DATA:-}"

while (( $# > 0 )); do
  case "$1" in
    --device)
      device_mode="${2:?--device requires ipad, iphone, or both}"
      shift 2
      ;;
    --output)
      out_dir="${2:?--output requires a directory path}"
      shift 2
      ;;
    --only)
      only_testing="${2:?--only requires a test identifier}"
      shift 2
      ;;
    --iphone-only)
      iphone_only_testing="${2:?--iphone-only requires a test identifier}"
      shift 2
      ;;
    --derived-data)
      derived_data_dir="${2:?--derived-data requires a directory path}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *)
      echo "ui-qa.sh: unknown argument '$1'" >&2
      exit 2
      ;;
  esac
done

case "$device_mode" in
  ipad|iphone|both) ;;
  *)
    echo "ui-qa.sh: --device must be ipad, iphone, or both (got '$device_mode')" >&2
    exit 2
    ;;
esac

bash scripts/check-pin.sh

cleanup_dirs=()
cleanup() {
  for d in "${cleanup_dirs[@]+"${cleanup_dirs[@]}"}"; do
    [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
  done
}
trap cleanup EXIT

resolve_simulator() {
  local kind="$1"
  xcrun simctl list devices available -j | python3 -c '
import json, re, sys
kind = sys.argv[1]
data = json.load(sys.stdin)["devices"]

def pick(predicate):
    best = None
    for runtime, devices in data.items():
        m = re.search(r"SimRuntime\.iOS-([0-9]+(?:-[0-9]+)*)$", runtime)
        if not m:
            continue
        version = tuple(int(part) for part in m.group(1).split("-"))
        if version[0] < 26:
            continue
        for d in devices:
            if d.get("isAvailable") and predicate(d["name"]):
                rank = (version, 1 if d.get("state") == "Booted" else 0)
                if best is None or rank > best[0]:
                    best = (rank, d["udid"], d["name"])
    return best

choice = None
if kind == "ipad":
    choice = pick(lambda n: "iPad mini" in n) or pick(lambda n: n.startswith("iPad"))
elif kind == "iphone":
    choice = pick(lambda n: n.startswith("iPhone") and "Duo" not in n) or pick(lambda n: n.startswith("iPhone"))

if choice:
    print(f"{choice[1]}\t{choice[2]}")
' "$kind"
}

is_only_target_booted() {
  local target_udid="$1"
  xcrun simctl list devices booted -j | python3 -c '
import json, sys
target = sys.argv[1]
booted = [
    d["udid"]
    for devices in json.load(sys.stdin)["devices"].values()
    for d in devices
    if d.get("state") == "Booted"
]
sys.exit(0 if booted == [target] else 1)
' "$target_udid"
}

prepare_simulator() {
  local udid="$1"
  local sim_name="$2"
  local force_reboot="${3:-0}"

  local cold_boot=0
  if (( force_reboot == 1 )) || ! is_only_target_booted "$udid"; then
    # Shut down any other booted simulators first so SpringBoard & Accessibility daemons
    # never contend for CPU/RAM on headless CI runners.
    xcrun simctl shutdown all >/dev/null 2>&1 || true
    sleep 2
    cold_boot=1
  fi

  echo "== Booting $sim_name ($udid)"
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl ui "$udid" appearance dark >/dev/null 2>&1 || true
  if (( cold_boot == 1 )); then
    # Allow SpringBoard & Accessibility services to finish post-boot initialization.
    sleep 4
  fi
}

# Extracts PNG attachments from $xcresult into $staging_dir (created inside parent's $run_dir so
# parent EXIT trap cleans it up), then replaces ONLY previously tracked QA exports in $dest_dir
# so unrelated user PNGs in a custom --output directory are preserved.
extract_screenshots() {
  local xcresult="$1"
  local staging_dir="$2"
  local dest_dir="$3"
  local export_err_log="$4"

  mkdir -p "$staging_dir" "$dest_dir"

  if ! xcrun xcresulttool export attachments --path "$xcresult" --output-path "$staging_dir" >"$export_err_log" 2>&1; then
    echo "ui-qa.sh: xcresulttool export attachments failed for $xcresult:" >&2
    cat "$export_err_log" >&2
    return 1
  fi

  python3 - "$staging_dir" "$dest_dir" <<'PY'
import json, os, re, shutil, sys

src_dir, dest_dir = sys.argv[1], sys.argv[2]
manifest_path = os.path.join(src_dir, "manifest.json")
qa_manifest_path = os.path.join(dest_dir, ".ui-qa-exported-files.txt")

def clean_name(raw):
    base = os.path.splitext(os.path.basename(raw))[0]
    base = re.sub(r"_[0-9]+_[0-9A-Fa-f-]{8,}$", "", base)
    base = re.sub(r"[^A-Za-z0-9._-]+", "-", base).strip("-")
    return base or "screenshot"

planned = []
seen_names = {}

if os.path.isfile(manifest_path):
    entries = json.load(open(manifest_path, encoding="utf-8"))
    for entry in entries:
        for att in entry.get("attachments", []):
            exported = att.get("exportedFileName")
            suggested = att.get("suggestedHumanReadableName") or exported or "screenshot.png"
            if not exported or not exported.lower().endswith(".png"):
                continue
            src_file = os.path.join(src_dir, exported)
            if not os.path.isfile(src_file):
                continue
            stem = clean_name(suggested)
            count = seen_names.get(stem, 0) + 1
            seen_names[stem] = count
            out_name = f"{stem}.png" if count == 1 else f"{stem}-{count}.png"
            planned.append((src_file, out_name))

if not planned:
    for root, _, files in os.walk(src_dir):
        for fname in sorted(files):
            if fname.lower().endswith(".png"):
                stem = clean_name(fname)
                count = seen_names.get(stem, 0) + 1
                seen_names[stem] = count
                out_name = f"{stem}.png" if count == 1 else f"{stem}-{count}.png"
                planned.append((os.path.join(root, fname), out_name))

# Remove only files exported by a previous ui-qa.sh run, preserving unrelated PNGs in dest_dir.
if os.path.isfile(qa_manifest_path):
    for line in open(qa_manifest_path, encoding="utf-8"):
        prev = line.strip()
        if prev and "/" not in prev and "\\" not in prev:
            prev_path = os.path.join(dest_dir, prev)
            if os.path.isfile(prev_path):
                os.remove(prev_path)

written = []
for src_file, out_name in planned:
    shutil.copy2(src_file, os.path.join(dest_dir, out_name))
    written.append(out_name)

with open(qa_manifest_path, "w", encoding="utf-8") as fh:
    for name in written:
        fh.write(name + "\n")

print(len(written))
PY
}

suite_expects_screenshots() {
  local target_spec="$1"
  case "$target_spec" in
    StageCamUITests|StageCamUITests/StageCamLayoutGeometryUITests|StageCamUITests/StageCamFunctionalUITests)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

build_once() {
  local build_udid="$1"
  local build_log_dir build_log
  build_log_dir=$(mktemp -d "${TMPDIR:-/tmp}/stagecam-ui-qa-build.XXXXXX")
  cleanup_dirs+=("$build_log_dir")
  build_log="$build_log_dir/build-for-testing.log"

  local dd_args=()
  if [[ -n "$derived_data_dir" ]]; then
    dd_args=(-derivedDataPath "$derived_data_dir")
  fi

  echo "== Building StageCam + StageCamUITests once for iOS Simulator"
  if ! xcodebuild \
    -project StageCam.xcodeproj \
    -scheme StageCam \
    -configuration Debug \
    -destination "id=$build_udid" \
    ${dd_args[@]+"${dd_args[@]}"} \
    -parallel-testing-enabled NO \
    build-for-testing >"$build_log" 2>&1; then
    echo "ui-qa.sh: build-for-testing failed." >&2
    grep -E "error:" "$build_log" | head -n 60 >&2 || true
    tail -n 80 "$build_log" >&2
    exit 1
  fi
}

run_for_device() {
  local kind="$1"
  local udid="$2"
  local sim_name="$3"
  local target_spec="$4"

  local run_dir xcresult log_file staging_dir export_err_log
  run_dir=$(mktemp -d "${TMPDIR:-/tmp}/stagecam-ui-qa-run.XXXXXX")
  cleanup_dirs+=("$run_dir")
  xcresult="$run_dir/StageCamUITests-${kind}.xcresult"
  log_file="$run_dir/xcodebuild.log"
  staging_dir="$run_dir/attachments"
  export_err_log="$run_dir/xcresulttool.log"

  local dd_args=()
  if [[ -n "$derived_data_dir" ]]; then
    dd_args=(-derivedDataPath "$derived_data_dir")
  fi

  local attempt=1
  local max_attempts=2
  local status=0

  while (( attempt <= max_attempts )); do
    prepare_simulator "$udid" "$sim_name" $(( attempt > 1 ? 1 : 0 ))
    rm -rf "$xcresult"

    echo "== StageCam UI QA on $sim_name ($udid) [$target_spec] (attempt $attempt/$max_attempts)"
    status=0
    xcodebuild \
      -project StageCam.xcodeproj \
      -scheme StageCam \
      -configuration Debug \
      -destination "id=$udid" \
      ${dd_args[@]+"${dd_args[@]}"} \
      -parallel-testing-enabled NO \
      -resultBundlePath "$xcresult" \
      "-only-testing:${target_spec}" \
      test-without-building >"$log_file" 2>&1 || status=$?

    if (( status == 0 )); then
      break
    fi

    # Retry once if headless simulator Accessibility daemon timed out before tests initialized.
    if (( attempt < max_attempts )) && grep -q "Timed out while loading Accessibility" "$log_file"; then
      echo "ui-qa.sh: transient 'Timed out while loading Accessibility' on $sim_name; rebooting simulator and retrying once..." >&2
      attempt=$((attempt + 1))
      continue
    fi
    break
  done

  local screenshot_dir="$out_dir/$kind"
  local count=0
  local export_failed=0
  if [[ -d "$xcresult" ]]; then
    if ! count=$(extract_screenshots "$xcresult" "$staging_dir" "$screenshot_dir" "$export_err_log"); then
      export_failed=1
      count=0
    fi
  elif (( status == 0 )); then
    echo "ui-qa.sh: expected xcresult bundle at $xcresult" >&2
    export_failed=1
  fi

  grep -E "Test Case '-\[|Test Suite '.*' (passed|failed)|Executed [0-9]+ tests?" "$log_file" || true

  if (( status != 0 )); then
    echo "ui-qa.sh: StageCamUITests failed on $sim_name ($kind)." >&2
    grep -E "Assertion Failure|failed \(|error:|Timed out while loading Accessibility" "$log_file" | head -n 60 >&2 || true
    tail -n 60 "$log_file" >&2
    if (( count > 0 )); then
      echo "ui-qa.sh: failure screenshots exported to $screenshot_dir ($count PNGs)" >&2
    fi
    exit "$status"
  fi

  if (( export_failed != 0 )); then
    echo "ui-qa.sh: screenshot export failed on $sim_name ($kind)." >&2
    exit 1
  fi

  if (( count == 0 )) && suite_expects_screenshots "$target_spec"; then
    echo "ui-qa.sh: expected captured PNG screenshots for '$target_spec' on $sim_name ($kind), found 0." >&2
    exit 1
  fi

  echo "== Extracted $count screenshot(s) to $screenshot_dir"
  if (( count > 0 )); then
    ls -lh "$screenshot_dir"/*.png
  fi
}

mkdir -p "$out_dir"

ipad_udid=""
ipad_name=""
iphone_udid=""
iphone_name=""

if [[ "$device_mode" == "ipad" || "$device_mode" == "both" ]]; then
  resolved=$(resolve_simulator ipad)
  if [[ -z "$resolved" ]]; then
    echo "ui-qa.sh: no available iPad simulator on iOS 26 or later." >&2
    exit 1
  fi
  IFS=$'\t' read -r ipad_udid ipad_name <<<"$resolved"
fi

if [[ "$device_mode" == "iphone" || "$device_mode" == "both" ]]; then
  resolved=$(resolve_simulator iphone)
  if [[ -z "$resolved" ]]; then
    echo "ui-qa.sh: no available iPhone simulator on iOS 26 or later." >&2
    exit 1
  fi
  IFS=$'\t' read -r iphone_udid iphone_name <<<"$resolved"
fi

build_udid="${ipad_udid:-$iphone_udid}"
build_once "$build_udid"

case "$device_mode" in
  ipad)
    run_for_device ipad "$ipad_udid" "$ipad_name" "$only_testing"
    ;;
  iphone)
    run_for_device iphone "$iphone_udid" "$iphone_name" "${iphone_only_testing:-$only_testing}"
    ;;
  both)
    run_for_device ipad "$ipad_udid" "$ipad_name" "$only_testing"
    # Shut down iPad simulator explicitly before booting iPhone simulator to free CPU/RAM.
    xcrun simctl shutdown "$ipad_udid" >/dev/null 2>&1 || true
    run_for_device iphone "$iphone_udid" "$iphone_name" "${iphone_only_testing:-$only_testing}"
    ;;
esac

echo "ui-qa: OK (screenshots in $out_dir)"
