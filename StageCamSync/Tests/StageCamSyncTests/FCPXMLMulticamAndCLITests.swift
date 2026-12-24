import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("FCPXML v1.11 Multicam Exporter, Validator, and CLI", .serialized)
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

    @Test("StageCamSync exports editable FCPXML v1.11 multicam timeline from live switcher CUT/AUTO decisions with continuous master audio")
    func switcherCutsExportEditableMulticamTimeline() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "switcher-fcpxml")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30
        let tcOrigin = try SMPTETimecode(hours: 20, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let wideURL = dir.appendingPathComponent("DJI_Pocket3_Wide.MOV")
        let closeURL = dir.appendingPathComponent("DJI_Pocket4P_Close.MOV")
        let zoomURL = dir.appendingPathComponent("ZOOM_H4_Master.WAV")

        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: wideURL,
            durationSeconds: 10.0,
            fps: 30,
            audioSamples: [Float](repeating: 0, count: sr * 10),
            sampleRate: sr,
            embeddedStartTC: tcOrigin,
            make: "DJI",
            model: "Osmo Pocket 3"
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: closeURL,
            durationSeconds: 10.0,
            fps: 30,
            audioSamples: [Float](repeating: 0, count: sr * 10),
            sampleRate: sr,
            embeddedStartTC: tcOrigin,
            make: "DJI",
            model: "Osmo Pocket 4 Pro"
        )
        let zoomWAV = LTCGenerator.encodePCM16WAV(
            channels: [[Float](repeating: 0, count: sr * 10)],
            sampleRate: sr,
            bwfTimeReferenceSamples: UInt64(tcOrigin.secondsSinceMidnight(for: rate) * Double(sr)),
            bwfOriginator: "ZOOM H4essential"
        )
        try zoomWAV.write(to: zoomURL)

        let wideID = UUID()
        let closeID = UUID()
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T20:00:00Z")!

        let sidecar = ShowTakeSidecar(
            showTitle: "Switcher Sync Concert",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(10.0),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: wideID,
                    nickname: "Pocket 3",
                    role: "Wide",
                    modelName: "Osmo Pocket 3",
                    frameRate: 30.0,
                    timecodeAtStart: "20:00:00:00",
                    startedAtUTC: takeStart,
                    confirmedStart: true,
                    confirmedStop: true
                ),
                TakeCameraRecord(
                    cameraID: closeID,
                    nickname: "Pocket 4P",
                    role: "Close",
                    modelName: "Osmo Pocket 4 Pro",
                    frameRate: 30.0,
                    timecodeAtStart: "20:00:00:00",
                    startedAtUTC: takeStart,
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ],
            markers: [
                ShowCueMarker(
                    timestampUTC: takeStart.addingTimeInterval(1.0),
                    elapsedSeconds: 1.0,
                    label: "Opening",
                    cueType: .segment
                ),
                ShowCueMarker(
                    timestampUTC: takeStart.addingTimeInterval(4.0),
                    elapsedSeconds: 4.0,
                    label: "Highlight 1",
                    cueType: .highlight,
                    rangeStartOffsetSeconds: 2.0,
                    rangeEndOffsetSeconds: 5.0
                ),
            ],
            directorCues: [
                LiveDirectorCue(
                    timestampUTC: takeStart.addingTimeInterval(3.0),
                    elapsedSeconds: 3.0,
                    targetCameraID: closeID,
                    targetAngleName: "Close — Pocket 4P",
                    reason: "Live CUT",
                    transitionStyle: .cut,
                    latencyOffsetSeconds: 0.25,
                    previousProgramCameraID: wideID
                ),
                LiveDirectorCue(
                    timestampUTC: takeStart.addingTimeInterval(7.0),
                    elapsedSeconds: 7.0,
                    targetCameraID: wideID,
                    targetAngleName: "Wide — Pocket 3",
                    reason: "Live AUTO dissolve",
                    transitionStyle: .dissolve,
                    transitionDurationSeconds: 0.5,
                    latencyOffsetSeconds: 0.25,
                    previousProgramCameraID: closeID
                ),
            ]
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [wideURL, closeURL, zoomURL], takeSidecar: sidecar)
        #expect(plan.angles.count == 3)
        #expect(plan.directorCuts.count == 2)

        let xml = FCPXMLMulticamExporter.render(plan)
        // Strict XMLDocument + XMLDTD + semantic validation!
        try FCPXMLValidator.validate(xml)

        let doc = try XMLDocument(xmlString: xml, options: [])
        let mcAngles = try doc.nodes(forXPath: "/fcpxml/resources/media/multicam/mc-angle") as? [XMLElement] ?? []
        #expect(mcAngles.count == 3)

        let mcClips = try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/mc-clip") as? [XMLElement] ?? []
        #expect(mcClips.count == 3)

        // Master audio (Zoom H4) stays continuous across every <mc-clip> on the spine.
        let zoomAngleID = try #require(plan.primaryAudioAngleID)
        for clip in mcClips {
            let audioSrc = clip.elements(forName: "mc-source").first {
                let enable = $0.attribute(forName: "srcEnable")?.stringValue
                return enable == "audio" || enable == "all"
            }
            #expect(audioSrc?.attribute(forName: "angleID")?.stringValue == zoomAngleID)
        }

        // Cross Dissolve transition present between clip 1 (Close) and clip 2 (Wide).
        let transitions = try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/transition") as? [XMLElement] ?? []
        #expect(transitions.count == 1)
        #expect(transitions[0].attribute(forName: "name")?.stringValue == "Cross Dissolve")

        // Typed segment chapter-marker and ranged highlight keywords preserved across cut boundaries.
        let chapters = try doc.nodes(forXPath: "//spine/mc-clip/chapter-marker") as? [XMLElement] ?? []
        #expect(chapters.count == 1)
        let keywords = try doc.nodes(forXPath: "//spine/mc-clip/keyword") as? [XMLElement] ?? []
        #expect(keywords.count == 2)
    }

    @Test("StageCamSync reports missing angles without substituting footage, clamps late highlight post-roll, bounds consecutive dissolves, and validates transitions strictly")
    func missingAngleWarningPostRollClampConsecutiveDissolvesAndValidatorChecks() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "switcher-edge-cases")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rate = LTCFrameRate.fps30
        let tcOrigin = try SMPTETimecode(hours: 21, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let wideURL = dir.appendingPathComponent("DJI_Pocket3_Wide.MOV")
        let closeURL = dir.appendingPathComponent("DJI_Pocket4P_Close.MOV")

        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: wideURL, durationSeconds: 10.0, fps: 30, embeddedStartTC: tcOrigin, make: "DJI", model: "Osmo Pocket 3"
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: closeURL, durationSeconds: 10.0, fps: 30, embeddedStartTC: tcOrigin, make: "DJI", model: "Osmo Pocket 4 Pro"
        )

        let wideID = UUID()
        let closeID = UUID()
        let missingCamID = UUID()
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T21:00:00Z")!

        let sidecar = ShowTakeSidecar(
            showTitle: "Edge Cases",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(10.0),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(cameraID: wideID, nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3", frameRate: 30, timecodeAtStart: "21:00:00:00", startedAtUTC: takeStart),
                TakeCameraRecord(cameraID: closeID, nickname: "Pocket 4P", role: "Close", modelName: "Osmo Pocket 4 Pro", frameRate: 30, timecodeAtStart: "21:00:00:00", startedAtUTC: takeStart),
            ],
            markers: [
                // Late highlight at 9.0s with post-roll through 14.0s (> 10.0s clip duration!).
                ShowCueMarker(
                    timestampUTC: takeStart.addingTimeInterval(9.0),
                    elapsedSeconds: 9.0,
                    label: "Late Highlight",
                    cueType: .highlight,
                    rangeStartOffsetSeconds: 7.0,
                    rangeEndOffsetSeconds: 14.0
                ),
            ],
            directorCues: [
                // Two consecutive 1.0s dissolves separated by 10 frames (frames 60 and 70).
                LiveDirectorCue(timestampUTC: takeStart.addingTimeInterval(2.0), elapsedSeconds: 2.0, targetCameraID: closeID, targetAngleName: "Close — Pocket 4P", reason: "D1", transitionStyle: .dissolve, transitionDurationSeconds: 1.0, previousProgramCameraID: wideID),
                LiveDirectorCue(timestampUTC: takeStart.addingTimeInterval(70.0 / 30.0), elapsedSeconds: 70.0 / 30.0, targetCameraID: wideID, targetAngleName: "Wide — Pocket 3", reason: "D2", transitionStyle: .dissolve, transitionDurationSeconds: 1.0, previousProgramCameraID: closeID),
                // Cut to an unimported third camera: must warn and preserve marker without substituting footage.
                LiveDirectorCue(timestampUTC: takeStart.addingTimeInterval(6.0), elapsedSeconds: 6.0, targetCameraID: missingCamID, targetAngleName: "Balcony — Action 6", reason: "Missing angle cut", transitionStyle: .cut, previousProgramCameraID: wideID),
            ]
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [wideURL, closeURL], takeSidecar: sidecar)

        // 1. Late highlight post-roll MUST NOT extend sequence beyond 10.0s (300 frames).
        #expect(plan.totalDurationFrames == 300)
        #expect(plan.markers[0].rangeEndOffsetFrames == 300)

        // 2. Missing angle triggers a warning, keeps original angle name, and leaves targetAngleID nil.
        let hasMissingWarning = plan.warnings.contains { $0.contains("Balcony — Action 6") }
        #expect(hasMissingWarning)
        let unresolvedCut = try #require(plan.directorCuts.first { $0.targetCameraID == missingCamID })
        #expect(unresolvedCut.targetAngleID == nil)
        #expect(unresolvedCut.targetAngleName == "Balcony — Action 6")

        // 3. Exported FCPXML passes strict validator (consecutive dissolves bounded without overlap,
        //    unresolved cut does not fabricate a 4th <mc-clip> switch).
        let xml = FCPXMLMulticamExporter.render(plan)
        try FCPXMLValidator.validate(xml)

        let doc = try XMLDocument(xmlString: xml, options: [])
        let mcClips = try doc.nodes(forXPath: "//spine/mc-clip") as? [XMLElement] ?? []
        #expect(mcClips.count == 3)
        let transitions = try doc.nodes(forXPath: "//spine/transition") as? [XMLElement] ?? []
        #expect(transitions.count == 2)
        #expect(xml.contains("[Missing Angle] Balcony — Action 6"))

        // 4. Validator rejects consecutive transitions and transitions that don't span a shared cut.
        let badConsecutiveTransitionsXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="4s" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <effect id="r3" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
            <media id="r4" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="4s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="4s" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r4" offset="0s" name="MC" start="0s" duration="2s">
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                    <transition name="Cross Dissolve" offset="50/30s" duration="20/30s">
                      <filter-video ref="r3" name="Cross Dissolve"/>
                    </transition>
                    <transition name="Cross Dissolve" offset="55/30s" duration="10/30s">
                      <filter-video ref="r3" name="Cross Dissolve"/>
                    </transition>
                    <mc-clip ref="r4" offset="2s" name="MC" start="2s" duration="2s">
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        do {
            try FCPXMLValidator.validate(badConsecutiveTransitionsXML)
            Issue.record("Expected consecutive transitions to fail validation")
        } catch let FCPXMLValidationError.schemaViolations(issues) {
            let hasPlacementError = issues.contains { $0.code == "transition-placement" }
            #expect(hasPlacementError)
        }

        let offBoundaryTransitionXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
            <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Cam1" start="0s" duration="4s" hasVideo="1" format="r1">
              <media-rep kind="original-media" src="file:///tmp/cam1.mov"/>
            </asset>
            <effect id="r3" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
            <media id="r4" name="MC">
              <multicam format="r1" tcStart="0s" tcFormat="NDF">
                <mc-angle name="Angle 1" angleID="a1">
                  <asset-clip ref="r2" offset="0s" name="Cam1" start="0s" duration="4s"/>
                </mc-angle>
              </multicam>
            </media>
          </resources>
          <library>
            <event name="Ev">
              <project name="Proj">
                <sequence format="r1" duration="4s" tcStart="0s" tcFormat="NDF">
                  <spine>
                    <mc-clip ref="r4" offset="0s" name="MC" start="0s" duration="2s">
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                    <transition name="Cross Dissolve" offset="10/30s" duration="10/30s">
                      <filter-video ref="r3" name="Cross Dissolve"/>
                    </transition>
                    <mc-clip ref="r4" offset="2s" name="MC" start="2s" duration="2s">
                      <mc-source angleID="a1" srcEnable="all"/>
                    </mc-clip>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>
        """
        do {
            try FCPXMLValidator.validate(offBoundaryTransitionXML)
            Issue.record("Expected off-boundary transition to fail validation")
        } catch let FCPXMLValidationError.schemaViolations(issues) {
            let hasBoundaryError = issues.contains { $0.code == "transition-boundary" }
            #expect(hasBoundaryError)
        }
    }

    @Test("StageCamSync skips blank-video cuts before late camera starts, preserves opening angle across unresolved first cut, bounds 1e20 offsets, and decodes legacy SyncPlan JSON")
    func mediaCoverageOpeningAngleHugeOffsetsAndLegacySyncPlanDecoding() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "switcher-coverage")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rate = LTCFrameRate.fps30
        let tc0 = try SMPTETimecode(hours: 22, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let tc5 = try SMPTETimecode(hours: 22, minutes: 0, seconds: 5, frames: 0, frameRate: rate)
        let wideURL = dir.appendingPathComponent("Z_Wide_Pocket3.MOV")
        let lateCloseURL = dir.appendingPathComponent("A_Close_Pocket4P.MOV")

        // Wide rolls [0..10s]; Close starts late at [5..10s] (alphabetically earlier name `A_Close`!).
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: wideURL, durationSeconds: 10.0, fps: 30, embeddedStartTC: tc0, make: "DJI", model: "Osmo Pocket 3"
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: lateCloseURL, durationSeconds: 5.0, fps: 30, embeddedStartTC: tc5, make: "DJI", model: "Osmo Pocket 4 Pro"
        )

        let wideID = UUID()
        let closeID = UUID()
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T22:00:00Z")!

        let sidecar = ShowTakeSidecar(
            showTitle: "Coverage & Bounds",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(10.0),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(cameraID: wideID, nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3", frameRate: 30, timecodeAtStart: "22:00:00:00", startedAtUTC: takeStart),
                TakeCameraRecord(cameraID: closeID, nickname: "Pocket 4P", role: "Close", modelName: "Osmo Pocket 4 Pro", frameRate: 30, timecodeAtStart: "22:00:05:00", startedAtUTC: takeStart.addingTimeInterval(5.0)),
            ],
            markers: [
                // Extreme finite sidecar offset must not trap on Int64 conversion.
                ShowCueMarker(
                    timestampUTC: takeStart.addingTimeInterval(2.0),
                    elapsedSeconds: 2.0,
                    label: "Huge Range",
                    cueType: .highlight,
                    rangeStartOffsetSeconds: 1.0,
                    rangeEndOffsetSeconds: 1e20
                ),
            ],
            directorCues: [
                // Cut at t=2s targets Close which hasn't started yet (starts at t=5s) -> MUST warn and NOT switch to blank video,
                // while still preserving Wide as the known opening angle!
                LiveDirectorCue(timestampUTC: takeStart.addingTimeInterval(2.0), elapsedSeconds: 2.0, targetCameraID: closeID, targetAngleName: "Close — Pocket 4P", reason: "Too early", transitionStyle: .cut, previousProgramCameraID: wideID),
                // Cut at t=7s targets Close which DOES have media at t=7s -> resolves cleanly.
                LiveDirectorCue(timestampUTC: takeStart.addingTimeInterval(7.0), elapsedSeconds: 7.0, targetCameraID: closeID, targetAngleName: "Close — Pocket 4P", reason: "In coverage", transitionStyle: .cut, previousProgramCameraID: nil),
            ]
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [wideURL, lateCloseURL], takeSidecar: sidecar)
        #expect(plan.directorCuts.count == 2)
        #expect(plan.directorCuts[0].targetAngleID == nil)
        #expect(plan.directorCuts[1].targetAngleID != nil)
        let hasCoverageWarning = plan.warnings.contains { $0.contains("no recorded media covering frame") }
        #expect(hasCoverageWarning)

        let xml = FCPXMLMulticamExporter.render(plan)
        try FCPXMLValidator.validate(xml)

        let wideAngleID = try #require(plan.angles.first { $0.matchedCameraID == wideID }?.angleID)
        let closeAngleID = try #require(plan.angles.first { $0.matchedCameraID == closeID }?.angleID)
        let doc = try XMLDocument(xmlString: xml, options: [])
        let mcClips = try doc.nodes(forXPath: "//spine/mc-clip") as? [XMLElement] ?? []
        #expect(mcClips.count == 2)
        // Opening segment MUST preserve Wide (from the unresolved first cut's previousAngleID) instead of alphabetical Close!
        let openVideoAngle = mcClips[0].elements(forName: "mc-source").first {
            let e = $0.attribute(forName: "srcEnable")?.stringValue
            return e == "video" || e == "all"
        }?.attribute(forName: "angleID")?.stringValue
        let secondVideoAngle = mcClips[1].elements(forName: "mc-source").first {
            let e = $0.attribute(forName: "srcEnable")?.stringValue
            return e == "video" || e == "all"
        }?.attribute(forName: "angleID")?.stringValue
        #expect(openVideoAngle == wideAngleID)
        #expect(secondVideoAngle == closeAngleID)

        // Legacy SyncPlan JSON without `directorCuts` key decodes cleanly as [].
        let encodedData = try JSONEncoder().encode(plan)
        var rawDict = try #require(try JSONSerialization.jsonObject(with: encodedData) as? [String: Any])
        rawDict.removeValue(forKey: "directorCuts")
        let legacyData = try JSONSerialization.data(withJSONObject: rawDict)
        let decodedLegacyPlan = try JSONDecoder().decode(SyncPlan.self, from: legacyData)
        #expect(decodedLegacyPlan.directorCuts.isEmpty)
    }

    @Test("Issue #167 FCPXMLMulticamExporter emits ProApps Studio metadata keys passing strict XMLDTD validation and never leaks raw UUIDs")
    func fcpxmlEmitsProAppsStudioKeysPassingDTD() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "fcpxml-studio-keys")
        defer { try? FileManager.default.removeItem(at: dir) }

        let clipURL = dir.appendingPathComponent("DJI_Wide_2997.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: clipURL,
            durationSeconds: 2.0,
            fps: 30,
            embeddedStartTC: try SMPTETimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, frameRate: .fps2997DropFrame),
            embeddedTCFrameRate: .fps2997DropFrame,
            make: "DJI",
            model: "Osmo Pocket 4 Pro"
        )

        let camID = UUID()
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-24T01:00:00Z")!
        let sidecar = ShowTakeSidecar(
            showTitle: "Winter Gala",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(2.0),
            cameras: [
                TakeCameraRecord(
                    cameraID: camID,
                    nickname: "Pocket 4P",
                    role: "Wide",
                    modelName: "Osmo Pocket 4 Pro",
                    frameRate: 29.97,
                    timecodeAtStart: "01:00:00;00",
                    startedAtUTC: takeStart,
                    cameraAlias: "CAM-A",
                    timecodeSource: "hardware_verified",
                    timecodeUncertaintyMs: 5.0,
                    originalFileName: "DJI_Wide_2997.MOV"
                ),
            ],
            takeNumber: 4,
            scene: "Act I"
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [clipURL], takeSidecar: sidecar)
        let xml = FCPXMLMulticamExporter.render(plan)

        // Passes strict XMLDocument + XMLDTD validation including <metadata><md .../></metadata>!
        try FCPXMLValidator.validate(xml)
        #expect(xml.contains(#"tcFormat="DF""#))
        #expect(xml.contains(#"frameDuration="1001/30000s""#))
        #expect(xml.contains(#"key="com.apple.proapps.studio.reel""#))
        #expect(xml.contains(#"key="com.apple.proapps.studio.angle""#))
        #expect(xml.contains(#"key="com.apple.proapps.mio.cameraName""#))
        // Raw camera UUID must NEVER appear in studio metadata keys.
        #expect(!xml.contains(camID.uuidString))
    }
}
