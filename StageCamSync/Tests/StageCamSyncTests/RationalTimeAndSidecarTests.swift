import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("RationalTime and ShowTakeSidecar")
struct RationalTimeAndSidecarTests {
    @Test("RationalTime GCD reduction, arithmetic, and FCPXML formatting")
    func rationalTimeMathAndFormatting() {
        #expect(RationalTime.zero.fcpxmlString == "0s")
        #expect(RationalTime(numerator: 30, denominator: 30).fcpxmlString == "1s")
        #expect(RationalTime(numerator: 60, denominator: 30).fcpxmlString == "2s")
        #expect(RationalTime(numerator: 15, denominator: 30).fcpxmlString == "1/2s")
        #expect(RationalTime(frames: 1, frameDuration: LTCFrameRate.fps2997DropFrame.frameDuration).fcpxmlString == "1001/30000s")
        #expect(RationalTime(frames: 90, frameDuration: LTCFrameRate.fps30.frameDuration).fcpxmlString == "3s")

        let a = RationalTime(numerator: 1, denominator: 30)
        let b = RationalTime(numerator: 2, denominator: 30)
        #expect((a + b).fcpxmlString == "1/10s")
        #expect((b - a) == a)
        #expect(a < b)

        #expect(RationalTime.parseFCPXML("0s") == .zero)
        #expect(RationalTime.parseFCPXML("70200s") == RationalTime(numerator: 70_200, denominator: 1))
        #expect(RationalTime.parseFCPXML("1001/30000s") == RationalTime(numerator: 1_001, denominator: 30_000))
        #expect(RationalTime.parseFCPXML("-5/30s") == RationalTime(numerator: -1, denominator: 6))
        #expect(RationalTime.parseFCPXML("not-a-time") == nil)
        #expect(RationalTime.parseFCPXML("5/0s") == nil)
    }

