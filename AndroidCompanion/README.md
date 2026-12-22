# StageCam Android Companion (`AndroidCompanion/`)

Open-source Kotlin + Android Camera2 companion app turning Samsung Galaxy (`0.6x` / `1x` / `3x` / `5x`), Google Pixel (`0.5x` / `1x` / `5x`), and other Android 9+ (`minSdk 28`, `targetSdk 35`) smartphones into StageCam local-LAN Camera Nodes.

Speaks the open **StageCam Camera Node LAN Protocol** ([`docs/protocols/stagecam-camera-node.md`](../docs/protocols/stagecam-camera-node.md)) byte-for-byte with StageCam iPad Controller (`StageCamKit/Sources/StageCamKit/PhoneCameraProtocol.swift`).

## Features & Hard Safety Rules

- **Camera2 physical lens enumeration (`PhysicalLensEnumerator`):** Inspects Camera2 logical multi-camera `physicalCameraIds` (API 28+) and standalone back-facing sensors, computes 35 mm equivalent focal lengths, and classifies `ultraWide` (`0.5x`/`0.6x`), `wide` (`1x`), `telephoto` (`3x`), and `superTelephoto` (`5x`). Lens and format switches are rejected with `recording_active` while rolling.
- **Crash-safe hardware H.264/HEVC recording (`FragmentedMp4Recorder`):** Encodes directly on device via hardware `MediaCodec` (`video/hevc` with `video/avc` fallback) + AAC audio and rolls `MediaMuxer` cleanly on IDR keyframes every `movieFragmentIntervalSeconds` (default `2.0` s) with an atomic JSON take manifest. A battery drop, thermal shutdown, or process kill preserves footage up to the last flushed segment.
- **Disconnect NEVER stops recording (`RecordingSafetyStateMachine` + `NodeSessionService`):** Closing the controller TCP socket, dropping Wi-Fi, restarting the iPad app, or stopping the LAN listener never calls `stopRecording()`. Reconnecting controllers receive an immediate `welcome(status)` with live `isRecording` and `activeTakeID`.
- **Zero-config NSD + manual IP fallback (`NsdAdvertiser`):** Advertises `_stagecam._tcp` with TXT metadata (`v`, `nodeID`, `name`, `model`, `port`, `platform=android`) via `NsdManager`, and always shows the device's Wi-Fi `IP:port` on-screen for venues that filter mDNS.
- **LAN clock offset alignment (`ClockSyncEstimator`):** Implements 4-timestamp NTP / [`RecSync-android`](https://github.com/MobileRoboticsSkoltech/RecSync-android) (Apache-2.0) `ping`/`pong` timestamping (`t1`, `t2`, `t3`, `t4`) with a minimum-RTT sliding window filter.
- **Backpressure-safe LAN preview:** Streams low-bitrate JPEG preview frames (`0x02` binary frames) when requested by the controller and drops frames immediately whenever a socket write is in flight or thermal state hits `critical`.

## Build & Test

Requires JDK 17, Android SDK 35, and Gradle 8.9+ (or Android Studio Ladybug+):

```sh
cd AndroidCompanion
gradle testDebugUnitTest      # Runs pure-Kotlin protocol, clock-sync, lens, safety, and TCP loopback tests
gradle assembleDebug          # Builds debug APK for Samsung Galaxy / Pixel testing
```

## Dependencies & Licensing

- **Project license:** MIT (see root `LICENSE`).
- **Runtime APK dependencies:** 100% Apache-2.0 (`androidx.*`, Kotlin stdlib, `kotlinx-coroutines-android`, `kotlinx-serialization-json`). Zero proprietary vendor SDKs and zero GPL/LGPL libraries.
- **Unit test runner:** JUnit 4 (EPL-1.0, `testImplementation` only; never packaged into APK).
- **Protocol & architecture references:** [`RecSync-android`](https://github.com/MobileRoboticsSkoltech/RecSync-android) (Apache-2.0, LAN clock alignment) and [`RootEncoder`](https://github.com/pedroSG94/RootEncoder) (Apache-2.0, Android Camera2 hardware encoding architecture), documented in `docs/reference-repos.md`.
