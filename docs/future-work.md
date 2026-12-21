# Future work

Findings that are real but outside the chunk that found them. Each names the chunk that should
own it. Move an item into that chunk's plan when the chunk starts; delete it here when done.

| # | Item | Found in | Owner |
|---|---|---|---|
| 1 | Add Info.plist usage strings when the code first uses each API: `NSBluetoothAlwaysUsageDescription`, `NSLocalNetworkUsageDescription` (+ `NSBonjourServices` for iPhone discovery), camera/microphone strings for iPhone mode, and location-when-in-use if we read the current Wi-Fi name. OpenCineDJIApple is already linked, so any call into its Bluetooth or Wi-Fi code before these keys exist will crash. | 1-1 | 1-2 (DJI), 1-5 (iPhone) |
| 2 | Check OpenCine's Pocket 4P/3 station-join path before adding **Hotspot Configuration** (`NEHotspotConfiguration`) or Access Wi-Fi Information entitlements: if Pockets join Mudi 7 over BLE while the iPad stays on Mudi 7, Hotspot Configuration may be unnecessary. Needs the paid account (active) only if used. | 1-1 / plan review | 1-2 |
| 3 | Bundle third-party LICENSE/NOTICE files into the app (a Licenses screen) before any distribution, even TestFlight. | 1-1 | Before first TestFlight |
| 4 | App icon artwork (the AppIcon set is empty; Xcode warns). | 1-1 | Any time |
| 5 | A `scripts/bump-opencine.sh` that updates Package.swift and OpenCinePin together, re-resolves and runs build + tests. | 1-1 | Before the first OpenCine upgrade |
| 6 | CI build: added `.github/workflows/ci.yml` (`macos-26`, `check-pin.sh --strict`, `build.sh`, `test.sh`; `actionlint` + `zizmor` clean) in Chunk 1; verify first green run on GitHub Actions once pushed (and optionally migrate to an org reusable workflow later). | 1-1 / plan review | 1-1 / 1-2 (verify on first push) |
| 7 | Let the user override the device role (e.g. an iPhone as controller, an old iPad as a camera). | 1-1 | 1-4 or 1-5 |
| 8 | Controller UI is dark and usable at low screen brightness (dark auditorium; don't disturb the audience), with screen auto-lock disabled (`isIdleTimerDisabled = true`) while armed/recording. Applies to every show-time screen. | design chat / plan review | 1-4 (Start/Stop All and status) |
| 9 | Store show-network Wi-Fi credentials in Keychain, verify offline LAN / DHCP change / manual IP fallback, and confirm Mudi 7 AP/client isolation is off. | plan review | 1-2 (DJI), 1-5 (iPhone) |
| 10 | Measure iPad mini 5 (A12, 3 GB RAM) memory, thermal state, and command latency as live previews are added one low-res stream at a time; auto-degrade previews so recording control never stalls. | plan review | Phase 3 |
| 11 | Clear stale battery/storage/timecode display fields on disconnected tiles (or label them as last-seen with timestamp) so reconnect does not briefly flash old values to blank. | 1-2 review | 1-4 |
| 12 | Update `THIRD_PARTY_NOTICES.md` line 21 from "Phase 1 chunk 4" to "Phase 1a chunk 3" when porting Multicam's GO 3S GPS Remote code. | 1-2 review | 1-3 |
| 13 | Zoom BTA-1 Bluetooth recorder/camera driver for **Zoom H4** recorder + **Zoom Q8n-4K** video camera (both with BTA-1 adapters): no public SDK exists; capture BLE GATT service/characteristic UUIDs and transport opcodes via macOS PacketLogger / Android HCI snoop and implement a thin `ZoomBLEDriver` alongside DJI/Insta360. | 1-2 user feedback | Phase 1b / Phase 2 |
| 14 | Investigate Pocket 3 command-channel stall observed in live `session.log`: after `completeRegistration()` ran while OpenCine's 1 Hz `0x00/0x8E` GET fired on `identityOnly`, Pocket 3 continued pushing `0x02/0x80` telemetry while ignoring outbound `pktType 0x05` commands (`0x8E` and `0x02/0x02`) until reconnect. Consider upstream OpenCine fix or automatic command-channel health probe/reconnect (never sending stop). | 1-2 hardware log | 1-4 / upstream OpenCine |
| 15 | Preferences screen + low-battery alarm & estimated runtime per camera: surface `0x02/0x80` remaining record time (`@17`), battery drain-rate ETA, configurable warn/critical battery thresholds + subtle auditorium visual/haptic alert, keep-awake toggle, and log export. | 1-2 user feedback | 1-4 |
| 16 | Saved per-camera / show-wide DJI presets & live quick-controls: pre-roll push for Resolution/FPS (`0x02/0x18`), Color Mode / D-Log M (`0x02/0x42`), ISO/Shutter (`0x02/0x28`), plus live in-roll quick-select Zoom (`Commands.setZoom`) using OpenCine's `camcap_*` legal capability tables. | 1-2 user feedback | Phase 1b / Phase 3 |
