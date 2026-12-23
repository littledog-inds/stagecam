# Reference repositories

Open-source projects and protocol references StageCam builds on or tracks (architecture roles in [design.md](design.md)). Clone reference repos **outside** this repository (for example, `~/src/ref/<name>`); never vendor them in.

> **License boundary:** StageCam is MIT-licensed. Repositories marked `GPL-3.0`, `AGPL-3.0`, `NOASSERTION`, or `Unlicensed` are protocol and architecture references only; never copy code from them into StageCam. Proprietary or NDA-gated vendor SDKs (Insta360 iOS Camera SDK, Atomos AirGlu BT / UltraSync BLUE SDK) must never be committed to this repository.

## Core dependencies and DJI

| Project | License | Role | Notes / Docs |
|---|---|---|---|
| [OpenCine](https://github.com/erik-sutton95/OpenCine) | Apache-2.0 | Pinned SwiftPM dependency: DJI driver, multicam engine, timecode jam, media HTTP, Insta360 Luna | Pinned at `936570cc` |
| [OpenPocketCine](https://github.com/erik-sutton95/OpenPocketCine) | Apache-2.0 | Reference app & hardware protocol handbook (`opencapture.org`: Pocket 3, Pocket 4 Pro, Action 6, Pocket 2) | `handbook/src/content/docs/` |
| [Kaze for DJI](https://github.com/brianmerchant/Kaze-for-DJI) | MIT | Hardware-verified Pocket 3 DUML protocol (`01/01` + `09/A8` live view, `02/02` rec, `04/4C` gimbal, settings) | `docs/POCKET3_DUML_PROTOCOL.md`, `docs/CAMERA_SETTINGS_PROTOCOL.md` |
| [osmo-pocket-mac](https://github.com/jgalea/osmo-pocket-mac) | Apache-2.0 | Evidence that DJI station mode works over local LAN | — |
| [osmo-sync](https://github.com/Padomart/osmo-sync) | MIT | Hardware-verified DJI Osmo Wi-Fi media offload / HTTP clip pull without DJI Mimo (useful for `#11`) | `docs/PROTOCOL.md` |
| [Osmosis](https://github.com/KonradIT/osmosis) | MIT | Active upstream Android client for DJI Osmo (Action, Pocket, Nano) BLE, Wi-Fi media offload, clock sync (`00/6A` + Pocket 3 `00/4A`), highlights (`02/FF`), and RTMP | `MEDIA_PROTOCOL.md`, `docs/01-protocol-map.md` |
| [RB14/dji-vcam](https://github.com/RB14/dji-vcam) | MIT | DJI Mimo 2.12.1 DUML command map, DDS `0x00/0x99` topics, and Action 5 Pro `0x02/0x8E` PID catalog | `docs/camera-controls.md`, `docs/reference/duml-command-map.txt` |
| [faketap](https://github.com/HumanOffDuty/faketap) | MIT | Hardware-verified Pocket 4 Pro sleeping BLE wake reply (`00/2B`) and folded dark-screen notes | `notes/SLEEP-WAKE.md` |
| [cabina](https://github.com/Dagel4k/cabina) | MIT | Pocket 4 DUML command table and USB control findings | `docs/DUML_COMMANDS.md`, `docs/STATUS.md` |
| [osmovision](https://github.com/celebeing/osmovision) | Apache-2.0 | Pocket 4 Pro hardware notes (usable pan limits, 5 GHz DFS dropout findings) | `docs/hardware-notes.md` |
| [osmo-client](https://github.com/luisreysan/osmo-client) | MIT | Cross-platform Osmo Nano / Pocket 3 / Action 4 Wi-Fi control, `00/99` capability decoding, and ActiveTrack | `docs/PROTOCOL.md` |
| [nano-dash](https://github.com/levi2m/nano-dash) | Apache-2.0 | Osmo Nano BLE protocol and USB-recording hazard notes | `docs/PROTOCOL.md` |
| [open-action](https://github.com/longday/open-action) | MIT | Action 6 Android remote (Osmosis downstream): R SDK highlight tagging (`00/11`) and BLE wake advertiser | `EASY-ACTION-PARITY.md` |
| [lib-osmo-ble](https://github.com/yigitkonur/lib-osmo-ble) | MIT | Node.js Pocket 3 BLE DUML pairing (`fff5` / `fff4`) and gimbal telemetry | `PROTOCOL.md` |
| [AndroidStreamingCamera](https://github.com/tkleisas/AndroidStreamingCamera) | MIT | Extracted DJI Mimo 2.12.1 DUML request command table | `docs/dji_cmd_base_req_table.txt` |
| [MicControl-APP](https://github.com/qubik89/MicControl-APP) | Unlicense | Wire-confirmed DJI Mic Mini / Mic 3 `0x5B` USB protocol (including transmitter LED control) | `PROTOCOL.md` |
| [duml_parser_web_ui](https://github.com/kewl-ua/duml_parser_web_ui) | MIT | Single-file client-side browser DUML v1 frame & `.pcap`/`.pcapng` inspector | `index.html`, `docs/DUML-PROTOCOL.md` |
| [Osmo-GPS-Controller-Demo](https://github.com/dji-sdk/Osmo-GPS-Controller-Demo) | NOASSERTION (DJI sample; ref only) | Official DJI ESP32-C6 BLE remote (`0xAA` R SDK), thermal state (`1D/02`), and real-time GPS injection demo (Action 6 / 5 Pro / 4 / 360) | `docs/protocol_data_segment.md` |
| [osmo-action-remote](https://github.com/retweakeverything/osmo-action-remote) | MIT | Open-source Android BLE remote for DJI Osmo Action cameras with sleep/wake and highlight hardware notes | `docs/PROTOCOL.md` |
| [dji-osmo-ble-protocol](https://github.com/coolboy/dji-osmo-ble-protocol) | MIT | Pocket 3 BLE DUML pairing (`fff5` quirks) and wire specification | `PROTOCOL.md` |
| [dji-firmware-tools](https://github.com/o-gs/dji-firmware-tools) | GPL-3.0 (ref only) | Wireshark DUML dissector for packet inspection (legacy drone-era command names) | `comm_dissector/wireshark/dji-dumlv1-proto.lua` |
| [open-mimo-control](https://github.com/shiye515/open-mimo-control) | Unlicensed (ref only) | Hardware-tested Action 4 physical orientation (`02/8E` PID `0014`) and control-channel captures | `docs/protocol-raw/control-channel.md` |
| [openMimo](https://github.com/teliking/openMimo) | Unlicensed (ref only) | Public SDK value/enum schema reference (`GuiServiceCmd` for `cmdSet 0x53`) | `mimo/protocol/sdkvalue/schema.json` |

## Insta360

Insta360 cameras use two distinct wireless architectures:

1. GPS Remote BLE peripheral (`CE80`): the iPad advertises GATT service `CE80` (`CE81` camera writes, `CE82` notifications, `CE83` remote info) and GO 3S, X3, X4, X5, or Ace cameras connect as GATT clients for multi-camera record start/stop, timer telemetry, and live GPS injection without switching Wi-Fi.
2. Direct BLE (`BE80`) plus TCP `6666` UCD2/protobuf: client control, live H.264/HEVC preview, station-mode Wi-Fi join, and media offload (implemented for Luna Ultra and Luna Pro in pinned OpenCine `Insta360Protocol` and `Insta360Apple`).

| Project | License | Role | Notes / Docs |
|---|---|---|---|
| [OpenCine (`Insta360Protocol` / `Insta360Apple`)](https://github.com/erik-sutton95/OpenCine) | Apache-2.0 | Already in pinned checkout: UCD2/protobuf framing, BLE `BE80`, station join (`147`/`112`/`215`), 30 s keepalive, TCP `6666` preview and media (Luna Ultra/Pro gated via option `48`) | Local `docs/insta360/README.md` |
| [OpenInstaCine](https://github.com/erik-sutton95/OpenInstaCine) | Apache-2.0 | iOS/Android field monitor consuming OpenCine `Insta360Apple` (Luna Ultra) | Reference app |
| [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote) | MIT | iOS Swift multi-camera BLE controller for Insta360 (GO 3S / GPS Remote), GoPro, and DJI Action | Primary Swift reference for `CE80` |
| [insta360ctl](https://github.com/xaionaro-go/insta360ctl) | Unlicensed (ref only) | Go CLI documenting both Insta360 BLE architectures and Wi-Fi streaming | `doc/protocol.md` |
| [RideSync](https://github.com/llazzaro/RideSync) | MIT | ESP32 `CE80`/`CE81`/`CE82`/`CE83` GPS Remote BLE peripheral and live GPS injection (X5, GO 3S, ONE RS, DJI Osmo) | `docs/insta360_protocol.md` |
| [insta360_ble_esp32](https://github.com/pchwalek/insta360_ble_esp32) | MIT | BLE remote command table for X3 and ONE RS | — |
| [insta360-ble-api](https://github.com/samhaa/insta360-ble-api) | GPL-3.0 (ref only) | Python BLE and TCP `6666` Wi-Fi protobuf control | Reference only |
| [360-ble-remote](https://github.com/zjwhitehead/360-ble-remote) | Unlicensed (ref only) | BLE remote commands for X3, X4, and X5 | Reference only |
| [insta360-remote](https://github.com/elblogbruno/insta360-remote) | Unlicensed (ref only) | Android/WearOS BLE GPS remote and wake-on-BLE notes (X3) | `docs/PROTOCOL.md` |

## Zoom audio/video recorders and BLE timecode

Zoom does not publish an open BLE specification for the BTA-1 adapter (used by Zoom H4essential, Q8n-4K, F3, F6, and similar models), and separate Zoom lines use different control apps and GATT protocols. UltraSync BLUE (Atomos AirGlu BT) timecode over BLE is also a proprietary licensed stack that runs mutually exclusively with Zoom's own BLE control app on the recorder.

| Project | License | Role | Notes / Docs |
|---|---|---|---|
| [zoom-f8-ble-protocol](https://github.com/Ashtry197/zoom-f8-ble-protocol) | NOASSERTION (ref only) | Clean-room wire-confirmed BLE GATT reference for Zoom F8 / F8n / F8n Pro (transport, track arm, metering, vitals, SD browser, menu tree); does not cover H4/Q8n/F3/F6 directly, but documents Zoom's ATT capture method | Reference only |
| [PToB](https://github.com/yantisj2/PToB) | MIT | Experimental Precision Time over BLE periodic advertising and timing research (references Zoom F3 and UltraSync BLUE timing) | Research reference |
| [Awesome-REA](https://github.com/reacher-z/Awesome-REA) | MIT | Reverse-engineering case index covering BLE audio and firmware capture methodology | `docs/cases/firmware.md` |

## iPhones, Android phones (Samsung / Pixel), and Blackmagic Camera

Stock iPhone and Samsung/Android camera apps expose no remote-control API beyond basic Bluetooth HID volume-shutter triggers (no confirmed recording tally, lens selector, live preview, or timecode). Reliable phone camera integration requires one of two paths:

1. StageCam Camera Node mode: built into our universal iOS app using `AVCaptureSession` / `AVCaptureMultiCamSession`, paired with a thin open-source Android Camera2 companion speaking the same local mDNS/WebSocket/H.264-HEVC protocol. This gives full Samsung 0.6x/1x/3x/5x and iPhone Ultra Wide/Wide/Tele lens switching, confirmed recording, and synchronized cues.
2. Blackmagic Camera REST API: native on Blackmagic Cinema, Studio, and URSA hardware at `/control/api/v1/`. The free Blackmagic Camera iOS/Android app includes built-in Wi-Fi multi-camera control between Blackmagic app instances, though its mobile remote protocol is not an open third-party API.

| Project | License | Role | Notes / Docs |
|---|---|---|---|
| [Moblin](https://github.com/eerimoq/moblin) | MIT | Open-source iOS camera app with remote control, multi-lens capture, and SRT/LAN streaming | Swift iOS camera node reference |
| [HaishinKit.swift](https://github.com/HaishinKit/HaishinKit.swift) | BSD-3-Clause | Swift audio/video capture, hardware encoding, and SRT/RTMP/WHIP/WHEP streaming for iOS/iPadOS | Potential iPhone node streaming dep |
| [remote-shutter](https://github.com/security-union/remote-shutter) | Apache-2.0 | Peer-to-peer Wi-Fi iPhone live-preview viewfinder and remote shutter in Swift | Apple LAN discovery/preview pattern |
| [open-multicam](https://github.com/rami-maalouf/open-multicam) | Unlicensed (ref only) | Native `AVCaptureMultiCamSession` multi-lens recording architecture on iOS | Reference only |
| [RecSync-android](https://github.com/MobileRoboticsSkoltech/RecSync-android) | Apache-2.0 | Multi-Android smartphone synchronized video recording with sub-millisecond LAN clock alignment | Primary reference for Samsung/Android multi-cam sync |
| [RootEncoder](https://github.com/pedroSG94/RootEncoder) | Apache-2.0 | Android Kotlin/Java Camera2 hardware encoder plus SRT/RTSP/RTMP/UDP publisher | Potential Android companion streaming dep |
| [RemoteVideoCam](https://github.com/izivkov/RemoteVideoCam) | MIT | Offline-first Android Kotlin/Jetpack Compose LAN WebRTC camera broadcaster and monitor | Zero-config LAN negotiation reference |
| [airlive-bridge](https://github.com/airlive-project/airlive-bridge) | GPL-3.0 (ref only) | Open-source multi-iPhone switcher bridging Wi-Fi feeds to NDI/SRT/RTSP | Architecture reference only |
| [BMCamControl](https://github.com/PVCPC/BMCamControl) | MIT | Lightweight Blackmagic Camera REST API (`/control/api/v1/`) controller | Clean REST reference |
| [BM-Camera-Control-WebUI](https://github.com/DylanSpeiser/BM-Camera-Control-WebUI) | AGPL-3.0 (ref only) | Web UI exercising Blackmagic Camera Control REST and WebSocket APIs | Reference only |
| [blackmagic-camera-protocol](https://github.com/coral/blackmagic-camera-protocol) | Unlicensed (ref only) | Machine-readable `PROTOCOL.json` for Blackmagic BLE/SDI Camera Control Protocol | Reference only |
| [VDO.Ninja](https://github.com/steveseguin/vdo.ninja) | AGPL-3.0 (ref only) | Browser WebRTC director and multi-cam architecture (zero-install phone preview pattern) | Reference only |

## Useful places in OpenCine (at the pin)

- `Package.swift` header: module import rules to follow.
- `docs/dji/README.md`: `DJICameraSessionAdapter`, `DJIControlPort`, Apple transport (`OpenCineDJIApple`: Bluetooth discovery, Wi-Fi join, datalink, `DjiAppleMediaService`), hardware status.
- `docs/insta360/README.md`: `Insta360Protocol`, `Insta360Apple` (`LunaCameraBackend`, station mode, TCP `6666` preview and media).
- `docs/multicam/README.md`: `MulticamGroup`, `RecordPlan`, `RecordAll`, `TimecodeJam`.
- `Sources/OpenCineDJI/DJIIntegration.swift`: `DJISighting`, `DJISetup`, `DJIConnection`.
- `Sources/OpenCineDJI/DJIMediaHTTPSource.swift` and `Sources/OpenCineCameraVocabulary/MediaManifest.swift`: `MediaHTTP.Route` (`/v2?storage=<0|1>&path=<path>`).

## How OpenPocketCine consumes OpenCine (for comparison)

OpenPocketCine uses XcodeGen (`ios/project.yml`) with OpenCine as a sibling checkout pinned in `opencine-pins.txt`, Swift 5 language mode for its app shell, `TARGETED_DEVICE_FAMILY 1,2`, and Info.plist keys for Bluetooth, local network, camera, location (Wi-Fi name), and microphone, plus the Hotspot Configuration entitlement. StageCam pins OpenCine by SwiftPM commit SHA in `StageCamKit/Package.swift` and adds each Info.plist key and capability in the chunk that first needs it.
