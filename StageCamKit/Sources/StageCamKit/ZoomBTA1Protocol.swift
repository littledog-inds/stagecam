import Foundation

/// Zoom recorder lines fitted with a BTA-1 Bluetooth adapter.
///
/// Note: Legacy Zoom H4n / H4n Pro recorders lack a BTA-1 slot; the BTA-1-equipped H4-family
/// recorder is the Zoom H4essential.
public enum ZoomRecorderModel: String, CaseIterable, Codable, Hashable, Sendable {
    case h4Essential
    case q8n4K
    case unknown

    public var displayName: String {
        switch self {
        case .h4Essential: "Zoom H4essential"
        case .q8n4K: "Zoom Q8n-4K"
        case .unknown: "Zoom BTA-1 Recorder"
        }
    }

    /// Resolves a recorder model from advertised BLE or saved model names for profile lookup and
    /// display only. Capability eligibility is always gated by real hardware verification, never
    /// by model name.
    public static func resolve(advertisedName: String?, modelName: String? = nil) -> ZoomRecorderModel {
        let combined = [advertisedName, modelName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .joined(separator: " ")
        if combined.contains("q8n") {
            return .q8n4K
        }
        // Legacy Zoom H4n / H4n Pro recorders lack a BTA-1 port; never classify them as H4essential.
        if combined.contains("h4n") {
            return .unknown
        }
        if combined.contains("h4essential") || combined.contains("h4e") || combined.contains("zoom h4") {
            return .h4Essential
        }
        return .unknown
    }
}

/// Honest evidence state for a Zoom BTA-1 GATT/opcode profile.
public enum ZoomProtocolEvidence: String, Codable, Hashable, Sendable {
    /// Captured directly from physical hardware via macOS PacketLogger or Android HCI snoop and
    /// verified to use distinct non-toggle Start/Stop opcodes.
    case wireConfirmed = "wire-confirmed"
    /// Placeholder profile awaiting physical BTA-1 packet capture. Command transmission is blocked.
    case provisionalAwaitingCapture = "provisional-awaiting-capture"
}

/// Explicit transport opcodes for one hardware-verified Zoom BTA-1 recorder profile.
///
/// Hard safety rule: Start and Stop recording MUST use distinct non-empty byte sequences
/// (`hasDistinctStartStopOpcodes == true`). Blind toggle opcodes are rejected.
public struct ZoomBTA1TransportOpcodes: Equatable, Hashable, Sendable {
    public let handshake: [UInt8]?
    public let statusPoll: [UInt8]?
    public let keepalive: [UInt8]?
    public let startRecord: [UInt8]
    public let stopRecord: [UInt8]

    public init(
        handshake: [UInt8]? = nil,
        statusPoll: [UInt8]? = nil,
        keepalive: [UInt8]? = nil,
        startRecord: [UInt8],
        stopRecord: [UInt8]
    ) {
        self.handshake = handshake
        self.statusPoll = statusPoll
        self.keepalive = keepalive
        self.startRecord = startRecord
        self.stopRecord = stopRecord
    }

    /// True only when Start and Stop are both non-empty and wire-distinct (never a blind toggle).
    public var hasDistinctStartStopOpcodes: Bool {
        !startRecord.isEmpty && !stopRecord.isEmpty && startRecord != stopRecord
    }
}

/// Bluetooth SIG standard GATT UUIDs that may be present for read-only metadata/battery.
public enum ZoomBTA1StandardGATT {
    public static let deviceInformationServiceUUID = "180A"
    public static let manufacturerNameCharacteristicUUID = "2A29"
    public static let modelNumberCharacteristicUUID = "2A24"
    public static let firmwareRevisionCharacteristicUUID = "2A26"
    public static let batteryServiceUUID = "180F"
    public static let batteryLevelCharacteristicUUID = "2A19"
}

/// Clean-room GATT service/characteristic map and transport opcode profile for one Zoom BTA-1 model.
///
/// Uncaptured models default to `.provisionalAwaitingCapture` with `nil` vendor UUIDs and `nil`
/// opcodes so `ZoomBTA1CommandGuard` refuses to send unverified bytes over BLE.
public struct ZoomBTA1GATTProfile: Equatable, Hashable, Sendable {
    public let model: ZoomRecorderModel
    public let evidence: ZoomProtocolEvidence
    public let evidenceNote: String
    public let serviceUUID: String?
    public let commandWriteCharacteristicUUID: String?
    public let telemetryNotifyCharacteristicUUID: String?
    public let usesWriteWithResponse: Bool
    public let transportOpcodes: ZoomBTA1TransportOpcodes?

