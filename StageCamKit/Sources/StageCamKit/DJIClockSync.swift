import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - Wire Constants

/// DUML wire constants for DJI pre-roll wall-clock synchronization and readback.
///
/// Wall-clock sync sets the camera's internal RTC so recorded file timestamps align across cameras.
/// It is **not** frame-accurate SMPTE timecode jam (`TimecodeJamService` retains its refusal for
/// unverified native SMPTE timecode writes).
public enum DJIClockSyncWire {
    /// App DUML sender address (`0x02`).
    public static let senderApp: UInt8 = Duml.senderApp
    /// System / RTC subsystem receiver (`type = 0x08`, `id = 1`). Receiver `0x01` silently drops
    /// `0x00/0x6A` and does not answer `0x00/0x4B`.
    public static let receiverSystemRTC: UInt8 = 0x28
    /// Gimbal telemetry receiver (`0x04`), targeted first on Osmo Pocket 3 before `0x28`.
    public static let receiverGimbal: UInt8 = 0x04

    /// General / system DUML command set (`0x00`).
    public static let cmdSetSystem: UInt8 = 0x00
    /// Unix epoch + UTC offset + IANA timezone wall-clock write (`0x00/0x6A`).
    public static let cmdIdSetUnixClock: UInt8 = 0x6A
    /// Local Gregorian date-time + UTC offset wall-clock write (`0x00/0x4A`, Pocket 3).
    public static let cmdIdSetDateTimeClock: UInt8 = 0x4A
    /// Camera wall-clock readback request (`0x00/0x4B`).
    public static let cmdIdGetClock: UInt8 = 0x4B

    /// Maximum UTF-8 byte length for the IANA timezone field (length-prefixed by `u8`).
    public static let maxIANATimeZoneLength = Int(UInt8.max)
    /// Exact payload length for `0x00/0x4A` local date-time + UTC offset writes.
    public static let pocket3DateTimePayloadLength = 9
    /// Exact payload length for successful `0x00/0x4B` wall-clock readback replies.
    public static let readbackReplyPayloadLength = 10
    /// Default spacing between Pocket 3's `0x04` (gimbal) and `0x28` (system/RTC) `0x00/0x4A` frames.
    public static let defaultPocket3InterCommandDelay: Duration = .seconds(1)
    /// Maximum acceptable absolute offset between host time and `0x00/0x4B` readback for `.syncedVerified`.
    public static let defaultMaxVerifiedReadbackOffsetSeconds: TimeInterval = 5.0
}

// MARK: - Protocol Selection

/// Wire protocol family used to synchronize a DJI camera's wall-clock RTC while idle.
///
/// Distinct from SMPTE timecode jam: this updates camera wall-clock / file creation timestamps only.
public enum DJIClockSyncProtocol: String, Codable, Equatable, Hashable, Sendable {
    /// DUML `0x00/0x6A` to receiver `0x28` (unix seconds + UTC offset + IANA timezone).
    /// Used by Action 6 (`0x0018`), Action 5 Pro (`0x0015`), Osmo Nano (`0x0019`),
    /// Pocket 4 (`0x0021`), and Pocket 4 Pro (`0x0022`).
    case unixTimeZone6A

    /// DUML `0x00/0x4A` to receiver `0x04` (gimbal) FIRST, then receiver `0x28` (system/RTC).
    /// Used by Osmo Pocket 3 (`0x0020`, including Xtra Muse).
    case pocket3DateTime4A

    public var displayName: String {
        switch self {
        case .unixTimeZone6A: "DUML 00/6A Wall-Clock (Unix + IANA)"
        case .pocket3DateTime4A: "DUML 00/4A Wall-Clock (Pocket 3 Local)"
        }
    }
}

// MARK: - ACK & Readback Models

/// Strict ACK classification for wall-clock write commands (`0x00/0x6A` and `0x00/0x4A`).
public enum DJIClockSyncAckResult: Equatable, Hashable, Sendable {
    case accepted
    case unsupportedByFirmware
    case rejected(code: UInt8, reason: String)
    case malformed(String)
    case unmatched
}

