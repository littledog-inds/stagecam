import Foundation
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

private final class MutableJamClock: @unchecked Sendable {
    private let lock = NSLock()
    private var monotonicSeconds: Double
    private var wallDate: Date

    init(startDate: Date = Date(timeIntervalSince1970: 1_798_000_000)) {
        self.monotonicSeconds = 100.0
        self.wallDate = startDate
    }

    var date: Date {
        get { lock.withLock { wallDate } }
        set { lock.withLock { wallDate = newValue } }
    }

    func advance(seconds: Double) {
        lock.withLock {
            monotonicSeconds += seconds
            wallDate = wallDate.addingTimeInterval(seconds)
        }
    }

    var hostClock: HostClock {
        HostClock(
            now: {
                let secs = self.lock.withLock { self.monotonicSeconds }
                return MonotonicInstant(.seconds(max(0, secs)))
            },
            date: {
                self.lock.withLock { self.wallDate }
            },
            sleep: { duration in
                let parts = duration.components
                let secs = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                self.advance(seconds: secs)
            }
        )
    }
}

@MainActor
private final class SpyNativeTimecodeEndpoint: NativeTimecodeEndpoint {
    let cameraID: UUID
    var nickname: String
    var linkStatus: CameraLinkStatus
    var recordingState: StageCamKit.RecordingState
    var isBusy: Bool
    var reportedFrameRate: Double?
    var supportsNativeTimecodeWrite: Bool
    var isRecordingTimecodeEnabled: Bool
    var currentRunningTimecode: CameraTimecode?

    var refuseReason: String?
    var readBackRunningOverride: CameraTimecode?
    var readBackStoredOverride: Bool?
    var onBeforeWrite: (@MainActor () -> Void)?

    private(set) var writeCalls: [(mode: TimecodeJamMode, origin: CameraTimecode)] = []
    private(set) var readBackCalls = 0

    init(
        cameraID: UUID = UUID(),
        nickname: String,
        linkStatus: CameraLinkStatus = .connected(host: "192.168.8.101"),
        recordingState: StageCamKit.RecordingState = .stopped,
        isBusy: Bool = false,
        reportedFrameRate: Double? = 30.0,
        supportsNativeTimecodeWrite: Bool = true,
        isRecordingTimecodeEnabled: Bool = true,
        currentRunningTimecode: CameraTimecode? = nil
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.linkStatus = linkStatus
        self.recordingState = recordingState
        self.isBusy = isBusy
        self.reportedFrameRate = reportedFrameRate
        self.supportsNativeTimecodeWrite = supportsNativeTimecodeWrite
        self.isRecordingTimecodeEnabled = isRecordingTimecodeEnabled
        self.currentRunningTimecode = currentRunningTimecode
    }

    func writeNativeTimecode(mode: TimecodeJamMode, origin: CameraTimecode) async throws {
        onBeforeWrite?()
        if let refuseReason {
            throw TimecodeJamRefusal(refuseReason)
        }
        writeCalls.append((mode, origin))
    }

    func readBackTimecode(expectedOrigin: CameraTimecode) async -> TimecodeJamReadBack {
        readBackCalls += 1
        return TimecodeJamReadBack(
            running: readBackRunningOverride ?? currentRunningTimecode,
            stored: readBackStoredOverride
        )
    }
}

/// Structurally conforms ONLY to `LiveDirectorCameraEndpoint` — exposes no stop-recording method.
@MainActor
private final class SpyDirectorEndpoint: LiveDirectorCameraEndpoint {
    let cameraID: UUID
    var nickname: String
    var role: String
    var modelName: String
    var linkStatus: CameraLinkStatus
    var linkHealth: LinkHealth
    var recordingState: StageCamKit.RecordingState
    var capabilities: [CameraCapability: CapabilitySupport]
    var availableOpticalLenses: [OpticalLens]
    var activeOpticalLens: OpticalLens?

    var lensSwitchShouldSucceed = true
    var onSelectLens: (@MainActor (OpticalLens) async -> Bool)?
    private(set) var lensSwitchRequests: [OpticalLens] = []

    init(
        cameraID: UUID = UUID(),
        nickname: String,
        role: String,
        modelName: String,
        linkStatus: CameraLinkStatus = .connected(host: "192.168.8.101"),
        linkHealth: LinkHealth = .good,
        recordingState: StageCamKit.RecordingState = .recording(elapsedSeconds: 10),
        capabilities: [CameraCapability: CapabilitySupport] = [:],
        availableOpticalLenses: [OpticalLens] = [.wide1x],
        activeOpticalLens: OpticalLens? = .wide1x
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.role = role
        self.modelName = modelName
        self.linkStatus = linkStatus
        self.linkHealth = linkHealth
        self.recordingState = recordingState
        self.capabilities = capabilities
        self.availableOpticalLenses = availableOpticalLenses
        self.activeOpticalLens = activeOpticalLens
    }

    func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        lensSwitchRequests.append(lens)
        if let onSelectLens {
            let ok = await onSelectLens(lens)
            if ok { activeOpticalLens = lens }
            return ok
        }
        if lensSwitchShouldSucceed {
            activeOpticalLens = lens
            return true
        }
        return false
    }
}

@MainActor
private final class DirectorIntegrationHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private(set) var sentFrames: [Duml.Frame] = []
    private var nextSeq: UInt16 = 0xD000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        sentFrames.append(frame)
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 20, receiveErrors: 0, lastDatagramAge: 0.1)
    }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class DirectorIntegrationTransport: DJIStationTransport {
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var handlesByHost: [String: DirectorIntegrationHandle] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = DirectorIntegrationHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeDirectorStatusFrame(recording: starting))
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera, ssid: String, password: String,
        excludingHosts: Set<String>, progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }

    func stopCommandCount(forHost host: String) -> Int {
        handlesByHost[host]?.sentFrames.filter {
            $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00]
        }.count ?? 0
    }
}

