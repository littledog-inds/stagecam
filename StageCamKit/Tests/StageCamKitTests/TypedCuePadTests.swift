import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class CuePadTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xD000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class CuePadTestTransport: DJIStationTransport {
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = CuePadTestHandle(host: host)
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeCuePadStatusFrame(recording: starting))
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera, ssid: String, password: String,
        excludingHosts: Set<String>, progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

/// Builds a 58-byte DJI status push frame (`cmdSet 0x02, cmdId 0x80`).
private func makeCuePadStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = ShootingMode.video.rawValue
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

/// Builds a DJI `cam_video_param_v2` subscribe push frame carrying resolution + frame rate.
private func makeCuePadVideoParamFrame(resolution: VideoResolution, frameRate: VideoFrameRate) -> Duml.Frame {
    let payload = SubscribePush.pack(
        name: "cam_video_param_v2",
        value: [resolution.rawValue, frameRate.rawValue]
    )
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 2,
        flags: 0x00, cmdSet: 0x00, cmdId: 0x99, payload: payload
    )
}

private final class CuePadClock: @unchecked Sendable {
    var now: Date
    init(_ initial: Date) { self.now = initial }
}

@Suite("Issue #63 EVS-Style Highlight & Typed Cue Pad", .serialized)
struct TypedCuePadTests {
    @Test("Highlight and Slo-Mo windows clamp cleanly at take start (offset < 10s)")
    func highlightAndSloMoWindowClamping() {
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        // Highlight at offset = 0s clamps to [0, 5].
        let hlAtZero = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: baseDate,
            elapsedSeconds: 0.0,
            label: "Highlight 1"
        )
        #expect(hlAtZero.cueType == .highlight)
        #expect(hlAtZero.rangeStartOffsetSeconds == 0.0)
        #expect(hlAtZero.rangeEndOffsetSeconds == 5.0)
        #expect(hlAtZero.formattedTimeSummary == "00:00–00:05")