/// Camera-local wall-clock timestamp decoded from a `0x00/0x4B` readback reply.
///
/// Note: bytes 8–9 of `0x00/0x4B` remain `0x00 0x00` even when a non-zero timezone offset was
/// written via `0x00/0x6A`; they do not carry a UTC offset.
public struct DJICameraWallClockReading: Codable, Equatable, Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int
    public let hour: Int
    public let minute: Int
    public let second: Int
    /// Trailing unknown bytes `[8, 9]` from the 10-byte `0x00/0x4B` payload (observed `0x00, 0x00`).
    public let trailingByte0: UInt8
    public let trailingByte1: UInt8

    public init(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
        trailingByte0: UInt8 = 0,
        trailingByte1: UInt8 = 0
    ) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.trailingByte0 = trailingByte0
        self.trailingByte1 = trailingByte1
    }

    /// Converts these camera-local Gregorian fields into an absolute `Date` interpreted in `timeZone`.
    /// Always uses the explicit Gregorian calendar (`en_US_POSIX`), independent of host locale.
    ///
    /// When `referenceDate` is supplied during a fall-back DST repeated local hour (e.g. two
    /// occurrences of `01:30` on a DST transition), resolves all valid matching instants in
    /// `timeZone` and selects the one nearest `referenceDate`.
    public func date(in timeZone: TimeZone, nearestTo referenceDate: Date? = nil) -> Date? {
        let calendar = DJIClockSyncCodec.gregorianCalendar(in: timeZone)
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = timeZone
        comps.era = 1
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second

        guard let baseCandidate = calendar.date(from: comps),
              matchesLocalComponents(baseCandidate, in: calendar)
        else {
            return nil
        }

        guard let referenceDate else {
            return baseCandidate
        }

        // Probe DST fallback shifts (1-hour and 30-minute transitions) for repeated local times.
        let shiftProbes: [TimeInterval] = [0, -3600, 3600, -1800, 1800]
        var bestDate = baseCandidate
        var bestDistance = abs(baseCandidate.timeIntervalSince(referenceDate))
        for shift in shiftProbes where shift != 0 {
            let shifted = baseCandidate.addingTimeInterval(shift)
            guard matchesLocalComponents(shifted, in: calendar) else { continue }
            let distance = abs(shifted.timeIntervalSince(referenceDate))
            if distance < bestDistance {
                bestDate = shifted
                bestDistance = distance
            }
        }
        return bestDate
    }

    /// Signed difference `(cameraClock - hostDate)` in seconds when interpreted in `timeZone`,
    /// resolving fall-back DST repeated local hours against `hostDate`.
    public func offsetSeconds(relativeTo hostDate: Date, in timeZone: TimeZone) -> TimeInterval? {
        guard let cameraDate = date(in: timeZone, nearestTo: hostDate) else { return nil }
        return cameraDate.timeIntervalSince(hostDate)
    }

    /// ISO-like local timestamp string (`YYYY-MM-DDTHH:MM:SS`) without claiming a UTC offset.
    public var formattedLocalTimestamp: String {
        String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            year,
            month,
            day,
            hour,
            minute,
            second
        )
    }

    private func matchesLocalComponents(_ candidate: Date, in calendar: Calendar) -> Bool {
        let roundTrip = calendar.dateComponents(
            [.era, .year, .month, .day, .hour, .minute, .second],
            from: candidate
        )
        return roundTrip.era == 1
            && roundTrip.year == year
            && roundTrip.month == month
            && roundTrip.day == day
            && roundTrip.hour == hour
            && roundTrip.minute == minute
            && roundTrip.second == second
    }
}

/// Decoded outcome of a `0x00/0x4B` camera wall-clock readback reply.
public enum DJIClockReadbackResult: Equatable, Hashable, Sendable {
    case reading(DJICameraWallClockReading)
    case unsupportedByFirmware
    case rejected(code: UInt8, reason: String)
    case malformed(String)
    case unmatched
}

// MARK: - Pure Wire Codec

/// Pure, deterministic DUML encoder and decoder for DJI pre-roll wall-clock sync (`0x00/0x6A`,
/// Pocket 3 `0x00/0x4A`) and wall-clock readback (`0x00/0x4B`).
public enum DJIClockSyncCodec {
    /// Strictly allowlisted models for DUML `0x00/0x6A` wall-clock sync:
    /// Action 5 Pro (`0x0015`), Action 6 (`0x0018`), Osmo Nano (`0x0019`),
    /// Pocket 4 (`0x0021`), and Pocket 4 Pro (`0x0022`).
    private static let unix6AModelIDs: Set<Int> = [
        0x0015, // Osmo Action 5 Pro / Xtra Edge Pro
        0x0018, // Osmo Action 6
        0x0019, // Osmo Nano / Xtra Atto
        0x0021, // Osmo Pocket 4
        0x0022, // Osmo Pocket 4 Pro
    ]

