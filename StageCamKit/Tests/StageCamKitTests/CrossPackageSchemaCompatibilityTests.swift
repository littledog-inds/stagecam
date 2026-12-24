import Foundation
import Testing
@testable import StageCamKit

@Suite("Cross-Package Schema Compatibility (StageCamKit ↔ StageCamSync ↔ StageCamAI) (#176)")
struct CrossPackageSchemaCompatibilityTests {
    static let takeID = UUID(uuidString: "11111111-2222-4333-8444-555555555551")!
    static let showID = UUID(uuidString: "11111111-2222-4333-8444-555555555550")!
    static let camWideID = UUID(uuidString: "AAAA1111-2222-4333-8444-555555555501")!
    static let camTightID = UUID(uuidString: "AAAA1111-2222-4333-8444-555555555502")!
    static let camAudioID = UUID(uuidString: "AAAA1111-2222-4333-8444-555555555503")!

    static let cueMarkID = UUID(uuidString: "BBBB1111-2222-4333-8444-555555555501")!
    static let cueHighlightID = UUID(uuidString: "BBBB1111-2222-4333-8444-555555555502")!
    static let cueSloMoID = UUID(uuidString: "BBBB1111-2222-4333-8444-555555555503")!
    static let cueSegmentID = UUID(uuidString: "BBBB1111-2222-4333-8444-555555555504")!
    static let cueBadTakeID = UUID(uuidString: "BBBB1111-2222-4333-8444-555555555505")!

    static let cut1ID = UUID(uuidString: "CCCC1111-2222-4333-8444-555555555501")!
    static let cut2ID = UUID(uuidString: "CCCC1111-2222-4333-8444-555555555502")!
    static let cut3ID = UUID(uuidString: "CCCC1111-2222-4333-8444-555555555503")!

