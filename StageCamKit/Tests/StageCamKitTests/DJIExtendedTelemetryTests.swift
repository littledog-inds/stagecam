import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Captured DJI wire vectors

private enum CapturedDJIVectors {
    /// Captured 27-byte Pocket 4 Pro `0x02/0xA0` Audio DSP blob (Wind NR Off: `@2 = 0x18`,
    /// trailing 27th byte `@26 = 0x01`). Pinned OpenCine slices this to 26 bytes, losing `@26`.
    static let pocket4ProAudioDspWindOff27: [UInt8] = [
        0xC0, 0x04, 0x18, 0x05, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01,
    ]

    /// Captured 27-byte Pocket 4 Pro `0x02/0xA0` Audio DSP blob (Wind NR On / Directional All:
    /// `@2 = 0xDA`, trailing 27th byte `@26 = 0x01`).
    static let pocket4ProAudioDspWindOnAll27: [UInt8] = [
        0xC0, 0x04, 0xDA, 0x05, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01,
    ]

    /// Captured 27-byte Pocket 3 `0x02/0xA0` Audio DSP blob (Wind NR On: `@2 = 0x1A`,
    /// trailing 27th byte `@26 = 0x03`).
    static let pocket3AudioDspWindOn27: [UInt8] = [
        0xC0, 0x04, 0x1A, 0x05, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x03,
    ]

    /// Captured 26-byte Action 6 / Nano baseline Audio DSP blob (`@2 = 0x18`).
    static let action6AudioDspWindOff26: [UInt8] = [
        0xC0, 0x04, 0x18, 0x05, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x02,
    ]

    /// Captured Action 6 `camcap_iso_auto_max` declaring count=5 (`04..08`) followed by stale 6th byte `09`.
    static let action6CamCapIsoAutoMaxWithStaleByte: [UInt8] = [
        0x01, 0x07, 0x00, 0x05, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09,
    ]

    /// Captured Action 6 `timecode_info` 8-byte payload (`18:13:44:09`).
    static let action6TimecodeInfo: [UInt8] = [
        0x00, 0x00, 0x01, 0x12, 0x0D, 0x2C, 0x09, 0x00,
    ]

    /// Captured Action 6 `cam_auto_aperture_range` / `0x004D` 7-byte value (`f/2.0–f/4.0`).
    static let action6AutoApertureRangeF2ToF4: [UInt8] = [
        0x01, 0x00, 0x00, 0xC8, 0x00, 0x90, 0x01,
    ]

    static func makeParam8EReply(pid: UInt16, value: [UInt8]) -> [UInt8] {
        [
            0x00, 0x00, 0x01,
            UInt8(pid & 0xFF), UInt8((pid >> 8) & 0xFF),
            UInt8(value.count),
        ] + value
    }

    static func makeParam8EReplyFrame(pid: UInt16, value: [UInt8], seq: UInt16 = 42) -> Duml.Frame {
        Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: seq,
            flags: Duml.flagResponse,
            cmdSet: 0x02,
            cmdId: 0x8E,
            payload: makeParam8EReply(pid: pid, value: value)
        )
    }

    static func makeRSDK1D02Frame(
        thermalByte: UInt8,
        length: Int = 36,
        sender: UInt8 = 0x01,
        receiver: UInt8 = 0x02,
        flags: UInt8 = 0x00,
        seq: UInt16 = 7
    ) -> Duml.Frame {
        // Use literal wire constants (cmdSet 0x1D, cmdId 0x02, offset 30) independent of production
        // constants, with distinct non-zero adjacent bytes so off-by-one shifts fail immediately.
        var payload = [UInt8](repeating: 0x00, count: max(length, 31))
        payload[29] = 0xAA
        payload[30] = thermalByte
        if payload.count > 31 {
            payload[31] = 0xBB
        }
        return Duml.Frame(
            sender: sender,
            receiver: receiver,
            seq: seq,
            flags: flags,
            cmdSet: 0x1D,
            cmdId: 0x02,
            payload: payload
        )
    }
}

// MARK: - Audio DSP Blob Codec Tests

@Suite("DJI Audio DSP Blob Codec (26 B vs 27 B)")
struct DJIAudioDspBlobCodecTests {
    @Test("Preserves exact 27-byte Pocket 4 Pro wind off/on blobs where OpenCine truncates to 26 bytes")
    func preserves27BytePocket4ProBlobs() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let windOffReply = [0x00] + CapturedDJIVectors.pocket4ProAudioDspWindOff27
        let windOnReply = [0x00] + CapturedDJIVectors.pocket4ProAudioDspWindOnAll27

        // Confirm the pinned OpenCine truncation bug we are fixing.
        let truncatedByOpenCine = AudioDspBlob.blob(fromGetReply: windOffReply)
        #expect(truncatedByOpenCine?.count == 26)

        // Our length-preserving codec retains all 27 bytes including @26.
        let decodedOff = DJIAudioDspBlobCodec.decode(fromGetReply: windOffReply)
        #expect(decodedOff?.count == 27)
        #expect(decodedOff?.bytes == CapturedDJIVectors.pocket4ProAudioDspWindOff27)
        #expect(decodedOff?.bytes[26] == 0x01)
        #expect(decodedOff?.windNoiseReduction == .off)
        #expect(decodedOff?.directionalAudio == nil)

        let decodedOn = DJIAudioDspBlobCodec.decode(fromGetReply: windOnReply)
        #expect(decodedOn?.count == 27)
        #expect(decodedOn?.bytes == CapturedDJIVectors.pocket4ProAudioDspWindOnAll27)
        #expect(decodedOn?.windNoiseReduction == .on)
        #expect(decodedOn?.directionalAudio == .all)

