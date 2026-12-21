#!/usr/bin/env bash
# Resolves packages, checks the OpenCine pin against the resolved files, then builds the app for
# the iOS Simulator and for devices (unsigned).
#   scripts/build.sh
set -euo pipefail
cd "$(dirname "$0")/.."

common=(-project Multicam.xcodeproj -scheme Multicam)

echo "== Resolve packages"
xcodebuild "${common[@]}" -resolvePackageDependencies -quiet
# Strict: the Xcode project's Package.resolved must now exist and pin the exact revision.
bash scripts/check-pin.sh --strict

echo "== Simulator build"
xcodebuild "${common[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' -quiet build

echo "== Device build (Release, unsigned; proves arm64 iOS compiles and links with WMO/VALIDATE_PRODUCT)"
xcodebuild "${common[@]}" -configuration Release -destination 'generic/platform=iOS' -quiet \
  CODE_SIGNING_ALLOWED=NO build

echo "build: OK"
