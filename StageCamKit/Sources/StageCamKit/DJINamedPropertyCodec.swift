import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Parsed DJI `0x00/0x99` `camcap_*` capability list strictly sliced to its declared logical count.
///
/// DJI firmware frequently reuses fixed backing buffers when switching shooting modes, leaving
/// stale bytes after `<count>` inside `innerLen` (for example `camcap_iso_auto_max`
/// `01 07 00 05 04 05 06 07 08 09` declares 5 entries `[04, 05, 06, 07, 08]` followed by stale
/// trailing `09`). Consumers MUST read only `entries` and discard `staleTrailingBytes`.
public struct DJICapabilityList: Equatable, Hashable, Sendable {
    public let declaredCount: Int
    /// Exactly `declaredCount` entries, each `entrySize` bytes wide.
    public let entries: [[UInt8]]
    /// Stale bytes present inside `innerLen` past the declared logical count (always discarded).
    public let staleTrailingBytes: [UInt8]

    public init(declaredCount: Int, entries: [[UInt8]], staleTrailingBytes: [UInt8]) {
        self.declaredCount = declaredCount
        self.entries = entries
        self.staleTrailingBytes = staleTrailingBytes
    }
}

/// Decoded `camcap_iso_auto_max` capability list supporting both `0x01` (Action 6 / list-only)
/// and `0x02` (Pocket 4 Pro / list + `base:u16-LE`) wire envelopes, strictly honoring `<count>`.
public struct DJIIsoAutoMaxCapability: Equatable, Hashable, Sendable {
    public let envelopeVersion: UInt8
    public let declaredCount: Int
    public let limits: [IsoLimit]
    /// Auto ISO floor reported in `0x02` envelopes (e.g. `100` or `400`); `nil` in `0x01` envelopes.
    public let baseISO: Int?
    /// Any stale trailing bytes found inside `innerLen` past the logical record boundary.
    public let staleTrailingBytes: [UInt8]

    public init(
        envelopeVersion: UInt8,
        declaredCount: Int,
        limits: [IsoLimit],
        baseISO: Int?,
        staleTrailingBytes: [UInt8]
    ) {
        self.envelopeVersion = envelopeVersion
        self.declaredCount = declaredCount
        self.limits = limits
        self.baseISO = baseISO
        self.staleTrailingBytes = staleTrailingBytes
    }
}

/// Decoded `camcap_aperture` capability list (`01 <innerLen:u16-LE> <count:u16-LE> <entries...>`),
/// strictly honoring the 16-bit little-endian logical count.
public struct DJIApertureCapability: Equatable, Hashable, Sendable {
    public let declaredCount: Int
    /// Aperture stops in hundredths of an f-number (e.g. `200` = f/2.0, `400` = f/4.0).
    public let fNumberHundredths: [Int]
    public let staleTrailingBytes: [UInt8]

    public init(declaredCount: Int, fNumberHundredths: [Int], staleTrailingBytes: [UInt8]) {
        self.declaredCount = declaredCount
        self.fNumberHundredths = fNumberHundredths
        self.staleTrailingBytes = staleTrailingBytes
    }
}

/// Parsed inbound DJI `0x00/0x99` camera→app named-property push (`02 06` payload envelope).
public struct DJINamedPropertyPush: Equatable, Hashable, Sendable {
    public let name: String
    public let value: [UInt8]
    public let sender: UInt8
    public let seq: UInt16
    public let flags: UInt8
    /// `true` when the camera sent a request-style push (`flags == 0x40`) requiring a `0xC0` `[0x00]` ACK.
    public let requiresAck: Bool

    public init(
        name: String,
        value: [UInt8],
        sender: UInt8,
        seq: UInt16,
        flags: UInt8,
        requiresAck: Bool
    ) {
        self.name = name
        self.value = value
        self.sender = sender
        self.seq = seq
        self.flags = flags
        self.requiresAck = requiresAck
    }
}

/// Wire codec for DJI `0x00/0x99` named-property pushes, logical-count `camcap_*` capability
/// parsing, and request-style (`flags == 0x40`) push ACK framing.
public enum DJINamedPropertyCodec {
    /// Width of the `<count>` field immediately after `01 <innerLen:u16-LE>`.
    public enum CountWidth: Equatable, Hashable, Sendable {
        /// Standard `camcap_*` lists (`u8` count).
        case uint8
        /// `camcap_aperture` (`u16-LE` count).
        case uint16LE

        var byteWidth: Int {
            switch self {
            case .uint8: 1
            case .uint16LE: 2
            }
        }
    }

    public static let cmdSet: UInt8 = 0x00
    public static let cmdId: UInt8 = 0x99
    public static let pushAckPayload: [UInt8] = [0x00]