    static func fixtureDirectoryURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // StageCamKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // StageCamKit
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Fixtures/CrossPackageSchema", isDirectory: true)
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(ShowTakeISO8601Codec.formatFractional(date))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = ShowTakeISO8601Codec.parse(str) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return decoder
    }

    static func canonicalV2Take() throws -> ShowTakeSidecar {
        let start = try #require(ShowTakeISO8601Codec.parse("2026-05-14T19:30:00.000Z"))
        let stop = start.addingTimeInterval(40.0)
        let loc = try #require(
            LocationSample(
                timestampUTC: start,
                latitude: 40.7651284,
                longitude: -73.9799235,
                altitudeMeters: 24.5,
                horizontalAccuracyMeters: 5.0
            )
        )
        let policy = TakeMetadataPolicySnapshot(
            profile: .nleMulticam,
            identity: .nleMulticam,
            sync: .nleMulticam,
            cues: .nleMulticam,
            cameraAudio: .nleMulticam,
            output: VideoMetadataOutputPreferences(),
            locationTaggingEnabled: true,
            embedGPSInVideo: false,
            venueName: true,
            manualVenueLabel: "Carnegie Recital Hall",
            compassHeading: false,
            motionLog: false,
            capturedAtUTC: start
        )
        let wideURL = URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-A_Wide_Pocket3.mov")
        let tightURL = URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-B_Closeup_Pocket4P.mov")
        let audioURL = URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/AUD-1_Master_ZoomH4.wav")

        let cameras: [TakeCameraRecord] = [
            TakeCameraRecord(
                cameraID: camWideID,
                nickname: "Pocket 3",
                role: "Wide",
                modelName: "DJI Osmo Pocket 3",
                firmwareVersion: "01.04.08.02",
                frameRate: 29.97,
                mixedFrameRateOverride: false,
                timecodeAtStart: "19:30:00;00",
                timecodeAtStop: "19:30:40;00",
                timecodeAtStartCapturedAtUTC: start,
                timecodeAtStopCapturedAtUTC: stop,
                startedAtUTC: start,
                stoppedAtUTC: stop,
                confirmedStart: true,
                confirmedStop: true,
                cameraAlias: "CAM-A",
                timecodeSource: .hardwareVerified,
                timecodeUncertaintyMs: 1.5,
                originalFileName: "DJI_20260514193000_0001_D.MP4",
                exportedFileName: "CAM-A_Wide_Pocket3.mov",
                clipFileURL: wideURL
            ),
            TakeCameraRecord(
                cameraID: camTightID,
                nickname: "Pocket 4 Pro",
                role: "Close-up",
                modelName: "DJI Osmo Pocket 4 Pro",
                firmwareVersion: "01.02.01.00",
                frameRate: 29.97,
                mixedFrameRateOverride: false,
                timecodeAtStart: "19:30:00;00",
                timecodeAtStop: "19:30:40;00",
                timecodeAtStartCapturedAtUTC: start,
                timecodeAtStopCapturedAtUTC: stop,
                startedAtUTC: start,
                stoppedAtUTC: stop,
                confirmedStart: true,
                confirmedStop: true,
                cameraAlias: "CAM-B",
                timecodeSource: .hardwareVerified,
                timecodeUncertaintyMs: 1.2,
                originalFileName: "DJI_20260514193000_0002_D.MP4",
                exportedFileName: "CAM-B_Closeup_Pocket4P.mov",
                clipFileURL: tightURL
            ),
            TakeCameraRecord(
                cameraID: camAudioID,
                nickname: "Zoom H4",
                role: "Master Audio",
                modelName: "Zoom H4essential",
                firmwareVersion: "1.20",
                frameRate: 29.97,
                mixedFrameRateOverride: false,
                timecodeAtStart: "19:30:00;00",
                timecodeAtStop: "19:30:40;00",
                startedAtUTC: start,
                stoppedAtUTC: stop,
                confirmedStart: true,
                confirmedStop: true,
                cameraAlias: "AUD-1",
                timecodeSource: .hardwareVerified,
                timecodeUncertaintyMs: 0.4,
                originalFileName: "ZOOM0004.WAV",
                exportedFileName: "AUD-1_Master_ZoomH4.wav",
                clipFileURL: audioURL
            ),
        ]

        let markers: [ShowCueMarker] = [
            ShowCueMarker(
                id: cueSegmentID,
                timestampUTC: start.addingTimeInterval(2.0),
                elapsedSeconds: 2.0,
                label: "Movement II",
                note: "Tempo change",
                cueType: .segment
            ),
            ShowCueMarker(
                id: cueMarkID,
                timestampUTC: start.addingTimeInterval(6.0),
                elapsedSeconds: 6.0,
                label: "Cue 1",
                note: "Soloist enters",
                cueType: .mark
            ),
            ShowCueMarker(
                id: cueHighlightID,
                timestampUTC: start.addingTimeInterval(15.0),
                elapsedSeconds: 15.0,
                label: "Piano Cadenza",
                note: "Best phrasing",
                cueType: .highlight,
                rangeStartOffsetSeconds: 10.0,
                rangeEndOffsetSeconds: 18.0
            ),
            ShowCueMarker(
                id: cueSloMoID,
                timestampUTC: start.addingTimeInterval(26.0),
                elapsedSeconds: 26.0,
                label: "Bow Flourish",
                note: "Candidate retime",
                cueType: .sloMo,
                rangeStartOffsetSeconds: 24.0,
                rangeEndOffsetSeconds: 30.0
            ),
            ShowCueMarker(
                id: cueBadTakeID,
                timestampUTC: start.addingTimeInterval(34.0),
                elapsedSeconds: 34.0,
                label: "Mic Stand Bump",
                note: "Check audio edit",
                cueType: .badTake
            ),
        ]

        let directorCues: [LiveDirectorCue] = [
            LiveDirectorCue(
                id: cut1ID,
                timestampUTC: start.addingTimeInterval(8.0),
                elapsedSeconds: 8.0,
                targetCameraID: camTightID,
                targetAngleName: "Close-up — Pocket 4 Pro",
                reason: "Soloist spotlight",
                isWideSafetyFallback: false,
                requestedLensLabel: "2x 50mm",
                transitionStyle: .cut,
                previousProgramCameraID: camWideID
            ),
            LiveDirectorCue(
                id: cut2ID,
                timestampUTC: start.addingTimeInterval(20.0),
                elapsedSeconds: 20.0,
                targetCameraID: camWideID,
                targetAngleName: "Wide — Pocket 3",
                reason: "Full ensemble swell",
                isWideSafetyFallback: false,
                transitionStyle: .dissolve,
                transitionDurationSeconds: 0.5,
                latencyOffsetSeconds: 0.25,
                previousProgramCameraID: camTightID,
                rawElapsedSeconds: 20.25
            ),
            LiveDirectorCue(
                id: cut3ID,
                timestampUTC: start.addingTimeInterval(32.0),
                elapsedSeconds: 32.0,
                targetCameraID: camWideID,
                targetAngleName: "Wide — Pocket 3",
                reason: "Safety wide fallback",
                isWideSafetyFallback: true,
                transitionStyle: .cut,
                previousProgramCameraID: camWideID
            ),
        ]

        return ShowTakeSidecar(
            schemaVersion: ShowTakeSidecar.currentSchemaVersion,
            id: takeID,
            showTitle: "Spring Recital",
            startedAtUTC: start,
            stoppedAtUTC: stop,
            locationTaggingEnabled: true,
            startLocation: loc,
            locationTrack: [loc],
            cameras: cameras,
            markers: markers,
            frameRateAuditStatus: "aligned",
            mixedFrameRateOverrideActive: false,
            directorCues: directorCues,
            showID: showID,
            takeNumber: 4,
            scene: "Act II",
            metadataPolicy: policy
        )
    }

    static func canonicalClipMediaByCameraID() -> [UUID: FCPXMLTakeClipReference] {
        [
            camWideID: FCPXMLTakeClipReference(
                fileURL: URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-A_Wide_Pocket3.mov"),
                originalFileName: "DJI_20260514193000_0001_D.MP4",
                durationSeconds: 40.0,
                width: 1920,
                height: 1080,
                hasAudio: true,
                audioSampleRate: 48_000,
                audioChannels: 2
            ),
            camTightID: FCPXMLTakeClipReference(
                fileURL: URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-B_Closeup_Pocket4P.mov"),
                originalFileName: "DJI_20260514193000_0002_D.MP4",
                durationSeconds: 40.0,
                width: 1920,
                height: 1080,
                hasAudio: true,
                audioSampleRate: 48_000,
                audioChannels: 2
            ),
            camAudioID: FCPXMLTakeClipReference(
                fileURL: URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/AUD-1_Master_ZoomH4.wav"),
                originalFileName: "ZOOM0004.WAV",
                durationSeconds: 40.0,
                hasAudio: true,
                audioSampleRate: 48_000,
                audioChannels: 2
            ),
        ]
    }

    @Test("StageCamKit decodes shared v1 & v2 show-take.json fixtures and reproduces canonical 29.97 DF take.fcpxml with ProApps Studio keys")
    func sharedFixturesRoundTripAndMatchCanonicalFCPXML() throws {
        let dir = Self.fixtureDirectoryURL()
        let v1URL = dir.appendingPathComponent("show-take-v1.json")
        let v2URL = dir.appendingPathComponent("show-take-v2.json")
        let fcpxmlURL = dir.appendingPathComponent("take-2997df.fcpxml")

        #if os(macOS)
        #expect(FileManager.default.fileExists(atPath: v1URL.path))
        #expect(FileManager.default.fileExists(atPath: v2URL.path))
        #expect(FileManager.default.fileExists(atPath: fcpxmlURL.path))
        #endif

        let decoder = Self.makeDecoder()
        if FileManager.default.fileExists(atPath: v1URL.path) {
            let v1 = try decoder.decode(ShowTakeSidecar.self, from: try Data(contentsOf: v1URL))
            #expect(v1.schemaVersion == 1)
            #expect(v1.showTitle == "Spring Recital Legacy")
            #expect(v1.showID == nil)
            #expect(v1.takeNumber == nil)
            #expect(v1.metadataPolicy == nil)
            #expect(v1.directorCues == nil)
            #expect(v1.cameras.count == 2)
            #expect(v1.markers.count == 1)
            #expect(v1.markers[0].effectiveCueType == .mark)
        }

        let canonicalV2 = try Self.canonicalV2Take()
        let decodedV2: ShowTakeSidecar
        if FileManager.default.fileExists(atPath: v2URL.path) {
            decodedV2 = try decoder.decode(ShowTakeSidecar.self, from: try Data(contentsOf: v2URL))
            #expect(decodedV2 == canonicalV2)
        } else {
            let encoded = try Self.makeEncoder().encode(canonicalV2)
            decodedV2 = try decoder.decode(ShowTakeSidecar.self, from: encoded)
            #expect(decodedV2 == canonicalV2)
        }

        #expect(decodedV2.showID == Self.showID)
        #expect(decodedV2.takeNumber == 4)
        #expect(decodedV2.scene == "Act II")
        #expect(decodedV2.metadataPolicy?.profile == .nleMulticam)
        #expect(decodedV2.metadataPolicy?.manualVenueLabel == "Carnegie Recital Hall")
        #expect(decodedV2.cameras.map(\.cameraAlias) == ["CAM-A", "CAM-B", "AUD-1"])
        #expect(decodedV2.markers.count == 5)
        #expect(decodedV2.directorCues?.count == 3)

        let renderedXML = FCPXMLTakeExporter.render(
            decodedV2,
            frameRate: .fps2997DropFrame,
            clipMediaByCameraID: Self.canonicalClipMediaByCameraID(),
            includeStudioMetadata: true
        )

        #expect(renderedXML.contains(#"frameDuration="1001/30000s""#))
        #expect(renderedXML.contains(#"tcFormat="DF""#))
        #expect(renderedXML.contains(#"com.apple.proapps.studio.reel"#))
        #expect(renderedXML.contains(#"com.apple.proapps.studio.scene"#))
        #expect(renderedXML.contains(#"com.apple.proapps.studio.shot"#))
        #expect(renderedXML.contains(#"com.apple.proapps.studio.angle"#))
        #expect(renderedXML.contains(#"com.apple.proapps.mio.cameraName"#))
        #expect(renderedXML.contains(#"<transition name="Cross Dissolve""#))
        #expect(renderedXML.contains(#"<chapter-marker "#))
        #expect(renderedXML.contains(#"completed="0""#))
        // Hard privacy invariant: GPS coordinates from show-take-v2.json must NEVER leak into FCPXML.
        #expect(!renderedXML.contains("40.765"))
        #expect(!renderedXML.contains("-73.979"))

        if FileManager.default.fileExists(atPath: fcpxmlURL.path) {
            let fixtureXML = try String(contentsOf: fcpxmlURL, encoding: .utf8)
            #expect(renderedXML == fixtureXML)
        }
    }
}
