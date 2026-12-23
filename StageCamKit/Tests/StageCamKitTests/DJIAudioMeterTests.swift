import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

private func makePocketV2Payload(
    left: UInt16,
    right: UInt16,
    leftPeak: UInt16? = nil,
    scaleLeft: UInt16 = 100,
    scaleRight: UInt16 = 100,
    size: Int = 114
) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: max(size, 14))
    func putU16BE(_ offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }
    putU16BE(2, left)
    putU16BE(4, 3)
    putU16BE(6, leftPeak ?? left)
    putU16BE(8, right)
    putU16BE(10, scaleLeft)
    putU16BE(12, scaleRight)
    return bytes
}

private func makeStatus0280Frame(inPlayback: Bool, seq: UInt16 = 50) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 36)
    payload[0] = 0x01
    if inPlayback {
        payload[3] = 0x40 // bit 30 of u32 LE flags -> inPlayback == true
    }
    return Duml.Frame(
        sender: 0x02,
        receiver: Duml.senderApp,
        seq: seq,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

/// Real OpenCine `live1.pcap` Pocket capture — quiet room tone, left=2 right=2 (114 B).
private let openCineLive1Quiet: [UInt8] = [
    0x00, 0x00, 0x00, 0x02, 0x00, 0x03, 0x00, 0x02, 0x00, 0x02, 0x00, 0x64, 0x00, 0x64,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A,
    0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x0A, 0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00,
]

/// Real OpenCine `live1.pcap` Pocket capture — louder speech, left=8 right=9 (114 B).
private let openCineLive1Louder: [UInt8] = [
    0x00, 0x00, 0x00, 0x08, 0x00, 0x03, 0x00, 0x08, 0x00, 0x09, 0x00, 0x64, 0x00, 0x64,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A,
    0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x0A, 0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00,
]

/// Real physical iPad `session.log` Osmo Pocket 3 capture — quiet room, left=32 (0x20) right=32 (0x20) (114 B).
private let pocket3CaptureRoom0x20: [UInt8] = [
    0x00, 0x00, 0x00, 0x20, 0x00, 0x03, 0x00, 0x20, 0x00, 0x20, 0x00, 0x64, 0x00, 0x64,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A,
    0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x0A, 0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00,
]

/// Real physical iPad `session.log` Osmo Pocket 3 capture — speech, left=55 (0x37) right=55 (0x37) (114 B).
private let pocket3CaptureSpeech0x37: [UInt8] = [
    0x00, 0x00, 0x00, 0x37, 0x00, 0x03, 0x00, 0x37, 0x00, 0x37, 0x00, 0x64, 0x00, 0x64,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A,
    0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x0A, 0x08, 0x00, 0x00, 0xF4, 0xFF, 0x0C, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00,
]

private func makeAudioSubscribeFrame(raw: [UInt8], seq: UInt16 = 10) -> Duml.Frame {
    Duml.Frame(
        sender: 0x02,
        receiver: Duml.senderApp,
        seq: seq,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: "cam_audio_status_v2", value: raw)
    )
}

private func makeInt16LEPayload(_ values: [Int16]) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(values.count * 2)
    for value in values {
        let bits = UInt16(bitPattern: value)
        bytes.append(UInt8(bits & 0xFF))
        bytes.append(UInt8((bits >> 8) & 0xFF))
    }
    return bytes
}

@MainActor
private final class AudioTestDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 1

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 10, receiveErrors: 0, lastDatagramAge: 0.1)
    }

    func keepalive() {}

    func close() {
        isClosed = true
    }
}

@MainActor
private final class AudioTestTransport: DJIStationTransport {
    var lastOnFrame: (@MainActor (Duml.Frame) -> Void)?

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { host == "192.168.8.203" }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        lastOnFrame = onFrame
        return AudioTestDatalinkHandle(host: host)
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: "192.168.8.203", stationIdentity: Data([0xAA]))
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private final class AudioTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 10_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { milliseconds += delta }
    }
}

