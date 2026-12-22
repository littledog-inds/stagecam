# Security policy

## Supported versions

Security fixes apply to the latest release on `main` (currently `0.1.x`, targeting iOS and iPadOS 26.0 or later).

| Version | Supported |
|---|---|
| `0.1.x` (latest) | Yes |
| `< 0.1.0` | No |

## Reporting a vulnerability

Do not report security vulnerabilities in public GitHub issues, pull requests, or discussions.

Report vulnerabilities privately through GitHub Security Advisories:

- https://github.com/littledog-inds/stagecam/security/advisories/new

Include as much of the following as you can so maintainers can reproduce and assess the issue quickly:

- StageCam version or commit SHA
- Controller device, iPadOS/iOS version, and affected camera model or firmware
- Steps to reproduce or a minimal proof of concept
- Potential impact and any suggested remediation

Maintainers aim to acknowledge private reports within a few days and coordinate a fix and disclosure once validated.

## Security scope and boundaries

StageCam runs locally on an iPad or iPhone and communicates only with cameras on your local Bluetooth and show Wi-Fi network:

- Credentials: Show Wi-Fi passwords stay in the iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never backed up to other devices) and never appear in `show-kit.json`, `session.log`, or git.
- No cloud network calls: StageCam sends no analytics, crash telemetry, location data, or camera data to external servers.
- Signing and build hygiene: Apple Team IDs and personal bundle-ID prefixes belong only in the gitignored `Config/Local.xcconfig`. `scripts/check-pin.sh --strict` and CI reject any tracked Team ID leak or unpinned OpenCine reference.
- Third-party code: Upstream `OpenCine` is pinned to an exact 40-character commit SHA verified by `scripts/check-pin.sh --strict`. Proprietary vendor SDKs (such as the private Insta360 iOS SDK or Atomos AirGlu BT SDK) are never committed to this repository.

## How we handle vulnerabilities

This process also applies to security issues found by maintainers, automated scans, or code reviews:

1. Record the finding in a private draft GitHub Security Advisory instead of a public issue or PR.
2. Develop and verify the fix privately with regression tests in `StageCamKitTests`.
3. Publish the fix in a release and disclose the advisory once patched.