    // MARK: - 0x00/0x99 push parsing & flags 0x40 ACK

    /// Parses an inbound camera→app `0x00/0x99` named-property push (`02 06` payload).
    /// Rejects app-originated frames (`sender == 0x02`), frames not addressed to the app
    /// (`receiver != 0x02`), command replies or non-push flags (only `0x00` notify and `0x40`
    /// request-style push are accepted), and payloads whose declared envelope length (`@11..@12`)
    /// does not cover the parsed name and value inside `frame.payload`.
    public static func parsePush(frame: Duml.Frame) -> DJINamedPropertyPush? {
        guard frame.cmdSet == cmdSet,
              frame.cmdId == cmdId,
              frame.sender != Duml.senderApp,
              frame.receiver == Duml.senderApp,
              frame.flags == Duml.flagNotify || frame.flags == Duml.flagRequest,
              let parsed = SubscribePush.parse(frame.payload),
              hasValidPushEnvelopeLength(frame.payload, nameByteCount: parsed.name.utf8.count, valueByteCount: parsed.value.count)
        else { return nil }

        return DJINamedPropertyPush(
            name: parsed.name,
            value: parsed.value,
            sender: frame.sender,
            seq: frame.seq,
            flags: frame.flags,
            requiresAck: frame.flags == Duml.flagRequest
        )
    }

    private static func hasValidPushEnvelopeLength(
        _ payload: [UInt8],
        nameByteCount: Int,
        valueByteCount: Int
    ) -> Bool {
        guard payload.count >= 24 else { return false }
        let declaredInnerLen = Int(payload[11]) | (Int(payload[12]) << 8)
        let minimumInnerLen = 2 + nameByteCount + 6 + 2 + valueByteCount
        return declaredInnerLen >= minimumInnerLen && 13 + declaredInnerLen <= payload.count
    }

    /// Returns `true` when `frame` is a request-style camera→app `0x00/0x99` push (`flags == 0x40`)
    /// that must be acknowledged with `makePushAck(for:)`.
    public static func requiresPushAck(_ frame: Duml.Frame) -> Bool {
        parsePush(frame: frame)?.requiresAck == true
    }

    /// Builds the exact DUML ACK reply frame for a request-style `0x00/0x99` push (`flags == 0x40`):
    /// `sender: 0x02`, `receiver: frame.sender`, `seq: frame.seq`, `flags: 0xC0`,
    /// `cmdSet: 0x00`, `cmdId: 0x99`, `payload: [0x00]`.
    ///
    /// Returns `nil` for fire-and-forget notifies (`flags == 0x00`), replies (`flags == 0xC0`),
    /// app-originated subscribe requests, or malformed payloads.
    public static func makePushAck(for frame: Duml.Frame) -> Duml.Frame? {
        guard requiresPushAck(frame) else { return nil }
        return Duml.Frame(
            sender: Duml.senderApp,
            receiver: frame.sender,
            seq: frame.seq,
            flags: Duml.flagResponse,
            cmdSet: cmdSet,
            cmdId: cmdId,
            payload: pushAckPayload
        )
    }

    // MARK: - Logical-count camcap_* capability parsers

    /// Parses a `camcap_*` capability blob of the form:
    /// `01 <innerLen:u16-LE> <count:u8|u16-LE> <entries...> [staleTrailingBytes...]`.
    ///
    /// Strictly slices to the declared logical `<count>`, discarding any stale trailing bytes
    /// within `innerLen` (as well as any trailing padding beyond `3 + innerLen`).
    public static func parseCapabilityList(
        _ value: [UInt8],
        countWidth: CountWidth = .uint8,
        entrySize: Int = 1
    ) -> DJICapabilityList? {
        guard entrySize >= 1,
              value.count >= 3,
              value[0] == 0x01
        else { return nil }

        let innerLen = Int(value[1]) | (Int(value[2]) << 8)
        let headerWidth = countWidth.byteWidth
        guard innerLen >= headerWidth, 3 + innerLen <= value.count else { return nil }

        let bodyStart = 3
        let bodyEnd = 3 + innerLen
        let count: Int
        switch countWidth {
        case .uint8:
            count = Int(value[bodyStart])
        case .uint16LE:
            count = Int(value[bodyStart]) | (Int(value[bodyStart + 1]) << 8)
        }

        let (entriesByteCount, overflow) = count.multipliedReportingOverflow(by: entrySize)
        guard !overflow else { return nil }
        let entriesStart = bodyStart + headerWidth
        let (entriesEnd, endOverflow) = entriesStart.addingReportingOverflow(entriesByteCount)
        guard !endOverflow, entriesEnd <= bodyEnd else { return nil }

        var entries: [[UInt8]] = []
        entries.reserveCapacity(count)
        var cursor = entriesStart
        for _ in 0..<count {
            entries.append(Array(value[cursor..<(cursor + entrySize)]))
            cursor += entrySize
        }

        let staleTrailing = entriesEnd < bodyEnd ? Array(value[entriesEnd..<bodyEnd]) : []
        return DJICapabilityList(
            declaredCount: count,
            entries: entries,
            staleTrailingBytes: staleTrailing
        )
    }

