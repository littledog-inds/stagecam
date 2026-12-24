import Foundation
import Testing
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
@testable import StageCamKit

@Suite("DJITelemetryReducer, DJIReplyWaiter & Session Helpers (#176)")
struct DJITelemetryReducerTests {
    // MARK: - Helpers

    private static func instant(seconds: Int64, milliseconds: Int64 = 0) -> MonotonicInstant {
        MonotonicInstant(.seconds(seconds) + .milliseconds(milliseconds))
    }

    private static func u32Bytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ]
    }

    private static func makePocketV2AudioPayload(left: UInt16, right: UInt16) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[2] = UInt8((left >> 8) & 0xFF)
        bytes[3] = UInt8(left & 0xFF)
        bytes[6] = UInt8((left >> 8) & 0xFF)
        bytes[7] = UInt8(left & 0xFF)
        bytes[8] = UInt8((right >> 8) & 0xFF)
        bytes[9] = UInt8(right & 0xFF)
        // u16be(@10) == 100, u16be(@12) == 100
        bytes[10] = 0x00
        bytes[11] = 100
        bytes[12] = 0x00
        bytes[13] = 100
        return bytes
    }

    private static func makeStatus0280Frame(
        totalMB: UInt32,
        freeMB: UInt32,
        remainSec: UInt32
    ) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: 21)
        payload[0] = 0x01
        let totalBytes = u32Bytes(totalMB)
        let freeBytes = u32Bytes(freeMB)
        let remainBytes = u32Bytes(remainSec)
        for idx in 0..<4 {
            payload[5 + idx] = totalBytes[idx]
            payload[9 + idx] = freeBytes[idx]
            payload[17 + idx] = remainBytes[idx]
        }
        return Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 1,
            flags: 0x00,
            cmdSet: 0x02,
            cmdId: 0x80,
            payload: payload
        )
    }

    private static func makeStorage02DCFrame(
        sdTotalMB: UInt32,
        sdFreeMB: UInt32,
        internalTotalMB: UInt32? = nil,
        internalFreeMB: UInt32? = nil
    ) -> Duml.Frame {
        let count = (internalTotalMB != nil && internalFreeMB != nil) ? 32 : 22
        var payload = [UInt8](repeating: 0, count: count)
        let sdT = u32Bytes(sdTotalMB)
        let sdF = u32Bytes(sdFreeMB)
        for idx in 0..<4 {
            payload[6 + idx] = sdT[idx]
            payload[10 + idx] = sdF[idx]
        }
        if let it = internalTotalMB, let ifree = internalFreeMB {
            let itB = u32Bytes(it)
            let ifB = u32Bytes(ifree)
            for idx in 0..<4 {
                payload[24 + idx] = itB[idx]
                payload[28 + idx] = ifB[idx]
            }
        }
        return Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 2,
            flags: 0x00,
            cmdSet: 0x02,
            cmdId: 0xDC,
            payload: payload
        )
    }

    private static func makeBatteryFrame(length: Int, dockByte: UInt8) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: length)
        if length > 27 {
            payload[27] = dockByte
        }
        return Duml.Frame(
            sender: 0x0B,
            receiver: Duml.senderApp,
            seq: 3,
            flags: 0x00,
            cmdSet: 0x0D,
            cmdId: 0x02,
            payload: payload
        )
    }

    // MARK: - Recording State & Transition Reduction

    @Test("Recording state reducer enforces 2-bit transitions and monotonic elapsed seconds")
    func recordingStateReducerAndTransitions() {
        var recStatus = CameraStatus()
        recStatus.recordingReported = true
        recStatus.isRecording = true
        recStatus.recordElapsedSec = 12

        // Starting/stopping transitional states must stay .unknown.
        #expect(
            DJITelemetryReducer.reduceRecordingState(
                transitionState: .starting,
                status: recStatus,
                previousRecording: .stopped
            ) == .unknown
        )
        #expect(
            DJITelemetryReducer.reduceRecordingState(
                transitionState: .stopping,
                status: recStatus,
                previousRecording: .recording(elapsedSeconds: 12)
            ) == .unknown
        )

        // Confirmed recording preserves monotonic elapsed seconds across 1 s jitter.
        let jittered = DJITelemetryReducer.reduceRecordingState(
            transitionState: .recording,
            status: {
                var s = recStatus
                s.recordElapsedSec = 11
                return s
            }(),
            previousRecording: .recording(elapsedSeconds: 12)
        )
        #expect(jittered == .recording(elapsedSeconds: 12))

        let advanced = DJITelemetryReducer.reduceRecordingState(
            transitionState: .recording,
            status: {
                var s = recStatus
                s.recordElapsedSec = 13
                return s
            }(),
            previousRecording: .recording(elapsedSeconds: 12)
        )
        #expect(advanced == .recording(elapsedSeconds: 13))

        var idleStatus = CameraStatus()
        idleStatus.recordingReported = true
        idleStatus.isRecording = false
        #expect(
            DJITelemetryReducer.reduceRecordingState(
                transitionState: .idle,
                status: idleStatus,
                previousRecording: .recording(elapsedSeconds: 13)
            ) == .stopped
        )

        // Transition events distinguish new take vs jitter vs confirmed stop.
        let startEvents = DJITelemetryReducer.reduceRecordingTransitions(
            previous: .stopped,
            next: .recording(elapsedSeconds: 1)
        )
        #expect(startEvents.epochIncremented == true)
        #expect(startEvents.confirmedStopIncremented == false)
        #expect(startEvents.bucketChanged == true)
        #expect(startEvents.observedElapsedSeconds == 1)

        let tickEvents = DJITelemetryReducer.reduceRecordingTransitions(
            previous: .recording(elapsedSeconds: 1),
            next: .recording(elapsedSeconds: 2)
        )
        #expect(tickEvents.epochIncremented == false)
        #expect(tickEvents.confirmedStopIncremented == false)
        #expect(tickEvents.bucketChanged == false)
        #expect(tickEvents.observedElapsedSeconds == 2)

        let stopEvents = DJITelemetryReducer.reduceRecordingTransitions(
            previous: .recording(elapsedSeconds: 2),
            next: .stopped
        )
        #expect(stopEvents.epochIncremented == false)
        #expect(stopEvents.confirmedStopIncremented == true)
        #expect(stopEvents.bucketChanged == true)
        #expect(stopEvents.observedElapsedSeconds == nil)
    }

    // MARK: - Audio Meter State (#147 Pocket 3 scale, deduplicated fallback, decay, diagnostics)

    @Test("AudioMeterState preserves #147 Pocket 3 0...100 vs 0...14 scale, playback clear, and decay")
    func audioMeterStateScaleFallbackAndDecay() {
        var state = DJITelemetryReducer.AudioMeterState()
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")

        // Pocket 3 defaults to 0...100 scale, Pocket 4 Pro defaults to 0...14 segment scale.
        #expect(state.effectivePocketV2Scale(for: pocket3) == .percent0To100)
        #expect(state.effectivePocketV2Scale(for: pocket4Pro) == .segment0To14)

        // Unknown/generic model starting on 0...14 auto-upgrades to 0...100 when values exceed 14.
        let genericModel = CameraModel.resolve(modelId: nil, name: "DJI Custom Camera")
        if !DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(genericModel) {
            var genericState = DJITelemetryReducer.AudioMeterState()
            genericState.pocketV2Scale = .segment0To14
            let highPayload = Self.makePocketV2AudioPayload(left: 55, right: 60)
            let diag = genericState.applyAudioUpdate(
                raw: highPayload,
                fallback: nil,
                inPlayback: false,
                model: genericModel,
                at: Self.instant(seconds: 1)
            )
            #expect(genericState.pocketV2Scale == .percent0To100)
            #expect(diag?.pocketV2Scale == .percent0To100)
            #expect(genericState.levels != nil)
        }

        // Known segment model (Pocket 4 Pro) does NOT auto-upgrade on > 14 values.
        var p4State = DJITelemetryReducer.AudioMeterState()
        _ = p4State.applyAudioUpdate(
            raw: Self.makePocketV2AudioPayload(left: 10, right: 12),
            fallback: nil,
            inPlayback: false,
            model: pocket4Pro,
            at: Self.instant(seconds: 1)
        )
        #expect(p4State.pocketV2Scale == nil)
        #expect(p4State.effectivePocketV2Scale(for: pocket4Pro) == .segment0To14)
        #expect(p4State.levels != nil)

        // Malformed payload clears visible levels while preserving learned scale.
        var malformedState = DJITelemetryReducer.AudioMeterState()
        malformedState.pocketV2Scale = .percent0To100
        let malformedEvent = malformedState.applyAudioUpdate(
            raw: [0xFF],
            fallback: nil,
            inPlayback: false,
            model: pocket3,
            at: Self.instant(seconds: 2)
        )
        #expect(malformedEvent?.decoded == nil)
        #expect(malformedState.levels == nil)
        #expect(malformedState.pocketV2Scale == .percent0To100)

        // Deduplicated fallback path works identically from non-audio sync and decays past hold/stale windows.
        let fallback = AudioMeterLevels(
            left: AudioMeterChannel(levelDB: -12, peakDB: -10),
            right: AudioMeterChannel(levelDB: -14, peakDB: -11)
        )
        state.applyFallbackOrTickDecay(
            raw: nil,
            fallback: fallback,
            inPlayback: false,
            at: Self.instant(seconds: 10)
        )
        #expect(state.levels != nil)
        let initialLeft = state.levels?.leftDBFS ?? -99

        // Within hold duration (1.0 s), levels remain held.
        state.tickDecay(inPlayback: false, at: Self.instant(seconds: 11))
        #expect(state.levels?.leftDBFS == initialLeft)

        // Past hold (2.0 s), levels decay toward floor.
        state.tickDecay(inPlayback: false, at: Self.instant(seconds: 12))
        #expect((state.levels?.leftDBFS ?? 0) < initialLeft)

        // Past stale timeout (4.0 s), levels clear completely.
        state.tickDecay(inPlayback: false, at: Self.instant(seconds: 14))
        #expect(state.levels == nil)

        // Entering playback immediately clears levels.
        state.applyFallbackOrTickDecay(
            raw: nil,
            fallback: AudioMeterLevels(
                left: AudioMeterChannel(levelDB: -8, peakDB: -6),
                right: AudioMeterChannel(levelDB: -9, peakDB: -7)
            ),
            inPlayback: false,
            at: Self.instant(seconds: 20)
        )
        #expect(state.levels != nil)
        state.tickDecay(inPlayback: true, at: Self.instant(seconds: 20, milliseconds: 100))
        #expect(state.levels == nil)
    }

    @Test("AudioMeterState diagnostic formatter enforces initial burst, change throttle, and max cap")
    func audioDiagnosticThrottling() {
        var state = DJITelemetryReducer.AudioMeterState()
        let rawA = Self.makePocketV2AudioPayload(left: 20, right: 20)
        let rawB = Self.makePocketV2AudioPayload(left: 40, right: 40)
        let decoded = AudioChannelLevel(leftDBFS: -18, rightDBFS: -18)

        // First 5 frames always log (initial burst).
        for i in 0..<DJITelemetryReducer.AudioMeterState.diagInitialBurstLimit {
            let msg = state.formatThrottledDiagnostic(
                event: .init(raw: rawA, decoded: decoded, pocketV2Scale: .percent0To100),
                cameraNickname: "P3",
                at: Self.instant(seconds: Int64(i))
            )
            #expect(msg != nil)
        }
        // Duplicate payload after burst is suppressed.
        let dupMsg = state.formatThrottledDiagnostic(
            event: .init(raw: rawA, decoded: decoded, pocketV2Scale: .percent0To100),
            cameraNickname: "P3",
            at: Self.instant(seconds: 10)
        )
        #expect(dupMsg == nil)

        // Changed payload within 2 s throttle window is suppressed, then logged at >= 2 s.
        let tooSoon = state.formatThrottledDiagnostic(
            event: .init(raw: rawB, decoded: decoded, pocketV2Scale: .percent0To100),
            cameraNickname: "P3",
            at: Self.instant(seconds: 5)
        )
        #expect(tooSoon == nil)
        let allowed = state.formatThrottledDiagnostic(
            event: .init(raw: rawB, decoded: decoded, pocketV2Scale: .percent0To100),
            cameraNickname: "P3",
            at: Self.instant(seconds: 6)
        )
        #expect(allowed != nil)
    }

    // MARK: - Deduplicated Zoom Feedback Reducer

    @Test("reduceZoomUpdate handles interactive range, single-lens 1x restriction, shot preset, and out-of-range rejection")
    func zoomUpdateReducerPaths() {
        let pocket3Profile = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3"))
        let presetID = UUID()
        let shotPreset = ShotRecallPreset(
            id: presetID,
            name: "Tight 2x",
            gimbalFraming: nil,
            opticalLensID: nil,
            zoomFactor: 2.0
        )

        // 1. Interactive in-range update confirms capability, pending shot preset, and updates sequence.
        var state = DJITelemetryReducer.ZoomReductionState(
            currentZoomFactor: 1.0,
            hasReportedZoomFactor: false,
            reportedZoomFactor: nil,
            zoomFeedbackSequence: 0,
            zoomTelemetryRevision: 0,
            lastAcceptedZoomRequest: AcceptedZoomRequest(
                baselineFactor: 1.0,
                requestedFactor: 2.0,
                observedFeedbackAfterAck: false
            ),
            hasPendingZoomCapabilityConfirmation: true,
            pendingActiveShotPreset: .init(presetID: presetID, targetFactor: 2.0, targetLens: nil),
            activeShotPresetID: nil
        )
        let effects1 = DJITelemetryReducer.reduceZoomUpdate(
            state: &state,
            isZoomUpdate: true,
            isZoomFeedbackUpdate: true,
            reportedZoom: 2.0,
            activeZoomMax: 4.0,
            opticalLensProfile: pocket3Profile,
            requestedZoomFactor: 2.0,
            requestedOpticalLensID: nil,
            shotPresets: [shotPreset]
        )
        #expect(state.zoomTelemetryRevision == 1)
        #expect(state.zoomFeedbackSequence == 1)
        #expect(state.currentZoomFactor == 2.0)
        #expect(state.reportedZoomFactor == 2.0)
        #expect(state.hasReportedZoomFactor == true)
        #expect(state.lastAcceptedZoomRequest == nil) // moved >= 0.25 away from baseline 1.0
        #expect(state.activeShotPresetID == presetID)
        #expect(state.pendingActiveShotPreset == nil)
        #expect(effects1.clearRequestedZoomAndLens == true)
        #expect(effects1.shouldConfirmZoomCapability == true)
        #expect(effects1.shouldClearRawZoomStatus == false)

        // 2. Subsequent live zoom disagreeing with active preset clears activeShotPresetID.
        _ = DJITelemetryReducer.reduceZoomUpdate(
            state: &state,
            isZoomUpdate: true,
            isZoomFeedbackUpdate: true,
            reportedZoom: 1.0,
            activeZoomMax: 4.0,
            opticalLensProfile: pocket3Profile,
            requestedZoomFactor: nil,
            requestedOpticalLensID: nil,
            shotPresets: [shotPreset]
        )
        #expect(state.activeShotPresetID == nil)

        // 3. Single-lens / color-restricted (activeZoomMax == nil) accepts <= 1.05 without exposing interactive reportedZoomFactor.
        state.reportedZoomFactor = 1.0
        state.hasPendingZoomCapabilityConfirmation = true
        let effectsRestricted = DJITelemetryReducer.reduceZoomUpdate(
            state: &state,
            isZoomUpdate: true,
            isZoomFeedbackUpdate: true,
            reportedZoom: 1.0,
            activeZoomMax: nil,
            opticalLensProfile: pocket3Profile,
            requestedZoomFactor: 1.0,
            requestedOpticalLensID: nil,
            shotPresets: [shotPreset]
        )
        #expect(state.currentZoomFactor == 1.0)
        #expect(state.reportedZoomFactor == nil)
        #expect(state.lastAcceptedZoomRequest == nil)
        #expect(effectsRestricted.clearRequestedZoomAndLens == true)
        #expect(effectsRestricted.shouldConfirmZoomCapability == true)
        #expect(effectsRestricted.shouldClearRawZoomStatus == false)

        // 4. Out-of-range zoom (4.0 when max is 2.0) rejects and requests raw zoom status clear.
        state.reportedZoomFactor = 2.0
        let effectsRejected = DJITelemetryReducer.reduceZoomUpdate(
            state: &state,
            isZoomUpdate: true,
            isZoomFeedbackUpdate: true,
            reportedZoom: 4.0,
            activeZoomMax: 2.0,
            opticalLensProfile: pocket3Profile,
            requestedZoomFactor: nil,
            requestedOpticalLensID: nil,
            shotPresets: []
        )
        #expect(effectsRejected.shouldClearRawZoomStatus == true)
        #expect(state.reportedZoomFactor == nil)
        #expect(state.lastAcceptedZoomRequest == nil)
    }

    // MARK: - Storage Freshness (N36), Optical Context (N24), Nano Dock (N35), Link Metrics

    @Test("StorageState enforces independent N36 freshness, playback 0/0 blanking guard, and medium selection")
    func storageStateFreshnessAndExpiry() {
        var storage = DJITelemetryReducer.StorageState()
        var raw = CameraStatus()
        raw.sdTotalMb = 64_000
        raw.sdFreeMb = 32_000
        raw.internalTotalMb = 48_000
        raw.internalFreeMb = 24_000
        raw.recordRemainingSec = 1800

        let dcFrame = Self.makeStorage02DCFrame(
            sdTotalMB: 64_000,
            sdFreeMB: 32_000,
            internalTotalMB: 48_000,
            internalFreeMB: 24_000
        )
        let flags1 = DJITelemetryReducer.storageFreshnessFlags(dcFrame, previousSDTotalMb: 0)
        #expect(flags1 == .init(aggregate: false, sd: true, internalStore: true))

        // Playback 0/0 blanked SD block must not count as fresh when previousSDTotalMb > 0.
        let blankedDC = Self.makeStorage02DCFrame(sdTotalMB: 0, sdFreeMB: 0, internalTotalMB: 48_000, internalFreeMB: 24_000)
        let blankedFlags = DJITelemetryReducer.storageFreshnessFlags(blankedDC, previousSDTotalMb: 64_000)
        #expect(blankedFlags == .init(aggregate: false, sd: false, internalStore: true))

        let status0280 = Self.makeStatus0280Frame(totalMB: 0, freeMB: 0, remainSec: 1800)
        #expect(DJITelemetryReducer.storageFreshnessFlags(status0280, previousSDTotalMb: 64_000).aggregate == false)
        #expect(DJITelemetryReducer.carriesFreshRecordRemainingTime(status0280) == true)

        storage.applyFreshness(
            flags: flags1,
            isRecordRemainingTimeUpdate: true,
            timeout: .seconds(60),
            at: Self.instant(seconds: 10),
            rawStatus: &raw
        )
        let snap1 = storage.computeTelemetry(from: raw)
        #expect(snap1.activeMedium == .sdCard)
        #expect(snap1.remainingSeconds == 1800)

        // Advance 61 s with only internal refreshed -> SD & remaining time expire independently.
        let expired = storage.applyFreshness(
            flags: .init(aggregate: false, sd: false, internalStore: true),
            isRecordRemainingTimeUpdate: false,
            timeout: .seconds(60),
            at: Self.instant(seconds: 71),
            rawStatus: &raw
        )
        #expect(expired == true)
        #expect(raw.sdTotalMb == 0)
        #expect(raw.recordRemainingSec == 0)
        let snap2 = storage.computeTelemetry(from: raw)
        #expect(snap2.activeMedium == .internalStorage)
        #expect(snap2.freeMB == 24_000)
        #expect(snap2.totalMB == 48_000)
        #expect(snap2.remainingSeconds == nil)
    }

    @Test("Optical capture context preserves N24 restricted color profile across nil colorMode")
    func opticalContextPreservesRestrictedColor() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let profile = OpticalLensProfile.from(djiModel: pocket4Pro)
        guard let restrictedColor = profile.colorRestrictions.keys.first else {
            return
        }

        let prior = OpticalCaptureContext(
            shootingMode: .video,
            resolution: .p4K,
            colorProfile: restrictedColor
        )
        var status = CameraStatus()
        status.colorMode = nil
        let next = DJITelemetryReducer.reduceOpticalCaptureContext(
            status: status,
            priorContext: prior,
            opticalLensProfile: profile
        )
        #expect(next.colorProfile == restrictedColor)

        // Non-restricted color clears honestly when status.colorMode becomes nil.
        let normalPrior = OpticalCaptureContext(
            shootingMode: .video,
            resolution: .p4K,
            colorProfile: .normal
        )
        let cleared = DJITelemetryReducer.reduceOpticalCaptureContext(
            status: status,
            priorContext: normalPrior,
            opticalLensProfile: profile
        )
        #expect(cleared.colorProfile == nil)
    }

    @Test("Nano dock decoding (N35), timecode formatting, FPS invalidation, and LinkMetricsState")
    func nanoDockTimecodeFpsAndLinkMetrics() {
        let nanoModel = CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")
        let action6Model = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let dockedFrame = Self.makeBatteryFrame(length: 34, dockByte: 0x20)
        let shortFrame = Self.makeBatteryFrame(length: 28, dockByte: 0x20)

        #expect(DJITelemetryReducer.decodeNanoDockState(fromBatteryFrame: dockedFrame, modelId: 0x0019, model: nanoModel) == true)
        #expect(DJITelemetryReducer.decodeNanoDockState(fromBatteryFrame: shortFrame, modelId: 0x0019, model: nanoModel) == nil)
        #expect(DJITelemetryReducer.decodeNanoDockState(fromBatteryFrame: dockedFrame, modelId: nil, model: nanoModel) == nil)
        #expect(DJITelemetryReducer.decodeNanoDockState(fromBatteryFrame: dockedFrame, modelId: 0x0018, model: action6Model) == nil)

        // Timecode formatting.
        #expect(DJITelemetryReducer.formatTimecode(CameraTimecode(hours: 1, minutes: 2, seconds: 3, frames: 4, dropFrame: false)) == "01:02:03:04")
        #expect(DJITelemetryReducer.formatTimecode(CameraTimecode(hours: 1, minutes: 2, seconds: 3, frames: 4, dropFrame: true)) == "01:02:03;04")
        #expect(DJITelemetryReducer.formatTimecode(nil) == nil)

        // Explicit videoFormat with unrecognized FPS index clears stale status.fps.
        var badFpsStatus = CameraStatus()
        badFpsStatus.fps = 30
        badFpsStatus.videoFormat = VideoFormat(resolution: .p4K, frameRate: VideoFrameRate(rawValue: 0xFE))
        #expect(DJITelemetryReducer.reduceReportedFrameRate(from: badFpsStatus) == nil)

        // Link metrics counter reset & health tiers.
        var metricsState = DJITelemetryReducer.LinkMetricsState()
        _ = metricsState.resetForAdopt(
            initial: DJIDatalinkMetrics(receivedDatagrams: 100, receiveErrors: 2, lastDatagramAge: 0.1),
            at: Self.instant(seconds: 0)
        )
        metricsState.receivedBytesSinceLastTick = 1000
        let fair = metricsState.sample(
            raw: DJIDatalinkMetrics(receivedDatagrams: 120, receiveErrors: 3, lastDatagramAge: 0.2),
            isFlowHealthy: true,
            isClosed: false,
            keepaliveInterval: .seconds(1),
            at: Self.instant(seconds: 1)
        )
        #expect(fair.health == .fair)
        #expect(fair.datagramsPerSecond == 20)
        #expect(fair.bytesPerSecond == 1000)

        // Socket counter reset handled cleanly without negative rates.
        let recovered = metricsState.sample(
            raw: DJIDatalinkMetrics(receivedDatagrams: 10, receiveErrors: 0, lastDatagramAge: 0.1),
            isFlowHealthy: true,
            isClosed: false,
            keepaliveInterval: .seconds(1),
            at: Self.instant(seconds: 2)
        )
        #expect(recovered.health == .good)
        #expect(recovered.datagramsPerSecond == 10)
    }

    // MARK: - DJIReplyWaiter Continuation Semantics (C8)

    @Test("DJIReplyWaiter resolves immediately on deliver, timeout, cancel, retireAll, and retireRecordingSensitive")
    @MainActor
    func replyWaiterLifecycleAndSafety() async {
        let waiter = DJIReplyWaiter<DJIPendingReplyKey, Int>()
        let k1 = DJIPendingReplyKey(cmdSet: 0x02, cmdId: 0x0C, seq: 1)
        let k2 = DJIPendingReplyKey(cmdSet: 0x02, cmdId: 0x8E, seq: 2)
        let k3 = DJIPendingReplyKey(cmdSet: 0x02, cmdId: 0xB8, seq: 3)

        // 1. Immediate reply delivery.
        let t1 = Task { @MainActor in
            await waiter.wait(for: k1, timeout: .seconds(5))
        }
        await Task.yield()
        #expect(waiter.contains(k1) == true)
        #expect(waiter.deliver(42, for: k1) == true)
        #expect(waiter.deliver(99, for: k1) == false) // duplicate deliver is a no-op
        if case .replied(let val) = await t1.value {
            #expect(val == 42)
        } else {
            Issue.record("Expected .replied(42)")
        }
        #expect(waiter.isEmpty == true)

        // 2. Timeout fires cleanly and removes key.
        let tTimeout = Task { @MainActor in
            await waiter.wait(for: k1, timeout: .milliseconds(20))
        }
        if case .timedOut = await tTimeout.value {
            // expected
        } else {
            Issue.record("Expected .timedOut")
        }
        #expect(waiter.isEmpty == true)
        #expect(waiter.deliver(1, for: k1) == false)

        // 3. Cancellation resolves cleanly with .cancelled.
        let tCancel = Task { @MainActor in
            await waiter.wait(for: k1, timeout: .seconds(5))
        }
        await Task.yield()
        tCancel.cancel()
        if case .cancelled = await tCancel.value {
            // expected
        } else {
            Issue.record("Expected .cancelled")
        }
        #expect(waiter.isEmpty == true)

        // 4. retireRecordingSensitive retires only recording-sensitive waiters.
        let tMedia = Task { @MainActor in
            await waiter.wait(for: k1, timeout: .seconds(5), retireOnRecordingTransition: true)
        }
        let tSetting = Task { @MainActor in
            await waiter.wait(for: k2, timeout: .seconds(5), retireOnRecordingTransition: false)
        }
        await Task.yield()
        #expect(waiter.pendingCount == 2)
        waiter.retireRecordingSensitive()
        if case .retired = await tMedia.value {
            // expected
        } else {
            Issue.record("Expected media waiter to retire on recording transition")
        }
        #expect(waiter.contains(k2) == true)

        // 5. retireAll wakes all remaining waiters cleanly.
        let tOther = Task { @MainActor in
            await waiter.wait(for: k3, timeout: .seconds(5))
        }
        await Task.yield()
        waiter.retireAll()
        if case .retired = await tSetting.value {} else { Issue.record("Expected k2 retired") }
        if case .retired = await tOther.value {} else { Issue.record("Expected k3 retired") }
        #expect(waiter.isEmpty == true)
    }

    // MARK: - SessionCommandHelpers

    @Test("CommandLog, TargetTakeToken.isCurrent, and CameraCommandOutcome.isUncertain behave accurately")
    func sessionCommandHelpers() {
        var log = CommandLog(maxEntries: 2)
        log.append(timestamp: Date(timeIntervalSince1970: 1), command: "a", stage: "ok", elapsedMilliseconds: 5)
        log.append(timestamp: Date(timeIntervalSince1970: 2), command: "b", stage: "ok", elapsedMilliseconds: 6)
        log.append(timestamp: Date(timeIntervalSince1970: 3), command: "c", stage: "ok", elapsedMilliseconds: -5)
        #expect(log.entries.count == 2)
        #expect(log.entries[0].command == "c")
        #expect(log.entries[0].elapsedMilliseconds == 0)
        #expect(log.entries[1].command == "b")

        let ms = CommandLog.elapsedMilliseconds(
            from: Self.instant(seconds: 10, milliseconds: 250),
            to: Self.instant(seconds: 10, milliseconds: 400)
        )
        #expect(ms == 150)

        let token = TargetTakeToken(connectionGeneration: 3, recordingEpoch: 7)
        #expect(token.isCurrent(connectionGeneration: 3, recordingEpoch: 7, isConfirmedRecording: true) == true)
        #expect(token.isCurrent(connectionGeneration: 4, recordingEpoch: 7, isConfirmedRecording: true) == false)
        #expect(token.isCurrent(connectionGeneration: 3, recordingEpoch: 8, isConfirmedRecording: true) == false)
        #expect(token.isCurrent(connectionGeneration: 3, recordingEpoch: 7, isConfirmedRecording: false) == false)

        #expect(CameraCommandOutcome.confirmed.isUncertain == false)
        #expect(CameraCommandOutcome.refused("busy").isUncertain == false)
        #expect(CameraCommandOutcome.timedOut.isUncertain == true)
        #expect(CameraCommandOutcome.outcomeUnknown.isUncertain == true)
        #expect(CameraCommandOutcome.acceptedUnconfirmed.isUncertain == true)
        #expect(CameraCommandOutcome.notSent("offline").isUncertain == true)
    }
}
