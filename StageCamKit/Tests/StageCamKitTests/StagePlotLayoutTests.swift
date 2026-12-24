import Foundation
import OpenCineDJI
import Testing
@testable import StageCamKit

@Suite("Stage Plot Layout & Live FOV Cone Geometry")
struct StagePlotLayoutTests {
    // MARK: - Persistence & Backwards Compatibility

    @Test("Legacy show-kit.json lacking stagePlot and allowAutoAimWhileRecording decodes safely")
    func backwardsCompatibleShowKitDecoding() throws {
        let legacyJSON = """
        {
          "showNetworkSSID": "SHOW",
          "cameras": [],
          "preferences": {
            "lowBatteryWarningPercent": 25,
            "lowBatteryCriticalPercent": 15,
            "keepScreenAwake": true
          }
        }
        """
        let decoded = try JSONDecoder().decode(ShowKit.self, from: Data(legacyJSON.utf8))
        #expect(decoded.showNetworkSSID == "SHOW")
        #expect(decoded.preferences.allowAutoAimWhileRecording == false)
        #expect(decoded.stagePlot.stageBounds == StagePlotRect.defaultStage)
        #expect(decoded.stagePlot.markers.count == StagePlotMarker.defaultMarkers.count)
        let hasLeadVocal = decoded.stagePlot.markers.contains { $0.name == "Lead Vocal" }
        #expect(hasLeadVocal)
        #expect(decoded.stagePlot.cameraPlacements.isEmpty)
    }

    @Test("StagePlotLayout encodes and decodes venue bounds, markers, and camera placements losslessly")
    func stagePlotRoundTripPersistence() throws {
        let camA = UUID()
        let camB = UUID()
        let customMarker = StagePlotMarker(name: "Horns", x: 0.78, y: 0.22, heightMeters: 1.75, symbolName: "music.note")
        var layout = StagePlotLayout(
            venueName: "Symphony Hall",
            venueWidthMeters: 24.0,
            venueDepthMeters: 18.0,
            stageBounds: StagePlotRect(x: 0.12, y: 0.06, width: 0.76, height: 0.30),
            markers: StagePlotMarker.defaultMarkers + [customMarker],
            cameraPlacements: [
                StagePlotCameraPlacement(cameraID: camA, x: 0.25, y: 0.78, baseHeadingDegrees: 18.0, coneRangeNormalized: 0.70, mountHeightMeters: 1.8),
                StagePlotCameraPlacement(cameraID: camB, x: 0.75, y: 0.78, baseHeadingDegrees: -22.0, coneRangeNormalized: 0.65, mountHeightMeters: 2.1),
            ],
            referenceAnchorPoint: StagePlotPoint(x: 0.50, y: 0.23)
        )
        layout.upsertMarker(StagePlotMarker(id: customMarker.id, name: "Brass Section", x: 0.80, y: 0.20, heightMeters: 1.75))

        let kit = ShowKit(showNetworkSSID: "VENUE-5G", stagePlot: layout)
        let data = try JSONEncoder().encode(kit)
        let decoded = try JSONDecoder().decode(ShowKit.self, from: data)

        #expect(decoded.stagePlot.venueName == "Symphony Hall")
        #expect(decoded.stagePlot.venueWidthMeters == 24.0)
        #expect(decoded.stagePlot.venueDepthMeters == 18.0)
        #expect(decoded.stagePlot.cameraPlacements.count == 2)
        #expect(decoded.stagePlot.placement(for: camA)?.baseHeadingDegrees == 18.0)
        #expect(decoded.stagePlot.placement(for: camB)?.mountHeightMeters == 2.1)
        let hasRenamedBrass = decoded.stagePlot.markers.contains { $0.id == customMarker.id && $0.name == "Brass Section" }
        #expect(hasRenamedBrass)
    }

    // MARK: - Live FOV Cone Narrowing & Gimbal Yaw Rotation

