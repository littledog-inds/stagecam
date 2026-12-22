# Zoom BTA-1 Bluetooth LE Protocol Specification & Clean-Room Capture Guide

Target hardware: **Zoom H4essential** (H4-family BTA-1 recorder) and **Zoom Q8n-4K** (handy video/audio recorder) fitted with the **Zoom BTA-1** Bluetooth adapter.

> [!IMPORTANT]
> **Honest Evidence Policy:** Zoom does not publish an open BLE specification or SDK for the BTA-1 adapter. No physical Zoom H4essential or Zoom Q8n-4K ATT/GATT capture has been completed on the StageCam bench yet. Every vendor service UUID, characteristic UUID, framing rule, and transport opcode below is explicitly tagged **`provisional-awaiting-capture`** until captured from real hardware. `StageCamKit`'s `ZoomBTA1CommandGuard` enforces this policy in code and refuses to transmit transport bytes for any uncaptured profile.

## Evidence Tag Legend

| Tag | Meaning |
| --- | --- |
| `bluetooth-sig-standard` | Assigned number from the public Bluetooth SIG GATT specification (read-only metadata; presence on a specific BTA-1 model still requires hardware check). |
| `vendor-documented` | Publicly documented product behavior from Zoom product pages/manuals (not wire bytes). |
| `stagecam-architecture` | StageCam host/controller architectural design note (iOS/iPadOS CoreBluetooth + Wi-Fi behavior). |
| `wire-confirmed` | Observed directly in a macOS PacketLogger (`.pklg`) or Android HCI snoop (`btsnoop_hci.log`) capture on physical hardware, with date, model, firmware, and non-toggle confirmation recorded. |
| `provisional-awaiting-capture` | Not yet captured on physical hardware. Never transmitted by `ZoomBLEDriver` unless replaced by a hardware-verified `wire-confirmed` profile. |

## Hardware & Ecosystem Facts

Checked against [reference-repos.md](../reference-repos.md) and [design.md](../design.md):

| Fact | Detail | Evidence |
| --- | --- | --- |
| H4-family BTA-1 model | Legacy Zoom H4n / H4n Pro does **not** have a BTA-1 port; the BTA-1-equipped H4 recorder is **Zoom H4essential** (alongside H2essential, H6essential, H5studio, H6studio). | `vendor-documented` |
| H4essential control app | **Zoom Handy Control & Sync** (iOS/iPadOS; controls up to 10 essential/studio recorders and syncs timecode). | `vendor-documented` |
| Q8n-4K control app | **Zoom Q8n Control** (iOS/iPadOS) via BTA-1. Separate app and potentially distinct GATT profile from Handy Control & Sync. | `vendor-documented` |
| Separate Zoom product lines | Zoom's F8/F8n/F8n Pro control protocol (`zoom-f8-ble-protocol`, `NOASSERTION`, reference only) does **not** directly cover H4essential, Q8n-4K, F3, or F6; treat each model family as an independent profile until wire-confirmed. | `vendor-documented` |
| UltraSync BLUE mutual exclusion | BTA-1 runs **either** Zoom remote app control **or** Atomos UltraSync BLUE (AirGlu BT) timecode sync — never both at once on the same recorder. StageCam never embeds the proprietary AirGlu BT SDK. | `vendor-documented` |
| Indoor BLE range | ~10 m indoor range quoted for BTA-1; place controller iPad within line of sight. | `vendor-documented` |
| BLE + Wi-Fi coexistence | iPad runs CoreBluetooth **Central** for BTA-1 concurrently with 5 GHz show Wi-Fi for DJI station-mode cameras (Pocket 4P, Pocket 3, Osmo Nano, Action 6). DJI BLE commissioning is serialized via `BluetoothSerialGate`. | `stagecam-architecture` |

## Reference Repositories (Clean-Room Boundary)

Per [reference-repos.md](../reference-repos.md), StageCam is MIT-licensed:

- **`zoom-f8-ble-protocol`** (`NOASSERTION`, reference only): Clean-room wire-confirmed GATT reference for Zoom F8/F8n/F8n Pro. Illustrates Zoom's ATT/GATT capture workflow only; **never copy code** from it and **never assume** F8 UUIDs/opcodes apply to H4essential or Q8n-4K.
- **`PToB`** (MIT): BLE periodic advertising timing research referencing Zoom F3 and UltraSync BLUE timing.
- **`Awesome-REA`** (MIT): BLE capture methodology index (`docs/cases/firmware.md`).