    /// Constructs an explicit Gregorian POSIX calendar for `timeZone`, immune to non-Gregorian
    /// host locales such as `th-TH-u-ca-buddhist`.
    internal static func gregorianCalendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = timeZone
        return calendar
    }

    /// Selects the wire-confirmed wall-clock protocol for `model` / `modelId`, or returns `nil`
    /// for drones and models outside the verified set (fail closed).
    public static func syncProtocol(for model: CameraModel, modelId: Int? = nil) -> DJIClockSyncProtocol? {
        if model.isDrone { return nil }
        if let id = modelId {
            if id >= 0x40 { return nil }
            if id == 0x0020 { return .pocket3DateTime4A }
            if unix6AModelIDs.contains(id) { return .unixTimeZone6A }
            return nil
        }

        if model.isPocket3 { return .pocket3DateTime4A }
        if model.isAction6 || model.isPocket4Pro || model.family == .nano {
            return .unixTimeZone6A
        }

        let normalized = model.name
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        if normalized.contains("pocket3") || normalized.contains("muse") {
            return .pocket3DateTime4A
        }
        if normalized.contains("pocket4")
            || normalized.contains("action6")
            || normalized.contains("action5")
            || normalized.contains("edgepro")
            || normalized.contains("nano")
            || normalized.contains("atto")
        {
            return .unixTimeZone6A
        }
        return nil
    }

    // MARK: 0x00/0x6A Encoding

    /// Encodes the `0x00/0x6A` payload:
    /// `01 00` + `[unixSeconds: u64-LE]` + `[utcOffsetMinutes: i16-LE]` + `[ianaLength: u8]` + `[IANA ASCII]`.
    public static func encodeUnixClockPayload(
        date: Date,
        timeZone: TimeZone,
        ianaIdentifier: String? = nil
    ) -> [UInt8]? {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite, interval >= 0 else { return nil }
        let floored = floor(interval)
        // `UInt64(exactly:)` safely rejects `Double(UInt64.max)` (which rounds up to 2^64) without trapping.
        guard let unixSeconds = UInt64(exactly: floored) else { return nil }

        guard let offsetI16 = utcOffsetMinutesInt16(for: date, in: timeZone) else { return nil }
        let zoneID = ianaIdentifier ?? timeZone.identifier
        let zoneBytes = Array(zoneID.utf8)
        guard !zoneBytes.isEmpty,
              zoneBytes.count <= DJIClockSyncWire.maxIANATimeZoneLength,
              zoneBytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else {
            return nil
        }

        var payload: [UInt8] = []
        payload.reserveCapacity(13 + zoneBytes.count)
        payload.append(0x01)
        payload.append(0x00)
        appendUInt64LE(unixSeconds, to: &payload)
        appendInt16LE(offsetI16, to: &payload)
        payload.append(UInt8(zoneBytes.count))
        payload.append(contentsOf: zoneBytes)
        return payload
    }

    /// Encodes a complete DUML `0x00/0x6A` frame addressed to receiver `0x28` (system/RTC).
    public static func encodeUnixClockFrame(
        date: Date,
        timeZone: TimeZone,
        ianaIdentifier: String? = nil,
        seq: UInt16 = 0
    ) -> Duml.Frame? {
        guard let payload = encodeUnixClockPayload(
            date: date,
            timeZone: timeZone,
            ianaIdentifier: ianaIdentifier
        ) else {
            return nil
        }
        return Duml.Frame(
            sender: DJIClockSyncWire.senderApp,
            receiver: DJIClockSyncWire.receiverSystemRTC,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: DJIClockSyncWire.cmdSetSystem,
            cmdId: DJIClockSyncWire.cmdIdSetUnixClock,
            payload: payload
        )
    }

    // MARK: 0x00/0x4A Encoding (Pocket 3)

    /// Encodes the 9-byte Pocket 3 `0x00/0x4A` payload using an explicit Gregorian calendar
    /// (immune to non-Gregorian host locales such as `th-TH-u-ca-buddhist`):
    /// `[year: u16-LE][month: u8][day: u8][hour: u8][minute: u8][second: u8][utcOffsetMinutes: i16-LE]`.
    public static func encodePocket3DateTimePayload(
        date: Date,
        timeZone: TimeZone
    ) -> [UInt8]? {
        guard date.timeIntervalSince1970.isFinite else { return nil }
        guard let offsetI16 = utcOffsetMinutesInt16(for: date, in: timeZone) else { return nil }

        let gregorian = gregorianCalendar(in: timeZone)
        let comps = gregorian.dateComponents(
            [.era, .year, .month, .day, .hour, .minute, .second],
            from: date
        )
        guard comps.era == 1,
              let year = comps.year, (1970...9999).contains(year),
              let month = comps.month, (1...12).contains(month),
              let day = comps.day, (1...31).contains(day),
              let hour = comps.hour, (0...23).contains(hour),
              let minute = comps.minute, (0...59).contains(minute),
              let second = comps.second, (0...59).contains(second)
        else {
            return nil
        }

        var payload: [UInt8] = []
        payload.reserveCapacity(DJIClockSyncWire.pocket3DateTimePayloadLength)
        appendUInt16LE(UInt16(year), to: &payload)
        payload.append(UInt8(month))
        payload.append(UInt8(day))
        payload.append(UInt8(hour))
        payload.append(UInt8(minute))
        payload.append(UInt8(second))
        appendInt16LE(offsetI16, to: &payload)
        return payload
    }

    /// Encodes a single Pocket 3 `0x00/0x4A` frame for either receiver `0x04` (gimbal) or `0x28`
    /// (system/RTC). Refuses any other receiver address.
    public static func encodePocket3DateTimeFrame(
        receiver: UInt8,
        date: Date,
        timeZone: TimeZone,
        seq: UInt16 = 0
    ) -> Duml.Frame? {
        guard receiver == DJIClockSyncWire.receiverGimbal
            || receiver == DJIClockSyncWire.receiverSystemRTC
        else {
            return nil
        }
        guard let payload = encodePocket3DateTimePayload(date: date, timeZone: timeZone) else {
            return nil
        }
        return Duml.Frame(
            sender: DJIClockSyncWire.senderApp,
            receiver: receiver,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: DJIClockSyncWire.cmdSetSystem,
            cmdId: DJIClockSyncWire.cmdIdSetDateTimeClock,
            payload: payload
        )
    }

    /// Encodes the ordered two-frame Pocket 3 `0x00/0x4A` sequence: receiver `0x04` (gimbal) FIRST,
    /// then receiver `0x28` (system/RTC).
    public static func encodePocket3DateTimeFrames(
        date: Date,
        timeZone: TimeZone,
        firstSeq: UInt16 = 0,
        secondSeq: UInt16 = 1
    ) -> [Duml.Frame]? {
        guard let gimbalFrame = encodePocket3DateTimeFrame(
            receiver: DJIClockSyncWire.receiverGimbal,
            date: date,
            timeZone: timeZone,
            seq: firstSeq
        ),
            let systemFrame = encodePocket3DateTimeFrame(
                receiver: DJIClockSyncWire.receiverSystemRTC,
                date: date,
                timeZone: timeZone,
                seq: secondSeq
            )
        else {
            return nil
        }
        return [gimbalFrame, systemFrame]
    }

    /// Encodes the ordered DUML wall-clock write frame(s) for `protocolKind`.
    public static func encodeClockSyncFrames(
        for protocolKind: DJIClockSyncProtocol,
        date: Date,
        timeZone: TimeZone,
        ianaIdentifier: String? = nil,
        firstSeq: UInt16 = 0,
        secondSeq: UInt16 = 1
    ) -> [Duml.Frame]? {
        switch protocolKind {
        case .unixTimeZone6A:
            guard let frame = encodeUnixClockFrame(
                date: date,
                timeZone: timeZone,
                ianaIdentifier: ianaIdentifier,
                seq: firstSeq
            ) else {
                return nil
            }
            return [frame]
        case .pocket3DateTime4A:
            return encodePocket3DateTimeFrames(
                date: date,
                timeZone: timeZone,
                firstSeq: firstSeq,
                secondSeq: secondSeq
            )
        }
    }

    // MARK: 0x00/0x4B Readback Encoding

    /// Encodes the empty-payload `0x00/0x4B` wall-clock readback request to receiver `0x28`.
    public static func encodeReadClockFrame(seq: UInt16 = 0) -> Duml.Frame {
        Duml.Frame(
            sender: DJIClockSyncWire.senderApp,
            receiver: DJIClockSyncWire.receiverSystemRTC,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: DJIClockSyncWire.cmdSetSystem,
            cmdId: DJIClockSyncWire.cmdIdGetClock,
            payload: []
        )
    }

    /// Serializes a DUML frame (`0x55` SOF, CRC-8 header, trailing CRC-16).
    public static func encodeWireBytes(_ frame: Duml.Frame) -> [UInt8] {
        Duml.encode(frame)
    }

    // MARK: ACK & Readback Decoding

    /// Verifies a `0x00/0x6A` reply frame from receiver `0x28` addressed to app (`0x02`).
    /// Valid ACK: `sender == 0x28`, `receiver == 0x02`, `flags == 0xC0 || 0x80`, non-empty payload starting with `0x00`.
    public static func decodeSet6AAck(
        _ frame: Duml.Frame,
        expectedSeq: UInt16? = nil
    ) -> DJIClockSyncAckResult {
        guard frame.sender == DJIClockSyncWire.receiverSystemRTC,
              frame.receiver == DJIClockSyncWire.senderApp,
              Duml.isCommandReply(frame.flags),
              frame.cmdSet == DJIClockSyncWire.cmdSetSystem,
              frame.cmdId == DJIClockSyncWire.cmdIdSetUnixClock
        else {
            return .unmatched
        }
        if let expectedSeq, frame.seq != expectedSeq {
            return .unmatched
        }
        return decodeAckStatusPayload(frame.payload, requireSingleByte: false)
    }

    /// Verifies a Pocket 3 `0x00/0x4A` reply frame addressed to app (`0x02`).
    /// Valid ACK: `0x04` answers with `flags == 0x80` and payload `[0x00]`;
    /// `0x28` answers with `flags == 0xC0` and payload `[0x00]`.
    public static func decodeSet4AAck(
        _ frame: Duml.Frame,
        expectedReceiver: UInt8,
        expectedSeq: UInt16? = nil
    ) -> DJIClockSyncAckResult {
        let expectedFlags: UInt8
        switch expectedReceiver {
        case DJIClockSyncWire.receiverGimbal:
            expectedFlags = Duml.flagAck80
        case DJIClockSyncWire.receiverSystemRTC:
            expectedFlags = Duml.flagResponse
        default:
            return .unmatched
        }

        guard frame.sender == expectedReceiver,
              frame.receiver == DJIClockSyncWire.senderApp,
              frame.flags == expectedFlags,
              frame.cmdSet == DJIClockSyncWire.cmdSetSystem,
              frame.cmdId == DJIClockSyncWire.cmdIdSetDateTimeClock
        else {
            return .unmatched
        }
        if let expectedSeq, frame.seq != expectedSeq {
            return .unmatched
        }
        return decodeAckStatusPayload(frame.payload, requireSingleByte: true)
    }

    /// Decodes a `0x00/0x4B` wall-clock readback reply frame from receiver `0x28` addressed to app (`0x02`).
    public static func decodeReadClockReply(
        _ frame: Duml.Frame,
        expectedSeq: UInt16? = nil
    ) -> DJIClockReadbackResult {
        guard frame.sender == DJIClockSyncWire.receiverSystemRTC,
              frame.receiver == DJIClockSyncWire.senderApp,
              Duml.isCommandReply(frame.flags),
              frame.cmdSet == DJIClockSyncWire.cmdSetSystem,
              frame.cmdId == DJIClockSyncWire.cmdIdGetClock
        else {
            return .unmatched
        }
        if let expectedSeq, frame.seq != expectedSeq {
            return .unmatched
        }
        return decodeReadClockPayload(frame.payload)
    }

    /// Decodes a 10-byte `0x00/0x4B` wall-clock readback payload:
    /// `[status: 0x00][year: u16-LE][month][day][hour][minute][second][00 00]`.
    public static func decodeReadClockPayload(_ payload: [UInt8]) -> DJIClockReadbackResult {
        guard let status = payload.first else {
            return .malformed("Empty 0x00/0x4B wall-clock reply payload.")
        }
        if status != 0x00 {
            let parsed = CameraReply.parse(payload)
            if case .unsupported = parsed {
                return .unsupportedByFirmware
            }
            return .rejected(code: status, reason: parsed.message)
        }
        guard payload.count == DJIClockSyncWire.readbackReplyPayloadLength else {
            return .malformed("Expected 10-byte 0x00/0x4B reply, received \(payload.count) bytes.")
        }

        let year = Int(UInt16(payload[1]) | (UInt16(payload[2]) << 8))
        let month = Int(payload[3])
        let day = Int(payload[4])
        let hour = Int(payload[5])
        let minute = Int(payload[6])
        let second = Int(payload[7])

        guard (1970...9999).contains(year),
              (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second)
        else {
            return .malformed(
                "Out-of-range wall-clock fields: \(year)-\(month)-\(day) \(hour):\(minute):\(second)."
            )
        }

        let reading = DJICameraWallClockReading(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            trailingByte0: payload[8],
            trailingByte1: payload[9]
        )
        // Verify day-of-month validity in Gregorian calendar (rejects Feb 30, Apr 31, etc.).
        guard reading.date(in: TimeZone(secondsFromGMT: 0)!) != nil else {
            return .malformed("Invalid Gregorian date in 0x00/0x4B reply: \(reading.formattedLocalTimestamp).")
        }
        return .reading(reading)
    }

    // MARK: Private Helpers

    private static func decodeAckStatusPayload(
        _ payload: [UInt8],
        requireSingleByte: Bool
    ) -> DJIClockSyncAckResult {
        guard let status = payload.first else {
            return .malformed("Camera returned an empty wall-clock ACK payload.")
        }
        if requireSingleByte && payload.count != 1 {
            return .malformed("Expected 1-byte wall-clock ACK payload, received \(payload.count) bytes.")
        }
        if status == 0x00 {
            return .accepted
        }
        let parsed = CameraReply.parse(payload)
        if case .unsupported = parsed {
            return .unsupportedByFirmware
        }
        return .rejected(code: status, reason: parsed.message)
    }

    private static func utcOffsetMinutesInt16(for date: Date, in timeZone: TimeZone) -> Int16? {
        let offsetSeconds = timeZone.secondsFromGMT(for: date)
        let offsetMinutes = offsetSeconds / 60
        guard offsetMinutes >= Int(Int16.min), offsetMinutes <= Int(Int16.max) else { return nil }
        return Int16(offsetMinutes)
    }

    private static func appendUInt16LE(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendInt16LE(_ value: Int16, to bytes: inout [UInt8]) {
        appendUInt16LE(UInt16(bitPattern: value), to: &bytes)
    }

    private static func appendUInt64LE(_ value: UInt64, to bytes: inout [UInt8]) {
        for shift in stride(from: 0, through: 56, by: 8) {
            bytes.append(UInt8((value >> shift) & 0xFF))
        }
    }
}

