import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@Suite("Controls UI polish helpers & metadata pills")
struct ControlsUIPolishTests {
    @Test("Tally tone maps link status and honest recording state without guessing")
    func tallyToneResolution() {
        #expect(ControlsTallyTone.resolve(linkStatus: .connected(host: "192.168.8.101"), recording: .recording(elapsedSeconds: 42)) == .recording)
        #expect(ControlsTallyTone.resolve(linkStatus: .connected(host: "192.168.8.101"), recording: .recording(elapsedSeconds: nil)) == .recording)
        #expect(ControlsTallyTone.resolve(linkStatus: .connected(host: "192.168.8.101"), recording: .unknown) == .unknown)
        #expect(ControlsTallyTone.resolve(linkStatus: .connected(host: "192.168.8.101"), recording: .stopped) == .stopped)

        // Disconnected/connecting/reconnecting always map to offline regardless of stale recording enum.
        #expect(ControlsTallyTone.resolve(linkStatus: .disconnected, recording: .stopped) == .offline)
        #expect(ControlsTallyTone.resolve(linkStatus: .connecting(phase: "Probing"), recording: .unknown) == .offline)
        #expect(ControlsTallyTone.resolve(linkStatus: .reconnecting(attempt: 1, maxAttempts: 4), recording: .unknown) == .offline)
    }

