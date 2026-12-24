import Foundation
import OpenCineCameraVocabulary
import OpenCineDJI
import Testing
@testable import StageCamKit
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@Suite("Gimbal Auto-Aim & Vision Math")
struct GimbalAutoAimTests {
    // MARK: - Optical FOV Resolution

    @Test("Optical FOV narrows strictly from 1x wide through 3x/6x/12x/18x on Pocket 4 Pro")
    func pocket4ProFOVNarrowsWithZoom() {
        let camera = KitCamera(
            nickname: "Cam A",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        let p4pModel = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let profile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: p4pModel, modelId: 0x0022)
        )

        #expect(profile.supportsMotorizedGimbalAim)
        #expect(profile.supportsVisionAutoAim)
        #expect(abs(profile.baseFocalLengthEquivalentMm - 20.0) < 0.01)

        let fov1x = GimbalFieldOfView.resolve(for: profile, zoomFactor: 1.0)
        let fov3x = GimbalFieldOfView.resolve(for: profile, zoomFactor: 3.0)
        let fov6x = GimbalFieldOfView.resolve(for: profile, zoomFactor: 6.0)
        let fov12x = GimbalFieldOfView.resolve(for: profile, zoomFactor: 12.0)
        let fov18x = GimbalFieldOfView.resolve(for: profile, zoomFactor: 18.0)

