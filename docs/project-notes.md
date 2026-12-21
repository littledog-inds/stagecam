# Project notes — hardware findings, show tips, and test log

Technical background, hardware notes, and live test logs supporting [design.md](design.md).
`design.md` stays the source of truth for architecture; this file holds field notes and hardware
verification logs. Last updated 2026-12-21.

## Origin and core requirements

StageCam grew out of the frustration of juggling 3–4+ cameras from different vendors (DJI,
Insta360, iPhone, and external audio recorders) across separate vendor apps during live shoots.
Core goals captured from early design discussions:

1. Control multiple cameras from different vendors on one iPad screen: Start All / Stop All,
   per-camera status, battery health, firmware checks, and simultaneous multi-angle layout.
2. Sync chirp / timecode across all cameras and recorders.
3. Simultaneous live video previews without starving recording reliability on older iPads.
4. Keep the iPad as the dedicated controller so an iPhone can serve as an extra camera angle.
5. Support multiple camera families behind a brand-neutral driver seam (DJI, Insta360, iPhone,
   and future Bluetooth audio/video recorders such as Zoom BTA-1 gear).
6. Local Mac post-production sync, FCPXML multicam export, and 100% on-device AI editing.
7. Reuse proven open-source protocol work ([OpenCine](https://github.com/erik-sutton95/OpenCine)
   and [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote)) rather
   than reinventing camera protocols from scratch.

## Reference test bench

- **Controller:** iPad mini 5th generation (A12, iPadOS 26 — its last release) as the performance
  baseline, plus iPhone on iOS 26+ for universal build verification.
- **Build host:** Apple Silicon Mac with Xcode 26+ (verified on Xcode 27.3).
- **Show Wi-Fi reference profile:** Any 5 GHz WPA2 router on non-DFS channels 149–165 with AP/LAN
  client isolation disabled works. Reference profile tested on a GL.iNet Mudi 7 (`192.168.8.1`,
  5 GHz only, channel 149, 80 MHz `802.11ax`, pure `WPA2-Personal`, `random_bssid` off,
  **802.11k/v fast roaming off** (`ieee80211k=0`, `bss_transition=0`), client isolation off,
  `br-lan` multicast snooping off, 12h DHCP leases). Verify or apply on a Mudi 7 with
  `scripts/configure-mudi7.sh` (`--verify`, `--keep-key`, or interactive passphrase; no passwords
  stored in git).
- **Tested DJI cameras:** Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, Osmo Action 6.
- **Planned hardware targets:** Insta360 GO 3S (with Action Pod), Insta360 X6, iPhone (iOS 26+
  camera mode), Zoom H4 / Q8n-4K with BTA-1 Bluetooth adapters.

## Practical field notes for live shoots

- **Same frame rate everywhere** (e.g. 4K30) and **lock exposure** on tripod cameras so stage
  spotlights do not pump auto exposure.
- **Power:** Keep Auto Power Off set to Never or run cameras on USB-C power banks. DJI cameras
  shut down BLE when fully powered off and cannot cold-wake over Bluetooth.
- **Long takes:** The Pocket 3 splits files at ~16 GB with no loss; multiple clips per take are
  normal.
- **Audio:** Pick one master audio source for the final edit rather than cutting audio with video.
- **Only one controller per camera:** Fully close DJI Mimo and the Insta360 app on every nearby
  phone or iPad before connecting with StageCam.
- **Pocket 4 Pro stuck BLE / station-mode recovery:** If Pocket 4 Pro stops advertising on
  Bluetooth and neither a normal restart nor *Settings -> Wireless Connection -> Reset Connection*
  restores it, **hold the physical Record button on the Pocket 4 Pro for 10 seconds** for a deeper
  reboot.
- **Disable 802.11k/v fast roaming on the show router (`ieee80211k=0`, `bss_transition=0`):**
  Leaving 802.11k/v enabled caused Pocket 3 live previews to flicker and reconnect even with zero
  Wi-Fi `tx failed`. Disabling both immediately stabilized dual Pocket previews on the iPad mini 5.
- **Backup start/stop:** A DJI Mic 2 or Mic Mini 2S link button can start and stop recording on a
  connected Pocket 4-series camera.
- **External timecode option:** Pocket 4 Pro accepts a Tentacle Sync E mkII; Pocket 3 takes
  timecode via USB-C cable.
- **Dark-auditorium UX:** Every controller screen uses low-glare dark surfaces suitable for low
  display brightness during live performances.
- **Rehearse before a show:** Run a full-length rehearsal and verify sync in your NLE before
  relying on a new setup at a live event.

## Other tools evaluated

Besides the repositories in `docs/design.md` ("Existing tools and what to reuse"):

- **Final Cut Pro for iPad + Final Cut Camera:** real live multicam for up to four cameras, but
  iPhone/iPad only — DJI and Insta360 cameras cannot join.
- **Camera Tools for DJI:** controls Pocket 3, but Bluetooth group control covers Action/360 only,
  not Pocket 4/4 Pro.
- **BT Cam:** supports multiple brands including GO 3S and DJI Action/360, not the Pockets.
- **DJI Osmo GPS controller BLE protocol** (`dji-sdk` demo): covers Action/360 models, not the
  Pockets.

## Hardware test log

**2026-12-20 — Plan review & show router / Pocket diagnostics.**
- Configured and verified the Mudi 7 5 GHz profile (`scripts/configure-mudi7.sh`, 25/25 live
  UCI/bridge checks passing). Confirmed AP isolation off (`isolate=0`) and `br-lan` multicast
  snooping off (`0`), and that 5 GHz and 6 GHz cannot run simultaneously on the Mudi 7 chipset.
- Verified Pocket 4 Pro (`600 Mbps 802.11ax`) and Pocket 3 (`433 Mbps 802.11ac`) on channel 149
  with `0 tx failed` once 802.11k/v fast roaming was disabled.
- Documented the 10-second physical Record-button deep reboot for recovering a stuck Pocket 4 Pro
  BLE stack.

**2026-12-21 — GO 3S / Osmo Nano check & Phase 1a Chunks 1, 2, and 4 hardware sign-off.**
- Tested *Multicam: Action Cam Remote* with Insta360 GO 3S on iPad mini 5; connection proved
  unreliable, deferring GO 3S driver work to Phase 1a Chunk 3.
- Verified **4 DJI cameras simultaneously in StageCam** on iPad mini 5 (`iPadOS 26`): Osmo Pocket
  4 Pro, Osmo Pocket 3, Osmo Nano, and Osmo Action 6.
- Caught and fixed a UDP retransmit race where Pocket 4 Pro (`587 ms` ACK) and Action 6 (`722 ms`
  ACK) received a `300 ms` retransmit and returned `0xDF`: raised default retransmit delay to
  `1200 ms` and ignored late duplicate replies once `0x00` ACK lands.
- Caught and fixed Pocket 3 elapsed-second jitter (`0x02/0x80` vs `0x00/0x99`) falsely bumping
  `recordingEpoch` and invalidating `Stop All`.
- Added automatic model-agnostic BLE `0x07/0x48 00` AP-reset recovery when a camera stuck in a
  stale station-mode session times out on `0x07/0x07` over BLE. Verified live on Pocket 3,
  followed by clean **Start All (4)** and **Stop All (4)** across all four DJI cameras.
- Captured a Pocket 3 command-channel stall (`docs/future-work.md` #14) and `session.log` 1 Hz
  trace volume (`docs/future-work.md` #17) for future hardening.