        // Patch wind on from off -> flips @2 to 0x1A while preserving all 26 other bytes including @26.
        guard let decodedOff else {
            Issue.record("Expected valid 27-byte wind-off blob")
            return
        }
        let patchedWindOn = DJIAudioDspBlobCodec.patchWind(decodedOff, wind: .on, model: pocket4Pro)
        guard case .patched(let windOnBlob) = patchedWindOn else {
            Issue.record("Expected qualified 27-byte Pocket 4 Pro wind patch to succeed")
            return
        }
        #expect(windOnBlob.count == 27)
        #expect(windOnBlob.byte2 == WindNoiseReduction.on.rawValue)
        #expect(Array(windOnBlob.bytes[0..<2]) == Array(decodedOff.bytes[0..<2]))
        #expect(Array(windOnBlob.bytes[3..<27]) == Array(decodedOff.bytes[3..<27]))
        #expect(windOnBlob.bytes[26] == 0x01)

        // Encode 0x02/0x9F SET frame with full 27-byte payload.
        let setFrame = DJIAudioDspBlobCodec.encodeSetFrame(windOnBlob, model: pocket4Pro, seq: 99)
        #expect(setFrame?.cmdSet == 0x02)
        #expect(setFrame?.cmdId == 0x9F)
        #expect(setFrame?.seq == 99)
        #expect(setFrame?.payload == windOnBlob.bytes)
        #expect(setFrame?.payload.count == 27)

        // Patching wind .on on an existing directional blob keeps directional byte (0xDA).
        guard let decodedOn else {
            Issue.record("Expected valid 27-byte wind-on directional blob")
            return
        }
        let keptDirectional = DJIAudioDspBlobCodec.patchWind(decodedOn, wind: .on, model: pocket4Pro)
        #expect(keptDirectional.blob?.byte2 == DirectionalAudio.all.rawValue)
        #expect(keptDirectional.blob?.count == 27)

