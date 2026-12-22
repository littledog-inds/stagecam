# Third-party notices

StageCam is licensed under the MIT License (see [LICENSE](LICENSE)). Any binary distribution (TestFlight, App Store, or builds shared outside personal development devices) must ship the upstream licenses and NOTICE files listed below inside the app bundle, as Apache License 2.0 section 4 and the MIT License require.

## OpenCine (linked as a Swift package)

- Source: https://github.com/erik-sutton95/OpenCine
- Pinned revision: `936570cc38416701be5669f7d33c838b574d478f` (see `StageCamKit/Package.swift`)
- License: Apache License 2.0
- Copyright 2026 Erik Sutton and OpenCine contributors
- Upstream `LICENSE`, `NOTICE`, and `THIRD-PARTY-NOTICES.md` live in the resolved SwiftPM checkout (Xcode: Package Dependencies > OpenCine).

Linked products: `OpenCineCore`, `OpenCineMulticam`, `OpenCineDJI`, `OpenCineDJIApple`, `Insta360Protocol`, and `Insta360Apple` (plus their transitive dependencies `OpenCineMedia`, `OpenCineMotion`, `OpenCineCameraVocabulary`, and `CKcp`).

## KCP (`ikcp`, linked via OpenCine `CKcp`)

- Source: https://github.com/skywind3000/kcp (vendored inside OpenCine `Sources/CKcp/ikcp.c` and `ikcp.h`)
- License: MIT License (full text bundled in `StageCamKit/Sources/StageCamKit/Resources/CKCP-LICENSE.txt`)
- Copyright (c) 2017 Lin Wei (`skywind3000`)

## Open-source protocol references (MIT)

- Multicam: Action Cam Remote (https://github.com/dstrat28/action-multicam-remote), MIT License: reference for Insta360 `CE80` GPS Remote BLE peripheral architecture.
- RideSync (https://github.com/llazzaro/RideSync) and `insta360_ble_esp32` (https://github.com/pchwalek/insta360_ble_esp32), MIT License: clean-room references for Insta360 X3/X4/X5/X6 `CE80` GPS Remote command framing and display parsing.
- `diamondfsd/luna-ai-cut`, MIT License (Copyright (c) 2026 diamondfsd): upstream Luna protocol research reference documented in OpenCine `THIRD-PARTY-NOTICES.md`. No proprietary Insta360 SDK files are committed or linked.
- `MobileRoboticsSkoltech/RecSync-android` (https://github.com/MobileRoboticsSkoltech/RecSync-android), Apache License 2.0: architecture reference for 4-timestamp LAN clock-offset alignment (`ping`/`pong`) in `PhoneCameraProtocol` and `AndroidCompanion/`.
- `pedroSG94/RootEncoder` (https://github.com/pedroSG94/RootEncoder), Apache License 2.0: architecture reference for Android Camera2 hardware `MediaCodec` surface encoding in `AndroidCompanion/`.
- `AndroidCompanion/` runtime libraries (`androidx.*`, Kotlin stdlib, `kotlinx-coroutines-android`, `kotlinx-serialization-json`): Apache License 2.0. Zero proprietary vendor SDKs are linked.

## AI-generated documentation demo stills

The four small-club camera angle stills under `docs/screenshots/demo-stills/` (`cam1-wide.jpg` through `cam4-stage-left.jpg`) are original AI-generated fictional concert frames created solely for Debug iPad Simulator README screenshots (`scripts/screenshots.sh`). They are marked `DEMO · AI-GENERATED STILLS` in the captured screenshot, are never bundled into Release app binaries, and never appear on physical devices.

## Trademarks and non-affiliation

StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, Samsung, Blackmagic Design, or Apple. All product names, camera model names, and trademarks belong to their respective owners and appear here solely to identify compatible hardware.
