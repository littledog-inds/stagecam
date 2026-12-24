import Foundation
#if canImport(CoreVideo)
import CoreVideo
#endif
import OpenCineCore
import Testing
@testable import StageCamKit

@MainActor
private final class ControlledPhoneHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var sentCommands: [PhoneCameraCommand] = []
    var onCommand: (@MainActor (PhoneCameraCommand) -> Void)?
    var onInboundData: (@MainActor (Data) -> Void)?
    var onDisconnectCallback: (@MainActor (String?) -> Void)?

    init(host: String, port: UInt16) {
        self.resolvedHost = host
        self.resolvedPort = port
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        var decoder = PhoneCameraFrameDecoder()
        let frames = try decoder.append(data)
        for frame in frames {
            if case .controlJSON(let payload) = frame,
               let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
            {
                sentCommands.append(cmd)
                onCommand?(cmd)
            }
        }
    }

    func emitEvent(_ event: PhoneCameraEvent) {
        guard !isClosed, let encoded = try? PhoneCameraFrameCodec.encodeEvent(event) else { return }
        onInboundData?(encoded)
    }

    func simulateUnexpectedDrop(reason: String) {
        guard !isClosed else { return }
        isClosed = true
        onDisconnectCallback?(reason)
    }

    func close() {
        isClosed = true
    }
}

@MainActor
private final class ControlledPhoneTransport: PhoneCameraTransport {
    let nodeID = UUID()
    var lastHandle: ControlledPhoneHandle?
    var activeStatus: PhoneCameraStatus

    init() {
        self.activeStatus = Self.makeStatus(nodeID: nodeID, isRecording: false, elapsed: nil, takeID: nil)
    }

    static func makeStatus(
        nodeID: UUID,
        isRecording: Bool,
        elapsed: Int? = nil,
        takeID: UUID? = nil
    ) -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone",
            modelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            isRecording: isRecording,
            recordingElapsedSeconds: elapsed,
            activeTakeID: takeID,
            activeLens: .wide,
            availableLenses: [
                PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5),
                PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0),
                PhoneLensDescriptor(lens: .telephoto, displayLabel: "3x", zoomFactor: 3.0),
            ],
            resolution: .p4K,
            frameRate: 30,
            movieFragmentIntervalSeconds: 2.0,
            batteryPercent: 88,
            isCharging: true,
            storageFreeMB: 64_000,
            storageTotalMB: 128_000,
            recordRemainingSeconds: 5_000,
            thermalState: .nominal,
            timecode: nil,
            audioLeftDBFS: -20.0,
            audioRightDBFS: -20.0,
            isPreviewStreaming: false,
            serverPort: PhoneCameraProtocol.defaultPort
        )
    }

    func makeStatus(isRecording: Bool, elapsed: Int? = nil, takeID: UUID? = nil) -> PhoneCameraStatus {
        Self.makeStatus(nodeID: nodeID, isRecording: isRecording, elapsed: elapsed, takeID: takeID)
    }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let handle = ControlledPhoneHandle(host: host, port: port)
        handle.onInboundData = onData
        handle.onDisconnectCallback = onDisconnect
        handle.onCommand = { [weak self, weak handle] cmd in
            guard let self, let handle else { return }
            if case .hello = cmd {
                handle.emitEvent(.welcome(protocolVersion: Int(PhoneCameraProtocol.protocolVersion), status: self.activeStatus))
            }
        }
        lastHandle = handle
        return handle
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.160", port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBonjourBrowse() {}
}