// MARK: - Pre-Roll Wall-Clock Sync Reservation, Endpoint & Service

/// Process-wide `@MainActor` per-camera reservation preventing overlapping wall-clock transactions
/// across concurrent calls or multiple `DJIClockSyncService` instances (e.g. interleaving Pocket 3's
/// `0x04` and `0x28` writes across the 1-second delay).
@MainActor
public enum DJIClockSyncReservationRegistry {
    private static var activeCameraIDs: Set<UUID> = []

    public static func isReserved(_ cameraID: UUID) -> Bool {
        activeCameraIDs.contains(cameraID)
    }

    @discardableResult
    public static func tryReserve(_ cameraID: UUID) -> Bool {
        activeCameraIDs.insert(cameraID).inserted
    }

    public static func release(_ cameraID: UUID) {
        activeCameraIDs.remove(cameraID)
    }
}

/// Narrow camera seam for idle-only DJI pre-roll wall-clock sync (`0x00/0x6A`, `0x00/0x4A`, `0x00/0x4B`).
/// Exposes zero recording-stop or disconnect capabilities.
@MainActor
public protocol DJIClockSyncEndpoint: AnyObject {
    var cameraID: UUID { get }
    var nickname: String { get }
    var resolvedModel: CameraModel { get }
    var modelId: Int? { get }
    var linkStatus: CameraLinkStatus { get }
    var recordingState: RecordingState { get }
    /// Monotonic token bumped on each connection lifecycle change; binds multi-step Pocket 3
    /// writes and readback to one continuous session.
    var connectionGeneration: UInt64 { get }
    var isBusy: Bool { get }

