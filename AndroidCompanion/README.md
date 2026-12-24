# StageCam Android Companion (`AndroidCompanion/`)

Open-source Kotlin + Android Camera2 companion app turning Samsung Galaxy (`0.6x` / `1x` / `3x` / `5x`), Google Pixel (`0.5x` / `1x` / `5x`), and other Android 9+ (`minSdk 28`, `targetSdk 35`) smartphones into StageCam local-LAN Camera Nodes.

Speaks the open **StageCam Camera Node LAN Protocol** ([`docs/protocols/stagecam-camera-node.md`](../docs/protocols/stagecam-camera-node.md)) byte-for-byte with StageCam iPad Controller (`StageCamKit/Sources/StageCamKit/PhoneCameraProtocol.swift`).

## Features & Hard Safety Rules

- **Camera2 physical lens enumeration (`PhysicalLensEnumerator`):** Inspects Camera2 logical multi-camera `physicalCameraIds` (API 28+) and standalone back-facing sensors, computes 35 mm equivalent focal lengths, and classifies `ultraWide` (`0.5x`/`0.6x`), `wide` (`1x`), `telephoto` (`3x`), and `superTelephoto` (`5x`). Lens and format switches are rejected with `recording_active` while rolling.
- **Crash-safe single-file consolidated MP4 (`FragmentedMp4Recorder` + `Mp4SegmentConsolidator`):** Encodes directly on device via hardware `MediaCodec` (`video/hevc` with `video/avc` fallback) + AAC audio into crash-safe IDR-aligned segments every `movieFragmentIntervalSeconds` (default `2.0` s) with off-muxer-lock atomic manifest writes (`AsyncManifestWriter`), then consolidates the take on stop into a single playable fragmented MP4 alongside `manifest.json` (carrying LAN clock sync, Camera2 optics/audio, take identity, and live cues) for direct editorial `.mov` handoff into `StageCamSync` (`AndroidTakeImporter`). A battery drop, thermal shutdown, or process kill preserves footage up to the last flushed segment, and legacy segmented takes remain readable.
- **Disconnect NEVER stops recording (`RecordingSafetyStateMachine` + `NodeSessionService`):** Closing the controller TCP socket, dropping Wi-Fi, restarting the iPad app, or stopping the LAN listener never calls `stopRecording()`. Reconnecting controllers receive an immediate `welcome(status)` with live `isRecording` and `activeTakeID`.
- **Zero-config NSD + manual IP fallback (`NsdAdvertiser`):** Advertises `_stagecam._tcp` with TXT metadata (`v`, `nodeID`, `name`, `model`, `port`, `platform=android`) via `NsdManager`, and always shows the device's Wi-Fi `IP:port` on-screen for venues that filter mDNS.
- **LAN clock offset alignment (`ClockSyncEstimator`):** Implements 4-timestamp NTP / [`RecSync-android`](https://github.com/MobileRoboticsSkoltech/RecSync-android) (Apache-2.0) `ping`/`pong` timestamping (`t1`, `t2`, `t3`, `t4`) with a minimum-RTT sliding window filter, wired into production Start/Stop manifest recording.
- **Honest preview, thermal gating, and zero-client efficiency:** Streams low-bitrate JPEG preview frames (`0x02` binary frames) only when requested by a connected client through a bounded slow-client outbound queue (`ClientOutboundQueue`), reports `preview_deferred` honestly during recording, halts preview at critical heat while restoring cleanly after cool-down, and avoids idle preview work when zero controllers are connected.

## Build & Test

Requires JDK 17, Android SDK 35, and Gradle 8.9+ (or Android Studio Ladybug+):

```sh
cd AndroidCompanion
gradle testDebugUnitTest      # Runs 34 Kotlin unit tests across 8 test files (protocol, consolidator, clock-sync, lens, safety, TCP loopback)
gradle assembleDebug          # Builds debug APK for Samsung Galaxy / Pixel testing
```

## Dependencies & Licensing

- **Project license:** MIT (see root `LICENSE`).
- **Runtime APK dependencies:** 100% Apache-2.0 (`androidx.*`, Kotlin stdlib, `kotlinx-coroutines-android`, `kotlinx-serialization-json`). Zero proprietary vendor SDKs and zero GPL/LGPL libraries.
- **Unit test runner:** JUnit 4 (EPL-1.0, `testImplementation` only; never packaged into APK).
- **Protocol & architecture references:** [`RecSync-android`](https://github.com/MobileRoboticsSkoltech/RecSync-android) (Apache-2.0, LAN clock alignment) and [`RootEncoder`](https://github.com/pedroSG94/RootEncoder) (Apache-2.0, Android Camera2 hardware encoding architecture), documented in `docs/reference-repos.md`.
