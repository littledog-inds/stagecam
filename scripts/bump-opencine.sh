#!/usr/bin/env bash
# Coordinated OpenCine pin bump script for StageCam.
#
# Updates all four OpenCine pin locations in lockstep:
#   1. StageCamKit/Package.swift
#   2. StageCamKit/Sources/StageCamKit/OpenCinePin.swift
#   3. StageCamKit/Package.resolved
#   4. StageCam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
# Then verifies with scripts/check-pin.sh --strict, scripts/build.sh, and scripts/test.sh.
#
# Usage:
#   scripts/bump-opencine.sh [--dry-run] [--skip-tests] <40-char-lowercase-hex-sha>
set -euo pipefail

cd "$(dirname "$0")/.."

usage() {
  cat <<'EOF'
Usage: scripts/bump-opencine.sh [--dry-run] [--skip-tests] <40-char-lowercase-hex-sha>

Options:
  --dry-run     Validate SHA and print planned edits/commands without modifying any file.
  --skip-tests  Skip scripts/test.sh after build (still runs check-pin.sh --strict and build.sh).
  -h, --help    Show this help message.

Policy:
  Upgrade OpenCine only between shows, in its own reviewed PR verified on physical hardware.
EOF
}

dry_run=0
skip_tests=0
target_sha=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      dry_run=1
      shift
      ;;
    --skip-tests)
      skip_tests=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "bump-opencine: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n "$target_sha" ]]; then
        echo "bump-opencine: unexpected extra argument '$1'" >&2
        usage >&2
        exit 2
      fi
      target_sha="$1"
      shift
      ;;
  esac
done

if [[ -z "$target_sha" ]]; then
  echo "bump-opencine: missing required 40-character lowercase hex OpenCine commit SHA" >&2
  usage >&2
  exit 2
fi

if [[ ! "$target_sha" =~ ^[0-9a-f]{40}$ ]]; then
  echo "bump-opencine: invalid SHA '$target_sha' (must be exactly 40 lowercase hex characters: [0-9a-f]{40})" >&2
  exit 2
fi

pkg_swift="StageCamKit/Package.swift"
pin_swift="StageCamKit/Sources/StageCamKit/OpenCinePin.swift"
kit_resolved="StageCamKit/Package.resolved"
xcode_resolved="StageCam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

current_sha=$(sed -nE 's/^let openCineRevision = "([0-9a-f]{40})"$/\1/p' "$pkg_swift")
if [[ -z "$current_sha" ]]; then
  echo "bump-opencine: could not read current openCineRevision from $pkg_swift" >&2
  exit 1
fi

echo "bump-opencine: current pin = $current_sha (${current_sha:0:12})"
echo "bump-opencine: target pin  = $target_sha (${target_sha:0:12})"

if [[ $dry_run == 1 ]]; then
  echo "[dry-run] Would verify pin files have no uncommitted edits before modifying"
  echo "[dry-run] Would update openCineRevision in $pkg_swift"
  echo "[dry-run] Would update OpenCinePin.revision in $pin_swift"
  echo "[dry-run] Would re-resolve $kit_resolved via: (cd StageCamKit && swift package resolve)"
  echo "[dry-run] Would re-resolve $xcode_resolved via: xcodebuild -project StageCam.xcodeproj -scheme StageCam -resolvePackageDependencies -quiet"
  echo "[dry-run] Would run: bash scripts/check-pin.sh --strict"
  echo "[dry-run] Would run: bash scripts/build.sh"
  if [[ $skip_tests == 0 ]]; then
    echo "[dry-run] Would run: bash scripts/test.sh"
  else
    echo "[dry-run] Skipping scripts/test.sh (--skip-tests)"
  fi
  echo "[dry-run] No files modified."
  exit 0
fi

dirty_pin_files=$(git status --porcelain -- "$pkg_swift" "$pin_swift" "$kit_resolved" "$xcode_resolved")
if [[ -n "$dirty_pin_files" ]]; then
  echo "bump-opencine: refusing to modify pin files with existing uncommitted changes:" >&2
  echo "$dirty_pin_files" >&2
  echo "Commit or stash edits to those files first so rollback remains safe." >&2
  exit 1
fi

print_rollback() {
  local exit_code=$?
  echo "" >&2
  echo "bump-opencine: FAILED (exit $exit_code) while bumping OpenCine from $current_sha to $target_sha." >&2
  echo "To roll back all pin files to the previous committed state, run:" >&2
  echo "  git checkout -- \\" >&2
  echo "    $pkg_swift \\" >&2
  echo "    $pin_swift \\" >&2
  echo "    $kit_resolved \\" >&2
  echo "    $xcode_resolved" >&2
  echo "  bash scripts/check-pin.sh --strict" >&2
}
trap print_rollback ERR

echo "== Updating $pkg_swift and $pin_swift"
python3 - "$pkg_swift" "$pin_swift" "$current_sha" "$target_sha" <<'PY'
import pathlib, re, sys

pkg_path, pin_path, old_sha, new_sha = sys.argv[1:]

pkg_file = pathlib.Path(pkg_path)
pkg_text = pkg_file.read_text(encoding="utf-8")
pkg_pattern = re.compile(r'^(let openCineRevision = ")[0-9a-f]{40}(")$', re.MULTILINE)
pkg_updated, pkg_count = pkg_pattern.subn(rf'\g<1>{new_sha}\g<2>', pkg_text)
if pkg_count != 1:
    sys.exit(f"Expected 1 openCineRevision assignment in {pkg_path}, found {pkg_count}")
pkg_file.write_text(pkg_updated, encoding="utf-8")

pin_file = pathlib.Path(pin_path)
pin_text = pin_file.read_text(encoding="utf-8")
pin_pattern = re.compile(r'^( *public static let revision = ")[0-9a-f]{40}(")$', re.MULTILINE)
pin_updated, pin_count = pin_pattern.subn(rf'\g<1>{new_sha}\g<2>', pin_text)
if pin_count != 1:
    sys.exit(f"Expected 1 OpenCinePin.revision assignment in {pin_path}, found {pin_count}")
pin_file.write_text(pin_updated, encoding="utf-8")
PY

echo "== Re-resolving $kit_resolved"
(cd StageCamKit && swift package resolve)

echo "== Re-resolving $xcode_resolved"
xcodebuild -project StageCam.xcodeproj -scheme StageCam -resolvePackageDependencies -quiet

echo "== Verifying strict OpenCine pin"
bash scripts/check-pin.sh --strict

echo "== Running build verification"
bash scripts/build.sh

if [[ $skip_tests == 0 ]]; then
  echo "== Running test verification"
  bash scripts/test.sh
else
  echo "== Skipping tests (--skip-tests)"
fi

trap - ERR
echo ""
echo "bump-opencine: OK (OpenCine ${target_sha:0:12})"
echo "Next steps:"
echo "  1. Review git diff (including THIRD_PARTY_NOTICES.md and bundled OpenCine LICENSE/NOTICE if upstream changed)."
echo "  2. Verify on physical camera hardware before merging."