    func sendClockFrame(_ frame: Duml.Frame, timeout: Duration) async throws -> Duml.Frame
}

/// Adapts a live `DJIStationSession` onto `DJIClockSyncEndpoint`, enforcing strict `.stopped`
/// pre-roll safety and delegating frame exchange through `requestMediaPlaybackFrame`.
@MainActor
public final class DJIStationClockSyncEndpoint: DJIClockSyncEndpoint {
    private weak var session: DJIStationSession?
    public let cameraID: UUID
    private let fallbackNickname: String
    private let fallbackModel: CameraModel
    private let fallbackModelId: Int?
    private let extraBusyCheck: (@MainActor () -> Bool)?

    public init(
        session: DJIStationSession,
        extraBusyCheck: (@MainActor () -> Bool)? = nil
    ) {
        self.session = session
        self.cameraID = session.cameraID
        self.fallbackNickname = session.camera.nickname
        self.fallbackModel = session.resolvedModel
        self.fallbackModelId = session.camera.modelId
        self.extraBusyCheck = extraBusyCheck
    }

    public var nickname: String { session?.camera.nickname ?? fallbackNickname }
    public var resolvedModel: CameraModel { session?.resolvedModel ?? fallbackModel }
    public var modelId: Int? { session?.camera.modelId ?? fallbackModelId }
    public var linkStatus: CameraLinkStatus { session?.linkStatus ?? .disconnected }
    public var recordingState: RecordingState { session?.telemetry.recording ?? .unknown }
    public var connectionGeneration: UInt64 { session?.connectionGeneration ?? 0 }

    public var isBusy: Bool {
        guard let session else { return false }
        return session.isCommandInFlight
            || session.isControlCommandInFlight
            || session.isTestingCapabilities
            || session.isZoomCommandInFlight
            || session.isInPlaybackMode
            || session.isPlaybackExitUncertain
            || (extraBusyCheck?() == true)
    }

    public func sendClockFrame(_ frame: Duml.Frame, timeout: Duration) async throws -> Duml.Frame {
        try Task.checkCancellation()
        guard let session,
              session.linkStatus.isConnected,
              session.telemetry.recording.isConfirmedStopped,
              !isBusy
        else {
            throw MediaServiceError.unavailable
        }
        return try await session.requestMediaPlaybackFrame(frame, timeout: timeout)
    }
}