private func makeDirectorStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private func makeTimecodeKVFrame(hours: UInt8, minutes: UInt8, seconds: UInt8, frames: UInt8) -> Duml.Frame {
    let payload = SubscribePush.pack(
        name: "timecode_info",
        value: [0x00, 0x00, 0x00, hours, minutes, seconds, frames, 0x00]
    )
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 2,
        flags: 0x00, cmdSet: 0x00, cmdId: 0x99, payload: payload
    )
}

// MARK: - Test Suite

@Suite("Issue #37 Hardware Timecode Jam & Guardrailed Live Director", .serialized)
struct TimecodeJamAndLiveDirectorTests {
    // MARK: - Pre-roll Timecode Jam Gating

    @Test("Pre-roll timecode jam blocks recording, unknown-state, offline, busy, Rec-TC-off, and unverified cameras")
    @MainActor
    func preRollJamGatingBlocksUnsafeCameras() async throws {
        let recordingCam = SpyNativeTimecodeEndpoint(
            nickname: "Rolling P4P",
            recordingState: .recording(elapsedSeconds: 12)
        )
        let unknownCam = SpyNativeTimecodeEndpoint(
            nickname: "Unknown GO 3S",
            recordingState: .unknown
        )
        let offlineCam = SpyNativeTimecodeEndpoint(
            nickname: "Offline P3",
            linkStatus: .disconnected,
            recordingState: .stopped
        )
        let busyCam = SpyNativeTimecodeEndpoint(
            nickname: "Busy Action 6",
            recordingState: .stopped,
            isBusy: true
        )
        let unverifiedCam = SpyNativeTimecodeEndpoint(
            nickname: "Unverified Nano",
            recordingState: .stopped,
            supportsNativeTimecodeWrite: false
        )
        let tcOffCam = SpyNativeTimecodeEndpoint(
            nickname: "TC-Off iPhone",
            recordingState: .stopped,
            isRecordingTimecodeEnabled: false
        )

        let clock = MutableJamClock()
        let service = TimecodeJamService(
            endpointsProvider: { [recordingCam, unknownCam, offlineCam, busyCam, unverifiedCam, tcOffCam] },
            clock: clock.hostClock,
            settle: .milliseconds(1500),
            phoneSecondsOfDay: { 3600.0 }
        )

        let record = try #require(await service.jamAllReady(mode: .freeRun, start: .currentTime))
        #expect(record.summary == "No camera was ready to jam.")
        #expect(record.verifiedCameraCount == 0)
        #expect(record.spreadFrames == nil)

        // Zero writes must reach ANY blocked camera.
        for cam in [recordingCam, unknownCam, offlineCam, busyCam, unverifiedCam, tcOffCam] {
            #expect(cam.writeCalls.isEmpty)
            #expect(cam.readBackCalls == 0)
        }

        let recEntry = try #require(record.record(for: recordingCam.cameraID))
        #expect(recEntry.status == .skipped)
        #expect(recEntry.detail.localizedCaseInsensitiveContains("recording"))

        let unkEntry = try #require(record.record(for: unknownCam.cameraID))
        #expect(unkEntry.status == .skipped)
        #expect(unkEntry.detail.localizedCaseInsensitiveContains("unknown"))

        let unvEntry = try #require(record.record(for: unverifiedCam.cameraID))
        #expect(unvEntry.status == .skipped)
        #expect(unvEntry.detail.localizedCaseInsensitiveContains("not verified"))

        let tcOffEntry = try #require(record.record(for: tcOffCam.cameraID))
        #expect(tcOffEntry.status == .skipped)
        #expect(tcOffEntry.detail.localizedCaseInsensitiveContains("Rec TC is off"))
    }

