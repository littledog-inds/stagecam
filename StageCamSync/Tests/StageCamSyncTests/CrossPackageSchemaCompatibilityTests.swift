import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("Cross-Package Schema Compatibility (StageCamSync ↔ StageCamKit ↔ StageCamAI) (#176)")
struct CrossPackageSchemaCompatibilityTests {
    private static func fixtureDirectoryURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // StageCamSyncTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // StageCamSync
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Fixtures/CrossPackageSchema", isDirectory: true)
    }

    @Test("StageCamSync decodes shared v1 & v2 show-take.json fixtures with full v2 metadata, cues, and director cuts")
    func decodesSharedV1AndV2SidecarFixtures() throws {
        let dir = Self.fixtureDirectoryURL()
        let v1URL = dir.appendingPathComponent("show-take-v1.json")
        let v2URL = dir.appendingPathComponent("show-take-v2.json")

        let v1 = try ShowTakeSidecar.load(from: v1URL)
        #expect(v1.schemaVersion == 1)
        #expect(v1.showTitle == "Spring Recital Legacy")
        #expect(v1.showID == nil)
        #expect(v1.takeNumber == nil)
        #expect(v1.scene == nil)
        #expect(v1.directorCues == nil)
        #expect(v1.cameras.count == 2)
        #expect(v1.markers.count == 1)
        #expect(v1.markers[0].effectiveCueType == .mark)

        let v2 = try ShowTakeSidecar.load(from: v2URL)
        #expect(v2.schemaVersion == 1)
        #expect(v2.showTitle == "Spring Recital")
        #expect(v2.showID == UUID(uuidString: "11111111-2222-4333-8444-555555555550"))
        #expect(v2.takeNumber == 4)
        #expect(v2.scene == "Act II")
        #expect(v2.frameRateAuditStatus == "aligned")
        #expect(v2.cameras.count == 3)
        #expect(v2.cameras.map(\.cameraAlias) == ["CAM-A", "CAM-B", "AUD-1"])
        #expect(v2.cameras[0].timecodeSource == "hardware_verified")
        #expect(v2.cameras[0].timecodeUncertaintyMs == 1.5)
        #expect(v2.cameras[0].originalFileName == "DJI_20260514193000_0001_D.MP4")

        #expect(v2.markers.count == 5)
        let cueTypes = v2.markers.map(\.effectiveCueType)
        #expect(cueTypes == [.segment, .mark, .highlight, .sloMo, .badTake])
        #expect(v2.markers[2].rangeStartOffsetSeconds == 10.0)
        #expect(v2.markers[2].rangeEndOffsetSeconds == 18.0)

        let directorCues = try #require(v2.directorCues)
        #expect(directorCues.count == 3)
        #expect(directorCues[0].effectiveTransitionStyle == .cut)
        #expect(directorCues[0].requestedLensLabel == "2x 50mm")
        #expect(directorCues[1].effectiveTransitionStyle == .dissolve)
        #expect(directorCues[1].transitionDurationSeconds == 0.5)
        #expect(directorCues[1].latencyOffsetSeconds == 0.25)
        #expect(directorCues[2].isWideSafetyFallback)
    }

    @Test("StageCamSync strict FCPXML v1.11 DTD validator accepts StageCamKit's canonical 29.97 DF take.fcpxml with ProApps Studio keys")
    func validatesStageCamKitCanonicalFCPXMLFixture() throws {
        let fcpxmlURL = Self.fixtureDirectoryURL().appendingPathComponent("take-2997df.fcpxml")
        let xml = try String(contentsOf: fcpxmlURL, encoding: .utf8)

        // StageCamKit's exported take.fcpxml must pass StageCamSync's strict XMLDocument + XMLDTD validator.
        try FCPXMLValidator.validate(xml)

        let doc = try XMLDocument(xmlString: xml, options: [])
        let formats = try doc.nodes(forXPath: "//resources/format") as? [XMLElement] ?? []
        let hasFractionalDF = formats.contains {
            $0.attribute(forName: "frameDuration")?.stringValue == "1001/30000s"
        }
        #expect(hasFractionalDF)

        let sequences = try doc.nodes(forXPath: "//sequence") as? [XMLElement] ?? []
        #expect(sequences.first?.attribute(forName: "tcFormat")?.stringValue == "DF")

        let mdElements = try doc.nodes(forXPath: "//resources/asset/metadata/md") as? [XMLElement] ?? []
        let mdKeys = Set(mdElements.compactMap { $0.attribute(forName: "key")?.stringValue })
        #expect(mdKeys.contains("com.apple.proapps.studio.reel"))
        #expect(mdKeys.contains("com.apple.proapps.studio.scene"))
        #expect(mdKeys.contains("com.apple.proapps.studio.shot"))
        #expect(mdKeys.contains("com.apple.proapps.studio.angle"))
        #expect(mdKeys.contains("com.apple.proapps.mio.cameraName"))

        // Hard privacy invariant: GPS coordinates never appear in FCPXML.
        #expect(!xml.contains("40.765"))
        #expect(!xml.contains("-73.979"))
    }
}
