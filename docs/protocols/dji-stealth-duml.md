# DJI DUML Auditorium Stealth Protocol Research (Tally LEDs & System Beeps)

Target hardware: **DJI Osmo Pocket 4 Pro** (`0x0022`), **Osmo Pocket 3** (`0x0020`), **Osmo Nano** (`0x0019`), and **Osmo Action 6** (`0x0018`).

> [!IMPORTANT]
> **Honest Evidence Policy:** No public DJI specification, pinned/upstream OpenCine source, or third-party Osmo packet capture currently documents verified DUML wire bytes for camera-body **Tally / Status LEDs** or **System Beep / Sound Volume** on Pocket 4 Pro, Pocket 3, Osmo Nano, or Action 6. StageCam **never invents or guesses DUML opcodes or `0x02/0x8E` PIDs**. All four Osmo bodies remain gated as **`unverified-awaiting-capture`** in `DJIStealthCapability`, emitting zero stealth wire bytes until isolated hardware captures are verified on physical cameras.

## Evidence Tag Legend

| Tag | Meaning |
| --- | --- |
| `wire-confirmed` | Observed in an isolated packet capture on physical hardware AND verified by direct hardware test with positive `0x00` ACK + observed LED/sound change on the camera body. |
| `source-confirmed` | Present in pinned or upstream OpenCine / MIT protocol reference with recorded capture provenance. |
| `legacy-drone-only` | Documented in legacy Phantom/Mavic-era DUMLv1 dissectors (`dji-firmware-tools`); **NOT** verified on Osmo Pocket/Action/Nano and **must never be transmitted unverified**. |
| `unverified-awaiting-capture` | No verified wire bytes exist for this model/setting. `DJIStealthCapability` refuses transmission and surfaces an honest `"Unverified DUML"` badge + onboard setup instructions. |

---

## Primary-Source Audit (2026-12-22)

Every authoritative open-source DJI DUML source tracked in [reference-repos.md](../reference-repos.md) was audited directly:

### 1. Pinned OpenCine (`eb302d290a2f49c6a878e988350ad5c50cf1c9a8`) & Prior Pin (`936570cc3841`)

- **Diff check:** `erik-sutton95/OpenCine` `Sources/OpenCineDJI/Commands.swift` and `Sources/OpenCineDJI/CameraControl+DJIWire.swift` at StageCam's current pinned revision `eb302d290a2f` are byte-for-byte identical to prior pin `936570cc3841`.
- **Complete `0x02/0x8E` `CameraParam` PID table in OpenCine:**
  - `0x0009` — `fov` (`FovSetting`)
  - `0x000F` — `isoLimit` (`IsoLimit`, Auto ISO ceiling)
  - `0x0020` — `audioChannel` (Mono / Stereo / Spatial)
  - `0x0038` — `selfieFlip` (Control Center Selfie Flip; GET-only)
  - `0x0039` — `glamour` (62-byte glamour blob)
  - `0x003B` — `focusTrack` (AF-C track / Product Showcase)
  - `0x0044` — `apertureStrategy` (Action 6 mechanical aperture strategy)
  - `0x004C` — `vocalBoost` (Off / On)
- **Complete `0x02/*` command set in OpenCine (`Commands.swift`):** `0x01`, `0x02`, `0x09`, `0x0C`, `0x18`, `0x1E`, `0x22`, `0x24`, `0x28`, `0x2A`, `0x2C`, `0x2E`, `0x30`, `0x32`, `0x42`, `0x68`, `0x8E`, `0x9F`, `0xA0`, `0xA5`, `0xA6`, `0xB8`, `0xBF`, `0xE1`.
- **Result:** Zero camera-body LED or system beep/prompt-tone commands or PIDs exist in pinned or upstream OpenCine (nor in the recent 30 upstream OpenCine GitHub issues).

### 2. Kaze for DJI (`brianmerchant/Kaze-for-DJI`, commit `341a35de18`)

- Audited `docs/POCKET3_DUML_PROTOCOL.md` and `docs/CAMERA_SETTINGS_PROTOCOL.md` (derived from controlled DJI Mimo 2.11.5 ↔ Osmo Pocket 3 captures).
- Documents three additional Pocket 3 `0x02/0x8E` PIDs beyond OpenCine: `0x0000` (Pro master gate), `0x0036` (Motionlapse Custom path Preview), and `0x0037` (Motionlapse direction).
- **Result:** Zero Tally LED or Beep/Sound Volume opcodes or PIDs. Kaze explicitly restricts its protocol table to capture-confirmed DJI Mimo remote controls and notes that uncaptured settings must remain unknown rather than guessed.

