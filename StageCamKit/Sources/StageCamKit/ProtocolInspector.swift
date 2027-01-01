import Foundation
import Insta360Protocol
import Observation
import OpenCineCore
import OpenCineDJI

// MARK: - Protocol Inspector Models (Strictly Read-Only #151)

/// Protocol family observed by the opt-in read-only Protocol Inspector.
public enum ProtocolWireFamily: String, Codable, CaseIterable, Hashable, Sendable {
    case djiDUML = "dji-duml"
    case insta360CE80 = "insta360-ce80"
    case insta360Luna = "insta360-luna"

    public var label: String {
        switch self {
        case .djiDUML: "DJI DUML"
        case .insta360CE80: "Insta360 CE80"
        case .insta360Luna: "Insta360 Luna"
        }
    }
}

/// Wire direction relative to StageCam controller.
public enum ProtocolWireDirection: String, Codable, CaseIterable, Hashable, Sendable {
    case rx
    case tx

    public var label: String {
        switch self {
        case .rx: "RX"
        case .tx: "TX"
        }
    }
}

/// Direction filter chips in the `Live Wire` inspector tab.
public enum ProtocolWireDirectionFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case rx
    case tx

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .rx: "RX"
        case .tx: "TX"
        }
    }

    public func matches(_ direction: ProtocolWireDirection) -> Bool {
        switch self {
        case .all: true
        case .rx: direction == .rx
        case .tx: direction == .tx
        }
    }
}

/// Insta360 `CE80` BLE GATT characteristic.
public enum Insta360CE80Characteristic: String, Codable, Hashable, Sendable {
    case ce81 = "CE81"
    case ce82 = "CE82"
}

/// Optional read-only tap closure attached to camera sessions ONLY when the developer Protocol
/// Inspector is enabled (`nil` by default for zero show-time overhead).
public typealias ProtocolWireTap = @MainActor (ProtocolWireRawEvent) -> Void

/// Raw protocol event emitted by a camera session ONLY when its `wireTap` closure is non-`nil`.
public struct ProtocolWireRawEvent: Equatable, Sendable {
    public let timestamp: Date
    public let cameraID: UUID
    public let cameraName: String
    public let family: ProtocolWireFamily
    public let direction: ProtocolWireDirection
    public let cmdSet: UInt8?
    public let cmdId: UInt8?
    public let sequenceNumber: UInt16?
    public let flags: UInt8?
    public let sender: UInt8?
    public let receiver: UInt8?
    public let ce80Characteristic: Insta360CE80Characteristic?
    public let lunaCommandCode: Int?
    public let lunaOptionIDs: [Int]
    public let payload: [UInt8]

    public static func dji(
        timestamp: Date = Date(),
        cameraID: UUID,
        cameraName: String,
        direction: ProtocolWireDirection,
        cmdSet: UInt8,
        cmdId: UInt8,
        seq: UInt16?,
        flags: UInt8,
        sender: UInt8,
        receiver: UInt8,
        payload: [UInt8]
    ) -> ProtocolWireRawEvent {
        ProtocolWireRawEvent(
            timestamp: timestamp,
            cameraID: cameraID,
            cameraName: cameraName,
            family: .djiDUML,
            direction: direction,
            cmdSet: cmdSet,
            cmdId: cmdId,
            sequenceNumber: seq,
            flags: flags,
            sender: sender,
            receiver: receiver,
            ce80Characteristic: nil,
            lunaCommandCode: nil,
            lunaOptionIDs: [],
            payload: payload
        )
    }

    public static func insta360CE80(
        timestamp: Date = Date(),
        cameraID: UUID,
        cameraName: String,
        characteristic: Insta360CE80Characteristic,
        direction: ProtocolWireDirection,
        payload: [UInt8]
    ) -> ProtocolWireRawEvent {
        ProtocolWireRawEvent(
            timestamp: timestamp,
            cameraID: cameraID,
            cameraName: cameraName,
            family: .insta360CE80,
            direction: direction,
            cmdSet: nil,
            cmdId: nil,
            sequenceNumber: nil,
            flags: nil,
            sender: nil,
            receiver: nil,
            ce80Characteristic: characteristic,
            lunaCommandCode: nil,
            lunaOptionIDs: [],
            payload: payload
        )
    }

    public static func insta360Luna(
        timestamp: Date = Date(),
        cameraID: UUID,
        cameraName: String,
        direction: ProtocolWireDirection,
        commandCode: Int,
        optionIDs: [Int] = [],
        payload: [UInt8]
    ) -> ProtocolWireRawEvent {
        ProtocolWireRawEvent(
            timestamp: timestamp,
            cameraID: cameraID,
            cameraName: cameraName,
            family: .insta360Luna,
            direction: direction,
            cmdSet: nil,
            cmdId: nil,
            sequenceNumber: nil,
            flags: nil,
            sender: nil,
            receiver: nil,
            ce80Characteristic: nil,
            lunaCommandCode: commandCode,
            lunaOptionIDs: optionIDs,
            payload: payload
        )
    }
}

// MARK: - Curated Osmo & Insta360 Lookup Table