        // Highlight at offset = 3.5s (< 10s) clamps start cleanly to 0.0, end = 8.5s.
        let hlEarly = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: baseDate.addingTimeInterval(3.5),
            elapsedSeconds: 3.5,
            label: "Highlight 2"
        )
        #expect(hlEarly.rangeStartOffsetSeconds == 0.0)
        #expect(hlEarly.rangeEndOffsetSeconds == 8.5)

        // Highlight at exact 10.0s -> [0.0, 15.0].
        let hlBoundary = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: baseDate.addingTimeInterval(10.0),
            elapsedSeconds: 10.0,
            label: "Highlight 3"
        )
        #expect(hlBoundary.rangeStartOffsetSeconds == 0.0)
        #expect(hlBoundary.rangeEndOffsetSeconds == 15.0)

        // Highlight at 42.5s -> [32.5, 47.5].
        let hlMid = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: baseDate.addingTimeInterval(42.5),
            elapsedSeconds: 42.5,
            label: "Highlight 4"
        )
        #expect(hlMid.rangeStartOffsetSeconds == 32.5)
        #expect(hlMid.rangeEndOffsetSeconds == 47.5)
        #expect(hlMid.formattedTimeSummary == "00:32–00:47")

        // Slo-Mo default window (-5/+5s) clamps cleanly at offset = 2.0s -> [0.0, 7.0].
        let sloMoEarly = ShowCueMarker.makeTyped(
            type: .sloMo,
            timestampUTC: baseDate.addingTimeInterval(2.0),
            elapsedSeconds: 2.0,
            label: "Slo-Mo 1"
        )
        #expect(sloMoEarly.rangeStartOffsetSeconds == 0.0)
        #expect(sloMoEarly.rangeEndOffsetSeconds == 7.0)

        // Custom configurable Slo-Mo window (-8/+4s) at offset = 20.0s -> [12.0, 24.0].
        let sloMoCustom = ShowCueMarker.makeTyped(
            type: .sloMo,
            timestampUTC: baseDate.addingTimeInterval(20.0),
            elapsedSeconds: 20.0,
            label: "Slo-Mo 2",
            window: ShowCueRangeWindow(preRollSeconds: 8, postRollSeconds: 4)
        )
        #expect(sloMoCustom.rangeStartOffsetSeconds == 12.0)
        #expect(sloMoCustom.rangeEndOffsetSeconds == 24.0)

        // Point cues have no range by default.
        for pointType in [ShowCueType.mark, .segment, .badTake] {
            let marker = ShowCueMarker.makeTyped(
                type: pointType,
                timestampUTC: baseDate.addingTimeInterval(18.0),
                elapsedSeconds: 18.0,
                label: pointType.defaultLabelPrefix
            )
            #expect(marker.cueType == pointType)
            #expect(marker.rangeStartOffsetSeconds == nil)
            #expect(marker.rangeEndOffsetSeconds == nil)
            #expect(!marker.hasRange)
        }
    }

    @Test("Harmonic 60/120 fps camera detection flags high-speed retime angles cleanly")
    func harmonicSloMoCandidateDetection() {
        let wide30 = TakeCameraRecord(cameraID: UUID(), nickname: "Pocket 4P", role: "Wide", modelName: "Osmo Pocket 4 Pro", frameRate: 30)
        let action120 = TakeCameraRecord(cameraID: UUID(), nickname: "Action 6", role: "Close-up", modelName: "Osmo Action 6", frameRate: 120)
        let pocket60 = TakeCameraRecord(cameraID: UUID(), nickname: "Pocket 3", role: "Stage", modelName: "Osmo Pocket 3", frameRate: 60)
        let ntsc2997 = TakeCameraRecord(cameraID: UUID(), nickname: "Cam A", role: "Wide", modelName: "iPhone", frameRate: 29.97)
        let ntsc5994 = TakeCameraRecord(cameraID: UUID(), nickname: "Cam B", role: "Tight", modelName: "iPhone", frameRate: 59.94)
        let pal25 = TakeCameraRecord(cameraID: UUID(), nickname: "PAL A", role: "", modelName: "Osmo Nano", frameRate: 25)
        let pal50 = TakeCameraRecord(cameraID: UUID(), nickname: "PAL B", role: "", modelName: "Osmo Action 6", frameRate: 50)
        let cinema24 = TakeCameraRecord(cameraID: UUID(), nickname: "Cine A", role: "", modelName: "Pocket 4P", frameRate: 24)
        let unknownFPS = TakeCameraRecord(cameraID: UUID(), nickname: "Unreported", role: "", modelName: "Pocket 3", frameRate: nil)

        // 30 + 120 -> flags only 120 fps.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [wide30, action120]).map(\.nickname) == ["Action 6"])
        #expect(ShowTakeSidecar.sloMoCandidateSummary(in: [wide30, action120]) == "Close-up — Action 6 (120p)")

        // 30 + 60 + 120 -> flags both 60 and 120 fps angles.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [wide30, pocket60, action120]).map(\.nickname) == ["Pocket 3", "Action 6"])

        // 29.97 + 59.94 -> flags 59.94 fps angle.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [ntsc2997, ntsc5994]).map(\.nickname) == ["Cam B"])

        // 25 + 50 -> flags 50 fps angle.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [pal25, pal50]).map(\.nickname) == ["PAL B"])

        // All cameras at 60 fps -> all are high-speed candidates.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [pocket60]).map(\.nickname) == ["Pocket 3"])

        // All cameras <= 30 fps or nil -> no slow-mo candidates.
        #expect(ShowTakeSidecar.sloMoCandidateCameras(in: [wide30, cinema24, unknownFPS]).isEmpty)
        #expect(ShowTakeSidecar.sloMoCandidateSummary(in: [wide30, unknownFPS]) == nil)
    }

    @Test("Legacy show-take.json without cueType or range fields decodes cleanly alongside typed cues")
    func backwardCompatibleShowTakeJSONDecoding() throws {
        let legacyJSON = """
        {
          "cameras": [
            {
              "cameraID": "11111111-1111-1111-1111-111111111111",
              "confirmedStart": true,
              "confirmedStop": true,
              "modelName": "Osmo Pocket 4 Pro",
              "nickname": "Pocket 4P",
              "role": "Wide"
            }
          ],
          "id": "22222222-2222-2222-2222-222222222222",
          "locationTaggingEnabled": false,
          "locationTrack": [],
          "markers": [
            {
              "elapsedSeconds": 14.5,
              "id": "33333333-3333-3333-3333-333333333333",
              "label": "Opening Chord",
              "note": "Legacy marker",
              "timestampUTC": "2026-12-22T18:00:14.500Z"
            },
            {
              "cueType": "unknownFutureType",
              "elapsedSeconds": 30.0,
              "id": "44444444-4444-4444-4444-444444444444",
              "label": "Forward Compat",
              "rangeEndOffsetSeconds": 20.0,
              "rangeStartOffsetSeconds": -4.0,
              "timestampUTC": "2026-12-22T18:00:30.000Z"
            }
          ],
          "schemaVersion": 1,
          "showTitle": "Legacy Recital",
          "startedAtUTC": "2026-12-22T18:00:00.000Z",
          "stoppedAtUTC": "2026-12-22T18:02:00.000Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date")
        }

        let decoded = try decoder.decode(ShowTakeSidecar.self, from: Data(legacyJSON.utf8))
        #expect(decoded.markers.count == 2)

        let legacyMarker = decoded.markers[0]
        #expect(legacyMarker.label == "Opening Chord")
        #expect(legacyMarker.note == "Legacy marker")
        #expect(legacyMarker.cueType == nil)
        #expect(legacyMarker.effectiveCueType == .mark)
        #expect(legacyMarker.rangeStartOffsetSeconds == nil)
        #expect(legacyMarker.rangeEndOffsetSeconds == nil)
        #expect(!legacyMarker.hasRange)

        // Unknown future cueType falls back to nil without failing decode; negative rangeStart clamps to 0.
        let forwardMarker = decoded.markers[1]
        #expect(forwardMarker.cueType == nil)
        #expect(forwardMarker.effectiveCueType == .mark)
        #expect(forwardMarker.rangeStartOffsetSeconds == 0.0)
        #expect(forwardMarker.rangeEndOffsetSeconds == 20.0)
    }

    @Test("StageControllerStore persists all 5 typed cues to show-take.json and exports valid FCPXML v1.11")
    @MainActor
    func endToEndTypedCuePersistenceAndFCPXMLExport() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_800_100_000)
        let clock = CuePadClock(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-typed-cues-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let camWide = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camSloMo = KitCamera(
            nickname: "Action 6",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.104",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = CuePadTestTransport()

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camWide, camSloMo])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.updatePreferences { prefs in prefs.showTitle = "Gala & Finals <2026>" })

        let sessionWide = try #require(store.sessions[camWide.id])
        let sessionSloMo = try #require(store.sessions[camSloMo.id])
        await sessionWide.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await sessionSloMo.connect(explicitHost: "192.168.8.104", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeCuePadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.101"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps30))
        transport.onFrameByHost["192.168.8.104"]?(makeCuePadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.104"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps120))

        // Before recording starts, no camera is actively recording for Slo-Mo.
        #expect(store.sloMoCandidateCameraSummary == nil)

        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs.count == 2)
        #expect(store.sloMoCandidateCameraSummary == "Close-up — Action 6 (120p)")

        // 1. Early Highlight at t = 4.0s (< 10s -> clamps to [0.0, 9.0]).
        clock.now = baseDate.addingTimeInterval(4.0)
        let earlyHighlight = try #require(store.addCueMarker(type: .highlight))
        #expect(earlyHighlight.cueType == .highlight)
        #expect(earlyHighlight.label == "Highlight 1")
        #expect(earlyHighlight.rangeStartOffsetSeconds == 0.0)
        #expect(earlyHighlight.rangeEndOffsetSeconds == 9.0)

        // 2. Quick Mark at t = 15.0s.
        clock.now = baseDate.addingTimeInterval(15.0)
        let quickMark = try #require(store.addCueMarker(type: .mark))
        #expect(quickMark.cueType == .mark)
        #expect(quickMark.label == "Cue 1")
        #expect(!quickMark.hasRange)

        // 3. Song / Segment at t = 25.0s.
        clock.now = baseDate.addingTimeInterval(25.0)
        let segment = try #require(store.addCueMarker(type: .segment, label: "Song 2: Waltz & Coda"))
        #expect(segment.cueType == .segment)
        #expect(segment.label == "Song 2: Waltz & Coda")
        #expect(!segment.hasRange)

        // 4. Slo-Mo at t = 40.0s (default -5/+5s -> [35.0, 45.0], auto-flags 120 fps Action 6).
        clock.now = baseDate.addingTimeInterval(40.0)
        let sloMo = try #require(store.addCueMarker(type: .sloMo))
        #expect(sloMo.cueType == .sloMo)
        #expect(sloMo.label == "Slo-Mo 1")
        #expect(sloMo.rangeStartOffsetSeconds == 35.0)
        #expect(sloMo.rangeEndOffsetSeconds == 45.0)
        #expect(sloMo.note?.contains("Action 6 (120p)") == true)

        // 5. Mistake / Bad Take at t = 52.0s.
        clock.now = baseDate.addingTimeInterval(52.0)
        let badTake = try #require(store.addCueMarker(type: .badTake, note: "Mic bump <L>"))
        #expect(badTake.cueType == .badTake)
        #expect(badTake.label == "Bad Take 1")
        #expect(badTake.note == "Mic bump <L>")
        #expect(!badTake.hasRange)

        // 6. Late Highlight at t = 58.0s (post-roll 63.0s extends past take stop at 60.0s; FCPXML must clamp cleanly).
        clock.now = baseDate.addingTimeInterval(58.0)
        let lateHighlight = try #require(store.addCueMarker(type: .highlight))
        #expect(lateHighlight.label == "Highlight 2")
        #expect(lateHighlight.rangeStartOffsetSeconds == 48.0)
        #expect(lateHighlight.rangeEndOffsetSeconds == 63.0)

        // Active (unstopped) FCPXML spine must extend to cover the late highlight's +5s post-roll (63s = 1890/30s).
        let activeTakeSnapshot = try #require(store.activeTake)
        let activeFCPXML = FCPXMLTakeExporter.render(activeTakeSnapshot, fps: 30)
        #expect(activeFCPXML.contains(#"duration="1890/30s""#))

        // Stop take at t = 60.0s.
        clock.now = baseDate.addingTimeInterval(60.0)
        let plan = store.prepareStopAll()
        _ = await store.confirmStopAll(plan)

        // Verify disk round-trip from show-take.json.
        let reloaded = try #require(try fileStore.loadAll().first)
        #expect(reloaded.markers.count == 6)
        #expect(reloaded.markers[0].cueType == .highlight)
        #expect(reloaded.markers[0].rangeStartOffsetSeconds == 0.0)
        #expect(reloaded.markers[0].rangeEndOffsetSeconds == 9.0)
        #expect(reloaded.markers[1].cueType == .mark)
        #expect(reloaded.markers[2].cueType == .segment)
        #expect(reloaded.markers[3].cueType == .sloMo)
        #expect(reloaded.markers[3].rangeStartOffsetSeconds == 35.0)
        #expect(reloaded.markers[3].rangeEndOffsetSeconds == 45.0)
        #expect(reloaded.markers[3].note?.contains("Action 6 (120p)") == true)
        #expect(reloaded.markers[4].cueType == .badTake)
        #expect(reloaded.markers[5].cueType == .highlight)

        // Verify show-take.json encodes the exact backward-compatible optional keys.
        let jsonURL = fileStore.takeDirectory(for: reloaded).appendingPathComponent("show-take.json")
        let rawJSON = try String(contentsOf: jsonURL, encoding: .utf8)
        #expect(rawJSON.contains(#""cueType""#))
        #expect(rawJSON.contains(#""rangeStartOffsetSeconds""#))
        #expect(rawJSON.contains(#""rangeEndOffsetSeconds""#))

        // Verify exported take.fcpxml on disk.
        let fcpxmlURL = fileStore.takeDirectory(for: reloaded).appendingPathComponent("take.fcpxml")
        let fcpxml = try String(contentsOf: fcpxmlURL, encoding: .utf8)
        #expect(fcpxml.contains(#"<fcpxml version="1.11">"#))
        #expect(fcpxml.contains(#"<chapter-marker start="750/30s" duration="1/30s" value="Segment: Song 2: Waltz &amp; Coda" posterOffset="0s"/>"#))
        #expect(fcpxml.contains(#"value="Bad Take 1" completed="0" note="Mic bump &lt;L&gt;""#))
        #expect(fcpxml.contains(#"<keyword start="0/30s" duration="270/30s" value="Highlight" note="Highlight 1"/>"#))
        #expect(fcpxml.contains(#"<keyword start="1050/30s" duration="300/30s" value="Slo-Mo" note="Slo-Mo 1 | Retime: Close-up — Action 6 (120p)"/>"#))
        // Late highlight [48s, 63s] on 60s stopped take clamps cleanly to [1440/30s, duration 360/30s] (never exceeding 1800/30s).
        #expect(fcpxml.contains(#"<keyword start="1440/30s" duration="360/30s" value="Highlight" note="Highlight 2"/>"#))

        #if os(macOS)
        // Parse with Foundation XMLDocument on macOS to guarantee well-formed XML & valid attributes.
        let doc = try XMLDocument(xmlString: fcpxml, options: [.nodePreserveWhitespace])
        let root = try #require(doc.rootElement())
        #expect(root.name == "fcpxml")
        #expect(root.attribute(forName: "version")?.stringValue == "1.11")

        let gapNode = try #require(try doc.nodes(forXPath: "//sequence/spine/gap").first as? XMLElement)
        #expect(gapNode.attribute(forName: "duration")?.stringValue == "1800/30s")

        let markers = try doc.nodes(forXPath: "//sequence/spine/gap/marker").compactMap { $0 as? XMLElement }
        #expect(markers.count == 5) // Highlight 1, Cue 1, Slo-Mo 1, Bad Take 1, Highlight 2

        let badTakeMarker = try #require(markers.first { $0.attribute(forName: "value")?.stringValue == "Bad Take 1" })
        #expect(badTakeMarker.attribute(forName: "completed")?.stringValue == "0")
        #expect(badTakeMarker.attribute(forName: "start")?.stringValue == "1560/30s")
        #expect(badTakeMarker.attribute(forName: "note")?.stringValue == "Mic bump <L>")

        let chapters = try doc.nodes(forXPath: "//sequence/spine/gap/chapter-marker").compactMap { $0 as? XMLElement }
        #expect(chapters.count == 1)
        #expect(chapters[0].attribute(forName: "value")?.stringValue == "Segment: Song 2: Waltz & Coda")
        #expect(chapters[0].attribute(forName: "posterOffset")?.stringValue == "0s")

        let keywords = try doc.nodes(forXPath: "//sequence/spine/gap/keyword").compactMap { $0 as? XMLElement }
        let highlightKeywords = keywords.filter { $0.attribute(forName: "value")?.stringValue == "Highlight" }
        let sloMoKeywords = keywords.filter { $0.attribute(forName: "value")?.stringValue == "Slo-Mo" }
        #expect(highlightKeywords.count == 2)
        #expect(sloMoKeywords.count == 1)
        #expect(highlightKeywords[0].attribute(forName: "start")?.stringValue == "0/30s")
        #expect(highlightKeywords[0].attribute(forName: "duration")?.stringValue == "270/30s")
        #expect(highlightKeywords[1].attribute(forName: "start")?.stringValue == "1440/30s")
        #expect(highlightKeywords[1].attribute(forName: "duration")?.stringValue == "360/30s")
        #expect(sloMoKeywords[0].attribute(forName: "start")?.stringValue == "1050/30s")
        #expect(sloMoKeywords[0].attribute(forName: "duration")?.stringValue == "300/30s")
        #expect(sloMoKeywords[0].attribute(forName: "note")?.stringValue?.contains("Action 6 (120p)") == true)

        // Also validate the active (unstopped) FCPXML parses cleanly with XMLDocument.
        let activeDoc = try XMLDocument(xmlString: activeFCPXML, options: [.nodePreserveWhitespace])
        let activeGap = try #require(try activeDoc.nodes(forXPath: "//sequence/spine/gap").first as? XMLElement)
        #expect(activeGap.attribute(forName: "duration")?.stringValue == "1890/30s")
        #endif

        sessionWide.disconnect()
        sessionSloMo.disconnect()
    }

    @Test("Stopped fractional take clamps FCPXML keyword and marker window note to exact recorded frames")
    func fractionalStoppedTakeClampsKeywordAndMarkerNote() throws {
        let start = Date(timeIntervalSince1970: 1_800_200_000)
        // Take stops at 60.2s (1806 frames at 30 fps; rounded-up spine is 61s = 1830 frames).
        let lateHighlight = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: start.addingTimeInterval(58.0),
            elapsedSeconds: 58.0,
            label: "Highlight 1"
        )
        let take = ShowTakeSidecar(
            showTitle: "Fractional Stop Test",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(60.2),
            locationTaggingEnabled: false,
            cameras: [],
            markers: [lateHighlight]
        )

        let fcpxml = FCPXMLTakeExporter.render(take, fps: 30)
        // Keyword MUST stop at frame 1806 (duration = 1806 - 1440 = 366 frames), NOT 1830 (390 frames).
        #expect(fcpxml.contains(#"<keyword start="1440/30s" duration="366/30s" value="Highlight" note="Highlight 1"/>"#))
        // Marker note reflects the clamped window (00:48–01:00), never the unclamped overshoot (00:48–01:03).
        #expect(fcpxml.contains(#"note="Window 00:48–01:00""#))
        #expect(!fcpxml.contains("00:48–01:03"))

        // Also verify a zero-pre-roll cue right at the end (60.19s on 60.2s take -> rounds to frame 1806)
        // shifts start back to frame 1805 so end NEVER exceeds recorded frame 1806!
        let endEdgeCue = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: start.addingTimeInterval(60.19),
            elapsedSeconds: 60.19,
            label: "Edge Highlight",
            window: ShowCueRangeWindow(preRollSeconds: 0, postRollSeconds: 2)
        )
        let edgeTake = ShowTakeSidecar(
            showTitle: "End Edge Test",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(60.2),
            locationTaggingEnabled: false,
            cameras: [],
            markers: [endEdgeCue]
        )
        let edgeFCPXML = FCPXMLTakeExporter.render(edgeTake, fps: 30)
        #expect(edgeFCPXML.contains(#"<marker start="1805/30s" duration="1/30s" value="Highlight: Edge Highlight" note="Window 01:00–01:00"/>"#))
        #expect(edgeFCPXML.contains(#"<keyword start="1805/30s" duration="1/30s" value="Highlight" note="Edge Highlight"/>"#))

        // Between-frame-boundary stop (60.19s at 30 fps = 1805.7 frames) MUST floor to 1805 frames (never 1806).
        let subFrameStopTake = ShowTakeSidecar(
            showTitle: "Sub-Frame Stop Test",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(60.19),
            locationTaggingEnabled: false,
            cameras: [],
            markers: [lateHighlight]
        )
        let subFrameFCPXML = FCPXMLTakeExporter.render(subFrameStopTake, fps: 30)
        #expect(subFrameFCPXML.contains(#"<keyword start="1440/30s" duration="365/30s" value="Highlight" note="Highlight 1"/>"#))

        // Huge malformed range offsets (e.g. 1e20 from corrupted JSON) MUST NOT trap on Int conversion.
        let hugeOffsetCue = ShowCueMarker(
            timestampUTC: start.addingTimeInterval(10.0),
            elapsedSeconds: 10.0,
            label: "Huge Range",
            cueType: .highlight,
            rangeStartOffsetSeconds: 5.0,
            rangeEndOffsetSeconds: 1e20
        )
        let hugeTake = ShowTakeSidecar(
            showTitle: "Huge Offset Guard",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(30.0),
            locationTaggingEnabled: false,
            cameras: [],
            markers: [hugeOffsetCue]
        )
        let hugeFCPXML = FCPXMLTakeExporter.render(hugeTake, fps: 30)
        #expect(hugeFCPXML.contains(#"<keyword start="150/30s" duration="750/30s" value="Highlight" note="Huge Range"/>"#))

        #if os(macOS)
        let doc = try XMLDocument(xmlString: fcpxml, options: [.nodePreserveWhitespace])
        let keywords = try doc.nodes(forXPath: "//sequence/spine/gap/keyword").compactMap { $0 as? XMLElement }
        #expect(keywords.count == 1)
        #expect(keywords[0].attribute(forName: "start")?.stringValue == "1440/30s")
        #expect(keywords[0].attribute(forName: "duration")?.stringValue == "366/30s")

        let edgeDoc = try XMLDocument(xmlString: edgeFCPXML, options: [.nodePreserveWhitespace])
        let edgeMarkers = try edgeDoc.nodes(forXPath: "//sequence/spine/gap/marker").compactMap { $0 as? XMLElement }
        let edgeKeywords = try edgeDoc.nodes(forXPath: "//sequence/spine/gap/keyword").compactMap { $0 as? XMLElement }
        #expect(edgeMarkers.count == 1)
        #expect(edgeMarkers[0].attribute(forName: "start")?.stringValue == "1805/30s")
        #expect(edgeKeywords.count == 1)
        #expect(edgeKeywords[0].attribute(forName: "start")?.stringValue == "1805/30s")
        #expect(edgeKeywords[0].attribute(forName: "duration")?.stringValue == "1/30s")
        #endif
    }

    @Test("Stopped 120p camera is excluded from subsequent Slo-Mo cues and retains its recorded 120p metadata")
    @MainActor
    func stoppedSloMoCameraExcludedAndRecordedFrameRatePreserved() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_800_300_000)
        let clock = CuePadClock(baseDate)
        let camWide = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.111",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camSloMo = KitCamera(
            nickname: "Action 6",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.114",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = CuePadTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camWide, camSloMo])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let sessionWide = try #require(store.sessions[camWide.id])
        let sessionSloMo = try #require(store.sessions[camSloMo.id])
        await sessionWide.connect(explicitHost: "192.168.8.111", allowBLEFallback: false)
        await sessionSloMo.connect(explicitHost: "192.168.8.114", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.111"]?(makeCuePadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.111"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps30))
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps120))

        _ = await store.startAllEligible()
        #expect(store.sloMoCandidateCameraSummary == "Close-up — Action 6 (120p)")

        // Action 6 stops individually mid-take, and operator switches its idle setting to 30p while Wide keeps rolling.
        clock.now = baseDate.addingTimeInterval(20.0)
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps30))

        // Cue pad immediately stops advertising Action 6 as a recording Slo-Mo angle.
        #expect(store.sloMoCandidateCameraSummary == nil)

        // Subsequent Slo-Mo cue MUST NOT recommend Action 6, and MUST preserve Action 6's recorded 120p frameRate.
        clock.now = baseDate.addingTimeInterval(30.0)
        let postStopOutcome = try #require(store.addCueMarkerWithOutcome(type: .sloMo))
        #expect(postStopOutcome.persisted == true)
        #expect(postStopOutcome.marker.note == nil)

        let actionRecord = try #require(store.activeTake?.cameras.first { $0.cameraID == camSloMo.id })
        #expect(actionRecord.frameRate == 120)

        // If Action 6 restarts individually at 30p while Wide keeps rolling, it must NOT be advertised
        // as 120p from the stale historical take record, and the historical record must stay 120p.
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadStatusFrame(recording: true))
        #expect(store.sloMoCandidateCameraSummary == nil)
        let restartedOutcome = try #require(store.addCueMarkerWithOutcome(type: .sloMo))
        #expect(restartedOutcome.marker.note == nil)
        let actionRecordAfterRestart = try #require(store.activeTake?.cameras.first { $0.cameraID == camSloMo.id })
        #expect(actionRecordAfterRestart.frameRate == 120)

        // If a 120p camera receives an unknown/invalid FPS wire code while still recording, live
        // telemetry clears its frameRate to nil — Slo-Mo MUST NOT fall back to the stale 120p rate.
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps120))
        #expect(store.sloMoCandidateCameraSummary == "Close-up — Action 6 (120p)")
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: VideoFrameRate(rawValue: 0xFE)))
        #expect(store.sloMoCandidateCameraSummary == nil)
        let invalidFPSOutcome = try #require(store.addCueMarkerWithOutcome(type: .sloMo))
        #expect(invalidFPSOutcome.marker.note == nil)

        // If a 120p camera disconnects mid-take (recording state resets to .unknown), it MUST NOT be
        // recommended as an active Slo-Mo angle.
        transport.onFrameByHost["192.168.8.114"]?(makeCuePadVideoParamFrame(resolution: .p4K, frameRate: .fps120))
        #expect(store.sloMoCandidateCameraSummary == "Close-up — Action 6 (120p)")
        sessionSloMo.disconnect()
        #expect(store.sloMoCandidateCameraSummary == nil)
        let disconnectedOutcome = try #require(store.addCueMarkerWithOutcome(type: .sloMo))
        #expect(disconnectedOutcome.marker.note == nil)

        sessionWide.disconnect()
    }

    @Test("addCueMarkerWithOutcome surfaces sidecar persistence failures cleanly for HUD warning")
    @MainActor
    func cueMarkerOutcomeSurfacesPersistenceFailure() async throws {
        struct FailingSidecarStore: ShowTakeSidecarPersistence {
            struct WriteFailed: LocalizedError {
                var errorDescription: String? { "Disk full" }
            }
            func save(_ take: ShowTakeSidecar) throws -> URL { throw WriteFailed() }
            func loadAll() throws -> [ShowTakeSidecar] { [] }
            func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }
            func delete(_ take: ShowTakeSidecar) throws {}
        }

        let baseDate = Date(timeIntervalSince1970: 1_800_400_000)
        let clock = CuePadClock(baseDate)
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.121",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = CuePadTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: FailingSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.121", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.121"]?(makeCuePadStatusFrame(recording: false))
        _ = await store.startAllEligible()

        clock.now = baseDate.addingTimeInterval(12.0)
        let outcome = try #require(store.addCueMarkerWithOutcome(type: .highlight))
        #expect(outcome.marker.cueType == .highlight)
        #expect(outcome.persisted == false)
        #expect(outcome.errorMessage?.contains("Disk full") == true)

        session.disconnect()
    }
}