    public init(
        model: ZoomRecorderModel,
        evidence: ZoomProtocolEvidence,
        evidenceNote: String,
        serviceUUID: String?,
        commandWriteCharacteristicUUID: String?,
        telemetryNotifyCharacteristicUUID: String?,
        usesWriteWithResponse: Bool = true,
        transportOpcodes: ZoomBTA1TransportOpcodes?
    ) {
        self.model = model
        self.evidence = evidence
        self.evidenceNote = evidenceNote
        self.serviceUUID = Self.normalizedUUID(serviceUUID)
        self.commandWriteCharacteristicUUID = Self.normalizedUUID(commandWriteCharacteristicUUID)
        self.telemetryNotifyCharacteristicUUID = Self.normalizedUUID(telemetryNotifyCharacteristicUUID)
        self.usesWriteWithResponse = usesWriteWithResponse
        self.transportOpcodes = transportOpcodes
    }

    /// True only when the profile is explicitly `.wireConfirmed`, carries valid vendor GATT UUIDs,
    /// and defines distinct non-toggle Start and Stop opcodes.
    public var isCommandTransmissionPermitted: Bool {
        guard evidence == .wireConfirmed,
              let serviceUUID, !serviceUUID.isEmpty,
              let commandUUID = commandWriteCharacteristicUUID, !commandUUID.isEmpty,
              let notifyUUID = telemetryNotifyCharacteristicUUID, !notifyUUID.isEmpty,
              let opcodes = transportOpcodes,
              opcodes.hasDistinctStartStopOpcodes
        else {
            return false
        }
        return true
    }

    /// Provisional placeholder profile for Zoom H4essential awaiting physical BTA-1 capture.
    public static let h4EssentialProvisional = ZoomBTA1GATTProfile(
        model: .h4Essential,
        evidence: .provisionalAwaitingCapture,
        evidenceNote: "Awaiting PacketLogger / Android HCI snoop capture on physical Zoom H4essential + BTA-1 (see docs/protocols/zoom-bta1.md).",
        serviceUUID: nil,
        commandWriteCharacteristicUUID: nil,
        telemetryNotifyCharacteristicUUID: nil,
        usesWriteWithResponse: true,
        transportOpcodes: nil
    )

    /// Provisional placeholder profile for Zoom Q8n-4K awaiting physical BTA-1 capture.
    public static let q8n4KProvisional = ZoomBTA1GATTProfile(
        model: .q8n4K,
        evidence: .provisionalAwaitingCapture,
        evidenceNote: "Awaiting PacketLogger / Android HCI snoop capture on physical Zoom Q8n-4K + BTA-1 (see docs/protocols/zoom-bta1.md).",
        serviceUUID: nil,
        commandWriteCharacteristicUUID: nil,
        telemetryNotifyCharacteristicUUID: nil,
        usesWriteWithResponse: true,
        transportOpcodes: nil
    )

    /// Provisional placeholder profile for an unrecognized Zoom BTA-1 recorder.
    public static let unknownProvisional = ZoomBTA1GATTProfile(
        model: .unknown,
        evidence: .provisionalAwaitingCapture,
        evidenceNote: "Unknown Zoom BTA-1 model; capture GATT map and opcodes before enabling remote control.",
        serviceUUID: nil,
        commandWriteCharacteristicUUID: nil,
        telemetryNotifyCharacteristicUUID: nil,
        usesWriteWithResponse: true,
        transportOpcodes: nil
    )

    /// Returns the safe-by-default built-in profile for `model` (provisional until wire-confirmed).
    public static func defaultProfile(for model: ZoomRecorderModel) -> ZoomBTA1GATTProfile {
        switch model {
        case .h4Essential: .h4EssentialProvisional
        case .q8n4K: .q8n4KProvisional
        case .unknown: .unknownProvisional
        }
    }