/// Decoded human-readable opcode metadata for a wire frame.
public struct ProtocolWireDescriptor: Equatable, Hashable, Sendable {
    public let opcodeCode: String
    public let label: String
    public let subKey: String?
    public let isHeartbeat: Bool

    public var diffKey: String {
        if let subKey, !subKey.isEmpty {
            return "\(opcodeCode)::\(subKey)"
        }
        return opcodeCode
    }

    public init(opcodeCode: String, label: String, subKey: String? = nil, isHeartbeat: Bool = false) {
        self.opcodeCode = opcodeCode
        self.label = label
        self.subKey = subKey
        self.isHeartbeat = isHeartbeat
    }
}

/// Curated Osmo DUML and Insta360 (`CE81`/`CE82`/Luna UCD2) opcode, topic, and PID lookup table.
public enum ProtocolLookupTable {
    public static func describe(_ event: ProtocolWireRawEvent) -> ProtocolWireDescriptor {
        switch event.family {
        case .djiDUML:
            return describeDJI(
                cmdSet: event.cmdSet ?? 0,
                cmdId: event.cmdId ?? 0,
                flags: event.flags ?? 0,
                payload: event.payload
            )
        case .insta360CE80:
            return describeInsta360CE80(
                characteristic: event.ce80Characteristic ?? .ce81,
                payload: event.payload
            )
        case .insta360Luna:
            return describeInsta360Luna(
                commandCode: event.lunaCommandCode ?? 0,
                optionIDs: event.lunaOptionIDs
            )
        }
    }

    public static func describeDJI(
        cmdSet: UInt8,
        cmdId: UInt8,
        flags: UInt8,
        payload: [UInt8]
    ) -> ProtocolWireDescriptor {
        let code = String(format: "0x%02X/0x%02X", cmdSet, cmdId)

        if cmdSet == 0x00, cmdId == 0x99 {
            if let topic = extractNamedPropertyTopic(from: payload) {
                return ProtocolWireDescriptor(
                    opcodeCode: code,
                    label: "Named Property · \(topic)",
                    subKey: topic,
                    isHeartbeat: false
                )
            }
            return ProtocolWireDescriptor(
                opcodeCode: code,
                label: "Named Property Push / Subscribe",
                subKey: nil,
                isHeartbeat: false
            )
        }

        if cmdSet == 0x02, cmdId == 0x8E {
            if let pid = extractParam8EPID(flags: flags, payload: payload) {
                let pidHex = String(format: "0x%04X", pid)
                let pidName = djiParam8ELabel(pid) ?? "PID \(pidHex)"
                let opVerb = (flags & 0x80) != 0 ? "Reply" : (payload.first == 0x01 ? "SET" : "GET")
                return ProtocolWireDescriptor(
                    opcodeCode: code,
                    label: "Camera Param \(opVerb) · \(pidName) (\(pidHex))",
                    subKey: pidHex,
                    isHeartbeat: false
                )
            }
            return ProtocolWireDescriptor(
                opcodeCode: code,
                label: "Camera Parameter (0x02/0x8E)",
                subKey: nil,
                isHeartbeat: false
            )
        }

        switch (cmdSet, cmdId) {
        case (0x00, 0x00):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Firmware / Version Query")
        case (0x00, 0x01):
            return ProtocolWireDescriptor(opcodeCode: code, label: "DUML Heartbeat / Ping", isHeartbeat: true)
        case (0x00, 0x11):
            return ProtocolWireDescriptor(opcodeCode: code, label: "R SDK Highlight Marker")
        case (0x00, 0x26):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Media File List Query")
        case (0x00, 0x27):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Media Manifest Chunk")
        case (0x00, 0x2B):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Pocket 4 Pro BLE Wake")
        case (0x00, 0x4A):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Pocket 3 Wall-Clock Sync")
        case (0x00, 0x4B):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Clock Sync Readback")
        case (0x00, 0x6A):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Wall-Clock Sync")
        case (0x01, 0x01):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Live-View Stream Mode")
        case (0x02, 0x01):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Shutter / Photo Trigger")
        case (0x02, 0x02):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Record Start / Stop")
        case (0x02, 0x0C):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Playback Mode Control")
        case (0x02, 0x18):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Video Format / Resolution / FPS")
        case (0x02, 0x42):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Color Mode / Pre-Roll Preset")
        case (0x02, 0x80):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Camera Recording & Storage Status")
        case (0x02, 0x9F), (0x02, 0xA0):
            let operation = cmdId == 0x9F ? "SET" : "GET"
            let label = switch flags {
            case Duml.flagRequest: "Audio DSP \(operation)"
            case Duml.flagResponse, Duml.flagAck80: "Audio DSP \(operation) reply"
            default: "Audio DSP"
            }
            return ProtocolWireDescriptor(opcodeCode: code, label: label)
        case (0x02, 0xA5):
            return ProtocolWireDescriptor(opcodeCode: code, label: "ActiveTrack Subject Poll / Control")
        case (0x02, 0xB8):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Live Zoom Control")
        case (0x02, 0xFF):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Highlight Marker Readback")
        case (0x04, 0x01):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Virtual Stick")
        case (0x04, 0x05):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Attitude Heartbeat", isHeartbeat: true)
        case (0x04, 0x14):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Timed Target / Stop")
        case (0x04, 0x4C):
            let isReply = (flags & 0x80) != 0
            if !isReply, payload.count >= 2 {
                switch (payload[0], payload[1]) {
                case (0xFE, 0x08):
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Recenter", subKey: "recenter")
                case (0xFE, 0x09):
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Flip (Front/Selfie)", subKey: "flip")
                case (0x02, 0x08):
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Follow Family", subKey: "follow")
                case (0x01, 0x08):
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal FPV", subKey: "fpv")
                case (0x00, 0x08):
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Direction Lock", subKey: "directionLock")
                default:
                    break
                }
            }
            return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Mode / Action")
        case (0x04, 0x50):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Gimbal Params Query")
        case (0x07, 0x07):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Station Identity Probe (Redacted)")
        case (0x07, 0x0E):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Wi-Fi Credentials (Redacted)")
        case (0x07, 0x45):
            return ProtocolWireDescriptor(opcodeCode: code, label: "BLE Pairing PIN (Redacted)")
        case (0x07, 0x46), (0x07, 0x47):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Station Wi-Fi Join (Redacted)")
        case (0x07, 0x48):
            return ProtocolWireDescriptor(opcodeCode: code, label: "AP / Station Mode Reset")
        case (0x09, 0xA8):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Live-View Encoder / IDR Enable")
        case (0x0D, 0x02):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Battery & Power Telemetry", isHeartbeat: true)
        case (0x1D, 0x02):
            return ProtocolWireDescriptor(opcodeCode: code, label: "R SDK Thermal & Status Push")
        default:
            return ProtocolWireDescriptor(opcodeCode: code, label: "DUML \(code)")
        }
    }