        // Patch directional to Front (0x3A) preserving trailing byte @26.
        let patchedFront = DJIAudioDspBlobCodec.patchDirectional(decodedOff, directional: .front, model: pocket4Pro)
        #expect(patchedFront.blob?.count == 27)
        #expect(patchedFront.blob?.byte2 == DirectionalAudio.front.rawValue)
        #expect(patchedFront.blob?.bytes[26] == 0x01)
    }

    @Test("Preserves exact 27-byte Pocket 3 blob and applies to CameraStatus without truncating")
    func preserves27BytePocket3Blob() {
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let replyFrame = Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 12,
            flags: Duml.flagResponse,
            cmdSet: 0x02,
            cmdId: 0xA0,
            payload: [0x00] + CapturedDJIVectors.pocket3AudioDspWindOn27
        )

        let decoded = DJIAudioDspBlobCodec.decode(frame: replyFrame)
        #expect(decoded?.count == 27)
        #expect(decoded?.bytes[26] == 0x03)
        #expect(decoded?.windNoiseReduction == .on)

        guard let decoded else {
            Issue.record("Expected valid 27-byte Pocket 3 blob")
            return
        }
        let patchedOff = DJIAudioDspBlobCodec.patchWind(decoded, wind: .off, model: pocket3)
        #expect(patchedOff.blob?.count == 27)
        #expect(patchedOff.blob?.byte2 == WindNoiseReduction.off.rawValue)
        #expect(patchedOff.blob?.bytes[26] == 0x03)

        var status = CameraStatus()
        DJIAudioDspBlobCodec.apply(decoded, to: &status)
        #expect(status.audioDspBlob?.count == 27)
        #expect(status.audioDspBlob?[26] == 0x03)
        #expect(status.windNR == .on)
    }

    @Test("Preserves 26-byte Pocket 4 / Action 6 / Nano blobs and refuses directional writes on non-Pocket bodies")
    func preserves26ByteAction6AndBlocksDirectional() {
        let pocket4 = CameraModel.resolve(modelId: 0x0021, name: "Osmo Pocket 4")
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let nano = CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")
        let reply = [0x00] + CapturedDJIVectors.action6AudioDspWindOff26

        let decoded = DJIAudioDspBlobCodec.decode(fromGetReply: reply)
        #expect(decoded?.count == 26)
        #expect(decoded?.bytes[25] == 0x02)

        guard let decoded else {
            Issue.record("Expected valid 26-byte Action 6 blob")
            return
        }
        let windOnAction6 = DJIAudioDspBlobCodec.patchWind(decoded, wind: .on, model: action6)
        #expect(windOnAction6.blob?.count == 26)
        #expect(windOnAction6.blob?.byte2 == WindNoiseReduction.on.rawValue)
        #expect(windOnAction6.blob?.bytes[25] == 0x02)

        let windOnNano = DJIAudioDspBlobCodec.patchWind(decoded, wind: .on, model: nano)
        #expect(windOnNano.blob?.count == 26)

        // Qualified 26-byte Pocket 4 permits both wind and directional writes.
        let dirPocket4 = DJIAudioDspBlobCodec.patchDirectional(decoded, directional: .frontAndBack, model: pocket4)
        #expect(dirPocket4.blob?.count == 26)
        #expect(dirPocket4.blob?.byte2 == DirectionalAudio.frontAndBack.rawValue)

        // Directional audio is Pocket-only.
        let dirAction6 = DJIAudioDspBlobCodec.patchDirectional(decoded, directional: .front, model: action6)
        #expect(dirAction6.blob == nil)
        #expect(dirAction6.refusalReason != nil)
    }

    @Test("Refuses unsafe mutation on unverified Pocket models, unknown byte-2 encodings, truncated blobs, drones, and unknown models")
    func refusesUnsafeMutations() {
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let unverifiedPocket2 = CameraModel.resolve(modelId: nil, name: "Osmo Pocket 2")
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let action5Pro = CameraModel.resolve(modelId: 0x0015, name: "Osmo Action 5 Pro")
        let drone = CameraModel.resolve(modelId: 0x0070, name: "Mavic 3")

        guard let blob26 = DJIAudioDspBlob(bytes: CapturedDJIVectors.action6AudioDspWindOff26),
              let blob27 = DJIAudioDspBlob(bytes: CapturedDJIVectors.pocket4ProAudioDspWindOff27)
        else {
            Issue.record("Expected fixture blobs to initialize")
            return
        }

        // Unverified Pocket-family model ("Osmo Pocket 2") MUST be refused despite .pocket family.
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob26, model: unverifiedPocket2).isQualified)
        #expect(DJIAudioDspBlobCodec.patchWind(blob26, wind: .on, model: unverifiedPocket2).blob == nil)
        #expect(DJIAudioDspBlobCodec.patchDirectional(blob26, directional: .front, model: unverifiedPocket2).blob == nil)
        #expect(DJIAudioDspBlobCodec.encodeSetFrame(blob26, model: unverifiedPocket2) == nil)

        // Unknown byte @2 encoding (0xFF) decodes losslessly for read-only diagnostics, yet refuses mutation.
        var unknownAt2Bytes = CapturedDJIVectors.pocket3AudioDspWindOn27
        unknownAt2Bytes[2] = 0xFF
        let decodedUnknownAt2 = DJIAudioDspBlobCodec.decode(fromGetReply: [0x00] + unknownAt2Bytes)
        #expect(decodedUnknownAt2?.count == 27)
        #expect(decodedUnknownAt2?.byte2 == 0xFF)
        #expect(decodedUnknownAt2?.windNoiseReduction == nil)
        if let decodedUnknownAt2 {
            #expect(!DJIAudioDspBlobCodec.qualification(for: decodedUnknownAt2, model: pocket3).isQualified)
            #expect(DJIAudioDspBlobCodec.patchWind(decodedUnknownAt2, wind: .on, model: pocket3).blob == nil)
            #expect(DJIAudioDspBlobCodec.patchDirectional(decodedUnknownAt2, directional: .all, model: pocket3).blob == nil)
            #expect(DJIAudioDspBlobCodec.encodeSetFrame(decodedUnknownAt2, model: pocket3) == nil)
        }

        // Truncated 26-byte blob MUST be refused on Pocket 3 & Pocket 4 Pro.
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob26, model: pocket3).isQualified)
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob26, model: pocket4Pro).isQualified)
        #expect(DJIAudioDspBlobCodec.patchWind(blob26, wind: .on, model: pocket4Pro).blob == nil)
        #expect(DJIAudioDspBlobCodec.encodeSetFrame(blob26, model: pocket4Pro) == nil)

        // 27-byte blob MUST be refused on 26-byte Action 6.
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob27, model: action6).isQualified)
        #expect(DJIAudioDspBlobCodec.encodeSetFrame(blob27, model: action6) == nil)

        // Unknown / nil model, unqualified Action 5 Pro, and drones MUST be refused.
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob27, model: nil).isQualified)
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob26, model: action5Pro).isQualified)
        #expect(!DJIAudioDspBlobCodec.qualification(for: blob26, model: drone).isQualified)

        // Longer 28-byte blob is decoded losslessly for read-only inspection, yet refused for unsafe write.
        let reply28 = [0x00] + CapturedDJIVectors.pocket4ProAudioDspWindOff27 + [0xEE]
        let decoded28 = DJIAudioDspBlobCodec.decode(fromGetReply: reply28)
        #expect(decoded28?.count == 28)
        #expect(decoded28?.bytes[27] == 0xEE)
        if let decoded28 {
            #expect(!DJIAudioDspBlobCodec.qualification(for: decoded28, model: pocket4Pro).isQualified)
            #expect(DJIAudioDspBlobCodec.encodeSetFrame(decoded28, model: pocket4Pro) == nil)
        }

        // Non-zero status, truncated < 26 B, oversized > 64 B, and non-reply frames return nil.
        #expect(DJIAudioDspBlobCodec.decode(fromGetReply: []) == nil)
        #expect(DJIAudioDspBlobCodec.decode(fromGetReply: [0xDF] + CapturedDJIVectors.pocket4ProAudioDspWindOff27) == nil)
        #expect(DJIAudioDspBlobCodec.decode(fromGetReply: [0x00] + [UInt8](repeating: 0, count: 25)) == nil)
        #expect(DJIAudioDspBlobCodec.decode(fromGetReply: [0x00] + [UInt8](repeating: 0, count: 65)) == nil)

        let nonReplyFrame = Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 1,
            flags: Duml.flagRequest,
            cmdSet: 0x02,
            cmdId: 0xA0,
            payload: [0x00] + CapturedDJIVectors.pocket4ProAudioDspWindOff27
        )
        #expect(DJIAudioDspBlobCodec.decode(frame: nonReplyFrame) == nil)
    }
}

// MARK: - 0x00/0x99 Named Property Codec Tests

@Suite("DJI 0x00/0x99 Named Property Codec & Push ACK")
struct DJINamedPropertyCodecTests {
    @Test("Strictly slices camcap_iso_auto_max to declared count=5 and discards stale 6th byte 0x09")
    func camCapIsoAutoMaxRespectsLogicalCount() {
        let parsed = DJINamedPropertyCodec.parseIsoAutoMax(
            CapturedDJIVectors.action6CamCapIsoAutoMaxWithStaleByte
        )
        #expect(parsed != nil)
        #expect(parsed?.envelopeVersion == 0x01)
        #expect(parsed?.declaredCount == 5)
        #expect(parsed?.limits == [.max800, .max1600, .max3200, .max6400, .max12800])
        #expect(parsed?.baseISO == nil)
        #expect(parsed?.staleTrailingBytes == [0x09])

        // D-Log2 empty list (01 01 00 00) -> 0 entries, no stale bytes.
        let empty = DJINamedPropertyCodec.parseIsoAutoMax([0x01, 0x01, 0x00, 0x00])
        #expect(empty?.declaredCount == 0)
        #expect(empty?.limits == [])
        #expect(empty?.staleTrailingBytes == [])

        // Pocket 4 Pro 0x02 envelope with base ISO + extra stale trailing bytes past base.
        let p4pWithStale: [UInt8] = [
            0x02, 0x09, 0x00, // innerLen = 9 (1 + 4 + 2 + 2 stale)
            0x04,             // count = 4
            0x04, 0x05, 0x06, 0x07, // 800..6400
            0x90, 0x01,       // base = 400
            0xAA, 0xBB,       // stale trailing bytes
        ]
        let parsedV2 = DJINamedPropertyCodec.parseIsoAutoMax(p4pWithStale)
        #expect(parsedV2?.envelopeVersion == 0x02)
        #expect(parsedV2?.declaredCount == 4)
        #expect(parsedV2?.limits == [.max800, .max1600, .max3200, .max6400])
        #expect(parsedV2?.baseISO == 400)
        #expect(parsedV2?.staleTrailingBytes == [0xAA, 0xBB])

        // Version 2 envelope with zero entries is invalid (no-Auto uses version 1: 01 01 00 00).
        #expect(DJINamedPropertyCodec.parseIsoAutoMax([0x02, 0x03, 0x00, 0x00, 0x64, 0x00]) == nil)
    }