/// Per-camera outcome of pre-roll DJI wall-clock synchronization (file timestamps, never SMPTE TC jam).
public struct DJIClockSyncCameraResult: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        /// Wall-clock write acknowledged and `0x00/0x4B` readback agreed within tolerance.
        case syncedVerified(
            protocolKind: DJIClockSyncProtocol,
            readback: DJICameraWallClockReading,
            offsetSeconds: Double
        )
        /// Wall-clock write acknowledged, but `0x00/0x4B` readback contradicted host time beyond tolerance.
        case readbackMismatch(
            protocolKind: DJIClockSyncProtocol,
            readback: DJICameraWallClockReading,
            offsetSeconds: Double?
        )
        /// Wall-clock write acknowledged; `0x00/0x4B` readback was skipped or not answered.
        case syncedUnverifiedReadback(
            protocolKind: DJIClockSyncProtocol,
            note: String
        )
        /// Pocket 3 step 1 (`0x04`) succeeded, but step 2 (`0x28`) did not complete.
        case partial(protocolKind: DJIClockSyncProtocol, reason: String)
        case unsupported(String)
        case skippedRecording
        case skippedRecordingStateUnknown
        case skippedDisconnected
        case skippedBusy
        case cancelled
        case failed(String)

        public var isSynced: Bool {
            switch self {
            case .syncedVerified, .syncedUnverifiedReadback: true
            case .readbackMismatch, .partial, .unsupported, .skippedRecording,
                 .skippedRecordingStateUnknown, .skippedDisconnected, .skippedBusy,
                 .cancelled, .failed: false
            }
        }
    }

    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let status: Status
    public let syncedAtUTC: Date

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        status: Status,
        syncedAtUTC: Date
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.status = status
        self.syncedAtUTC = syncedAtUTC
    }
}

/// Aggregated result of pre-roll wall-clock synchronization across one or more DJI cameras.
public struct DJIClockSyncBatchSummary: Equatable, Hashable, Sendable {
    public let syncedAtUTC: Date
    public let results: [DJIClockSyncCameraResult]

    public init(syncedAtUTC: Date, results: [DJIClockSyncCameraResult]) {
        self.syncedAtUTC = syncedAtUTC
        self.results = results
    }

    public var syncedCount: Int {
        results.filter(\.status.isSynced).count
    }

    /// Operator-facing summary explicitly distinguishing wall-clock alignment from SMPTE timecode jam.
    public var summaryText: String {
        guard !results.isEmpty else {
            return "Wall-clock sync (file timestamps — not SMPTE timecode jam): no cameras selected."
        }
        return "Wall-clock sync (file timestamps — not SMPTE timecode jam): \(syncedCount)/\(results.count) synced."
    }
}

/// Pre-roll coordinator for DJI dual-protocol wall-clock sync (`0x00/0x6A` + Pocket 3 `0x00/0x4A`)
/// and optional `0x00/0x4B` readback verification.
///
/// Hard safety guarantees:
/// - Strictly gated to confirmed `.stopped` state on EVERY transmitted frame (including Pocket 3's
///   second `0x00/0x4A` write after the inter-command delay and optional `0x00/0x4B` readback).
/// - Binds multi-step Pocket 3 writes and readback to one `connectionGeneration`.
/// - Reserves each camera across the full transaction so concurrent syncs never interleave frames.
/// - Checks task cancellation before every transmission and stops batch sync immediately on cancel.
/// - Unknown recording state stays `.unknown` and is refused without transmitting wire bytes.
/// - Never claims SMPTE timecode jam and never modifies `TimecodeJamService`.
@MainActor
public final class DJIClockSyncService {
    private let dateNow: @Sendable () -> Date
    private let timeZoneNow: @Sendable () -> TimeZone
    private let sleep: @Sendable (Duration) async throws -> Void
    private let replyTimeout: Duration
    private let pocket3InterCommandDelay: Duration
    private let maxVerifiedReadbackOffsetSeconds: TimeInterval

    /// Named `@Sendable` provider avoiding closure-literal defaults across module boundaries.
    nonisolated public static func currentSystemTimeZone() -> TimeZone {
        TimeZone.current
    }

    public init(
        dateNow: @escaping @Sendable () -> Date = Date.init,
        timeZoneNow: @escaping @Sendable () -> TimeZone = DJIClockSyncService.currentSystemTimeZone,
        // Named function avoids Swift 6.2 cross-module async closure-literal default bug (swiftlang/swift#92017).
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        replyTimeout: Duration = .seconds(2),
        pocket3InterCommandDelay: Duration = DJIClockSyncWire.defaultPocket3InterCommandDelay,
        maxVerifiedReadbackOffsetSeconds: TimeInterval = DJIClockSyncWire.defaultMaxVerifiedReadbackOffsetSeconds
    ) {
        self.dateNow = dateNow
        self.timeZoneNow = timeZoneNow
        self.sleep = sleep
        self.replyTimeout = replyTimeout
        self.pocket3InterCommandDelay = pocket3InterCommandDelay
        self.maxVerifiedReadbackOffsetSeconds = max(0, maxVerifiedReadbackOffsetSeconds.isFinite ? maxVerifiedReadbackOffsetSeconds : 0)
    }