    public static func describeInsta360CE80(
        characteristic: Insta360CE80Characteristic,
        payload: [UInt8]
    ) -> ProtocolWireDescriptor {
        let prefix = characteristic.rawValue
        switch characteristic {
        case .ce81:
            guard payload.count >= 4,
                  payload[0] == Insta360CE80Protocol.cameraToRemoteMagic[0],
                  payload[1] == Insta360CE80Protocol.cameraToRemoteMagic[1],
                  payload[2] == Insta360CE80Protocol.cameraToRemoteMagic[2]
            else {
                return ProtocolWireDescriptor(opcodeCode: "\(prefix)/RAW", label: "Insta360 \(prefix) Write")
            }
            let msgType = payload[3]
            let code = String(format: "%@/0x%02X", prefix, msgType)
            switch msgType {
            case Insta360CE80Protocol.cameraHeartbeatType:
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE81 Heartbeat", isHeartbeat: true)
            case Insta360CE80Protocol.cameraIdentifierType:
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE81 Camera ID Handshake")
            case Insta360CE80Protocol.cameraDisplayStatusType:
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE81 Display Status")
            case Insta360CE80Protocol.cameraBatteryStatusType:
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE81 Battery Status")
            default:
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 \(code)")
            }

        case .ce82:
            if payload.count >= 4,
               payload[0] == Insta360CE80Protocol.remoteToCameraMagic[0],
               payload[1] == Insta360CE80Protocol.remoteToCameraMagic[1],
               payload[2] == Insta360CE80Protocol.remoteToCameraMagic[2]
            {
                let cmdType = payload[3]
                let code = String(format: "%@/0x%02X", prefix, cmdType)
                if cmdType == Insta360CE80Protocol.gpsPayloadCommandType {
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 GPS NMEA (Redacted)")
                }
                if cmdType == Insta360CE80Protocol.buttonCommandType {
                    if payload.count >= 9 {
                        let btn = payload[7]
                        let hold = payload[8]
                        switch (btn, hold) {
                        case (0x02, _):
                            return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Shutter Toggle", subKey: "shutter")
                        case (0x01, _):
                            return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Mode Button", subKey: "mode")
                        case (0x00, 0x03):
                            return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Power Off", subKey: "powerOff")
                        case (0x00, _):
                            return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Screen Toggle", subKey: "screen")
                        default:
                            break
                        }
                    }
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Button Trigger")
                }
                return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 \(code)")
            }

            // Also handle short CE82 frames (`[_, _, 0x83, ...]` or `[_, _, 0x04, ...]`) gracefully.
            if payload.count >= 3 {
                let codeByte = payload[2]
                let code = String(format: "%@/0x%02X", prefix, codeByte)
                switch codeByte {
                case 0x83:
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 GPS NMEA (Redacted)")
                case 0x04:
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Shutter Trigger")
                case 0x05:
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 CE82 Mode / Screen Trigger")
                default:
                    return ProtocolWireDescriptor(opcodeCode: code, label: "Insta360 \(code)")
                }
            }
            return ProtocolWireDescriptor(opcodeCode: "\(prefix)/RAW", label: "Insta360 \(prefix) Notify")
        }
    }