    @Test("Live FOV cone narrows across wide/tele/digital zoom and rotates live with gimbal yaw")
    func fovConeZoomNarrowingAndYawRotation() {
        let cam = KitCamera(nickname: "Pocket 4 Pro", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022)
        let p4pModel = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let profile = CameraFeatureProfile.resolve(camera: cam, driver: .dji(model: p4pModel, modelId: 0x0022))
        let placement = StagePlotCameraPlacement(cameraID: cam.id, x: 0.50, y: 0.80, baseHeadingDegrees: 0.0)

        let cone1x = StagePlotFOVGeometry.cone(placement: placement, profile: profile, zoomFactor: 1.0, liveGimbalYawDegrees: 0.0)
        let cone3x = StagePlotFOVGeometry.cone(placement: placement, profile: profile, zoomFactor: 3.0, liveGimbalYawDegrees: 0.0)
        let cone12x = StagePlotFOVGeometry.cone(placement: placement, profile: profile, zoomFactor: 12.0, liveGimbalYawDegrees: 0.0)

        #expect(cone1x.horizontalFOVDegrees > cone3x.horizontalFOVDegrees)
        #expect(cone3x.horizontalFOVDegrees > cone12x.horizontalFOVDegrees)
        #expect(abs(cone1x.worldHeadingDegrees - 0.0) < 0.01)

        // Rotating gimbal yaw by +35° rotates worldHeading clockwise by +35° (toward house right).
        let pannedRight = StagePlotFOVGeometry.cone(placement: placement, profile: profile, zoomFactor: 3.0, liveGimbalYawDegrees: 35.0)
        #expect(abs(pannedRight.worldHeadingDegrees - 35.0) < 0.01)
        #expect(pannedRight.centerHandlePoint.x > placement.x)
        #expect(pannedRight.centerHandlePoint.y < placement.y)

        // Base heading +20° combined with gimbal yaw -30° yields -10° world heading.
        let angledPlacement = StagePlotCameraPlacement(cameraID: cam.id, x: 0.25, y: 0.80, baseHeadingDegrees: 20.0)
        let combined = StagePlotFOVGeometry.cone(placement: angledPlacement, profile: profile, zoomFactor: 1.0, liveGimbalYawDegrees: -30.0)
        #expect(abs(combined.worldHeadingDegrees - (-10.0)) < 0.01)
    }

    @Test("Fixed cameras render accurate wide/phone FOV cones and ignore gimbal yaw")
    func fixedCameraFOVConesIgnoreGimbalYaw() {
        let actionCam = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018)
        let action6Model = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let actionProfile = CameraFeatureProfile.resolve(camera: actionCam, driver: .dji(model: action6Model, modelId: 0x0018))
        let actionPlacement = StagePlotCameraPlacement(cameraID: actionCam.id, x: 0.50, y: 0.85, baseHeadingDegrees: 10.0)
        let actionCone = StagePlotFOVGeometry.cone(
            placement: actionPlacement,
            profile: actionProfile,
            zoomFactor: 1.0,
            liveGimbalYawDegrees: 45.0
        )
        #expect(actionCone.horizontalFOVDegrees > 100.0)
        #expect(abs(actionCone.worldHeadingDegrees - 10.0) < 0.01)

