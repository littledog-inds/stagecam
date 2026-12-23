import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class FPSTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xC000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append((seq, frame))
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class FPSTestTransport: DJIStationTransport {
    var handlesByHost: [String: FPSTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var refusedStartHosts: Set<String> = []

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = FPSTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if frame.cmdSet == 0x02 && frame.cmdId == 0x18 {
                // Deliver ACK asynchronously after sendSettingAndAwaitReply registers the seq.
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera,
                        receiver: Duml.senderApp,
                        seq: seq,
                        flags: 0xC0,
                        cmdSet: 0x02,
                        cmdId: 0x18,
                        payload: [0x00]
                    ))
                }
            } else if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
                let start = frame.payload.first == 0x01
                let refused = start && self.refusedStartHosts.contains(host)
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera,
                        receiver: Duml.senderApp,
                        seq: seq,
                        flags: 0xC0,
                        cmdSet: 0x02,
                        cmdId: 0x02,
                        payload: [refused ? 0xE0 : 0x00]
                    ))
                    if !refused {
                        onFrame(makeFPSStatusFrame(recording: start))
                    }
                }
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeFPSStatusFrame(recording: Bool, shootingMode: UInt8 = ShootingMode.video.rawValue) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = shootingMode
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

private func makeFPSVideoParamFrame(resolution: VideoResolution, frameRate: VideoFrameRate) -> Duml.Frame {
    let payload = SubscribePush.pack(
        name: "cam_video_param_v2",
        value: [resolution.rawValue, frameRate.rawValue]
    )
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 2,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

@Suite("Issue #21 Pre-Roll Frame Rate Mismatch Guard & Override", .serialized)
struct FrameRateAuditTests {
    @Test("Aligned sets across integer and fractional NTSC rates pass without warning")
    func alignedSetsPass() {
        let a = FrameRateCameraSample(cameraID: UUID(), nickname: "Pocket 4P", fps: 30, isConnected: true)
        let b = FrameRateCameraSample(cameraID: UUID(), nickname: "Pocket 3", fps: 30, isConnected: true)
        let audit30 = FrameRateAudit.evaluate(samples: [a, b], globalOverrideEnabled: false)
        #expect(audit30.status == .aligned(fps: 30))
        #expect(!audit30.isWarning)
        #expect(!audit30.isInfoNotice)
        #expect(!audit30.isOverrideActive)
        #expect(audit30.sidecarStatusTag == "aligned")

        let auditAlignedWithOverride = FrameRateAudit.evaluate(samples: [a, b], globalOverrideEnabled: true)
        #expect(auditAlignedWithOverride.status == .aligned(fps: 30))
        #expect(!auditAlignedWithOverride.isOverrideActive)

        let ntscA = FrameRateCameraSample(cameraID: UUID(), nickname: "Cam A", fps: 29.97, isConnected: true)
        let ntscB = FrameRateCameraSample(cameraID: UUID(), nickname: "Cam B", fps: 29.97, isConnected: true)
        let auditNTSC = FrameRateAudit.evaluate(samples: [ntscA, ntscB], globalOverrideEnabled: false)
        #expect(auditNTSC.status == .aligned(fps: 29.97))
    }

    @Test("24 vs 30, 25 vs 30, 29.97 vs 30.00, and 23.976 vs 24.00 flag mismatch")
    func incompatibleRatesFlagMismatch() {
        let pairs: [(Double, Double)] = [
            (24, 30),
            (25, 30),
            (29.97, 30.00),
            (23.976, 24.00),
            (29.97, 60.00),
        ]
        for (lhs, rhs) in pairs {
            let audit = FrameRateAudit.evaluate(
                samples: [
                    FrameRateCameraSample(cameraID: UUID(), nickname: "A", fps: lhs, isConnected: true),
                    FrameRateCameraSample(cameraID: UUID(), nickname: "B", fps: rhs, isConnected: true),
                ],
                globalOverrideEnabled: false
            )
            #expect(audit.status == .mismatch, "Expected mismatch for \(lhs) vs \(rhs)")
            #expect(audit.isWarning)
            #expect(audit.sidecarStatusTag == "mismatch")
        }
    }

    @Test("30/60, 29.97/59.94, 24/48, and 30/120 detect clean harmonic multiples with accurate badge labels")
    func harmonicMultiplesDetectedGently() {
        let cases: [(Double, Double, String)] = [
            (30, 60, "Mixed FPS (2x)"),
            (29.97, 59.94, "Mixed FPS (2x)"),
            (24, 48, "Mixed FPS (2x)"),
            (25, 50, "Mixed FPS (2x)"),
            (30, 120, "Mixed FPS (4x)"),
        ]
        for (base, high, expectedLabel) in cases {
            let audit = FrameRateAudit.evaluate(
                samples: [
                    FrameRateCameraSample(cameraID: UUID(), nickname: "Main", fps: base, isConnected: true),
                    FrameRateCameraSample(cameraID: UUID(), nickname: "SlowMo", fps: high, isConnected: true),
                ],
                globalOverrideEnabled: false
            )
            #expect(audit.status == .harmonicMultiple(baseFPS: base))
            #expect(audit.harmonicBadgeLabel == expectedLabel)
            #expect(audit.isInfoNotice)
            #expect(!audit.isWarning)
        }
    }

    @Test("Global and per-camera intentional overrides silence warnings without hiding unrelated mismatches")
    func intentionalOverrideRules() {
        let camA = FrameRateCameraSample(cameraID: UUID(), nickname: "Wide", fps: 30, isConnected: true)
        let camB = FrameRateCameraSample(cameraID: UUID(), nickname: "Close", fps: 30, isConnected: true)
        let camSlowMo = FrameRateCameraSample(
            cameraID: UUID(),
            nickname: "Action 6",
            fps: 60,
            isConnected: true,
            isOverrideAllowed: true
        )

        let perCamAudit = FrameRateAudit.evaluate(samples: [camA, camB, camSlowMo], globalOverrideEnabled: false)
        #expect(perCamAudit.status == .overridden(underlying: .harmonicMultiple(baseFPS: 30), scope: .perCamera))
        #expect(perCamAudit.isOverrideActive)
        #expect(!perCamAudit.isWarning)

        // Overriding Action 6 must NOT hide an accidental 24p vs 30p mismatch between Wide and Close.
        let camWrong = FrameRateCameraSample(cameraID: UUID(), nickname: "Close", fps: 24, isConnected: true)
        let stillMismatched = FrameRateAudit.evaluate(samples: [camA, camWrong, camSlowMo], globalOverrideEnabled: false)
        #expect(stillMismatched.status == .mismatch)
        #expect(stillMismatched.isWarning)

        // Global override suppresses mismatch while staying explicitly visible as `.overridden(..., .global)`.
        let globalOverride = FrameRateAudit.evaluate(samples: [camA, camWrong, camSlowMo], globalOverrideEnabled: true)
        #expect(globalOverride.status == .overridden(underlying: .mismatch, scope: .global))
        #expect(globalOverride.isOverrideActive)
        #expect(!globalOverride.isWarning)
    }

    @Test("Unknown, zero, non-finite, and disconnected cameras never trigger false mismatches")
    func unknownAndDisconnectedHandledSafely() {
        let samples: [FrameRateCameraSample] = [
            FrameRateCameraSample(cameraID: UUID(), nickname: "Online30", fps: 30, isConnected: true),
            FrameRateCameraSample(cameraID: UUID(), nickname: "UnknownFPS", fps: nil, isConnected: true),
            FrameRateCameraSample(cameraID: UUID(), nickname: "ZeroFPS", fps: 0, isConnected: true),
            FrameRateCameraSample(cameraID: UUID(), nickname: "NaNFPS", fps: .nan, isConnected: true),
            FrameRateCameraSample(cameraID: UUID(), nickname: "Offline24", fps: 24, isConnected: false),
        ]
        let audit = FrameRateAudit.evaluate(samples: samples, globalOverrideEnabled: false)
        #expect(audit.status == .insufficientData)
        #expect(audit.entries.count == 1)
        #expect(!audit.isWarning)
    }

    @Test("Store aligns ONLY mismatched known-FPS idle cameras preserving resolution/color, never blocks Start All, and persists take audit")
    @MainActor
    func storeIntegrationAlignAndSidecarPersistence() async throws {
        let camA = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.10",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camB = KitCamera(
            nickname: "Pocket 3",
            role: "Close",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.11",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camC = KitCamera(
            nickname: "Action 6",
            role: "SlowMo",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.12",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed],
            allowMixedFrameRateOverride: true
        )
        let camUnknown = KitCamera(
            nickname: "Osmo Nano",
            role: "POV",
            family: .djiStation,
            modelName: "Osmo Nano",
            lastKnownHost: "192.168.8.13",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = FPSTestTransport()
        let sidecarStore = InMemoryShowTakeSidecarStore()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camA, camB, camC, camUnknown])),
            secrets: InMemorySecretStore(),
            takeSidecars: sidecarStore,
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        for s in store.orderedSessions {
            await s.connect(explicitHost: s.camera.lastKnownHost, allowBLEFallback: false)
        }
        transport.onFrameByHost["192.168.8.10"]?(makeFPSStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.10"]?(makeFPSVideoParamFrame(resolution: .p4K, frameRate: .fps30))
        transport.onFrameByHost["192.168.8.11"]?(makeFPSStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.11"]?(makeFPSVideoParamFrame(resolution: .p1080, frameRate: .fps24))
        transport.onFrameByHost["192.168.8.12"]?(makeFPSStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.12"]?(makeFPSVideoParamFrame(resolution: .p4K, frameRate: .fps60))
        transport.onFrameByHost["192.168.8.13"]?(makeFPSStatusFrame(recording: false))
        // Nano does not send videoParam -> FPS remains unknown.

        #expect(store.frameRateAudit.status == .mismatch)
        #expect(store.frameRateAudit.breakdownSummary.contains("Pocket 3: 24p"))
        #expect(store.frameRateAudit.breakdownSummary.contains("Action 6: 60p (override)"))

        // Aligning to 30p touches ONLY Pocket 3 — preserves its 1080p resolution, sends ZERO color
        // writes (0x02/0x42), skips already-30p Pocket 4P, skips overridden Action 6, skips unknown-FPS Nano,
        // and reports Pocket 3 in `pendingReadbackCameraNames` (not prematurely confirmed in `appliedCameraNames`)!
        let alignResult = await store.alignIdleCamerasToFrameRate(.fps30)
        #expect(alignResult.appliedCameraNames.isEmpty)
        #expect(alignResult.pendingReadbackCameraNames == ["Pocket 3"])
        #expect(alignResult.skippedReasons.contains("Osmo Nano: FPS unknown"))
        #expect(alignResult.skippedReasons.contains("Action 6: override"))
        #expect(transport.handlesByHost["192.168.8.10"]?.sentFrames.filter { $0.frame.cmdId == 0x18 }.isEmpty == true)
        #expect(transport.handlesByHost["192.168.8.12"]?.sentFrames.filter { $0.frame.cmdId == 0x18 }.isEmpty == true)
        #expect(transport.handlesByHost["192.168.8.13"]?.sentFrames.filter { $0.frame.cmdId == 0x18 }.isEmpty == true)

        let pocket3Handle = try #require(transport.handlesByHost["192.168.8.11"])
        let pocket3FormatWrites = pocket3Handle.sentFrames.filter { $0.frame.cmdId == 0x18 }
        let pocket3ColorWrites = pocket3Handle.sentFrames.filter { $0.frame.cmdId == 0x42 }
        #expect(pocket3FormatWrites.count == 1)
        #expect(pocket3ColorWrites.isEmpty)
        #expect(pocket3FormatWrites.first?.frame.payload.first == VideoResolution.p1080.rawValue)
        #expect(pocket3FormatWrites.first?.frame.payload.dropFirst().first == VideoFrameRate.fps30.rawValue)
        // Stale pre-alignment 24p is cleared immediately after ACK until camera reports fresh telemetry,
        // requested frame rate is tracked separately, an unrelated battery frame never resurrects 24p,
        // and any prior error is cleared on success.
        #expect(store.sessions[camB.id]?.telemetry.frameRate == nil)
        #expect(store.sessions[camB.id]?.requestedControlState.frameRate == .fps30)
        #expect(store.sessions[camB.id]?.lastError == nil)
        var battPayload = [UInt8](repeating: 0, count: 36)
        battPayload[20] = 88
        transport.onFrameByHost["192.168.8.11"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 99, flags: 0x40,
            cmdSet: 0x0D, cmdId: 0x02, payload: battPayload
        ))
        #expect(store.sessions[camB.id]?.telemetry.batteryPercent == 88)
        #expect(store.sessions[camB.id]?.telemetry.frameRate == nil)

        // Unsupported SlowMo mode refuses 30p alignment cleanly without sending 0x02/0x18.
        transport.onFrameByHost["192.168.8.11"]?(makeFPSStatusFrame(recording: false, shootingMode: ShootingMode.slowMo.rawValue))
        transport.onFrameByHost["192.168.8.11"]?(makeFPSVideoParamFrame(resolution: .p4K, frameRate: .fps120))
        let slowMoRefused = await store.sessions[camB.id]?.setFrameRate(.fps30)
        #expect(slowMoRefused == false)
        #expect(pocket3Handle.sentFrames.filter { $0.frame.cmdId == 0x18 }.count == 1)

        // Return Pocket 3 to Video mode and verify unknown FPS index clears stale FPS cleanly.
        transport.onFrameByHost["192.168.8.11"]?(makeFPSStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.11"]?(makeFPSVideoParamFrame(resolution: .p1080, frameRate: VideoFrameRate(rawValue: 0xFE)))
        #expect(store.sessions[camB.id]?.telemetry.frameRate == nil)

        // Restore Pocket 3 to 24p and refuse Pocket 3 Start All so only 30p Pocket 4P + 60p Action 6 (override) start.
        transport.onFrameByHost["192.168.8.11"]?(makeFPSVideoParamFrame(resolution: .p1080, frameRate: .fps24))
        transport.refusedStartHosts = ["192.168.8.11"]
        #expect(store.frameRateAudit.status == .mismatch)

        // Start All is NEVER blocked by FPS mismatch!
        let outcome = await store.startAllEligible()
        #expect(outcome?.confirmedCameraIDs.count == 3) // Pocket 4P, Action 6, Osmo Nano

        // Verify persisted take sidecar (read back from sidecarStore) computes audit from ONLY cameras
        // in the take (Pocket 4P 30p + Action 6 60p override -> `overridden`, NOT `mismatch` from failed Pocket 3!).
        let persistedTakes = try sidecarStore.loadAll()
        let savedTake = try #require(persistedTakes.first)
        #expect(savedTake.frameRateAuditStatus == "overridden")
        #expect(savedTake.mixedFrameRateOverrideActive == true)
        let actionRec = try #require(savedTake.cameras.first { $0.cameraID == camC.id })
        #expect(actionRec.frameRate == 60)
        #expect(actionRec.mixedFrameRateOverride == true)

        // Toggling GPS opt-in off while take is active MUST preserve frameRateAuditStatus & override flag.
        _ = store.updatePreferences { $0.locationTaggingEnabled = true }
        _ = store.updatePreferences { $0.locationTaggingEnabled = false }
        let afterGPSOff = try #require(try sidecarStore.loadAll().first)
        #expect(afterGPSOff.frameRateAuditStatus == "overridden")
        #expect(afterGPSOff.mixedFrameRateOverrideActive == true)

        // Resetting overrides clears both global and per-camera flags cleanly.
        #expect(store.resetAllMixedFrameRateOverrides())
        #expect(store.kit.preferences.allowMixedFrameRates == false)
        #expect(store.kit.cameras.allSatisfy { !$0.allowMixedFrameRateOverride })

        for s in store.orderedSessions { s.disconnect() }
    }

    @Test("Issue #103: setFrameRateOutcome rejects contradictory fresh readback while preserving camera truth")
    @MainActor
    func setFrameRatePreservesContradictoryReadback() async {
        let transport = FPSTestTransport()
        let cam = KitCamera(
            nickname: "Pocket 3 Contradict",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.90",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.90", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.90"]?(makeFPSStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.90"]?(makeFPSVideoParamFrame(resolution: .p1080, frameRate: .fps24))

        // Camera ACKs 0x02/0x18 for 30p, yet pushes fresh contradictory cam_video_param_v2(25p) during the ACK window.
        let handle = transport.handlesByHost["192.168.8.90"]!
        let previousOnSend = handle.onSend
        handle.onSend = { seq, frame in
            previousOnSend?(seq, frame)
            if frame.cmdSet == 0x02 && frame.cmdId == 0x18 {
                Task { @MainActor in
                    transport.onFrameByHost["192.168.8.90"]?(makeFPSVideoParamFrame(resolution: .p1080, frameRate: .fps25))
                }
            }
        }
        let outcome = await session.setFrameRateOutcome(.fps30)
        handle.onSend = previousOnSend

        if case .rejected(let detail) = outcome {
            #expect(detail.contains("25p"))
        } else {
            Issue.record("Expected contradictory 25p readback to return .rejected, got \(outcome)")
        }
        // Camera truth (25p) MUST remain intact rather than being wiped to nil!
        #expect(session.telemetry.frameRate == 25)
        #expect(session.requestedControlState.frameRate == nil)

        // Unknown FPS index (0xFF) after a previous valid format MUST prevent Pocket 3 format-poke
        // recovery from fabricating the older numeric FPS — assert ZERO 0x02/0x18 writes!
        let capBody: [UInt8] = [
            0x02,
            VideoResolution.p1080.rawValue, VideoFrameRate.fps25.rawValue, 0x00,
            VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue, 0x00,
        ]
        let capLen = UInt16(capBody.count)
        let capValue: [UInt8] = [0x01, UInt8(capLen & 0xFF), UInt8(capLen >> 8)] + capBody
        transport.onFrameByHost["192.168.8.90"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 91, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99,
            payload: SubscribePush.pack(name: CamCapVideoFormat.subscribeKey, value: capValue)
        ))
        transport.onFrameByHost["192.168.8.90"]?(makeFPSVideoParamFrame(
            resolution: .p1080,
            frameRate: VideoFrameRate(rawValue: 0xFF)
        ))
        #expect(session.telemetry.frameRate == nil)
        handle.sentFrames.removeAll()
        await session.runPocket3FirstPicturePokeIfSafe(generation: session.currentGeneration)
        let recoveryFormatWrites = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(recoveryFormatWrites.isEmpty)
        #expect(!session.hasUnresolvedFormatPoke)
        session.disconnect()
    }
}