    /// Constructs a `.wireConfirmed` profile after validating UUIDs and distinct Start/Stop opcodes.
    public static func hardwareVerified(
        model: ZoomRecorderModel,
        evidenceNote: String,
        serviceUUID: String,
        commandWriteCharacteristicUUID: String,
        telemetryNotifyCharacteristicUUID: String,
        usesWriteWithResponse: Bool = true,
        transportOpcodes: ZoomBTA1TransportOpcodes
    ) throws -> ZoomBTA1GATTProfile {
        guard let normalizedService = normalizedUUID(serviceUUID),
              let normalizedWrite = normalizedUUID(commandWriteCharacteristicUUID),
              let normalizedNotify = normalizedUUID(telemetryNotifyCharacteristicUUID)
        else {
            throw ZoomBTA1ProtocolError.invalidProfile("Wire-confirmed Zoom BTA-1 profile requires valid Bluetooth 16/32/128-bit service, write, and notify UUIDs.")
        }
        guard transportOpcodes.hasDistinctStartStopOpcodes else {
            throw ZoomBTA1ProtocolError.ambiguousToggleOpcodeRejected
        }
        return ZoomBTA1GATTProfile(
            model: model,
            evidence: .wireConfirmed,
            evidenceNote: evidenceNote.trimmingCharacters(in: .whitespacesAndNewlines),
            serviceUUID: normalizedService,
            commandWriteCharacteristicUUID: normalizedWrite,
            telemetryNotifyCharacteristicUUID: normalizedNotify,
            usesWriteWithResponse: usesWriteWithResponse,
            transportOpcodes: transportOpcodes
        )
    }

    /// Validates a Bluetooth 16-bit (4 hex), 32-bit (8 hex), or canonical 128-bit UUID string so
    /// invalid strings never reach `CBUUID(string:)` (which throws an uncaught Obj-C exception).
    public static func isValidBluetoothUUID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.count {
        case 4, 8:
            return trimmed.unicodeScalars.allSatisfy { scalar in
                (scalar >= "0" && scalar <= "9")
                    || (scalar >= "a" && scalar <= "f")
                    || (scalar >= "A" && scalar <= "F")
            }
        case 36:
            return UUID(uuidString: trimmed) != nil
        default:
            return false
        }
    }

    private static func normalizedUUID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              isValidBluetoothUUID(trimmed)
        else {
            return nil
        }
        return trimmed.uppercased()
    }
}

/// Logical Zoom BTA-1 commands routed through `ZoomBTA1CommandGuard`.
public enum ZoomBTA1CommandKind: UInt8, Equatable, Hashable, Sendable {
    case handshake = 0x01
    case statusPoll = 0x02
    case keepalive = 0x03
    case startRecording = 0x10
    case stopRecording = 0x11

    public var label: String {
        switch self {
        case .handshake: "handshake"
        case .statusPoll: "statusPoll"
        case .keepalive: "keepalive"
        case .startRecording: "startRecording"
        case .stopRecording: "stopRecording"
        }
    }
}

/// Command acknowledgement status reported by a Zoom BTA-1 recorder.
public enum ZoomBTA1AckStatus: UInt8, Equatable, Hashable, Sendable {
    case accepted = 0x00
    case busy = 0x01
    case noMedia = 0x02
    case mediaFull = 0x03
    case writeProtected = 0x04
    case invalidState = 0x05
    case unsupported = 0x06
    case rejected = 0xFF

    public var isAccepted: Bool { self == .accepted }

    public var reasonDescription: String {
        switch self {
        case .accepted: "Accepted"
        case .busy: "Recorder busy"
        case .noMedia: "No SD card inserted"
        case .mediaFull: "SD card full"
        case .writeProtected: "SD card write-protected"
        case .invalidState: "Invalid recorder state"
        case .unsupported: "Command unsupported"
        case .rejected: "Recorder refused command"
        }
    }
}

/// SD media state decoded from Zoom BTA-1 telemetry notifications.
public enum ZoomBTA1MediaState: UInt8, Equatable, Hashable, Sendable {
    case ready = 0x00
    case absent = 0x01
    case full = 0x02
    case writeProtected = 0x03
    case error = 0x04
    case unknown = 0xFF
}

