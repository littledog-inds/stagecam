#!/usr/bin/env bash
# Resolves packages, checks the OpenCine pin against the resolved files, then builds the app for
# the iOS Simulator and for devices (unsigned).
#   scripts/build.sh
set -euo pipefail
cd "$(dirname "$0")/.."

common=(-project StageCam.xcodeproj -scheme StageCam)

# Xcode's build daemon does not reliably inherit arbitrary shell env vars into Run Script phases;
# forward non-secret GitHub Actions metadata explicitly as build settings.
ci_meta_settings=()
[[ -n "${GITHUB_ACTIONS:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_ACTIONS=${GITHUB_ACTIONS}")
[[ -n "${GITHUB_SHA:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_SHA=${GITHUB_SHA}")
[[ -n "${GITHUB_REF_NAME:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_REF_NAME=${GITHUB_REF_NAME}")
[[ -n "${GITHUB_REPOSITORY:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_REPOSITORY=${GITHUB_REPOSITORY}")
[[ -n "${GITHUB_RUN_NUMBER:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_RUN_NUMBER=${GITHUB_RUN_NUMBER}")
[[ -n "${GITHUB_RUN_ID:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_RUN_ID=${GITHUB_RUN_ID}")
[[ -n "${GITHUB_WORKFLOW:-}" ]] && ci_meta_settings+=("STAGECAM_GITHUB_WORKFLOW=${GITHUB_WORKFLOW}")
[[ -n "${SOURCE_DATE_EPOCH:-}" ]] && ci_meta_settings+=("STAGECAM_SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH}")

verify_embedded_metadata() {
  local config="$1"
  local destination="$2"
  local settings target_dir res_path metadata_file
  settings=$(xcodebuild "${common[@]}" -configuration "$config" -destination "$destination" \
    ${ci_meta_settings[@]+"${ci_meta_settings[@]}"} -showBuildSettings 2>/dev/null)
  target_dir=$(printf '%s\n' "$settings" | sed -nE 's/^ *TARGET_BUILD_DIR = (.*)$/\1/p' | head -n 1)
  res_path=$(printf '%s\n' "$settings" | sed -nE 's/^ *UNLOCALIZED_RESOURCES_FOLDER_PATH = (.*)$/\1/p' | head -n 1)
  metadata_file="${target_dir}/${res_path}/BuildMetadata.json"
  if [[ ! -f "$metadata_file" ]]; then
    echo "build.sh: missing embedded BuildMetadata.json at $metadata_file" >&2
    exit 1
  fi
  python3 - "$metadata_file" "${GITHUB_ACTIONS:-}" <<'PY'
import json, sys
path, gh_actions = sys.argv[1], sys.argv[2].strip().lower()
data = json.load(open(path, encoding="utf-8"))
expected_source = "github-actions" if gh_actions == "true" else "local"
if data.get("buildSource") != expected_source:
    raise SystemExit(f"build.sh: expected buildSource={expected_source!r}, got {data.get('buildSource')!r}")
if not data.get("buildTimestampUTC"):
    raise SystemExit("build.sh: missing buildTimestampUTC in BuildMetadata.json")
if not isinstance(data.get("recentCommits"), list):
    raise SystemExit("build.sh: expected recentCommits array in BuildMetadata.json")
if not isinstance(data.get("changelogReleases"), list) or not data["changelogReleases"]:
    raise SystemExit("build.sh: expected non-empty changelogReleases array in BuildMetadata.json")
PY
}

echo "== Resolve packages"
xcodebuild "${common[@]}" -resolvePackageDependencies -quiet
# Strict: the Xcode project's Package.resolved must now exist and pin the exact revision.
bash scripts/check-pin.sh --strict

echo "== Simulator build"
xcodebuild "${common[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' -quiet \
  ${ci_meta_settings[@]+"${ci_meta_settings[@]}"} build
verify_embedded_metadata Debug 'generic/platform=iOS Simulator'

echo "== Device build (Release, unsigned; proves arm64 iOS compiles and links with WMO/VALIDATE_PRODUCT)"
xcodebuild "${common[@]}" -configuration Release -destination 'generic/platform=iOS' -quiet \
  CODE_SIGNING_ALLOWED=NO ${ci_meta_settings[@]+"${ci_meta_settings[@]}"} build
verify_embedded_metadata Release 'generic/platform=iOS'

echo "build: OK"