    @Test("SMPTETimecode frameIndex bijection across 24, 25, 30, and 29.97 DF boundaries")
    func smpteTimecodeBijection() throws {
        for rate in LTCFrameRate.allCases {
            let samples = [0, 1, 29, 30, 1_798, 1_799, 1_800, 1_801, 17_981, 17_982, 17_983, 108_000, rate.framesPer24Hours - 1]
            for idx in samples {
                let tc = SMPTETimecode.fromFrameIndex(idx, frameRate: rate)
                try tc.validate(for: rate)
                #expect(tc.frameIndex(for: rate) == idx)
            }
        }

        // Verify exact 29.97 DF minute rollover (skip 00:01:00;00 and ;01, keep 00:10:00;00).
        let beforeMin1 = try SMPTETimecode(hours: 0, minutes: 0, seconds: 59, frames: 29, frameRate: .fps2997DropFrame)
        let atMin1 = try beforeMin1.nextFrame(frameRate: .fps2997DropFrame)
        #expect(atMin1.formatted == "00:01:00;02")
        #expect(atMin1.frameIndex(for: .fps2997DropFrame) == beforeMin1.frameIndex(for: .fps2997DropFrame) + 1)

        let beforeMin10 = try SMPTETimecode(hours: 0, minutes: 9, seconds: 59, frames: 29, frameRate: .fps2997DropFrame)
        let atMin10 = try beforeMin10.nextFrame(frameRate: .fps2997DropFrame)
        #expect(atMin10.formatted == "00:10:00;00")
        #expect(atMin10.frameIndex(for: .fps2997DropFrame) == beforeMin10.frameIndex(for: .fps2997DropFrame) + 1)

        // Forbidden DF timecode must fail validation.
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: 0, frameRate: .fps2997DropFrame)
        }
    }

    @Test("ShowTakeSidecar decodes fractional ISO-8601 dates and enforces GPS privacy invariant")
    func showTakeSidecarRoundTripAndPrivacy() throws {
        let camID = UUID()
        let json = """
        {
          "schemaVersion": 1,
          "id": "\(UUID().uuidString)",
          "showTitle": "Spring Piano & Strings Recital",
          "startedAtUTC": "2026-12-22T19:30:00.250Z",
          "stoppedAtUTC": "2026-12-22T19:35:00Z",
          "locationTaggingEnabled": false,
          "startLocation": {
            "timestampUTC": "2026-12-22T19:30:00Z",
            "latitude": 37.33182,
            "longitude": -122.03118
          },
          "cameras": [
            {
              "cameraID": "\(camID.uuidString)",
              "nickname": "Pocket 4 Pro",
              "role": "Close-up",
              "modelName": "DJI Osmo Pocket 4 Pro",
              "frameRate": 30.0,
              "timecodeAtStart": "19:30:00:00",
              "confirmedStart": true,
              "confirmedStop": true
            }
          ],
          "markers": [
            {
              "id": "\(UUID().uuidString)",
              "timestampUTC": "2026-12-22T19:30:10.500Z",
              "elapsedSeconds": 10.5,
              "label": "Piece 1 — Nocturne",
              "note": "Solo intro"
            }
          ]
        }
        """

        let decoded = try ShowTakeSidecar.decode(from: Data(json.utf8))
        #expect(decoded.showTitle == "Spring Piano & Strings Recital")
        #expect(decoded.locationTaggingEnabled == false)
        // Hard privacy invariant: GPS stripped when locationTaggingEnabled is false.
        #expect(decoded.startLocation == nil)
        #expect(decoded.locationTrack.isEmpty)
        #expect(decoded.cameras.count == 1)
        #expect(decoded.cameras[0].angleDisplayName == "Close-up — Pocket 4 Pro")
        #expect(decoded.markers.count == 1)
        #expect(decoded.markers[0].elapsedSeconds == 10.5)

        let reencoded = try decoded.encodeJSON()
        let second = try ShowTakeSidecar.decode(from: reencoded)
        #expect(second == decoded)
        #expect(second.directorCues == nil)
    }

    @Test("ShowTakeSidecar decodes switcher directorCues and typed cue markers cleanly")
    func showTakeSidecarDecodesDirectorCuesAndTypedMarkers() throws {
        let camA = UUID()
        let camB = UUID()
        let json = """
        {
          "schemaVersion": 1,
          "id": "\(UUID().uuidString)",
          "showTitle": "Switcher Sidecar",
          "startedAtUTC": "2026-12-22T20:00:00.000Z",
          "stoppedAtUTC": "2026-12-22T20:01:00.000Z",
          "locationTaggingEnabled": false,
          "cameras": [],
          "markers": [
            {
              "id": "\(UUID().uuidString)",
              "timestampUTC": "2026-12-22T20:00:15.000Z",
              "elapsedSeconds": 15.0,
              "label": "Highlight 1",
              "cueType": "highlight",
              "rangeStartOffsetSeconds": 5.0,
              "rangeEndOffsetSeconds": 20.0
            }
          ],
          "directorCues": [
            {
              "id": "\(UUID().uuidString)",
              "timestampUTC": "2026-12-22T20:00:10.000Z",
              "elapsedSeconds": 10.0,
              "targetCameraID": "\(camB.uuidString)",
              "targetAngleName": "Close — Pocket 4P",
              "previousProgramCameraID": "\(camA.uuidString)",
              "reason": "Live AUTO dissolve",
              "transitionStyle": "dissolve",
              "transitionDurationSeconds": 0.75,
              "latencyOffsetSeconds": 0.25
            }
          ]
        }
        """

        let decoded = try ShowTakeSidecar.decode(from: Data(json.utf8))
        #expect(decoded.markers.count == 1)
        #expect(decoded.markers[0].cueType == .highlight)
        #expect(decoded.markers[0].rangeStartOffsetSeconds == 5.0)
        #expect(decoded.markers[0].rangeEndOffsetSeconds == 20.0)
        #expect(decoded.directorCues?.count == 1)
        #expect(decoded.directorCues?[0].effectiveTransitionStyle == .dissolve)
        #expect(decoded.directorCues?[0].transitionDurationSeconds == 0.75)
        #expect(decoded.directorCues?[0].latencyOffsetSeconds == 0.25)
        #expect(decoded.directorCues?[0].previousProgramCameraID == camA)
    }
}