### 3. Osmosis-DJI, `dji-osmo-ble-protocol`, and `osmo-action-remote`

- **`LeveL7LLC/osmosis-DJI`** (`docs/01-protocol-map.md`, MIT): Verified BLE pairing, Wi-Fi station/AP join, DUML framing, and `/v2` media offload for Osmo Nano (`0x0019`) and Xtra Edge Pro / Action 5 Pro (`0x0015`). Zero LED or beep/sound commands.
- **`coolboy/dji-osmo-ble-protocol`** (`PROTOCOL.md`, MIT): Pocket 3 BLE pairing (`fff5`/`fff4`), gimbal, and telemetry frame map. Zero LED or beep/sound commands.
- **`retweakeverything/osmo-action-remote`** (`docs/PROTOCOL.md`, MIT): Action 5 Pro DJI R SDK (`0xAA` BLE framing) for record start/stop, mode switch, highlight/QS key, sleep, and wake. Zero LED or beep/sound commands.

### 4. `dji-firmware-tools` (`o-gs/dji-firmware-tools`, GPL-3.0 reference only)

Audited Wireshark dissectors `comm_dissector/wireshark/dji-dumlv1-camera.lua` and `dji-dumlv1-general.lua` for historical DUMLv1 context only (never copy GPL code):

| Legacy DUMLv1 Opcode | Dissector Label | Why NOT Used on Osmo Bodies | Evidence |
| --- | --- | --- | --- |
| `0x02/0xB6`, `0x02/0xB7` | `Forearm Lamp Config Set/Get` (`auto_turn_off_fore_led` in `0x02/0x81`) | Drone forearm navigation LEDs (Phantom / Mavic / Inspire) that auto-extinguish during capture; unverified and semantically different from Osmo body tally LEDs. | `legacy-drone-only` |
| `0x02/0xE0` | `CameraCapabilityInfoGet` (legacy Phantom dissector labeled `Capture Sound`) | Current DJI Mimo identifies `0x02/0xE0` as a capability query (empty body returns `0xE0` on Pocket 4), not a sound-mute control. | `legacy-drone-only` |
| `0x00/0x48` | `LED Control` | General UAV/center-board LED diagnostic command; no Osmo receiver or payload mapping. | `legacy-drone-only` |
| `0x00/0x5A` | `Play Sound` | Diagnostic buzzer trigger, not persistent camera prompt-volume mute configuration. | `legacy-drone-only` |

> [!CAUTION]
> **Do NOT fuzz or replay unverified DUML opcodes on Osmo hardware.** OpenCine documents that sweeping unverified `0x02/0xE1` values froze an Osmo Nano solid until a hard power cycle. StageCam strictly refuses to emit any DUML command not backed by an isolated physical capture and verified ACK table.

### 5. Physical Action 6 Capture & Deep Ecosystem Audit (2026-12-22)

- **Physical Osmo Action 6 (`ac206`, FW `01.05.0803`) DJI Mimo capture (macOS USB `rvictl`, 55,889 CRC-valid DUML frames):**
  - **0 `0x02/0x8E` SETs** — DJI Mimo exposes no remote UI toggles for Status/Tally LEDs, System Beeps/Sounds, or Front Screen on Action 6.
  - All 11 `0x02/0x8E` GET PIDs polled by Mimo (`0006`, `0008`, `0009`, `000A`, `000E`, `0014`, `0015`, `0018`, `0020`, `0028`, `0029`) map to video IQ, EIS, FOV, Voice Control/language, orientation, spot metering, loop duration, audio channel, HDR, and short-video duration (cross-verified across `OpenPocketCine`, `RB14/dji-vcam`, and `shiye515/open-mimo-control`). None controls LEDs, beeps, or display brightness/timeout.
  - Complete 62-key `0x00/0x99` subscription catalog contains zero LED, beep/prompt-tone, or front-screen keys. Earlier direct UDP `9004` captures of onboard Action 6 Sounds (`High ↔ Mute`) and Front Screen toggles emitted zero unsolicited DUML state diffs.