    /// Synchronizes one DJI camera's wall clock while confirmed `.stopped` and idle.
    public func syncClock(
        on endpoint: any DJIClockSyncEndpoint,
        verifyReadback: Bool = true
    ) async -> DJIClockSyncCameraResult {
        func result(_ status: DJIClockSyncCameraResult.Status) -> DJIClockSyncCameraResult {
            DJIClockSyncCameraResult(
                cameraID: endpoint.cameraID,
                nickname: endpoint.nickname,
                modelName: endpoint.resolvedModel.name,
                status: status,
                syncedAtUTC: dateNow()
            )
        }

        guard !Task.isCancelled else {
            return result(.cancelled)
        }

        guard let protocolKind = DJIClockSyncCodec.syncProtocol(
            for: endpoint.resolvedModel,
            modelId: endpoint.modelId
        ) else {
            return result(.unsupported("\(endpoint.resolvedModel.name) has no verified DJI wall-clock sync protocol."))
        }

        if let gateFailure = checkIdleGate(endpoint) {
            return result(gateFailure)
        }

        guard DJIClockSyncReservationRegistry.tryReserve(endpoint.cameraID) else {
            return result(.skippedBusy)
        }
        defer { DJIClockSyncReservationRegistry.release(endpoint.cameraID) }

        let initialConnectionGeneration = endpoint.connectionGeneration
        let tz = timeZoneNow()

        switch protocolKind {
        case .unixTimeZone6A:
            guard !Task.isCancelled else { return result(.cancelled) }
            guard let frame = DJIClockSyncCodec.encodeUnixClockFrame(
                date: dateNow(),
                timeZone: tz,
                seq: 0
            ) else {
                return result(.failed("Unable to encode 0x00/0x6A wall-clock payload for timezone \(tz.identifier)."))
            }
            let ack: DJIClockSyncAckResult
            do {
                ack = try await sendAndClassify6A(frame, on: endpoint)
            } catch is CancellationError {
                return result(.cancelled)
            } catch {
                return result(.failed("0x00/0x6A wall-clock send failed: \(error.localizedDescription)"))
            }
            switch ack {
            case .accepted:
                break
            case .unsupportedByFirmware:
                return result(.unsupported("\(endpoint.nickname) firmware rejected 0x00/0x6A wall-clock sync (0xE0)."))
            case .rejected(_, let reason):
                return result(.failed("Camera refused 0x00/0x6A wall-clock sync (\(reason))."))
            case .malformed(let reason):
                return result(.failed("Malformed 0x00/0x6A wall-clock ACK: \(reason)"))
            case .unmatched:
                return result(.failed("Unmatched or missing 0x00/0x6A wall-clock ACK."))
            }

        case .pocket3DateTime4A:
            guard !Task.isCancelled else { return result(.cancelled) }
            // Step 1: gimbal receiver 0x04 first (ACK flags 0x80, payload [0x00]).
            guard let gimbalFrame = DJIClockSyncCodec.encodePocket3DateTimeFrame(
                receiver: DJIClockSyncWire.receiverGimbal,
                date: dateNow(),
                timeZone: tz,
                seq: 0
            ) else {
                return result(.failed("Unable to encode Pocket 3 0x00/0x4A gimbal wall-clock payload."))
            }
            let step1Ack: DJIClockSyncAckResult
            do {
                step1Ack = try await sendAndClassify4A(
                    gimbalFrame,
                    expectedReceiver: DJIClockSyncWire.receiverGimbal,
                    on: endpoint
                )
            } catch is CancellationError {
                return result(.cancelled)
            } catch {
                return result(.failed("Pocket 3 gimbal 0x04 wall-clock send failed: \(error.localizedDescription)"))
            }
            switch step1Ack {
            case .accepted:
                break
            case .unsupportedByFirmware:
                return result(.unsupported("\(endpoint.nickname) firmware rejected 0x00/0x4A on gimbal 0x04 (0xE0)."))
            case .rejected(_, let reason):
                return result(.failed("Gimbal 0x04 refused 0x00/0x4A wall-clock sync (\(reason))."))
            case .malformed(let reason):
                return result(.failed("Malformed 0x00/0x4A gimbal ACK: \(reason)"))
            case .unmatched:
                return result(.failed("Unmatched or missing 0x00/0x4A ACK from gimbal 0x04."))
            }

            if pocket3InterCommandDelay > .zero {
                do {
                    try await sleep(pocket3InterCommandDelay)
                } catch {
                    return result(.partial(
                        protocolKind: .pocket3DateTime4A,
                        reason: "Cancelled before Pocket 3 system/RTC 0x28 wall-clock write."
                    ))
                }
            }

            guard !Task.isCancelled else {
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Cancelled before Pocket 3 system/RTC 0x28 wall-clock write."
                ))
            }