    public static func describeInsta360Luna(
        commandCode: Int,
        optionIDs: [Int]
    ) -> ProtocolWireDescriptor {
        let code = "UCD2/\(commandCode)"
        let optSuffix: String = {
            guard !optionIDs.isEmpty else { return "" }
            let labels = optionIDs.map { id in
                if let name = lunaOptionLabel(id) {
                    return "\(id):\(name)"
                }
                return "\(id)"
            }
            return " [opt \(labels.joined(separator: ", "))]"
        }()
        let subKey: String? = optionIDs.isEmpty
            ? nil
            : optionIDs.sorted().map(String.init).joined(separator: ",")

        switch commandCode {
        case Int(LunaCommand.startLive.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Start Live View\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.stopLive.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Stop Live View\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.takePicture.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Take Picture\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.startCapture.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Start Capture\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.stopCapture.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Stop Capture\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.setOptions.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Set Options\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.getOptions.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get Options\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.setPhotographyOptions.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Set Photography Options\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.getPhotographyOptions.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get Photography Options\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.getFileExtra.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get File Extra\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.deleteFiles.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Delete Files\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.getFileList.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get File List\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.captureStatus.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Capture Status\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.startTimelapse.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Start Timelapse\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.stopTimelapse.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Stop Timelapse\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.getFileInfoList.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get File Info List\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.checkAuthorization.rawValue), Int(LunaCommand.requestAuthorization.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Authorization\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.setWifiConnectionInfo.rawValue):
            return ProtocolWireDescriptor(
                opcodeCode: code,
                label: "Luna SetWifiConnectionInfo (Redacted)",
                subKey: subKey,
                isHeartbeat: true
            )
        case Int(LunaCommand.setWifiMode.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna SetWifiMode\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.setAvailableWifi.rawValue):
            return ProtocolWireDescriptor(
                opcodeCode: code,
                label: "Luna SetAvailableWifi (Redacted)",
                subKey: subKey
            )
        case Int(LunaCommand.getCameraParamsJSON.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Get Camera Params JSON\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.phoneInfo.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna PhoneInfo\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.gimbalControl.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Gimbal Control\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.openTracking.rawValue), Int(LunaCommand.cancelTracking.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Tracking Control\(optSuffix)", subKey: subKey)
        case Int(LunaCommand.encryptionCapabilities.rawValue), Int(LunaCommand.keyExchange.rawValue):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Encryption Handshake\(optSuffix)", subKey: subKey)
        case 8195:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Battery Push", subKey: subKey, isHeartbeat: true)
        case 8196:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Battery Low Push", subKey: subKey)
        case 8198:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Storage Card Update Push", subKey: subKey)
        case 8201:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Capture Stopped Push", subKey: subKey)
        case 8208:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Capture Status Push", subKey: subKey)
        case Int(LunaProtocol.cameraWiFiStartedCode):
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Camera Wi-Fi Started Push", subKey: subKey)
        case Int(LunaProtocol.stationJoinResultCode):
            return ProtocolWireDescriptor(
                opcodeCode: code,
                label: "Luna CameraWifiConnectionResult (Redacted)",
                subKey: subKey
            )
        case 8302:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Gimbal Status Push", subKey: subKey)
        case 8308:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna Screen Battery Push", subKey: subKey, isHeartbeat: true)
        default:
            return ProtocolWireDescriptor(opcodeCode: code, label: "Luna UCD2 cmd \(commandCode)\(optSuffix)", subKey: subKey)
        }
    }

    private static func djiParam8ELabel(_ pid: UInt16) -> String? {
        switch pid {
        case 0x0008: "EIS Stabilization"
        case 0x0009: "FOV / Stabilization"
        case 0x000A: "Voice Control"
        case 0x000E: "Voice Language"
        case 0x000F: "Auto ISO Limit"
        case 0x0018: "Loop Duration (RO)"
        case 0x0020: "Audio Channel"
        case 0x0034: "Auto Shutter Max"
        case 0x003B: "Focus Tracking"
        case 0x0044: "Aperture Strategy"
        case 0x004C: "Vocal Boost"
        case 0x004D: "Auto Aperture Range"
        default: nil
        }
    }

    private static func lunaOptionLabel(_ optionID: Int) -> String? {
        switch optionID {
        case 11: "Battery"
        case 15: "Serial"
        case 20: "Storage"
        case 30: "Firmware"
        case 36: "Wi-Fi Credentials"
        case 37: "Wi-Fi Channel List"
        case 40: "Photo Sub-Mode"
        case 41: "Video Sub-Mode"
        case 43: "Wi-Fi / Auth Secret"
        case 48: "Device Model"
        case 176: "Storage List"
        case 180: "Screen Battery"
        default: nil
        }
    }

    /// Extracts the ASCII topic name from real DJI `0x00/0x99` pushes using OpenCine's
    /// `SubscribePush.parse` (2-byte LE name length at offsets 13–14, ASCII name at offset 15).
    private static func extractNamedPropertyTopic(from payload: [UInt8]) -> String? {
        if let parsed = SubscribePush.parse(payload), !parsed.name.isEmpty {
            return parsed.name
        }
        return nil
    }

    /// Extracts the 16-bit LE PID from DJI `0x02/0x8E` GET/SET requests and replies.
    private static func extractParam8EPID(flags: UInt8, payload: [UInt8]) -> UInt16? {
        let isReply = (flags & 0x80) != 0
        if isReply {
            // GET reply: `00 00 01 <pidLo> <pidHi> <valLen> <val...>`
            if payload.count >= 5, payload[0] == 0x00, payload[1] == 0x00, payload[2] >= 0x01 {
                return UInt16(payload[3]) | (UInt16(payload[4]) << 8)
            }
            return nil
        }
        // GET request: `00 01 <pidLo> <pidHi>` ; SET request: `01 01 <pidLo> <pidHi> <len> <val...>`
        if payload.count >= 4, (payload[0] == 0x00 || payload[0] == 0x01), payload[1] >= 0x01 {
            return UInt16(payload[2]) | (UInt16(payload[3]) << 8)
        }
        return nil
    }
}

// MARK: - Pre-Buffer Secret & GPS Redactor

/// Redacts sensitive credential and GPS frames BEFORE buffering so secrets never sit in RAM.
public enum ProtocolWireRedactor {
    /// DJI `0x07/*` command IDs carrying pairing PINs, Wi-Fi passwords, station-join credentials,
    /// or raw station pairing identities.
    public static let redactedDJISet07Commands: Set<UInt8> = [0x07, 0x0E, 0x45, 0x46, 0x47]
    /// Insta360 Luna sensitive Wi-Fi / auth option IDs (`36`, `37`, `43`).
    public static let redactedLunaOptionIDs: Set<Int> = [36, 37, 43]
    /// Insta360 Luna credential-bearing command and notification codes:
    /// `112` (`SetWifiConnectionInfo`), `215` (`SetAvailableWifi`), and `8232`
    /// (`CameraWifiConnectionResult`, which echoes the Wi-Fi password).
    public static let redactedLunaCommandCodes: Set<Int> = [
        Int(LunaCommand.setWifiConnectionInfo.rawValue),
        Int(LunaCommand.setAvailableWifi.rawValue),
        Int(LunaProtocol.stationJoinResultCode),
    ]