@Suite("DJI Audio Meter Decoder & PPM Ballistics", .serialized)
struct DJIAudioMeterTests {
    @Test("Pocket V2 decodes hardware 0...14 segments monotonically with clamped >14 and zero 14->15 cliff")
    func pocketV2HardwareSegmentScaleAndZeroCliff() {
        var previousLeft = -Double.infinity
        var previousRight = -Double.infinity

        // Strictly increasing across hardware 0...14 segment range.
        for segment in 0...14 {
            let raw = makePocketV2Payload(left: UInt16(segment), right: UInt16(segment))
            let decoded = DJIAudioMeterDecoder.decode(raw: raw)
            #expect(decoded != nil)
            let left = decoded?.leftDBFS ?? -999
            let right = decoded?.rightDBFS ?? -999
            #expect(left > previousLeft)
            #expect(right > previousRight)
            previousLeft = left
            previousRight = right
        }

        // Clamped monotonically at 0.0 dBFS across 15...100 with zero 14->15 drop-off cliff.
        for over in 15...100 {
            let raw = makePocketV2Payload(left: UInt16(over), right: UInt16(over))
            let decoded = DJIAudioMeterDecoder.decode(raw: raw)
            #expect(decoded != nil)
            #expect(decoded?.leftDBFS == 0.0)
            #expect(decoded?.rightDBFS == 0.0)
            #expect((decoded?.leftDBFS ?? -999) >= previousLeft)
            #expect((decoded?.rightDBFS ?? -999) >= previousRight)
            previousLeft = decoded?.leftDBFS ?? -999
            previousRight = decoded?.rightDBFS ?? -999
        }

        // OpenCine real Pocket hardware captures: quiet (2/2) and louder speech (8/9).
        let quietCapture = DJIAudioMeterDecoder.decode(raw: openCineLive1Quiet)
        let louderCapture = DJIAudioMeterDecoder.decode(raw: openCineLive1Louder)
        #expect(abs((quietCapture?.leftDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)
        #expect(abs((quietCapture?.rightDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)
        #expect(abs((louderCapture?.leftDBFS ?? 0) - (-60.0 * 6.0 / 14.0)) < 0.001)
        #expect(abs((louderCapture?.rightDBFS ?? 0) - (-60.0 * 5.0 / 14.0)) < 0.001)
        #expect((louderCapture?.leftDBFS ?? -999) > (quietCapture?.leftDBFS ?? 0))
        #expect((louderCapture?.rightDBFS ?? -999) > (louderCapture?.leftDBFS ?? 0))

        // Key segment anchors: 0 == -60 dBFS, 7 == -30 dBFS, 12 == orange (> -12 dBFS), 14 == 0 dBFS, 15 == 0 dBFS.
        let level0 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 0, right: 0))
        let level7 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 7, right: 7))
        let level12 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 12, right: 12))
        let level14 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 14, right: 14))
        let level15 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 15, right: 15))
        let level100 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 100, right: 100))

        #expect(level0?.leftDBFS == -60.0)
        #expect(level0?.rightDBFS == -60.0)
        #expect(abs((level7?.leftDBFS ?? 0) - (-30.0)) < 0.001)
        #expect((level12?.leftDBFS ?? -999) > -12.0)
        #expect((level12?.leftDBFS ?? 0) < -3.0)
        #expect(level14?.leftDBFS == 0.0)
        #expect(level14?.rightDBFS == 0.0)
        #expect(level15?.leftDBFS == 0.0)
        #expect(level100?.leftDBFS == 0.0)
        #expect(level100?.rightDBFS == 0.0)
    }

    @Test("Pocket V2 rejects out-of-range channel values (> 100) and non-100 scale structs")
    func pocketV2RejectsCorruptAndUnknownLayouts() {
        // Corrupt channel or peak > 100 when scale == 100.
        #expect(DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 101, right: 10)) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 10, right: 65_535)) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 20, right: 20, leftPeak: 101)) == nil)

        // Unknown 114-byte struct with scale != 100 containing bytes <= 100 that OpenCine's
        // bestU8Window would falsely latch onto (e.g., 14/14/14/14 -> 0 dBFS clipping spike!).
        var unknown114 = [UInt8](repeating: 0, count: 114)
        unknown114[10] = 0x00
        unknown114[11] = 0x01 // scale = 1, not 100
        unknown114[12] = 0x00
        unknown114[13] = 0x01
        unknown114[40] = 14
        unknown114[41] = 14
        unknown114[42] = 14
        unknown114[43] = 14
        #expect(DJIAudioMeterDecoder.decode(raw: unknown114) == nil)

        // Short/empty payloads fail cleanly.
        #expect(DJIAudioMeterDecoder.decode(raw: []) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: [14, 14]) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: [14, 14, 14]) == nil)
    }

    @Test("Pocket V2 forwards camera-reported peak at @6 into peak-hold markers")
    func pocketV2PreservesCameraReportedPeak() {
        // Current left = 3 (-47.14 dBFS), camera-held left peak = 14 (0 dBFS), right = 2 (-51.43 dBFS).
        let raw = makePocketV2Payload(left: 3, right: 2, leftPeak: 14)
        let decoded = DJIAudioMeterDecoder.decode(raw: raw)
        let expectedLeft3 = -60.0 * 11.0 / 14.0
        let expectedRight2 = -60.0 * 12.0 / 14.0
        #expect(abs((decoded?.leftDBFS ?? 0) - expectedLeft3) < 0.001)
        #expect(decoded?.leftPeakDBFS == 0.0)
        #expect(abs((decoded?.rightDBFS ?? 0) - expectedRight2) < 0.001)
        #expect(abs((decoded?.rightPeakDBFS ?? 0) - expectedRight2) < 0.001)

        var filter = AudioMeterBallisticsFilter()
        let t0 = MonotonicInstant(.seconds(1))
        let smoothed = filter.process(decoded!, at: t0)
        #expect(abs((smoothed.leftDBFS ?? 0) - expectedLeft3) < 0.001)
        #expect(smoothed.leftPeakDBFS == 0.0)

        // Peak holds at 0 dBFS for 1.5 s even while current stays quiet.
        let t1 = t0 + .milliseconds(1000)
        let quiet = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 1, right: 1, leftPeak: 1))!
        let held = filter.process(quiet, at: t1)
        #expect(held.leftPeakDBFS == 0.0)

        // Advance past hold expiry (to 1.5s), then 0.5s into decay (peak would decay to -6 dBFS):
        // a new camera-reported peak of 13 (-4.29 dBFS) with quiet 3 (-47.14 dBFS) current must win
        // over the decayed -6 dBFS peak and restart the peak hold!
        let t2 = t0 + .milliseconds(1500)
        _ = filter.process(quiet, at: t2)
        let t3 = t2 + .milliseconds(500)
        let midPeak = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 3, right: 3, leftPeak: 13))!
        let grabbed = filter.process(midPeak, at: t3)
        let expectedPeak13 = -60.0 * 1.0 / 14.0
        #expect(abs((grabbed.leftDBFS ?? 0) - expectedLeft3) < 0.001)
        #expect(abs((grabbed.leftPeakDBFS ?? 0) - expectedPeak13) < 0.001)

        // Verify the newly grabbed peak holds cleanly for another 1.0 s.
        let t4 = t3 + .milliseconds(1000)
        let stillHeld = filter.process(quiet, at: t4)
        #expect(abs((stillHeld.leftPeakDBFS ?? 0) - expectedPeak13) < 0.001)
    }

    @Test("Exact 4-byte 15-segment stereo layout decodes cleanly without scanning larger structs")
    func fourByteFifteenSegmentFormat() {
        // Matches OpenCine CamAudioStatusTests.fifteenSegmentFallback ([7, 5, 11, 9]).
        let decoded = DJIAudioMeterDecoder.decode(raw: [7, 5, 11, 9])
        #expect(abs((decoded?.leftDBFS ?? 0) - (-30.0)) < 0.001)
        #expect(abs((decoded?.rightDBFS ?? 0) - (-60.0 * (1.0 - 5.0 / 14.0))) < 0.001)
        #expect(abs((decoded?.leftPeakDBFS ?? 0) - (-60.0 * (1.0 - 11.0 / 14.0))) < 0.001)
        #expect(abs((decoded?.rightPeakDBFS ?? 0) - (-60.0 * (1.0 - 9.0 / 14.0))) < 0.001)

        // Out-of-range (> 14) or inverted peak < current 4-byte frames are rejected cleanly.
        #expect(DJIAudioMeterDecoder.decode(raw: [15, 15, 15, 15]) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: [11, 9, 7, 5]) == nil)
    }

    @Test("Small signed Int16 dBFS frames use a stable scale with zero -61 -> -60 discontinuity")
    func signedInt16PairDecoding() {
        // Whole dB stereo pair (default `.wholeDB` scale).
        let wholeDB = DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([-18, -24]))
        #expect(wholeDB?.leftDBFS == -18.0)
        #expect(wholeDB?.rightDBFS == -24.0)

        // Whole dB rejects values below -60 instead of flipping scale mid-stream.
        #expect(DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([-61, -61])) == nil)

        // Tenths of dB stereo + peak frame (8 bytes) uses fixed `.tenthsDB` scale monotonically across -61 -> -60.
        let tenthsDB = DJIAudioMeterDecoder.decode(
            raw: makeInt16LEPayload([-185, -240, -120, -150]),
            signedInt16Scale: .tenthsDB
        )
        #expect(tenthsDB?.leftDBFS == -18.5)
        #expect(tenthsDB?.rightDBFS == -24.0)
        #expect(tenthsDB?.leftPeakDBFS == -12.0)
        #expect(tenthsDB?.rightPeakDBFS == -15.0)

        let minus61 = DJIAudioMeterDecoder.decode(
            raw: makeInt16LEPayload([-61, -61]),
            signedInt16Scale: .tenthsDB
        )
        let minus60 = DJIAudioMeterDecoder.decode(
            raw: makeInt16LEPayload([-60, -60]),
            signedInt16Scale: .tenthsDB
        )
        #expect(abs((minus61?.leftDBFS ?? 0) - (-6.1)) < 0.001)
        #expect(abs((minus60?.leftDBFS ?? 0) - (-6.0)) < 0.001)
        #expect((minus61?.leftDBFS ?? 0) < (minus60?.leftDBFS ?? -999))

        // All-zero Int16 payload is silence (-60 dBFS), never 0 dBFS clipping.
        let zeros = DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([0, 0]))
        #expect(zeros?.leftDBFS == -60.0)
        #expect(zeros?.rightDBFS == -60.0)

        // Explicit `.wholeDB` StreamDecoder stays pinned and rejects `-61`.
        var pinnedWhole = DJIAudioMeterDecoder.StreamDecoder(signedInt16Scale: .wholeDB)
        let startPinned = pinnedWhole.decode(raw: makeInt16LEPayload([-60, -60]))
        #expect(startPinned?.leftDBFS == -60.0)
        #expect(pinnedWhole.decode(raw: makeInt16LEPayload([-61, -61])) == nil)

        // Auto-detect StreamDecoder recovers cleanly when a `.tenthsDB` stream opens with a loud
        // `-60...0` packet, upgrading permanently to `.tenthsDB` once `-600...-61` arrives and
        // never flipping back to `.wholeDB`.
        var autoStream = DJIAudioMeterDecoder.StreamDecoder()
        let loudFirst = autoStream.decode(raw: makeInt16LEPayload([-30, -25]))
        #expect(loudFirst?.leftDBFS == -30.0)
        #expect(loudFirst?.rightDBFS == -25.0)

        let normalTenths = autoStream.decode(raw: makeInt16LEPayload([-185, -240, -120, -150]))
        #expect(normalTenths?.leftDBFS == -18.5)
        #expect(normalTenths?.rightDBFS == -24.0)
        #expect(normalTenths?.leftPeakDBFS == -12.0)
        #expect(normalTenths?.rightPeakDBFS == -15.0)

        // Subsequent loud packets in `-60...0` stay latched on `.tenthsDB` (never flip back!).
        let backToLoud = autoStream.decode(raw: makeInt16LEPayload([-30, -25]))
        #expect(abs((backToLoud?.leftDBFS ?? 0) - (-3.0)) < 0.001)
        #expect(abs((backToLoud?.rightDBFS ?? 0) - (-2.5)) < 0.001)

        let crossing61 = autoStream.decode(raw: makeInt16LEPayload([-61, -61]))
        let crossing60 = autoStream.decode(raw: makeInt16LEPayload([-60, -60]))
        #expect(abs((crossing61?.leftDBFS ?? 0) - (-6.1)) < 0.001)
        #expect(abs((crossing60?.leftDBFS ?? 0) - (-6.0)) < 0.001)

        // Reset restores auto-detection cleanly.
        autoStream.reset()
        let postReset = autoStream.decode(raw: makeInt16LEPayload([-20, -22]))
        #expect(postReset?.leftDBFS == -20.0)

        // Positive values or out-of-range values are rejected.
        #expect(DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([20, 20])) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([300, 400]), signedInt16Scale: .tenthsDB) == nil)
        #expect(DJIAudioMeterDecoder.decode(raw: makeInt16LEPayload([-900, -200]), signedInt16Scale: .tenthsDB) == nil)
    }

    @Test("PPM ballistics filter handles instant attack, ~26 dB/s decay, peak hold/decay, dt clamping, and reset")
    func ballisticsFilterBehavior() {
        var filter = AudioMeterBallisticsFilter(
            floorDB: -60.0,
            levelDecayPerSecond: 26.0,
            peakHoldSeconds: 1.5,
            peakDecayPerSecond: 12.0,
            maxDeltaSeconds: 2.0
        )

        let t0 = MonotonicInstant(.seconds(10))
        let first = filter.process(AudioChannelLevel(leftDBFS: -50.0, rightDBFS: -48.0), at: t0)
        #expect(first.leftDBFS == -50.0)
        #expect(first.leftPeakDBFS == -50.0)
        #expect(first.rightDBFS == -48.0)
        #expect(first.rightPeakDBFS == -48.0)

        // Instant attack on loud transient.
        let t1 = t0 + .milliseconds(100)
        let attack = filter.process(AudioChannelLevel(leftDBFS: -6.0, rightDBFS: -12.0), at: t1)
        #expect(attack.leftDBFS == -6.0)
        #expect(attack.leftPeakDBFS == -6.0)
        #expect(attack.rightDBFS == -12.0)
        #expect(attack.rightPeakDBFS == -12.0)

        // Timed decay after 0.5 s of silence: 26 dB/s * 0.5 s = 13 dB drop; peak holds at -6 / -12.
        let t2 = t1 + .milliseconds(500)
        let decayHalfSec = filter.process(AudioChannelLevel(leftDBFS: -60.0, rightDBFS: -60.0), at: t2)
        #expect(abs((decayHalfSec.leftDBFS ?? 0) - (-19.0)) < 0.001)
        #expect(decayHalfSec.leftPeakDBFS == -6.0)
        #expect(abs((decayHalfSec.rightDBFS ?? 0) - (-25.0)) < 0.001)
        #expect(decayHalfSec.rightPeakDBFS == -12.0)

        // At 1.5 s after peak, peak is still held; bar has decayed further.
        let t3 = t1 + .milliseconds(1500)
        let atHoldEnd = filter.process(AudioChannelLevel(leftDBFS: -60.0, rightDBFS: -60.0), at: t3)
        #expect(abs((atHoldEnd.leftDBFS ?? 0) - (-45.0)) < 0.001)
        #expect(atHoldEnd.leftPeakDBFS == -6.0)

        // At 2.0 s after peak (0.5 s past hold expiry), peak decays by 12 dB/s * 0.5 s = 6 dB -> -12.0 dBFS.
        let t4 = t1 + .milliseconds(2000)
        let peakDecaying = filter.process(AudioChannelLevel(leftDBFS: -60.0, rightDBFS: -60.0), at: t4)
        #expect(abs((peakDecaying.leftDBFS ?? 0) - (-58.0)) < 0.001)
        #expect(abs((peakDecaying.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)

        // Negative dt (out-of-order clock) clamps safely to 0 without raising or crashing.
        let backwards = filter.process(AudioChannelLevel(leftDBFS: -60.0, rightDBFS: -60.0), at: t0)
        #expect(abs((backwards.leftDBFS ?? 0) - (-58.0)) < 0.001)
        #expect(abs((backwards.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)

        // Huge dt (e.g., 60 s gap) clamps safely to maxDeltaSeconds (2.0 s):
        // Peak decays by at most 12 * 2.0 = 24 dB from -12 -> -36 dBFS, bar reaches floor -60.
        let tHuge = t4 + .seconds(60)
        let afterGap = filter.process(AudioChannelLevel(leftDBFS: -60.0, rightDBFS: -60.0), at: tHuge)
        #expect(afterGap.leftDBFS == -60.0)
        #expect(abs((afterGap.leftPeakDBFS ?? 0) - (-36.0)) < 0.001)

        // Reset clears all held state so the next sample starts fresh.
        filter.reset()
        let fresh = filter.process(AudioChannelLevel(leftDBFS: -54.0, rightDBFS: -54.0), at: tHuge + .milliseconds(100))
        #expect(fresh.leftDBFS == -54.0)
        #expect(fresh.leftPeakDBFS == -54.0)
    }

    @Test("Pocket V2 percent scale, model defaults, and segment-range detector match DJI hardware captures")
    func pocketV2PercentScaleAndModelDefaults() {
        // Model defaults: Pocket 3 / Xtra Muse -> percent0To100; all others / nil -> segment0To14.
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
            ) == .percent0To100
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: nil, name: "OsmoPocket3-AB12")
            ) == .percent0To100
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0020, name: "Xtra Muse", brand: .xtra)
            ) == .percent0To100
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
            ) == .segment0To14
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")
            ) == .segment0To14
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
            ) == .segment0To14
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0014, name: "Osmo Action 4")
            ) == .segment0To14
        )
        #expect(
            DJIAudioMeterDecoder.defaultPocketV2Scale(
                for: CameraModel.resolve(modelId: 0x0070, name: "Mavic 3")
            ) == .segment0To14
        )
        #expect(DJIAudioMeterDecoder.defaultPocketV2Scale(for: nil) == .segment0To14)

        // Known segment-only models (Action 6, Osmo Nano, Pocket 4 / 4 Pro) never auto-latch to percent.
        #expect(DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")))
        #expect(DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")))
        #expect(DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")))
        #expect(!DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")))
        #expect(!DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(CameraModel(name: "DJI Osmo Future")))
        #expect(!DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(nil))

        // Strictly monotonic across 0...100 on `.percent0To100`.
        var previous = -Double.infinity
        for pct in 0...100 {
            let decoded = DJIAudioMeterDecoder.decode(
                raw: makePocketV2Payload(left: UInt16(pct), right: UInt16(pct)),
                pocketV2Scale: .percent0To100
            )
            #expect(decoded != nil)
            let left = decoded?.leftDBFS ?? -999
            #expect(left > previous)
            previous = left
        }

        // Exact captured Pocket 3 frames: 0x20 (32) -> -40.8 dBFS, 0x37 (55) -> -27.0 dBFS.
        let room32 = DJIAudioMeterDecoder.decode(
            raw: pocket3CaptureRoom0x20,
            pocketV2Scale: .percent0To100
        )
        let speech55 = DJIAudioMeterDecoder.decode(
            raw: pocket3CaptureSpeech0x37,
            pocketV2Scale: .percent0To100
        )
        #expect(abs((room32?.leftDBFS ?? 0) - (-40.8)) < 0.001)
        #expect(abs((room32?.rightDBFS ?? 0) - (-40.8)) < 0.001)
        #expect(abs((speech55?.leftDBFS ?? 0) - (-27.0)) < 0.001)
        #expect(abs((speech55?.rightDBFS ?? 0) - (-27.0)) < 0.001)

        // Peak at @6 also decodes in percent scale.
        let withPeak = DJIAudioMeterDecoder.decode(
            raw: makePocketV2Payload(left: 32, right: 32, leftPeak: 55),
            pocketV2Scale: .percent0To100
        )
        #expect(abs((withPeak?.leftDBFS ?? 0) - (-40.8)) < 0.001)
        #expect(abs((withPeak?.leftPeakDBFS ?? 0) - (-27.0)) < 0.001)

        // `pocketV2ExceedsSegmentRange` checks bounds, @10/@12 == 100, and max(L, LPeak, R) > 14.
        #expect(!DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 14, right: 14)))
        #expect(DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 15, right: 0)))
        #expect(DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 0, right: 15)))
        #expect(DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 5, right: 5, leftPeak: 15)))
        #expect(DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(pocket3CaptureRoom0x20))
        #expect(!DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 101, right: 10)))
        #expect(!DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(makePocketV2Payload(left: 32, right: 32, scaleLeft: 1, scaleRight: 1)))
        #expect(!DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange([15, 15, 15, 15]))
    }

    @Test("DJIStationSession decodes Pocket 3 in percent scale from frame 1 and Pocket 4 Pro / Nano / Action 6 in 0...14 segments")
    @MainActor
    func sessionHardwareCapturedFramesByModel() async {
        // 1. Osmo Pocket 3: starts immediately in `.percent0To100` on frame 1 (even for quiet L=8 / L=10).
        let pocket3LogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-p3-audio-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: pocket3LogURL) }
        let pocket3LogStore = SessionLogStore(fileURL: pocket3LogURL, hydrateFromDisk: false)
        let pocket3Transport = AudioTestTransport()
        let pocket3Clock = AudioTestClock()
        let pocket3Session = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 3",
                role: "Close-up",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                modelId: 0x0020,
                lastKnownHost: "192.168.8.203"
            ),
            transport: pocket3Transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { pocket3Clock.now() },
            logStore: pocket3LogStore
        )
        #expect(pocket3Session.resolvedModel.isPocket3)
        await pocket3Session.connect()

        // Quiet frame 1 (8 / 10) must decode as -55.2 / -54.0 dBFS (never segment -25.7 / -17.1 dBFS).
        pocket3Transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 8, right: 10), seq: 1))
        #expect(abs((pocket3Session.audioLevels?.leftDBFS ?? 0) - (-55.2)) < 0.001)
        #expect(abs((pocket3Session.audioLevels?.rightDBFS ?? 0) - (-54.0)) < 0.001)

        // Exact captured Pocket 3 room frame: 0x20 (32) -> -40.8 dBFS (never pinned red at 0.0 dBFS).
        pocket3Clock.advance(milliseconds: 50)
        pocket3Transport.lastOnFrame?(makeAudioSubscribeFrame(raw: pocket3CaptureRoom0x20, seq: 2))
        #expect(abs((pocket3Session.audioLevels?.leftDBFS ?? 0) - (-40.8)) < 0.001)
        #expect(abs((pocket3Session.audioLevels?.rightDBFS ?? 0) - (-40.8)) < 0.001)

        // Exact captured Pocket 3 speech frame: 0x37 (55) -> -27.0 dBFS.
        pocket3Clock.advance(milliseconds: 50)
        pocket3Transport.lastOnFrame?(makeAudioSubscribeFrame(raw: pocket3CaptureSpeech0x37, seq: 3))
        #expect(abs((pocket3Session.audioLevels?.leftDBFS ?? 0) - (-27.0)) < 0.001)
        #expect(abs((pocket3Session.audioLevels?.rightDBFS ?? 0) - (-27.0)) < 0.001)

        let pocket3AudioLogs = pocket3LogStore.currentEntries().filter { $0.rawCategory == "audio" }
        #expect(pocket3AudioLogs.count == 3)
        #expect(pocket3AudioLogs.allSatisfy { $0.message.contains("scale=pct100") })

        // 2. Osmo Pocket 4 Pro (L/R 3...5), Osmo Nano (L/R 3...9), Osmo Action 6 (L/R 3...9): all 0...14 segments.
        let segmentModels: [(nickname: String, modelName: String, modelId: Int, low: UInt16, high: UInt16)] = [
            ("Pocket 4 Pro", "Osmo Pocket 4 Pro", 0x0022, 3, 5),
            ("Osmo Nano", "Osmo Nano", 0x0019, 3, 9),
            ("Action 6", "Osmo Action 6", 0x0018, 3, 9),
        ]
        for spec in segmentModels {
            let logURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("stagecam-seg-audio-\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: logURL) }
            let logStore = SessionLogStore(fileURL: logURL, hydrateFromDisk: false)
            let transport = AudioTestTransport()
            let clock = AudioTestClock()
            let session = DJIStationSession(
                camera: KitCamera(
                    nickname: spec.nickname,
                    role: "Wide",
                    family: .djiStation,
                    modelName: spec.modelName,
                    modelId: spec.modelId,
                    lastKnownHost: "192.168.8.203"
                ),
                transport: transport,
                timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
                now: { clock.now() },
                logStore: logStore
            )
            await session.connect()

            transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: spec.low, right: spec.low), seq: 1))
            let expectedLow = DJIAudioMeterDecoder.decibels(forSegment: Int(spec.low))
            #expect(abs((session.audioLevels?.leftDBFS ?? 0) - expectedLow) < 0.001)
            #expect(abs((session.audioLevels?.rightDBFS ?? 0) - expectedLow) < 0.001)

            clock.advance(milliseconds: 50)
            transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: spec.high, right: spec.high), seq: 2))
            let expectedHigh = DJIAudioMeterDecoder.decibels(forSegment: Int(spec.high))
            #expect(abs((session.audioLevels?.leftDBFS ?? 0) - expectedHigh) < 0.001)
            #expect(abs((session.audioLevels?.rightDBFS ?? 0) - expectedHigh) < 0.001)

            let logs = logStore.currentEntries().filter { $0.rawCategory == "audio" }
            #expect(logs.count == 2)
            #expect(logs.allSatisfy { $0.message.contains("scale=seg14") })
        }
    }

    @Test("DJIStationSession monotonically latches percent scale for unknown models exceeding 14 and resets on disconnect")
    @MainActor
    func sessionMonotonicPercentScaleLatchForUnknownModel() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-latch-audio-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let logStore = SessionLogStore(fileURL: logURL, hydrateFromDisk: false)
        let transport = AudioTestTransport()
        let clock = AudioTestClock()
        let session = DJIStationSession(
            camera: KitCamera(
                nickname: "Future Osmo",
                role: "Stage",
                family: .djiStation,
                modelName: "DJI Osmo Future",
                modelId: nil,
                lastKnownHost: "192.168.8.203"
            ),
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            logStore: logStore
        )
        #expect(!session.resolvedModel.isPocket3)
        await session.connect()

        // Frame 1 (L=14, R=14) starts on default `.segment0To14` (0.0 dBFS).
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 1))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Frame 2 crosses the exact 14 -> 15 boundary: one-time recalibration latches `.percent0To100`,
        // resets stale segment ballistics (no phantom 0.0 dBFS peak), and decodes -51.0 dBFS cleanly.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 15, right: 15), seq: 2))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-51.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-51.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-51.0)) < 0.001)

        // Frame 3 jumps to 0x20 (32) -> -40.8 dBFS on the latched `.percent0To100` scale.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: pocket3CaptureRoom0x20, seq: 20))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-40.8)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-40.8)) < 0.001)

        // Frame 4 drops back <= 14 (L=14, R=10): MUST stay latched in `.percent0To100`
        // (-51.6 / -54.0 dBFS decaying smoothly from -40.8), NEVER flipping back to 0.0 dBFS!
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 10), seq: 3))
        // After 0.1 s decay at 26 dB/s: -40.8 - 2.6 = -43.4 dBFS (not 0.0 dBFS!).
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-43.4)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-40.8)) < 0.001)

        // Malformed frame clears visible levels without forgetting the latched `.percent0To100` scale.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 101, right: 10), seq: 4))
        #expect(session.audioLevels == nil)

        clock.advance(milliseconds: 2100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 10), seq: 5))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-51.6)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-54.0)) < 0.001)

        let audioLogs = logStore.currentEntries().filter { $0.rawCategory == "audio" }
        try #require(audioLogs.count == 6)
        #expect(audioLogs[0].message.contains("scale=seg14"))
        #expect(audioLogs[1].message.contains("scale=pct100"))
        #expect(audioLogs[2].message.contains("scale=pct100"))
        #expect(audioLogs[3].message.contains("scale=pct100"))
        #expect(audioLogs[5].message.contains("scale=pct100"))

        // Disconnect + reconnect resets the latched scale back to `.segment0To14`.
        session.disconnect()
        await session.connect()
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 8, right: 8), seq: 6))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 6.0 / 14.0)) < 0.001)

        // Playback stray >14 frame on an unmapped model must NOT latch `.percent0To100`.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeStatus0280Frame(inPlayback: true, seq: 7))
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: pocket3CaptureRoom0x20, seq: 8))
        #expect(session.audioLevels == nil)
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeStatus0280Frame(inPlayback: false, seq: 9))
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 7, right: 7), seq: 10))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-30.0)) < 0.001)

        // Metadata update changing the camera model from unmapped (segment 14 -> 0.0 dBFS) to
        // Osmo Pocket 3 resets stale ballistics and levels so no 0.0 dBFS peak leaks into pct100.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 11))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        var updatedCamera = session.camera
        updatedCamera.modelName = "Osmo Pocket 3"
        updatedCamera.modelId = 0x0020
        session.applyMetadataUpdate(updatedCamera)
        #expect(session.audioLevels == nil)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 12))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-51.6)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-51.6)) < 0.001)
    }

    @Test("DJIStationSession decodes live Pocket V2 segments cleanly, recovers loud-first Int16 tenthsDB, and resets on disconnect")
    @MainActor
    func sessionLiveAudioMeterDecodingAndReset() async {
        let transport = AudioTestTransport()
        let clock = AudioTestClock()
        let camera = KitCamera(
            nickname: "Pocket 4 Pro",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            logStore: nil
        )
        #expect(session.resolvedModel.isPocket4Pro)

        await session.connect()
        #expect(session.audioLevels == nil)

        // Real OpenCine Pocket capture: quiet room tone (2/2 -> -51.43 dBFS).
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 1))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)

        // Real OpenCine Pocket capture: louder speech (8/9 -> -25.71 / -21.43 dBFS).
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Louder, seq: 2))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 6.0 / 14.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-60.0 * 5.0 / 14.0)) < 0.001)

        // Full scale 14 -> 0.0 dBFS on Pocket 4 Pro (known segment-only model), and a stray 15
        // clamps cleanly to 0.0 dBFS without mis-latching `.percent0To100` (subsequent 14 stays 0.0 dBFS).
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 3))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.rightDBFS == 0.0)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 15, right: 15), seq: 4))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.rightDBFS == 0.0)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 40))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.rightDBFS == 0.0)

        // Reset via disconnect/reconnect before checking camera-reported peak and decay.
        session.disconnect()
        #expect(session.audioLevels == nil)
        await session.connect()

        // Camera-reported peak at @6 (14 -> 0 dBFS) updates peak marker even when current is 3 (-47.14 dBFS).
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 3, right: 2, leftPeak: 14), seq: 5))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 11.0 / 14.0)) < 0.001)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Reset again before checking attack + timed decay from clean state.
        session.disconnect()
        await session.connect()

        // Loud transient at 14 (0 dBFS) attacks instantly, then decays smoothly on drop.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 11), seq: 6))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        clock.advance(milliseconds: 500)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 2, right: 2), seq: 7))
        // After 0.5s decay at 26 dB/s: 0 - 13 = -13 dBFS; peak holds at 0 dBFS.
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-13.0)) < 0.001)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Unknown 114-byte payload with scale != 100 clears meter instead of spiking via bestU8Window.
        var unknown114 = [UInt8](repeating: 0, count: 114)
        unknown114[20] = 14
        unknown114[21] = 14
        unknown114[22] = 14
        unknown114[23] = 14
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: unknown114, seq: 8))
        #expect(session.audioLevels == nil)

        // Valid frame again starts clean from fresh ballistics (no stale 0 dBFS peak!).
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 9))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-60.0 * 12.0 / 14.0)) < 0.001)

        // Live signed tenths-of-dB stream starting with a loud `-60...0` packet recovers to `.tenthsDB`
        // once a `-600...-61` reading arrives, and never flips back to `.wholeDB`.
        session.disconnect()
        await session.connect()
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-40, -40]), seq: 10))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-40.0)) < 0.001)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-185, -240, -120, -150]), seq: 11))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-18.5)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-24.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightPeakDBFS ?? 0) - (-15.0)) < 0.001)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-61, -61]), seq: 12))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-6.1)) < 0.001)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-60, -60]), seq: 13))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-6.0)) < 0.001)

        // A malformed frame clears visible levels without forgetting the learned `.tenthsDB` scale.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: [0xFF, 0xFF], seq: 14))
        #expect(session.audioLevels == nil)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-30, -30]), seq: 15))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-3.0)) < 0.001)
    }

    @Test("DJIStationSession decays and clears stale audio levels and clears immediately on playback entry")
    @MainActor
    func sessionStaleAudioDecayAndPlaybackClear() async {
        let transport = AudioTestTransport()
        let clock = AudioTestClock()
        let camera = KitCamera(
            nickname: "Pocket 4 Pro",
            role: "Main",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            logStore: nil
        )
        #expect(session.resolvedModel.isPocket4Pro)

        await session.connect()
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 12), seq: 1))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Within 1.5 s hold window, tickAudioMeterDecay does not decay the active bar.
        clock.advance(milliseconds: 1000)
        session.tickAudioMeterDecay(now: clock.now())
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Past 1.5 s hold (at 1.7 s), bar decays strongly toward floor and peak begins dropping.
        clock.advance(milliseconds: 700)
        session.tickAudioMeterDecay(now: clock.now())
        #expect((session.audioLevels?.leftDBFS ?? 0.0) < -40.0)
        #expect((session.audioLevels?.leftPeakDBFS ?? 0.0) < 0.0)

        // At 2.7 s (still < 4.0 s stale timeout), bar is at floor and peak decayed further.
        let peakAt1700 = session.audioLevels?.leftPeakDBFS ?? 0.0
        clock.advance(milliseconds: 1000)
        session.tickAudioMeterDecay(now: clock.now())
        #expect(session.audioLevels?.leftDBFS == -60.0)
        #expect((session.audioLevels?.leftPeakDBFS ?? 0.0) < peakAt1700)

        // At 4.0 s stale timeout, audioLevels clears to nil so bars never freeze indefinitely.
        clock.advance(milliseconds: 1300)
        session.tickAudioMeterDecay(now: clock.now())
        #expect(session.audioLevels == nil)

        // Fresh audio frame after expiry starts clean from fresh ballistics.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 2))
        #expect(session.audioLevels?.leftDBFS == 0.0)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Codex P2 regression: resuming with quiet audio after >= 4.0 s WITHOUT an intervening
        // decay tick must reset expired ballistics so the old 0.0 dBFS peak is never retained.
        clock.advance(milliseconds: 4500)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 10))
        let expectedQuietDB = -60.0 * 12.0 / 14.0
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - expectedQuietDB) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - expectedQuietDB) < 0.001)

        // Fresh louder frame before playback entry.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Louder, seq: 11))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-60.0 * 6.0 / 14.0)) < 0.001)

        // Entering playback via 0x02/0x80 immediately clears audioLevels and resets ballistics.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeStatus0280Frame(inPlayback: true, seq: 3))
        #expect(session.isInPlaybackMode == true)
        #expect(session.audioLevels == nil)

        // Any stray audio push while still in playback keeps audioLevels nil and must NOT latch
        // `.percent0To100` on a segment-scale session.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: pocket3CaptureRoom0x20, seq: 4))
        #expect(session.audioLevels == nil)

        // Codex P2 regression: a stray signed-Int16 `-180` frame during playback must NOT latch
        // `.tenthsDB` on the live decoder and corrupt subsequent `.wholeDB` readings after exit.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-180, -180]), seq: 12))
        #expect(session.audioLevels == nil)

        // Exiting playback allows subsequent live audio pushes to display cleanly with fresh ballistics
        // and unpoisoned whole-dB + segment-scale decoding.
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeStatus0280Frame(inPlayback: false, seq: 5))
        #expect(session.isInPlaybackMode == false)
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 7, right: 7), seq: 14))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-30.0)) < 0.001)
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-20, -24]), seq: 13))
        #expect(session.audioLevels?.leftDBFS == -20.0)
        #expect(session.audioLevels?.rightDBFS == -24.0)

        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 6))
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-20.0)) < 0.001)
    }

    @Test("DJIStationSession emits bounded, throttled, secret-free cam_audio_status_v2 hex diagnostics")
    @MainActor
    func sessionAudioHexDiagnosticLogging() async {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-audio-diag-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let logStore = SessionLogStore(fileURL: logURL, hydrateFromDisk: false)

        let transport = AudioTestTransport()
        let clock = AudioTestClock()
        let camera = KitCamera(
            nickname: "Pocket 3",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            logStore: logStore
        )
        #expect(session.resolvedModel.isPocket3)

        await session.connect()

        func audioEntries() -> [ActivityLogEntry] {
            logStore.currentEntries().filter { $0.rawCategory == "audio" }
        }

        // First 5 frames after connect always log (even 50 ms apart or identical).
        for idx in 1...5 {
            clock.advance(milliseconds: 50)
            transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: UInt16(idx)))
        }
        let burstEntries = audioEntries()
        #expect(burstEntries.count == 5)
        let allInfoSeverity = burstEntries.allSatisfy { $0.severity == .info }
        let allCameraCategory = burstEntries.allSatisfy { $0.category == .cameras }
        #expect(allInfoSeverity)
        #expect(allCameraCategory)
        let firstMsg = burstEntries.first?.message ?? ""
        #expect(firstMsg.contains("cam_audio_status_v2"))
        #expect(firstMsg.contains("len=114"))
        #expect(firstMsg.contains("scale=pct100"))
        #expect(firstMsg.contains("hex=00 00 00 02 00 03 00 02 00 02 00 64 00 64"))
        #expect(!firstMsg.contains("192.168.8.203"))

        // 6th identical frame even after >2 s does NOT log.
        clock.advance(milliseconds: 3000)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 6))
        #expect(audioEntries().count == 5)

        // Changed frame immediately after the last logged frame (< 2 s) is suppressed when within throttle,
        // so first log a changed frame (since >2 s has passed since frame 5), then verify throttle.
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Louder, seq: 7))
        #expect(audioEntries().count == 6)
        let louderMsg = audioEntries().last?.message ?? ""
        #expect(louderMsg.contains("hex=00 00 00 08 00 03 00 08 00 09 00 64 00 64"))

        // Changed frame only 500 ms later (< 2 s throttle) is suppressed.
        clock.advance(milliseconds: 500)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 8))
        #expect(audioEntries().count == 6)

        // Same new payload arriving 1.6 s later (total 2.1 s since last log) now logs cleanly.
        clock.advance(milliseconds: 1600)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 14), seq: 9))
        #expect(audioEntries().count == 7)

        // Oversized payload (> 128 B) is bounded with ellipsis.
        clock.advance(milliseconds: 2500)
        let oversized = [UInt8](repeating: 0xAB, count: 200)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: oversized, seq: 10))
        #expect(audioEntries().count == 8)
        let oversizedMsg = audioEntries().last?.message ?? ""
        #expect(oversizedMsg.contains("len=200"))
        #expect(oversizedMsg.contains("decoded=nil"))
        #expect(oversizedMsg.hasSuffix("..."))

        // Codex P2 regression: per-connection cap prevents continuous multi-camera audio from
        // evicting the 500-entry Activity Log ring buffer or rotating the 256 KB disk log.
        for step in 0..<30 {
            clock.advance(milliseconds: 2500)
            let seg = UInt16(step % 15)
            transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: seg, right: seg), seq: UInt16(20 + step)))
        }
        #expect(audioEntries().count == DJIStationSession.audioDiagMaxPerConnection)

        // Disconnect + reconnect resets both initial burst and per-connection budget.
        session.disconnect()
        await session.connect()
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: openCineLive1Quiet, seq: 99))
        #expect(audioEntries().count == DJIStationSession.audioDiagMaxPerConnection + 1)

        // Short (< 14 B) non-Pocket-V2 payloads (e.g. signed Int16) omit the Pocket V2 `scale=` label
        // so logs never misreport `scale=pct100` on an Int16 tenths-dB frame.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-185, -240]), seq: 100))
        let shortMsg = audioEntries().last?.message ?? ""
        #expect(shortMsg.contains("len=4"))
        #expect(!shortMsg.contains("scale="))
    }

    @Test("AudioChannelLevel Codable backward compatibility preserves optional peak fields")
    func audioChannelLevelCodableBackwardCompatibility() throws {
        let legacyJSON = Data(#"{"leftDBFS":-18.0,"rightDBFS":-22.5}"#.utf8)
        let decoded = try JSONDecoder().decode(AudioChannelLevel.self, from: legacyJSON)
        #expect(decoded == AudioChannelLevel(leftDBFS: -18.0, rightDBFS: -22.5))
        #expect(decoded.leftPeakDBFS == nil)
        #expect(decoded.rightPeakDBFS == nil)

        let withPeaks = AudioChannelLevel(
            leftDBFS: -24.0,
            rightDBFS: -26.0,
            leftPeakDBFS: -12.0,
            rightPeakDBFS: -14.0
        )
        let encoded = try JSONEncoder().encode(withPeaks)
        let roundTripped = try JSONDecoder().decode(AudioChannelLevel.self, from: encoded)
        #expect(roundTripped == withPeaks)
    }
}