    @Test("Asymmetric layout policy uses balanced 55/45 split on iPad and falls back to 50/50 when narrow or disabled")
    func asymmetricLayoutFractions() {
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 0, availableWidth: 740, asymmetricEnabled: true) == 0.55)
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 1, availableWidth: 740, asymmetricEnabled: true) == 0.45)
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 2, availableWidth: 1024, asymmetricEnabled: true) == 0.55)

        // Disabled preference or narrow split-screen falls back cleanly to 50/50.
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 0, availableWidth: 1024, asymmetricEnabled: false) == 0.50)
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 0, availableWidth: 580, asymmetricEnabled: true) == 0.50)
        #expect(ControlsAsymmetricLayoutPolicy.leftColumnFraction(rowIndex: 1, availableWidth: .nan, asymmetricEnabled: true) == 0.50)
    }

    @Test("Target row min height fills portrait iPad 2-row viewports without clipping or stretching 3+ rows")
    func targetRowMinHeight() {
        // iPad mini portrait: ~820 pt mosaic viewport with 2 rows -> capped cleanly at maxAutoFillRowHeight (390)
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 820, rowCount: 2, rowSpacing: 8, isAccessibilitySize: false) == 390)
        // iPad mini landscape: ~540 pt mosaic viewport with 2 rows -> (540 - 8) / 2 = 266
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 540, rowCount: 2, rowSpacing: 8, isAccessibilitySize: false) == 266)
        // Single row caps at 65% of viewport (up to maxAutoFillRowHeight)
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 500, rowCount: 1, rowSpacing: 8, isAccessibilitySize: false) == 325)
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 900, rowCount: 1, rowSpacing: 8, isAccessibilitySize: false) == 390)
        // 3+ rows or accessibility Dynamic Type always use natural height (0) so scrolling stays crisp
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 820, rowCount: 3, rowSpacing: 8, isAccessibilitySize: false) == 0)
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 820, rowCount: 2, rowSpacing: 8, isAccessibilitySize: true) == 0)
        #expect(ControlsAsymmetricLayoutPolicy.targetRowMinHeight(viewportHeight: 0, rowCount: 2, rowSpacing: 8, isAccessibilitySize: false) == 0)

        // Compact vertical density activates for 2-row landscape viewports (< 640 pt) and stays off on portrait/accessibility
        #expect(ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(viewportHeight: 540, rowCount: 2, isAccessibilitySize: false))
        #expect(!ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(viewportHeight: 820, rowCount: 2, isAccessibilitySize: false))
        #expect(!ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(viewportHeight: 540, rowCount: 2, isAccessibilitySize: true))
        #expect(!ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(viewportHeight: 540, rowCount: 1, isAccessibilitySize: false))
    }

    @Test("Format pill combines resolution, frame rate, and override suffix honestly")
    func formatResolutionAndFPS() {
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "4K", frameRate: 30.0) == "4K30")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "1080p", frameRate: 60.0) == "1080p60")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "2.7K", frameRate: 24.0) == "2.7K24")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "4K", frameRate: 60.0, allowMixedFrameRateOverride: true) == "4K60 OVR")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "4K", frameRate: 29.97) == "4K · 29.97p")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "4K 4:3", frameRate: 30.0) == "4K 4:3 · 30p")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: nil, frameRate: 30.0) == "30p")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: nil, frameRate: 60.0, allowMixedFrameRateOverride: true) == "60p OVR")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "4K", frameRate: nil) == "4K")
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: "   ", frameRate: 0) == nil)
        #expect(CameraMetadataPillModel.formatResolutionAndFPS(resolutionLabel: nil, frameRate: .nan) == nil)
    }

    @Test("Zoom formatting and stop cycling wrap cleanly across hardware-gated stops")
    func zoomFormattingAndCycling() {
        #expect(CameraMetadataPillModel.formatZoomFactor(1.0) == "1.0x")
        #expect(CameraMetadataPillModel.formatZoomFactor(2.0) == "2.0x")
        #expect(CameraMetadataPillModel.formatZoomFactor(1.5) == "1.5x")
        #expect(CameraMetadataPillModel.formatZoomFactor(12.0) == "12x")
        #expect(CameraMetadataPillModel.formatZoomFactor(18.0) == "18x")
        #expect(CameraMetadataPillModel.formatZoomFactor(0.2) == "1.0x")
        #expect(CameraMetadataPillModel.formatZoomFactor(.nan) == "1.0x")

        // Pocket 4 Pro stops: [1, 3, 6, 12, 18]
        let p4pStops = [1.0, 3.0, 6.0, 12.0, 18.0]
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: p4pStops) == 3.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.03, supportedStops: p4pStops) == 3.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 3.0, supportedStops: p4pStops) == 6.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 4.5, supportedStops: p4pStops) == 6.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 12.0, supportedStops: p4pStops) == 18.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 18.0, supportedStops: p4pStops) == 1.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 17.97, supportedStops: p4pStops) == 1.0)

        // Pocket 3 4K stops: [1, 2]
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: [2.0, 1.0, 2.0]) == 2.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 2.0, supportedStops: [1.0, 2.0]) == 1.0)

        // Non-zoom bodies (Osmo Nano, Action 6, SlowMo mode): [] or [1.0] -> nil
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: []) == nil)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: [1.0]) == nil)
        #expect(CameraMetadataPillModel.nextZoomStop(current: .nan, supportedStops: [1.0, 2.0]) == 1.0)

        // Older Pocket 4 Pro firmware clamping an accepted 18x ceiling request at 12x wraps back
        // to 1.0x ONLY after fresh lens feedback confirms the camera stayed clamped at 12x.
        let unconfirmed18At12 = AcceptedZoomRequest(baselineFactor: 12.0, requestedFactor: 18.0, observedFeedbackAfterAck: false)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 12.0, supportedStops: p4pStops, lastAcceptedRequest: unconfirmed18At12) == 18.0)

        let clamped18At12 = AcceptedZoomRequest(baselineFactor: 12.0, requestedFactor: 18.0, observedFeedbackAfterAck: true)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 12.0, supportedStops: p4pStops, lastAcceptedRequest: clamped18At12) == 1.0)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 12.1, supportedStops: p4pStops, lastAcceptedRequest: clamped18At12) == 1.0)
        // Pocket 3 at 1x in 4K acknowledging 2x before lens feedback arrives does NOT reverse to 1x.
        let pending2From1 = AcceptedZoomRequest(baselineFactor: 1.0, requestedFactor: 2.0, observedFeedbackAfterAck: false)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: [1.0, 2.0], lastAcceptedRequest: pending2From1) == 2.0)
        // If the camera body moved manually away from 12x to 3x, cycling resumes normally to 6x.
        #expect(CameraMetadataPillModel.nextZoomStop(current: 3.0, supportedStops: p4pStops, lastAcceptedRequest: clamped18At12) == 6.0)
        // Ordinary intermediate requests (e.g., 1x -> 3x) waiting on lens feedback do NOT skip to 6x.
        let pending3From1 = AcceptedZoomRequest(baselineFactor: 1.0, requestedFactor: 3.0, observedFeedbackAfterAck: true)
        #expect(CameraMetadataPillModel.nextZoomStop(current: 1.0, supportedStops: p4pStops, lastAcceptedRequest: pending3From1) == 3.0)
    }

    @Test("Metadata pill model gates cycling on fresh zoom feedback and hides zoom on non-zoom/offline cameras")
    func metadataPillModelAssembly() {
        let telemetry = CameraTelemetry(
            recording: .recording(elapsedSeconds: 120),
            frameRate: 30,
            videoResolutionLabel: "4K",
            colorModeLabel: "D-Log M"
        )

        let zoomCapable = CameraMetadataPillModel.make(
            telemetry: telemetry,
            linkStatus: .connected(host: "192.168.8.101"),
            reportedZoomFactor: 1.0,
            supportedZoomStops: [1.0, 2.0],
            allowMixedFrameRateOverride: false
        )
        #expect(zoomCapable.formatLabel == "4K30")
        #expect(zoomCapable.colorLabel == "D-Log M")
        #expect(zoomCapable.zoomLabel == "1.0x")
        #expect(zoomCapable.isZoomInteractive)
        #expect(zoomCapable.canCycleZoom)
        #expect(zoomCapable.summaryText == "4K30 · D-Log M · 1.0x")

        // Connected zoom-capable camera without fresh zoom feedback yet exposes stop picker only (no blind cycle).
        let unreportedZoom = CameraMetadataPillModel.make(
            telemetry: telemetry,
            linkStatus: .connected(host: "192.168.8.101"),
            reportedZoomFactor: nil,
            supportedZoomStops: [1.0, 2.0],
            allowMixedFrameRateOverride: false
        )
        #expect(unreportedZoom.zoomLabel == nil)
        #expect(unreportedZoom.isZoomInteractive)
        #expect(!unreportedZoom.canCycleZoom)
        #expect(unreportedZoom.summaryText == "4K30 · D-Log M")

        // Non-zoom model omits zoom pill completely.
        let nonZoom = CameraMetadataPillModel.make(
            telemetry: telemetry,
            linkStatus: .connected(host: "192.168.8.103"),
            reportedZoomFactor: 1.0,
            supportedZoomStops: [],
            allowMixedFrameRateOverride: false
        )
        #expect(nonZoom.zoomLabel == nil)
        #expect(!nonZoom.isZoomInteractive)
        #expect(!nonZoom.canCycleZoom)
        #expect(nonZoom.summaryText == "4K30 · D-Log M")

        // Offline camera hides interactive zoom pill even if model supports zoom.
        let offline = CameraMetadataPillModel.make(
            telemetry: CameraTelemetry(recording: .unknown),
            linkStatus: .disconnected,
            reportedZoomFactor: 2.0,
            supportedZoomStops: [1.0, 3.0, 6.0],
            allowMixedFrameRateOverride: false
        )
        #expect(offline.isEmpty)
        #expect(!offline.isZoomInteractive)
        #expect(!offline.canCycleZoom)
    }

    @Test("DJIStationSession populates format/color, clears unknown color reports, gates D-Log2 zoom, and resets zoom on reconnect")
    @MainActor
    func sessionPopulatesFormatAndColorTelemetry() async throws {
        let transport = PolishTestTransport()
        let camera = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)

        // Fresh connection has no reported zoom factor yet.
        #expect(session.reportedZoomFactor == nil)

        // Deliver cam_video_param_v2 (4K 30p) and cam_image_effect (D-Log = 0x17)
        let dLogByte = ColorMode.dLog.wireByte(for: session.resolvedModel)
        transport.onFrame?(makeSubscribePush(key: "cam_video_param_v2", value: [VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue]))
        transport.onFrame?(makeSubscribePush(key: "cam_image_effect", value: [0x00, 0x00, dLogByte, 0x00]))

        #expect(session.telemetry.videoResolutionLabel == "4K")
        #expect(session.telemetry.frameRate == 30.0)
        #expect(session.telemetry.colorModeLabel == "D-Log")
        #expect(session.supportedZoomStops == [1.0, 3.0, 6.0, 12.0, 18.0])

        // D-Log2 disables remote zoom stops completely and rejects setZoom.
        let dLog2Byte = ColorMode.dLog2.wireByte(for: session.resolvedModel)
        transport.onFrame?(makeSubscribePush(key: "cam_image_effect", value: [0x00, 0x00, dLog2Byte, 0x00]))
        #expect(session.telemetry.colorModeLabel == "D-Log2")
        #expect(session.supportedZoomStops.isEmpty)
        let blockedInDLog2 = await session.setZoom(factor: 3.0)
        #expect(!blockedInDLog2)

        // An explicit cam_image_effect with an unrecognized color byte clears stale colorModeLabel
        // WITHOUT clearing an active D-Log2 zoom restriction until a known color profile refreshes it (N24).
        transport.onFrame?(makeSubscribePush(key: "cam_image_effect", value: [0x00, 0x00, 0xFE, 0x00]))
        #expect(session.telemetry.colorModeLabel == nil)
        #expect(session.supportedZoomStops.isEmpty)
        let blockedAfterUnknownColor = await session.setZoom(factor: 3.0)
        #expect(!blockedAfterUnknownColor)

        // Refreshing with a known unrestricted color profile lifts the prior D-Log2 zoom restriction,
        // and a subsequent unknown color byte from an unrestricted mode clears colorModeLabel without
        // imposing a false zoom restriction.
        transport.onFrame?(makeSubscribePush(key: "cam_image_effect", value: [0x00, 0x00, dLogByte, 0x00]))
        #expect(session.telemetry.colorModeLabel == "D-Log")
        #expect(session.supportedZoomStops == [1.0, 3.0, 6.0, 12.0, 18.0])
        transport.onFrame?(makeSubscribePush(key: "cam_image_effect", value: [0x00, 0x00, 0xFE, 0x00]))
        #expect(session.telemetry.colorModeLabel == nil)
        #expect(session.supportedZoomStops == [1.0, 3.0, 6.0, 12.0, 18.0])

        // An acknowledged setZoom without camera lens feedback must NOT fabricate reportedZoomFactor.
        let zoomAckWithoutFeedback = await session.setZoom(factor: 18.0)
        #expect(zoomAckWithoutFeedback)
        #expect(session.reportedZoomFactor == nil)
        #expect(session.lastAcceptedZoomRequest == nil)
        let unconfirmedPills = CameraMetadataPillModel.make(
            telemetry: session.telemetry,
            linkStatus: session.linkStatus,
            reportedZoomFactor: session.reportedZoomFactor,
            supportedZoomStops: session.supportedZoomStops,
            allowMixedFrameRateOverride: session.camera.allowMixedFrameRateOverride
        )
        #expect(!unconfirmedPills.canCycleZoom)
        #expect(unconfirmedPills.isZoomInteractive)

        // Genuine cam_lens_state lens feedback populates reportedZoomFactor and enables cycling.
        transport.onFrame?(makeLensZoomPush(zoomFactor: 3.0))
        #expect(session.reportedZoomFactor != nil)
        #expect(abs((session.reportedZoomFactor ?? 0) - 3.0) < 0.05)

        let zoomOK = await session.setZoom(factor: 6.0)
        #expect(zoomOK)
        #expect(session.lastAcceptedZoomRequest?.requestedFactor == 6.0)
        #expect(abs((session.lastAcceptedZoomRequest?.baselineFactor ?? 0) - 3.0) < 0.05)

        let pills = CameraMetadataPillModel.make(
            telemetry: session.telemetry,
            linkStatus: session.linkStatus,
            reportedZoomFactor: session.reportedZoomFactor,
            supportedZoomStops: session.supportedZoomStops,
            allowMixedFrameRateOverride: session.camera.allowMixedFrameRateOverride
        )
        #expect(pills.summaryText == "4K30 · 3.0x")
        #expect(pills.canCycleZoom)

        session.disconnect()
        #expect(session.reportedZoomFactor == nil)
        #expect(session.currentZoomFactor == 1.0)
        #expect(session.lastAcceptedZoomRequest == nil)
    }

    @Test("Lowering format zoom ceiling invalidates out-of-range zoom feedback and prevents stale restoration")
    @MainActor
    func formatChangeInvalidatesOutOfRangeZoomFeedback() async throws {
        let transport = PolishTestTransport()
        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.102"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        // At 1080p, Pocket 3 allows [1, 2, 4] and camera reports 4.0x lens feedback.
        transport.onFrame?(makeSubscribePush(key: "cam_video_param_v2", value: [VideoResolution.p1080.rawValue, VideoFrameRate.fps30.rawValue]))
        transport.onFrame?(makeLensZoomPush(zoomFactor: 4.0))
        #expect(session.supportedZoomStops == [1.0, 2.0, 4.0])
        #expect(abs((session.reportedZoomFactor ?? 0) - 4.0) < 0.05)

        // Switching to 4K lowers Pocket 3 zoom stops to [1, 2]; out-of-range 4.0x feedback is cleared.
        transport.onFrame?(makeSubscribePush(key: "cam_video_param_v2", value: [VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue]))
        #expect(session.supportedZoomStops == [1.0, 2.0])
        #expect(session.reportedZoomFactor == nil)

        // An unrelated battery frame must NOT restore the cleared 4.0x zoom reading.
        var battPayload = [UInt8](repeating: 0, count: 36)
        battPayload[20] = 80
        transport.onFrame?(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 15,
            flags: 0x40,
            cmdSet: 0x0D,
            cmdId: 0x02,
            payload: battPayload
        ))
        #expect(session.telemetry.batteryPercent == 80)
        #expect(session.reportedZoomFactor == nil)

        // A delayed 4.0x lens report arriving AFTER switching to 4K must also be rejected.
        transport.onFrame?(makeLensZoomPush(zoomFactor: 4.0))
        #expect(session.reportedZoomFactor == nil)

        // Older cam_fov (1.0x) followed by newer cam_lens_state (2.0x) clears obsolete FOV,
        // so a subsequent invalid lens report (0) clears reportedZoomFactor instead of reverting to 1.0x.
        let oneXFov = UInt32(12_287)
        let oneXFovFrame = makeSubscribePush(key: "cam_fov", value: [
            UInt8(oneXFov & 0xFF),
            UInt8((oneXFov >> 8) & 0xFF),
            UInt8((oneXFov >> 16) & 0xFF),
            UInt8((oneXFov >> 24) & 0xFF),
        ])
        transport.onFrame?(oneXFovFrame)
        transport.onFrame?(makeLensZoomPush(zoomFactor: 2.0))
        #expect(abs((session.reportedZoomFactor ?? 0) - 2.0) < 0.05)

        // An invalid cam_lens_state clears zoomLens without resurrecting the older 1.0x cam_fov.
        transport.onFrame?(makeSubscribePush(key: "cam_lens_state", value: [UInt8](repeating: 0, count: 16)))
        #expect(session.reportedZoomFactor == nil)

        // Fresh cam_fov (1.0x) arriving AFTER zoomLens is cleared populates reportedZoomFactor cleanly,
        // and cam_fov=0 withdraws it back to nil.
        transport.onFrame?(oneXFovFrame)
        #expect(abs((session.reportedZoomFactor ?? 0) - 1.0) < 0.05)
        transport.onFrame?(makeSubscribePush(key: "cam_fov", value: [0, 0, 0, 0]))
        #expect(session.reportedZoomFactor == nil)

        session.disconnect()
    }

    @Test("Session serializes overlapping setZoom calls across controls without blocking recording")
    @MainActor
    func sessionSerializesOverlappingZoomRequests() async throws {
        let transport = PolishTestTransport()
        transport.autoAckZoom = false
        let camera = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrame?(makeLensZoomPush(zoomFactor: 1.0))

        let firstTask = Task { @MainActor in
            await session.setZoom(factor: 3.0)
        }
        // Bounded yield until the first zoom request reaches the transport and awaits reply.
        var yields = 0
        while !session.isZoomCommandInFlight && yields < 200 {
            await Task.yield()
            yields += 1
        }
        try #require(session.isZoomCommandInFlight)
        #expect(!session.isCommandInFlight)

        // Second overlapping zoom request is rejected immediately without transmitting a frame.
        let sentBeforeOverlap = transport.sentZoomSequences.count
        let overlapResult = await session.setZoom(factor: 6.0)
        #expect(!overlapResult)
        #expect(transport.sentZoomSequences.count == sentBeforeOverlap)

        // Now ACK the first request and verify it completes cleanly and clears in-flight state.
        let firstSeq = try #require(transport.sentZoomSequences.first)
        transport.onFrame?(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: firstSeq,
            flags: 0xC0,
            cmdSet: 0x02,
            cmdId: 0xB8,
            payload: [0x00]
        ))
        let firstResult = await firstTask.value
        #expect(firstResult)
        #expect(!session.isZoomCommandInFlight)
        #expect(session.lastAcceptedZoomRequest?.requestedFactor == 3.0)
        #expect(session.lastAcceptedZoomRequest?.observedFeedbackAfterAck == false)

        // While zoomLens is cached, an intervening cam_fov push does NOT count as fresh lens feedback.
        let oneXFov = UInt32(12_287)
        transport.onFrame?(makeSubscribePush(key: "cam_fov", value: [
            UInt8(oneXFov & 0xFF),
            UInt8((oneXFov >> 8) & 0xFF),
            UInt8((oneXFov >> 16) & 0xFF),
            UInt8((oneXFov >> 24) & 0xFF),
        ]))
        #expect(session.lastAcceptedZoomRequest?.observedFeedbackAfterAck == false)

        // When a camera clamps 18x at 12x and sends ACK + 12x lens feedback immediately together,
        // observedFeedbackAfterAck is preserved as true so nextZoomStop wraps cleanly to 1.0x.
        transport.onFrame?(makeLensZoomPush(zoomFactor: 12.0))
        let clampTask = Task { @MainActor in
            await session.setZoom(factor: 18.0)
        }
        var clampYields = 0
        while !session.isZoomCommandInFlight && clampYields < 200 {
            await Task.yield()
            clampYields += 1
        }
        let clampSeq = try #require(transport.sentZoomSequences.last)
        transport.onFrame?(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: clampSeq,
            flags: 0xC0,
            cmdSet: 0x02,
            cmdId: 0xB8,
            payload: [0x00]
        ))
        // Deliver immediate 12x lens clamp feedback right after the ACK before the poll wakes up.
        transport.onFrame?(makeLensZoomPush(zoomFactor: 12.0))
        #expect(await clampTask.value)
        #expect(session.lastAcceptedZoomRequest?.observedFeedbackAfterAck == true)
        #expect(CameraMetadataPillModel.nextZoomStop(
            current: session.reportedZoomFactor ?? 12.0,
            supportedStops: session.supportedZoomStops,
            lastAcceptedRequest: session.lastAcceptedZoomRequest
        ) == 1.0)

        session.disconnect()
    }
}