        let phoneCam = KitCamera(nickname: "iPhone Node", family: .iPhoneCamera, modelName: "iPhone 18 Pro Max")
        let phoneProfile = CameraFeatureProfile.resolve(camera: phoneCam, driver: .phoneNode(platform: .ios))
        let phonePlacement = StagePlotCameraPlacement(cameraID: phoneCam.id, x: 0.70, y: 0.80, baseHeadingDegrees: -15.0)
        let phoneCone = StagePlotFOVGeometry.cone(
            placement: phonePlacement,
            profile: phoneProfile,
            zoomFactor: 1.0,
            liveGimbalYawDegrees: 25.0,
            phoneVideoFieldOfViewDeg: 64.0
        )
        #expect(abs(phoneCone.horizontalFOVDegrees - 64.0) < 0.01)
        #expect(abs(phoneCone.worldHeadingDegrees - (-15.0)) < 0.01)
    }

    // MARK: - Bearing, Reference Anchor Alignment & Coverage Analysis

    @Test("Bearing calculation solves cardinal angles, unwrapped rear pan reach, and elevation pitch")
    func bearingCalculationAndElevationPitch() {
        let camID = UUID()
        let placement = StagePlotCameraPlacement(
            cameraID: camID,
            x: 0.50,
            y: 0.80,
            baseHeadingDegrees: 0.0,
            mountHeightMeters: 1.5
        )

        // Straight upstage -> 0°
        let straight = StagePlotFOVGeometry.bearingToTarget(
            from: placement,
            to: StagePlotPoint(x: 0.50, y: 0.20),
            limits: .pocket4Pro
        )
        #expect(abs(straight.targetYawDegrees - 0.0) < 0.1)
        #expect(straight.isWithinGimbalReach)

        // Directly right -> +90°
        let right = StagePlotFOVGeometry.bearingToTarget(
            from: placement,
            to: StagePlotPoint(x: 0.90, y: 0.80),
            limits: .pocket4Pro
        )
        #expect(abs(right.targetYawDegrees - 90.0) < 0.1)
        #expect(right.isWithinGimbalReach)

        // Rear-left target (-0.9m, +2.1m) in 18m × 14m venue: bearing ≈ -156.8° == +203.2°,
        // which resolves cleanly inside Pocket 4 Pro's +218° unwrapped pan reach!
        let rearLeft = StagePlotFOVGeometry.bearingToTarget(
            from: placement,
            to: StagePlotPoint(x: 0.45, y: 0.95),
            limits: .pocket4Pro
        )
        #expect(rearLeft.targetYawDegrees > 180.0 && rearLeft.targetYawDegrees <= 218.0)
        #expect(rearLeft.isWithinGimbalReach)

        // Elevation pitch when target is higher than mount height -> positive tilt up.
        let elevated = StagePlotFOVGeometry.bearingToTarget(
            from: placement,
            to: StagePlotPoint(x: 0.50, y: 0.40),
            targetHeightMeters: 3.5,
            venueWidthMeters: 16.0,
            venueDepthMeters: 10.0,
            currentPitchDeg: 0.0,
            limits: .pocket4Pro
        )
        // deltaY = 0.40 * 10m = 4m horizontal, deltaH = +2m -> atan2(2, 4) ≈ +26.6°
        #expect(abs(elevated.targetPitchDegrees - 26.6) < 0.2)
    }

    @Test("1-point reference anchor alignment calibrates baseHeadingDegrees from live gimbal yaw")
    func referenceAnchorAlignment() {
        let camID = UUID()
        var layout = StagePlotLayout(
            cameraPlacements: [
                StagePlotCameraPlacement(cameraID: camID, x: 0.50, y: 0.80, baseHeadingDegrees: 0.0),
            ]
        )
        // Camera is aimed at Center Stage (0.50, 0.23 -> world bearing 0°) while live gimbal yaw reads +15°.
        // Therefore tripod baseHeading must be -15°.
        layout.alignCameraHeading(
            cameraID: camID,
            liveGimbalYawDeg: 15.0,
            toAnchorPoint: StagePlotPoint(x: 0.50, y: 0.23)
        )
        let updated = layout.placement(for: camID)
        #expect(updated != nil)
        #expect(abs((updated?.baseHeadingDegrees ?? 999) - (-15.0)) < 0.1)
        #expect(layout.referenceAnchorPoint == StagePlotPoint(x: 0.50, y: 0.23))
    }

    @Test("Stage coverage summary accurately measures covered, overlap, blind spots, and VoiceOver text")
    func stageCoverageOverlapAndVoiceOverSummary() {
        let camA = KitCamera(nickname: "Cam A", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022)
        let camB = KitCamera(nickname: "Cam B", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020)
        let p4pModel = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let p3Model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let profileA = CameraFeatureProfile.resolve(camera: camA, driver: .dji(model: p4pModel, modelId: 0x0022))
        let profileB = CameraFeatureProfile.resolve(camera: camB, driver: .dji(model: p3Model, modelId: 0x0020))

        let layout = StagePlotLayout()

        // 0 cones -> 0% covered, 100% blind.
        let empty = StagePlotFOVGeometry.coverageSummary(layout: layout, cones: [])
        #expect(empty.coveredPercent == 0)
        #expect(empty.overlapPercent == 0)
        #expect(empty.blindSpotPercent == 100)

        // 2 wide cameras placed at FOH left and right aimed at Center Stage -> strong coverage + overlap.
        let placeA = StagePlotCameraPlacement(cameraID: camA.id, x: 0.30, y: 0.78, baseHeadingDegrees: 18.0, coneRangeNormalized: 0.85)
        let placeB = StagePlotCameraPlacement(cameraID: camB.id, x: 0.70, y: 0.78, baseHeadingDegrees: -18.0, coneRangeNormalized: 0.85)
        let coneA = StagePlotFOVGeometry.cone(placement: placeA, profile: profileA, zoomFactor: 1.0)
        let coneB = StagePlotFOVGeometry.cone(placement: placeB, profile: profileB, zoomFactor: 1.0)

        let summary = StagePlotFOVGeometry.coverageSummary(layout: layout, cones: [coneA, coneB])
        #expect(summary.coveredPercent >= 85)
        #expect(summary.overlapPercent >= 60)
        #expect(summary.blindSpotPercent <= 15)
        let centerStageID = StagePlotMarker.defaultMarkers[0].id
        #expect(summary.markerCoverageCounts[centerStageID] == 2)
        #expect(summary.spokenSummary.contains("Stage coverage"))
        #expect(summary.spokenSummary.contains("Center Stage covered by 2 cameras"))
    }

    @Test("Out-of-bounds stage plot coordinates and headings sanitize safely on decode")
    func stagePlotSanitizationOnCorruptCoordinates() throws {
        let rawJSON = """
        {
          "venueName": "Hall\\nLine2",
          "venueWidthMeters": -50,
          "venueDepthMeters": 9999,
          "stageBounds": { "x": 0.95, "y": 0.95, "width": 0.5, "height": 0.5 },
          "markers": [
            { "name": "   Soloist\\nFront   ", "x": 4.2, "y": -1.5, "symbolName": "" }
          ],
          "cameraPlacements": [
            { "cameraID": "11111111-1111-4111-8111-111111111111", "x": -0.5, "y": 2.0, "baseHeadingDegrees": 540, "coneRangeNormalized": 0.01 }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(StagePlotLayout.self, from: Data(rawJSON.utf8))
        #expect(decoded.venueWidthMeters == 3.0)
        #expect(decoded.venueDepthMeters == 200.0)
        #expect(decoded.stageBounds.maxX <= 1.0001)
        #expect(decoded.stageBounds.maxY <= 1.0001)
        #expect(decoded.markers[0].name == "Soloist Front")
        #expect(decoded.markers[0].x == 1.0)
        #expect(decoded.markers[0].y == 0.0)
        #expect(decoded.markers[0].symbolName == "star.fill")
        #expect(decoded.cameraPlacements[0].x == 0.0)
        #expect(decoded.cameraPlacements[0].y == 1.0)
        #expect(abs(decoded.cameraPlacements[0].baseHeadingDegrees - 180.0) < 0.01)
        #expect(decoded.cameraPlacements[0].coneRangeNormalized == 0.15)
    }

    @Test("Physical venue aspect ratio (18m × 14m) produces exact meter-space bearings")
    func physicalVenueMeterBearingMath() {
        let camID = UUID()
        let placement = StagePlotCameraPlacement(cameraID: camID, x: 0.50, y: 0.80, baseHeadingDegrees: 0.0)
        // Equal normalized delta (+0.20, -0.20) in an 18m × 14m venue is (3.6m right, 2.8m upstage)
        // -> atan2(3.6, 2.8) ≈ 52.13°, NOT 45°.
        let solution = StagePlotFOVGeometry.bearingToTarget(
            from: placement,
            to: StagePlotPoint(x: 0.70, y: 0.60),
            venueWidthMeters: 18.0,
            venueDepthMeters: 14.0,
            limits: .pocket4Pro
        )
        #expect(abs(solution.targetYawDegrees - 52.1) < 0.2)
    }
}
