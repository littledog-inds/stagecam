# Future work

Findings that are real but outside the chunk that found them. Each names the chunk that should
own it. Move an item into that chunk's plan when the chunk starts; delete it here when done.

| # | Item | Found in | Owner |
|---|---|---|---|
| 1 | Add remaining Info.plist usage strings for iPhone mode: `NSBonjourServices` for iPhone discovery, camera/microphone strings (`NSCameraUsageDescription`, `NSMicrophoneUsageDescription`), and location-when-in-use if we ever read the current Wi-Fi name. (DJI `NSBluetoothAlwaysUsageDescription` and `NSLocalNetworkUsageDescription` added in Chunk 2.) | 1-1 | 1-5 (iPhone) |
| 3 | Bundle third-party LICENSE/NOTICE files into the app (a Licenses screen) before any distribution, even TestFlight. | 1-1 | Before first TestFlight |
| 4 | App icon artwork (the AppIcon set is empty; Xcode warns). | 1-1 | Any time |
| 5 | A `scripts/bump-opencine.sh` that updates Package.swift and OpenCinePin together, re-resolves and runs build + tests. | 1-1 | Before the first OpenCine upgrade |
| 7 | Let the user override the device role (e.g. an iPhone as controller, an old iPad as a camera). | 1-1 | 1-5 |
| 9 | Verify iPhone camera mode offline LAN / DHCP change / manual IP fallback alongside Keychain-stored show credentials. (DJI Keychain + offline LAN/DHCP verified in Chunk 2.) | plan review | 1-5 (iPhone) |
| 10 | Measure iPad mini 5 (A12, 3 GB RAM) memory, thermal state, and command latency as live previews are added one low-res stream at a time; auto-degrade previews so recording control never stalls. | plan review | Phase 3 |
| 12 | Update `THIRD_PARTY_NOTICES.md` line 21 from "Phase 1 chunk 4" to "Phase 1a chunk 3" when porting Multicam's GO 3S GPS Remote code. | 1-2 review | 1-3 |
| 13 | Zoom BTA-1 Bluetooth recorder/camera driver for **Zoom H4** recorder + **Zoom Q8n-4K** video camera (both with BTA-1 adapters): no public SDK exists; capture BLE GATT service/characteristic UUIDs and transport opcodes via macOS PacketLogger / Android HCI snoop and implement a thin `ZoomBLEDriver` alongside DJI/Insta360. | 1-2 user feedback | Phase 1b / Phase 2 |
| 14 | Investigate Pocket 3 command-channel stall observed in live `session.log`: after `completeRegistration()` ran while OpenCine's 1 Hz `0x00/0x8E` GET fired on `identityOnly`, Pocket 3 continued pushing `0x02/0x80` telemetry while ignoring outbound `pktType 0x05` commands (`0x8E` and `0x02/0x02`) until reconnect. Consider upstream OpenCine fix or automatic command-channel health probe/reconnect (never sending stop). | 1-2 hardware log | Upstream OpenCine / Phase 1b |
| 16 | Saved per-camera / show-wide DJI presets & live quick-controls: pre-roll push for Resolution/FPS (`0x02/0x18`), Color Mode / D-Log M (`0x02/0x42`), ISO/Shutter (`0x02/0x28`), plus live in-roll quick-select Zoom (`Commands.setZoom`) using OpenCine's `camcap_*` legal capability tables. | 1-2 user feedback | Phase 1b / Phase 3 |
| 17 | Filter or rate-limit high-frequency OpenCine `flip:` / `feed:` 1 Hz lines in `session.log` (or separate transport trace from show events) so 4 connected cameras do not roll the 256 KB diagnostic log every ~2 minutes during a recital. | 1-4 hardware log | Phase 1b |