        // 20 mm full-frame 16:9: HFOV ≈ 83.97°, VFOV ≈ 53.7°
        #expect(abs(fov1x.horizontalDeg - 83.97) < 0.25)
        #expect(abs(fov1x.verticalDeg - 53.70) < 0.25)
        // 60 mm: HFOV ≈ 33.40°
        #expect(abs(fov3x.horizontalDeg - 33.40) < 0.25)
        #expect(fov1x.horizontalDeg > fov3x.horizontalDeg)
        #expect(fov3x.horizontalDeg > fov6x.horizontalDeg)
        #expect(fov6x.horizontalDeg > fov12x.horizontalDeg)
        #expect(fov12x.horizontalDeg > fov18x.horizontalDeg)
        #expect(fov18x.horizontalDeg > 4.0 && fov18x.horizontalDeg < 7.0)
    }

    @Test("Phone explicit videoFieldOfView and lens focal lengths compute accurate FOV")
    func phoneLensAndExplicitFOV() {
        let camera = KitCamera(
            nickname: "iPhone Wide",
            family: .iPhoneCamera,
            modelName: "iPhone 18 Pro Max"
        )
        let profile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .phoneNode(platform: .ios),
            probe: CameraFeatureRuntimeProbe(
                linkStatus: .connected(host: "192.168.8.150"),
                phoneLenses: [
                    PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5, focalLengthEquivalentMm: 13),
                    PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 24),
                    PhoneLensDescriptor(lens: .superTelephoto, displayLabel: "5x", zoomFactor: 5.0, focalLengthEquivalentMm: 120),
                ]
            )
        )

        #expect(!profile.supportsMotorizedGimbalAim)
        #expect(!profile.supportsVisionAutoAim)

        let uwFOV = GimbalFieldOfView.resolve(for: profile, zoomFactor: 0.5)
        let wideFOV = GimbalFieldOfView.resolve(for: profile, zoomFactor: 1.0)
        let teleFOV = GimbalFieldOfView.resolve(for: profile, zoomFactor: 5.0)
        #expect(uwFOV.horizontalDeg > wideFOV.horizontalDeg)
        #expect(wideFOV.horizontalDeg > teleFOV.horizontalDeg)
        #expect(abs(wideFOV.horizontalDeg - 73.74) < 0.25)

        let explicit = GimbalFieldOfView.resolve(
            for: profile,
            zoomFactor: 1.0,
            phoneVideoFieldOfViewDeg: 68.5
        )
        #expect(abs(explicit.horizontalDeg - 68.5) < 0.01)
        #expect(explicit.verticalDeg < explicit.horizontalDeg)
    }

    // MARK: - GimbalAimMath Tap Projection & Mechanical Clamping

    @Test("Tap-to-Aim converts normalized preview coordinates to accurate signed yaw/pitch deltas")
    func tapToAimProjectionSignsAndMagnitudes() {
        let fov = GimbalFieldOfView.fromFocalLengthEquivalentMm(20.0, zoomFactor: 1.0)
        let limits = GimbalAimLimits.pocket4Pro

        // Exact center tap -> zero motion.
        let center = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.5,
            normalizedTapY: 0.5,
            fov: fov,
            currentYawDeg: 10.0,
            currentPitchDeg: 5.0,
            limits: limits
        )
        #expect(center != nil)
        #expect(center?.deltaYawDeg == 0.0)
        #expect(center?.deltaPitchDeg == 0.0)
        #expect(center?.targetYawDeg == 10.0)
        #expect(center?.targetPitchDeg == 5.0)
        #expect(center?.wasClamped == false)

        // Tap right & above center -> positive yaw (pan right) and positive pitch (tilt up).
        let topRight = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.75,
            normalizedTapY: 0.25,
            fov: fov,
            currentYawDeg: 0.0,
            currentPitchDeg: 0.0,
            limits: limits
        )
        #expect(topRight != nil)
        #expect((topRight?.deltaYawDeg ?? 0) > 20.0)
        #expect((topRight?.deltaPitchDeg ?? 0) > 10.0)

        // Tap left & below center -> negative yaw (pan left) and negative pitch (tilt down).
        let bottomLeft = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.25,
            normalizedTapY: 0.75,
            fov: fov,
            currentYawDeg: 0.0,
            currentPitchDeg: 0.0,
            limits: limits
        )
        #expect(bottomLeft != nil)
        #expect((bottomLeft?.deltaYawDeg ?? 0) < -20.0)
        #expect((bottomLeft?.deltaPitchDeg ?? 0) < -10.0)

        // Telephoto 6x produces much smaller angular step than 1x for same tap offset.
        let teleFOV = GimbalFieldOfView.fromFocalLengthEquivalentMm(20.0, zoomFactor: 6.0)
        let teleTopRight = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.75,
            normalizedTapY: 0.25,
            fov: teleFOV,
            currentYawDeg: 0.0,
            currentPitchDeg: 0.0,
            limits: limits
        )
        #expect(teleTopRight != nil)
        #expect(abs(teleTopRight!.deltaYawDeg) < abs(topRight!.deltaYawDeg) * 0.3)
    }

    @Test("GimbalAimMath strictly clamps to body pan/tilt limits and <180° cross-stop arc")
    func tapToAimClampsToMechanicalLimits() {
        let wideFOV = GimbalFieldOfView.fromFocalLengthEquivalentMm(20.0, zoomFactor: 1.0)

        // Pocket 4 Pro lower pan limit (-62°) from left-edge tap and upper tilt limit (+70°) from top-center tap.
        let clampedPanP4P = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.0,
            normalizedTapY: 0.5,
            fov: wideFOV,
            currentYawDeg: -55.0,
            currentPitchDeg: 0.0,
            limits: .pocket4Pro
        )
        #expect(clampedPanP4P != nil)
        #expect(clampedPanP4P?.targetYawDeg == -62.0)
        #expect(clampedPanP4P?.wasClamped == true)

        let clampedTiltP4P = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.5,
            normalizedTapY: 0.0,
            fov: wideFOV,
            currentYawDeg: 0.0,
            currentPitchDeg: 65.0,
            limits: .pocket4Pro
        )
        #expect(clampedTiltP4P != nil)
        #expect(clampedTiltP4P?.targetYawDeg == 0.0)
        #expect(clampedTiltP4P?.targetPitchDeg == 70.0)
        #expect(clampedTiltP4P?.wasClamped == true)

        // Pocket 3 upper pan limit (+225°) from right-edge tap and tilt lower limit (-44°) from bottom-center tap.
        let clampedPanP3 = GimbalAimMath.targetAttitude(
            normalizedTapX: 1.0,
            normalizedTapY: 0.5,
            fov: wideFOV,
            currentYawDeg: 215.0,
            currentPitchDeg: 0.0,
            limits: .defaultPocket
        )
        #expect(clampedPanP3 != nil)
        #expect(clampedPanP3?.targetYawDeg == 225.0)
        #expect(clampedPanP3?.wasClamped == true)

        let clampedTiltP3 = GimbalAimMath.targetAttitude(
            normalizedTapX: 0.5,
            normalizedTapY: 1.0,
            fov: wideFOV,
            currentYawDeg: 0.0,
            currentPitchDeg: -40.0,
            limits: .defaultPocket
        )
        #expect(clampedTiltP3 != nil)
        #expect(clampedTiltP3?.targetYawDeg == 0.0)
        #expect(clampedTiltP3?.targetPitchDeg == -44.0)
        #expect(clampedTiltP3?.wasClamped == true)

        // Bounded solution enforces <180° single-move pan arc guard.
        let crossStop = GimbalAimMath.boundedSolution(
            currentYawDeg: -40.0,
            currentPitchDeg: 0.0,
            rawDeltaYawDeg: 240.0,
            rawDeltaPitchDeg: 0.0,
            limits: .defaultPocket
        )
        #expect(crossStop != nil)
        #expect(abs(crossStop!.targetYawDeg - (-40.0)) < 180.0)
        #expect(crossStop?.wasClamped == true)

        // Non-finite inputs fail safely with nil.
        let nanSolution = GimbalAimMath.targetAttitude(
            normalizedTapX: .nan,
            normalizedTapY: 0.5,
            fov: wideFOV,
            currentYawDeg: 0,
            currentPitchDeg: 0,
            limits: .pocket4Pro
        )
        #expect(nanSolution == nil)
    }

    // MARK: - Vision Cluster & Bright-Stage Saliency Math

    @Test("Human cluster framing weights foreground performers and preserves headroom")
    func visionClusterCentroidAndHeadroom() {
        let foreground = NormalizedVisionRect(minX: 0.55, minY: 0.20, width: 0.24, height: 0.50, confidence: 0.92)
        let smallBackground = NormalizedVisionRect(minX: 0.10, minY: 0.40, width: 0.04, height: 0.10, confidence: 0.50)
        let lowConfidenceNoise = NormalizedVisionRect(minX: 0.05, minY: 0.05, width: 0.30, height: 0.40, confidence: 0.20)

        let target = AppleVisionGimbalDetector.clusterTarget(from: [foreground, smallBackground, lowConfidenceNoise])
        #expect(target != nil)
        #expect(target?.source == .humanCluster(count: 2))
        // Foreground performer center X is 0.67; weighted centroid should stay near foreground.
        #expect((target?.normalizedX ?? 0) > 0.60)
        // Upper torso/headroom framing in UI top-down Y should sit above box center (0.55 -> < 0.50).
        #expect((target?.normalizedY ?? 1) < 0.50)
    }

    #if canImport(CoreGraphics)
    @Test("Bright-stage luminance fallback locates lit stage region and ignores dark flat frames")
    func brightStageLuminanceFallback() {
        let litImage = makeSyntheticStageImage(width: 160, height: 90, brightRect: CGRect(x: 100, y: 20, width: 40, height: 30))
        let detected = AppleVisionGimbalDetector.detectBrightStageLuminance(in: litImage)
        #expect(detected != nil)
        #expect(detected?.source == .brightStageLuminance)
        // Bright stage rectangle sits in right half (x ~ 0.75) and upper half (y ~ 0.38).
        #expect((detected?.normalizedX ?? 0) > 0.65 && (detected?.normalizedX ?? 0) < 0.85)
        #expect((detected?.normalizedY ?? 0) > 0.25 && (detected?.normalizedY ?? 0) < 0.55)

        // Uniformly dark auditorium frame returns nil (never moves gimbal randomly).
        let darkImage = makeSyntheticStageImage(width: 160, height: 90, brightRect: nil)
        let darkDetected = AppleVisionGimbalDetector.detectBrightStageLuminance(in: darkImage)
        #expect(darkDetected == nil)
    }
    #endif

    // MARK: - GimbalAutoAimService Safety, Eligibility & Undo

    @MainActor
    @Test("Tap-to-Aim moves stopped gimbal, records undo, and 1-tap Undo Aim restores attitude")
    func tapToAimAndUndoFlow() async {
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket A", yawDeg: 10.0, pitchDeg: -4.0)
        let service = GimbalAutoAimService(
            endpointsProvider: { [pocket] },
            allowWhileRecordingProvider: { false }
        )

        #expect(!service.hasUndoSnapshot())

        let result = await service.tapToAim(cameraID: pocket.cameraID, normalizedX: 0.75, normalizedY: 0.30)
        #expect(result.isSuccess)
        #expect(pocket.recordedMoves.count == 1)
        #expect(pocket.recordedMoves[0].yawDeg > 10.0)
        #expect(pocket.recordedMoves[0].pitchDeg > -4.0)
        #expect(service.hasUndoSnapshot(for: pocket.cameraID))

        let undo = await service.undoLastAim(for: pocket.cameraID)
        #expect(undo.aimedCount == 1)
        #expect(pocket.recordedMoves.count == 2)
        #expect(pocket.recordedMoves[1].yawDeg == 10.0)
        #expect(pocket.recordedMoves[1].pitchDeg == -4.0)
        #expect(!service.hasUndoSnapshot(for: pocket.cameraID))
    }

    @MainActor
    @Test("Auto-aim strictly refuses recording and unknown cameras by default, unlocks only when opted in")
    func recordingSafetyHardInvariant() async {
        @MainActor final class BoolFlag { var value = false }
        let rolling = MockGimbalAimEndpoint.pocket4Pro(nickname: "Rolling Pocket", recording: .recording(elapsedSeconds: 42))
        let unknown = MockGimbalAimEndpoint.pocket4Pro(nickname: "Unknown Pocket", recording: .unknown)
        let allowRecording = BoolFlag()

        let service = GimbalAutoAimService(
            endpointsProvider: { [rolling, unknown] },
            allowWhileRecordingProvider: { allowRecording.value }
        )

        let blockedRec = await service.tapToAim(cameraID: rolling.cameraID, normalizedX: 0.8, normalizedY: 0.5)
        #expect(!blockedRec.isSuccess)
        if case .blockedWhileRecording = blockedRec.outcome {
            #expect(true)
        } else {
            Issue.record("Expected blockedWhileRecording, got \(blockedRec.outcome)")
        }
        #expect(rolling.recordedMoves.isEmpty)

        let blockedUnknown = await service.tapToAim(cameraID: unknown.cameraID, normalizedX: 0.8, normalizedY: 0.5)
        #expect(!blockedUnknown.isSuccess)
        if case .blockedRecordingStateUnknown = blockedUnknown.outcome {
            #expect(true)
        } else {
            Issue.record("Expected blockedRecordingStateUnknown, got \(blockedUnknown.outcome)")
        }
        #expect(unknown.recordedMoves.isEmpty)

        // Explicitly unlocking in Preferences permits aiming without stopping recording.
        allowRecording.value = true
        let unlocked = await service.tapToAim(cameraID: rolling.cameraID, normalizedX: 0.7, normalizedY: 0.5)
        #expect(unlocked.isSuccess)
        #expect(rolling.recordedMoves.count == 1)
        #expect(rolling.recordingState.isConfirmedRecording)
    }

    @MainActor
    @Test("Fixed cameras (Action 6, Osmo Nano, iPhone) are strictly gated out via CameraFeatureProfile")
    func fixedCamerasExcludedFromAutoAim() async {
        let action6 = MockGimbalAimEndpoint.action6(nickname: "Action 6")
        let nano = MockGimbalAimEndpoint.osmoNano(nickname: "Osmo Nano")
        let iphone = MockGimbalAimEndpoint.iPhoneNode(nickname: "iPhone Node")
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket 4 Pro", yawDeg: 0, pitchDeg: 0)

        let stubDetector = StubVisionDetector(
            detection: GimbalVisionTargetDetection(
                normalizedX: 0.68,
                normalizedY: 0.35,
                source: .humanCluster(count: 2),
                confidence: 0.9
            )
        )
        let service = GimbalAutoAimService(
            endpointsProvider: { [action6, nano, iphone, pocket] },
            allowWhileRecordingProvider: { false },
            visionDetector: stubDetector
        )

        // Direct tap on fixed camera must be refused.
        let actionTap = await service.tapToAim(cameraID: action6.cameraID, normalizedX: 0.7, normalizedY: 0.5)
        #expect(!actionTap.isSuccess)
        if case .blockedUnsupported = actionTap.outcome {
            #expect(true)
        } else {
            Issue.record("Expected blockedUnsupported for Action 6, got \(actionTap.outcome)")
        }
        #expect(action6.recordedMoves.isEmpty)

        // Aim All Gimbals targets ONLY Pocket 4 Pro and never touches Action 6, Nano, or iPhone.
        let batch = await service.aimAllWithVision()
        #expect(batch.results.count == 1)
        #expect(batch.aimedCount == 1)
        #expect(batch.results[0].cameraID == pocket.cameraID)
        #expect(pocket.recordedMoves.count == 1)
        #expect(action6.recordedMoves.isEmpty)
        #expect(nano.recordedMoves.isEmpty)
        #expect(iphone.recordedMoves.isEmpty)
    }

    @MainActor
    @Test("Aim All Gimbals slews multiple idle gimbals concurrently, skips rolling gimbals, and supports batch Undo")
    func aimAllWithVisionBatchAndUndo() async {
        let p4p = MockGimbalAimEndpoint.pocket4Pro(nickname: "Center Pocket", yawDeg: -5.0, pitchDeg: 2.0)
        let p3 = MockGimbalAimEndpoint.pocket3(nickname: "Stage Left Pocket", yawDeg: 15.0, pitchDeg: -3.0)
        let rollingP4 = MockGimbalAimEndpoint.pocket4Pro(nickname: "Rolling Cam", recording: .recording(elapsedSeconds: 12))

        let stubDetector = StubVisionDetector(
            detection: GimbalVisionTargetDetection(
                normalizedX: 0.72,
                normalizedY: 0.32,
                source: .humanCluster(count: 3),
                confidence: 0.88
            )
        )
        let service = GimbalAutoAimService(
            endpointsProvider: { [p4p, p3, rollingP4] },
            allowWhileRecordingProvider: { false },
            visionDetector: stubDetector
        )

        let batch = await service.aimAllWithVision()
        #expect(batch.results.count == 3)
        #expect(batch.aimedCount == 2)
        #expect(batch.blockedRecordingCount == 1)
        #expect(p4p.recordedMoves.count == 1)
        #expect(p3.recordedMoves.count == 1)
        #expect(rollingP4.recordedMoves.isEmpty)

        // Batch Undo restores BOTH moved gimbals in one tap.
        let undo = await service.undoLastAim()
        #expect(undo.aimedCount == 2)
        #expect(p4p.recordedMoves.last?.yawDeg == -5.0)
        #expect(p4p.recordedMoves.last?.pitchDeg == 2.0)
        #expect(p3.recordedMoves.last?.yawDeg == 15.0)
        #expect(p3.recordedMoves.last?.pitchDeg == -3.0)
        #expect(!service.hasUndoSnapshot())
    }

    @MainActor
    @Test("Vision Auto-Aim aborts before moving if camera starts recording during async Vision detection")
    func visionReChecksRecordingSafetyAfterAsyncDetection() async {
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket A", yawDeg: 0, pitchDeg: 0)
        let detector = CallbackVisionDetector {
            await MainActor.run {
                pocket.recordingState = .recording(elapsedSeconds: 1)
            }
            return GimbalVisionTargetDetection(
                normalizedX: 0.75,
                normalizedY: 0.40,
                source: .humanCluster(count: 1),
                confidence: 0.95
            )
        }
        let service = GimbalAutoAimService(
            endpointsProvider: { [pocket] },
            allowWhileRecordingProvider: { false },
            visionDetector: detector
        )

        let result = await service.aimCameraWithVision(cameraID: pocket.cameraID)
        #expect(!result.isSuccess)
        if case .blockedWhileRecording = result.outcome {
            #expect(true)
        } else {
            Issue.record("Expected blockedWhileRecording after mid-Vision recording start, got \(result.outcome)")
        }
        #expect(pocket.recordedMoves.isEmpty)
    }

    @Test("Tilted-pitch 3D ray projection solves coupled yaw and pitch accurately at 45° pitch")
    func tiltedPitch3DRayProjection() {
        let fov = GimbalFieldOfView.fromFocalLengthEquivalentMm(20.0, zoomFactor: 1.0)
        // At 45° pitch and 1x (tan(hfov/2) = 0.9), right-edge midpoint (u=1.0, v=0.5) projects to
        // world ray (0.9, sin 45°, cos 45°) -> yaw ≈ +51.84°, pitch ≈ +31.71°.
        let tilted = GimbalAimMath.targetAttitude(
            normalizedTapX: 1.0,
            normalizedTapY: 0.5,
            fov: fov,
            currentYawDeg: 0.0,
            currentPitchDeg: 45.0,
            limits: .pocket4Pro
        )
        #expect(tilted != nil)
        #expect(abs((tilted?.targetYawDeg ?? 0) - 51.8) < 0.3)
        #expect(abs((tilted?.targetPitchDeg ?? 0) - 31.7) < 0.3)
    }

    @MainActor
    @Test("Stale async Vision request is rejected when a newer tap-to-aim runs mid-analysis")
    func staleVisionRequestRejectedOnSupersededEpoch() async {
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket A", yawDeg: 0, pitchDeg: 0)
        @MainActor final class ServiceBox { var service: GimbalAutoAimService? }
        let serviceBox = ServiceBox()

        let detector = CallbackVisionDetector {
            await MainActor.run {
                // Simulate operator tapping a different point while Vision is still analyzing.
                let service = serviceBox.service
                Task { @MainActor in
                    _ = await service?.tapToAim(cameraID: pocket.cameraID, normalizedX: 0.2, normalizedY: 0.5)
                }
            }
            try? await Task.sleep(for: .milliseconds(30))
            return GimbalVisionTargetDetection(
                normalizedX: 0.9,
                normalizedY: 0.5,
                source: .humanCluster(count: 1),
                confidence: 0.95
            )
        }
        let service = GimbalAutoAimService(
            endpointsProvider: { [pocket] },
            allowWhileRecordingProvider: { false },
            visionDetector: detector
        )
        serviceBox.service = service

        let visionResult = await service.aimCameraWithVision(cameraID: pocket.cameraID)
        #expect(!visionResult.isSuccess)
        // Only the operator's newer tap-to-aim move should have been sent (panned left, yaw < 0).
        #expect(pocket.recordedMoves.count == 1)
        #expect(pocket.recordedMoves[0].yawDeg < 0.0)
    }

    @MainActor
    @Test("Variable-zoom gimbal blocks Tap-to-Aim until fresh zoom telemetry arrives")
    func variableZoomBlocksUntilZoomTelemetryReported() async {
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket A", yawDeg: 0, pitchDeg: 0)
        pocket.activeZoomFactor = nil
        let service = GimbalAutoAimService(endpointsProvider: { [pocket] })

        let res = await service.tapToAim(cameraID: pocket.cameraID, normalizedX: 0.8, normalizedY: 0.5)
        #expect(!res.isSuccess)
        #expect(pocket.recordedMoves.isEmpty)
    }

    @MainActor
    @Test("Undo Aim splits >=180° cone-drag pan restores into two safe intermediate moves")
    func undoAimSplitsLongPanRestoreIntoSafeHops() async {
        let pocket = MockGimbalAimEndpoint.pocket4Pro(nickname: "Pocket A", yawDeg: 0.0, pitchDeg: 0.0)
        let service = GimbalAutoAimService(
            endpointsProvider: { [pocket] },
            sleep: { _ in }
        )

        // Simulate a 2-step cone drag spanning 200° (0° -> 100° -> 200°), recording initial 0° pose.
        let initial = pocket.currentGimbalFramingSnapshot!
        _ = await service.aimCameras(
            targets: [pocket.cameraID: (100.0, 0.0, 0.2)],
            title: "Slew Pocket A",
            recordUndo: true,
            overrideUndoFramings: [pocket.cameraID: initial]
        )
        _ = await service.aimCameras(
            targets: [pocket.cameraID: (200.0, 0.0, 0.2)],
            title: "Slew Pocket A",
            recordUndo: false
        )
        #expect(pocket.currentGimbalFramingSnapshot?.yawDeg == 200.0)

        let undo = await service.undoLastAim(for: pocket.cameraID)
        #expect(undo.aimedCount == 1)
        // Two hops: 200° -> 100° -> 0° (each strictly < 180°!).
        #expect(pocket.recordedMoves.count == 4)
        #expect(pocket.recordedMoves[2].yawDeg == 100.0)
        #expect(pocket.recordedMoves[3].yawDeg == 0.0)
    }
}

