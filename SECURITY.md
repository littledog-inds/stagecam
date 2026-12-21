# Security policy

## Supported versions

Security fixes apply to the latest release on `main` (currently `0.1.x`, targeting iOS and iPadOS 26.0 or later).

| Version | Supported |
|---|---|
| `0.1.x` (latest) | Yes |
| `< 0.1.0` | No |

## Reporting a vulnerability

Do not report security vulnerabilities through public GitHub issues, pull requests, or discussions.

Report vulnerabilities privately through GitHub Security Advisories:

- https://github.com/littledog-inds/stagecam/security/advisories/new

Include as much of the following as you can so we can reproduce and assess the issue quickly:

- StageCam version or commit SHA
- Controller device, iPadOS/iOS version, and affected camera model/firmware (if relevant)
- Steps to reproduce or a minimal proof of concept
- Potential impact and any suggested remediation

We aim to acknowledge private reports within a few days and coordinate a fix and disclosure once validated.

## Security scope and boundaries

StageCam runs locally on an iPad or iPhone and communicates only with cameras on your local Bluetooth and show Wi-Fi network:

- **Credentials:** Show Wi-Fi passwords are stored only in the iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never backed up to other devices) and never written to `show-kit.json`, `session.log`, or git.
- **No cloud network calls:** StageCam sends no analytics, crash telemetry, or camera data to external servers.
- **Signing & build hygiene:** Apple Team IDs and personal bundle-ID prefixes belong exclusively in the gitignored `Config/Local.xcconfig`. `scripts/check-pin.sh --strict` and CI reject any tracked Team ID leak or unpinned OpenCine reference.
- **Third-party code:** Upstream `OpenCine` is pinned to an exact 40-character commit SHA verified by `scripts/check-pin.sh --strict`.

## How we handle vulnerabilities

This process also applies to security issues found by maintainers, automated scans, or code reviews:

1. Record the finding in a private draft GitHub Security Advisory rather than a public issue or PR.
2. Develop and verify the fix privately (with regression tests in `StageCamKitTests`).
3. Publish the fix in a release and disclose the advisory once patched.
