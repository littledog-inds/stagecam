# Future work

Remaining open physical hardware verification items outside completed software chunks. Major feature work is tracked in [GitHub Issues](https://github.com/littledog-inds/stagecam/issues); shipped software items from `v0.2.0` and `v0.5.0` have been removed.

| # | Item | Found in | Owner / Issue |
|---|---|---|---|
| 1 | Measure physical iPad mini 5 (A12, 3 GB RAM) memory, thermal state, Instruments SwiftUI redraws, and command latency across a sustained 4-camera live HEVC Woodstock soak, and sign off DJI pre-roll presets and live zoom on physical cameras. | Plan review / `#173` | `#14` (Endurance hardware gate) |
| 2 | Run two consecutive full-length 4-camera endurance rehearsals with deliberate controller disconnects and app restarts, including physical iPhone Camera Node endurance soak and offline LAN/DHCP/manual-IP checks. | Phase 1a gate | `#29` (Endurance hardware gate) |
| 3 | Capture isolated physical DJI DUML packets on Osmo Pocket 4 Pro, Pocket 3, Osmo Nano, and Action 6 to verify camera-body tally LED and system beep mute opcodes before enabling wire writes. | Stealth DUML research | `#79` (`Backlog`) |
| 4 | Complete physical camera and iPad bench sign-off for Action 6 Voice Control kill-switch (`#88`), OpenCine `eb302d29` station reuse (`#89`), Pocket 4 Pro sleeping BLE wake (`#90`), dual-protocol clock sync and R SDK highlight mirror (`#91`), Direct Camera Wi-Fi SoftAP offload (`#94`), Bring All Cameras to Current Wi-Fi (`#95`), Activity Log toast behavior (`#96`), Action 6 AVC `frame_num` drift recovery (`#200`), Stage Plot / Vision Auto-Aim (`#161`), and Venue Sound Check (`#148`, `#149`). | Post-`v0.5.0` sweep | `#107` (`Backlog`) |
| 5 | Capture isolated physical DJI DUML microphone input gain dB write packets before enabling automatic Venue Sound Check gain push. | Venue Sound Check | `#150` (Epic `#152`) |
| 6 | Capture physical Zoom H4essential and Zoom Q8n-4K BTA-1 BLE ATT/GATT service UUIDs and non-toggle transport opcodes (`docs/protocols/zoom-bta1.md`) to promote `ZoomBLEDriver` from `provisional-awaiting-capture` to `wire-confirmed`. | Hardware feedback | Bench capture (post-`#32`) |
| 7 | Complete physical bench verification of Insta360 GO 3S / X3/X4/X5/X6 / Luna BLE drivers, `AndroidCompanion/` single-file fMP4 APK builds on Samsung Galaxy and Google Pixel hardware, and manual desktop NLE import checks (Final Cut Pro, DaVinci Resolve, Premiere Pro; see `docs/metadata-nle-compatibility.md`). | Multi-vendor & NLE bench | Bench sign-off (post-`#26`, `#31`, `#33`, `#167`, `#169`) |