    public static func shouldRedact(_ event: ProtocolWireRawEvent) -> Bool {
        switch event.family {
        case .djiDUML:
            if event.cmdSet == 0x07, let cmdId = event.cmdId, redactedDJISet07Commands.contains(cmdId) {
                return true
            }
            // Also guard DJI `0x00/0x99` named-property pushes carrying sensitive credential or
            // GPS/location topic names or payload values before buffering.
            if event.cmdSet == 0x00, event.cmdId == 0x99 {
                if let parsed = SubscribePush.parse(event.payload) {
                    if isSensitiveTopicOrText(parsed.name) || containsSensitiveASCII(parsed.value) {
                        return true
                    }
                } else if containsSensitiveASCII(event.payload) {
                    return true
                }
            }
            return false

        case .insta360CE80:
            if event.ce80Characteristic == .ce82 {
                if event.payload.count >= 4,
                   event.payload[0] == Insta360CE80Protocol.remoteToCameraMagic[0],
                   event.payload[1] == Insta360CE80Protocol.remoteToCameraMagic[1],
                   event.payload[2] == Insta360CE80Protocol.remoteToCameraMagic[2],
                   event.payload[3] == Insta360CE80Protocol.gpsPayloadCommandType
                {
                    return true
                }
                if event.payload.count >= 3, event.payload[2] == Insta360CE80Protocol.gpsPayloadCommandType {
                    return true
                }
            }
            if containsNMEASentence(event.payload) {
                return true
            }
            return false

        case .insta360Luna:
            if let cmd = event.lunaCommandCode {
                if redactedLunaCommandCodes.contains(cmd) {
                    return true
                }
                // Fail closed: `getOptions` (8) and `setOptions` (7) can carry Wi-Fi credentials
                // in option 36/37/43. When option metadata is absent, redact before buffering.
                if (cmd == Int(LunaCommand.getOptions.rawValue) || cmd == Int(LunaCommand.setOptions.rawValue)),
                   event.lunaOptionIDs.isEmpty
                {
                    return true
                }
            }
            if event.lunaOptionIDs.contains(where: { redactedLunaOptionIDs.contains($0) }) {
                return true
            }
            return false
        }
    }

    public static func redactionPlaceholder(originalLength: Int) -> String {
        "<REDACTED len=\(max(0, originalLength))>"
    }

    private static let sensitiveTopicTokens: [String] = [
        "password",
        "passcode",
        "psk",
        "secret",
        "wifi",
        "ssid",
        "gps",
        "location",
        "coord",
        "latitude",
        "longitude",
    ]

    private static func isSensitiveTopicOrText(_ text: String) -> Bool {
        let lower = text.lowercased()
        if sensitiveTopicTokens.contains(where: { lower.contains($0) }) {
            return true
        }
        return SessionLogStore.redactSensitiveContent(text) != text
    }

    private static func containsSensitiveASCII(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return false }
        if containsNMEASentence(bytes) {
            return true
        }
        let printable = bytes.map { ($0 >= 0x20 && $0 <= 0x7E) ? $0 : 0x20 }
        guard let text = String(bytes: printable, encoding: .ascii) else { return false }
        return SessionLogStore.redactSensitiveContent(text) != text
    }

    private static func containsNMEASentence(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 6 else { return false }
        let markers: [[UInt8]] = [
            Array("$GPRMC".utf8),
            Array("$GPGGA".utf8),
            Array("$GNRMC".utf8),
            Array("$GNGGA".utf8),
        ]
        for marker in markers {
            if bytes.containsSubsequence(marker) {
                return true
            }
        }
        return false
    }
}