            // Connection-generation binding: never write step 2 (0x28) on a replacement connection.
            guard endpoint.connectionGeneration == initialConnectionGeneration else {
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Connection changed before Pocket 3 system/RTC 0x28 wall-clock write."
                ))
            }

            // TOCTOU re-gate before step 2: abort immediately if recording started or state became unknown.
            if let secondGateFailure = checkIdleGate(endpoint) {
                let reason = describeInterruptedGate(secondGateFailure)
                return result(.partial(protocolKind: .pocket3DateTime4A, reason: reason))
            }

            // Step 2: fresh timestamp to system/RTC receiver 0x28 (ACK flags 0xC0, payload [0x00]).
            let step2TZ = timeZoneNow()
            guard let systemFrame = DJIClockSyncCodec.encodePocket3DateTimeFrame(
                receiver: DJIClockSyncWire.receiverSystemRTC,
                date: dateNow(),
                timeZone: step2TZ,
                seq: 1
            ) else {
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Unable to encode Pocket 3 0x00/0x4A system/RTC payload."
                ))
            }
            let step2Ack: DJIClockSyncAckResult
            do {
                step2Ack = try await sendAndClassify4A(
                    systemFrame,
                    expectedReceiver: DJIClockSyncWire.receiverSystemRTC,
                    on: endpoint
                )
            } catch is CancellationError {
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Cancelled during Pocket 3 system/RTC 0x28 wall-clock write."
                ))
            } catch {
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "System/RTC 0x28 send failed: \(error.localizedDescription)"
                ))
            }
            switch step2Ack {
            case .accepted:
                break
            case .unsupportedByFirmware:
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "System/RTC 0x28 rejected 0x00/0x4A (0xE0) after gimbal 0x04 succeeded."
                ))
            case .rejected(_, let reason):
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "System/RTC 0x28 refused 0x00/0x4A (\(reason)) after gimbal 0x04 succeeded."
                ))
            case .malformed(let reason):
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Malformed 0x00/0x4A ACK from system/RTC 0x28: \(reason)"
                ))
            case .unmatched:
                return result(.partial(
                    protocolKind: .pocket3DateTime4A,
                    reason: "Unmatched or missing 0x00/0x4A ACK from system/RTC 0x28 after gimbal 0x04 succeeded."
                ))
            }
        }

        guard verifyReadback else {
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged (readback verification skipped)."
            ))
        }

        guard !Task.isCancelled else {
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; readback cancelled."
            ))
        }

        guard endpoint.connectionGeneration == initialConnectionGeneration else {
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; readback skipped (connection changed)."
            ))
        }

        // Re-check idle gate before transmitting readback query.
        if let readbackGateFailure = checkIdleGate(endpoint) {
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; readback skipped (\(describeInterruptedGate(readbackGateFailure)))."
            ))
        }

        let readbackResult: DJIClockReadbackResult
        do {
            readbackResult = try await sendAndDecodeReadClock(on: endpoint)
        } catch is CancellationError {
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; readback cancelled."
            ))
        } catch {
            readbackResult = .unmatched
        }

        switch readbackResult {
        case .reading(let reading):
            let sampleDate = dateNow()
            let sampleTZ = timeZoneNow()
            if let offset = reading.offsetSeconds(relativeTo: sampleDate, in: sampleTZ),
               offset.isFinite,
               abs(offset) <= maxVerifiedReadbackOffsetSeconds
            {
                return result(.syncedVerified(
                    protocolKind: protocolKind,
                    readback: reading,
                    offsetSeconds: offset
                ))
            }
            let measuredOffset = reading.offsetSeconds(relativeTo: sampleDate, in: sampleTZ)
            return result(.readbackMismatch(
                protocolKind: protocolKind,
                readback: reading,
                offsetSeconds: measuredOffset
            ))
        case .unsupportedByFirmware:
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; 0x00/0x4B readback is not supported by camera firmware."
            ))
        case .rejected(_, let reason):
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; 0x00/0x4B readback refused (\(reason))."
            ))
        case .malformed(let reason):
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; 0x00/0x4B readback malformed (\(reason))."
            ))
        case .unmatched:
            return result(.syncedUnverifiedReadback(
                protocolKind: protocolKind,
                note: "Wall-clock write acknowledged; 0x00/0x4B readback did not answer."
            ))
        }
    }

    /// Reads the camera's current wall clock via `0x00/0x4B` while strictly confirmed `.stopped`.
    public func readClock(on endpoint: any DJIClockSyncEndpoint) async -> DJIClockReadbackResult {
        guard !Task.isCancelled, checkIdleGate(endpoint) == nil else {
            return .unmatched
        }
        guard DJIClockSyncReservationRegistry.tryReserve(endpoint.cameraID) else {
            return .unmatched
        }
        defer { DJIClockSyncReservationRegistry.release(endpoint.cameraID) }
        do {
            return try await sendAndDecodeReadClock(on: endpoint)
        } catch {
            return .unmatched
        }
    }

    /// Synchronizes wall clocks serially across all provided DJI endpoints (idle cameras only).
    /// Stops immediately on task cancellation without transmitting to subsequent cameras.
    public func syncAll(
        endpoints: [any DJIClockSyncEndpoint],
        verifyReadback: Bool = true
    ) async -> DJIClockSyncBatchSummary {
        var results: [DJIClockSyncCameraResult] = []
        results.reserveCapacity(endpoints.count)
        for endpoint in endpoints {
            if Task.isCancelled {
                break
            }
            let cameraResult = await syncClock(on: endpoint, verifyReadback: verifyReadback)
            results.append(cameraResult)
            if Task.isCancelled || cameraResult.status == .cancelled {
                break
            }
        }
        return DJIClockSyncBatchSummary(syncedAtUTC: dateNow(), results: results)
    }

    // MARK: Private Helpers

    private func checkIdleGate(_ endpoint: any DJIClockSyncEndpoint) -> DJIClockSyncCameraResult.Status? {
        guard endpoint.linkStatus.isConnected else {
            return .skippedDisconnected
        }
        switch endpoint.recordingState {
        case .stopped:
            break
        case .recording:
            return .skippedRecording
        case .unknown:
            return .skippedRecordingStateUnknown
        }
        if endpoint.isBusy {
            return .skippedBusy
        }
        return nil
    }

    private func describeInterruptedGate(_ status: DJIClockSyncCameraResult.Status) -> String {
        switch status {
        case .skippedRecording:
            "camera started recording"
        case .skippedRecordingStateUnknown:
            "recording state became unknown"
        case .skippedDisconnected:
            "camera disconnected"
        case .skippedBusy:
            "camera became busy"
        default:
            "camera state changed"
        }
    }

    private func sendAndClassify6A(
        _ frame: Duml.Frame,
        on endpoint: any DJIClockSyncEndpoint
    ) async throws -> DJIClockSyncAckResult {
        try Task.checkCancellation()
        do {
            let reply = try await endpoint.sendClockFrame(frame, timeout: replyTimeout)
            // Transport layers (such as DJIDatalinkHandle) assign wire sequence numbers on send
            // and match replies by sequence before returning `reply`, so validate sender/receiver/flags/opcode/payload.
            return DJIClockSyncCodec.decodeSet6AAck(reply, expectedSeq: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return .unmatched
        }
    }

    private func sendAndClassify4A(
        _ frame: Duml.Frame,
        expectedReceiver: UInt8,
        on endpoint: any DJIClockSyncEndpoint
    ) async throws -> DJIClockSyncAckResult {
        try Task.checkCancellation()
        do {
            let reply = try await endpoint.sendClockFrame(frame, timeout: replyTimeout)
            return DJIClockSyncCodec.decodeSet4AAck(
                reply,
                expectedReceiver: expectedReceiver,
                expectedSeq: nil
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return .unmatched
        }
    }

    private func sendAndDecodeReadClock(
        on endpoint: any DJIClockSyncEndpoint
    ) async throws -> DJIClockReadbackResult {
        try Task.checkCancellation()
        let request = DJIClockSyncCodec.encodeReadClockFrame(seq: 0)
        do {
            let reply = try await endpoint.sendClockFrame(request, timeout: replyTimeout)
            return DJIClockSyncCodec.decodeReadClockReply(reply, expectedSeq: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return .unmatched
        }
    }
}