- **UI Service lead (`cmdSet 0x53`, receiver `0x1C`):** DJI Mimo 2.12.1 symbol tables (`RB14/dji-vcam`, `Dagel4k/cabina`, `tkleisas/AndroidStreamingCamera`) name `53/10` (`UI_SERVICE_CONTROL`), `53/15` (`get_ui_service_parameter_option`), and `53/16` (`set_ui_service_parameter_option`), alongside `GuiServiceCmd` (`WAKE_UP=0`, `HIBERNATE=1`, `QUERY_STATE=2`, `FIND_ME=3`, `STOP_FIND=4`). No public payload schema exists for `53/15`, `53/16`, or `HIBERNATE`; never transmit guessed `0x53` payloads. Note that `DJIStealthControls.swift` currently models `cmdSet 0x02` only and will need a `cmdSet 0x53` case if verified payloads are captured later (for example, from DJI's FrameTap remote introduced in Action 6 FW `01.06.01.37`).
- **Wireless microphone LEDs (separate protocol):** DJI Mic Mini and Mic 3 transmitter LEDs use `cmdSet 0x5B/0x01` → receiver `0x5A` over USB (`qubik89/MicControl-APP`), not camera-body DUML `0x02`.

---

## Per-Model Verification Matrix

| Model | BLE Model ID | Tally / Status LEDs | System Beeps / Sounds | Onboard Fallback (Verified Manual / Hardware Paths) |
| --- | --- | --- | --- | --- |
| **Osmo Pocket 4 Pro** | `0x0022` | `unverified-awaiting-capture` | `unverified-awaiting-capture` | Control Center → **Sounds** (no LED setting documented in DJI manual). Folded dark-screen mode keeps display off while preserving preview, REC, and gimbal control (set Landscape on-body first). |
| **Osmo Pocket 3** | `0x0020` | `unverified-awaiting-capture` | `unverified-awaiting-capture` | Swipe down → **Settings** → **LEDs** / **Sounds** (only target body where DJI manuals document both). |
| **Osmo Nano** | `0x0019` | `unverified-awaiting-capture` | `unverified-awaiting-capture` | Vision Dock → **System Settings** → **LED** (Sounds toggle not documented in DJI manual). |
| **Osmo Action 6** | `0x0018` | `unverified-awaiting-capture` | `unverified-awaiting-capture` | No onboard LED toggle (hardwired; physical tape/LightDims required). Mute **Sounds**. Use **Single Screen Preview** on the rear screen. For video, set [Scrn Off When Rec](https://repair.dji.com/help/content?customId=01700006930&lang=en&paperDocType=ARTICLE&re=US&spaceId=17) to **3 s**. Check that the front screen stays dark before the show. **Quick Switch → Screen Off** requires FW `01.02.05.21+`. |

> [!NOTE]
> DJI Mimo's live-view remote UI for Pocket 3 / Pocket 4 / Nano / Action 6 exposes exposure, focus, color, audio-recording DSP (Mono/Stereo/Wind NR/Vocal Boost), and gimbal settings, while physical status LEDs and system prompt tones are typically configured in the camera's onboard System Settings menu. Hardware captures must confirm whether DJI firmware accepts remote writes for LEDs/beeps at all (e.g., via `0x02/0x8E` PIDs or a dedicated `0x02/*` opcode) or rejects them (`0xE0` unsupported).

---

## Proven DUML Framing & ACK Contract (`0x02/0x8E` and `0x02/*`)

StageCam's `DJIStealthWireCodec` implements the exact framing and ACK verification contract proven across OpenCine (`Duml.Frame`, `CameraParam`, `CameraReply`) and Kaze (`CAMERA_SETTINGS_PROTOCOL.md`) so newly captured stealth bindings can be wired in cleanly without changing transport or safety logic:

### Frame Envelope (App → Camera)

```text
Offset  Size  Field
0       1     SOF = 0x55
1       2     (ver=1 << 10) | total_len   (total_len = 13 + payload.count, LE)
3       1     CRC-8  (poly 0x8C reflected, init 0x77) over bytes[0..2]
4       1     sender   = 0x02 (App: id 0, type 2)
5       1     receiver = 0x01 (Camera: id 0, type 1)
6       2     seq      (u16 LE on UDP datalink)
8       1     flags    = 0x40 (request); camera replies with 0xC0 (or 0x80)
9       1     cmdSet   = 0x02 (Camera)
10      1     cmdId    = 0x8E (keyed param) or verified 0x02/* opcode
11      N     payload
11+N    2     CRC-16 (poly 0x8408 reflected, init 0x3692) over bytes[0..(10+N)]
```

### Keyed Parameter (`0x02/0x8E`) Payload Layout

- **GET:** `00 01 <pid_lo> <pid_hi>`
  - Expected reply: `00 00 01 <pid_lo> <pid_hi> <len> <value...>`
- **SET:** `01 01 <pid_lo> <pid_hi> <len> <value...>` (`1 <= len <= 255`)
  - Expected reply: `[0x00]` (success) or single-byte error status.

### Strict ACK Verification Rules

`DJIStealthWireCodec.decodeAckReply` requires ALL of:
1. `Duml.isCommandReply(frame.flags)` (`0xC0` or `0x80`),
2. Matching `cmdSet`, `cmdId`, and `seq`,
3. Valid payload length (`[]` is rejected as `.malformed`, and keyed `0x02/0x8E` SET replies require strictly 1 status byte so GET-shaped replies like `00 00 01 <pid>...` or `[0x00, 0xFF]` can never falsely confirm a SET),
4. Exact status code classification:
   - `0x00` → `.accepted` (only case allowed to confirm stealth state)
   - `0xE0` → `.unsupportedByFirmware`
   - `0xD9` → `.rejected` (wrong state / mode)
   - `0xDF`, `0xE3`, `0xEE`, or any other non-zero byte → `.rejected`

### Pre-Roll Recording Safety

All stealth writes are strictly **pre-roll only**:
- Permitted **only** when `session.linkStatus.isConnected`, `hasHealthyDatalinkForControls`, `!isCommandInFlight`, `!isControlCommandInFlight`, `!isTestingCapabilities`, and `telemetry.recording == .stopped`.
- Strictly blocked when `telemetry.recording == .recording` or `.unknown`.
- Never stops recording, never interferes with active takes, and holds the session command lock across multi-step writes.

---

## Clean-Room Hardware Capture Procedure (To Promote a Model to `wire-confirmed`)

Run once per camera body (Pocket 4 Pro, Pocket 3, Osmo Nano, Action 6) on the reference bench:

1. **Record baseline metadata:** camera model, BLE model ID, firmware version (`0x00/0x00` readout), and DJI Mimo version.
2. **Capture DJI Mimo traffic (macOS USB `rvictl` on iOS — preferred, zero VPN — or Wireshark on SoftAP/LAN):**
   - *Note:* Non-root Android PCAPdroid uses `VpnService`, and DJI Mimo blocks camera settings whenever an active VPN is detected. Use macOS `/Library/Apple/usr/bin/rvictl -s <UDID>` + `tcpdump -i rvi0 udp port 9004` on a USB-connected iPhone/iPad (and Apple's Bluetooth logging profile + `PacketLogger.app` for BLE `fff4`/`fff5`).
   - Connect DJI Mimo to the camera and wait 10 s idle (note baseline `0x00/0x99` subscriptions and `0x02/0x8E` GETs).
   - Check every DJI Mimo settings menu (General / Device / System / Sound / LED) for any remote LED or beep/prompt-volume control.
   - If DJI Mimo exposes the control, toggle it **Off → On → Off** (and for volume, **Mute → Low → Medium → High → Mute**) at 5-second intervals with exact wall-clock timestamps.
   - Also toggle **LED** and **Sounds** directly on the camera touchscreen while Mimo is connected and watch for unsolicited `0x00/0x99` named-property pushes or `0x02/0x80` / `0x02/0x81` bit flips.
3. **Dissect in Wireshark:**
   - Filter UDP port `9004` (or `10004` for Xtra) and inspect DUML frames (`cmdSet == 0x02`, `flags == 0x40` requests + `flags == 0xC0` replies).
   - Record exact `cmdSet`, `cmdId`, `pid` (if `0x8E`), payload bytes, ACK payload, and any readback push key.
4. **Verify on physical hardware:**
   - Replay only the captured `SET` frame while the camera is **stopped**; confirm `0x00` ACK AND physical LED off / silent record-start beep on the body.
   - Verify that toggling back to `On` / audible restores normal camera indicators.
5. **Promote in StageCamKit:**
   - Add a model-specific `DJIStealthWireProfile` entry in `DJIStealthCapability.verifiedProfile(for:)` with firmware + capture date citation.
   - Add exact hex regression vectors in `StageCamKit/Tests/StageCamKitTests/DJIStealthControlsTests.swift`.
   - Update the matrix above from `unverified-awaiting-capture` to `wire-confirmed` with date and firmware.