private extension Array where Element == UInt8 {
    func containsSubsequence(_ pattern: [UInt8]) -> Bool {
        guard !pattern.isEmpty, count >= pattern.count else { return false }
        let limit = count - pattern.count
        for i in 0...limit {
            var matched = true
            for j in 0..<pattern.count where self[i + j] != pattern[j] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }
}

// MARK: - Buffered Frame Record

/// Immutable, pre-redacted wire frame stored inside `ProtocolInspectorStore`.
public struct ProtocolWireFrame: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let id: UInt64
    public let timestamp: Date
    public let cameraID: UUID
    public let cameraName: String
    public let family: ProtocolWireFamily
    public let direction: ProtocolWireDirection
    public let opcodeCode: String
    public let label: String
    public let subKey: String?
    public let sequenceNumber: UInt16?
    public let flags: UInt8?
    public let sender: UInt8?
    public let receiver: UInt8?
    public let isHeartbeat: Bool
    public let isRedacted: Bool
    public let originalPayloadLength: Int
    public let payloadBytes: [UInt8]
    public let isPayloadTruncated: Bool
    public let changedByteIndices: Set<Int>

    public var displayHex: String {
        if isRedacted {
            return ProtocolWireRedactor.redactionPlaceholder(originalLength: originalPayloadLength)
        }
        if payloadBytes.isEmpty {
            return "(empty)"
        }
        let formatted = payloadBytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        return isPayloadTruncated ? "\(formatted) … (\(originalPayloadLength) B)" : formatted
    }

    public func matches(
        cameraID filterCameraID: UUID?,
        direction directionFilter: ProtocolWireDirectionFilter,
        hideHeartbeats: Bool,
        query: String
    ) -> Bool {
        if let filterCameraID, cameraID != filterCameraID {
            return false
        }
        guard directionFilter.matches(direction) else {
            return false
        }
        if hideHeartbeats && isHeartbeat {
            return false
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let compactOpcode = opcodeCode.replacingOccurrences(of: "0x", with: "")
        let compactQuery = trimmed.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        return opcodeCode.localizedCaseInsensitiveContains(trimmed)
            || compactOpcode.localizedCaseInsensitiveContains(compactQuery)
            || label.localizedCaseInsensitiveContains(trimmed)
            || (subKey?.localizedCaseInsensitiveContains(trimmed) ?? false)
            || cameraName.localizedCaseInsensitiveContains(trimmed)
            || family.label.localizedCaseInsensitiveContains(trimmed)
    }
}

// MARK: - Strictly Read-Only Throttled Protocol Inspector Store

/// Opt-in, strictly read-only live protocol inspector store.
///
/// Design invariants:
/// - **Zero show-time overhead:** `isEnabled` defaults to `false`; `makeWireTap()` returns `nil`
///   when disabled so sessions perform zero allocations and zero `@Observable` writes.
/// - **Strictly read-only:** Never exposes any frame send, replay, or injection API.
/// - **Pre-buffer redaction:** Sensitive credentials and GPS NMEA frames are stripped to
///   `<REDACTED len=N>` before entering the ring buffer.
/// - **Bounded memory & throttled UI:** Fixed circular ring buffer (`250...500` frames, default
///   `400`) and coalesced `<= 4 Hz` (`250 ms`) UI snapshot updates with Pause/Resume support.
@MainActor
@Observable
public final class ProtocolInspectorStore {
    public static let minCapacity = 250
    public static let maxCapacity = 500
    public static let defaultCapacity = 400
    public static let defaultFlushInterval: Duration = .milliseconds(250)
    public static let maxStoredPayloadBytes = 256

    public private(set) var isEnabled: Bool = false
    public private(set) var isPaused: Bool = false
    public private(set) var visibleFrames: [ProtocolWireFrame] = []

    @ObservationIgnored public let capacity: Int
    @ObservationIgnored private let flushInterval: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let onVisibleFramesPublished: (@MainActor () -> Void)?

    @ObservationIgnored private var ringSlots: [ProtocolWireFrame?] = []
    @ObservationIgnored private var ringHead: Int = 0
    @ObservationIgnored private var ringCount: Int = 0
    @ObservationIgnored private var nextID: UInt64 = 0
    @ObservationIgnored private var lastUnredactedPayloads: [DiffBucketKey: [UInt8]] = [:]
    @ObservationIgnored private var pendingFlushTask: Task<Void, Never>?
    @ObservationIgnored private var hasPendingChanges: Bool = false

    private struct DiffBucketKey: Hashable {
        let cameraID: UUID
        let family: ProtocolWireFamily
        let direction: ProtocolWireDirection
        let diffKey: String
    }

    public var bufferedFrameCount: Int { ringCount }

    public init(
        capacity: Int = ProtocolInspectorStore.defaultCapacity,
        flushInterval: Duration = ProtocolInspectorStore.defaultFlushInterval,
        // Named `hostSleep(for:)` avoids Swift 6.2 cross-module closure-literal async default crash.
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        onVisibleFramesPublished: (@MainActor () -> Void)? = nil
    ) {
        self.capacity = min(max(capacity, Self.minCapacity), Self.maxCapacity)
        self.flushInterval = max(flushInterval, .milliseconds(250))
        self.sleep = sleep
        self.onVisibleFramesPublished = onVisibleFramesPublished
    }