private func makeLensZoomPush(zoomFactor: Double) -> Duml.Frame {
    let encoded = CamFov.lensPosition(for: zoomFactor)
    var value = [UInt8](repeating: 0, count: 16)
    value[14] = UInt8(encoded & 0xFF)
    value[15] = UInt8((encoded >> 8) & 0xFF)
    return makeSubscribePush(key: "cam_lens_state", value: value)
}

private func makeSubscribePush(key: String, value: [UInt8]) -> Duml.Frame {
    let payload = SubscribePush.pack(name: key, value: value)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 10,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

@MainActor
private final class PolishTestDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: (@MainActor (Duml.Frame, UInt16) -> Void)?
    private var nextSeq: UInt16 = 0x100

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(frame, seq)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 20, receiveErrors: 0, lastDatagramAge: 0.05)
    }

    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class PolishTestTransport: DJIStationTransport {
    var onFrame: (@MainActor (Duml.Frame) -> Void)?
    var autoAckZoom = true
    var sentZoomSequences: [UInt16] = []

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        self.onFrame = onFrame
        let handle = PolishTestDatalinkHandle(host: host)
        handle.onSend = { [weak self] frame, seq in
            guard let self else { return }
            if frame.cmdSet == 0x02 && frame.cmdId == 0xB8 {
                self.sentZoomSequences.append(seq)
                guard self.autoAckZoom else { return }
                let reply = Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
                    cmdId: 0xB8,
                    payload: [0x00]
                )
                Task { @MainActor in onFrame(reply) }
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
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}