/// Decoded recorder status payload from one BLE telemetry notification.
/// Every omitted or unknown wire value remains `nil` or `.unknown`.
public struct ZoomBTA1RecorderStatus: Equatable, Hashable, Sendable {
    public var recording: RecordingState?
    public var isTransitioning: Bool
    public var hasRecordingError: Bool
    public var batteryPercent: Int?
    public var isCharging: Bool?
    public var isExternalPower: Bool?
    public var batteryMilliVolts: Int?
    public var mediaState: ZoomBTA1MediaState?
    public var storageFreeMB: Int?
    public var storageTotalMB: Int?
    public var recordRemainingSeconds: Int?
    public var firmware: String?
    public var audioLevels: AudioChannelLevel?

    public init(
        recording: RecordingState? = nil,
        isTransitioning: Bool = false,
        hasRecordingError: Bool = false,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        isExternalPower: Bool? = nil,
        batteryMilliVolts: Int? = nil,
        mediaState: ZoomBTA1MediaState? = nil,
        storageFreeMB: Int? = nil,
        storageTotalMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        firmware: String? = nil,
        audioLevels: AudioChannelLevel? = nil
    ) {
        self.recording = recording
        self.isTransitioning = isTransitioning
        self.hasRecordingError = hasRecordingError
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.isExternalPower = isExternalPower
        self.batteryMilliVolts = batteryMilliVolts
        self.mediaState = mediaState
        self.storageFreeMB = storageFreeMB
        self.storageTotalMB = storageTotalMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.firmware = firmware
        self.audioLevels = audioLevels
    }
}

/// Events decoded from incoming Zoom BTA-1 GATT notifications.
public enum ZoomBTA1TelemetryEvent: Equatable, Hashable, Sendable {
    case commandAck(command: ZoomBTA1CommandKind, sequence: UInt8, status: ZoomBTA1AckStatus, detail: String?)
    case status(ZoomBTA1RecorderStatus)
    case unrecognized(Data)
}

/// Protocol and opcode-guard errors.
public enum ZoomBTA1ProtocolError: Error, Equatable, LocalizedError, Sendable {
    case provisionalProfileBlocked(model: ZoomRecorderModel, reason: String)
    case ambiguousToggleOpcodeRejected
    case missingOpcode(ZoomBTA1CommandKind)
    case invalidProfile(String)
    case malformedFrame(String)
    case invalidChecksum

    public var errorDescription: String? {
        switch self {
        case .provisionalProfileBlocked(let model, let reason):
            "Blocked BLE command for \(model.displayName): \(reason)"
        case .ambiguousToggleOpcodeRejected:
            "Start and Stop recording opcodes must be non-empty and distinct (blind toggle opcodes are prohibited)."
        case .missingOpcode(let command):
            "No wire opcode configured for \(command.label)."
        case .invalidProfile(let detail):
            detail
        case .malformedFrame(let detail):
            "Malformed Zoom BTA-1 frame: \(detail)"
        case .invalidChecksum:
            "Zoom BTA-1 frame checksum mismatch."
        }
    }
}

/// Extensible clean-room wire codec seam so future physical captures for H4essential and Q8n-4K
/// can supply exact captured framing without changing session safety or group-control logic.
public protocol ZoomBTA1FrameCodec: Sendable {
    func encodeCommand(
        _ command: ZoomBTA1CommandKind,
        opcodeBytes: [UInt8],
        sequence: UInt8
    ) -> Data

    func decodeNotification(_ data: Data) throws -> ZoomBTA1TelemetryEvent
}