    deinit {
        pendingFlushTask?.cancel()
    }

    /// Returns a read-only wire tap closure when enabled, or `nil` when disabled so sessions incur
    /// zero per-frame allocations or overhead during live shows.
    public func makeWireTap() -> ProtocolWireTap? {
        guard isEnabled else { return nil }
        return { [weak self] event in
            self?.record(event)
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            isPaused = false
            clear()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
        } else if hasPendingChanges {
            flushNow()
        }
    }

    public func clear() {
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        hasPendingChanges = false
        ringSlots.removeAll(keepingCapacity: false)
        ringHead = 0
        ringCount = 0
        lastUnredactedPayloads.removeAll(keepingCapacity: false)
        if !visibleFrames.isEmpty {
            visibleFrames = []
        }
    }

    public func record(_ event: ProtocolWireRawEvent) {
        guard isEnabled else { return }

        let descriptor = ProtocolLookupTable.describe(event)
        let redacted = ProtocolWireRedactor.shouldRedact(event)
        let originalLen = event.payload.count

        let storedBytes: [UInt8]
        let truncated: Bool
        let changedIndices: Set<Int>

        if redacted {
            storedBytes = []
            truncated = false
            changedIndices = []
        } else {
            if originalLen > Self.maxStoredPayloadBytes {
                storedBytes = Array(event.payload.prefix(Self.maxStoredPayloadBytes))
                truncated = true
            } else {
                storedBytes = event.payload
                truncated = false
            }

            let bucket = DiffBucketKey(
                cameraID: event.cameraID,
                family: event.family,
                direction: event.direction,
                diffKey: descriptor.diffKey
            )
            if let previous = lastUnredactedPayloads[bucket] {
                changedIndices = Self.diffByteIndices(previous: previous, current: storedBytes)
            } else {
                changedIndices = []
            }
            if lastUnredactedPayloads.count >= 256, lastUnredactedPayloads[bucket] == nil {
                lastUnredactedPayloads.removeAll(keepingCapacity: true)
            }
            lastUnredactedPayloads[bucket] = storedBytes
        }

        nextID &+= 1
        let safeCameraName = SessionLogStore.redactSensitiveContent(event.cameraName)
        let safeLabel: String
        let safeSubKey: String?
        if redacted, event.family == .djiDUML, event.cmdSet == 0x00, event.cmdId == 0x99 {
            safeLabel = "Named Property (Redacted)"
            safeSubKey = nil
        } else {
            safeLabel = SessionLogStore.redactSensitiveContent(descriptor.label)
            safeSubKey = descriptor.subKey.map(SessionLogStore.redactSensitiveContent)
        }
        let frame = ProtocolWireFrame(
            id: nextID,
            timestamp: event.timestamp,
            cameraID: event.cameraID,
            cameraName: safeCameraName,
            family: event.family,
            direction: event.direction,
            opcodeCode: descriptor.opcodeCode,
            label: safeLabel,
            subKey: safeSubKey,
            sequenceNumber: event.sequenceNumber,
            flags: event.flags,
            sender: event.sender,
            receiver: event.receiver,
            isHeartbeat: descriptor.isHeartbeat,
            isRedacted: redacted,
            originalPayloadLength: originalLen,
            payloadBytes: storedBytes,
            isPayloadTruncated: truncated,
            changedByteIndices: changedIndices
        )

        appendToRing(frame)
        hasPendingChanges = true
        scheduleThrottledFlushIfNeeded()
    }

    /// Publishes any buffered changes immediately (honoring `isPaused`).
    public func flushNow() {
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        guard !isPaused else { return }
        guard hasPendingChanges else { return }
        hasPendingChanges = false
        visibleFrames = snapshotRing()
        onVisibleFramesPublished?()
    }

    public func filteredFrames(
        cameraID: UUID? = nil,
        direction: ProtocolWireDirectionFilter = .all,
        hideHeartbeats: Bool = false,
        query: String = ""
    ) -> [ProtocolWireFrame] {
        visibleFrames.filter {
            $0.matches(
                cameraID: cameraID,
                direction: direction,
                hideHeartbeats: hideHeartbeats,
                query: query
            )
        }
    }

    /// Exports filtered frames as sanitized JSON Lines (`.jsonl`), running every line through
    /// `SessionLogStore.redactSensitiveContent(_:)`.
    public func exportJSONL(
        cameraID: UUID? = nil,
        direction: ProtocolWireDirectionFilter = .all,
        hideHeartbeats: Bool = false,
        query: String = ""
    ) -> String {
        let frames = filteredFrames(
            cameraID: cameraID,
            direction: direction,
            hideHeartbeats: hideHeartbeats,
            query: query
        )
        return Self.exportJSONL(frames: frames)
    }