@MainActor
private func waitForCondition(
    timeout: Duration = .seconds(3),
    _ predicate: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

@Suite("Phone Camera Node Safety & Efficiency (#172)", .serialized)
struct PhoneCameraSafetyAndEfficiencyTests {

    @Test("S1: Pending PhoneCameraSession setting write never blocks direct Stop or Stop All")
    @MainActor
    func pendingSettingWriteNeverBlocksStopOrStopAll() async throws {
        let transport = ControlledPhoneTransport()
        let cam = KitCamera(
            nickname: "Stage iPhone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.160",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
                .switchLensOrZoom: .confirmed,
            ]
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: transport,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        await session.connect(explicitHost: "192.168.8.160", explicitPort: PhoneCameraProtocol.defaultPort)
        let handle = try #require(transport.lastHandle)
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .stopped)

        // Hold setting writes open without replying, while replying immediately to stopRecording.
        var heldSetFormatRequestID: UUID?
        var heldSelectLensRequestID: UUID?
        var stopCommandsReceived = 0
        handle.onCommand = { cmd in
            switch cmd {
            case let .setFormat(requestID, _, _):
                heldSetFormatRequestID = requestID
            case let .selectLens(requestID, _):
                heldSelectLensRequestID = requestID
            case let .stopRecording(requestID, _, _):
                stopCommandsReceived += 1
                let stopped = transport.makeStatus(isRecording: false)
                transport.activeStatus = stopped
                handle.emitEvent(.commandReply(
                    requestID: requestID,
                    command: "stopRecording",
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: stopped
                ))
            default:
                break
            }
        }

        // 1. Hold setFormat in flight: isCommandInFlight is true, isStopBlockedByCommandInFlight is false.
        let formatTask = Task { @MainActor in
            await session.setFormat(resolution: .p1080, frameRate: 60)
        }
        let formatInFlight = await waitForCondition { heldSetFormatRequestID != nil }
        #expect(formatInFlight == true)
        #expect(session.isCommandInFlight == true)
        #expect(session.isStopBlockedByCommandInFlight == false)

        // Start All MUST still see the camera as busy while setFormat is pending.
        let startContext = GroupRecordCoordinator.buildContext(sessions: [session], forStop: false)
        let startPlan = GroupRecordCoordinator.makePlan(.start, context: startContext)
        #expect(startPlan.targets.isEmpty)

        // 2. Phone starts recording on-body while setFormat is still pending.
        let take1 = UUID()
        let recStatus1 = transport.makeStatus(isRecording: true, elapsed: 1, takeID: take1)
        transport.activeStatus = recStatus1
        handle.emitEvent(.status(recStatus1))
        #expect(session.telemetry.recording.isConfirmedRecording == true)
        #expect(session.isCommandInFlight == true)
        #expect(session.isStopBlockedByCommandInFlight == false)

        // Direct stopRecording() MUST still transmit over the wire and confirm!
        let directStop = await session.stopRecording()
        #expect(directStop == .confirmed)
        #expect(stopCommandsReceived == 1)
        #expect(session.telemetry.recording == .stopped)

        // Finish held setFormat reply cleanly.
        if let reqID = heldSetFormatRequestID {
            handle.emitEvent(.commandReply(
                requestID: reqID,
                command: "setFormat",
                accepted: false,
                errorCode: "recording_active",
                message: "Recording started",
                status: transport.activeStatus
            ))
        }
        #expect(await formatTask.value == false)
        #expect(session.isCommandInFlight == false)

        // 3. Hold selectLens in flight and confirm Stop All prepares AND confirms during on-body recording.
        let lensTask = Task { @MainActor in
            await session.selectLens(.telephoto)
        }
        let lensInFlight = await waitForCondition { heldSelectLensRequestID != nil }
        #expect(lensInFlight == true)
        #expect(session.isCommandInFlight == true)
        #expect(session.isStopBlockedByCommandInFlight == false)

        let take2 = UUID()
        let recStatus2 = transport.makeStatus(isRecording: true, elapsed: 2, takeID: take2)
        transport.activeStatus = recStatus2
        handle.emitEvent(.status(recStatus2))

        let stopPlan = GroupRecordCoordinator.prepareStopAll(sessions: [session])
        #expect(stopPlan != nil)
        #expect(stopPlan?.targetCameraIDs == [cam.id])
        if let stopPlan {
            let groupResult = await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: [session])
            #expect(groupResult?.confirmedCameraIDs == [cam.id])
        }
        #expect(stopCommandsReceived == 2)
        #expect(session.telemetry.recording == .stopped)

        if let reqID = heldSelectLensRequestID {
            handle.emitEvent(.commandReply(
                requestID: reqID,
                command: "selectLens",
                accepted: false,
                errorCode: "recording_active",
                message: "Recording started",
                status: transport.activeStatus
            ))
        }
        #expect(await lensTask.value == false)
        #expect(session.isCommandInFlight == false)
        #expect(session.isStopBlockedByCommandInFlight == false)

        // 4. Verify an actual in-flight stopRecording DOES set isStopBlockedByCommandInFlight = true.
        var heldStopRequestID: UUID?
        handle.onCommand = { cmd in
            if case let .stopRecording(requestID, _, _) = cmd {
                heldStopRequestID = requestID
            }
        }
        let recStatus3 = transport.makeStatus(isRecording: true, elapsed: 3, takeID: UUID())
        transport.activeStatus = recStatus3
        handle.emitEvent(.status(recStatus3))

        let activeStopTask = Task { @MainActor in
            await session.stopRecording()
        }
        let stopInFlight = await waitForCondition { heldStopRequestID != nil }
        #expect(stopInFlight == true)
        #expect(session.isStopBlockedByCommandInFlight == true)
        if let reqID = heldStopRequestID {
            let stopped = transport.makeStatus(isRecording: false)
            handle.emitEvent(.commandReply(
                requestID: reqID,
                command: "stopRecording",
                accepted: true,
                errorCode: nil,
                message: nil,
                status: stopped
            ))
        }
        #expect(await activeStopTask.value == .confirmed)
        #expect(session.isStopBlockedByCommandInFlight == false)

        session.disconnect()
    }

    @Test("S6: Disconnect during PhoneCameraSession.setFormat preserves disconnect error instead of Timed out")
    @MainActor
    func disconnectDuringSetFormatPreservesDisconnectError() async throws {
        let transport = ControlledPhoneTransport()
        let cam = KitCamera(
            nickname: "Drop Format iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.161",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: transport,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        await session.connect(explicitHost: "192.168.8.161", explicitPort: PhoneCameraProtocol.defaultPort)
        let handle = try #require(transport.lastHandle)

        var sawSetFormat = false
        handle.onCommand = { cmd in
            if case .setFormat = cmd {
                sawSetFormat = true
            }
        }

        // 1. Unexpected link drop during setFormat MUST preserve the disconnect reason, never "Timed out".
        let dropFormatTask = Task { @MainActor in
            await session.setFormat(resolution: .p1080, frameRate: 60)
        }
        let sentFirst = await waitForCondition { sawSetFormat }
        #expect(sentFirst == true)

        handle.simulateUnexpectedDrop(reason: "Wi-Fi link dropped")
        let dropResult = await dropFormatTask.value
        #expect(dropResult == false)
        #expect(session.lastError == "Wi-Fi link dropped")
        let hasTimeoutText = session.lastError?.localizedCaseInsensitiveContains("timed out") ?? false
        #expect(hasTimeoutText == false)
        #expect(session.isCommandInFlight == false)

        // 2. Intentional disconnect() during setFormat MUST NOT fabricate a "Timed out" error.
        await session.connect(explicitHost: "192.168.8.161", explicitPort: PhoneCameraProtocol.defaultPort)
        let handle2 = try #require(transport.lastHandle)
        var sawSecondFormat = false
        handle2.onCommand = { cmd in
            if case .setFormat = cmd {
                sawSecondFormat = true
            }
        }
        let manualFormatTask = Task { @MainActor in
            await session.setFormat(resolution: .p4K, frameRate: 24)
        }
        let sentSecond = await waitForCondition { sawSecondFormat }
        #expect(sentSecond == true)

        session.disconnect()
        let manualResult = await manualFormatTask.value
        #expect(manualResult == false)
        #expect(session.lastError == nil)
        #expect(session.isCommandInFlight == false)
    }

    @Test("C2 & C9: iPhone Camera Node preview demand policy, 420 YpCbCr selection, and 20 s storage scheduler")
    func previewDemandPolicyAndTelemetryScheduler() {
        // 1. Zero clients -> preview connection disabled.
        let idle = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: false,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .nominal,
            isCaptureInterrupted: false,
            isSessionRunning: true
        )
        #expect(idle.isConnectionEnabled == false)
        #expect(idle.effectiveMaxFPS == 0)

        // 2. Subscribed client under nominal -> enabled at full requested FPS.
        let nominal = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .nominal,
            isCaptureInterrupted: false,
            isSessionRunning: true
        )
        #expect(nominal.isConnectionEnabled == true)
        #expect(nominal.effectiveMaxFPS == 5)

        // 3. Serious thermal throttles preview FPS to 2 without disabling preview.
        let serious = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .serious,
            isCaptureInterrupted: false,
            isSessionRunning: true
        )
        #expect(serious.isConnectionEnabled == true)
        #expect(serious.effectiveMaxFPS == 2)

        // 4. Critical thermal disables preview connection; cool-down restores it cleanly.
        let critical = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .critical,
            isCaptureInterrupted: false,
            isSessionRunning: true
        )
        #expect(critical.isConnectionEnabled == false)
        #expect(critical.effectiveMaxFPS == 0)

        let cooled = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .fair,
            isCaptureInterrupted: false,
            isSessionRunning: true
        )
        #expect(cooled.isConnectionEnabled == true)
        #expect(cooled.effectiveMaxFPS == 5)

        // 5. Interrupted or stopped session disables preview connection.
        let interrupted = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .nominal,
            isCaptureInterrupted: true,
            isSessionRunning: true
        )
        #expect(interrupted.isConnectionEnabled == false)

        let stoppedSession = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: true,
            requestedMaxFPS: 5,
            requestedMaxWidth: 640,
            requestedJPEGQuality: 0.45,
            thermalState: .nominal,
            isCaptureInterrupted: false,
            isSessionRunning: false
        )
        #expect(stoppedSession.isConnectionEnabled == false)

        #if canImport(CoreVideo)
        // 6. Pixel format policy prefers 420 YpCbCr over 32BGRA.
        #expect(
            PhoneNodePreviewDemandPolicy.preferredPixelFormat(available: [
                kCVPixelFormatType_32BGRA,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ]) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        #expect(
            PhoneNodePreviewDemandPolicy.preferredPixelFormat(available: [
                kCVPixelFormatType_32BGRA,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        #expect(
            PhoneNodePreviewDemandPolicy.preferredPixelFormat(available: [
                kCVPixelFormatType_32BGRA,
            ]) == kCVPixelFormatType_32BGRA
        )
        #expect(
            PhoneNodePreviewDemandPolicy.preferredPixelFormat(available: [])
                == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        #endif

        // 7. Storage telemetry scheduler samples on a 20 s cadence (within 15-30 s), not 1 Hz.
        var scheduler = PhoneNodeTelemetryScheduler()
        #expect(scheduler.storageSampleInterval >= .seconds(15))
        #expect(scheduler.storageSampleInterval <= .seconds(30))

        let t0 = ContinuousClock.now
        #expect(scheduler.shouldSampleStorage(at: t0) == true)
        scheduler.markStorageSampled(at: t0)

        for sec in 1..<20 {
            let tick = t0.advanced(by: .seconds(sec))
            #expect(scheduler.shouldSampleStorage(at: tick) == false)
        }
        // Forced refresh (format change / stop recording / foreground) bypasses interval.
        #expect(scheduler.shouldSampleStorage(at: t0.advanced(by: .seconds(3)), force: true) == true)

        // At 20 s, periodic storage sampling fires again.
        let t20 = t0.advanced(by: .seconds(20))
        #expect(scheduler.shouldSampleStorage(at: t20) == true)
        scheduler.markStorageSampled(at: t20)
        #expect(scheduler.shouldSampleStorage(at: t0.advanced(by: .seconds(25))) == false)
        scheduler.reset()
        #expect(scheduler.shouldSampleStorage(at: t0.advanced(by: .seconds(25))) == true)

        // 8. Longest-edge preview scaling bounds portrait frames to 360x640 (never 640x1138),
        // keeps landscape frames at 640x360, and never upscales small inputs (#204).
        let landscape = PhoneNodePreviewDemandPolicy.scaledPreviewDimensions(
            width: 3840, height: 2160, maxDimension: 640
        )
        #expect(landscape.width == 640 && landscape.height == 360)

        let portrait = PhoneNodePreviewDemandPolicy.scaledPreviewDimensions(
            width: 2160, height: 3840, maxDimension: 640
        )
        #expect(portrait.width == 360 && portrait.height == 640)

        let small = PhoneNodePreviewDemandPolicy.scaledPreviewDimensions(
            width: 320, height: 180, maxDimension: 640
        )
        #expect(small.width == 320 && small.height == 180)
    }

    @Test("Issue #204: PhoneCameraSession requests 15 fps nominal preview and throttles to 2 fps under keyframeOnly policy")
    @MainActor
    func phoneSessionRequests15FPSNominalAnd2FPSThrottled() async throws {
        let transport = ControlledPhoneTransport()
        let cam = KitCamera(
            nickname: "Stage iPhone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone16,2",
            lastKnownHost: "192.168.8.200",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: transport,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        await session.connect(explicitHost: "192.168.8.200", explicitPort: PhoneCameraProtocol.defaultPort)
        let handle = try #require(transport.lastHandle)

        session.setInlinePreviewEnabled(true)
        try await Task.sleep(for: .milliseconds(25))
        let startNominal = handle.sentCommands.compactMap { cmd -> (Int, Int)? in
            if case let .startPreview(_, fps, width, _) = cmd { return (fps, width) }
            return nil
        }.last
        #expect(startNominal?.0 == 15)
        #expect(startNominal?.1 == 640)

        session.applyPreviewPolicy(PreviewPanePolicy(decodeEnabled: true, keyframeOnly: true))
        try await Task.sleep(for: .milliseconds(25))
        let startThrottled = handle.sentCommands.compactMap { cmd -> (Int, Int)? in
            if case let .startPreview(_, fps, width, _) = cmd { return (fps, width) }
            return nil
        }.last
        #expect(startThrottled?.0 == 2)
        #expect(startThrottled?.1 == 480)

        session.disconnect()
    }
}
