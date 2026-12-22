import Foundation

/// Shooting mode observed from an Insta360 `CE81` GPS Remote display notification.
public enum Insta360CameraMode: String, Codable, Equatable, Hashable, Sendable {
    case video
    case photo
    case timelapse
    case unknown
}

/// Parsed camera telemetry update decoded from an inbound Insta360 `CE81` GATT write.
///
/// Unreported or ambiguous fields stay `nil` / `.unknown` so callers never guess recording state.
public struct Insta360CameraStatusUpdate: Equatable, Hashable, Sendable {
    /// `true` when an active recording timer was confirmed, `false` when an idle mode display was
    /// confirmed, and `nil` when recording state cannot be proven from this packet.
    public var isRecording: Bool?
    public var elapsedSeconds: Int?
    public var batteryPercent: Int?
    public var cameraMode: Insta360CameraMode
    public var remainingText: String?
    public var rawDisplayText: String?
    /// `true` when the frame carried conflicting or malformed recording evidence (e.g., `REC 00:00:65 4K|30`
    /// or `RECORDING 4K|30`), signaling the session to clear stale `.stopped`/`.recording` state to `.unknown`.
    public var hasAmbiguousRecordingEvidence: Bool

    public init(
        isRecording: Bool? = nil,
        elapsedSeconds: Int? = nil,
        batteryPercent: Int? = nil,
        cameraMode: Insta360CameraMode = .unknown,
        remainingText: String? = nil,
        rawDisplayText: String? = nil,
        hasAmbiguousRecordingEvidence: Bool = false
    ) {
        self.isRecording = isRecording
        self.elapsedSeconds = elapsedSeconds
        self.batteryPercent = batteryPercent
        self.cameraMode = cameraMode
        self.remainingText = remainingText
        self.rawDisplayText = rawDisplayText
        self.hasAmbiguousRecordingEvidence = hasAmbiguousRecordingEvidence
    }
}

/// Typed representation of a validated inbound `CE81` camera-to-remote packet.
public enum Insta360CE81Packet: Equatable, Hashable, Sendable {
    /// Camera handshake (`0x07`) carrying a 6-character ASCII alphanumeric camera identifier.
    case cameraIdentifier(String)
    /// Display (`0x10`) or battery (`0x12`) status notification.
    case statusUpdate(Insta360CameraStatusUpdate)
    /// Opaque keepalive/heartbeat (`0x02`). Proves link liveness only; never asserts recording state.
    case heartbeat(messageType: UInt8, flag: UInt8)
    /// Structurally valid `FE EF FE` frame with an unhandled message type.
    case unknown(messageType: UInt8, flag: UInt8, payload: Data)
}

/// Connection-local `CE82` button sequence counter.
///
/// Observed Insta360 GPS Remote captures advance the sequence byte by 2 after each accepted BLE
/// notification. Callers MUST invoke `didSend()` only after the peripheral transport accepts the
/// notification (never on backpressure).
public struct Insta360ButtonSequence: Equatable, Hashable, Sendable {
    public private(set) var value: UInt8

    public init(initialValue: UInt8 = 0) {
        self.value = initialValue
    }

    public mutating func didSend() {
        value &+= 2
    }

    public mutating func reset() {
        value = 0
    }
}

/// Clean-room MIT wire codec for Insta360's `CE80` GPS Remote BLE peripheral architecture.
///
/// GATT profile advertised by the controller (peripheral role; camera connects as central):
/// - Service `CE80`: primary Insta360 GPS Remote service
/// - Characteristic `CE81` (Write / Write Without Response): camera-to-remote status & display writes
/// - Characteristic `CE82` (Notify / Read): remote-to-camera button triggers & optional opt-in GPS
/// - Characteristic `CE83` (Read): static remote info payload (`0x01 0x02`)
public enum Insta360CE80Protocol {
    // MARK: - GATT UUIDs and constants

    public static let serviceUUIDString = "CE80"
    public static let writeCharacteristicUUIDString = "CE81"
    public static let notifyCharacteristicUUIDString = "CE82"
    public static let infoCharacteristicUUIDString = "CE83"