// MARK: - Test Doubles & Synthetic Image Helpers

#if canImport(CoreGraphics)
private func makeSyntheticStageImage(width: Int, height: Int, brightRect: CGRect?) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bytesPerRow = width * 4
    var data = [UInt8](repeating: 12, count: height * bytesPerRow)
    for i in stride(from: 3, to: data.count, by: 4) {
        data[i] = 255
    }
    if let rect = brightRect {
        let minX = max(0, Int(rect.minX))
        let maxX = min(width, Int(rect.maxX))
        let minY = max(0, Int(rect.minY))
        let maxY = min(height, Int(rect.maxY))
        for y in minY..<maxY {
            for x in minX..<maxX {
                let offset = y * bytesPerRow + x * 4
                data[offset] = 240
                data[offset + 1] = 230
                data[offset + 2] = 210
                data[offset + 3] = 255
            }
        }
    }
    let provider = CGDataProvider(data: Data(data) as CFData)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )!
}
#endif

private struct StubVisionDetector: GimbalVisionDetecting {
    let detection: GimbalVisionTargetDetection?
    #if canImport(CoreGraphics)
    func detectTarget(in image: CGImage) async -> GimbalVisionTargetDetection? {
        detection
    }
    #endif
}

private struct CallbackVisionDetector: GimbalVisionDetecting {
    let handler: @Sendable () async -> GimbalVisionTargetDetection?
    #if canImport(CoreGraphics)
    func detectTarget(in image: CGImage) async -> GimbalVisionTargetDetection? {
        await handler()
    }
    #endif
}

