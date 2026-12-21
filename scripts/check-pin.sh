#!/usr/bin/env bash
# Fails unless every place that names the OpenCine revision agrees with StageCamKit/Package.swift,
# and if a Team ID has leaked into the project file. Needs bash, sed -E and python3.
#   scripts/check-pin.sh           # Package.resolved files are checked if present
#   scripts/check-pin.sh --strict  # also fail if either Package.resolved file is missing
set -euo pipefail
cd "$(dirname "$0")/.."

strict=0; [[ "${1:-}" == "--strict" ]] && strict=1
fail=0
err() { echo "check-pin: $*" >&2; fail=1; }

pin=$(sed -nE 's/^let openCineRevision = "([0-9a-f]{40})"$/\1/p' StageCamKit/Package.swift)
[[ -n "$pin" ]] || { echo "check-pin: no 40-hex openCineRevision in StageCamKit/Package.swift" >&2; exit 1; }

grep -q 'revision: openCineRevision' StageCamKit/Package.swift \
  || err "Package.swift does not pass openCineRevision to .package(url:revision:)"

swift_pin=$(sed -nE 's/^ *public static let revision = "([0-9a-f]{40})"$/\1/p' \
  StageCamKit/Sources/StageCamKit/OpenCinePin.swift)
[[ "$swift_pin" == "$pin" ]] || err "OpenCinePin.revision ($swift_pin) != Package.swift ($pin)"

xcode_resolved="StageCam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
for f in "$xcode_resolved" StageCamKit/Package.resolved; do
  if [[ ! -f "$f" ]]; then
    [[ $strict == 1 ]] && err "$f is missing (run scripts/build.sh and swift test in StageCamKit/, then commit both)"
    continue
  fi
  got=$(python3 - "$f" <<'PY'
import json, sys
try:
    pins = json.load(open(sys.argv[1])).get("pins", [])
except Exception:
    print("UNPARSEABLE"); sys.exit()
hits = [p for p in pins if p.get("identity", "").lower() == "opencine"]
if len(hits) != 1:
    print("MISSING"); sys.exit()
state = hits[0].get("state", {})
print("FLOATING" if ("branch" in state or "version" in state) else state.get("revision", "MISSING"))
PY
)
  [[ "$got" == "$pin" ]] || err "$f pins OpenCine at '$got', expected $pin"
done

# The Team ID belongs in Config/Local.xcconfig (gitignored). Xcode's Signing pane writes it into
# the project file instead; also guard tracked xcconfigs against accidental leaks.
if grep -Eq 'DEVELOPMENT_TEAM *= *"?[A-Z0-9]{10}' \
  StageCam.xcodeproj/project.pbxproj \
  Config/Shared.xcconfig Config/Debug.xcconfig Config/Release.xcconfig; then
  err "tracked project/xcconfig contains a DEVELOPMENT_TEAM; set it in Config/Local.xcconfig instead"
fi

if [[ $fail == 0 ]]; then echo "check-pin: OK (OpenCine ${pin:0:12})"; fi
exit $fail