    public static let advertisedRemoteName = "Insta360 GPS Remote"
    public static let remoteInfoPayload = Data([0x01, 0x02])

    public static let remoteToCameraMagic: [UInt8] = [0xFC, 0xEF, 0xFE]
    public static let cameraToRemoteMagic: [UInt8] = [0xFE, 0xEF, 0xFE]

    public static let buttonCommandType: UInt8 = 0x86
    public static let gpsPayloadCommandType: UInt8 = 0x83

    public static let cameraHeartbeatType: UInt8 = 0x02
    public static let cameraIdentifierType: UInt8 = 0x07
    public static let cameraDisplayStatusType: UInt8 = 0x10
    public static let cameraBatteryStatusType: UInt8 = 0x12

    // MARK: - Outbound Remote-to-Camera Packet Builders (CE82 / CE83)

    /// Builds a `CE82` shutter toggle command frame (`FC EF FE 86 <seq> 03 01 02 00`).
    ///
    /// WARNING: Insta360 `CE80` shutter is a toggle trigger, not an idempotent start/stop opcode.
    /// Callers MUST enforce confirmed-state gating before transmitting this frame.
    public static func shutterTogglePacket(sequence: UInt8 = 0) -> Data {
        buildRemoteFrame(type: buttonCommandType, sequence: sequence, payload: [0x01, 0x02, 0x00])
    }

    /// Builds a `CE82` mode-button press command frame (`FC EF FE 86 <seq> 03 01 01 00`).
    public static func modeButtonPacket(sequence: UInt8 = 0) -> Data {
        buildRemoteFrame(type: buttonCommandType, sequence: sequence, payload: [0x01, 0x01, 0x00])
    }

    /// Builds a `CE82` short power/screen toggle command frame (`FC EF FE 86 <seq> 03 01 00 00`).
    public static func screenTogglePacket(sequence: UInt8 = 0) -> Data {
        buildRemoteFrame(type: buttonCommandType, sequence: sequence, payload: [0x01, 0x00, 0x00])
    }

    /// Builds a `CE82` 3-second power-off command frame (`FC EF FE 86 <seq> 03 01 00 03`).
    public static func powerOffPacket(sequence: UInt8 = 0) -> Data {
        buildRemoteFrame(type: buttonCommandType, sequence: sequence, payload: [0x01, 0x00, 0x03])
    }

    /// Returns the `CE83` remote information read response (`01 02`).
    public static func remoteInfoPacket() -> Data {
        remoteInfoPayload
    }

    /// Builds an optional opt-in `CE82` GPS payload frame carrying a validated NMEA `$GPRMC`
    /// sentence (`FC EF FE 83 <seq> <len> <nmea...>`).
    ///
    /// Returns `nil` if coordinates are invalid/non-finite or exceed single-frame payload limits.
    /// Callers MUST NOT invoke or transmit this packet unless GPS tagging is explicitly enabled.
    public static func gpsLocationPacket(sample: LocationSample, sequence: UInt8 = 0) -> Data? {
        guard let nmea = formatGPRMCSentence(sample: sample) else { return nil }
        let bytes = Array(nmea.utf8)
        guard !bytes.isEmpty, bytes.count <= Int(UInt8.max) else { return nil }
        return buildRemoteFrame(type: gpsPayloadCommandType, sequence: sequence, payload: bytes)
    }

    /// Returns `true` when `data` is a `CE82` remote-to-camera GPS payload frame (`FC EF FE 83 ...`).
    public static func isGPSPayloadPacket(_ data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let start = data.startIndex
        return data[start] == remoteToCameraMagic[0]
            && data[start + 1] == remoteToCameraMagic[1]
            && data[start + 2] == remoteToCameraMagic[2]
            && data[start + 3] == gpsPayloadCommandType
    }

