import Foundation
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
    @Test("Pocket V2 decoding is strictly monotonic across 0...100 with zero 14->15 cliff")
    func pocketV2MonotonicZeroToHundred() {
        var previousLeft = -Double.infinity
        var previousRight = -Double.infinity

        for percent in 0...100 {
            let raw = makePocketV2Payload(left: UInt16(percent), right: UInt16(percent))
            let decoded = DJIAudioMeterDecoder.decode(raw: raw)
            #expect(decoded != nil)
            let left = decoded?.leftDBFS ?? -999
            let right = decoded?.rightDBFS ?? -999
            #expect(left > previousLeft)
            #expect(right > previousRight)
            previousLeft = left
            previousRight = right
        }

        let level0 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 0, right: 0))
        let level14 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 14, right: 14))
        let level15 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 15, right: 15))
        let level80 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 80, right: 80))
        let level95 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 95, right: 95))
        let level100 = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 100, right: 100))

        #expect(level0?.leftDBFS == -60.0)
        #expect(level0?.rightDBFS == -60.0)
        #expect(abs((level14?.leftDBFS ?? 0) - (-51.6)) < 0.001)
        #expect(abs((level15?.leftDBFS ?? 0) - (-51.0)) < 0.001)
        #expect((level14?.leftDBFS ?? 0) < (level15?.leftDBFS ?? -999))
        // Exact color threshold boundaries: 80% == -12.0 dBFS (orange), 95% == -3.0 dBFS (red).
        #expect(level80?.leftDBFS == -12.0)
        #expect(level95?.leftDBFS == -3.0)
        #expect(level100?.leftDBFS == 0.0)
        #expect(level100?.rightDBFS == 0.0)

        // Quiet room values (2...14) must stay well below orange (-12 dBFS) and red (-3 dBFS).
        for quiet in 2...14 {
            let decoded = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: UInt16(quiet), right: UInt16(quiet)))
            #expect((decoded?.leftDBFS ?? 0) < -50.0)
            #expect((decoded?.rightDBFS ?? 0) < -50.0)
        }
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
        // Current left = 20 (-48 dBFS), camera-held left peak = 100 (0 dBFS), right = 15 (-51 dBFS).
        let raw = makePocketV2Payload(left: 20, right: 15, leftPeak: 100)
        let decoded = DJIAudioMeterDecoder.decode(raw: raw)
        #expect(abs((decoded?.leftDBFS ?? 0) - (-48.0)) < 0.001)
        #expect(decoded?.leftPeakDBFS == 0.0)
        #expect(abs((decoded?.rightDBFS ?? 0) - (-51.0)) < 0.001)
        #expect(abs((decoded?.rightPeakDBFS ?? 0) - (-51.0)) < 0.001)

        var filter = AudioMeterBallisticsFilter()
        let t0 = MonotonicInstant(.seconds(1))
        let smoothed = filter.process(decoded!, at: t0)
        #expect(abs((smoothed.leftDBFS ?? 0) - (-48.0)) < 0.001)
        #expect(smoothed.leftPeakDBFS == 0.0)

        // Peak holds at 0 dBFS for 1.5 s even while current stays quiet.
        let t1 = t0 + .milliseconds(1000)
        let quiet = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 10, right: 10, leftPeak: 10))!
        let held = filter.process(quiet, at: t1)
        #expect(held.leftPeakDBFS == 0.0)

        // Advance past hold expiry (to 1.5s), then 0.5s into decay (peak would decay to -6 dBFS):
        // a new camera-reported peak of -3 dBFS (95%) with quiet -48 dBFS (20%) current must win
        // over the decayed -6 dBFS peak and restart the peak hold!
        let t2 = t0 + .milliseconds(1500)
        _ = filter.process(quiet, at: t2)
        let t3 = t2 + .milliseconds(500)
        let midPeak = DJIAudioMeterDecoder.decode(raw: makePocketV2Payload(left: 20, right: 20, leftPeak: 95))!
        let grabbed = filter.process(midPeak, at: t3)
        #expect(abs((grabbed.leftDBFS ?? 0) - (-48.0)) < 0.001)
        #expect(abs((grabbed.leftPeakDBFS ?? 0) - (-3.0)) < 0.001)

        // Verify the newly grabbed -3 dBFS peak holds cleanly for another 1.0 s.
        let t4 = t3 + .milliseconds(1000)
        let stillHeld = filter.process(quiet, at: t4)
        #expect(abs((stillHeld.leftPeakDBFS ?? 0) - (-3.0)) < 0.001)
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

        // StreamDecoder never flips scale from .wholeDB to .tenthsDB mid-stream.
        var wholeStream = DJIAudioMeterDecoder.StreamDecoder()
        let startWhole = wholeStream.decode(raw: makeInt16LEPayload([-60, -60]))
        #expect(startWhole?.leftDBFS == -60.0)
        #expect(wholeStream.decode(raw: makeInt16LEPayload([-61, -61])) == nil)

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

    @Test("DJIStationSession decodes live cam_audio_status_v2 without 14->15 spikes and resets on disconnect")
    @MainActor
    func sessionLiveAudioMeterDecodingAndReset() async {
        let transport = AudioTestTransport()
        let clock = AudioTestClock()
        let camera = KitCamera(
            nickname: "Pocket 4P",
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
            now: { clock.now() }
        )

        await session.connect()
        #expect(session.audioLevels == nil)

        // Quiet room audio at 14/100 must NOT clip to 0 dBFS!
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 14, right: 12), seq: 1))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-51.6)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-52.8)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-51.6)) < 0.001)

        // Crossing 14 -> 15 rises smoothly by +0.6 dB (no cliff drop!).
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 15, right: 15), seq: 2))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-51.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-51.0)) < 0.001)

        // Camera-reported peak at @6 (100 -> 0 dBFS) updates peak marker even when current is 20 (-48 dBFS).
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 20, right: 20, leftPeak: 100), seq: 20))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-48.0)) < 0.001)
        #expect(session.audioLevels?.leftPeakDBFS == 0.0)

        // Reset via disconnect/reconnect before checking attack/decay from clean state.
        session.disconnect()
        await session.connect()

        // Loud speech transient at 80/100 (-12 dBFS) attacks instantly, then decays smoothly on drop.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 80, right: 70), seq: 3))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-12.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)

        clock.advance(milliseconds: 500)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 10, right: 10), seq: 4))
        // After 0.5s decay at 26 dB/s: -12 - 13 = -25 dBFS; peak holds at -12 dBFS.
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-25.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)

        // Unknown 114-byte payload with scale != 100 clears meter instead of spiking via bestU8Window.
        var unknown114 = [UInt8](repeating: 0, count: 114)
        unknown114[20] = 14
        unknown114[21] = 14
        unknown114[22] = 14
        unknown114[23] = 14
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: unknown114, seq: 5))
        #expect(session.audioLevels == nil)

        // Valid frame again starts clean from fresh ballistics (no stale -12 dBFS peak!).
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 10, right: 10), seq: 6))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-54.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-54.0)) < 0.001)

        // Disconnect clears audioLevels and resets ballistics.
        session.disconnect()
        #expect(session.audioLevels == nil)

        // Reconnect starts fresh without prior peak hold.
        await session.connect()
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makePocketV2Payload(left: 5, right: 5), seq: 7))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-57.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-57.0)) < 0.001)

        // Live signed tenths-of-dB stream latches `.tenthsDB` cleanly and stays monotonic across -61 -> -60.
        session.disconnect()
        await session.connect()
        clock.advance(milliseconds: 100)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-185, -240, -120, -150]), seq: 8))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-18.5)) < 0.001)
        #expect(abs((session.audioLevels?.rightDBFS ?? 0) - (-24.0)) < 0.001)
        #expect(abs((session.audioLevels?.leftPeakDBFS ?? 0) - (-12.0)) < 0.001)
        #expect(abs((session.audioLevels?.rightPeakDBFS ?? 0) - (-15.0)) < 0.001)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-61, -61]), seq: 9))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-6.1)) < 0.001)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-60, -60]), seq: 10))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-6.0)) < 0.001)

        // A malformed frame clears visible levels without forgetting the learned `.tenthsDB` scale.
        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: [0xFF, 0xFF], seq: 11))
        #expect(session.audioLevels == nil)

        clock.advance(milliseconds: 50)
        transport.lastOnFrame?(makeAudioSubscribeFrame(raw: makeInt16LEPayload([-30, -30]), seq: 12))
        #expect(abs((session.audioLevels?.leftDBFS ?? 0) - (-3.0)) < 0.001)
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
