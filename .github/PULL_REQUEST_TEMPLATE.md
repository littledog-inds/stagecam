## Summary

<!-- Describe what this pull request changes and why. -->

Closes #

**Type of change:** <!-- e.g. bug fix / feature / driver / security / CI / docs -->

## Verification Checklist

- [ ] `scripts/check-pin.sh --strict` passes (exact OpenCine SHA pin, zero tracked `DEVELOPMENT_TEAM` leaks)
- [ ] `scripts/build.sh` passes (iOS Simulator Debug + unsigned arm64 Release Device)
- [ ] `scripts/test.sh` passes on macOS host and iPad Simulator
- [ ] `scripts/ui-qa.sh` passes on iPad mini and iPhone Simulators (when UI or layout code changed)
- [ ] `swift test --package-path StageCamSync`, `swift test --package-path StageCamAI`, and `AndroidCompanion` tests pass (when touched)
- [ ] Recording safety rules preserved (never stop on disconnect, unknown state stays unknown, separate Start/Stop controls, hardware-verified capability gate)
- [ ] No secrets, Wi-Fi passwords, Apple Team IDs, private vendor SDKs, or local agent configs (`AGENTS.md`, `CLAUDE.md`, `Config/Local.xcconfig`) are staged
- [ ] Refreshed `docs/screenshots/*.png` via `scripts/screenshots.sh` if UI changed, and updated docs / tests as needed

## Hardware Verification / Screenshots (if applicable)

<!-- Note real camera models, firmware versions, iPadOS version, or attach screenshots. -->
