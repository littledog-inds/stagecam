import Foundation
import Testing
@testable import StageCamAICore

@Suite("Cross-Package Schema Compatibility (StageCamAI ↔ StageCamKit ↔ StageCamSync) (#176)")
struct CrossPackageSchemaCompatibilityTests {
    private static func fixtureDirectoryURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // StageCamAICoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // StageCamAI
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Fixtures/CrossPackageSchema", isDirectory: true)
    }

    @Test("StageCamAI decodes shared v1 & v2 show-take.json fixtures, preserves v2 fields, and excludes GPS data")
    func decodesSharedV1AndV2SidecarFixtures() throws {
        let dir = Self.fixtureDirectoryURL()
        let v1URL = dir.appendingPathComponent("show-take-v1.json")
        let v2URL = dir.appendingPathComponent("show-take-v2.json")

        let v1 = try TakeSidecarManifest.load(from: v1URL)
        #expect(v1.schemaVersion == 1)
        #expect(v1.showTitle == "Spring Recital Legacy")
        #expect(v1.showID == nil)
        #expect(v1.takeNumber == nil)
        #expect(v1.scene == nil)
        #expect(v1.cameras.count == 2)
        #expect(v1.markers.count == 1)

        let v2 = try TakeSidecarManifest.load(from: v2URL)
        #expect(v2.schemaVersion == 1)
        #expect(v2.showTitle == "Spring Recital")
        #expect(v2.showID == UUID(uuidString: "11111111-2222-4333-8444-555555555550"))
        #expect(v2.takeNumber == 4)
        #expect(v2.scene == "Act II")
        #expect(v2.frameRateAuditStatus == "aligned")
        #expect(v2.cameras.count == 3)
        #expect(v2.cameras.map(\.cameraAlias) == ["CAM-A", "CAM-B", "AUD-1"])
        #expect(v2.markers.count == 5)
        #expect(v2.markers[0].isSegment)
        #expect(v2.markers[2].fcpxmlKeywordValue == "Highlight")
        #expect(v2.markers[2].rangeStartOffsetSeconds == 10.0)
        #expect(v2.markers[2].rangeEndOffsetSeconds == 18.0)
        #expect(v2.markers[3].fcpxmlKeywordValue == "Slo-Mo")
        #expect(v2.markers[4].isBadTake)

        // Re-encoding TakeSidecarManifest must never contain GPS coordinates from the source JSON.
        let encodedAI = String(decoding: try JSONEncoder().encode(v2), as: UTF8.self)
        #expect(!encodedAI.contains("40.765"))
        #expect(!encodedAI.contains("-73.979"))
    }

    @Test("StageCamAI validates canonical 29.97 DF take.fcpxml fixture and exports schema-compatible fractional FCPXML from v2 sidecar")
    func validatesCanonicalFCPXMLAndExportsFractionalTimelineFromV2Sidecar() throws {
        let dir = Self.fixtureDirectoryURL()
        let v2 = try TakeSidecarManifest.load(from: dir.appendingPathComponent("show-take-v2.json"))
        let fixtureXML = try String(contentsOf: dir.appendingPathComponent("take-2997df.fcpxml"), encoding: .utf8)

        // StageCamAI's XMLDocument validator accepts StageCamKit's canonical take.fcpxml fixture.
        let doc = try FCPXMLEditExporter.validateXML(fixtureXML)
        let studioKeys = try doc.nodes(forXPath: "//metadata/md/@key").compactMap(\.stringValue)
        let keySet = Set(studioKeys)
        #expect(keySet.contains("com.apple.proapps.studio.reel"))
        #expect(keySet.contains("com.apple.proapps.studio.scene"))
        #expect(keySet.contains("com.apple.proapps.studio.shot"))
        #expect(keySet.contains("com.apple.proapps.studio.angle"))
        #expect(keySet.contains("com.apple.proapps.mio.cameraName"))
        #expect(fixtureXML.contains(#"frameDuration="1001/30000s""#))
        #expect(fixtureXML.contains(#"tcFormat="DF""#))

        // Build an editorial timeline directly from the v2 manifest's cues at fractional 29.97 DF.
        let wideAngle = AngleInput(
            id: "cam-a",
            displayName: v2.cameras[0].angleDisplayName,
            role: .wideSafety,
            isWideSafety: true,
            isProgramAudio: true,
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-A_Wide_Pocket3.mov"),
            durationSeconds: 40.0,
            frameRate: 29.97
        )
        let tightAngle = AngleInput(
            id: "cam-b",
            displayName: v2.cameras[1].angleDisplayName,
            role: .closeUp,
            isWideSafety: false,
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-schema-fixture/CAM-B_Closeup_Pocket4P.mov"),
            durationSeconds: 40.0,
            frameRate: 29.97
        )

        let wideSamples = stride(from: 0.0, through: 40.0, by: 0.5).map { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.05, framingScore: 0.72, sharpness: 0.85, motionMagnitude: 0.05, occlusionScore: 0.0, confidence: 0.95)
        }
        let tightSamples = stride(from: 0.0, through: 40.0, by: 0.5).map { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.92, sharpness: 0.90, motionMagnitude: 0.04, occlusionScore: 0.0, confidence: 0.96)
        }
        let audioSamples = stride(from: 0.0, through: 40.0, by: 0.5).map { t in
            let isBoundary = (abs(t - 10.0) < 0.01 || abs(t - 22.0) < 0.01)
            return AudioWindowSample(
                timestampSeconds: t,
                rmsDB: -18.0,
                onsetStrength: isBoundary ? 0.7 : 0.1,
                musicConfidence: 0.85,
                transitions: isBoundary ? [.phraseBoundary] : []
            )
        }

        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: v2.displayTitle,
            angles: [wideAngle, tightAngle],
            videoTimelines: [
                wideAngle.id: AngleAnalysisTimeline(angleID: wideAngle.id, durationSeconds: 40.0, samples: wideSamples),
                tightAngle.id: AngleAnalysisTimeline(angleID: tightAngle.id, durationSeconds: 40.0, samples: tightSamples),
            ],
            audioTimeline: AudioAnalysisTimeline(durationSeconds: 40.0, samples: audioSamples),
            cueMarkers: v2.markers,
            frameRate: .fps29_97,
            explicitDurationSeconds: 40.0
        )

        let exportedXML = try FCPXMLEditExporter.render(timeline)
        _ = try FCPXMLEditExporter.validateXML(exportedXML)
        #expect(exportedXML.contains(#"frameDuration="1001/30000s""#))
        #expect(exportedXML.contains(#"tcFormat="DF""#))
        #expect(exportedXML.contains(#"<chapter-marker "#))
        #expect(exportedXML.contains(#"completed="0""#))
        #expect(exportedXML.contains(#"value="Highlight""#))
        #expect(exportedXML.contains(#"value="Slo-Mo""#))
        #expect(!exportedXML.contains("40.765"))
        #expect(!exportedXML.contains("-73.979"))
    }
}
