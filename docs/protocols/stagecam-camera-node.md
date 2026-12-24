# StageCam Camera Node LAN Protocol (v1)

Open, brand-neutral local-LAN control, telemetry, clock-sync, and low-bitrate preview protocol shared by iOS (`StageCamKit`) and Android (`AndroidCompanion`) camera nodes.

- **License:** MIT (zero proprietary vendor SDKs)
- **Canonical Swift reference:** `StageCamKit/Sources/StageCamKit/PhoneCameraProtocol.swift`
- **Canonical Kotlin reference:** `AndroidCompanion/app/src/main/kotlin/com/littledoginds/stagecam/android/protocol/`
- **Clock-sync lineage:** 4-timestamp NTP / [`RecSync-android`](https://github.com/MobileRoboticsSkoltech/RecSync-android) (Apache-2.0) minimum-RTT LAN offset alignment

---

## 1. Hard Safety Invariants

Every controller and camera node implementation MUST enforce these invariants:

1. **Separate Start and Stop — never a toggle.** `startRecording` and `stopRecording` are distinct idempotent commands. Sending `startRecording` while already recording MUST NOT stop the take; sending `stopRecording` while already stopped MUST NOT start a take.
2. **Disconnect NEVER stops recording.** Closing a TCP socket, dropping Wi-Fi, restarting the controller app, or restarting the node's TCP listener MUST NEVER stop an active recording on the camera node.
3. **Unknown stays unknown.** Before receiving an authoritative `welcome` or `status` frame (and immediately on link loss), the controller MUST treat recording state as `unknown` — never guessing `stopped` or `recording`.
4. **Take-ID binding on Stop.** When stopping a take, controllers supply `expectedTakeID` (the node's active take UUID). If the node's active take changed locally, the node MUST reject `stopRecording` with `errorCode = "take_mismatch"` rather than stopping the wrong take.
5. **Pre-roll isolation.** Capability tests pass `requireStopped: true` on `startRecording` so an automated test never hijacks an active operator take. Lens and format changes (`selectLens`, `setFormat`) MUST be rejected with `errorCode = "recording_active"` while recording.
6. **Crash-safe local recording.** Camera nodes write fragmented or keyframe-aligned segmented recordings (`movieFragmentIntervalSeconds`, default `2.0` s) directly to local device storage so battery loss, thermal shutdown, or process death preserves footage up to the last flushed fragment/segment.

---

## 2. Discovery (`_stagecam._tcp`) & Manual IP Fallback

Camera nodes listen on TCP (default port **`47812`**, falling back to an OS-assigned ephemeral port if occupied) and advertise themselves over mDNS/DNS-SD:

| Parameter | Value |
|---|---|
| Service type | `_stagecam._tcp` (Android `NsdManager`: `_stagecam._tcp.`) |
| Domain | `local.` |
| Transport | TCP (`TCP_NODELAY = true`, TCP keepalive enabled) |
| Default port | `47812` |

### TXT Record Keys

| Key | Required | Description | Example |
|---|---|---|---|
| `v` | Yes | Protocol version integer as ASCII decimal | `"1"` |
| `nodeID` | Yes | Durable RFC 4122 UUID uniquely identifying this physical camera unit | `"550E8400-E29B-41D4-A716-446655440000"` |
| `name` | Yes | Human-readable node label shown in discovery UI | `"Galaxy S25 Ultra"` |
| `model` | Yes | Hardware model string | `"Samsung SM-S938U"`, `"Google Pixel 9 Pro"`, `"iPhone18,2"` |
| `port` | Yes | Bound TCP port as ASCII decimal | `"47812"` |
| `platform` | Optional | Lowercase OS family (`"ios"`, `"android"`). Omitted by legacy v1 nodes. | `"android"` |

### Manual IP:Port Fallback

Show venues occasionally filter multicast mDNS. Every camera node MUST display its current Wi-Fi IPv4 address and bound TCP port (e.g. `192.168.8.154:47812`) on screen so the controller can connect directly via IP:port without mDNS.

---

## 3. Binary TCP Framing

All traffic over the single TCP connection uses a **10-byte big-endian binary header** followed immediately by the payload bytes.

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|      0x53 'S' |      0x54 'T' |      0x43 'C' |      0x4D 'M' |  Magic ("STCM")
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|  Version (1)  |  Frame Kind   |    Payload Length (high 16)   |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|    Payload Length (low 16)    |       Payload Bytes ...       |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

| Offset | Size | Field | Value / Constraint |
|---|---|---|---|
| `0..3` | 4 bytes | `magic` | Fixed ASCII `"STCM"` (`0x53 0x54 0x43 0x4D`) |
| `4` | 1 byte | `version` | `0x01` (protocol version 1) |
| `5` | 1 byte | `kind` | `0x01` = UTF-8 JSON control/telemetry (`controlJSON`), `0x02` = binary preview frame (`previewBinary`) |
| `6..9` | 4 bytes | `payloadLength` | Unsigned 32-bit big-endian integer, **`0 .. 2,097,152`** (2 MiB safety cap) |
| `10..` | `payloadLength` | `payload` | UTF-8 JSON (`0x01`) or binary preview frame (`0x02`) |

### Framing Validation & Error Handling

- Decoders MUST handle arbitrary TCP segmentation (including 1-byte reads) and multiple coalesced frames in a single read.
- Decoders MUST reject invalid magic, unsupported versions (`!= 0x01`), unknown frame kinds (`!= 0x01 && != 0x02`), and payload lengths `> 2,097,152` **before** allocating payload memory, flush the receive buffer, optionally emit an `error` event (`code = "framing_error"`), and close the socket.
- Closing a socket due to framing error MUST NEVER stop an active recording on the node.

---

## 4. Binary Preview Payload (`kind = 0x02`)

When `kind == 0x02`, the payload begins with a **9-byte big-endian preview header** followed by **at least 1 byte** of encoded image/video data:

```
Offset  Size  Field      Type / Values
0..3    4 B   sequence   UInt32 big-endian monotonic frame counter
4..5    2 B   width      UInt16 big-endian pixel width (e.g. 640)
6..7    2 B   height     UInt16 big-endian pixel height (e.g. 360)
8       1 B   codec      UInt8: 1 = JPEG, 2 = HEVC Annex-B, 3 = AVC Annex-B
9..     N B   data       Non-empty encoded frame bytes (N >= 1)
```

Nodes MUST drop preview frames whenever a client socket send is already in flight or thermal pressure reaches `critical`, so live preview never creates TCP backpressure or affects local recording stability.

---

## 5. Authentication & Session Lifecycle

1. Controller opens TCP connection to camera node.
2. Controller sends `hello` (`protocolVersion`, `controllerID`, `controllerName`, optional `authToken`).
3. Node checks `protocolVersion == 1`. On mismatch, node sends `error(code: "unsupported_version")` and closes the socket.
4. If the node has a non-empty LAN passcode configured, it compares trimmed UTF-8 bytes in **constant time** against `authToken`. On mismatch, node sends `error(code: "unauthorized")` and closes the socket.
5. On success, node sends `welcome(protocolVersion: 1, status: <NodeStatus>)` carrying the live authoritative recording state (`isRecording`, `activeTakeID`, lenses, storage, battery, thermal).
6. If a controller reconnects while the node is already recording, `welcome.status.isRecording == true` and `welcome.status.activeTakeID` immediately re-synchronize the controller without interrupting footage.
7. While at least one controller is authenticated, the node pushes `status` snapshots at ~1 Hz (and immediately on state transitions).
8. Any command received before `hello` succeeds MUST be rejected with `errorCode = "unauthenticated"`.

---

## 6. JSON Control Messages (`kind = 0x01`)

All JSON messages are flat UTF-8 JSON objects discriminated by `"type"`. Unknown keys MUST be ignored by decoders for forward compatibility. UUIDs use standard RFC 4122 hyphenated string form.

### 6.1 Controller -> Camera Node (`PhoneCameraCommand`)

| `type` | Fields | Notes |
|---|---|---|
| `"probeIdentity"` | `requestID: UUID` | Pre-auth non-sensitive identity probe allowed before `hello`; returns only node identity without exposing recording or storage state. |
| `"hello"` | `protocolVersion: Int`, `controllerID: UUID`, `controllerName: String`, `authToken: String?` | Must precede all authenticated commands on every connection. |
| `"identifyStatus"` | `requestID: UUID` | Requests immediate `commandReply` with fresh `status`. Does not mutate state. |
| `"startRecording"` | `requestID: UUID`, `requireStopped: Bool?` (default `false`), `takeContext: PhoneNodeTakeContext?` | Explicit idempotent start. Optional `takeContext` carries show/take editorial metadata; metadata decode errors never prevent recording from starting. If already recording: returns `accepted: true` when `requireStopped == false`, or `accepted: false, errorCode: "already_recording"` when `requireStopped == true`. |
| `"stopRecording"` | `requestID: UUID`, `expectedTakeID: UUID?`, `clockObservation: PhoneClockObservation?` | Explicit idempotent stop with optional final LAN clock observation. If already stopped: returns `accepted: true`. If recording and `expectedTakeID != nil && expectedTakeID != activeTakeID`: MUST reject with `accepted: false, errorCode: "take_mismatch"`. |
| `"selectLens"` | `requestID: UUID`, `lens: PhoneCameraLens` | Rejected with `"recording_active"` while recording, or `"lens_unavailable"` if not in `availableLenses`. |
| `"setFormat"` | `requestID: UUID`, `resolution: "1080p" \| "4K"`, `frameRate: Int` | Rejected with `"recording_active"` while recording or `"unsupported_format"` if hardware rejects it. |
| `"startPreview"` | `requestID: UUID`, `maxFPS: Int`, `maxWidth: Int`, `jpegQuality: Double` | Clamped by node to safe bounds (`1..15` fps, `240..960` px, `0.2..0.8` quality). Android nodes return `"preview_deferred"` honestly when preview is deferred during recording. |
| `"stopPreview"` | `requestID: UUID` | Disables preview delivery for this client without touching recording. |
| `"ping"` | `timestampMs: Int64` | Keepalive and LAN clock-sync request (`t1`, controller epoch ms). |
| `"syncTakeContext"` | `requestID: UUID`, `takeContext: PhoneNodeTakeContext`, `cues: [PhoneNodeCuePayload]?`, `expectedTakeID: UUID?` | Optional metadata extension: reconciles take identity and idempotent UUID cues across controller reconnects. |
| `"recordCue"` | `requestID: UUID`, `cue: PhoneNodeCuePayload`, `expectedTakeID: UUID?` | Optional metadata extension: delivers one idempotent UUID song/highlight/mark cue while recording. |
| `"clockSync"` | `requestID: UUID`, `observation: PhoneClockObservation`, `expectedTakeID: UUID?` | Optional metadata extension: delivers a controller LAN clock offset + uncertainty observation. |

### 6.2 Camera Node -> Controller (`PhoneCameraEvent`)

| `type` | Fields | Notes |
|---|---|---|
| `"welcome"` | `protocolVersion: Int`, `status: NodeStatus` | Sent once immediately after `hello` succeeds. |
| `"status"` | `status: NodeStatus` | Periodic ~1 Hz telemetry push and immediate transition broadcasts. |
| `"commandReply"` | `requestID: UUID`, `command: String`, `accepted: Bool`, `errorCode: String?`, `message: String?`, `status: NodeStatus?` | Reply to any `requestID`-bearing command. |
| `"pong"` | `timestampMs: Int64`, `nodeReceiveTimestampMs: Int64?`, `nodeTransmitTimestampMs: Int64?` | Echoes `t1` and optionally attaches `t2`/`t3` node epoch ms for clock sync. |
| `"error"` | `code: String`, `message: String` | Protocol-level errors (`"framing_error"`, `"decode_error"`, `"unsupported_version"`, `"unauthorized"`, `"unauthenticated"`). |

### 6.3 `NodeStatus` (`PhoneCameraStatus`) Schema

| Field | Type | Required | Description |
|---|---|---|---|
| `nodeID` | UUID string | Yes | Durable camera node UUID (matches mDNS TXT `nodeID`) |
| `deviceName` | String | Yes | Friendly device name |
| `modelName` | String | Yes | Hardware model string |
| `osVersion` | String | Yes | OS version string (e.g. `"Android 15 (API 35)"`, `"iOS 26.0"`) |
| `isRecording` | Bool | Yes | Authoritative local recording state |
| `recordingElapsedSeconds` | Int? | Optional | Elapsed seconds of current take (`null` when stopped) |
| `activeTakeID` | UUID string? | Optional | UUID of current active take (`null` when stopped) |
| `activeLens` | `PhoneCameraLens` | Yes | Currently active physical rear lens |
| `availableLenses` | `[PhoneLensDescriptor]` | Yes | Hardware-enumerated rear physical lenses |
| `resolution` | `"1080p" \| "4K"` | Yes | Active video recording resolution |
| `frameRate` | Double | Yes | Active video frame rate (e.g. `24.0`, `30.0`, `60.0`) |
| `movieFragmentIntervalSeconds` | Double | Yes | Crash-safe fragment/segment flush interval in seconds (default `2.0`) |
| `batteryPercent` | Int? | Optional | Battery charge `0..100` |
| `isCharging` | Bool? | Optional | External power / USB-C charging state |
| `storageFreeMB` | Int? | Optional | Free local storage in MiB |
| `storageTotalMB` | Int? | Optional | Total local storage in MiB |
| `recordRemainingSeconds` | Int? | Optional | Estimated remaining record duration at current bitrate |
| `thermalState` | `PhoneThermalState` | Yes | `"nominal"`, `"fair"`, `"serious"`, or `"critical"` |
| `timecode` | String? | Optional | Running SMPTE timecode when hardware/clock-backed (`null` if unavailable) |
| `audioLeftDBFS` | Double? | Optional | Left/mono mic peak level in dBFS (`null` when unreported) |
| `audioRightDBFS` | Double? | Optional | Right mic peak level in dBFS (`null` when unreported) |
| `isPreviewStreaming` | Bool | Yes | Whether node is actively transmitting preview frames |
| `serverPort` | UInt16 | Yes | Bound TCP port |
| `platform` | `"ios" \| "android" \| "unknown"` | Optional | Camera node OS family (optional v1 extension; unknown strings map to `"unknown"`) |
| `clockOffsetMs` | Double? | Optional | Node-reported LAN clock offset (`nodeClock - controllerClock`) in ms |
| `clockUncertaintyMs` | Double? | Optional | Clock alignment uncertainty bound (`RTT / 2`) in ms |
| `containerFormat` | String? | Optional | Local recording container (e.g. `"mov"`, `"fmp4"`, `"mp4-segmented"`) |
| `videoCodec` | String? | Optional | Hardware video codec (e.g. `"hevc"`, `"h264"`) |
| `isAudioAvailable` | Bool? | Optional | Whether microphone capture is available on the node |
| `recordingAlert` | String? | Optional | Non-fatal or early-stop recording alert surfaced to the controller |
| `metadataExtensionVersion` | Int? | Optional | Supported optional metadata extension version (`1`) |
| `optics` | `PhoneNodeOpticsSnapshot?` | Optional | Reported active device optics, focal length, aperture, and color metadata |
| `audioRoute` | `PhoneNodeAudioRouteSnapshot?` | Optional | Reported active audio input route, sample rate, and channel count |
| `pendingStampCount` | Int? | Optional | Count of completed clips queued for post-stop QuickTime `.mov` stamping |

### 6.4 Multi-Lens Descriptors (`PhoneCameraLens` & `PhoneLensDescriptor`)

`PhoneCameraLens` values:

| Raw Value | Typical iPhone | Typical Samsung Galaxy Ultra | Typical Google Pixel Pro |
|---|---|---|---|
| `"ultraWide"` | `0.5x` (13 mm) | `0.6x` (13 mm) | `0.5x` (12 mm) |
| `"wide"` | `1x` (24 mm) | `1x` (24 mm) | `1x` (24 mm) |
| `"telephoto"` | `3x` / `5x` | `3x` (67–70 mm) | *(absent on 3-lens Pixel Pro)* |
| `"superTelephoto"` | *(optional)* | `5x` (111–120 mm) / `10x` | `5x` (115–120 mm) |

Each `PhoneLensDescriptor` entry carries:
- `lens` (required): `PhoneCameraLens`
- `displayLabel` (required): compact pill text (`"0.6x"`, `"1x"`, `"3x"`, `"5x"`)
- `zoomFactor` (required): nominal zoom relative to `1.0x` wide
- `physicalCameraID` (optional): platform physical camera ID (e.g. Android Camera2 physical ID `"2"`, `"5"`, `"6"`)
- `focalLengthEquivalentMm` (optional): 35 mm equivalent focal length in millimeters

---

## 7. Local LAN Clock Offset Alignment (`ping` / `pong`)

To align takes across iPhone, Android, and controller devices on a local 5 GHz show LAN without external NTP servers, StageCam uses a 4-timestamp NTP / `RecSync-android` exchange over the existing `ping`/`pong` messages:

1. Controller records wall-clock epoch ms `t1` and sends:
   ```json
   {"type":"ping","timestampMs":1766422200000}
   ```
2. Camera node records receive epoch ms `t2` immediately upon decoding `ping`, records transmit epoch ms `t3` immediately before encoding `pong`, and replies:
   ```json
   {"type":"pong","timestampMs":1766422200000,"nodeReceiveTimestampMs":1766422200048,"nodeTransmitTimestampMs":1766422200049}
   ```
3. Controller records receive epoch ms `t4` and validates `t4 >= t1` and `t3 >= t2`.
4. Controller computes:
   - `roundTripMs = max(0, (t4 - t1) - (t3 - t2))`
   - `clockOffsetMs = ((t2 - t1) + (t3 - t4)) / 2.0` (meaning `nodeClock ≈ controllerClock + clockOffsetMs`)
   - `uncertaintyMs = roundTripMs / 2.0`
5. Both controller (`PhoneClockSyncEstimator`) and node (`ClockSyncEstimator`) retain a sliding window of the latest 8 valid samples and select the **minimum-RTT sample** to reject asymmetric Wi-Fi queuing spikes.
6. Backward compatibility: legacy v1 nodes that omit `nodeReceiveTimestampMs` and `nodeTransmitTimestampMs` continue to work for RTT/keepalive monitoring; controllers simply skip clock-offset updates for those pongs.

---

## 8. Wire Examples

### Example 1: Android Samsung Galaxy S25 Ultra `welcome` Payload

```json
{
  "type": "welcome",
  "protocolVersion": 1,
  "status": {
    "nodeID": "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
    "deviceName": "Galaxy S25 Ultra",
    "modelName": "Samsung SM-S938U",
    "osVersion": "Android 15 (API 35)",
    "isRecording": false,
    "activeLens": "wide",
    "availableLenses": [
      {"lens": "ultraWide", "displayLabel": "0.6x", "zoomFactor": 0.6, "physicalCameraID": "2", "focalLengthEquivalentMm": 13},
      {"lens": "wide", "displayLabel": "1x", "zoomFactor": 1.0, "physicalCameraID": "0", "focalLengthEquivalentMm": 24},
      {"lens": "telephoto", "displayLabel": "3x", "zoomFactor": 3.0, "physicalCameraID": "5", "focalLengthEquivalentMm": 67},
      {"lens": "superTelephoto", "displayLabel": "5x", "zoomFactor": 5.0, "physicalCameraID": "6", "focalLengthEquivalentMm": 111}
    ],
    "resolution": "4K",
    "frameRate": 30.0,
    "movieFragmentIntervalSeconds": 2.0,
    "batteryPercent": 92,
    "isCharging": true,
    "storageFreeMB": 210000,
    "storageTotalMB": 512000,
    "recordRemainingSeconds": 18000,
    "thermalState": "nominal",
    "isPreviewStreaming": false,
    "serverPort": 47812,
    "platform": "android",
    "containerFormat": "mp4-segmented",
    "videoCodec": "hevc"
  }
}
```

### Example 2: Framed Preview Packet (Hex)

Sequence `7`, `640x360`, codec `1` (JPEG), 4-byte test JPEG `FF D8 FF D9` (total payload = `9 + 4 = 13` bytes = `0x0000000D`):

```
53 54 43 4D   // Magic: "STCM"
01            // Version: 1
02            // Kind: previewBinary (0x02)
00 00 00 0D   // Payload length: 13 bytes
00 00 00 07   // Preview sequence: 7
02 80         // Width: 640
01 68         // Height: 360
01            // Codec: JPEG (1)
FF D8 FF D9   // JPEG payload bytes
```
