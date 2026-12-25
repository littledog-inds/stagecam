# Security policy

## Supported versions

Security fixes apply to the latest release on `main` (currently `0.6.x`, targeting iOS and iPadOS 26.0 or later, macOS 14+ for `StageCamSync` and `StageCamAI`, and Android 9+ for `AndroidCompanion`).

| Version | Supported |
|---|---|
| `0.6.x` (latest) | Yes |
| `< 0.6.0` | No |

## Reporting a vulnerability

Do not report security vulnerabilities in public GitHub issues, pull requests, or discussions.

Report vulnerabilities privately through GitHub Security Advisories:

- https://github.com/littledog-inds/stagecam/security/advisories/new

Include as much of the following as you can so maintainers can reproduce and assess the issue quickly:

- StageCam version or commit SHA
- Controller device, OS version, and affected camera model or firmware
- Steps to reproduce or a minimal proof of concept
- Potential impact and any suggested remediation

Maintainers aim to acknowledge private reports within a few days and coordinate a fix and disclosure once validated.

## Security scope and boundaries

StageCam runs locally on your iPad, iPhone, Android companion phone, or Mac and communicates only with cameras on your local Bluetooth and show Wi-Fi network:

- Credentials and Camera Node auth: Show Wi-Fi passwords, per-SSID Current Wi-Fi vault passphrases (keyed by SHA-256 of the SSID), and Phone Camera Node LAN passcodes stay in the iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never backed up to other devices) and never appear in `show-kit.json`, `session.log`, `ActivityLogView`, or git. Phone Camera Node passcode verification fails closed using constant-time comparison, and pre-auth `probeIdentity` returns only non-sensitive node identity. Raw camera station identities are redacted to length and fingerprint in logs.
- No cloud network calls and local ATS hardening: StageCam, `StageCamSync`, `StageCamAI`, and `AndroidCompanion` send no analytics, crash telemetry, location data, or camera footage to external servers. `Config/Info.plist` scopes ATS strictly to local networking (`NSAllowsLocalNetworking`), `App/PrivacyInfo.xcprivacy` declares Required Reason APIs, `QuickTimeMovieStampingEngine` scrubs raw ISO-6709 GPS bytes from QuickTime `free` atoms whenever GPS embedding is disabled, and `StageCamAI` rejects remote URLs at runtime while verifying zero network API imports in source tests.
- Signing and build hygiene: Apple Team IDs and personal bundle-ID prefixes belong only in the gitignored `Config/Local.xcconfig`. `scripts/check-pin.sh --strict` and CI reject any tracked Team ID leak or unpinned OpenCine reference.
- Third-party code: Upstream `OpenCine` is pinned to an exact 40-character commit SHA verified by `scripts/check-pin.sh --strict`. Proprietary vendor SDKs (such as the private Insta360 iOS SDK or Atomos AirGlu BT SDK) are never committed to this repository.

## How we handle vulnerabilities

This process also applies to security issues found by maintainers, automated scans, or code reviews:

1. Record the finding in a private draft GitHub Security Advisory instead of a public issue or PR.
2. Develop and verify the fix privately with regression tests in `StageCamKitTests` (or `StageCamAppTests` / `StageCamUITests` / `StageCamSyncTests` / `StageCamAICoreTests` / `AndroidCompanion` unit tests).
3. Publish the fix in a release and disclose the advisory once patched.