@MainActor
private final class MockGimbalAimEndpoint: GimbalAimCameraEndpoint {
    struct MoveRecord: Equatable {
        let yawDeg: Double
        let pitchDeg: Double
        let durationSeconds: TimeInterval
    }

    let cameraID: UUID
    let cameraNickname: String
    var linkStatus: CameraLinkStatus
    var connectionGeneration: UInt64 = 1
    var recordingState: RecordingState
    let featureProfile: CameraFeatureProfile
    var activeZoomFactor: Double?
    var currentGimbalFramingSnapshot: ShotRecallGimbalFraming?
    let gimbalAimLimits: GimbalAimLimits
    var recordedMoves: [MoveRecord] = []

    init(
        cameraID: UUID = UUID(),
        cameraNickname: String,
        linkStatus: CameraLinkStatus = .connected(host: "192.168.8.201"),
        connectionGeneration: UInt64 = 1,
        recordingState: RecordingState = .stopped,
        featureProfile: CameraFeatureProfile,
        activeZoomFactor: Double? = 1.0,
        yawDeg: Double = 0.0,
        pitchDeg: Double = 0.0,
        gimbalAimLimits: GimbalAimLimits = .pocket4Pro
    ) {
        self.cameraID = cameraID
        self.cameraNickname = cameraNickname
        self.linkStatus = linkStatus
        self.connectionGeneration = connectionGeneration
        self.recordingState = recordingState
        self.featureProfile = featureProfile
        self.activeZoomFactor = activeZoomFactor
        self.currentGimbalFramingSnapshot = ShotRecallGimbalFraming(yawDeg: yawDeg, pitchDeg: pitchDeg)
        self.gimbalAimLimits = gimbalAimLimits
    }