/// Provisional opcode guard enforced before any BLE write leaves StageCam.
public enum ZoomBTA1CommandGuard {
    public static func prepareCommand(
        _ command: ZoomBTA1CommandKind,
        sequence: UInt8,
        profile: ZoomBTA1GATTProfile,
        codec: any ZoomBTA1FrameCodec
    ) -> Result<Data, ZoomBTA1ProtocolError> {
        guard profile.evidence == .wireConfirmed else {
            return .failure(.provisionalProfileBlocked(
                model: profile.model,
                reason: "profile is \(profile.evidence.rawValue); capture wire bytes before transmitting."
            ))
        }
        guard profile.isCommandTransmissionPermitted, let opcodes = profile.transportOpcodes else {
            if let opcodes = profile.transportOpcodes, !opcodes.hasDistinctStartStopOpcodes {
                return .failure(.ambiguousToggleOpcodeRejected)
            }
            return .failure(.provisionalProfileBlocked(
                model: profile.model,
                reason: "profile is missing wire-confirmed GATT UUIDs or transport opcodes."
            ))
        }

        let rawOpcode: [UInt8]?
        switch command {
        case .handshake: rawOpcode = opcodes.handshake
        case .statusPoll: rawOpcode = opcodes.statusPoll
        case .keepalive: rawOpcode = opcodes.keepalive
        case .startRecording: rawOpcode = opcodes.startRecord
        case .stopRecording: rawOpcode = opcodes.stopRecord
        }
        guard let bytes = rawOpcode, !bytes.isEmpty else {
            return .failure(.missingOpcode(command))
        }
        return .success(codec.encodeCommand(command, opcodeBytes: bytes, sequence: sequence))
    }
}

/// Clean-room MIT framed TLV codec for Zoom BTA-1 transport testing and structured capture replay.
///
/// Frame envelope:
/// `[0x5A, 0x42, version(0x01), frameType, sequence, lenHi, lenLo, payload..., crc8]`
public struct ZoomBTA1StandardCodec: ZoomBTA1FrameCodec, Sendable {
    public static let magic0: UInt8 = 0x5A // 'Z'
    public static let magic1: UInt8 = 0x42 // 'B'
    public static let protocolVersion: UInt8 = 0x01

    public enum FrameType: UInt8, Sendable {
        case command = 0x01
        case commandAck = 0x81
        case statusTelemetry = 0x82
    }

    public enum TelemetryTag: UInt8, Sendable {
        case recording = 0x01
        case battery = 0x02
        case mediaStorage = 0x03
        case firmware = 0x04
        case audioLevels = 0x05
    }

    public enum WireRecordingCode: UInt8, Sendable {
        case stopped = 0x00
        case recording = 0x01
        case transitioning = 0x02
        case error = 0x03
        case unknown = 0xFF
    }

    public init() {}

    public func encodeCommand(
        _ command: ZoomBTA1CommandKind,
        opcodeBytes: [UInt8],
        sequence: UInt8
    ) -> Data {
        var payload = [UInt8]()
        payload.reserveCapacity(1 + opcodeBytes.count)
        payload.append(command.rawValue)
        payload.append(contentsOf: opcodeBytes)
        return Self.wrapFrame(type: .command, sequence: sequence, payload: payload)
    }

    /// Encodes a clean-room ACK/NACK notification frame (used by mock BLE transports and capture tests).
    public static func encodeCommandAck(
        command: ZoomBTA1CommandKind,
        sequence: UInt8,
        status: ZoomBTA1AckStatus,
        detail: String? = nil
    ) -> Data {
        var payload: [UInt8] = [command.rawValue, status.rawValue]
        if let detail, !detail.isEmpty {
            payload.append(contentsOf: detail.utf8.prefix(128))
        }
        return wrapFrame(type: .commandAck, sequence: sequence, payload: payload)
    }