    @Test("Strictly slices camcap_aperture (u16-LE count) and camcap_aperture_ctrl_strategy past trailing stale bytes")
    func camCapApertureAndStrategyRespectLogicalCount() {
        // camcap_aperture: 01 | innerLen=10 (0A 00) | count=3 (03 00) | f/2.0 (C8 00), f/2.8 (18 01), f/4.0 (90 01) | stale (F4 01)
        let apertureBlob: [UInt8] = [
            0x01, 0x0A, 0x00,
            0x03, 0x00,
            0xC8, 0x00,
            0x18, 0x01,
            0x90, 0x01,
            0xF4, 0x01,
        ]
        let decodedAperture = DJINamedPropertyCodec.parseApertureCapability(apertureBlob)
        #expect(decodedAperture?.declaredCount == 3)
        #expect(decodedAperture?.fNumberHundredths == [200, 280, 400])
        #expect(decodedAperture?.staleTrailingBytes == [0xF4, 0x01])

        // camcap_aperture_ctrl_strategy with Manual's trailing stale bytes (03 04).
        let strategyBlob: [UInt8] = [0x01, 0x04, 0x00, 0x01, 0x00, 0x03, 0x04]
        let rawList = DJINamedPropertyCodec.parseCapabilityList(strategyBlob)
        #expect(rawList?.declaredCount == 1)
        #expect(rawList?.entries == [[0x00]])
        #expect(rawList?.staleTrailingBytes == [0x03, 0x04])
        #expect(DJINamedPropertyCodec.parseApertureStrategies(strategyBlob) == [.f2])

        // Reject malformed/truncated capability payloads.
        #expect(DJINamedPropertyCodec.parseCapabilityList([0x01, 0x05, 0x00, 0x05, 0x01]) == nil)
        #expect(DJINamedPropertyCodec.parseCapabilityList([0x01, 0x02, 0x00, 0x03, 0x01]) == nil)
        #expect(DJINamedPropertyCodec.parseCapabilityList([0x02, 0x02, 0x00, 0x01, 0x01]) == nil)
        #expect(DJINamedPropertyCodec.parseCapabilityList([0x01, 0x01, 0x00, 0x01], countWidth: .uint16LE) == nil)
    }

    @Test("Detects flags 0x40 request-style 0x00/0x99 pushes and builds exact 0xC0 [0x00] ACK")
    func requestStylePushDetectionAndAck() {
        let pushPayload = SubscribePush.pack(
            name: "camcap_iso_auto_max",
            value: CapturedDJIVectors.action6CamCapIsoAutoMaxWithStaleByte,
            idx: 0x69DF
        )
        let requestPush = Duml.Frame(
            sender: 0x28, // DM368 (id=1, type=8)
            receiver: Duml.senderApp,
            seq: 0x1234,
            flags: Duml.flagRequest, // 0x40
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: pushPayload
        )

        let parsed = DJINamedPropertyCodec.parsePush(frame: requestPush)
        #expect(parsed?.name == "camcap_iso_auto_max")
        #expect(parsed?.value == CapturedDJIVectors.action6CamCapIsoAutoMaxWithStaleByte)
        #expect(parsed?.requiresAck == true)
        #expect(DJINamedPropertyCodec.requiresPushAck(requestPush))

        let ack = DJINamedPropertyCodec.makePushAck(for: requestPush)
        #expect(ack == Duml.Frame(
            sender: 0x02,
            receiver: 0x28,
            seq: 0x1234,
            flags: 0xC0,
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: [0x00]
        ))

        // Fire-and-forget notify (flags 0x00) still parses, but MUST NOT generate an ACK.
        let notifyPush = Duml.Frame(
            sender: 0x28,
            receiver: Duml.senderApp,
            seq: 0x1235,
            flags: Duml.flagNotify, // 0x00
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: pushPayload
        )
        let parsedNotify = DJINamedPropertyCodec.parsePush(frame: notifyPush)
        #expect(parsedNotify?.name == "camcap_iso_auto_max")
        #expect(parsedNotify?.requiresAck == false)
        #expect(!DJINamedPropertyCodec.requiresPushAck(notifyPush))
        #expect(DJINamedPropertyCodec.makePushAck(for: notifyPush) == nil)

        // App-originated outbound subscribe request (02 02, sender 0x02, flags 0x40) MUST NOT ACK.
        let outboundSubscribe = Commands.subscribe(key: "timecode_info", subId: 0x69DF, seq: 5)
        #expect(DJINamedPropertyCodec.parsePush(frame: outboundSubscribe) == nil)
        #expect(!DJINamedPropertyCodec.requiresPushAck(outboundSubscribe))
        #expect(DJINamedPropertyCodec.makePushAck(for: outboundSubscribe) == nil)

        // Isolate each header guard using the SAME valid `02 06` pushPayload:
        // 1. Sender == app (0x02)
        let appSenderPush = Duml.Frame(
            sender: Duml.senderApp, receiver: Duml.senderApp, seq: 10,
            flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x99, payload: pushPayload
        )
        #expect(DJINamedPropertyCodec.parsePush(frame: appSenderPush) == nil)
        #expect(DJINamedPropertyCodec.makePushAck(for: appSenderPush) == nil)

        // 2. Receiver != app (e.g. camera 0x01)
        let misdirectedPush = Duml.Frame(
            sender: 0x28, receiver: Duml.rxCamera, seq: 11,
            flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x99, payload: pushPayload
        )
        #expect(DJINamedPropertyCodec.parsePush(frame: misdirectedPush) == nil)
        #expect(DJINamedPropertyCodec.makePushAck(for: misdirectedPush) == nil)

        // 3. Disallowed flags (0xC0 response, 0x80 ack80, 0xA0 unknown)
        for badFlags: UInt8 in [Duml.flagResponse, Duml.flagAck80, 0xA0] {
            let badFlagsFrame = Duml.Frame(
                sender: 0x28, receiver: Duml.senderApp, seq: 12,
                flags: badFlags, cmdSet: 0x00, cmdId: 0x99, payload: pushPayload
            )
            #expect(DJINamedPropertyCodec.parsePush(frame: badFlagsFrame) == nil)
            #expect(DJINamedPropertyCodec.makePushAck(for: badFlagsFrame) == nil)
        }

        // 4. Malformed envelope length at bytes 11..12 (zeroed or overflowing payload.count)
        var zeroedEnvelope = pushPayload
        zeroedEnvelope[11] = 0x00
        zeroedEnvelope[12] = 0x00
        let zeroedEnvelopeFrame = Duml.Frame(
            sender: 0x28, receiver: Duml.senderApp, seq: 13,
            flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x99, payload: zeroedEnvelope
        )
        #expect(DJINamedPropertyCodec.parsePush(frame: zeroedEnvelopeFrame) == nil)
        #expect(DJINamedPropertyCodec.makePushAck(for: zeroedEnvelopeFrame) == nil)

        var oversizedEnvelope = pushPayload
        oversizedEnvelope[11] = 0xFF
        oversizedEnvelope[12] = 0x00
        let oversizedEnvelopeFrame = Duml.Frame(
            sender: 0x28, receiver: Duml.senderApp, seq: 14,
            flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x99, payload: oversizedEnvelope
        )
        #expect(DJINamedPropertyCodec.parsePush(frame: oversizedEnvelopeFrame) == nil)
        #expect(DJINamedPropertyCodec.makePushAck(for: oversizedEnvelopeFrame) == nil)
    }
}