    func moveGimbalToDisplayTarget(
        yawDeg: Double,
        pitchDeg: Double,
        durationSeconds: TimeInterval
    ) async -> DJICameraControlOutcome {
        recordedMoves.append(MoveRecord(yawDeg: yawDeg, pitchDeg: pitchDeg, durationSeconds: durationSeconds))
        currentGimbalFramingSnapshot = ShotRecallGimbalFraming(yawDeg: yawDeg, pitchDeg: pitchDeg)
        return .sentNoAck
    }

    #if canImport(CoreGraphics)
    func capturePreviewCGImageForVision() async -> CGImage? {
        makeSyntheticStageImage(width: 128, height: 72, brightRect: CGRect(x: 60, y: 20, width: 32, height: 24))
    }
    #endif

    static func pocket4Pro(
        nickname: String,
        yawDeg: Double = 0,
        pitchDeg: Double = 0,
        recording: RecordingState = .stopped
    ) -> MockGimbalAimEndpoint {
        let cam = KitCamera(nickname: nickname, family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022)
        let model = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .dji(model: model, modelId: 0x0022))
        return MockGimbalAimEndpoint(
            cameraID: cam.id,
            cameraNickname: nickname,
            recordingState: recording,
            featureProfile: profile,
            yawDeg: yawDeg,
            pitchDeg: pitchDeg,
            gimbalAimLimits: .pocket4Pro
        )
    }

    static func pocket3(
        nickname: String,
        yawDeg: Double = 0,
        pitchDeg: Double = 0,
        recording: RecordingState = .stopped
    ) -> MockGimbalAimEndpoint {
        let cam = KitCamera(nickname: nickname, family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020)
        let model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .dji(model: model, modelId: 0x0020))
        return MockGimbalAimEndpoint(
            cameraID: cam.id,
            cameraNickname: nickname,
            recordingState: recording,
            featureProfile: profile,
            yawDeg: yawDeg,
            pitchDeg: pitchDeg,
            gimbalAimLimits: .defaultPocket
        )
    }

    static func action6(nickname: String) -> MockGimbalAimEndpoint {
        let cam = KitCamera(nickname: nickname, family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018)
        let model = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .dji(model: model, modelId: 0x0018))
        return MockGimbalAimEndpoint(cameraID: cam.id, cameraNickname: nickname, featureProfile: profile)
    }

    static func osmoNano(nickname: String) -> MockGimbalAimEndpoint {
        let cam = KitCamera(nickname: nickname, family: .djiStation, modelName: "Osmo Nano", modelId: 0x0019)
        let model = CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .dji(model: model, modelId: 0x0019))
        return MockGimbalAimEndpoint(cameraID: cam.id, cameraNickname: nickname, featureProfile: profile)
    }

    static func iPhoneNode(nickname: String) -> MockGimbalAimEndpoint {
        let cam = KitCamera(nickname: nickname, family: .iPhoneCamera, modelName: "iPhone 18 Pro Max")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .phoneNode(platform: .ios))
        return MockGimbalAimEndpoint(cameraID: cam.id, cameraNickname: nickname, featureProfile: profile)
    }
}