    /// Convenience helper for single-byte `camcap_*` lists (`01 <innerLen:u16-LE> <count:u8> <u8...>`).
    public static func parseUInt8CapabilityList(_ value: [UInt8]) -> [UInt8]? {
        guard let list = parseCapabilityList(value, countWidth: .uint8, entrySize: 1) else {
            return nil
        }
        return list.entries.map { $0[0] }
    }

    /// Parses `camcap_iso_auto_max` across both `0x01` (Action 6) and `0x02` (Pocket 4 Pro)
    /// envelopes, strictly slicing to `<count>` so stale trailing bytes (such as `09` in
    /// `01 07 00 05 04 05 06 07 08 09`) never leak into offered Auto ISO ceilings.
    public static func parseIsoAutoMax(_ value: [UInt8]) -> DJIIsoAutoMaxCapability? {
        guard let version = value.first else { return nil }
        switch version {
        case 0x01:
            guard let list = parseCapabilityList(value, countWidth: .uint8, entrySize: 1) else {
                return nil
            }
            let limits = list.entries.compactMap { IsoLimit(rawValue: $0[0]) }
            guard limits.count == list.declaredCount else { return nil }
            return DJIIsoAutoMaxCapability(
                envelopeVersion: 0x01,
                declaredCount: list.declaredCount,
                limits: limits,
                baseISO: nil,
                staleTrailingBytes: list.staleTrailingBytes
            )

        case 0x02:
            guard value.count >= 6 else { return nil }
            let innerLen = Int(value[1]) | (Int(value[2]) << 8)
            guard innerLen >= 3, 3 + innerLen <= value.count else { return nil }
            let bodyStart = 3
            let bodyEnd = 3 + innerLen
            let count = Int(value[bodyStart])
            guard count >= 1 else { return nil }
            let entriesStart = bodyStart + 1
            let baseAt = entriesStart + count
            let recordEnd = baseAt + 2
            guard recordEnd <= bodyEnd else { return nil }

            let rawEntries = value[entriesStart..<baseAt]
            let limits = rawEntries.compactMap { IsoLimit(rawValue: $0) }
            guard limits.count == count else { return nil }

            let baseISO = Int(UInt16(value[baseAt]) | (UInt16(value[baseAt + 1]) << 8))
            let staleTrailing = recordEnd < bodyEnd ? Array(value[recordEnd..<bodyEnd]) : []
            return DJIIsoAutoMaxCapability(
                envelopeVersion: 0x02,
                declaredCount: count,
                limits: limits,
                baseISO: baseISO,
                staleTrailingBytes: staleTrailing
            )

        default:
            return nil
        }
    }

    /// Parses `camcap_aperture` (`01 <innerLen:u16-LE> <count:u16-LE> <count × u16-LE hundredths>`),
    /// strictly honoring the 16-bit logical count and discarding any stale trailing bytes.
    public static func parseApertureCapability(_ value: [UInt8]) -> DJIApertureCapability? {
        guard let list = parseCapabilityList(value, countWidth: .uint16LE, entrySize: 2) else {
            return nil
        }
        var stops: [Int] = []
        stops.reserveCapacity(list.declaredCount)
        for entry in list.entries {
            let hundredths = Int(UInt16(entry[0]) | (UInt16(entry[1]) << 8))
            guard (100...2_200).contains(hundredths) else { return nil }
            stops.append(hundredths)
        }
        return DJIApertureCapability(
            declaredCount: list.declaredCount,
            fNumberHundredths: stops,
            staleTrailingBytes: list.staleTrailingBytes
        )
    }

    /// Parses `camcap_aperture_ctrl_strategy` (`01 <innerLen:u16-LE> <count:u8> <count × u8>`),
    /// strictly slicing to `<count>` so stale trailing bytes (such as Manual's trailing `03 04`)
    /// are discarded.
    public static func parseApertureStrategies(_ value: [UInt8]) -> [ApertureStrategy]? {
        guard let list = parseCapabilityList(value, countWidth: .uint8, entrySize: 1) else {
            return nil
        }
        return list.entries.compactMap { ApertureStrategy(rawValue: $0[0]) }
    }
}