Clean-room rule: derive protocol tables strictly from passive/active over-the-air HCI/ATT captures of your own hardware running official Zoom apps, never by disassembling vendor binaries or copying non-MIT code.

---

## GATT Service & Characteristic Map

### Standard Bluetooth SIG Services (Optional Read-Only Metadata)

| Service | UUID | Characteristic | Char UUID | Properties | Purpose | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| Generic Access (GAP) | `0x1800` | Device Name | `0x2A00` | Read | Advertised/GAP recorder name | `bluetooth-sig-standard` (model presence `provisional-awaiting-capture`) |
| Device Information (DIS) | `0x180A` | Manufacturer Name | `0x2A29` | Read | Confirm `"ZOOM"` string | `bluetooth-sig-standard` (model presence `provisional-awaiting-capture`) |
| Device Information (DIS) | `0x180A` | Model Number | `0x2A24` | Read | Model string (`H4essential`, `Q8n-4K`) | `bluetooth-sig-standard` (model presence `provisional-awaiting-capture`) |
| Device Information (DIS) | `0x180A` | Firmware Revision | `0x2A26` | Read | Populate `telemetry.firmware` & firmware-drift watch | `bluetooth-sig-standard` (model presence `provisional-awaiting-capture`) |
| Battery Service (BAS) | `0x180F` | Battery Level | `0x2A19` | Read / Notify | Optional standard battery % (`0...100`) if exposed | `bluetooth-sig-standard` (model presence `provisional-awaiting-capture`) |

### Vendor BTA-1 Control & Telemetry Services

#### Zoom H4essential (`ZoomRecorderModel.h4Essential`)

| Slot | UUID | ATT Properties | Direction | Status | Notes |
| --- | --- | --- | --- | --- | --- |
| Primary Control Service | *TBD* | Primary Service | — | `provisional-awaiting-capture` | Capture via `ATT_READ_BY_GROUP_TYPE` (`0x10`) during Handy Control & Sync connect. |
| Command Write Characteristic | *TBD* | Write (`0x12`) / Write Without Response (`0x52`) | iPad → Recorder | `provisional-awaiting-capture` | Prefer Write With Response (`0x12`) where supported for ATT ACK reliability. |
| Telemetry Notify Characteristic | *TBD* | Notify (`0x1B`) / Indicate (`0x1D`) | Recorder → iPad | `provisional-awaiting-capture` | Capture CCCD (`0x2902`) enable write (`01 00` or `02 00`). |

#### Zoom Q8n-4K (`ZoomRecorderModel.q8n4K`)

| Slot | UUID | ATT Properties | Direction | Status | Notes |
| --- | --- | --- | --- | --- | --- |
| Primary Control Service | *TBD* | Primary Service | — | `provisional-awaiting-capture` | Capture via `ATT_READ_BY_GROUP_TYPE` (`0x10`) during Q8n Control connect. |
| Command Write Characteristic | *TBD* | Write (`0x12`) / Write Without Response (`0x52`) | iPad → Recorder | `provisional-awaiting-capture` | Verify whether Q8n-4K shares or diverges from H4essential UUIDs. |
| Telemetry Notify Characteristic | *TBD* | Notify (`0x1B`) / Indicate (`0x1D`) | Recorder → iPad | `provisional-awaiting-capture` | Capture recording tally, video/audio mode, battery, and SD status notifications. |

---

## Transport Opcode & Telemetry Matrix

### Command Opcodes (H4essential & Q8n-4K)

| Command | Required Safety Property | H4essential Bytes | Q8n-4K Bytes | Evidence |
| --- | --- | --- | --- | --- |
| Session Handshake / Init | Read-only negotiation; must not alter recording state | *TBD* | *TBD* | `provisional-awaiting-capture` |
| Status Poll / Initial Dump | Requests current tally, battery, and SD state without mutating state | *TBD* | *TBD* | `provisional-awaiting-capture` |
| Keepalive / Heartbeat | Maintains BLE link without touching transport state | *TBD* | *TBD* | `provisional-awaiting-capture` |
| **Start Recording (Explicit)** | **Must be non-toggle:** sending Start while already recording must be a safe no-op or explicit refusal, NEVER stop! | *TBD* | *TBD* | `provisional-awaiting-capture` |
| **Stop Recording (Explicit)** | **Must be non-toggle:** distinct bytes from Start (`startRecord != stopRecord`); sending Stop while stopped must NEVER start! | *TBD* | *TBD* | `provisional-awaiting-capture` |

