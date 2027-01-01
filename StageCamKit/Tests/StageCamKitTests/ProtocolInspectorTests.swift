import Foundation
import Insta360Apple
import Insta360Protocol
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@Suite("Protocol Inspector (Read-Only Live Wire Visualizer #151)")
struct ProtocolInspectorTests {
    // MARK: - Preferences & Zero-Overhead Default

    @Test("ControllerPreferences.protocolInspectorEnabled defaults false and decodes legacy JSON safely")
    func preferenceDefaultsFalseAndBackwardCompatible() throws {
        let defaults = ControllerPreferences()
        #expect(defaults.protocolInspectorEnabled == false)

        // Legacy show-kit preferences JSON without `protocolInspectorEnabled` must decode as false.
        let legacyJSON = Data(#"{"lowBatteryWarningPercent":25,"lowBatteryCriticalPercent":15}"#.utf8)
        let decoded = try JSONDecoder().decode(ControllerPreferences.self, from: legacyJSON)
        #expect(decoded.protocolInspectorEnabled == false)

        // Round-trip when explicitly opted in.
        var enabled = ControllerPreferences()
        enabled.protocolInspectorEnabled = true
        let encoded = try JSONEncoder().encode(enabled)
        let roundTripped = try JSONDecoder().decode(ControllerPreferences.self, from: encoded)
        #expect(roundTripped.protocolInspectorEnabled == true)
    }

    @Test("ProtocolInspectorStore starts disabled with nil tap and zero allocations/records while disabled")
    @MainActor
    func disabledStoreProvidesNilTapAndCapturesNothing() {
        let store = ProtocolInspectorStore(capacity: 300)
        #expect(store.isEnabled == false)
        #expect(store.makeWireTap() == nil)
        #expect(store.bufferedFrameCount == 0)
        #expect(store.visibleFrames.isEmpty)

        // Direct record attempts while disabled are no-ops.
        store.record(
            ProtocolWireRawEvent.dji(
                cameraID: UUID(),
                cameraName: "Pocket 4 Pro",
                direction: .rx,
                cmdSet: 0x02,
                cmdId: 0x80,
                seq: 1,
                flags: 0x00,
                sender: 0x01,
                receiver: 0x02,
                payload: [0x01, 0x02, 0x03]
            )
        )
        #expect(store.bufferedFrameCount == 0)
        #expect(store.visibleFrames.isEmpty)

        // Enabling produces a non-nil tap; disabling immediately clears tap back to nil.
        store.setEnabled(true)
        #expect(store.isEnabled == true)
        #expect(store.makeWireTap() != nil)

        store.setEnabled(false)
        #expect(store.isEnabled == false)
        #expect(store.makeWireTap() == nil)
    }

    // MARK: - Pre-Buffer Secret & GPS Redaction

    @Test("Pre-buffer redaction strips DJI 0x07/0x45 PIN, 0x07/0x0E Wi-Fi password, and station-join credentials before buffering")
    @MainActor
    func redactsDJISecretFramesBeforeBuffering() {
        let store = ProtocolInspectorStore(capacity: 250)
        store.setEnabled(true)
        let cameraID = UUID()

        let pinPayload = Array("PIN-987654".utf8)
        let wifiPayload = Array("SHOW_SSID\0SuperSecretWifiPass123!".utf8)
        let join46Payload = Array("pair_approval_secret_tok".utf8)
        let join47Payload = Array("MyVenue5G\0VenuePassphrase99!".utf8)
        let identity07Payload = Array("SERIAL-SECRET-00112233".utf8)

        let events: [(UInt8, UInt8, [UInt8])] = [
            (0x07, 0x45, pinPayload),
            (0x07, 0x0E, wifiPayload),
            (0x07, 0x46, join46Payload),
            (0x07, 0x47, join47Payload),
            (0x07, 0x07, identity07Payload),
        ]

        for (index, item) in events.enumerated() {
            store.record(
                ProtocolWireRawEvent.dji(
                    cameraID: cameraID,
                    cameraName: "Action 6",
                    direction: .tx,
                    cmdSet: item.0,
                    cmdId: item.1,
                    seq: UInt16(index + 1),
                    flags: 0x40,
                    sender: 0x02,
                    receiver: 0x01,
                    payload: item.2
                )
            )
        }
        store.flushNow()

        #expect(store.visibleFrames.count == events.count)
        for (frame, expected) in zip(store.visibleFrames, events) {
            #expect(frame.isRedacted == true)
            #expect(frame.payloadBytes.isEmpty)
            #expect(frame.originalPayloadLength == expected.2.count)
            #expect(frame.displayHex == "<REDACTED len=\(expected.2.count)>")
            #expect(frame.changedByteIndices.isEmpty)
        }

        // DJI 0x00/0x99 sensitive property topics or secret payload assignments redact pre-buffer.
        let sensitiveTopicPayload = SubscribePush.pack(
            name: "wifi_password_info",
            value: Array("password=HiddenPushSecret99".utf8)
        )
        store.record(
            ProtocolWireRawEvent.dji(
                cameraID: cameraID,
                cameraName: "Action 6",
                direction: .rx,
                cmdSet: 0x00,
                cmdId: 0x99,
                seq: 99,
                flags: 0x00,
                sender: 0x01,
                receiver: 0x02,
                payload: sensitiveTopicPayload
            )
        )
        store.flushNow()

        let redacted99 = store.visibleFrames.last
        #expect(redacted99?.isRedacted == true)
        #expect(redacted99?.payloadBytes.isEmpty == true)
        #expect(redacted99?.subKey == nil)
        #expect(redacted99?.label == "Named Property (Redacted)")

        let jsonl = store.exportJSONL()
        let plain = store.exportPlainText()
        for secret in ["PIN-987654", "SuperSecretWifiPass123!", "VenuePassphrase99!", "SERIAL-SECRET-00112233", "pair_approval_secret_tok", "HiddenPushSecret99", "wifi_password_info"] {
            #expect(!jsonl.contains(secret))
            #expect(!plain.contains(secret))
        }
        #expect(jsonl.contains("<REDACTED len=\(pinPayload.count)>"))
        #expect(plain.contains("<REDACTED len=\(wifiPayload.count)>"))
    }

    @Test("Pre-buffer redaction strips Luna cmd 112, 215, notif 8232, options 36/37/43, and Insta360 CE82 0x83 GPS NMEA before buffering")
    @MainActor
    func redactsInsta360LunaAndGPSFramesBeforeBuffering() throws {
        let store = ProtocolInspectorStore(capacity: 250)
        store.setEnabled(true)
        let cameraID = UUID()

        let keepAliveReq = try LunaProtocol.stationKeepAliveRequest(ssid: "Backstage5G", password: "LunaSecretPassword!")
        let availableWiFiReq = try LunaProtocol.stationRememberRequest(ssid: "Backstage5G", password: "AvailWifiPassword99!")
        let joinResultEcho = Array("Backstage5G EchoedJoinPass42!".utf8)
        let lunaOpt36 = Array("Opt36WifiKey!".utf8)
        let lunaOpt37 = Array("Opt37Passphrase!".utf8)
        let lunaOpt43 = Array("Opt43AuthToken!".utf8)
        let gpsNMEA = Array("$GPRMC,123519,A,3746.4940,N,12225.1640,W,000.0,000.0,230394,,,A*6C".utf8)
        let ce82GPSPacket: [UInt8] = [0xFC, 0xEF, 0xFE, 0x83, 0x02, UInt8(gpsNMEA.count)] + gpsNMEA

        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .tx,
                commandCode: Int(keepAliveReq.wireCode),
                optionIDs: [],
                payload: Array(keepAliveReq.body)
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .tx,
                commandCode: Int(availableWiFiReq.wireCode),
                optionIDs: [],
                payload: Array(availableWiFiReq.body)
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .rx,
                commandCode: Int(LunaProtocol.stationJoinResultCode),
                optionIDs: [],
                payload: joinResultEcho
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .tx,
                commandCode: Int(LunaCommand.setOptions.rawValue),
                optionIDs: [36],
                payload: lunaOpt36
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .rx,
                commandCode: Int(LunaCommand.getOptions.rawValue),
                optionIDs: [37],
                payload: lunaOpt37
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .tx,
                commandCode: Int(LunaCommand.setOptions.rawValue),
                optionIDs: [43],
                payload: lunaOpt43
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360CE80(
                cameraID: cameraID,
                cameraName: "GO 3S",
                characteristic: .ce82,
                direction: .tx,
                payload: ce82GPSPacket
            )
        )
        // Luna getOptions (8) / setOptions (7) with missing optionIDs MUST fail closed and redact.
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .rx,
                commandCode: Int(LunaCommand.getOptions.rawValue),
                optionIDs: [],
                payload: Array("OpaqueGetOptionsWifiPass99!".utf8)
            )
        )
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .tx,
                commandCode: Int(LunaCommand.setOptions.rawValue),
                optionIDs: [],
                payload: Array("OpaqueSetOptionsWifiPass88!".utf8)
            )
        )
        store.flushNow()

        #expect(store.visibleFrames.count == 9)
        for frame in store.visibleFrames {
            #expect(frame.isRedacted == true)
            #expect(frame.payloadBytes.isEmpty)
            #expect(frame.displayHex == "<REDACTED len=\(frame.originalPayloadLength)>")
            #expect(frame.changedByteIndices.isEmpty)
        }

        // Explicit non-sensitive Luna getOptions (e.g., [11, 20] Battery/Storage) remains unredacted.
        store.record(
            ProtocolWireRawEvent.insta360Luna(
                cameraID: cameraID,
                cameraName: "Luna Ultra",
                direction: .rx,
                commandCode: Int(LunaCommand.getOptions.rawValue),
                optionIDs: [11, 20],
                payload: [0x08, 0x64]
            )
        )
        store.flushNow()
        #expect(store.visibleFrames.last?.isRedacted == false)
        #expect(store.visibleFrames.last?.payloadBytes == [0x08, 0x64])

        let jsonl = store.exportJSONL()
        let plain = store.exportPlainText()
        for leak in ["LunaSecretPassword!", "AvailWifiPassword99!", "EchoedJoinPass42!", "OpaqueGetOptionsWifiPass99!", "OpaqueSetOptionsWifiPass88!", "Opt36WifiKey!", "Opt37Passphrase!", "Opt43AuthToken!", "3746.4940", "12225.1640", "$GPRMC"] {
            #expect(!jsonl.contains(leak))
            #expect(!plain.contains(leak))
        }
    }

    @Test("Export sanitizes residual secrets/coordinates per field and emits strictly valid parseable JSONL")
    @MainActor
    func exportRunsThroughSessionLogStoreRedactor() throws {
        let store = ProtocolInspectorStore(capacity: 250)
        store.setEnabled(true)

        // Include a nickname ending in `secret=` so regex-after-JSON-encoding would corrupt JSON syntax
        // if fields weren't sanitized individually before encoding.
        store.record(
            ProtocolWireRawEvent.dji(
                cameraID: UUID(),
                cameraName: "Cam password=TopSecret123 lat=37.7749 lon=-122.4194",
                direction: .rx,
                cmdSet: 0x02,
                cmdId: 0x80,
                seq: 7,
                flags: 0x00,
                sender: 0x01,
                receiver: 0x02,
                payload: [0x01, 0x00, 0x00, 0x00]
            )
        )
        store.record(
            ProtocolWireRawEvent.dji(
                cameraID: UUID(),
                cameraName: "EdgeCam secret=",
                direction: .tx,
                cmdSet: 0x09,
                cmdId: 0xA8,
                seq: nil,
                flags: 0x40,
                sender: 0x02,
                receiver: 0x08,
                payload: [0x01]
            )
        )
        store.flushNow()

        let jsonl = store.exportJSONL()
        let plain = store.exportPlainText()
        #expect(!jsonl.contains("TopSecret123"))
        #expect(!plain.contains("TopSecret123"))
        #expect(!jsonl.contains("37.7749"))
        #expect(!plain.contains("-122.4194"))
        #expect(jsonl.contains("[REDACTED]"))
        #expect(plain.contains("[REDACTED]"))

        // Every JSONL line MUST parse as a valid JSON object.
        let lines = jsonl.split(separator: "\n", omittingEmptySubsequences: true)
        try #require(lines.count == 2)
        for line in lines {
            let parsed = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(parsed != nil)
        }
    }

    // MARK: - Curated Lookup Table (DJI DUML, 0x00/0x99 topics, 0x02/0x8E PIDs, Insta360 CE81/CE82/UCD2)

    @Test("Curated lookup table decodes real OpenCine DJI opcodes, SubscribePush 0x00/0x99 topics, and 0x02/0x8E PIDs")
    func curatedDJILookupDecodesOpcodesTopicsAndPIDs() throws {
        let recStart = Commands.recordStart()
        let recDesc = ProtocolLookupTable.describeDJI(
            cmdSet: recStart.cmdSet,
            cmdId: recStart.cmdId,
            flags: recStart.flags,
            payload: recStart.payload
        )
        #expect(recDesc.opcodeCode == "0x02/0x02")
        #expect(recDesc.label.localizedCaseInsensitiveContains("Record"))

        let shutter = Commands.shootPhoto()
        let shutterDesc = ProtocolLookupTable.describeDJI(
            cmdSet: shutter.cmdSet,
            cmdId: shutter.cmdId,
            flags: shutter.flags,
            payload: shutter.payload
        )
        #expect(shutterDesc.opcodeCode == "0x02/0x01")
        #expect(shutterDesc.label.localizedCaseInsensitiveContains("Shutter"))

        let stick = Commands.gimbalStick(axis0: 1024, axis1: 1024)
        let stickDesc = ProtocolLookupTable.describeDJI(
            cmdSet: stick.cmdSet,
            cmdId: stick.cmdId,
            flags: stick.flags,
            payload: stick.payload
        )
        #expect(stickDesc.opcodeCode == "0x04/0x01")
        #expect(stickDesc.label.localizedCaseInsensitiveContains("Virtual Stick"))

        let timed = try #require(Commands.gimbalTimedTarget(yawDeg: 10, nativePitchDeg: 0, duration: 1.0))
        let timedDesc = ProtocolLookupTable.describeDJI(
            cmdSet: timed.cmdSet,
            cmdId: timed.cmdId,
            flags: timed.flags,
            payload: timed.payload
        )
        #expect(timedDesc.opcodeCode == "0x04/0x14")
        #expect(timedDesc.label.localizedCaseInsensitiveContains("Timed Target"))

        // 0x04/0x4C decodes payload actions accurately (recenter, flip, direction lock, reply)
        let recenter = Commands.gimbalRecenter()
        let recenterDesc = ProtocolLookupTable.describeDJI(cmdSet: recenter.cmdSet, cmdId: recenter.cmdId, flags: recenter.flags, payload: recenter.payload)
        #expect(recenterDesc.label == "Gimbal Recenter")
        let flip = Commands.gimbalFlip()
        let flipDesc = ProtocolLookupTable.describeDJI(cmdSet: flip.cmdSet, cmdId: flip.cmdId, flags: flip.flags, payload: flip.payload)
        #expect(flipDesc.label.localizedCaseInsensitiveContains("Flip"))
        let lock = Commands.gimbalDirectionLock()
        let lockDesc = ProtocolLookupTable.describeDJI(cmdSet: lock.cmdSet, cmdId: lock.cmdId, flags: lock.flags, payload: lock.payload)
        #expect(lockDesc.label == "Gimbal Direction Lock")
        let reply4C = ProtocolLookupTable.describeDJI(cmdSet: 0x04, cmdId: 0x4C, flags: 0x80, payload: [0x00])
        #expect(reply4C.label == "Gimbal Mode / Action")

        let status = ProtocolLookupTable.describeDJI(
            cmdSet: 0x02,
            cmdId: 0x80,
            flags: 0x00,
            payload: [0x01, 0x00]
        )
        #expect(status.opcodeCode == "0x02/0x80")
        #expect(status.label.localizedCaseInsensitiveContains("Recording"))
        #expect(status.isHeartbeat == false)

        // Heartbeats: 0x00/0x01 and 0x04/0x05
        let ping = ProtocolLookupTable.describeDJI(cmdSet: 0x00, cmdId: 0x01, flags: 0x00, payload: [])
        #expect(ping.isHeartbeat == true)
        let gimbalHB = ProtocolLookupTable.describeDJI(cmdSet: 0x04, cmdId: 0x05, flags: 0x00, payload: [0x00, 0x00])
        #expect(gimbalHB.isHeartbeat == true)

        // Real OpenCine SubscribePush.pack 0x00/0x99 wire layout (2-byte LE name length @13..14, name @15)
        let topicPayload = SubscribePush.pack(name: "cam_audio_status_v2", value: [0x01, 0x00, 0x05])
        let namedProp = ProtocolLookupTable.describeDJI(cmdSet: 0x00, cmdId: 0x99, flags: 0x40, payload: topicPayload)
        #expect(namedProp.opcodeCode == "0x00/0x99")
        #expect(namedProp.subKey == "cam_audio_status_v2")
        #expect(namedProp.label.contains("cam_audio_status_v2"))

        // 0x02/0x8E GET request for PID 0x000A (Voice Control): `00 01 0A 00`
        let vcGet = ProtocolLookupTable.describeDJI(cmdSet: 0x02, cmdId: 0x8E, flags: 0x40, payload: [0x00, 0x01, 0x0A, 0x00])
        #expect(vcGet.subKey == "0x000A")
        #expect(vcGet.label.localizedCaseInsensitiveContains("Voice Control"))

        // 0x02/0x8E GET reply for PID 0x004D (Auto Aperture Range): `00 00 01 4D 00 07 ...`
        let apReply = ProtocolLookupTable.describeDJI(
            cmdSet: 0x02,
            cmdId: 0x8E,
            flags: 0xC0,
            payload: [0x00, 0x00, 0x01, 0x4D, 0x00, 0x07, 0x00, 0x00, 0x00, 0xC8, 0x00, 0x90, 0x01]
        )
        #expect(apReply.subKey == "0x004D")
        #expect(apReply.label.localizedCaseInsensitiveContains("Aperture"))
    }

    @Test("Audio DSP labels distinguish GET, SET and replies without claiming gain or success")
    func audioDSPLabels() {
        func label(_ id: UInt8, _ flags: UInt8, _ payload: [UInt8]) -> String {
            ProtocolLookupTable.describeDJI(cmdSet: 0x02, cmdId: id, flags: flags, payload: payload).label
        }
        #expect(label(0xA0, 0x40, []) == "Audio DSP GET")
        for size in [26, 27] {
            let blob = [UInt8](repeating: 0, count: size)
            #expect(label(0xA0, 0xC0, [0] + blob) == "Audio DSP GET reply")
            #expect(label(0x9F, 0x40, blob) == "Audio DSP SET")
        }
        #expect(label(0x9F, 0x80, [0xE0]) == "Audio DSP SET reply")
        #expect(label(0x9F, 0xC0, [0]) == "Audio DSP SET reply")
        #expect(label(0x9F, 0x00, []) == "Audio DSP")
    }

    @Test("Curated lookup table matches OpenCine LunaCommand, Luna options, and Insta360 CE81/CE82 frames")
    func curatedInsta360LookupDecodesCE81CE82AndLuna() {
        // CE81 heartbeat (0x02)
        let ce81HB = ProtocolLookupTable.describeInsta360CE80(
            characteristic: .ce81,
            payload: [0xFE, 0xEF, 0xFE, 0x02, 0x00]
        )
        #expect(ce81HB.opcodeCode == "CE81/0x02")
        #expect(ce81HB.isHeartbeat == true)

        // CE81 display status (0x10)
        let ce81Display = ProtocolLookupTable.describeInsta360CE80(
            characteristic: .ce81,
            payload: [0xFE, 0xEF, 0xFE, 0x10, 0x01, 0x41]
        )
        #expect(ce81Display.opcodeCode == "CE81/0x10")
        #expect(ce81Display.label.localizedCaseInsensitiveContains("Display"))
        #expect(ce81Display.isHeartbeat == false)

        // Real CE82 shutter toggle packet (`FC EF FE 86 <seq> 03 01 02 00`)
        let ce82Shutter = ProtocolLookupTable.describeInsta360CE80(
            characteristic: .ce82,
            payload: Array(Insta360CE80Protocol.shutterTogglePacket(sequence: 2))
        )
        #expect(ce82Shutter.opcodeCode == "CE82/0x86")
        #expect(ce82Shutter.label.localizedCaseInsensitiveContains("Shutter"))

        // Verify exact OpenCine LunaCommand & option alignments
        let startLive = ProtocolLookupTable.describeInsta360Luna(commandCode: Int(LunaCommand.startLive.rawValue), optionIDs: [])
        #expect(startLive.label.localizedCaseInsensitiveContains("Start Live"))

        let startCap = ProtocolLookupTable.describeInsta360Luna(commandCode: Int(LunaCommand.startCapture.rawValue), optionIDs: [])
        #expect(startCap.label.localizedCaseInsensitiveContains("Start Capture"))

        let getOpts = ProtocolLookupTable.describeInsta360Luna(
            commandCode: Int(LunaCommand.getOptions.rawValue),
            optionIDs: [15, 30, 176]
        )
        #expect(getOpts.opcodeCode == "UCD2/8")
        #expect(getOpts.label.contains("15:Serial"))
        #expect(getOpts.label.contains("30:Firmware"))
        #expect(getOpts.label.contains("176:Storage List"))

        let fileList = ProtocolLookupTable.describeInsta360Luna(commandCode: Int(LunaCommand.getFileList.rawValue), optionIDs: [])
        #expect(fileList.opcodeCode == "UCD2/13")
        #expect(fileList.label.localizedCaseInsensitiveContains("File List"))

        let lunaNotif = ProtocolLookupTable.describeInsta360Luna(commandCode: 8208, optionIDs: [])
        #expect(lunaNotif.opcodeCode == "UCD2/8208")
        #expect(lunaNotif.label.localizedCaseInsensitiveContains("Capture Status"))
    }

    // MARK: - Ring Buffer Bounding, Throttling, Pause/Resume & Per-Opcode Byte Diffing

    @Test("Ring buffer evicts oldest frames beyond capacity and computes per-opcode/per-topic byte diffs")
    @MainActor
    func ringBufferBoundsAndComputesPerOpcodeByteDiffs() {
        let store = ProtocolInspectorStore(capacity: 250)
        store.setEnabled(true)
        let camA = UUID()

        // Push 270 frames so the oldest 20 are evicted.
        for i in 0..<270 {
            store.record(
                ProtocolWireRawEvent.dji(
                    cameraID: camA,
                    cameraName: "Pocket 3",
                    direction: .rx,
                    cmdSet: 0x02,
                    cmdId: 0x80,
                    seq: UInt16(i),
                    flags: 0x00,
                    sender: 0x01,
                    receiver: 0x02,
                    payload: [0x01, UInt8(i & 0xFF), 0x10, 0x20]
                )
            )
        }
        store.flushNow()

        #expect(store.bufferedFrameCount == 250)
        #expect(store.visibleFrames.count == 250)
        #expect(store.visibleFrames.first?.sequenceNumber == 20)
        #expect(store.visibleFrames.last?.sequenceNumber == 269)
        // Byte 1 changed from previous 0x02/0x80 frame; bytes 0, 2, 3 stayed unchanged.
        #expect(store.visibleFrames.last?.changedByteIndices == Set([1]))

        // Verify 0x00/0x99 diffs are isolated per real OpenCine SubscribePush topic name.
        let audio1 = SubscribePush.pack(name: "cam_audio_status_v2", value: [0x01, 0x02, 0x03])
        let video1 = SubscribePush.pack(name: "cam_video_param_v2", value: [0xFF, 0xFE, 0xFD])
        let audio2 = SubscribePush.pack(name: "cam_audio_status_v2", value: [0x01, 0x99, 0x03])

        store.record(.dji(cameraID: camA, cameraName: "Pocket 3", direction: .rx, cmdSet: 0x00, cmdId: 0x99, seq: 300, flags: 0x00, sender: 0x01, receiver: 0x02, payload: audio1))
        store.record(.dji(cameraID: camA, cameraName: "Pocket 3", direction: .rx, cmdSet: 0x00, cmdId: 0x99, seq: 301, flags: 0x00, sender: 0x01, receiver: 0x02, payload: video1))
        store.record(.dji(cameraID: camA, cameraName: "Pocket 3", direction: .rx, cmdSet: 0x00, cmdId: 0x99, seq: 302, flags: 0x00, sender: 0x01, receiver: 0x02, payload: audio2))
        store.flushNow()

        let latestAudio = store.visibleFrames.last
        // Only the single changed value byte inside `audio2` should be highlighted (never diffed against `video1`).
        #expect(latestAudio?.subKey == "cam_audio_status_v2")
        #expect(latestAudio?.changedByteIndices.count == 1)
        if let changedIdx = latestAudio?.changedByteIndices.first {
            #expect(audio2[changedIdx] == 0x99)
            #expect(audio1[changedIdx] == 0x02)
        }
    }

    @Test("Throttled UI flush coalesces rapid bursts (<= 4 Hz) and Pause freezes visibleFrames until Resume")
    @MainActor
    func throttleCoalescesAndPauseFreezesVisibleSnapshot() async throws {
        final class SleepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var sleepContinuations: [CheckedContinuation<Void, Error>] = []
            private var sleeperArrivedContinuations: [CheckedContinuation<Void, Never>] = []
            private var sleeperCount = 0
            private var released = false

            func wait() async throws {
                try await withCheckedThrowingContinuation { cont in
                    let toNotify: [CheckedContinuation<Void, Never>] = lock.withLock {
                        if released {
                            cont.resume()
                            return []
                        }
                        sleeperCount += 1
                        sleepContinuations.append(cont)
                        let waiters = sleeperArrivedContinuations
                        sleeperArrivedContinuations.removeAll()
                        return waiters
                    }
                    for waiter in toNotify {
                        waiter.resume()
                    }
                }
            }

            func waitForSleeper() async {
                await withCheckedContinuation { cont in
                    let alreadyWaiting = lock.withLock { () -> Bool in
                        if sleeperCount > 0 {
                            return true
                        }
                        sleeperArrivedContinuations.append(cont)
                        return false
                    }
                    if alreadyWaiting {
                        cont.resume()
                    }
                }
            }

            func releaseAll() {
                let toResume = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                    released = true
                    let items = sleepContinuations
                    sleepContinuations.removeAll()
                    return items
                }
                for cont in toResume {
                    cont.resume()
                }
            }
        }

        let gate = SleepGate()
        var publishCount = 0
        var publishContinuation: CheckedContinuation<Void, Never>?
        let store = ProtocolInspectorStore(
            capacity: 250,
            flushInterval: .milliseconds(250),
            sleep: { _ in try await gate.wait() },
            onVisibleFramesPublished: {
                publishCount += 1
                if let cont = publishContinuation {
                    publishContinuation = nil
                    cont.resume()
                }
            }
        )
        store.setEnabled(true)
        let camID = UUID()

        for i in 0..<25 {
            store.record(
                .dji(
                    cameraID: camID,
                    cameraName: "Action 6",
                    direction: .rx,
                    cmdSet: 0x02,
                    cmdId: 0x80,
                    seq: UInt16(i),
                    flags: 0x00,
                    sender: 0x01,
                    receiver: 0x02,
                    payload: [0x01, UInt8(i)]
                )
            )
        }
        // Deterministically wait until the single coalesced throttle Task enters `sleep`.
        await gate.waitForSleeper()
        #expect(publishCount == 0)

        // Release the throttle window and await the exact MainActor publish callback.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            publishContinuation = cont
            gate.releaseAll()
        }
        #expect(publishCount == 1)
        #expect(store.visibleFrames.count == 25)

        // Pause freezes visibleFrames even as new frames arrive in the ring buffer.
        store.setPaused(true)
        store.record(
            .dji(
                cameraID: camID,
                cameraName: "Action 6",
                direction: .tx,
                cmdSet: 0x02,
                cmdId: 0x02,
                seq: 99,
                flags: 0x40,
                sender: 0x02,
                receiver: 0x01,
                payload: [0x01]
            )
        )
        store.flushNow()
        #expect(store.visibleFrames.count == 25)
        #expect(store.bufferedFrameCount == 26)

        // Resuming immediately publishes the latest buffered snapshot.
        store.setPaused(false)
        #expect(store.visibleFrames.count == 26)
        #expect(store.visibleFrames.last?.sequenceNumber == 99)
    }

    @Test("Filtering supports camera scoping, direction, Hide Heartbeats, and opcode/topic search")
    @MainActor
    func filtersByCameraDirectionHeartbeatAndOpcodeSearch() {
        let store = ProtocolInspectorStore(capacity: 250)
        store.setEnabled(true)
        let camA = UUID()
        let camB = UUID()

        store.record(.dji(cameraID: camA, cameraName: "Pocket 4 Pro", direction: .rx, cmdSet: 0x04, cmdId: 0x05, seq: 1, flags: 0x00, sender: 0x04, receiver: 0x02, payload: [0x00, 0x01]))
        store.record(.dji(cameraID: camA, cameraName: "Pocket 4 Pro", direction: .tx, cmdSet: 0x02, cmdId: 0x8E, seq: 2, flags: 0x40, sender: 0x02, receiver: 0x01, payload: [0x00, 0x01, 0x0A, 0x00]))
        store.record(.dji(cameraID: camA, cameraName: "Pocket 4 Pro", direction: .rx, cmdSet: 0x02, cmdId: 0x80, seq: 3, flags: 0x00, sender: 0x01, receiver: 0x02, payload: [0x01, 0x00]))
        store.record(.dji(cameraID: camB, cameraName: "Action 6", direction: .tx, cmdSet: 0x02, cmdId: 0x8E, seq: 4, flags: 0x40, sender: 0x02, receiver: 0x01, payload: [0x00, 0x01, 0x0A, 0x00]))
        store.flushNow()

        let camAAll = store.filteredFrames(cameraID: camA, direction: .all, hideHeartbeats: false, query: "")
        #expect(camAAll.count == 3)

        let camANoHB = store.filteredFrames(cameraID: camA, direction: .all, hideHeartbeats: true, query: "")
        #expect(camANoHB.count == 2)

        let camATXOnly = store.filteredFrames(cameraID: camA, direction: .tx, hideHeartbeats: true, query: "")
        #expect(camATXOnly.count == 1)
        #expect(camATXOnly.first?.opcodeCode == "0x02/0x8E")

        let byQuery = store.filteredFrames(cameraID: camA, direction: .all, hideHeartbeats: false, query: "Voice Control")
        #expect(byQuery.count == 1)
        #expect(byQuery.first?.subKey == "0x000A")

        // Shorthand opcode search without `0x` prefixes (`02/8E`, `02/80`) matches cleanly.
        let shorthand8E = store.filteredFrames(cameraID: camA, direction: .all, hideHeartbeats: false, query: "02/8E")
        #expect(shorthand8E.count == 1)
        #expect(shorthand8E.first?.opcodeCode == "0x02/0x8E")
    }

    // MARK: - Live Session Tap Integration

    @Test("Insta360GPSRemoteSession invokes wireTap only when non-nil and redacts CE82 0x83 GPS frames pre-buffer")
    @MainActor
    func insta360SessionTapsAndRedactsGPSPreBuffer() async throws {
        final class StubInsta360Transport: Insta360BLEPeripheralTransport {
            var bluetoothState: Insta360BluetoothState = .poweredOn
            var isAdvertising = false
            var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)?
            var sentNotifications: [Data] = []
            func startAdvertising(remoteName: String) { isAdvertising = true }
            func stopAdvertising() { isAdvertising = false }
            func sendNotification(_ data: Data, to centralID: UUID) -> Bool {
                sentNotifications.append(data)
                return true
            }
        }

        let transport = StubInsta360Transport()
        let cam = KitCamera(
            nickname: "GO 3S",
            role: "POV",
            family: .insta360Bluetooth,
            modelName: "Insta360 GO 3S",
            bleAdvertisedName: "GO 3S AB12CD"
        )
        let session = Insta360GPSRemoteSession(camera: cam, transport: transport, logStore: nil)
        let inspector = ProtocolInspectorStore(capacity: 250)

        // Disabled by default -> wireTap is nil.
        #expect(session.wireTap == nil)

        // Enable and attach tap.
        inspector.setEnabled(true)
        session.wireTap = inspector.makeWireTap()
        session.isGPSInjectionEnabled = true

        await session.connect()
        let centralID = UUID()
        // Unverified pre-binding peer sending a heartbeat BEFORE any identifier MUST NOT be tapped.
        let unverifiedPeer = UUID()
        transport.onEvent?(.receivedCameraWrite(centralID: unverifiedPeer, data: Data([0xFE, 0xEF, 0xFE, 0x02, 0x00, 0x00])))
        // Send CE81 0x07 identifier handshake matching "AB12CD" before subscribing.
        let idHandshake = Data([0xFE, 0xEF, 0xFE, 0x07, 0x00, 0x06] + Array("AB12CD".utf8))
        transport.onEvent?(.receivedCameraWrite(centralID: centralID, data: idHandshake))
        transport.onEvent?(.centralSubscribed(centralID: centralID))

        // Camera sends valid 6-byte CE81 heartbeat (`FE EF FE 02 00 00`).
        transport.onEvent?(.receivedCameraWrite(centralID: centralID, data: Data([0xFE, 0xEF, 0xFE, 0x02, 0x00, 0x00])))
        // Unrelated Bluetooth peer writes MUST be excluded from this camera's capture.
        let rogueCentral = UUID()
        let rogueHandshake = Data([0xFE, 0xEF, 0xFE, 0x07, 0x00, 0x06] + Array("ZZ9999".utf8))
        transport.onEvent?(.receivedCameraWrite(centralID: rogueCentral, data: rogueHandshake))
        transport.onEvent?(.receivedCameraWrite(centralID: rogueCentral, data: Data([0xFE, 0xEF, 0xFE, 0x02, 0x00, 0x00])))

        // Send opt-in GPS fix -> CE82 0x83 frame must be redacted before entering inspector buffer.
        let sample = try #require(
            LocationSample(
                timestampUTC: Date(timeIntervalSince1970: 1_700_000_000),
                latitude: 37.7749,
                longitude: -122.4194,
                horizontalAccuracyMeters: 5
            )
        )
        let sentGPS = session.sendGPSFix(sample)
        #expect(sentGPS == true)

        inspector.flushNow()
        let ce80Frames = inspector.visibleFrames
        try #require(ce80Frames.count == 3)
        #expect(ce80Frames[0].opcodeCode == "CE81/0x07")
        #expect(ce80Frames[1].opcodeCode == "CE81/0x02")
        #expect(ce80Frames[1].isHeartbeat == true)
        #expect(ce80Frames[2].opcodeCode == "CE82/0x83")
        #expect(ce80Frames[2].isRedacted == true)
        #expect(ce80Frames[2].payloadBytes.isEmpty)
        #expect(!inspector.exportJSONL().contains("3746"))
        #expect(!inspector.exportPlainText().contains("12225"))

        // Verify pinned `bleIdentifier` without advertised suffix rejects unrelated peer `0x07` handshakes.
        let pinnedID = UUID()
        let wrongPeerID = UUID()
        let pinnedCam = KitCamera(
            nickname: "Pinned GO 3S",
            role: "POV",
            family: .insta360Bluetooth,
            modelName: "Insta360 GO 3S",
            bleIdentifier: pinnedID
        )
        let pinnedTransport = StubInsta360Transport()
        let pinnedSession = Insta360GPSRemoteSession(camera: pinnedCam, transport: pinnedTransport, logStore: nil)
        let pinnedInspector = ProtocolInspectorStore(capacity: 250)
        pinnedInspector.setEnabled(true)
        pinnedSession.wireTap = pinnedInspector.makeWireTap()
        await pinnedSession.connect()
        pinnedTransport.onEvent?(.receivedCameraWrite(centralID: wrongPeerID, data: idHandshake))
        pinnedInspector.flushNow()
        #expect(pinnedInspector.visibleFrames.isEmpty)
        pinnedSession.disconnect()
    }

    @Test("CameraSessionFactory wires wireTap onto Insta360 CE80 & Luna sessions, and Luna records only real wireFrame events")
    @MainActor
    func factoryWiresInsta360TapsAndLunaUsesRealWireFrames() async throws {
        final class StubInsta360BLE: Insta360BLEPeripheralTransport {
            var bluetoothState: Insta360BluetoothState = .poweredOn
            var isAdvertising = false
            var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)?
            func startAdvertising(remoteName: String) { isAdvertising = true }
            func stopAdvertising() { isAdvertising = false }
            func sendNotification(_ data: Data, to centralID: UUID) -> Bool { true }
        }

        final class StubLunaTransport: Insta360LunaTransport {
            var managesStationKeepAliveInternally = true
            var supportsRawWireCapture = true
            var isControlReady = true
            var connectedModel: LunaModel? = .ultra
            var connectedSerial: String? = "LUNA01"
            var cameraHost = "192.168.8.140"
            var onEvent: (@MainActor (Insta360LunaTransportEvent) -> Void)?
            func connect(
                cameraID: UUID,
                cameraName: String,
                modelName: String,
                route: LunaRoute,
                knownHost: LunaStationHost?
            ) async throws {}
            func sendStartRecording() async -> CameraCommandOutcome { .confirmed }
            func sendStopRecording() async -> CameraCommandOutcome { .confirmed }
            func sendStationKeepAlive(_ request: LunaRequest) async throws {}
            func selectZoomFactor(_ factor: Double) async -> Bool { true }
            func requestKeyframe() async {}
            func restartLive() async throws {}
            func returnToAccessPoint(cameraID: UUID) async throws -> LunaAccessPointReturn { .returned }
            func disconnect() {}
        }

        final class DummyDJITransport: DJIStationTransport {
            func localStationAddress() -> String? { nil }
            func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
            func probeHost(_ host: String) async -> Bool { false }
            func openDatalink(host: String, model: CameraModel, expectedIdentity: Data?, onFrame: @escaping @MainActor (Duml.Frame) -> Void) async throws -> any DJIDatalinkHandle {
                throw DJIStationError.cameraNotFoundOnNetwork
            }
            func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
            func stopBLEScan() {}
            func commissionToStation(camera: DJIDiscoveredCamera, ssid: String, password: String, excludingHosts: Set<String>, progress: @escaping @MainActor (String) -> Void) async throws -> DJICommissionResult {
                throw DJIStationError.cameraNotFoundOnNetwork
            }
            func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { false }
        }

        let store = StageControllerStore(
            transport: DummyDJITransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(preferences: ControllerPreferences(protocolInspectorEnabled: true))),
            secrets: InMemorySecretStore(),
            activityLog: SessionLogStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("proto-luna-\(UUID().uuidString).log"))
        )

        let go3s = KitCamera(nickname: "GO 3S", family: .insta360Bluetooth, modelName: "Insta360 GO 3S")
        let ce80Session = store.sessionFactory.makeInsta360GPSRemoteSession(
            for: go3s,
            transport: StubInsta360BLE(),
            isCurrentSession: { _, _ in true },
            onCameraUpdated: { _ in }
        )
        #expect(ce80Session.wireTap != nil)

        let lunaCam = KitCamera(nickname: "Luna Ultra", family: .insta360Luna, modelName: "Insta360 Luna Ultra")
        let lunaTransport = StubLunaTransport()
        let lunaSession = store.sessionFactory.makeInsta360LunaSession(
            for: lunaCam,
            transport: lunaTransport,
            isCurrentSession: { _, _ in true },
            onCameraUpdated: { _ in }
        )
        #expect(lunaSession.wireTap != nil)
        await lunaSession.connect()

        // Decoded telemetry events MUST NOT fabricate synthetic wire bytes.
        lunaTransport.onEvent?(.deviceTelemetry(Insta360LunaDeviceTelemetry(frameRate: 30)))
        store.protocolInspector.flushNow()
        #expect(store.protocolInspector.visibleFrames.isEmpty)

        // Real transport `.wireFrame` events ARE recorded faithfully (and redacted when sensitive).
        lunaTransport.onEvent?(
            .wireFrame(direction: .rx, commandCode: Int(LunaCommand.captureStatus.rawValue), optionIDs: [], payload: [0x08, 0x01])
        )
        lunaTransport.onEvent?(
            .wireFrame(direction: .rx, commandCode: Int(LunaProtocol.stationJoinResultCode), optionIDs: [], payload: Array("SecretEchoPass".utf8))
        )
        store.protocolInspector.flushNow()
        let lunaFrames = store.protocolInspector.visibleFrames
        try #require(lunaFrames.count == 2)
        #expect(lunaFrames[0].opcodeCode == "UCD2/15")
        #expect(lunaFrames[0].payloadBytes == [0x08, 0x01])
        #expect(lunaFrames[1].opcodeCode == "UCD2/8232")
        #expect(lunaFrames[1].isRedacted == true)
        #expect(lunaFrames[1].payloadBytes.isEmpty)

        // Toggling protocolInspectorEnabled OFF detaches taps on existing Insta360 CE80 & Luna sessions,
        // and toggling back ON re-attaches them dynamically.
        _ = store.updatePreferences { $0.protocolInspectorEnabled = false }
        #expect(ce80Session.wireTap == nil)
        #expect(lunaSession.wireTap == nil)
        _ = store.updatePreferences { $0.protocolInspectorEnabled = true }
        #expect(ce80Session.wireTap != nil)
        #expect(lunaSession.wireTap != nil)
        lunaSession.disconnect()
    }

    @Test("StageControllerStore toggles wireTap cleanly on DJI sessions and DJIStationSession taps RX/TX frames with pre-buffer redaction")
    @MainActor
    func djiSessionAndStoreIntegrationHonorsZeroOverheadToggle() async throws {
        final class StubDatalink: DJIDatalinkHandle {
            let host = "192.168.8.120"
            let commandOwner = DJICommandOwner()
            var isFlowHealthy = true
            var isClosed = false
            var nextSeq: UInt16 = 1
            var sentFrames: [Duml.Frame] = []
            func send(_ frame: Duml.Frame) -> UInt16? {
                sentFrames.append(frame)
                let seq = nextSeq
                nextSeq &+= 1
                return seq
            }
            func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
                send(frame)
            }
            func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
            func keepalive() {}
            func close() { isClosed = true }
        }

        final class StubDJITransport: DJIStationTransport {
            var onFrame: (@MainActor (Duml.Frame) -> Void)?
            let datalink = StubDatalink()
            func localStationAddress() -> String? { "192.168.8.10" }
            func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { ["192.168.8.120"] }
            func probeHost(_ host: String) async -> Bool { true }
            func openDatalink(
                host: String,
                model: CameraModel,
                expectedIdentity: Data?,
                onFrame: @escaping @MainActor (Duml.Frame) -> Void
            ) async throws -> any DJIDatalinkHandle {
                self.onFrame = onFrame
                return datalink
            }
            func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
            func stopBLEScan() {}
            func commissionToStation(
                camera: DJIDiscoveredCamera,
                ssid: String,
                password: String,
                excludingHosts: Set<String>,
                progress: @escaping @MainActor (String) -> Void
            ) async throws -> DJICommissionResult {
                DJICommissionResult(verifiedHost: "192.168.8.120", stationIdentity: Data([0xAA, 0xBB]))
            }
            func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
        }

        let transport = StubDJITransport()
        let cam = KitCamera(
            nickname: "Action 6",
            role: "Stage Left",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            stationIdentity: Data([0xAA, 0xBB]),
            lastKnownHost: "192.168.8.120"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [cam])),
            secrets: InMemorySecretStore(),
            activityLog: SessionLogStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("proto-test-\(UUID().uuidString).log"))
        )

        let session = try #require(store.sessions[cam.id])
        // Disabled by default -> wireTap MUST be nil.
        #expect(store.protocolInspector.isEnabled == false)
        #expect(session.wireTap == nil)

        await session.connect(explicitHost: "192.168.8.120")
        // Send an RX frame while disabled -> zero frames captured.
        transport.onFrame?(
            Duml.Frame(sender: 0x01, receiver: 0x02, seq: 10, flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: [0x01, 0x00, 0x00])
        )
        store.protocolInspector.flushNow()
        #expect(store.protocolInspector.bufferedFrameCount == 0)

        // Enable Developer Protocol Inspector via preferences -> wireTap attaches live.
        let updated = store.updatePreferences { $0.protocolInspectorEnabled = true }
        #expect(updated == true)
        #expect(store.protocolInspector.isEnabled == true)
        #expect(session.wireTap != nil)

        // RX normal status + RX secret 0x07/0x0E frame + TX media query frame.
        transport.onFrame?(
            Duml.Frame(sender: 0x01, receiver: 0x02, seq: 11, flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: Array(repeating: 0x00, count: 13))
        )
        transport.onFrame?(
            Duml.Frame(sender: 0x01, receiver: 0x02, seq: 12, flags: 0x00, cmdSet: 0x07, cmdId: 0x0E, payload: Array("TopSecretShowPass!".utf8))
        )
        _ = session.sendMediaQueryFrame(
            Duml.Frame(sender: 0x02, receiver: 0x01, seq: 0, flags: 0x40, cmdSet: 0x00, cmdId: 0x26, payload: [0x01, 0x02])
        )
        store.protocolInspector.flushNow()

        let frames = store.protocolInspector.visibleFrames
        #expect(frames.count == 3)
        #expect(frames[0].opcodeCode == "0x02/0x80")
        #expect(frames[0].direction == ProtocolWireDirection.rx)
        #expect(frames[1].opcodeCode == "0x07/0x0E")
        #expect(frames[1].isRedacted == true)
        #expect(frames[1].payloadBytes.isEmpty)
        #expect(frames[2].opcodeCode == "0x00/0x26")
        #expect(frames[2].direction == ProtocolWireDirection.tx)
        #expect(!store.protocolInspector.exportJSONL().contains("TopSecretShowPass!"))

        // Disabling detaches wireTap back to nil and wipes buffered frames.
        _ = store.updatePreferences { $0.protocolInspectorEnabled = false }
        #expect(store.protocolInspector.isEnabled == false)
        #expect(session.wireTap == nil)
        #expect(store.protocolInspector.bufferedFrameCount == 0)
        #expect(store.protocolInspector.visibleFrames.isEmpty)

        session.disconnect()
    }
}