    /// Decodes and validates a `CE82` GPS payload frame, verifying framing and NMEA XOR checksum.
    public static func decodeGPSLocationSentence(from data: Data) -> String? {
        guard data.count >= 6 else { return nil }
        let bytes = Array(data)
        guard bytes[0] == remoteToCameraMagic[0],
              bytes[1] == remoteToCameraMagic[1],
              bytes[2] == remoteToCameraMagic[2],
              bytes[3] == gpsPayloadCommandType
        else { return nil }
        let payloadLength = Int(bytes[5])
        guard bytes.count == 6 + payloadLength, payloadLength > 0 else { return nil }
        let payloadBytes = Array(bytes[6..<(6 + payloadLength)])
        guard let sentence = String(bytes: payloadBytes, encoding: .ascii),
              sentence.hasPrefix("$GPRMC,"),
              verifyNMEAChecksum(sentence)
        else { return nil }
        return sentence
    }

    /// Extracts the 6-character ASCII alphanumeric wake/handshake suffix from an advertised camera
    /// name (e.g., `"GO 3S ABC123"` -> `"ABC123"`).
    public static func cameraIdentifierString(from cameraName: String) -> String? {
        let trimmed = cameraName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return nil }
        let suffix = String(trimmed.suffix(6))
        guard suffix.unicodeScalars.allSatisfy(isASCIIAlphanumeric) else { return nil }
        return suffix
    }

    /// Returns the UTF-8 bytes of `cameraIdentifierString(from:)`.
    public static func cameraIdentifierData(from cameraName: String) -> Data? {
        cameraIdentifierString(from: cameraName).map { Data($0.utf8) }
    }

    // MARK: - Inbound Camera-to-Remote Packet Parser (CE81)

    /// Parses one `CE81` camera-to-remote GATT write into a typed packet.
    ///
    /// Strictly validates the 3-byte `FE EF FE` magic header and exact `6 + payloadLength` frame
    /// size. Returns `nil` for truncated, oversized, or non-`CE81` frames.
    public static func parseCameraPacket(_ data: Data) -> Insta360CE81Packet? {
        guard data.count >= 6 else { return nil }
        let bytes = Array(data)
        guard bytes[0] == cameraToRemoteMagic[0],
              bytes[1] == cameraToRemoteMagic[1],
              bytes[2] == cameraToRemoteMagic[2]
        else { return nil }

        let messageType = bytes[3]
        let flag = bytes[4]
        let payloadLength = Int(bytes[5])
        guard bytes.count == 6 + payloadLength else { return nil }

        let payload = Array(bytes[6..<(6 + payloadLength)])

        switch messageType {
        case cameraIdentifierType:
            guard flag == 0x00,
                  payload.count == 6,
                  payload.allSatisfy(isASCIIAlphanumericByte),
                  let identifier = String(bytes: payload, encoding: .ascii)
            else { return nil }
            return .cameraIdentifier(identifier)

        case cameraHeartbeatType:
            // Type 0x02 is an opaque keepalive/heartbeat and is NOT a reliable recording flag.
            return .heartbeat(messageType: messageType, flag: flag)

        case cameraDisplayStatusType:
            guard let update = parseDisplayStatusPayload(payload) else { return nil }
            return .statusUpdate(update)

        case cameraBatteryStatusType:
            guard let firstByte = payload.first, (0...100).contains(firstByte) else { return nil }
            return .statusUpdate(
                Insta360CameraStatusUpdate(
                    isRecording: nil,
                    elapsedSeconds: nil,
                    batteryPercent: Int(firstByte),
                    cameraMode: .unknown
                )
            )

        default:
            return .unknown(messageType: messageType, flag: flag, payload: Data(payload))
        }
    }

    /// Convenience helper returning `Insta360CameraStatusUpdate` when `data` is a valid status frame.
    public static func parseStatusUpdate(_ data: Data) -> Insta360CameraStatusUpdate? {
        guard case .statusUpdate(let update) = parseCameraPacket(data) else { return nil }
        return update
    }

    // MARK: - Inbound Frame Builders (for deterministic tests & protocol simulation)

    /// Builds a valid `CE81` display status frame (`FE EF FE 10 <flag> <len> <ctrl4> <ascii>`).
    public static func makeCameraDisplayPacket(
        text: String,
        flag: UInt8 = 0x80,
        controlBytes: [UInt8] = [0x01, 0x00, 0x00, 0x00]
    ) -> Data? {
        guard controlBytes.count == 4 else { return nil }
        let textBytes = Array(text.utf8)
        let payloadLength = controlBytes.count + textBytes.count
        guard payloadLength <= Int(UInt8.max) else { return nil }
        return Data(cameraToRemoteMagic + [cameraDisplayStatusType, flag, UInt8(payloadLength)] + controlBytes + textBytes)
    }

    /// Builds a valid `CE81` camera identifier handshake frame (`FE EF FE 07 00 06 <6 ASCII bytes>`).
    public static func makeCameraIdentifierPacket(_ identifier: String) -> Data? {
        let bytes = Array(identifier.utf8)
        guard bytes.count == 6, bytes.allSatisfy(isASCIIAlphanumericByte) else { return nil }
        return Data(cameraToRemoteMagic + [cameraIdentifierType, 0x00, 0x06] + bytes)
    }

    /// Builds a valid `CE81` battery status frame (`FE EF FE 12 00 01 <percent>`).
    public static func makeCameraBatteryPacket(percent: Int) -> Data? {
        guard (0...100).contains(percent) else { return nil }
        return Data(cameraToRemoteMagic + [cameraBatteryStatusType, 0x00, 0x01, UInt8(percent)])
    }

    /// Builds a valid `CE81` opaque heartbeat frame (`FE EF FE 02 00 05 <5 bytes>`).
    public static func makeCameraHeartbeatPacket(flag: UInt8 = 0x00, payload: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00]) -> Data? {
        guard payload.count <= Int(UInt8.max) else { return nil }
        return Data(cameraToRemoteMagic + [cameraHeartbeatType, flag, UInt8(payload.count)] + payload)
    }

    // MARK: - Private helpers

    private static func buildRemoteFrame(type: UInt8, sequence: UInt8, payload: [UInt8]) -> Data {
        precondition(payload.count <= Int(UInt8.max), "CE82 payload cannot exceed 255 bytes")
        var frame = Data(capacity: 6 + payload.count)
        frame.append(contentsOf: remoteToCameraMagic)
        frame.append(type)
        frame.append(sequence)
        frame.append(UInt8(payload.count))
        frame.append(contentsOf: payload)
        return frame
    }

    private static func parseDisplayStatusPayload(_ payload: [UInt8]) -> Insta360CameraStatusUpdate? {
        // 0x10 display frames carry 4 display-control bytes followed by ASCII display text.
        guard payload.count > 4 else { return nil }
        var textBytes = Array(payload.dropFirst(4))
        while textBytes.last == 0x00 {
            textBytes.removeLast()
        }
        guard !textBytes.isEmpty else { return nil }
        // Reject corrupted frames carrying control characters or non-ASCII bytes.
        guard textBytes.allSatisfy({ $0 == 0x20 || (0x21...0x7E).contains($0) }) else {
            return nil
        }
        guard let rawText = String(bytes: textBytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces),
            !rawText.isEmpty
        else { return nil }

        let tokens = rawText.split(whereSeparator: { $0 == " " }).map(String.init)
        let battery = extractBatteryPercent(from: tokens)

        // 1. Confirmed active recording timer:
        //    - Leading dot marker `.HH:MM:SS` or `.MM:SS` (GPS Remote OLED red recording dot)
        //    - Explicit `REC HH:MM:SS` or `REC MM:SS`
        if let elapsed = extractConfirmedRecordingElapsedSeconds(from: tokens) {
            return Insta360CameraStatusUpdate(
                isRecording: true,
                elapsedSeconds: elapsed,
                batteryPercent: battery,
                cameraMode: .unknown,
                remainingText: nil,
                rawDisplayText: rawText
            )
        }

        // Reject ambiguous/conflicting frames carrying a recording indicator (`REC`, `RECORDING`,
        // or leading `.` timer token) whose clock failed validation — NEVER fall through to idle,
        // and flag `hasAmbiguousRecordingEvidence` so sessions clear any stale `.stopped` state!
        if hasAmbiguousRecordingMarker(tokens: tokens) {
            return Insta360CameraStatusUpdate(
                isRecording: nil,
                elapsedSeconds: nil,
                batteryPercent: battery,
                cameraMode: .unknown,
                remainingText: nil,
                rawDisplayText: rawText,
                hasAmbiguousRecordingEvidence: true
            )
        }

        // 2. Confirmed idle mode / capture-settings display (never recording):
        if let idleMode = detectIdleCameraMode(tokens: tokens) {
            return Insta360CameraStatusUpdate(
                isRecording: false,
                elapsedSeconds: nil,
                batteryPercent: battery,
                cameraMode: idleMode,
                remainingText: nil,
                rawDisplayText: rawText
            )
        }

        // 3. Remaining runtime (`HH:MM:SS` without leading dot) or padded remaining shot count:
        //    HARD SAFETY RULE: never treat remaining-runtime/count as either recording or stopped.
        if isRemainingRuntimeOrCount(tokens: tokens) {
            return Insta360CameraStatusUpdate(
                isRecording: nil,
                elapsedSeconds: nil,
                batteryPercent: battery,
                cameraMode: .unknown,
                remainingText: rawText,
                rawDisplayText: rawText
            )
        }

        // 4. Unrecognized text: keep recording state `.unknown` (nil).
        return Insta360CameraStatusUpdate(
            isRecording: nil,
            elapsedSeconds: nil,
            batteryPercent: battery,
            cameraMode: .unknown,
            remainingText: nil,
            rawDisplayText: rawText
        )
    }

    private static func hasAmbiguousRecordingMarker(tokens: [String]) -> Bool {
        for token in tokens {
            let upper = token.uppercased()
            if upper == "REC"
                || upper == "RECORD"
                || upper == "RECORDING"
                || upper.hasPrefix("REC:")
                || upper.hasPrefix("REC.")
            {
                return true
            }
            if token.hasPrefix("."), token.count >= 2 {
                let afterDot = token.dropFirst()
                if afterDot.contains(":") || afterDot.first?.isNumber == true {
                    return true
                }
            }
        }
        return false
    }

    /// Extracts confirmed recording elapsed seconds ONLY when every non-battery token in the
    /// display frame belongs to a strict recording-timer format (`".HH:MM:SS"`, `".MM:SS"`, or
    /// `"REC HH:MM:SS"` / `"REC MM:SS"`). Conflicting text like `"ERROR REC 00:00:05"` or
    /// `"NOT REC 00:00:05"` is rejected so `hasAmbiguousRecordingMarker` marks it ambiguous.
    private static func extractConfirmedRecordingElapsedSeconds(from tokens: [String]) -> Int? {
        let nonBattery = tokens.filter { !isBatteryToken($0) }
        switch nonBattery.count {
        case 1:
            let token = nonBattery[0]
            guard token.hasPrefix(".") else { return nil }
            return parseClockSeconds(String(token.dropFirst()))
        case 2:
            guard nonBattery[0].uppercased() == "REC" else { return nil }
            let next = nonBattery[1]
            let candidate = next.hasPrefix(".") ? String(next.dropFirst()) : next
            return parseClockSeconds(candidate)
        default:
            return nil
        }
    }

    /// Parses strict `HH:MM:SS` or `MM:SS` where minutes and seconds are 2 digits in `00...59`.
    private static func parseClockSeconds(_ token: String) -> Int? {
        guard !token.isEmpty else { return nil }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
                return nil
            }
        }
        if parts.count == 3 {
            guard parts[0].count >= 2, parts[0].count <= 3,
                  parts[1].count == 2, parts[2].count == 2,
                  let hours = Int(parts[0]),
                  let minutes = Int(parts[1]), minutes < 60,
                  let seconds = Int(parts[2]), seconds < 60
            else { return nil }
            return hours * 3600 + minutes * 60 + seconds
        } else {
            guard parts[0].count == 2, parts[1].count == 2,
                  let minutes = Int(parts[0]), minutes < 60,
                  let seconds = Int(parts[1]), seconds < 60
            else { return nil }
            return minutes * 60 + seconds
        }
    }

    /// Recognizes strict idle capture-mode display frames ONLY when every non-battery token belongs
    /// to a known idle mode/settings vocabulary, preventing arbitrary text like `"VIDEO RECORDING"`
    /// or `"ERROR 4K|30"` from being misclassified as confirmed stopped.
    private static func detectIdleCameraMode(tokens: [String]) -> Insta360CameraMode? {
        let modeTokens = tokens.filter { !isBatteryToken($0) }
        guard !modeTokens.isEmpty else { return nil }

        var detectedMode: Insta360CameraMode?
        for token in modeTokens {
            let t = token.uppercased()
            if t == "TIMELAPSE" || t == "TIMESHIFT" || t == "STARLAPSE" {
                if detectedMode == .photo {
                    return nil
                }
                detectedMode = .timelapse
            } else if t == "PHOTO" || t == "BURST" || t == "INTERVAL" || t == "PURESHOT" || matchesMegapixelToken(t) {
                if detectedMode == nil || detectedMode == .photo {
                    detectedMode = .photo
                } else {
                    return nil
                }
            } else if t == "VIDEO" || t == "FREEFRAME" || t == "LOOP" || t == "PRE-REC" || t == "PREREC" || matchesVideoFormatToken(t) {
                if detectedMode == nil {
                    detectedMode = .video
                } else if detectedMode == .photo {
                    return nil
                }
            } else if t == "HDR" || t == "ME" || t == "MODE" {
                // Allowed qualifier alongside an explicit mode token (e.g. "HDR PHOTO", "HDR VIDEO", "ME MODE").
                continue
            } else {
                // Unknown extra token alongside a mode word (e.g., "RECORDING", "ERROR", "STOPPING"):
                // refuse to infer confirmed idle!
                return nil
            }
        }
        return detectedMode
    }

    private static func isBatteryToken(_ token: String) -> Bool {
        extractBatteryPercent(from: [token]) != nil
    }

    private static func matchesMegapixelToken(_ token: String) -> Bool {
        let primary = token.split(separator: "|", maxSplits: 1).first.map(String.init) ?? token
        guard primary.hasSuffix("MP"), primary.count >= 3 else { return false }
        let num = primary.dropLast(2)
        return !num.isEmpty && num.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    private static func matchesVideoFormatToken(_ token: String) -> Bool {
        // Matches "<res>|<fps>" or "<res>/<fps>" where <res> ends in K or P (e.g. "4K|30", "5.7K|30", "1080P|60").
        let separators: [Character] = ["|", "/"]
        for sep in separators where token.contains(sep) {
            let parts = token.split(separator: sep, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let res = String(parts[0])
            let fps = String(parts[1])
            let validRes = (res.hasSuffix("K") || res.hasSuffix("P"))
                && res.count >= 2
                && res.dropLast().allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
            let validFPS = !fps.isEmpty
                && fps.count <= 3
                && fps.allSatisfy { $0.isASCII && $0.isNumber }
                && (Int(fps) ?? 0) > 0
            if validRes && validFPS {
                return true
            }
        }
        return false
    }

    private static func isRemainingRuntimeOrCount(tokens: [String]) -> Bool {
        guard let first = tokens.first else { return false }
        // Bare HH:MM:SS / MM:SS (without leading recording dot) indicates remaining SD runtime.
        if !first.hasPrefix("."), parseClockSeconds(first) != nil {
            return true
        }
        // Padded numeric remaining shot counter (e.g. "00999" or "9999").
        if tokens.count == 1, first.count >= 2, first.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return true
        }
        return false
    }

    private static func extractBatteryPercent(from tokens: [String]) -> Int? {
        for token in tokens {
            let upper = token.uppercased()
            let candidate: Substring?
            if upper.hasPrefix("BAT:") {
                candidate = upper.dropFirst(4)
            } else if upper.hasPrefix("BAT=") {
                candidate = upper.dropFirst(4)
            } else if upper.hasPrefix("BATT:") {
                candidate = upper.dropFirst(5)
            } else {
                candidate = nil
            }
            if let raw = candidate {
                let digits = raw.hasSuffix("%") ? raw.dropLast() : raw
                if !digits.isEmpty,
                   digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                   let value = Int(digits),
                   (0...100).contains(value)
                {
                    return value
                }
            }
        }
        return nil
    }

    private static func formatGPRMCSentence(sample: LocationSample) -> String? {
        guard sample.latitude.isFinite, (-90.0...90.0).contains(sample.latitude),
              sample.longitude.isFinite, (-180.0...180.0).contains(sample.longitude)
        else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond],
            from: sample.timestampUTC
        )
        guard let year = comps.year, let month = comps.month, let day = comps.day,
              let hour = comps.hour, let minute = comps.minute, let second = comps.second
        else { return nil }
        let centiseconds = min(99, max(0, (comps.nanosecond ?? 0) / 10_000_000))
        let utcTime = String(format: "%02d%02d%02d.%02d", hour, minute, second, centiseconds)
        let utcDate = String(format: "%02d%02d%02d", day, month, abs(year) % 100)

        let latHemi = sample.latitude >= 0 ? "N" : "S"
        let lonHemi = sample.longitude >= 0 ? "E" : "W"
        let latStr = formatNMEACoordinate(abs(sample.latitude), degreeDigits: 2)
        let lonStr = formatNMEACoordinate(abs(sample.longitude), degreeDigits: 3)

        let knots: String
        if let mps = sample.speedMetersPerSecond, mps.isFinite, mps >= 0 {
            knots = String(format: "%.2f", mps * 1.9438444924406)
        } else {
            knots = "0.00"
        }

        let course: String
        if let deg = sample.courseDegrees, deg.isFinite, deg >= 0 {
            let normalized = deg.truncatingRemainder(dividingBy: 360.0)
            course = String(format: "%.1f", normalized)
        } else {
            course = "0.0"
        }

        let body = "GPRMC,\(utcTime),A,\(latStr),\(latHemi),\(lonStr),\(lonHemi),\(knots),\(course),\(utcDate),,,A"
        let checksum = nmeaXORChecksum(body)
        return String(format: "$%@*%02X\r\n", body, checksum)
    }

    /// Formats decimal degrees into NMEA `DDMM.MMMM` / `DDDMM.MMMM`, rounding minutes first and
    /// carrying `60.0000` minutes into the next whole degree so boundary values like `32.9999999`
    /// format as `3300.0000` instead of invalid `3260.0000`.
    private static func formatNMEACoordinate(_ absoluteDegrees: Double, degreeDigits: Int) -> String {
        var degrees = Int(absoluteDegrees)
        let minutes = (absoluteDegrees - Double(degrees)) * 60.0
        var scaledMinutes = Int((minutes * 10_000.0).rounded())
        if scaledMinutes >= 600_000 {
            degrees += scaledMinutes / 600_000
            scaledMinutes %= 600_000
        }
        let wholeMinutes = scaledMinutes / 10_000
        let fractionalMinutes = scaledMinutes % 10_000
        return String(format: "%0\(degreeDigits)d%02d.%04d", degrees, wholeMinutes, fractionalMinutes)
    }

    private static func nmeaXORChecksum(_ body: String) -> UInt8 {
        body.utf8.reduce(0) { $0 ^ $1 }
    }

    private static func verifyNMEAChecksum(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$"), let starIdx = trimmed.firstIndex(of: "*") else { return false }
        let bodyStart = trimmed.index(after: trimmed.startIndex)
        let body = String(trimmed[bodyStart..<starIdx])
        let hexStart = trimmed.index(after: starIdx)
        let hexStr = String(trimmed[hexStart...])
        guard hexStr.count == 2, let expected = UInt8(hexStr, radix: 16) else { return false }
        return nmeaXORChecksum(body) == expected
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        (0x30...0x39).contains(scalar.value)
            || (0x41...0x5A).contains(scalar.value)
            || (0x61...0x7A).contains(scalar.value)
    }

    private static func isASCIIAlphanumericByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
            || (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte)
    }
}