// MARK: - Read-Only Extended Telemetry Tests

@Suite("DJI Read-Only Extended Telemetry & Policy Guards")
struct DJIExtendedTelemetryTests {
    @Test("Decodes captured Action 6 timecode_info vector 00 00 01 12 0D 2C 09 00 as 18:13:44:09")
    func decodesTimecodeInfo() {
        let decoded = DJIExtendedTelemetryDecoder.decodeTimecodeInfo(CapturedDJIVectors.action6TimecodeInfo)
        #expect(decoded == CameraTimecode(hours: 18, minutes: 13, seconds: 44, frames: 9))
        if let decoded {
            #expect(DJIExtendedTelemetryDecoder.formatTimecode(decoded) == "18:13:44:09")
        }

        // OpenCine 2026-08-14 Mimo Pocket vector (`05:22:47:18`).
        let pocketVector: [UInt8] = [0x00, 0x00, 0x00, 0x05, 0x16, 0x2F, 0x12, 0x00]
        let decodedPocket = DJIExtendedTelemetryDecoder.decodeTimecodeInfo(pocketVector)
        #expect(decodedPocket == CameraTimecode(hours: 5, minutes: 22, seconds: 47, frames: 18))

        // Reject truncated and out-of-range timecode values.
        #expect(DJIExtendedTelemetryDecoder.decodeTimecodeInfo([0x00, 0x00, 0x01, 0x12, 0x0D, 0x2C, 0x09]) == nil)
        #expect(DJIExtendedTelemetryDecoder.decodeTimecodeInfo([0x00, 0x00, 0x01, 24, 0, 0, 0, 0]) == nil)
        #expect(DJIExtendedTelemetryDecoder.decodeTimecodeInfo([0x00, 0x00, 0x01, 12, 60, 0, 0, 0]) == nil)
        #expect(DJIExtendedTelemetryDecoder.decodeTimecodeInfo([0x00, 0x00, 0x01, 12, 0, 60, 0, 0]) == nil)
        #expect(DJIExtendedTelemetryDecoder.decodeTimecodeInfo([0x00, 0x00, 0x01, 12, 0, 0, 240, 0]) == nil)
    }