    /// Exports an immutable snapshot of frames as sanitized JSON Lines (`.jsonl`).
    nonisolated public static func exportJSONL(frames: [ProtocolWireFrame]) -> String {
        guard !frames.isEmpty else { return "" }

        struct ExportRow: Encodable {
            let id: UInt64
            let timestampUTC: String
            let camera: String
            let protocolFamily: String
            let direction: String
            let opcode: String
            let label: String
            let subKey: String?
            let seq: UInt16?
            let flags: String?
            let len: Int
            let redacted: Bool
            let hex: String
            let changedBytes: [Int]
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        lines.reserveCapacity(frames.count)

        for frame in frames {
            // Sanitize individual string fields BEFORE JSON encoding so redaction regexes can never
            // consume JSON structural delimiters (for example a camera nickname ending in `secret=`).
            let row = ExportRow(
                id: frame.id,
                timestampUTC: ShowTakeISO8601Codec.formatFractional(frame.timestamp),
                camera: SessionLogStore.redactSensitiveContent(frame.cameraName),
                protocolFamily: frame.family.rawValue,
                direction: frame.direction.rawValue,
                opcode: SessionLogStore.redactSensitiveContent(frame.opcodeCode),
                label: SessionLogStore.redactSensitiveContent(frame.label),
                subKey: frame.subKey.map(SessionLogStore.redactSensitiveContent),
                seq: frame.sequenceNumber,
                flags: frame.flags.map { String(format: "0x%02X", $0) },
                len: frame.originalPayloadLength,
                redacted: frame.isRedacted,
                hex: SessionLogStore.redactSensitiveContent(frame.displayHex),
                changedBytes: frame.changedByteIndices.sorted()
            )
            if let data = try? encoder.encode(row),
               let encodedLine = String(data: data, encoding: .utf8)
            {
                lines.append(encodedLine)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports filtered frames as sanitized human-readable plain text, running every line through
    /// `SessionLogStore.redactSensitiveContent(_:)`.
    public func exportPlainText(
        cameraID: UUID? = nil,
        direction: ProtocolWireDirectionFilter = .all,
        hideHeartbeats: Bool = false,
        query: String = ""
    ) -> String {
        let frames = filteredFrames(
            cameraID: cameraID,
            direction: direction,
            hideHeartbeats: hideHeartbeats,
            query: query
        )
        return Self.exportPlainText(frames: frames)
    }

    /// Exports an immutable snapshot of frames as sanitized plain text.
    nonisolated public static func exportPlainText(frames: [ProtocolWireFrame]) -> String {
        guard !frames.isEmpty else {
            return "StageCam Protocol Inspector (no matching frames)\n"
        }

        var lines: [String] = []
        lines.reserveCapacity(frames.count)
        for frame in frames {
            let ts = ShowTakeISO8601Codec.formatFractional(frame.timestamp)
            let seqPart = frame.sequenceNumber.map { " seq=\($0)" } ?? ""
            let diffPart = frame.changedByteIndices.isEmpty
                ? ""
                : " diff=[\(frame.changedByteIndices.sorted().map(String.init).joined(separator: ","))]"
            let rawLine = "\(ts) [\(frame.cameraName)] \(frame.direction.label) \(frame.opcodeCode) (\(frame.label))\(seqPart) len=\(frame.originalPayloadLength)\(diffPart) | \(frame.displayHex)"
            lines.append(SessionLogStore.redactSensitiveContent(rawLine))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Private Ring Buffer & Throttling

    private func appendToRing(_ frame: ProtocolWireFrame) {
        if ringSlots.count < capacity {
            if ringHead == 0 {
                ringSlots.append(frame)
                ringCount += 1
                return
            }
            let ordered = snapshotRing()
            ringSlots = ordered.map(Optional.some)
            ringHead = 0
            if ringSlots.count < capacity {
                ringSlots.append(frame)
                ringCount = ringSlots.count
                return
            }
        }
        if ringCount < capacity {
            let tail = (ringHead + ringCount) % capacity
            ringSlots[tail] = frame
            ringCount += 1
        } else {
            ringSlots[ringHead] = frame
            ringHead = (ringHead + 1) % capacity
        }
    }

    private func snapshotRing() -> [ProtocolWireFrame] {
        guard ringCount > 0 else { return [] }
        var result: [ProtocolWireFrame] = []
        result.reserveCapacity(ringCount)
        for offset in 0..<ringCount {
            let index = (ringHead + offset) % ringSlots.count
            if let item = ringSlots[index] {
                result.append(item)
            }
        }
        return result
    }

    private func scheduleThrottledFlushIfNeeded() {
        guard !isPaused, pendingFlushTask == nil else { return }
        let delay = flushInterval
        let sleepFn = sleep
        pendingFlushTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingFlushTask = nil
            guard !self.isPaused, self.hasPendingChanges else { return }
            self.hasPendingChanges = false
            self.visibleFrames = self.snapshotRing()
            self.onVisibleFramesPublished?()
        }
    }

    private static func diffByteIndices(previous: [UInt8], current: [UInt8]) -> Set<Int> {
        var changed: Set<Int> = []
        let common = min(previous.count, current.count)
        for i in 0..<common where previous[i] != current[i] {
            changed.insert(i)
        }
        if current.count > common {
            for i in common..<current.count {
                changed.insert(i)
            }
        }
        return changed
    }
}