    /// Encodes a clean-room TLV status telemetry notification frame.
    public static func encodeStatusTelemetry(
        _ status: ZoomBTA1RecorderStatus,
        sequence: UInt8 = 0
    ) -> Data {
        var payload = [UInt8]()

        if status.hasRecordingError {
            appendTLV(tag: .recording, value: [WireRecordingCode.error.rawValue], to: &payload)
        } else if status.isTransitioning {
            appendTLV(tag: .recording, value: [WireRecordingCode.transitioning.rawValue], to: &payload)
        } else if let recording = status.recording {
            switch recording {
            case .unknown:
                appendTLV(tag: .recording, value: [WireRecordingCode.unknown.rawValue], to: &payload)
            case .stopped:
                appendTLV(tag: .recording, value: [WireRecordingCode.stopped.rawValue], to: &payload)
            case .recording(let elapsed):
                var value: [UInt8] = [WireRecordingCode.recording.rawValue]
                if let elapsed, elapsed >= 0 {
                    appendUInt32BE(UInt32(min(elapsed, Int(UInt32.max))), to: &value)
                }
                appendTLV(tag: .recording, value: value, to: &payload)
            }
        }

        if status.batteryPercent != nil || status.isCharging != nil || status.isExternalPower != nil || status.batteryMilliVolts != nil {
            let pctByte: UInt8 = status.batteryPercent.map { UInt8(min(max($0, 0), 100)) } ?? 0xFF
            var flags: UInt8 = 0
            if let charging = status.isCharging {
                flags |= 0x04
                if charging { flags |= 0x01 }
            }
            if let ext = status.isExternalPower {
                flags |= 0x08
                if ext { flags |= 0x02 }
            }
            var value: [UInt8] = [pctByte, flags]
            if let mv = status.batteryMilliVolts, mv > 0 {
                appendUInt16BE(UInt16(min(mv, Int(UInt16.max))), to: &value)
            }
            appendTLV(tag: .battery, value: value, to: &payload)
        }

        if status.mediaState != nil || status.storageFreeMB != nil || status.storageTotalMB != nil || status.recordRemainingSeconds != nil {
            var value: [UInt8] = [(status.mediaState ?? .unknown).rawValue]
            let maxValid = Int(UInt32.max - 1)
            let free = status.storageFreeMB.map { UInt32(min(max(0, $0), maxValid)) } ?? UInt32.max
            let total = status.storageTotalMB.map { UInt32(min(max(0, $0), maxValid)) } ?? UInt32.max
            let remain = status.recordRemainingSeconds.map { UInt32(min(max(0, $0), maxValid)) } ?? UInt32.max
            appendUInt32BE(free, to: &value)
            appendUInt32BE(total, to: &value)
            appendUInt32BE(remain, to: &value)
            appendTLV(tag: .mediaStorage, value: value, to: &payload)
        }

        if let firmware = status.firmware, !firmware.isEmpty {
            appendTLV(tag: .firmware, value: Array(firmware.utf8.prefix(64)), to: &payload)
        }

        if let audio = status.audioLevels {
            var value = [UInt8]()
            appendInt16BE(encodeCentiDBFS(audio.leftDBFS), to: &value)
            appendInt16BE(encodeCentiDBFS(audio.rightDBFS), to: &value)
            appendTLV(tag: .audioLevels, value: value, to: &payload)
        }

        return wrapFrame(type: .statusTelemetry, sequence: sequence, payload: payload)
    }