> [!WARNING]
> **Toggle Prohibition:** `ZoomBTA1TransportOpcodes.hasDistinctStartStopOpcodes` and `ZoomBTA1CommandGuard` reject any profile where `startRecord == stopRecord`. If a future capture proves a recorder only exposes a blind toggle button opcode, it must use a separate state-guarded toggle policy (like GO 3S) and must NEVER be wired into `ZoomBTA1TransportOpcodes` as explicit Start/Stop.

### Telemetry Fields to Capture & Verify

| Telemetry Field | StageCam Mapping | Unknown Handling | Evidence |
| --- | --- | --- | --- |
| Transport / Recording State | `telemetry.recording` (`.stopped`, `.recording(elapsedSeconds:)`, `.unknown`) | Absent or unrecognized byte stays `.unknown` (never `.stopped`). | `provisional-awaiting-capture` |
| Recording Elapsed Timer | `RecordingState.recording(elapsedSeconds:)` | `nil` if recorder confirms recording without counter; monotonic within a take. | `provisional-awaiting-capture` |
| Battery Level / Power Source | `telemetry.batteryPercent`, `telemetry.isCharging`, `telemetry.batteryMilliVolts` | `nil` when unreported; never show 0% for unknown. Note whether recorder reports bar steps vs percentage. | `provisional-awaiting-capture` |
| SD Media Presence / Capacity | `mediaState`, `telemetry.storageFreeMB`, `telemetry.storageTotalMB`, `telemetry.recordRemainingSeconds` | `nil` / `.unknown` when unreported; distinguish `.absent` / `.full` / `.writeProtected` from unknown. | `provisional-awaiting-capture` |
| Input Audio Levels | `session.audioLevels` (`AudioChannelLevel`, dBFS) | `nil` channels mean unreported, never silence (`0 dBFS` or `-inf`). | `provisional-awaiting-capture` |
| Firmware Revision | `telemetry.firmware` | `nil` when unreported; used for firmware-drift watch after 3 s test. | `provisional-awaiting-capture` |

---

## Clean-Room Capture Workflow

Use **Method A (iPadOS/iOS Bluetooth Sysdiagnose + macOS PacketLogger)** as the primary path for both **Zoom Handy Control & Sync** (H4essential) and **Zoom Q8n Control** (Q8n-4K). Use **Method B (Android HCI Snoop)** where an official Android control app is available.

### Preparation (Both Methods)

1. Update and record exact versions before starting:
   - Recorder model, serial prefix, and firmware version.
   - BTA-1 hardware revision (if printed) and battery/USB power configuration.
   - Official Zoom app version and iOS/Android OS version.
2. Insert a formatted test SD card (keep a second empty/absent-card test step for error cases).
3. Close all other BLE apps on the capture phone/iPad (especially DJI Mimo, Insta360, StageCam).
4. On the recorder, enable Bluetooth in **App / Remote** mode (confirm **UltraSync BLUE** is OFF).
5. Keep a synced wall-clock notebook (to the second) so each physical button press and app tap maps cleanly to packet timestamps.

### Method A: iOS/iPadOS Bluetooth Logging Profile + macOS PacketLogger