    @Test("Pre-roll jam TOCTOU guard refuses write if camera starts recording or becomes unknown after prepare()")
    @MainActor
    func preRollJamTOCTOUGuardRefusesMidFlightStateChange() async throws {
        let camA = SpyNativeTimecodeEndpoint(nickname: "Cam A", recordingState: .stopped)
        let camB = SpyNativeTimecodeEndpoint(nickname: "Cam B", recordingState: .stopped)

        let targetA = StageCameraTimecodeJamTarget(slot: 0, endpoint: camA)
        let targetB = StageCameraTimecodeJamTarget(slot: 1, endpoint: camB)

        // Both prepare cleanly while stopped.
        let prepA = await targetA.prepare()
        let prepB = await targetB.prepare()
        #expect(prepA.readiness == .ready)
        #expect(prepB.readiness == .ready)

        // State changes right before write() executes.
        camA.recordingState = .recording(elapsedSeconds: 1)
        camB.recordingState = .unknown

        let origin = CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0)
        await #expect(throws: TimecodeJamRefusal.self) {
            try await targetA.write(mode: .freeRun, origin: origin)
        }
        await #expect(throws: TimecodeJamRefusal.self) {
            try await targetB.write(mode: .freeRun, origin: origin)
        }
        #expect(camA.writeCalls.isEmpty)
        #expect(camB.writeCalls.isEmpty)
    }

    @Test("OpenCine TimecodeJam syncs ready cameras, computes verified frame offsets & inter-camera spread")
    @MainActor
    func openCineTimecodeJamVerifiesOffsetsAndSpread() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_010_000)
        let clock = MutableJamClock(startDate: baseDate)

        // At settle = 1.5s in Free Run at 30 fps from 01:00:00:00, expected read-back is 01:00:01:15.
        let cam1 = SpyNativeTimecodeEndpoint(
            nickname: "Pocket 4P",
            recordingState: .stopped,
            reportedFrameRate: 30.0,
            currentRunningTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 1, frames: 15) // 0 frames offset
        )
        let cam2 = SpyNativeTimecodeEndpoint(
            nickname: "iPhone 18",
            recordingState: .stopped,
            reportedFrameRate: 30.0,
            currentRunningTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 1, frames: 17) // +2 frames offset
        )
        let rollingCam = SpyNativeTimecodeEndpoint(
            nickname: "Pocket 3 Wide",
            recordingState: .recording(elapsedSeconds: 5),
            reportedFrameRate: 30.0
        )

        let service = TimecodeJamService(
            endpointsProvider: { [cam1, cam2, rollingCam] },
            clock: clock.hostClock,
            settle: .milliseconds(1500),
            phoneSecondsOfDay: { 3600.0 }
        )

        let manualStart = try #require(TimecodeJamStart(label: "01:00:00:00"))
        let record = try #require(await service.jamAllReady(mode: .freeRun, start: manualStart))

        #expect(cam1.writeCalls.count == 1)
        #expect(cam2.writeCalls.count == 1)
        #expect(rollingCam.writeCalls.isEmpty)

        #expect(record.mode == TimecodeJamMode.freeRun.rawValue)
        #expect(record.requestedStart == "01:00:00:00")
        #expect(record.verifiedCameraCount == 2)
        #expect(record.spreadFrames == 2)
        #expect(record.summary.contains("Jammed 2 of 3 cameras"))
        #expect(record.summary.contains("within 2 frames"))

        let rec1 = try #require(record.record(for: cam1.cameraID))
        #expect(rec1.status == .verified)
        #expect(rec1.writtenTimecode == "01:00:00:00")
        #expect(rec1.observedTimecode == "01:00:01:15")
        #expect(rec1.offsetFrames == 0)
        #expect(rec1.offsetMilliseconds == 0)

        let rec2 = try #require(record.record(for: cam2.cameraID))
        #expect(rec2.status == .verified)
        #expect(rec2.offsetFrames == 2)
        #expect(abs((rec2.offsetMilliseconds ?? 0) - (2000.0 / 30.0)) < 0.01)

        let rec3 = try #require(record.record(for: rollingCam.cameraID))
        #expect(rec3.status == .skipped)
    }

    // MARK: - Timecode Drift Measurement & Reporting

    @Test("Timecode drift evaluator measures nominal, warning, excessive drift, midnight rollover, and NDF 29.97")
    func timecodeDriftMeasurementsAndEdgeCases() throws {
        let camA = UUID()
        let camB = UUID()

        // 1. +1 frame over 3600s at 30 fps -> nominal (~9.26 ppm).
        let nominal = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: camA,
            nickname: "Pocket 4P",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0),
            finalTimecode: CameraTimecode(hours: 2, minutes: 0, seconds: 0, frames: 1),
            elapsedSeconds: 3600.0,
            framesPerSecond: 30.0
        ))
        #expect(abs(nominal.driftFrames - 1.0) < 1e-6)
        #expect(abs(nominal.driftMilliseconds - (1000.0 / 30.0)) < 1e-3)
        #expect(abs((nominal.driftPPM ?? 0) - 9.259259) < 0.01)
        #expect(nominal.severity == .nominal)

        // 2. -3 frames over 1800s at 30 fps -> excessive (-100 ms).
        let excessive = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: camB,
            nickname: "iPhone 18",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0),
            finalTimecode: CameraTimecode(hours: 1, minutes: 29, seconds: 59, frames: 27),
            elapsedSeconds: 1800.0,
            framesPerSecond: 30.0
        ))
        #expect(abs(excessive.driftFrames - (-3.0)) < 1e-6)
        #expect(abs(excessive.driftMilliseconds - (-100.0)) < 1e-3)
        #expect(excessive.severity == .excessive)

        // 3. Inter-camera spread across +1f and -3f is 4.0 frames.
        let summary = TimecodeDriftEvaluator.summarize(
            [nominal, excessive],
            measuredAtUTC: Date(timeIntervalSince1970: 1_798_020_000)
        )
        #expect(abs((summary.maxAbsoluteDriftFrames ?? 0) - 3.0) < 1e-6)
        #expect(abs((summary.interCameraSpreadFrames ?? 0) - 4.0) < 1e-6)
        #expect(summary.worstSeverity == .excessive)
        #expect(summary.summaryLine.contains("spread 4.00 f"))

        // 4. Midnight rollover: 23:59:59:15 + 2.0s at 30 fps == 00:00:01:15 (0.0 frames drift).
        let rollover = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "Midnight Cam",
            initialTimecode: CameraTimecode(hours: 23, minutes: 59, seconds: 59, frames: 15),
            finalTimecode: CameraTimecode(hours: 0, minutes: 0, seconds: 1, frames: 15),
            elapsedSeconds: 2.0,
            framesPerSecond: 30.0
        ))
        #expect(abs(rollover.driftFrames) < 1e-6)
        #expect(rollover.severity == .nominal)

        // 5. Fractional 29.97 NDF: 1000 wall seconds advances 29,970 frames = 999.0 NDF TC seconds -> 0 drift!
        let ndf = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "29.97 NDF",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, dropFrame: false),
            finalTimecode: CameraTimecode(hours: 1, minutes: 16, seconds: 39, frames: 0, dropFrame: false),
            elapsedSeconds: 1000.0,
            framesPerSecond: 29.97
        ))
        #expect(abs(ndf.driftFrames) < 1e-4)
        #expect(ndf.severity == .nominal)

        // 6. Warning band: 1.5 frames at 30 fps -> .warning.
        #expect(TimecodeDriftSeverity.classify(absoluteDriftFrames: 1.5) == .warning)

        // 7. SMPTE 12M Drop-Frame 29.97 DF boundary: 01:00:59;29 -> 01:01:00;02 is 1 real frame (0.0 drift!).
        let df2997 = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "29.97 DF",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 59, frames: 29, dropFrame: true),
            finalTimecode: CameraTimecode(hours: 1, minutes: 1, seconds: 0, frames: 2, dropFrame: true),
            elapsedSeconds: 1.0 / 29.97,
            framesPerSecond: 29.97
        ))
        #expect(abs(df2997.driftFrames) < 1e-4)
        #expect(df2997.expectedFinalTimecode == "01:01:00;02")
        #expect(df2997.severity == .nominal)

        // 8. SMPTE 12M Drop-Frame 59.94 DF boundary: 00:00:59;59 -> 00:01:00;04 is 1 real frame (0.0 drift!).
        let df5994 = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "59.94 DF",
            initialTimecode: CameraTimecode(hours: 0, minutes: 0, seconds: 59, frames: 59, dropFrame: true),
            finalTimecode: CameraTimecode(hours: 0, minutes: 1, seconds: 0, frames: 4, dropFrame: true),
            elapsedSeconds: 1.0 / 59.94,
            framesPerSecond: 59.94
        ))
        #expect(abs(df5994.driftFrames) < 1e-4)
        #expect(df5994.expectedFinalTimecode == "00:01:00;04")

        // 9. Mixed DF and NDF timecodes are rejected cleanly (nil) rather than returning bogus drift.
        #expect(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "Mixed",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, dropFrame: true),
            finalTimecode: CameraTimecode(hours: 1, minutes: 1, seconds: 0, frames: 0, dropFrame: false),
            elapsedSeconds: 60.0,
            framesPerSecond: 29.97
        ) == nil)

        // 10. Non-finite input / tiny subnormal elapsedSeconds never trap or emit non-JSON-encodable Infinity.
        #expect(TimecodeCodec.timecode(secondsOfDay: .nan, nominalRate: 30) == CameraTimecode(hours: 0, minutes: 0, seconds: 0, frames: 0))
        let tinyElapsed = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: UUID(),
            nickname: "Subnormal",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0),
            finalTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 1),
            elapsedSeconds: Double.leastNonzeroMagnitude,
            framesPerSecond: 30.0
        ))
        #expect(tinyElapsed.driftPPM == nil)
        _ = try JSONEncoder().encode(tinyElapsed)
    }

    @Test("Rec Run jam skips stopped-gap drift, .stored uses writtenAtUTC without settle skew, and failed jam does not overwrite active pre-roll baseline")
    @MainActor
    func recRunAndStoredBaselineAndPreRollInvalidation() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_025_000)
        let clock = MutableJamClock(startDate: baseDate)
        let cam = SpyNativeTimecodeEndpoint(
            nickname: "Stored Cam",
            recordingState: .stopped,
            reportedFrameRate: 30.0
        )
        cam.readBackStoredOverride = true
        cam.currentRunningTimecode = nil

        let service = TimecodeJamService(
            endpointsProvider: { [cam] },
            clock: clock.hostClock,
            settle: .milliseconds(1500),
            phoneSecondsOfDay: { 3600.0 }
        )

        // 1. Free Run `.stored` jam (no running read-back): written at t=0, settled at t=1.5s.
        let manual = try #require(TimecodeJamStart(label: "01:00:00:00"))
        let storedJam = try #require(await service.jamAllReady(mode: .freeRun, start: manual))
        #expect(service.activePreRollJamRecord == storedJam)
        let storedCam = try #require(storedJam.record(for: cam.cameraID))
        #expect(storedCam.status == .stored)
        #expect(storedCam.writtenAtUTC == baseDate)

        // Advance 8.5s after settle (10.0s total since write) -> camera running TC is 01:00:10:00 -> 0.0 frames drift!
        clock.advance(seconds: 8.5)
        let drift = try #require(service.evaluateDrift(
            against: storedJam,
            samples: [CameraTimecodeSample(
                cameraID: cam.cameraID,
                nickname: cam.nickname,
                timecode: CameraTimecode(hours: 1, minutes: 0, seconds: 10, frames: 0),
                framesPerSecond: 30.0
            )],
            measuredAtUTC: clock.date
        ))
        #expect(abs((drift.record(for: cam.cameraID)?.driftFrames ?? 99)) < 1e-4)

        // 2. Subsequent failed jam (camera now recording) must NOT clobber activePreRollJamRecord!
        cam.recordingState = .recording(elapsedSeconds: 5)
        let failedJam = try #require(await service.jamAllReady(mode: .freeRun, start: manual))
        #expect(!failedJam.hasJammedCameras)
        #expect(service.activePreRollJamRecord == storedJam)

        // 3. Rec Run jam returns nil from evaluateDrift (timecode holds while stopped).
        cam.recordingState = .stopped
        let recRunJam = try #require(await service.jamAllReady(mode: .recRun, start: manual))
        #expect(service.evaluateDrift(
            against: recRunJam,
            samples: [CameraTimecodeSample(
                cameraID: cam.cameraID,
                nickname: cam.nickname,
                timecode: CameraTimecode(hours: 1, minutes: 0, seconds: 0, frames: 0),
                framesPerSecond: 30.0
            )],
            measuredAtUTC: clock.date.addingTimeInterval(600)
        ) == nil)
    }

    // MARK: - Guardrailed Live Director Invariants

    @Test("Live Director locks at least one wide safety angle, enforces safety lock hold, and falls back on unhealthy/offline/unknown targets")
    @MainActor
    func liveDirectorWideSafetyLockAndFallbackInvariants() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_030_000)
        let clock = MutableJamClock(startDate: baseDate)
        let wideCam = SpyDirectorEndpoint(
            nickname: "Pocket 3",
            role: "Wide",
            modelName: "Osmo Pocket 3",
            linkHealth: .good,
            recordingState: .recording(elapsedSeconds: 20),
            capabilities: [.switchLensOrZoom: .confirmed],
            availableOpticalLenses: [.wide1x, OpticalLens(zoomFactor: 3.0)]
        )
        let closeCam = SpyDirectorEndpoint(
            nickname: "Pocket 4P",
            role: "Close-Up",
            modelName: "Osmo Pocket 4 Pro",
            linkHealth: .good,
            recordingState: .recording(elapsedSeconds: 20),
            capabilities: [.switchLensOrZoom: .confirmed],
            availableOpticalLenses: [.wide1x, OpticalLens(zoomFactor: 3.0)]
        )

        var logged: [LiveDirectorCue] = []
        let director = LiveDirectorService(
            guardrails: LiveDirectorGuardrails(
                minimumDwellSeconds: 5.0,
                requireTargetRecordingWhenTakeActive: true,
                allowOpticalLensSwitching: true
            ),
            endpointsProvider: { [wideCam, closeCam] },
            activeTakeStartProvider: { baseDate },
            onCueLogged: { logged.append($0) },
            dateNow: { clock.date },
            monotonicNow: clock.hostClock.now
        )

        // Switching while inactive is strictly blocked.
        let inactiveOutcome = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Too early")
        #expect(inactiveOutcome == .blocked(.inactive))

        // Activate auto-selects Wide angle (Pocket 3) as safety lock.
        #expect(director.activate() == nil)
        #expect(director.isActive)
        #expect(director.safetyWideCameraID == wideCam.cameraID)
        #expect(director.activeProgramCameraID == wideCam.cameraID)

        // Cannot clear safety lock while active.
        #expect(director.setSafetyWideCamera(nil) == .cannotClearSafetyLockWhileActive)
        #expect(director.safetyWideCameraID == wideCam.cameraID)

        // Wide safety camera lens is strictly locked (cannot zoom/reframe the wide safety net).
        let safetyLensAttempt = await director.requestLensChange(
            on: wideCam.cameraID,
            to: OpticalLens(zoomFactor: 3.0),
            reason: "Zoom wide"
        )
        #expect(safetyLensAttempt == .blocked(.safetyWideLensLocked))
        #expect(wideCam.lensSwitchRequests.isEmpty)

        // Valid switch to healthy Close-Up with confirmed 3x optical lens succeeds and logs cue.
        clock.advance(seconds: 12.0)
        let tele3x = OpticalLens(zoomFactor: 3.0)
        let cutOutcome = await director.requestAngleSwitch(
            to: closeCam.cameraID,
            reason: "Violin solo",
            requestedLens: tele3x
        )
        #expect(cutOutcome.didSwitch)
        #expect(!cutOutcome.isFallback)
        #expect(director.activeProgramCameraID == closeCam.cameraID)
        #expect(closeCam.lensSwitchRequests == [tele3x])
        #expect(logged.last?.requestedLensLabel == "3x")
        #expect(logged.last?.elapsedSeconds == 12.0)
        #expect(logged.last?.isWideSafetyFallback == false)

        // Engaging hard safety lock returns program to Wide and blocks switching away.
        clock.advance(seconds: 6.0)
        let lockCue = director.setSafetyLockEngaged(true, reason: "Audience pan risk")
        #expect(lockCue?.isWideSafetyFallback == true)
        #expect(director.activeProgramCameraID == wideCam.cameraID)

        clock.advance(seconds: 6.0)
        let blockedByLock = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Try leave safety")
        #expect(blockedByLock == .blocked(.safetyLockEngaged))
        #expect(director.activeProgramCameraID == wideCam.cameraID)

        // Release safety lock hold, then verify automatic fallback for offline, unknown, degraded, and stopped targets.
        _ = director.setSafetyLockEngaged(false)

        // 1. Target offline -> wide safety fallback logged.
        closeCam.linkStatus = .disconnected
        clock.advance(seconds: 6.0)
        let offlineFallback = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Solo reprise")
        #expect(offlineFallback.isFallback)
        #expect(offlineFallback.blockReason == .targetOffline)
        #expect(offlineFallback.loggedCue?.targetCameraID == wideCam.cameraID)
        #expect(offlineFallback.loggedCue?.isWideSafetyFallback == true)

        // 2. Target recording state `.unknown` -> wide safety fallback logged.
        closeCam.linkStatus = .connected(host: "192.168.8.102")
        closeCam.recordingState = .unknown
        clock.advance(seconds: 6.0)
        let unknownFallback = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Bridge")
        #expect(unknownFallback.isFallback)
        #expect(unknownFallback.blockReason == .targetRecordingStateUnknown)

        // 3. Target link degraded -> wide safety fallback logged.
        closeCam.recordingState = .recording(elapsedSeconds: 50)
        closeCam.linkHealth = .degraded
        clock.advance(seconds: 6.0)
        let degradedFallback = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Chorus")
        #expect(degradedFallback.isFallback)
        #expect(degradedFallback.blockReason == .targetLinkUnhealthy)

        // 4. Target stopped during active rolling take -> wide safety fallback logged.
        closeCam.linkHealth = .good
        closeCam.recordingState = .stopped
        clock.advance(seconds: 6.0)
        let stoppedFallback = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Finale")
        #expect(stoppedFallback.isFallback)
        #expect(stoppedFallback.blockReason == .targetNotRecording)

        // 5. Pause suppresses switches while keeping wide safety lock active.
        closeCam.recordingState = .recording(elapsedSeconds: 70)
        director.pause()
        #expect(director.isPaused)
        #expect(director.safetyWideCameraID == wideCam.cameraID)
        let pausedOutcome = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "While paused")
        #expect(pausedOutcome == .blocked(.paused))
        director.resume()

        // 6. If wide safety camera itself becomes unhealthy, switching away is blocked!
        wideCam.linkHealth = .degraded
        clock.advance(seconds: 6.0)
        let unsafeSafetyOutcome = await director.requestAngleSwitch(to: closeCam.cameraID, reason: "Unsafe safety")
        if case .blocked(.safetyWideCameraUnhealthy) = unsafeSafetyOutcome {
            // Expected.
        } else {
            Issue.record("Expected safetyWideCameraUnhealthy block, got \(unsafeSafetyOutcome)")
        }

        // 7. Unverified optical lens capability is strictly refused.
        wideCam.linkHealth = .good
        closeCam.capabilities[.switchLensOrZoom] = .unknown
        clock.advance(seconds: 6.0)
        let unverifiedLens = await director.requestAngleSwitch(
            to: closeCam.cameraID,
            reason: "Unverified zoom",
            requestedLens: tele3x
        )
        #expect(unverifiedLens == .blocked(.lensCapabilityUnverified))
    }

    @Test("Live Director serializes concurrent switches and re-validates pause/safety-lock after awaiting lens ACK")
    @MainActor
    func liveDirectorPostAwaitRevalidationAndReentrancyGuard() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_035_000)
        let clock = MutableJamClock(startDate: baseDate)
        let wideCam = SpyDirectorEndpoint(
            nickname: "Pocket 3",
            role: "Wide",
            modelName: "Osmo Pocket 3",
            linkHealth: .good,
            recordingState: .recording(elapsedSeconds: 10)
        )
        let tele3x = OpticalLens(zoomFactor: 3.0)
        let closeCam = SpyDirectorEndpoint(
            nickname: "Pocket 4P",
            role: "Close-Up",
            modelName: "Osmo Pocket 4 Pro",
            linkHealth: .good,
            recordingState: .recording(elapsedSeconds: 10),
            capabilities: [.switchLensOrZoom: .confirmed],
            availableOpticalLenses: [.wide1x, tele3x]
        )

        var lensContinuation: CheckedContinuation<Bool, Never>?
        closeCam.onSelectLens = { _ in
            await withCheckedContinuation { cont in
                lensContinuation = cont
            }
        }

        let director = LiveDirectorService(
            endpointsProvider: { [wideCam, closeCam] },
            activeTakeStartProvider: { baseDate },
            dateNow: { clock.date },
            monotonicNow: clock.hostClock.now
        )
        #expect(director.activate() == nil)

        // Start a switch that suspends inside selectOpticalLens.
        let pendingSwitch = Task { @MainActor in
            await director.requestAngleSwitch(
                to: closeCam.cameraID,
                reason: "Slow lens ACK",
                requestedLens: tele3x
            )
        }
        await Task.yield()
        #expect(director.isSwitchInFlight)

        // Concurrent second switch while first is in flight is strictly blocked!
        let concurrentAttempt = await director.requestAngleSwitch(
            to: wideCam.cameraID,
            reason: "Concurrent cut"
        )
        #expect(concurrentAttempt == .blocked(.switchInFlight))

        // Operator engages safety lock while first switch is still awaiting lens ACK.
        _ = director.setSafetyLockEngaged(true)
        lensContinuation?.resume(returning: true)

        let firstResult = await pendingSwitch.value
        #expect(firstResult == .blocked(.stateChangedDuringSwitch))
        #expect(director.activeProgramCameraID == wideCam.cameraID)
        #expect(director.loggedCues.isEmpty)
        #expect(!director.isSwitchInFlight)
    }

    @Test("Live Director refuses activation when no healthy wide safety camera exists")
    @MainActor
    func liveDirectorRefusesActivationWithoutHealthyWideSafety() {
        let offlineWide = SpyDirectorEndpoint(
            nickname: "Offline Wide",
            role: "Wide",
            modelName: "Osmo Pocket 3",
            linkStatus: .disconnected,
            linkHealth: .offline,
            recordingState: .unknown
        )
        let director = LiveDirectorService(endpointsProvider: { [offlineWide] })
        #expect(director.activate() == .missingWideSafetyAngle)
        #expect(!director.isActive)
        #expect(director.activate(safetyWideCameraID: offlineWide.cameraID) != nil)
        #expect(!director.isActive)
    }

    // MARK: - show-take.json + take.fcpxml Round-Trip & Structural No-Stop Verification

    @Test("show-take.json + take.fcpxml round-trip preserves TC jam offsets, drift, and director switching markers, and remains backward compatible")
    func showTakeSidecarAndFCPXMLRoundTripAndBackwardCompatibility() throws {
        // 1. Backward compatibility: legacy show-take.json without Phase 3 optional fields decodes cleanly.
        let legacyJSON = """
        {
          "cameras": [],
          "id": "11111111-1111-4111-8111-111111111111",
          "locationTaggingEnabled": false,
          "locationTrack": [],
          "markers": [],
          "mixedFrameRateOverrideActive": false,
          "schemaVersion": 1,
          "showTitle": "Legacy Show",
          "startedAtUTC": "2026-12-20T18:00:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedLegacy = try decoder.decode(ShowTakeSidecar.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.showTitle == "Legacy Show")
        #expect(decodedLegacy.timecodeJam == nil)
        #expect(decodedLegacy.timecodeDrift == nil)
        #expect(decodedLegacy.directorCues == nil)

        // 2. Full Phase 3 round-trip through FileShowTakeSidecarStore + FCPXMLTakeExporter.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-tc-director-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let startDate = Date(timeIntervalSince1970: 1_798_040_000)
        let stopDate = startDate.addingTimeInterval(120)
        let wideID = UUID()
        let closeID = UUID()

        let jamRecord = TimecodeJamSidecarRecord(
            jammedAtUTC: startDate.addingTimeInterval(-5),
            mode: TimecodeJamMode.freeRun.rawValue,
            requestedStart: "01:00:00:00",
            summary: "Jammed 2 of 2 cameras · within 1 frame",
            spreadFrames: 1,
            cameras: [
                CameraTimecodeJamRecord(
                    cameraID: wideID,
                    nickname: "Pocket 3",
                    status: .verified,
                    writtenTimecode: "01:00:00:00",
                    observedTimecode: "01:00:01:15",
                    offsetFrames: 0,
                    offsetMilliseconds: 0.0,
                    framesPerSecond: 30,
                    detail: "Verified, on time"
                ),
                CameraTimecodeJamRecord(
                    cameraID: closeID,
                    nickname: "Pocket 4P",
                    status: .verified,
                    writtenTimecode: "01:00:00:00",
                    observedTimecode: "01:00:01:16",
                    offsetFrames: 1,
                    offsetMilliseconds: 33.333,
                    framesPerSecond: 30,
                    detail: "Verified, +1 frame"
                ),
            ]
        )

        let driftCam = try #require(TimecodeDriftEvaluator.measureCamera(
            cameraID: closeID,
            nickname: "Pocket 4P",
            initialTimecode: CameraTimecode(hours: 1, minutes: 0, seconds: 5, frames: 0),
            finalTimecode: CameraTimecode(hours: 1, minutes: 2, seconds: 5, frames: 1),
            elapsedSeconds: 120.0,
            framesPerSecond: 30.0
        ))
        let driftSummary = TimecodeDriftEvaluator.summarize([driftCam], measuredAtUTC: stopDate)

        let cue1 = LiveDirectorCue(
            timestampUTC: startDate.addingTimeInterval(15.0),
            elapsedSeconds: 15.0,
            targetCameraID: closeID,
            targetAngleName: "Close-Up — Pocket 4P",
            reason: "Cello & Piano <Solo>",
            isWideSafetyFallback: false,
            requestedLensLabel: "3x"
        )
        let cue2 = LiveDirectorCue(
            timestampUTC: startDate.addingTimeInterval(45.5),
            elapsedSeconds: 45.5,
            targetCameraID: wideID,
            targetAngleName: "Wide — Pocket 3",
            reason: "Wide safety fallback (Target camera is offline.)",
            isWideSafetyFallback: true
        )

        let take = ShowTakeSidecar(
            showTitle: "Phase 3 Recital",
            startedAtUTC: startDate,
            stoppedAtUTC: stopDate,
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: wideID,
                    nickname: "Pocket 3",
                    role: "Wide",
                    modelName: "Osmo Pocket 3",
                    timecodeAtStart: "01:00:05:00",
                    timecodeAtStop: "01:02:05:00",
                    confirmedStart: true,
                    confirmedStop: true
                ),
                TakeCameraRecord(
                    cameraID: closeID,
                    nickname: "Pocket 4P",
                    role: "Close-Up",
                    modelName: "Osmo Pocket 4 Pro",
                    timecodeAtStart: "01:00:05:00",
                    timecodeAtStop: "01:02:05:01",
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ],
            markers: [],
            timecodeJam: jamRecord,
            timecodeDrift: driftSummary,
            directorCues: [cue1, cue2]
        )

        _ = try fileStore.save(take)
        let reloaded = try #require(try fileStore.loadAll().first)
        #expect(reloaded.timecodeJam == jamRecord)
        #expect(reloaded.timecodeDrift == driftSummary)
        #expect(reloaded.directorCues == [cue1, cue2])

        // Privacy sanitization must NEVER strip timecodeJam, timecodeDrift, or directorCues.
        let sanitized = reloaded.sanitizedForPrivacy(locationTaggingEnabled: false)
        #expect(sanitized.timecodeJam == jamRecord)
        #expect(sanitized.timecodeDrift == driftSummary)
        #expect(sanitized.directorCues == [cue1, cue2])

        // Verify take.fcpxml contains switching <marker> entries and verified TC offset / drift metadata.
        let fcpxmlURL = fileStore.takeDirectory(for: take).appendingPathComponent("take.fcpxml")
        let fcpxml = try String(contentsOf: fcpxmlURL, encoding: .utf8)
        #expect(fcpxml.contains(#"<marker start="450/30s" duration="1/30s" value="Switch: Close-Up — Pocket 4P (3x)" note="Reason: Cello &amp; Piano &lt;Solo&gt;"/>"#))
        #expect(fcpxml.contains(#"<marker start="1365/30s" duration="1/30s" value="[Safety Wide] Wide — Pocket 3" note="Reason: Wide safety fallback (Target camera is offline.) | Fallback: wide-safety"/>"#))
        #expect(fcpxml.contains("TC Offset +1f"))
        #expect(fcpxml.contains("TC Drift +1.00f"))

        // Unstopped take must still extend FCPXML spine duration past its latest director switching cue.
        var rollingTake = take
        rollingTake.stoppedAtUTC = nil
        let rollingFCPXML = FCPXMLTakeExporter.render(rollingTake, fps: 30)
        #expect(rollingFCPXML.contains(#"duration="1380/30s""#))

        // 23.976 fps take preserves exact fractional 1001/24000s format (never rounded to 1/24s or 30 fps).
        var take23976 = take
        take23976.id = UUID()
        take23976.cameras[0].frameRate = 23.976
        #expect(FCPXMLTakeExporter.resolvedFPS(for: take23976) == 24)
        #expect(FCPXMLTakeExporter.resolvedFrameRate(for: take23976) == .fps23976)
        _ = try fileStore.save(take23976)
        let fcpxml23976URL = fileStore.takeDirectory(for: take23976).appendingPathComponent("take.fcpxml")
        let fcpxml23976 = try String(contentsOf: fcpxml23976URL, encoding: .utf8)
        #expect(fcpxml23976.contains(#"name="FFVideoFormat1080p2398""#))
        #expect(fcpxml23976.contains(#"frameDuration="1001/24000s""#))

        // True integer 24.0 fps take preserves exact 1/24s format.
        var take24 = take
        take24.id = UUID()
        take24.cameras[0].frameRate = 24.0
        _ = try fileStore.save(take24)
        let fcpxml24URL = fileStore.takeDirectory(for: take24).appendingPathComponent("take.fcpxml")
        let fcpxml24 = try String(contentsOf: fcpxml24URL, encoding: .utf8)
        #expect(fcpxml24.contains(#"name="FFVideoFormat1080p24""#))
        #expect(fcpxml24.contains(#"frameDuration="1/24s""#))
    }

    @Test("StageControllerStore end-to-end: Live Director NEVER sends a stop-recording DUML frame and persists cues + TC drift")
    @MainActor
    func storeIntegrationLiveDirectorNeverStopsRecording() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_050_000)
        let clock = MutableJamClock(startDate: baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-store-director-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let wideCam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let closeCam = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-Up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = DirectorIntegrationTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [wideCam, closeCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            dateNow: { clock.date },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let wideSession = try #require(store.sessions[wideCam.id])
        let closeSession = try #require(store.sessions[closeCam.id])
        await wideSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await closeSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        // Feed initial stopped telemetry + running timecode + good link metrics.
        transport.onFrameByHost["192.168.8.101"]?(makeDirectorStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeDirectorStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.101"]?(makeTimecodeKVFrame(hours: 1, minutes: 0, seconds: 0, frames: 0))
        transport.onFrameByHost["192.168.8.102"]?(makeTimecodeKVFrame(hours: 1, minutes: 0, seconds: 0, frames: 0))

        // Start recording on both cameras.
        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs.count == 2)
        #expect(store.activeTake != nil)

        // Exercise Live Director: activate, cut, safety-lock hold, pause, resume, deactivate.
        #expect(store.liveDirector.activate() == nil)
        #expect(store.liveDirector.safetyWideCameraID == wideCam.id)

        clock.advance(seconds: 10.0)
        let cut = await store.liveDirector.requestAngleSwitch(to: closeCam.id, reason: "Guitar solo")
        #expect(cut.didSwitch)

        clock.advance(seconds: 5.0)
        _ = store.liveDirector.setSafetyLockEngaged(true, reason: "Wide safety lock")
        store.liveDirector.pause()
        store.liveDirector.resume()
        store.liveDirector.deactivate()

        // Hard safety assertion: ZERO stop-recording DUML frames were ever transmitted by Live Director!
        #expect(transport.stopCommandCount(forHost: "192.168.8.101") == 0)
        #expect(transport.stopCommandCount(forHost: "192.168.8.102") == 0)
        #expect(wideSession.telemetry.recording.isConfirmedRecording)
        #expect(closeSession.telemetry.recording.isConfirmedRecording)

        // Advance timecode to end-of-take (+1 frame drift on Pocket 4P over 60s total).
        clock.advance(seconds: 45.0)
        transport.onFrameByHost["192.168.8.101"]?(makeTimecodeKVFrame(hours: 1, minutes: 1, seconds: 0, frames: 0))
        transport.onFrameByHost["192.168.8.102"]?(makeTimecodeKVFrame(hours: 1, minutes: 1, seconds: 0, frames: 1))

        // Stop explicitly via operator Stop All confirmation.
        let stopPlan = store.prepareStopAll()
        _ = await store.confirmStopAll(stopPlan)

        let saved = try #require(try fileStore.loadAll().first)
        #expect(saved.directorCues?.count == 2)
        #expect(saved.timecodeDrift?.cameras.count == 2)
        #expect(abs((saved.timecodeDrift?.record(for: closeCam.id)?.driftFrames ?? 0) - 1.0) < 0.01)

        let fcpxmlURL = fileStore.takeDirectory(for: saved).appendingPathComponent("take.fcpxml")
        let fcpxml = try String(contentsOf: fcpxmlURL, encoding: .utf8)
        #expect(fcpxml.contains("Switch: Close-Up — Pocket 4P"))
        #expect(fcpxml.contains("[Safety Wide] Wide — Pocket 3"))

        wideSession.disconnect()
        closeSession.disconnect()
    }
}
