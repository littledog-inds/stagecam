import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("FCPXML v1.11 Multicam Exporter, Validator, and CLI")
struct FCPXMLMulticamAndCLITests {
    @Test("Exported FCPXML v1.11 passes XMLDocument + XMLDTD validation, preserves cues, escapes XML, and strips GPS")
    func fcpxmlValidationAndPrivacy() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "fcpxml-export")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30
        let clipA = dir.appendingPathComponent("DJI_Wide.MOV")
        let clipB = dir.appendingPathComponent("ZOOM_Master.WAV")

        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: clipA,
            durationSeconds: 3.0,
            fps: 30,
            audioSamples: [Float](repeating: 0, count: sr * 3),
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 1, frames: 0, frameRate: rate),
            make: "DJI",
            model: "Osmo Pocket 3"
        )
        let zoomTC = try SMPTETimecode(hours: 19, minutes: 30, seconds: 0, frames: 0, frameRate: rate)
        let zoomWAV = LTCGenerator.encodePCM16WAV(
            channels: [[Float](repeating: 0, count: sr * 4)],
            sampleRate: sr,
            bwfTimeReferenceSamples: UInt64(zoomTC.secondsSinceMidnight(for: rate) * Double(sr)),
            bwfOriginator: "ZOOM H4essential"
        )
        try zoomWAV.write(to: clipB)

        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T19:30:00Z")!
        let sidecar = ShowTakeSidecar(
            showTitle: #"Bach & Chopin <Live> "Recital""#,
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(4.0),
            locationTaggingEnabled: true,
            startLocation: LocationSample(timestampUTC: takeStart, latitude: 37.33182, longitude: -122.03118),
            cameras: [
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "Pocket 3",
                    role: "Wide & Stage",
                    modelName: "DJI Osmo Pocket 3",
                    frameRate: 30.0,
                    timecodeAtStart: "19:30:01:00",
                    startedAtUTC: takeStart.addingTimeInterval(1.0)
                ),
            ],
            markers: [
                ShowCueMarker(
                    timestampUTC: takeStart.addingTimeInterval(1.5),
                    elapsedSeconds: 1.5,
                    label: #"Cue #1 — Prelude & Fugue"#,
                    note: #"Check <audio> "level""#
                ),
            ]
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [clipA, clipB], takeSidecar: sidecar)
        let xml1 = FCPXMLMulticamExporter.render(plan)
        let xml2 = FCPXMLMulticamExporter.render(plan)

        // Byte-for-byte determinism across repeated runs.
        #expect(xml1 == xml2)

        // Strict macOS XMLDocument + XMLDTD + semantic schema validation.
        try FCPXMLValidator.validate(xml1)

        // Verify key FCPXML v1.11 elements via XMLDocument XPath.
        let doc = try XMLDocument(xmlString: xml1, options: [])
        let angles = try doc.nodes(forXPath: "/fcpxml/resources/media/multicam/mc-angle") as? [XMLElement] ?? []
        #expect(angles.count == 2)

        let mcClips = try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/mc-clip") as? [XMLElement] ?? []
        #expect(mcClips.count == 1)
        let sources = mcClips[0].elements(forName: "mc-source")
        #expect(sources.count == 2) // separate video (DJI) + master audio (Zoom)

        let markers = mcClips[0].elements(forName: "marker")
        #expect(markers.count == 1)
        #expect(markers[0].attribute(forName: "value")?.stringValue == "Cue #1 — Prelude & Fugue")
        #expect(markers[0].attribute(forName: "note")?.stringValue == #"Check <audio> "level""#)

        // Hard privacy invariant: GPS coordinates NEVER appear in FCPXML.
        #expect(!xml1.contains("37.33182"))
        #expect(!xml1.contains("-122.03118"))
    }

    @Test("FCPXMLValidator rejects malformed XML, DTD ordering violations, and dangling refs")
    func fcpxmlValidatorCatchesViolations() {
        // 1. Malformed XML
        #expect(throws: FCPXMLValidationError.self) {
            try FCPXMLValidator.validate("<fcpxml><unclosed></fcpxml>")
        }

        // 2. DTD ordering violation: <marker> before <mc-source> inside <mc-clip>
        let badOrderXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="1s" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <media id="r3" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="1s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="1s" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r3" offset="0s" name="MC" start="0s" duration="1s">
                      <marker start="0s" duration="1/30s" value="Too early"/>
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        #expect(throws: FCPXMLValidationError.self) {
            try FCPXMLValidator.validate(badOrderXML)
        }

        // 3. Semantic violation: <mc-source> references unknown angleID
        let badAngleXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="1s" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <media id="r3" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="1s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="1s" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r3" offset="0s" name="MC" start="0s" duration="1s">
                      <mc-source angleID="does-not-exist" srcEnable="all"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        #expect(throws: FCPXMLValidationError.self) {
            try FCPXMLValidator.validate(badAngleXML)
        }

        // 4. Semantic violation: invalid sequence duration
        let badSeqXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="1s" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <media id="r3" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="1s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="invalid" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r3" offset="0s" name="MC" start="0s" duration="1s">
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        #expect(throws: FCPXMLValidationError.self) {
            try FCPXMLValidator.validate(badSeqXML)
        }

        // 5. Semantic violations: malformed asset duration and marker extending past clip end
        let badAssetAndMarkerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="invalid" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <media id="r3" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="1s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="1s" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r3" offset="0s" name="MC" start="0s" duration="1s">
                      <mc-source angleID="a1" srcEnable="all"/>
                      <marker start="1s" duration="1/30s" value="Past end"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        #expect(throws: FCPXMLValidationError.self) {
            try FCPXMLValidator.validate(badAssetAndMarkerXML)
        }
    }

    @Test("CLI supports --help, --version, usage errors, --take/--clips/--out/--json, and --plain")
    func cliEndToEnd() async throws {
        let help = await StageCamSyncCLI.run(arguments: ["--help"])
        #expect(help.exitCode == 0)
        #expect(help.stdout.contains("--take"))
        #expect(help.stdout.contains("--clips"))
        #expect(help.stdout.contains("--out"))
        #expect(help.stdout.contains("--json"))

        let ver = await StageCamSyncCLI.run(arguments: ["--version"])
        #expect(ver.exitCode == 0)
        #expect(ver.stdout.contains("stagecam-sync"))

        let bare = await StageCamSyncCLI.run(arguments: [])
        #expect(bare.exitCode == 2)
        #expect(bare.stderr.contains("--help"))

        // End-to-end CLI run on real fixture files.
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "cli-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rate = LTCFrameRate.fps30
        let tc1 = try SMPTETimecode(hours: 10, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let tc2 = try SMPTETimecode(hours: 10, minutes: 0, seconds: 1, frames: 0, frameRate: rate)

        let cam1 = dir.appendingPathComponent("DJI_0010.MOV")
        let cam2 = dir.appendingPathComponent("IMG_0010.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: cam1, durationSeconds: 2.0, fps: 30, embeddedStartTC: tc1, make: "DJI", model: "Osmo Pocket 4 Pro"
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: cam2, durationSeconds: 2.0, fps: 30, embeddedStartTC: tc2, make: "Apple", model: "iPhone 18 Pro Max"
        )

        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T10:00:00Z")!
        let sidecar = ShowTakeSidecar(
            showTitle: "CLI Test Concert",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(3.0),
            markers: [
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(0.5), elapsedSeconds: 0.5, label: "Downbeat"),
            ]
        )
        let takeURL = dir.appendingPathComponent("show-take.json")
        try sidecar.encodeJSON().write(to: takeURL)

        let outURL = dir.appendingPathComponent("output/multicam.fcpxml")
        let run = await StageCamSyncCLI.run(arguments: [
            "--take", takeURL.path,
            "--clips", cam1.path, cam2.path,
            "--out", outURL.path,
            "--json",
        ])
        #expect(run.exitCode == 0, "CLI failed with stderr: \(run.stderr)")
        #expect(FileManager.default.fileExists(atPath: outURL.path))

        // Verify JSON report parses cleanly.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(SyncCLIReport.self, from: Data(run.stdout.utf8))
        #expect(report.fcpxmlVersion == "1.11")
        #expect(report.validated == true)
        #expect(report.outputPath == outURL.standardizedFileURL.path)
        #expect(report.plan.angles.count == 2)
        #expect(report.plan.markers.count == 1)

        // Verify written .fcpxml file is strictly valid.
        let writtenXML = try String(contentsOf: outURL, encoding: .utf8)
        try FCPXMLValidator.validate(writtenXML)

        // Verify --plain mode produces parseable TSV rows.
        let plain = await StageCamSyncCLI.run(arguments: [
            "--clips", cam1.path, cam2.path,
            "--plain",
        ])
        #expect(plain.exitCode == 0)
        let lines = plain.stdout.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].split(separator: "\t").count == 8)

        // Safety guard: refuse to overwrite an input clip or --take sidecar via --out.
        let originalClipData = try Data(contentsOf: cam1)
        let overwriteClip = await StageCamSyncCLI.run(arguments: [
            "--take", takeURL.path,
            "--clips", cam1.path, cam2.path,
            "--out", cam1.path,
        ])
        #expect(overwriteClip.exitCode == 1)
        #expect(overwriteClip.stderr.contains("Refusing to overwrite"))
        #expect(try Data(contentsOf: cam1) == originalClipData)

        let overwriteTake = await StageCamSyncCLI.run(arguments: [
            "--take", takeURL.path,
            "--clips", cam1.path,
            "--out", takeURL.path,
        ])
        #expect(overwriteTake.exitCode == 1)
        #expect(overwriteTake.stderr.contains("Refusing to overwrite"))

        // Safety guard: refuse to overwrite per-clip `.tc.json` sidecar files.
        let sidecarTCPath = cam1.deletingPathExtension().appendingPathExtension("tc.json").path
        let overwriteSidecar = await StageCamSyncCLI.run(arguments: [
            "--clips", cam1.path,
            "--out", sidecarTCPath,
        ])
        #expect(overwriteSidecar.exitCode == 1)
        #expect(overwriteSidecar.stderr.contains("Refusing to overwrite"))

        // CLI validation guards: reject unsupported explicit --fps, overflowing --analysis-window, and conflicting --plain --out -.
        let badFPS = await StageCamSyncCLI.run(arguments: ["--clips", cam1.path, "--fps", "999"])
        #expect(badFPS.exitCode == 2)

        let badWindow = await StageCamSyncCLI.run(arguments: ["--clips", cam1.path, "--analysis-window", "1e30"])
        #expect(badWindow.exitCode == 2)

        let conflictPlain = await StageCamSyncCLI.run(arguments: ["--clips", cam1.path, "--plain", "--out", "-"])
        #expect(conflictPlain.exitCode == 2)

        // Unrelated multicam exports without --take must get distinct <media uid="...">.
        let planA = try await SyncEngine.synchronize(clipURLs: [cam1])
        let planB = try await SyncEngine.synchronize(clipURLs: [cam2])
        let docA = try XMLDocument(xmlString: FCPXMLMulticamExporter.render(planA), options: [])
        let docB = try XMLDocument(xmlString: FCPXMLMulticamExporter.render(planB), options: [])
        let uidA = (try docA.nodes(forXPath: "/fcpxml/resources/media").first as? XMLElement)?.attribute(forName: "uid")?.stringValue
        let uidB = (try docB.nodes(forXPath: "/fcpxml/resources/media").first as? XMLElement)?.attribute(forName: "uid")?.stringValue
        #expect(uidA != nil && uidB != nil && uidA != uidB)
    }
}