1. Install Apple's **Bluetooth for iOS** profile from [Apple Developer Profiles and Logs](https://developer.apple.com/bug-reporting/profiles-and-logs/) onto the test iPad/iPhone and reboot if prompted.
2. Install **Additional Tools for Xcode** on macOS (includes **PacketLogger.app**).
3. Execute the **Scripted Capture Sequence** below on the iPad/iPhone while recording timestamps.
4. Immediately trigger a sysdiagnose on iPad/iPhone (hold **Volume Up + Volume Down + Power** for ~1 s until screen flashes/vibrates; wait 2–3 minutes).
5. Copy the resulting `sysdiagnose_*.tar.gz` to Mac via AirDrop or Finder (`Settings -> Privacy & Security -> Analytics & Improvements -> Analytics Data`).
6. Extract and open `logs/Bluetooth/bluetoothd-hci-*.pklg` in **PacketLogger** (or convert/open in **Wireshark**).
7. Filter ATT traffic in Wireshark:
   ```text
   btatt && (btatt.opcode == 0x04 || btatt.opcode == 0x05 || btatt.opcode == 0x08 || btatt.opcode == 0x09 || btatt.opcode == 0x10 || btatt.opcode == 0x11 || btatt.opcode == 0x12 || btatt.opcode == 0x1b || btatt.opcode == 0x1d || btatt.opcode == 0x52)
   ```
   - `0x10` / `0x11`: Primary service discovery request & response
   - `0x08` / `0x09`: Characteristic discovery request & response
   - `0x04` / `0x05`: Find Information request & response (discovers CCCD `0x2902` handles)
   - `0x12` / `0x52`: Write Request / Write Command (iPad → BTA-1)
   - `0x1B` / `0x1D`: Handle Value Notification / Indication (BTA-1 → iPad)

### Method B: Android HCI Snoop Log + Wireshark

1. On Android, enable **Developer options** → **Enable Bluetooth HCI snoop log** → **Enabled**.
2. Toggle Bluetooth **Off**, wait 3 seconds, toggle Bluetooth **On** (starts a fresh snoop file).
3. Execute the **Scripted Capture Sequence** below using the official Zoom Android app.
4. Pull the bugreport over USB:
   ```sh
   adb bugreport zoom-bta1-capture.zip
   unzip zoom-bta1-capture.zip "FS/data/misc/bluetooth/logs/*"
   ```
5. Open `btsnoop_hci.log` in Wireshark with the same `btatt` filter above.

### Scripted Capture Sequence (Run Identically for H4essential and Q8n-4K)

| Step | Action | What to Record in Wireshark |
| --- | --- | --- |
| 1. Advertise | Power on recorder with BTA-1, wait 10 s before opening Zoom app | Advertising local name, 16-bit/128-bit Service UUIDs, manufacturer data, flags |
| 2. Connect & Discover | Open Zoom app and connect to recorder | GATT primary services, characteristic handles/UUIDs, CCCD (`0x2902`) writes |
| 3. Handshake & Idle | Stay idle for 30 s without pressing Record | Initial handshake bytes, status dump, heartbeat interval, idle battery & SD bytes |
| 4. Start → Hold → Stop (×3) | Tap Record, hold 10 s, tap Stop; repeat 3 times | Exact Start bytes, Stop bytes, sequence/checksum bytes, ACK/notification latency, elapsed timer format |
| 5. Idempotency / Toggle Check | Note whether Start and Stop use distinct opcodes vs identical bytes | Verify `startRecord != stopRecord` before promoting to `wire-confirmed` |
| 6. Hardware Body Buttons | Press physical REC and STOP on the recorder body while app is connected | Confirm unsolicited tally notifications arrive on iPad |
| 7. Power & Media Transitions | Plug/unplug USB power; remove/reinsert SD card (while stopped!) | Battery charging/external-power flags, SD absent/ready/remaining-time bytes |
| 8. Disconnect Safety Check | Start recording via app, then force-kill app / turn off iPad Bluetooth for 15 s | Confirm recorder **keeps recording** across BLE disconnect, and verify reconnect status dump restores `.recording` |

---

## Promotion Checklist (`provisional-awaiting-capture` → `wire-confirmed`)

Before changing a model profile in `ZoomBTA1Protocol.swift` to `.wireConfirmed`:

- [ ] Capture metadata recorded in this file: date, recorder model, firmware version, BTA-1 revision, capture tool (`PacketLogger` or `btsnoop_hci.log`).
- [ ] Service UUID, command write characteristic UUID, and telemetry notify characteristic UUID verified across 2+ independent connections.
- [ ] Start Record and Stop Record opcodes confirmed distinct (`startRecord != stopRecord`) and non-toggle.
- [ ] Telemetry parser verified against raw captured notification payloads (recording state, elapsed timer, battery, SD media, firmware).
- [ ] Physical disconnect-while-recording check verified: closing BLE never stops recording on the recorder body.
- [ ] StageCam's 3-second hardware capability verification test (`ZoomBTA1Session.runCapabilityTest()`) passes on the physical recorder alongside active DJI Wi-Fi cameras.
