import Foundation
import AVFoundation
import Testing
@testable import StageCamSyncCore

@Suite("Issue #169 Android Take Import & Editorial .mov Handoff (StageCamSync)", .serialized)
struct AndroidTakeImporterTests {

    @Test("Stamps single-file Android take to verified .mov with tmcd, chap, studio metadata, and syncs to valid FCPXML v1.11")
    func stampsSingleFileTakeAndSyncsToFCPXML() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "sync-android-single")
        defer { try? FileManager.default.removeItem(at: dir) }

        let takeDir = dir.appendingPathComponent("take_20261224_180000_ANDROID1", isDirectory: true)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let rawFileName = "take_20261224_180000_ANDROID1.mov"
        let rawURL = takeDir.appendingPathComponent(rawFileName)
        let tone = (0..<96_000).map { Float(sin(2.0 * Double.pi * 440.0 * Double($0) / 48_000.0)) * 0.25 }
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: rawURL,
            durationSeconds: 2.0,
            fps: 30,
            audioSamples: tone
        )
        let rawBytesBefore = try Data(contentsOf: rawURL)

        let firstFrameDate = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-12-24T18:00:00.000Z")
        let firstFrameMs = Int64((firstFrameDate.timeIntervalSince1970 * 1000.0).rounded())

        let manifestJSON = """
        {
          "schemaVersion": 2,
          "takeID": "99887766-5544-4333-8222-11110000AABB",
          "createdAtUtc": "2026-12-24T18:00:00Z",
          "stoppedAtUtc": "2026-12-24T18:00:02Z",
          "videoCodec": "hevc",
          "resolution": "4K",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "containerFormat": "mp4-consolidated",
          "primaryFile": "\(rawFileName)",
          "consolidatedFile": "\(rawFileName)",
          "consolidationStatus": "completed",
          "originalSegmentCount": 1,
          "firstVideoPtsUs": 2500000,
          "firstFrameUtcMs": \(firstFrameMs),
          "firstFrameUtc": "2026-12-24T18:00:00.000Z",
          "clockSyncStart": {
            "source": "lan_ntp",
            "offsetMs": 12.0,
            "uncertaintyMs": 2.0,
            "observedAtUtcMs": \(firstFrameMs),
            "roundTripMs": 4,
            "sampleCount": 8
          },
          "takeIdentity": {
            "showTitle": "Spring Showcase",
            "takeNumber": 1,
            "scene": "Opening",
            "cameraAlias": "Pixel-Main",
            "cameraRole": "Center",
            "deviceLabel": "Google Pixel 9 Pro"
          },
          "cues": [
            {
              "id": "AAAAAAAA-1111-4222-8333-444444444444",
              "label": "Act 1",
              "cueType": "segment",
              "elapsedSeconds": 0.1
            },
            {
              "id": "BBBBBBBB-1111-4222-8333-444444444444",
              "label": "Guitar Riff",
              "cueType": "highlight",
              "elapsedSeconds": 1.0
            }
          ],
          "segments": ["\(rawFileName)"]
        }
        """
        try Data(manifestJSON.utf8).write(to: takeDir.appendingPathComponent("manifest.json"))

        // MediaInspector.discoverClips recognizes the Android take directory's primary file cleanly.
        let discovered = try MediaInspector.discoverClips(at: [takeDir])
        #expect(discovered == [rawURL.standardizedFileURL])

        // Stamp editorial .mov via AndroidTakeImporter.
        let stampedURL = dir.appendingPathComponent("Pixel_Main_editorial.mov")
        let handoff = try await AndroidTakeImporter.stampEditorialMOV(
            takeDirectory: takeDir,
            destinationURL: stampedURL
        )

        #expect(handoff.resolvedMedia == .singleFile(rawURL.standardizedFileURL))
        #expect(handoff.inspectedClip.vendor == .android)
        #expect(handoff.inspectedClip.embeddedTimecode?.timecode.formatted == "18:00:00:00")
        #expect(handoff.inspectedClip.chapterTitles == ["Act 1", "Highlight: Guitar Riff"])
        #expect(handoff.inspectedClip.studioAngle == "Center — Pixel-Main")
        #expect(handoff.inspectedClip.studioCameraName == "Pixel-Main")
        #expect(handoff.inspectedClip.studioShot == "T001")
        #expect(handoff.inspectedClip.cameraIdentifier == "Pixel-Main")

        // Raw source file remains completely untouched.
        #expect(try Data(contentsOf: rawURL) == rawBytesBefore)

        // Companion second angle stamped at 18:00:00:15 (15 frames later) syncs deterministically in SyncEngine + FCPXML v1.11.
        let cam2URL = dir.appendingPathComponent("DJI_0001.mov")
        let tc2 = try SMPTETimecode(hours: 18, minutes: 0, seconds: 0, frames: 15, frameRate: .fps30)
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: cam2URL,
            durationSeconds: 2.0,
            fps: 30,
            audioSamples: tone,
            embeddedStartTC: tc2,
            embeddedTCFrameRate: .fps30,
            make: "DJI",
            model: "Osmo Pocket 4 Pro"
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [stampedURL, cam2URL])
        #expect(plan.angles.count == 2)
        let androidAngle = plan.angles.first(where: { $0.vendor == .android })
        let djiAngle = plan.angles.first(where: { $0.vendor == .dji })
        #expect(androidAngle?.segments.first?.offsetFrames == 0)
        #expect(djiAngle?.segments.first?.offsetFrames == 15)

        let fcpxml = FCPXMLMulticamExporter.render(plan)
        try FCPXMLValidator.validate(fcpxml)
    }

    @Test("Imports legacy multi-segment Android take into single verified .mov and enforces uncertainty threshold")
    func importsLegacySegmentedTakeAndEnforcesUncertaintyThreshold() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "sync-android-legacy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let takeDir = dir.appendingPathComponent("take_legacy_multi", isDirectory: true)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let seg0 = takeDir.appendingPathComponent("seg_00000.mov")
        let seg1 = takeDir.appendingPathComponent("seg_00001.mov")
        let tone = (0..<48_000).map { Float(sin(2.0 * Double.pi * 330.0 * Double($0) / 48_000.0)) * 0.2 }
        try await TestMediaFixtureFactory.writeQuickTimeMOV(to: seg0, durationSeconds: 1.0, fps: 30, audioSamples: tone)
        try await TestMediaFixtureFactory.writeQuickTimeMOV(to: seg1, durationSeconds: 1.0, fps: 30, audioSamples: tone)
        let bytes0 = try Data(contentsOf: seg0)
        let bytes1 = try Data(contentsOf: seg1)

        // Legacy v1 manifest with high uncertainty (120 ms > 50 ms threshold) -> tmcd must NOT be authored!
        let legacyJSON = """
        {
          "takeID": "LEGACY-MULTI-01",
          "createdAtUtc": "2026-12-24T19:00:00Z",
          "videoCodec": "h264",
          "resolution": "1080p",
          "frameRate": 30,
          "fragmentIntervalSeconds": 1.0,
          "clockOffsetMs": 5.0,
          "clockUncertaintyMs": 120.0,
          "segments": ["seg_00000.mov", "seg_00001.mov"]
        }
        """
        try Data(legacyJSON.utf8).write(to: takeDir.appendingPathComponent("manifest.json"))

        let discovered = try MediaInspector.discoverClips(at: [takeDir])
        #expect(discovered == [seg0.standardizedFileURL, seg1.standardizedFileURL])

        let outMOV = dir.appendingPathComponent("legacy_stitched.mov")
        let result = try await AndroidTakeImporter.stampEditorialMOV(
            takeDirectory: takeDir,
            destinationURL: outMOV,
            maxTimecodeUncertaintyMs: 50.0
        )

        #expect(result.resolvedMedia == .legacySegments([seg0.standardizedFileURL, seg1.standardizedFileURL]))
        #expect(abs(result.inspectedClip.durationSeconds - 2.0) < 0.15)
        #expect(result.inspectedClip.embeddedTimecode == nil)
        if case .deferredToSidecarOnly(_, let unc, _) = result.timecodeOutcome {
            #expect(unc == 120.0)
        } else {
            Issue.record("Expected deferredToSidecarOnly, got \(result.timecodeOutcome)")
        }

        // Raw legacy segments stay untouched byte-for-byte.
        #expect(try Data(contentsOf: seg0) == bytes0)
        #expect(try Data(contentsOf: seg1) == bytes1)
    }
}