    public func decodeNotification(_ data: Data) throws -> ZoomBTA1TelemetryEvent {
        let bytes = [UInt8](data)
        // Minimum envelope: 2 magic + 1 version + 1 type + 1 seq + 2 len + 1 crc = 8 bytes
        guard bytes.count >= 8 else {
            throw ZoomBTA1ProtocolError.malformedFrame("Frame shorter than 8-byte envelope (\(bytes.count) bytes).")
        }
        guard bytes[0] == Self.magic0, bytes[1] == Self.magic1 else {
            return .unrecognized(data)
        }
        guard bytes[2] == Self.protocolVersion else {
            throw ZoomBTA1ProtocolError.malformedFrame("Unsupported protocol version \(bytes[2]).")
        }
        let payloadLength = (Int(bytes[5]) << 8) | Int(bytes[6])
        guard bytes.count == 7 + payloadLength + 1 else {
            throw ZoomBTA1ProtocolError.malformedFrame("Expected \(7 + payloadLength + 1) bytes, got \(bytes.count).")
        }
        let expectedCRC = Self.crc8(bytes[0 ..< (bytes.count - 1)])
        guard bytes[bytes.count - 1] == expectedCRC else {
            throw ZoomBTA1ProtocolError.invalidChecksum
        }

        let sequence = bytes[4]
        let payload = Array(bytes[7 ..< (7 + payloadLength)])
        guard let frameType = FrameType(rawValue: bytes[3]) else {
            return .unrecognized(data)
        }

        switch frameType {
        case .command:
            return .unrecognized(data)

        case .commandAck:
            guard payload.count >= 2,
                  let command = ZoomBTA1CommandKind(rawValue: payload[0])
            else {
                throw ZoomBTA1ProtocolError.malformedFrame("Invalid ACK payload.")
            }
            let ackStatus = ZoomBTA1AckStatus(rawValue: payload[1]) ?? .rejected
            let rawDetail: String? = payload.count > 2
                ? String(bytes: payload[2...], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
            return .commandAck(command: command, sequence: sequence, status: ackStatus, detail: detail)

        case .statusTelemetry:
            let parsed = try Self.decodeStatusTLVs(payload)
            return .status(parsed)
        }
    }

    /// Parses an outgoing command frame created by `encodeCommand` (useful for test assertions).
    public static func decodeOutgoingCommand(_ data: Data) throws -> (command: ZoomBTA1CommandKind, sequence: UInt8, opcodeBytes: [UInt8]) {
        let bytes = [UInt8](data)
        guard bytes.count >= 8,
              bytes[0] == magic0,
              bytes[1] == magic1,
              bytes[2] == protocolVersion,
              bytes[3] == FrameType.command.rawValue
        else {
            throw ZoomBTA1ProtocolError.malformedFrame("Not a valid outgoing Zoom BTA-1 command frame.")
        }
        let payloadLength = (Int(bytes[5]) << 8) | Int(bytes[6])
        guard bytes.count == 7 + payloadLength + 1 else {
            throw ZoomBTA1ProtocolError.malformedFrame("Length mismatch in outgoing command frame.")
        }
        guard bytes[bytes.count - 1] == crc8(bytes[0 ..< (bytes.count - 1)]) else {
            throw ZoomBTA1ProtocolError.invalidChecksum
        }
        guard payloadLength >= 2,
              let command = ZoomBTA1CommandKind(rawValue: bytes[7])
        else {
            throw ZoomBTA1ProtocolError.malformedFrame("Missing command kind or opcode bytes.")
        }
        let opcodeBytes = Array(bytes[8 ..< (7 + payloadLength)])
        return (command, bytes[4], opcodeBytes)
    }

    // MARK: - Private framing helpers

    private static func decodeStatusTLVs(_ payload: [UInt8]) throws -> ZoomBTA1RecorderStatus {
        var status = ZoomBTA1RecorderStatus()
        var cursor = 0
        while cursor < payload.count {
            guard cursor + 2 <= payload.count else {
                throw ZoomBTA1ProtocolError.malformedFrame("Truncated TLV header at offset \(cursor).")
            }
            let rawTag = payload[cursor]
            let length = Int(payload[cursor + 1])
            cursor += 2
            guard cursor + length <= payload.count else {
                throw ZoomBTA1ProtocolError.malformedFrame("Truncated TLV value for tag \(rawTag).")
            }
            let slice = Array(payload[cursor ..< (cursor + length)])
            cursor += length

            guard let tag = TelemetryTag(rawValue: rawTag) else {
                // Unknown TLV tags are skipped safely for forward compatibility.
                continue
            }
            switch tag {
            case .recording:
                guard let codeByte = slice.first else {
                    throw ZoomBTA1ProtocolError.malformedFrame("Empty recording TLV.")
                }
                switch WireRecordingCode(rawValue: codeByte) {
                case .stopped:
                    status.recording = .stopped
                case .recording:
                    if slice.count == 5 {
                        let elapsed = readUInt32BE(slice, offset: 1)
                        status.recording = .recording(elapsedSeconds: Int(clamping: elapsed))
                    } else if slice.count == 1 {
                        status.recording = .recording(elapsedSeconds: nil)
                    } else {
                        throw ZoomBTA1ProtocolError.malformedFrame("Invalid recording TLV length \(slice.count).")
                    }
                case .transitioning:
                    status.isTransitioning = true
                    status.recording = .unknown
                case .error:
                    status.hasRecordingError = true
                    status.recording = .unknown
                case .unknown, nil:
                    status.recording = .unknown
                }

            case .battery:
                guard !slice.isEmpty else {
                    throw ZoomBTA1ProtocolError.malformedFrame("Empty battery TLV.")
                }
                if slice[0] <= 100 {
                    status.batteryPercent = Int(slice[0])
                }
                if slice.count >= 2 {
                    let flags = slice[1]
                    if (flags & 0x04) != 0 {
                        status.isCharging = (flags & 0x01) != 0
                    }
                    if (flags & 0x08) != 0 {
                        status.isExternalPower = (flags & 0x02) != 0
                    }
                }
                if slice.count >= 4 {
                    let mv = readUInt16BE(slice, offset: 2)
                    if mv > 0 {
                        status.batteryMilliVolts = Int(mv)
                    }
                }

            case .mediaStorage:
                guard !slice.isEmpty else {
                    throw ZoomBTA1ProtocolError.malformedFrame("Empty mediaStorage TLV.")
                }
                status.mediaState = ZoomBTA1MediaState(rawValue: slice[0]) ?? .unknown
                if slice.count >= 5 {
                    let free = readUInt32BE(slice, offset: 1)
                    if free != UInt32.max { status.storageFreeMB = Int(clamping: free) }
                }
                if slice.count >= 9 {
                    let total = readUInt32BE(slice, offset: 5)
                    if total != UInt32.max { status.storageTotalMB = Int(clamping: total) }
                }
                if slice.count >= 13 {
                    let remain = readUInt32BE(slice, offset: 9)
                    if remain != UInt32.max { status.recordRemainingSeconds = Int(clamping: remain) }
                }

            case .firmware:
                if let fw = String(bytes: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !fw.isEmpty
                {
                    status.firmware = fw
                }

            case .audioLevels:
                guard slice.count == 4 else {
                    throw ZoomBTA1ProtocolError.malformedFrame("Invalid audioLevels TLV length \(slice.count).")
                }
                let left = decodeCentiDBFS(readInt16BE(slice, offset: 0))
                let right = decodeCentiDBFS(readInt16BE(slice, offset: 2))
                status.audioLevels = AudioChannelLevel(leftDBFS: left, rightDBFS: right)
            }
        }
        return status
    }

    private static func wrapFrame(type: FrameType, sequence: UInt8, payload: [UInt8]) -> Data {
        let len = min(payload.count, Int(UInt16.max))
        var frame = [UInt8]()
        frame.reserveCapacity(8 + len)
        frame.append(magic0)
        frame.append(magic1)
        frame.append(protocolVersion)
        frame.append(type.rawValue)
        frame.append(sequence)
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
        frame.append(contentsOf: payload.prefix(len))
        frame.append(crc8(frame[...]))
        return Data(frame)
    }

    private static func appendTLV(tag: TelemetryTag, value: [UInt8], to buffer: inout [UInt8]) {
        guard value.count <= Int(UInt8.max) else { return }
        buffer.append(tag.rawValue)
        buffer.append(UInt8(value.count))
        buffer.append(contentsOf: value)
    }

    private static func appendUInt16BE(_ value: UInt16, to buffer: inout [UInt8]) {
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }

    private static func appendInt16BE(_ value: Int16, to buffer: inout [UInt8]) {
        appendUInt16BE(UInt16(bitPattern: value), to: &buffer)
    }

    private static func appendUInt32BE(_ value: UInt32, to buffer: inout [UInt8]) {
        buffer.append(UInt8((value >> 24) & 0xFF))
        buffer.append(UInt8((value >> 16) & 0xFF))
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }

    private static func readUInt16BE(_ bytes: [UInt8], offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func readInt16BE(_ bytes: [UInt8], offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16BE(bytes, offset: offset))
    }

    private static func readUInt32BE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func encodeCentiDBFS(_ db: Double?) -> Int16 {
        guard let db, db.isFinite else { return Int16.min }
        let scaled = (db * 100.0).rounded()
        let clamped = min(max(scaled, Double(Int16.min + 1)), Double(Int16.max))
        return Int16(clamped)
    }

    private static func decodeCentiDBFS(_ raw: Int16) -> Double? {
        guard raw != Int16.min else { return nil }
        return Double(raw) / 100.0
    }

    /// Standard CRC-8 (polynomial 0x07, init 0x00).
    public static func crc8(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        var crc: UInt8 = 0
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 {
                if (crc & 0x80) != 0 {
                    crc = (crc << 1) ^ 0x07
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}