    @Test("Decodes all Action 6 0x02/0x8E GET replies and enforces Loop 0x0018 read-only SET block")
    func decodesAction6Param8EReplies() {
        // 0x0008 EIS: 00..04
        let eisExpected: [(UInt8, DJIStabilizationMode)] = [
            (0x00, .off),
            (0x01, .rockSteady),
            (0x02, .horizonSteady),
            (0x03, .rockSteadyPlus),
            (0x04, .horizonBalancing),
        ]
        for (raw, mode) in eisExpected {
            let reply = CapturedDJIVectors.makeParam8EReply(pid: 0x0008, value: [raw])
            #expect(DJIExtendedTelemetryDecoder.decodeEIS(param8EReply: reply) == mode)
        }
        #expect(
            DJIExtendedTelemetryDecoder.decodeEIS(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x0008, value: [0x05])
            ) == nil
        )

        // 0x000A Voice Control: 00 Off, 01 On
        #expect(
            DJIExtendedTelemetryDecoder.decodeVoiceControl(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x000A, value: [0x00])
            ) == .off
        )
        #expect(
            DJIExtendedTelemetryDecoder.decodeVoiceControl(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x000A, value: [0x01])
            ) == .on
        )
        #expect(
            DJIExtendedTelemetryDecoder.decodeVoiceControl(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x000A, value: [0x02])
            ) == nil
        )

        // 0x000E Voice Language: 00 Chinese, 01 English
        #expect(
            DJIExtendedTelemetryDecoder.decodeVoiceLanguage(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x000E, value: [0x00])
            ) == .chinese
        )
        #expect(
            DJIExtendedTelemetryDecoder.decodeVoiceLanguage(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x000E, value: [0x01])
            ) == .english
        )

        // 0x0018 Loop duration: 4 B (<seconds:u16-LE> + 2 unresolved upper bytes) — strictly READ-ONLY
        #expect(DJIExtendedCameraParam.loopDuration.isRemoteSetForbidden)
        #expect(DJILoopRecordingDuration.isRemoteSetForbidden)
        let loopExpected: [([UInt8], DJILoopRecordingDuration)] = [
            ([0x00, 0x00, 0x00, 0x00], .off),
            ([0x2C, 0x01, 0x00, 0x00], .minutes5),   // 300 s
            ([0xB0, 0x04, 0x01, 0x00], .minutes20),  // 1200 s (non-zero upper bytes preserved)
            ([0x10, 0x0E, 0x00, 0x00], .minutes60),  // 3600 s
            ([0xFF, 0xFF, 0x00, 0x00], .max),        // 65535 = Max
        ]
        for (rawVal, duration) in loopExpected {
            let reply = CapturedDJIVectors.makeParam8EReply(pid: 0x0018, value: rawVal)
            let decoded = DJIExtendedTelemetryDecoder.decodeLoopDuration(param8EReply: reply)
            #expect(decoded?.duration == duration)
            #expect(decoded?.rawSeconds == duration.rawValue)
            #expect(decoded?.unresolvedUpperBytes == [rawVal[2], rawVal[3]])
        }
        // Reject wrong length (2 B instead of 4 B) and unmapped seconds.
        #expect(
            DJIExtendedTelemetryDecoder.decodeLoopDuration(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x0018, value: [0x2C, 0x01])
            ) == nil
        )
        #expect(
            DJIExtendedTelemetryDecoder.decodeLoopDuration(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x0018, value: [0x58, 0x02, 0x00, 0x00])
            ) == nil
        )

        // 0x0034 Auto Shutter Max: 00 fps-dependent, 01..05 = 1/100..1/1600
        let shutterExpected: [(UInt8, DJIAutoShutterMax, Int?)] = [
            (0x00, .fpsDependent, nil),
            (0x01, .oneOver100, 100),
            (0x02, .oneOver200, 200),
            (0x03, .oneOver400, 400),
            (0x04, .oneOver800, 800),
            (0x05, .oneOver1600, 1600),
        ]
        for (raw, expected, denom) in shutterExpected {
            let reply = CapturedDJIVectors.makeParam8EReply(pid: 0x0034, value: [raw])
            let decoded = DJIExtendedTelemetryDecoder.decodeAutoShutterMax(param8EReply: reply)
            #expect(decoded == expected)
            #expect(decoded?.denominator == denom)
        }
        #expect(
            DJIExtendedTelemetryDecoder.decodeAutoShutterMax(
                param8EReply: CapturedDJIVectors.makeParam8EReply(pid: 0x0034, value: [0x06])
            ) == nil
        )

        // 0x004D / cam_auto_aperture_range: 7 B (@3 min u16-LE, @5 max u16-LE) -> f/2.0–f/4.0
        let fromPushValue = DJIExtendedTelemetryDecoder.decodeAutoApertureRange(
            value: CapturedDJIVectors.action6AutoApertureRangeF2ToF4
        )
        #expect(fromPushValue?.minHundredths == 200)
        #expect(fromPushValue?.maxHundredths == 400)
        #expect(fromPushValue?.label == "f/2.0–f/4.0")

        let from8EReply = DJIExtendedTelemetryDecoder.decodeAutoApertureRange(
            param8EReply: CapturedDJIVectors.makeParam8EReply(
                pid: 0x004D,
                value: CapturedDJIVectors.action6AutoApertureRangeF2ToF4
            )
        )
        #expect(from8EReply == fromPushValue)

        // Reject inverted range (min > max) and out-of-range f-numbers.
        let inverted: [UInt8] = [0x01, 0x00, 0x00, 0x90, 0x01, 0xC8, 0x00]
        #expect(DJIExtendedTelemetryDecoder.decodeAutoApertureRange(value: inverted) == nil)
        let zeroAperture: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x00, 0x90, 0x01]
        #expect(DJIExtendedTelemetryDecoder.decodeAutoApertureRange(value: zeroAperture) == nil)

        // Read-only GET frame encoding sanity check.
        let getLoop = DJIExtendedCameraParam.loopDuration.makeGetFrame(seq: 77)
        #expect(getLoop.cmdSet == 0x02)
        #expect(getLoop.cmdId == 0x8E)
        #expect(getLoop.flags == Duml.flagRequest)
        #expect(getLoop.payload == [0x00, 0x01, 0x18, 0x00])
    }

    @Test("Decodes DJI R SDK 1D/02 @30 thermal states and rejects truncated/invalid payloads")
    func decodesRSDK1D02ThermalStates() {
        let cases: [(UInt8, DJIRSDKThermalState, Bool, Bool)] = [
            (0x00, .normal, true, false),
            (0x01, .warning, true, true),
            (0x02, .tooHotToRecord, false, true),
            (0x03, .shuttingDown, false, true),
        ]
        for (byte, expected, canRecord, isAlert) in cases {
            let frame = CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: byte)
            let decoded = DJIExtendedTelemetryDecoder.decodeThermalState(frame: frame)
            #expect(decoded == expected)
            #expect(decoded?.canRecord == canRecord)
            #expect(decoded?.isAlert == isAlert)
        }

        // Exact 31-byte boundary succeeds with distinct adjacent sentinel at @29.
        let exact31Frame = CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x02, length: 31)
        #expect(exact31Frame.payload.count == 31)
        #expect(DJIExtendedTelemetryDecoder.decodeThermalState(frame: exact31Frame) == .tooHotToRecord)

        // Reject payload shorter than 31 bytes (missing @30), unknown code 0x04, or wrong opcode.
        #expect(DJIExtendedTelemetryDecoder.decodeThermalState(rsdk1D02Payload: [UInt8](repeating: 0, count: 30)) == nil)
        #expect(DJIExtendedTelemetryDecoder.decodeThermalState(frame: CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x04)) == nil)

        // Non-push / misdirected 1D/02 frames MUST be rejected and never clear an existing alert.
        var snapshot = DJIExtendedTelemetrySnapshot()
        let alertApplied = snapshot.apply(exact31Frame)
        #expect(alertApplied)
        #expect(snapshot.thermalState == .tooHotToRecord)

        let rejectedFrames = [
            CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x00, flags: Duml.flagResponse),
            CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x00, flags: Duml.flagAck80),
            CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x00, sender: Duml.senderApp),
            CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x00, receiver: Duml.rxCamera),
        ]
        for rejected in rejectedFrames {
            #expect(DJIExtendedTelemetryDecoder.decodeThermalState(frame: rejected) == nil)
            let applied = snapshot.apply(rejected)
            #expect(!applied)
            #expect(snapshot.thermalState == .tooHotToRecord)
        }

        let wrongOpcode = Duml.Frame(
            sender: 0x01,
            receiver: Duml.senderApp,
            seq: 1,
            flags: Duml.flagNotify,
            cmdSet: 0x02,
            cmdId: 0x80,
            payload: [UInt8](repeating: 0, count: 36)
        )
        #expect(DJIExtendedTelemetryDecoder.decodeThermalState(frame: wrongOpcode) == nil)
    }

    @Test("DJIExtendedTelemetrySnapshot aggregates inbound frames and ignores echoed 0x02/0x8E requests")
    func snapshotAggregatesAllExtendedTelemetry() {
        var snapshot = DJIExtendedTelemetrySnapshot()

        let tcFrame = Duml.Frame(
            sender: 0x28,
            receiver: Duml.senderApp,
            seq: 1,
            flags: Duml.flagRequest,
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: SubscribePush.pack(name: "timecode_info", value: CapturedDJIVectors.action6TimecodeInfo)
        )
        let tcApplied = snapshot.apply(tcFrame)
        #expect(tcApplied)
        #expect(snapshot.timecode == CameraTimecode(hours: 18, minutes: 13, seconds: 44, frames: 9))

        let eisApplied = snapshot.apply(CapturedDJIVectors.makeParam8EReplyFrame(pid: 0x0008, value: [0x03]))
        #expect(eisApplied)
        #expect(snapshot.eisMode == .rockSteadyPlus)

        let voiceApplied = snapshot.apply(CapturedDJIVectors.makeParam8EReplyFrame(pid: 0x000A, value: [0x01]))
        #expect(voiceApplied)
        #expect(snapshot.voiceControl == .on)

        let langApplied = snapshot.apply(CapturedDJIVectors.makeParam8EReplyFrame(pid: 0x000E, value: [0x01]))
        #expect(langApplied)
        #expect(snapshot.voiceLanguage == .english)

        let loopApplied = snapshot.apply(CapturedDJIVectors.makeParam8EReplyFrame(pid: 0x0018, value: [0x2C, 0x01, 0x00, 0x00]))
        #expect(loopApplied)
        #expect(snapshot.loopRecording?.duration == .minutes5)

        let shutterApplied = snapshot.apply(CapturedDJIVectors.makeParam8EReplyFrame(pid: 0x0034, value: [0x04]))
        #expect(shutterApplied)
        #expect(snapshot.autoShutterMax == .oneOver800)

        let aperturePush = Duml.Frame(
            sender: 0x28,
            receiver: Duml.senderApp,
            seq: 2,
            flags: Duml.flagRequest,
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: SubscribePush.pack(
                name: "cam_auto_aperture_range",
                value: CapturedDJIVectors.action6AutoApertureRangeF2ToF4
            )
        )
        let apertureApplied = snapshot.apply(aperturePush)
        #expect(apertureApplied)
        #expect(snapshot.autoApertureRange?.label == "f/2.0–f/4.0")

        let thermalApplied = snapshot.apply(CapturedDJIVectors.makeRSDK1D02Frame(thermalByte: 0x01))
        #expect(thermalApplied)
        #expect(snapshot.thermalState == .warning)

        // Echoed 0x02/0x8E request (flags == 0x40) with GET-reply-like payload MUST be ignored.
        let echoedRequest = Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 9,
            flags: Duml.flagRequest,
            cmdSet: 0x02,
            cmdId: 0x8E,
            payload: CapturedDJIVectors.makeParam8EReply(pid: 0x0008, value: [0x00])
        )
        let echoedApplied = snapshot.apply(echoedRequest)
        #expect(!echoedApplied)
        #expect(snapshot.eisMode == .rockSteadyPlus)
    }

    @Test("Never caches transient D9/DF/E3 replies as unsupported; scopes E0 strictly to current mode")
    func transientErrorClassificationAndModeScopedCache() {
        for transientCode: UInt8 in [0xD9, 0xDF, 0xE3] {
            let classified = DJICommandReplyClassifier.classify(payload: [transientCode])
            #expect(classified == .transientStateDependent(code: transientCode))
            #expect(classified.isTransient)
            #expect(!classified.isUnsupportedReply)
            #expect(!classified.mayCacheAsPermanentlyUnsupported)
            #expect(!classified.mayCacheUnsupportedForCurrentModeOnly)
        }

        let unsupported = DJICommandReplyClassifier.classify(payload: [0xE0])
        #expect(unsupported == .unsupportedInCurrentMode)
        #expect(!unsupported.isTransient)
        #expect(unsupported.isUnsupportedReply)
        #expect(!unsupported.mayCacheAsPermanentlyUnsupported)
        #expect(unsupported.mayCacheUnsupportedForCurrentModeOnly)

        #expect(DJICommandReplyClassifier.classify(payload: [0x00]) == .ok)
        #expect(DJICommandReplyClassifier.classify(payload: []) == .malformed)

        var tracker = DJIModeScopedUnsupportedTracker()
        let eisKey = DJIModeScopedUnsupportedTracker.CommandKey.param8E(DJIExtendedCameraParam.eis.rawValue)

        // Transient DF / E3 / D9 during playback transitions MUST NEVER mark the key unsupported.
        _ = tracker.recordReply(payload: [0xDF], for: eisKey, in: .video)
        #expect(!tracker.isUnsupported(eisKey, in: .video))
        _ = tracker.recordReply(payload: [0xE3], for: eisKey, in: .video)
        #expect(!tracker.isUnsupported(eisKey, in: .video))
        _ = tracker.recordReply(payload: [0xD9], for: eisKey, in: .video)
        #expect(!tracker.isUnsupported(eisKey, in: .video))

        // Explicit E0 marks unsupported ONLY in the current known mode.
        _ = tracker.recordReply(payload: [0xE0], for: eisKey, in: .video)
        #expect(tracker.isUnsupported(eisKey, in: .video))
        #expect(!tracker.isUnsupported(eisKey, in: .slowMo))

        // Switching mode clears prior E0 cache; returning to .video does NOT retain stale E0.
        tracker.setCurrentMode(.slowMo)
        #expect(!tracker.isUnsupported(eisKey, in: .slowMo))
        tracker.setCurrentMode(.video)
        #expect(!tracker.isUnsupported(eisKey, in: .video))

        // E0 with unknown mode (nil) is never cached.
        _ = tracker.recordReply(payload: [0xE0], for: eisKey, in: nil)
        #expect(!tracker.isUnsupported(eisKey, in: nil))
        #expect(!tracker.isUnsupported(eisKey, in: .video))

        // Subsequent 0x00 clears E0 in the same mode.
        _ = tracker.recordReply(payload: [0xE0], for: eisKey, in: .video)
        #expect(tracker.isUnsupported(eisKey, in: .video))
        _ = tracker.recordReply(payload: [0x00], for: eisKey, in: .video)
        #expect(!tracker.isUnsupported(eisKey, in: .video))
    }

    @Test("Enforces Pocket 4 Pro -62..218 deg pan policy and Action 6 02/BF byte-1 vs byte-11 favorite offset guard")
    func pocket4ProPanPolicyAndAction6FavoriteOffsetGuard() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")

        // Pocket 4 Pro usable pan range (-62° ... +218°, gap midpoint -102°).
        #expect(DJIGimbalPanPolicy.pocket4ProUsablePanRangeDeg == -62.0...218.0)
        #expect(DJIGimbalPanPolicy.usablePanRange(for: pocket4Pro) == -62.0...218.0)
        #expect(DJIGimbalPanPolicy.pocket4ProGapMidDeg == -102.0)
        #expect(DJIGimbalPanPolicy.isWithinUsablePan(-62.0, for: pocket4Pro))
        #expect(DJIGimbalPanPolicy.isWithinUsablePan(218.0, for: pocket4Pro))
        #expect(!DJIGimbalPanPolicy.isWithinUsablePan(-63.0, for: pocket4Pro))
        #expect(!DJIGimbalPanPolicy.isWithinUsablePan(219.0, for: pocket4Pro))
        // Raw -142° unwraps across the -102° seam to +218° (valid Pocket 4 Pro upper bound).
        #expect(DJIGimbalPanPolicy.unwrapYaw(-142.0, for: pocket4Pro) == 218.0)
        #expect(DJIGimbalPanPolicy.unwrapYaw(-62.0, for: pocket4Pro) == -62.0)

        // Pocket 3 retains OpenCine's -48° ... +225° range.
        #expect(DJIGimbalPanPolicy.usablePanRange(for: pocket3) == -48.0...225.0)
        #expect(!DJIGimbalPanPolicy.isWithinUsablePan(-60.0, for: pocket3))

        // Action 6 02/BF favorite offset (byte 1) vs standard Pocket offset (byte 11).
        #expect(DJIMediaFavoriteWirePolicy.layout(for: action6) == .action6Byte1)
        #expect(DJIMediaFavoriteWirePolicy.favoriteByteOffset(for: action6) == 1)
        #expect(DJIMediaFavoriteWirePolicy.layout(for: pocket4Pro) == .standardByte11)
        #expect(DJIMediaFavoriteWirePolicy.favoriteByteOffset(for: pocket4Pro) == 11)

        let action6StarOn = Commands.setMediaFavorite(handle: 0x0000_0042, on: true, counter: 1, model: action6)
        let action6StarOff = Commands.setMediaFavorite(handle: 0x0000_0042, on: false, counter: 1, model: action6)
        let pocketStarOn = Commands.setMediaFavorite(handle: 0x0000_0042, on: true, counter: 7, model: pocket4Pro)
        let pocketStarOff = Commands.setMediaFavorite(handle: 0x0000_0042, on: false, counter: 7, model: pocket4Pro)

        #expect(DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(action6StarOn.payload, on: true, for: action6))
        #expect(DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(action6StarOff.payload, on: false, for: action6))
        #expect(DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(pocketStarOn.payload, on: true, for: pocket4Pro))
        #expect(DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(pocketStarOff.payload, on: false, for: pocket4Pro))

        // Cross-body payloads MUST fail the byte-offset guard!
        #expect(!DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(pocketStarOff.payload, on: false, for: action6))
        #expect(!DJIMediaFavoriteWirePolicy.isValidSetFavoritePayload(action6StarOff.payload, on: false, for: pocket4Pro))
    }
}
