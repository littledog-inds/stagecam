# Third-party notices

StageCam is licensed under the MIT License (see [LICENSE](LICENSE)). Any binary distribution (TestFlight, App Store, or builds shared outside personal development devices) must ship the upstream licenses and NOTICE files listed below inside the app bundle, as Apache License 2.0 section 4 and the MIT License require.

## OpenCine (linked as a Swift package)

- Source: https://github.com/erik-sutton95/OpenCine
- Pinned revision: `936570cc38416701be5669f7d33c838b574d478f` (see `StageCamKit/Package.swift`)
- License: Apache License 2.0
- Copyright 2026 Erik Sutton and OpenCine contributors
- Upstream `LICENSE`, `NOTICE`, and `THIRD-PARTY-NOTICES.md` live in the resolved SwiftPM checkout (Xcode: Package Dependencies > OpenCine).

Linked products: `OpenCineCore`, `OpenCineMulticam`, `OpenCineDJI`, and `OpenCineDJIApple` (plus their transitive dependencies `OpenCineMedia`, `OpenCineMotion`, and `OpenCineCameraVocabulary`).

## Planned upstream references (not yet ported)

- Multicam: Action Cam Remote (https://github.com/dstrat28/action-multicam-remote), MIT License: planned reference for Insta360 GO 3S `CE80` GPS Remote and extra Bluetooth camera drivers in Phase 1a Chunk 3 and Phase 1b Chunk 8. Keep its copyright header and license notice on any ported files.

## AI-generated documentation demo stills

The four small-club camera angle stills under `docs/screenshots/demo-stills/` (`cam1-wide.jpg` through `cam4-stage-left.jpg`) are original AI-generated fictional concert frames created solely for Debug iPad Simulator README screenshots (`scripts/screenshots.sh`). They are marked `DEMO · AI-GENERATED STILLS` in the captured screenshot, are never bundled into Release app binaries, and never appear on physical devices.

## Trademarks and non-affiliation

StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, Samsung, Blackmagic Design, or Apple. All product names, camera model names, and trademarks belong to their respective owners and appear here solely to identify compatible hardware.
