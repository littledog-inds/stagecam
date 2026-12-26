# Project notes: hardware findings, show tips, and test log

Hardware notes, router settings, and live test logs supporting [design.md](design.md). `design.md` holds the original architecture design; this file holds field notes and device test outcomes. Last updated 2026-12-24.

## Origin and goals

StageCam started because juggling three or four cameras from different vendors (DJI, Insta360, phones, and external audio recorders) across separate vendor apps breaks down during live shoots. Core goals:

1. Control multiple cameras from different vendors on one iPad screen with coordinated Start All / Stop All, battery and firmware telemetry, and multi-angle layout.
2. Provide reliable timecode and audio sync (in-camera timecode where supported, LTC chirp, and per-take cue sidecars).
3. Stream simultaneous live video previews with A12 thermal guardrails so recording control never stalls on older iPads.
4. Keep the iPad as the dedicated controller so an iPhone or Android phone can run as an extra camera angle.
5. Keep drivers behind a brand-neutral seam (`CameraSessionController`) for DJI, Insta360, iPhone, Android, and Zoom BTA-1 gear.
6. Run local Mac post-production sync, FCPXML multicam export, and 100% on-device AI editing with zero cloud uploads.
7. Build on verified open-source protocol work ([OpenCine](https://github.com/erik-sutton95/OpenCine) and [reference-repos.md](reference-repos.md)) instead of reinventing camera protocols.

## Reference test bench

- Controller: iPad mini 5th generation (A12, iPadOS 26) as the performance baseline, iPad mini (A20 Pro, iPadOS 26) as the secondary controller test unit, plus an iPhone on iOS 26+ for universal build verification.
- Build host: Apple Silicon Mac with Xcode 26+ (verified locally on Xcode 27.3 and in `macos-26` CI on Xcode 26.6).
- Show Wi-Fi reference profile: any 5 GHz WPA2 router on non-DFS channels 149 to 165 with AP/LAN client isolation and 802.11k/v fast roaming disabled. Verified on a GL.iNet Mudi 7 (`192.168.8.1`, 5 GHz only, channel 149, 80 MHz `802.11ax`, pure `WPA2-Personal`, `random_bssid` off, `ieee80211k=0`, `bss_transition=0`, client isolation off, `br-lan` multicast snooping off, 12h DHCP leases) via `scripts/configure-mudi7.sh`.
- Hardware-verified DJI cameras: Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, and Osmo Action 6.
- Implemented drivers awaiting physical bench sign-off: Insta360 GO 3S, Insta360 X3/X4/X5/X6 & Luna, iPhone Camera Node (physical endurance soak `#29`), Android (Samsung/Pixel) Camera2 companion node (`AndroidCompanion/`), and Zoom H4essential / Q8n-4K BTA-1 (physical ATT/GATT capture).

## Practical field notes for live shoots

- Match frame rates across cameras (for example, 4K30) unless an intentional slow-motion override is set, and lock exposure on tripod cameras so stage spotlights do not pump auto exposure.
- Keep Auto Power Off set to Never or run cameras on USB-C power banks. DJI cameras shut down BLE when powered completely off and cannot cold-wake over Bluetooth.
- Long takes: Pocket 3 splits files at roughly 16 GB with no dropped frames; multiple clips per take are expected, and `StageCamSync` groups sequential split files onto a single multicam angle.
- Audio: pick one master audio track for the final edit instead of cutting audio with every camera angle.
- Run one controller per camera: force-quit DJI Mimo and the Insta360 app on every nearby phone or iPad before connecting with StageCam.
- Pocket 4 Pro stuck BLE / station-mode recovery: if Pocket 4 Pro stops advertising on Bluetooth and neither a normal restart nor `Settings > Wireless Connection > Reset Connection` restores it, hold the physical Record button on the Pocket 4 Pro for 10 seconds for a deeper reboot.
- Disable 802.11k/v fast roaming on the show router (`ieee80211k=0`, `bss_transition=0`). Leaving 802.11k/v enabled caused Pocket 3 live previews to flicker and reconnect even with zero Wi-Fi `tx failed`. Disabling both immediately stabilized dual Pocket previews on the iPad mini 5.
- Backup start/stop: a DJI Mic 2 or Mic Mini 2S link button can start and stop recording on a connected Pocket 4-series camera.
- External timecode option: Pocket 4 Pro accepts a Tentacle Sync E mkII; Pocket 3 takes timecode over USB-C.
- Dark-auditorium UX: all controller screens use dark, low-glare surfaces with one-tap Auditorium Dim Mode readable at low display brightness.
- Rehearse before a show: run full-length rehearsals and verify sync in your NLE before relying on a new kit at a live event.

## Other tools evaluated

Besides the protocol repositories listed in [reference-repos.md](reference-repos.md):

- Final Cut Pro for iPad + Final Cut Camera: true live multicam for up to four cameras, restricted to Apple devices only (DJI and Insta360 cannot join).
- Camera Tools for DJI: controls Pocket 3, while Bluetooth group control covers Action/360 only and omits Pocket 4/4 Pro.
- BT Cam: supports multiple brands including GO 3S and DJI Action/360, excluding Pockets.
- Blackmagic Camera app (iOS and Android): free multi-cam Wi-Fi remote between Blackmagic app instances, without an open third-party mobile API.

## Hardware test log

### 2026-12-20: Router profile and dual Pocket Wi-Fi diagnostics

- Configured and verified the Mudi 7 5 GHz profile (`scripts/configure-mudi7.sh`, 25/25 live UCI and bridge checks passing). Confirmed AP isolation off (`isolate=0`), `br-lan` multicast snooping off (`0`), and that 5 GHz and 6 GHz cannot run simultaneously on the Mudi 7 radio.
- Verified Pocket 4 Pro (`600 Mbps 802.11ax`) and Pocket 3 (`433 Mbps 802.11ac`) on channel 149 with `0 tx failed` after disabling 802.11k/v fast roaming.
- Documented the 10-second physical Record-button deep reboot for recovering a stuck Pocket 4 Pro BLE stack.

### 2026-12-21: Four-camera DJI sign-off, Woodstock live mosaic, metadata sidecars, and Pocket 3 stall root cause

- Tested *Multicam: Action Cam Remote* with Insta360 GO 3S on iPad mini 5; connection proved unreliable, so GO 3S driver work was built clean-room in Phase 1a Chunk 3.
- Verified four DJI cameras simultaneously in StageCam on iPad mini 5 (`iPadOS 26`): Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, and Osmo Action 6.
- Fixed a UDP retransmit race where Pocket 4 Pro (`587 ms` ACK) and Action 6 (`722 ms` ACK) received a `300 ms` retransmit and answered `0xDF`: raised default retransmit delay to `1200 ms` and ignored late duplicate replies once `0x00` ACK lands.
- Fixed Pocket 3 elapsed-second jitter (`0x02/0x80` vs `0x00/0x99`) that bumped `recordingEpoch` and blocked `Stop All`.
- Added model-agnostic BLE `0x07/0x48 00` AP-reset recovery when a camera stuck in a stale station session times out on `0x07/0x07` over BLE, verified live on Pocket 3 with clean `Start All (4)` and `Stop All (4)`.
- Merged PR `#13` (`#10`): pure full-screen Woodstock live HEVC/AVC mosaic, A12 thermal guardrails, saved DJI pre-roll presets, capability-gated live zoom, two-phase `Connect All`, Pocket 3 BLE-close-before-LAN-discovery fix, and 1 Hz `flip:` / `feed: delivery` log filtering.
- Diagnosed the Pocket 3 `stopRecording` `5004 ms outcomeUnknown` stall from live iPad `session.log`: the live-view stall keepalive fired `reRegister()` + `liveViewPrepare()` + `09/A8` 13 times while Pocket 3 was actively recording, wedging its DUML command channel.
- Fixed in PR `#22` (`#12`): blocked live-view stall recovery and `reRegister()` whenever a camera is recording, never called `reRegister()` on Pocket 3, capped preview recovery to two attempts, and switched Pocket 3 live-view startup to Kaze's hardware-confirmed `01/01 START -> 09/A8 -> 01/01 IDLE` sequence.

### 2026-12-22: 4-camera live Woodstock sign-off, Pocket 3 warm hardware VT decode, `v0.2.0`, and `v0.5.0` software completion

- Completed `v0.2.0` feature set on `main`: About StageCam (`#45`), pre-roll Frame Rate Mismatch guard (`#46`), global BLE serialization + Wi-Fi subnet mismatch audit + harmonic 2x/4x/8x FPS quiet mode (`#48`), and wireless clip / `.LRF` proxy offload (`#50`).
- Diagnosed Pocket 3 blank live preview while recording on physical iPad mini 5 (`iPadOS 26`) using live telemetry, OpenCine issue `#177`, Kaze's `POCKET3_DUML_PROTOCOL.md`, and Apple `AVSampleBufferDisplayLayer` docs:
  1. Pocket 3 emits one opening H.264/AVC IDR at connection followed by continuous 30 fps `NAL 1` P-slices with zero periodic GOPs. Discarding the opening IDR while Woodstock was closed broke the H.264 DPB reference chain.
  2. Pocket 3's idle `09/A8` live-view enable uses receiver `0x41` (`type 0x01, id 2`), not `0x08` (Pocket 4 Pro HEVC receiver).
- Implemented `WarmHardwareVideoDecoder` (persistent hardware-accelerated `VTDecompressionSession` started at `adoptDatalink`, bounded pending frame queue, presentation-only Woodstock attach/detach, `0x41` idle priming while confirmed stopped) in PR `#61` (`#60`).
- Verified live on all four physical DJI cameras simultaneously on iPad mini 5 (`session-p3-verified.log`): `startAll targets=4 confirmed=4 failed=0`, Pocket 3 rendered live hardware-decoded AVC in `39 ms` while recording (`warmVT firstOutput hw=true codec=AVC`, zero commands sent while rolling), alongside Pocket 4 Pro (`67 ms`, HEVC), Action 6 (`101 ms`, AVC), and Osmo Nano (`426 ms`, AVC).
- Observed DUML `0xD8` refusal when Action 6's SD card filled mid-soak; added prominent storage fill bars, `LOW`/`FULL` badges in Controls and Woodstock, and `"Storage full or missing SD card (0xD8)"` mapping, plus persistent `Role · Camera` labels on every Woodstock cell (`#61`).
- Completed the `v0.5.0` software milestones across 23 merged PRs (`#49`, `#51`, `#53` to `#59`, `#67` to `#71`, `#73`, `#74`, `#76` to `#78`, `#80`, `#82`, `#84`, `#85`): multi-vendor drivers (Insta360 GO 3S & X3/X4/X5/X6 & Luna, iPhone Camera Node, Android Camera2 Companion, Zoom BTA-1 transmit-guarded driver), Controls & Woodstock UX polish (inline live preview, DJI Camera Inspector, Auditorium Stealth `Unverified DUML` gating, multi-lens selector, PPM audio meters, embedded Git/CI build metadata), Broadcast Control Room (Virtual Live Switcher, EVS-style Highlight & Typed Cue Pad, Shot Recall Presets), SMPTE 12M LTC chirp, OpenCine `TimecodeJam`, and local macOS post-production CLIs (`StageCamSync` and `StageCamAI`).
- Open physical bench gates tracked explicitly: `#14` (sustained A12 4-camera live Woodstock soak telemetry + preset/zoom sign-off), `#29` (two full-length 4-camera endurance rehearsals + iPhone endurance soak), `#79` (isolated physical DUML packet capture for Osmo tally LED / beep mute), and `#107` (post-`v0.5.0` physical bench checklist).

### 2026-12-23: Action 6 Mimo `rvictl` capture, Osmo Nano LAN audit, and post-`v0.5.0` hardening sweep

- Captured 55,889 CRC-valid DUML frames from DJI Mimo against physical Osmo Action 6 (`ac206`, FW `01.05.0803`) over macOS USB `rvictl` (zero VPN). Confirmed zero `0x02/0x8E` SETs and zero LED, system-beep, or front-screen toggles in DJI Mimo; resolved all 11 polled Action 6 `0x02/0x8E` PIDs and recorded findings in `#79` and `docs/protocols/dji-stealth-duml.md` (`#87` / PR `#93`).
- Audited live `session.log` from iPad mini (A20 Pro) during an Osmo Nano commissioning session: `OsmoNano-154D` joined `SHOW` cleanly (`-46 dBm`, TCP `7001` reachable from Mac), while 18 iPad LAN discovery sweeps returned `0` candidates with no diagnostic breakdown because probe `.waiting(error)` and Local Network denial states were collapsed into `false`.
- Landed 15 PRs on `main` (`530bd31`, expanding `StageCamKit` to 439 tests across 43 suites, all reviewed with Codex `gpt-6.3-astra` High): OpenCine `eb302d29` station reuse bump (`#100`), Action 6 Voice Control pre-show kill-switch (`#98`), Pocket 4 Pro sleeping BLE `0x00/0x2B` wake (`#99`), dual-protocol clock sync and R SDK highlight mirror (`#106`), 27-byte Audio DSP and `0x00/0x99` logical-count codecs (`#97`), Direct Camera Wi-Fi SoftAP mode (`#114`), Bring All Cameras to Current Wi-Fi with per-SSID Keychain vault (`#116`), scrollable Activity Log and toast lifespan (`#109`), P0 recording-epoch and 2-bit `0x02/0x80` transition safety (`#112`), structured LAN discovery diagnostics and shared sweeps (`#113`), exclusive playback ownership and HTTP `Content-Range` media offload hardening (`#108`), active 27-byte Audio DSP / `218` degree pan clamp / readback confirmation / format-poke hardening (`#115`), and Pocket 3 warm-prime reset / VideoToolbox / strict Nano dock / operator hints (`#117`).

### 2026-12-24: Pocket 3 audio scale fix, Action 6 AVC preview drift fix, editorial `.mov` stamping, Stage Plot, A20 Pro 31-minute soak, and `v0.6.0` release

- Diagnosed Pocket 3 `cam_audio_status_v2` audio meters pinning red at `0.0 dBFS` from live clap-test `session.log`: Pocket 3 reports a `0...100` percentage scale (`.percent0To100`) rather than the `0...14` segment scale used on Action 6, Osmo Nano, and Pocket 4 Pro. Fixed in PR `#155` (`#147`).
- Diagnosed Pocket 3 mid-session live preview stalls while idle and wired confirmed-stopped stall recovery plus explicit `PREVIEW STALLED` badge semantics (`#159` / PR `#165`).
- Diagnosed cumulative blocky, smeared, washed-out Osmo Action 6 live AVC preview degradation over multi-camera Wi-Fi (which cleared immediately upon hitting Record): whole-frame P-frame drops escaped OpenCine's `HevcDepacketizer` without firing `onVideoDiscontinuity`, and iOS hardware H.264 error concealment compounded residual drift indefinitely on long/non-periodic idle GOPs. Fixed in PR `#202` (`#200`) with ITU-T H.264 SPS and slice `frame_num` continuity validation, `requiresFlushToResumeDecoding` flushing, rate-limited idle `0x09/0xA8` IDR refresh (zero commands while recording), recording-safe hold release + post-stop refresh, and manual `Refresh Preview` access while streaming.
- Empirically verified `QuickTimeMovieStampingEngine` (`#167` / PR `#188`) on APFS: `clonefile` copy-on-write staging (`0.22 ms`) + `AVMutableMovie` header rewrite (`1.30 ms`), plus Reader/Writer passthrough fallback whenever GPS stripping is active because `AVMutableMovie` leaves prior `moov` GPS bytes inside a `free` atom on disk. Documented NLE verification status in [metadata-nle-compatibility.md](metadata-nle-compatibility.md).
- Completed three full epics on `main`: Epic `#153` (dark-auditorium UX waves, preview-first cards, What's New, `PrivacyInfo.xcprivacy`, fail-closed Camera Node auth, Dynamic Type/VoiceOver, iPadOS 26 commands, monorepo CI, and dual-Simulator `StageCamUITests` in `scripts/ui-qa.sh`), Epic `#170` (`VideoMetadataPreferences`, QuickTime `.mov` stamping, iPhone native metadata/`startPTS`, Android single-file fMP4 consolidation), and Epic `#177` (Phone/Android reliability, A12 render/telemetry isolation, linear-time FCPXML/offload hot paths, shared UI primitives, and modularization of `DJIStationSession` and `StageControllerStore`), plus Stage Plot + multi-gimbal Auto-Aim (`#192`), Venue Sound Check + iPad Ambient Decibel Reader (`#157`), and unified `CameraFeatureProfile` (`#180`).
- Ran a 30m 47s 4-camera continuous soak on iPad mini (A20 Pro) (`Start All` 4/4, `Stop All` 4/4, `0` disconnects across `25m 30s` continuous rolling), confirming `<1s` OpenCine `eb302d29` warm-LAN station reuse (`#89` checked off on `#107`) and live Action 6 `#200` `frame_num` hold + post-stop IDR recovery with zero wire commands sent while rolling.
- Diagnosed and fixed two field issues discovered during live testing: bounded oversized iPhone Camera Node preview framing and raised nominal preview cadence to 15 fps (`#204` / PR `#205`), and replaced narrow `isIdleTimerDisabled` wiring with `ScreenWakeController` (covering all active working states with SpringBoard refresh + 30s watchdog + `session.log` logging) plus background preview decoder suspension so screen-off never triggers an iOS background-GPU kill (`#206` / PR `#207`).
- Shipped `v0.6.0` with `755` passing tests across the monorepo (`643` `StageCamKit` across `69` suites, `7` `StageCamAppTests` in `1` suite, `16` `StageCamUITests` across `2` classes, `35` `StageCamSync` across `8` suites, `20` `StageCamAI` across `4` suites, and `34` `AndroidCompanion` Kotlin tests across `8` test files).

### 2026-12-25: Opt-in read-only Protocol Inspector (`#151`) and `v0.6.1` release

- Shipped `#151` (PR `#210`) adding an opt-in Developer `Protocol Inspector (Live Wire)` toggle under `Preferences > Diagnostics` that reveals a strictly read-only `Live Wire` tab in `WireLogSheet` and Direct SoftAP `Wire Log` (`400`-frame ring buffer, `<= 4 Hz` throttled updates, Pause/Resume, DJI DUML + Insta360 `CE81`/`CE82`/UCD2 lookup decoders, per-opcode byte-diff highlighting, pre-buffer credential/GPS redaction, sanitized JSONL/text `ShareLink` exports, and `nil` tap / zero capture overhead when disabled).
- Completed 3 independent Codex `gpt-6.3-astra` High review passes on PR `#210` (resolving 14 findings across real `SubscribePush` layout, fail-closed Luna option redaction, strict BLE peer filtering, `DirectSoftAPSheet` access, and per-field JSONL sanitization) and cut `v0.6.1` (`768` total passing monorepo tests).
