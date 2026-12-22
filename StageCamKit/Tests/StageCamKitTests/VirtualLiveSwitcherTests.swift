import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

private final class SwitcherTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var wallDate: Date
    private var monotonicSeconds: Double = 50.0

    init(_ startDate: Date = Date(timeIntervalSince1970: 1_801_000_000)) {
        self.wallDate = startDate
    }

    var date: Date {
        get { lock.withLock { wallDate } }
        set { lock.withLock { wallDate = newValue } }
    }

    func advance(seconds: Double) {
        lock.withLock {
            wallDate = wallDate.addingTimeInterval(seconds)
            monotonicSeconds += seconds
        }
    }

    var monotonicNow: @Sendable () -> MonotonicInstant {
        {
            let s = self.lock.withLock { self.monotonicSeconds }
            return MonotonicInstant(.seconds(max(0, s)))
        }
    }
}

@MainActor
private final class SwitcherSpyEndpoint: LiveDirectorCameraEndpoint {
    let cameraID: UUID
    var nickname: String
    var role: String
    var modelName: String
    var linkStatus: CameraLinkStatus
    var linkHealth: LinkHealth
    var recordingState: StageCamKit.RecordingState
    var capabilities: [CameraCapability: CapabilitySupport] = [:]
    var availableOpticalLenses: [OpticalLens] = [.wide1x]
    var activeOpticalLens: OpticalLens? = .wide1x

    init(
        cameraID: UUID = UUID(),
        nickname: String,
        role: String,
        modelName: String,
        linkStatus: CameraLinkStatus = .connected(host: "192.168.8.101"),
        linkHealth: LinkHealth = .good,
        recordingState: StageCamKit.RecordingState = .recording(elapsedSeconds: 5)
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.role = role
        self.modelName = modelName
        self.linkStatus = linkStatus
        self.linkHealth = linkHealth
        self.recordingState = recordingState
    }

    func selectOpticalLens(_ lens: OpticalLens) async -> Bool { false }
}

@MainActor
private final class SwitcherIntegrationHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private(set) var sentFrames: [Duml.Frame] = []
    private var nextSeq: UInt16 = 0xE000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        sentFrames.append(frame)
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 24, receiveErrors: 0, lastDatagramAge: 0.1)
    }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class SwitcherIntegrationTransport: DJIStationTransport {
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var handlesByHost: [String: SwitcherIntegrationHandle] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = SwitcherIntegrationHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeSwitcherStatusFrame(recording: starting))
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

    func stopCommandCount(forHost host: String) -> Int {
        handlesByHost[host]?.sentFrames.filter {
            $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00]
        }.count ?? 0
    }
}

private func makeSwitcherStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = ShootingMode.video.rawValue
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

// MARK: - Test Suite

@Suite("Issue #64 Virtual Live Switcher (Director Mode)", .serialized)
struct VirtualLiveSwitcherTests {
    @Test("CUT, AUTO dissolve, Direct Tap-to-Cut, and multi-step UNDO manage PGM/PVW and cue log cleanly")
    @MainActor
    func cutAutoDirectTapAndMultiStepUndo() throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_000_000)
        let clock = SwitcherTestClock(baseDate)
        let camWide = SwitcherSpyEndpoint(nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3")
        let camClose = SwitcherSpyEndpoint(nickname: "Pocket 4P", role: "Close-Up", modelName: "Osmo Pocket 4 Pro")
        let camSide = SwitcherSpyEndpoint(nickname: "Action 6", role: "Stage Left", modelName: "Osmo Action 6")

        var persistedCues: [LiveDirectorCue] = []
        let director = LiveDirectorService(
            endpointsProvider: { [camWide, camClose, camSide] },
            activeTakeStartProvider: { baseDate },
            onCueLogged: { persistedCues.append($0) },
            onCueRemoved: { id in persistedCues.removeAll { $0.id == id } },
            dateNow: { clock.date },
            monotonicNow: clock.monotonicNow
        )
        let switcher = VirtualLiveSwitcherService(liveDirector: director)

        // Safe defaults: Director Mode OFF, Direct Tap OFF, 0.25s latency offset, 0.5s dissolve.
        #expect(!switcher.isDirectorModeActive)
        #expect(!switcher.directTapToCutEnabled)
        #expect(switcher.previewLatencyOffsetSeconds == 0.25)
        #expect(switcher.autoDissolveDurationSeconds == 0.5)
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(switcher.previewCameraID == camClose.cameraID)
        #expect(!switcher.canUndo)

        // Undo when empty returns .nothingToUndo cleanly.
        #expect(switcher.undoLastCut() == .nothingToUndo)

        // Enable Director Mode — auto-designates wide safety angle without clearing or stopping anything.
        switcher.setDirectorModeActive(true)
        #expect(switcher.isDirectorModeActive)
        #expect(director.safetyWideCameraID == camWide.cameraID)

        // Default pane tap (Direct Tap OFF) stages Preview without logging a cut.
        let stageOutcome = switcher.handlePaneTap(cameraID: camSide.cameraID)
        #expect(stageOutcome == .previewSelected(cameraID: camSide.cameraID))
        #expect(switcher.previewCameraID == camSide.cameraID)
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(persistedCues.isEmpty)

        // 1. CUT at t=10.0s -> latency-compensated to 9.75s, swaps PVW (Side) -> PGM, old PGM (Wide) -> PVW.
        clock.advance(seconds: 10.0)
        let cut1Outcome = switcher.performCut()
        let cue1 = try #require(cut1Outcome.loggedCue)
        #expect(cue1.targetCameraID == camSide.cameraID)
        #expect(cue1.previousProgramCameraID == camWide.cameraID)
        #expect(cue1.effectiveTransitionStyle == .cut)
        #expect(cue1.transitionDurationSeconds == nil)
        #expect(abs(cue1.elapsedSeconds - 9.75) < 1e-6)
        #expect(abs((cue1.rawElapsedSeconds ?? 0) - 10.0) < 1e-6)
        #expect(cue1.latencyOffsetSeconds == 0.25)
        #expect(switcher.programCameraID == camSide.cameraID)
        #expect(switcher.previewCameraID == camWide.cameraID)
        #expect(persistedCues.count == 1)

        // 2. Stage Close-Up on PVW and run AUTO dissolve (1.0s) at t=25.0s -> compensated 24.75s.
        switcher.setAutoDissolveDuration(1.0)
        _ = switcher.selectPreview(camClose.cameraID)
        clock.advance(seconds: 15.0)
        let autoOutcome = switcher.performAuto()
        let cue2 = try #require(autoOutcome.loggedCue)
        #expect(cue2.targetCameraID == camClose.cameraID)
        #expect(cue2.previousProgramCameraID == camSide.cameraID)
        #expect(cue2.effectiveTransitionStyle == .dissolve)
        #expect(cue2.transitionDurationSeconds == 1.0)
        #expect(abs(cue2.elapsedSeconds - 24.75) < 1e-6)
        #expect(switcher.programCameraID == camClose.cameraID)
        #expect(switcher.previewCameraID == camSide.cameraID)
        #expect(persistedCues.count == 2)

        // 3. Direct Tap-to-Cut ON: tapping Wide cuts directly to PGM at t=35.0s -> compensated 34.75s.
        switcher.setDirectTapToCutEnabled(true)
        clock.advance(seconds: 10.0)
        let directOutcome = switcher.handlePaneTap(cameraID: camWide.cameraID)
        let cue3 = try #require(directOutcome.loggedCue)
        #expect(cue3.targetCameraID == camWide.cameraID)
        #expect(cue3.previousProgramCameraID == camClose.cameraID)
        #expect(cue3.effectiveTransitionStyle == .cut)
        #expect(abs(cue3.elapsedSeconds - 34.75) < 1e-6)
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(switcher.previewCameraID == camClose.cameraID)
        #expect(persistedCues.count == 3)

        // Tapping already-on-Program camera does NOT log a duplicate cut.
        let duplicateOutcome = switcher.handlePaneTap(cameraID: camWide.cameraID)
        #expect(duplicateOutcome == .alreadyOnProgram(cameraID: camWide.cameraID))
        #expect(persistedCues.count == 3)

        // Multi-step UNDO restores every prior PGM/PVW state and removes each cue cleanly.
        let undo3 = switcher.undoLastCut()
        #expect(undo3 == .undone(removedCue: cue3, persisted: true))
        #expect(switcher.programCameraID == camClose.cameraID)
        #expect(switcher.previewCameraID == camSide.cameraID)
        #expect(persistedCues.count == 2)
        #expect(director.loggedCues.count == 2)

        let undo2 = switcher.undoLastCut()
        #expect(undo2 == .undone(removedCue: cue2, persisted: true))
        #expect(switcher.programCameraID == camSide.cameraID)
        #expect(switcher.previewCameraID == camClose.cameraID)
        #expect(persistedCues.count == 1)

        let undo1 = switcher.undoLastCut()
        #expect(undo1 == .undone(removedCue: cue1, persisted: true))
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(switcher.previewCameraID == camSide.cameraID)
        #expect(persistedCues.isEmpty)
        #expect(director.loggedCues.isEmpty)
        #expect(!switcher.canUndo)
        #expect(switcher.undoLastCut() == .nothingToUndo)
    }

    @Test("Preview latency offset and take-start clamping never produce negative or out-of-range timestamps")
    @MainActor
    func latencyOffsetClampingAndTakeStartBoundary() throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_010_000)
        let clock = SwitcherTestClock(baseDate)
        let camA = SwitcherSpyEndpoint(nickname: "Cam A", role: "Wide", modelName: "Osmo Pocket 3")
        let camB = SwitcherSpyEndpoint(nickname: "Cam B", role: "Tight", modelName: "Osmo Pocket 4 Pro")

        let director = LiveDirectorService(
            endpointsProvider: { [camA, camB] },
            activeTakeStartProvider: { baseDate },
            dateNow: { clock.date },
            monotonicNow: clock.monotonicNow
        )
        let switcher = VirtualLiveSwitcherService(liveDirector: director)

        // Clamping bounds: negative, excessive, NaN, +/- infinity.
        switcher.setPreviewLatencyOffset(-3.5)
        #expect(switcher.previewLatencyOffsetSeconds == 0.0)

        switcher.setPreviewLatencyOffset(9.9)
        #expect(switcher.previewLatencyOffsetSeconds == 2.0)

        switcher.setPreviewLatencyOffset(.nan)
        #expect(switcher.previewLatencyOffsetSeconds == 0.0)

        switcher.setPreviewLatencyOffset(.infinity)
        #expect(switcher.previewLatencyOffsetSeconds == 2.0)

        switcher.setPreviewLatencyOffset(-.infinity)
        #expect(switcher.previewLatencyOffsetSeconds == 0.0)

        // Dissolve duration clamping bounds.
        switcher.setAutoDissolveDuration(-1.0)
        #expect(switcher.autoDissolveDurationSeconds == 0.1)
        switcher.setAutoDissolveDuration(99.0)
        #expect(switcher.autoDissolveDurationSeconds == 5.0)
        switcher.setAutoDissolveDuration(.nan)
        #expect(switcher.autoDissolveDurationSeconds == VirtualLiveSwitcherService.defaultAutoDissolveDurationSeconds)

        // Cut tapped 0.10s after take start with 0.50s latency offset -> clamped strictly to 0.0s and timestampUTC == takeStart.
        switcher.setPreviewLatencyOffset(0.50)
        clock.advance(seconds: 0.10)
        let earlyCut = try #require(switcher.performCut().loggedCue)
        #expect(earlyCut.elapsedSeconds == 0.0)
        #expect(earlyCut.timestampUTC == baseDate)
        #expect(abs((earlyCut.rawElapsedSeconds ?? -1) - 0.10) < 1e-6)
        #expect(earlyCut.latencyOffsetSeconds == 0.50)

        // Cut tapped when wall clock stepped backward before takeStart -> still clamped strictly to 0.0s.
        clock.date = baseDate.addingTimeInterval(-2.0)
        let skewCut = try #require(switcher.performCut().loggedCue)
        #expect(skewCut.elapsedSeconds == 0.0)
        #expect(skewCut.timestampUTC == baseDate)
    }

    @Test("Backward-compatible show-take.json decoding handles legacy files and unknown transition styles")
    func backwardCompatibleShowTakeJSONDecoding() throws {
        let legacyJSON = """
        {
          "cameras": [],
          "directorCues": [
            {
              "elapsedSeconds": 12.5,
              "id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
              "isWideSafetyFallback": false,
              "reason": "Legacy director cue",
              "targetAngleName": "Wide — Pocket 3",
              "targetCameraID": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
              "timestampUTC": "2026-12-22T20:00:12.500Z"
            },
            {
              "elapsedSeconds": 20.0,
              "id": "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
              "reason": "Forward compat",
              "targetAngleName": "Close — Pocket 4P",
              "targetCameraID": "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
              "timestampUTC": "2026-12-22T20:00:20.000Z",
              "transitionStyle": "futureWipeTransition"
            }
          ],
          "id": "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
          "locationTaggingEnabled": false,
          "locationTrack": [],
          "markers": [],
          "schemaVersion": 1,
          "showTitle": "Legacy Switcher Test",
          "startedAtUTC": "2026-12-22T20:00:00.000Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Bad date")
        }

        let decoded = try decoder.decode(ShowTakeSidecar.self, from: Data(legacyJSON.utf8))
        let cues = try #require(decoded.directorCues)
        #expect(cues.count == 2)
        #expect(cues[0].transitionStyle == nil)
        #expect(cues[0].effectiveTransitionStyle == .cut)
        #expect(cues[0].transitionDurationSeconds == nil)
        #expect(cues[0].latencyOffsetSeconds == nil)
        #expect(cues[1].transitionStyle == nil)
        #expect(cues[1].effectiveTransitionStyle == .cut)
    }

    @Test("FCPXMLTakeExporter exports editable FCPXML v1.11 multicam timeline with all ISO angles, continuous master audio, dissolves, and typed cues")
    func fcpxmlTakeExporterMulticamTimeline() throws {
        let start = Date(timeIntervalSince1970: 1_801_020_000)
        let wideID = UUID()
        let closeID = UUID()
        let zoomID = UUID()

        let take = ShowTakeSidecar(
            showTitle: "Orchestra & Jazz <Live>",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(60.0),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(cameraID: wideID, nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3", frameRate: 30, confirmedStart: true, confirmedStop: true),
                TakeCameraRecord(cameraID: closeID, nickname: "Pocket 4P", role: "Close-Up", modelName: "Osmo Pocket 4 Pro", frameRate: 30, confirmedStart: true, confirmedStop: true),
                TakeCameraRecord(cameraID: zoomID, nickname: "Zoom H4", role: "Master Audio", modelName: "Zoom H4essential", frameRate: 30, confirmedStart: true, confirmedStop: true),
            ],
            markers: [
                ShowCueMarker.makeTyped(type: .segment, timestampUTC: start.addingTimeInterval(5.0), elapsedSeconds: 5.0, label: "Act I"),
                ShowCueMarker.makeTyped(type: .highlight, timestampUTC: start.addingTimeInterval(18.0), elapsedSeconds: 18.0, label: "Highlight 1"),
                ShowCueMarker.makeTyped(type: .badTake, timestampUTC: start.addingTimeInterval(45.0), elapsedSeconds: 45.0, label: "Mic Pop"),
            ],
            directorCues: [
                LiveDirectorCue(
                    timestampUTC: start.addingTimeInterval(15.0),
                    elapsedSeconds: 15.0,
                    targetCameraID: closeID,
                    targetAngleName: "Close-Up — Pocket 4P",
                    reason: "Live CUT",
                    transitionStyle: .cut,
                    latencyOffsetSeconds: 0.25,
                    previousProgramCameraID: wideID
                ),
                LiveDirectorCue(
                    timestampUTC: start.addingTimeInterval(35.0),
                    elapsedSeconds: 35.0,
                    targetCameraID: wideID,
                    targetAngleName: "Wide — Pocket 3",
                    reason: "Live AUTO dissolve",
                    transitionStyle: .dissolve,
                    transitionDurationSeconds: 1.0,
                    latencyOffsetSeconds: 0.25,
                    previousProgramCameraID: closeID
                ),
            ]
        )

        let xml = FCPXMLTakeExporter.render(take, fps: 30)
        #expect(xml.contains(#"<fcpxml version="1.11">"#))
        #expect(xml.contains(#"<effect id="r2" name="Cross Dissolve""#))
        #expect(xml.contains("<multicam"))
        #expect(xml.contains("<mc-clip"))
        #expect(xml.contains("<transition name=\"Cross Dissolve\""))

        #if os(macOS)
        let doc = try XMLDocument(xmlString: xml, options: [.nodePreserveWhitespace])
        let root = try #require(doc.rootElement())
        #expect(root.name == "fcpxml")
        #expect(root.attribute(forName: "version")?.stringValue == "1.11")

        // All 3 ISO angles intact inside <multicam>.
        let mcAngles = try doc.nodes(forXPath: "/fcpxml/resources/media/multicam/mc-angle").compactMap { $0 as? XMLElement }
        #expect(mcAngles.count == 3)

        // 3 contiguous <mc-clip> segments on <spine>: [0..15s Wide], [15..35s Close-Up], [35..60s Wide].
        let mcClips = try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/mc-clip").compactMap { $0 as? XMLElement }
        #expect(mcClips.count == 3)
        #expect(mcClips[0].attribute(forName: "offset")?.stringValue == "0s")
        #expect(mcClips[0].attribute(forName: "duration")?.stringValue == "450/30s")
        #expect(mcClips[1].attribute(forName: "offset")?.stringValue == "450/30s")
        #expect(mcClips[1].attribute(forName: "duration")?.stringValue == "600/30s")
        #expect(mcClips[2].attribute(forName: "offset")?.stringValue == "1050/30s")
        #expect(mcClips[2].attribute(forName: "duration")?.stringValue == "750/30s")

        // Continuous master audio (Zoom H4 = angle-03) on EVERY <mc-clip> segment!
        for clip in mcClips {
            let audioSources = clip.elements(forName: "mc-source").filter {
                let enable = $0.attribute(forName: "srcEnable")?.stringValue
                return enable == "audio" || enable == "all"
            }
            #expect(audioSources.count == 1)
            #expect(audioSources[0].attribute(forName: "angleID")?.stringValue == "angle-03")
        }

        // Video angles switch Wide (angle-01) -> Close-Up (angle-02) -> Wide (angle-01).
        let videoAngles: [String] = mcClips.compactMap { clip in
            clip.elements(forName: "mc-source").first {
                let enable = $0.attribute(forName: "srcEnable")?.stringValue
                return enable == "video" || enable == "all"
            }?.attribute(forName: "angleID")?.stringValue
        }
        #expect(videoAngles == ["angle-01", "angle-02", "angle-01"])

        // Cross Dissolve <transition> at 35s (frame 1050) with 1.0s = 30f -> offset 1035/30s, duration 30/30s.
        let transitions = try doc.nodes(forXPath: "/fcpxml/library/event/project/sequence/spine/transition").compactMap { $0 as? XMLElement }
        #expect(transitions.count == 1)
        #expect(transitions[0].attribute(forName: "offset")?.stringValue == "1035/30s")
        #expect(transitions[0].attribute(forName: "duration")?.stringValue == "30/30s")
        let filterVideo = try #require(transitions[0].elements(forName: "filter-video").first)
        #expect(filterVideo.attribute(forName: "ref")?.stringValue == "r2")

        // Typed cues preserved: Segment chapter-marker in clip 0, Highlight keyword split cleanly across
        // clip 0 ([8s..15s]) and clip 1 ([15s..23s]), Bad Take to-do marker in clip 2!
        let chapters = try doc.nodes(forXPath: "//spine/mc-clip/chapter-marker").compactMap { $0 as? XMLElement }
        #expect(chapters.count == 1)
        #expect(chapters[0].attribute(forName: "value")?.stringValue == "Segment: Act I")

        let highlightKeywords = try doc.nodes(forXPath: "//spine/mc-clip/keyword[@value='Highlight']").compactMap { $0 as? XMLElement }
        #expect(highlightKeywords.count == 2)
        #expect(highlightKeywords[0].attribute(forName: "start")?.stringValue == "240/30s")
        #expect(highlightKeywords[0].attribute(forName: "duration")?.stringValue == "210/30s")
        #expect(highlightKeywords[1].attribute(forName: "start")?.stringValue == "450/30s")
        #expect(highlightKeywords[1].attribute(forName: "duration")?.stringValue == "240/30s")

        let badTakeMarkers = try doc.nodes(forXPath: "//spine/mc-clip/marker[@completed='0']").compactMap { $0 as? XMLElement }
        #expect(badTakeMarkers.count == 1)
        #expect(badTakeMarkers[0].attribute(forName: "value")?.stringValue == "Bad Take: Mic Pop")
        #endif
    }

    @Test("Hard safety invariants: Director Mode never stops recording, preserves wide safety lock, and never interrupts rolling takes on toggle/undo/close")
    @MainActor
    func hardSafetyInvariantsEndToEnd() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_030_000)
        let clock = SwitcherTestClock(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-switcher-safety-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let wideCam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let closeCam = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-Up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = SwitcherIntegrationTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [wideCam, closeCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            dateNow: { clock.date },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let wideSession = try #require(store.sessions[wideCam.id])
        let closeSession = try #require(store.sessions[closeCam.id])
        await wideSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await closeSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSwitcherStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeSwitcherStatusFrame(recording: false))

        // Start recording on both cameras.
        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs.count == 2)
        let initialWideEpoch = wideSession.recordingEpoch
        let initialCloseEpoch = closeSession.recordingEpoch

        // Enable Director Mode while rolling -> wide safety angle designated & preserved.
        store.setWoodstockPreviewActive(true)
        store.virtualSwitcher.setDirectorModeActive(true)
        #expect(store.liveDirector.safetyWideCameraID == wideCam.id)

        // Log a CUT + an AUTO dissolve + a live MARK + an UNDO + toggle Director Mode off/on + close Woodstock.
        clock.advance(seconds: 8.0)
        let cut1 = store.virtualSwitcher.performCut()
        #expect(cut1.isSwitched)

        clock.advance(seconds: 6.0)
        let markResult = try #require(store.addCueMarkerWithOutcome(type: .mark))
        #expect(markResult.persisted)

        clock.advance(seconds: 6.0)
        let auto1 = store.virtualSwitcher.performAuto(durationSeconds: 0.75)
        #expect(auto1.isSwitched)

        // Undo the AUTO dissolve and verify disk sidecar updated atomically!
        let undoResult = store.virtualSwitcher.undoLastCut()
        #expect(undoResult == .undone(removedCue: try #require(auto1.loggedCue), persisted: true))
        let diskTakeAfterUndo = try #require(try fileStore.loadAll().first)
        #expect(diskTakeAfterUndo.directorCues?.count == 1)

        // Engage Wide Safety Lock: cutting away to Close-Up MUST be strictly blocked!
        #expect(store.virtualSwitcher.setSafetyLockEngaged(true))
        #expect(store.liveDirector.isSafetyLockEngaged)
        #expect(store.liveDirector.safetyWideCameraID == wideCam.id)
        let blockedCut = store.virtualSwitcher.cutDirectly(to: closeCam.id)
        #expect(blockedCut == .blocked(.safetyLockEngaged))

        // Toggling Director Mode off and closing Woodstock preview MUST preserve wide safety lock
        // and NEVER stop, interrupt, or bump recording epochs on any camera!
        store.virtualSwitcher.setDirectorModeActive(false)
        store.setWoodstockPreviewActive(false)

        #expect(store.liveDirector.safetyWideCameraID == wideCam.id)
        #expect(store.liveDirector.isSafetyLockEngaged)
        #expect(transport.stopCommandCount(forHost: "192.168.8.101") == 0)
        #expect(transport.stopCommandCount(forHost: "192.168.8.102") == 0)
        #expect(wideSession.telemetry.recording.isConfirmedRecording)
        #expect(closeSession.telemetry.recording.isConfirmedRecording)
        #expect(wideSession.recordingEpoch == initialWideEpoch)
        #expect(closeSession.recordingEpoch == initialCloseEpoch)

        // Clean explicit operator Stop All finalizes the take with persisted switcher cut & multicam FCPXML.
        clock.advance(seconds: 10.0)
        let stopPlan = store.prepareStopAll()
        _ = await store.confirmStopAll(stopPlan)

        let finalized = try #require(try fileStore.loadAll().first)
        let fcpxmlURL = fileStore.takeDirectory(for: finalized).appendingPathComponent("take.fcpxml")
        let fcpxml = try String(contentsOf: fcpxmlURL, encoding: .utf8)
        #expect(fcpxml.contains("<multicam"))
        #expect(fcpxml.contains("<mc-clip"))

        wideSession.disconnect()
        closeSession.disconnect()
    }

    @Test("Switcher enforces director guardrails, preserves matching PVW, logs safety-lock return, and rejects unhealthy safety lock")
    @MainActor
    func switcherGuardrailsMatchingPreviewAndSafetyLockOutcomes() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_040_000)
        let clock = SwitcherTestClock(baseDate)
        let camWide = SwitcherSpyEndpoint(nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3")
        let camClose = SwitcherSpyEndpoint(nickname: "Pocket 4P", role: "Close-Up", modelName: "Osmo Pocket 4 Pro")
        let camThird = SwitcherSpyEndpoint(nickname: "Action 6", role: "Stage", modelName: "Osmo Action 6")

        var persistedCues: [LiveDirectorCue] = []
        let director = LiveDirectorService(
            guardrails: LiveDirectorGuardrails(
                minimumDwellSeconds: 2.0,
                requireTargetRecordingWhenTakeActive: true
            ),
            endpointsProvider: { [camWide, camClose, camThird] },
            activeTakeStartProvider: { baseDate },
            onCueLogged: { persistedCues.append($0) },
            onCueRemoved: { id in persistedCues.removeAll { $0.id == id } },
            dateNow: { clock.date },
            monotonicNow: clock.monotonicNow
        )
        let switcher = VirtualLiveSwitcherService(liveDirector: director)
        switcher.setDirectorModeActive(true)

        // 1. Selecting Program on Preview MUST keep Preview == Program and block CUT/AUTO instead of jumping to a third camera.
        _ = switcher.selectPreview(camWide.cameraID)
        #expect(switcher.previewCameraID == camWide.cameraID)
        #expect(switcher.performCut() == .alreadyOnProgram(cameraID: camWide.cameraID))
        #expect(switcher.performAuto() == .alreadyOnProgram(cameraID: camWide.cameraID))
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(persistedCues.isEmpty)

        // 2. Guardrails block offline, unknown-state, degraded, and stopped targets during an active take.
        camClose.linkStatus = .disconnected
        #expect(switcher.cutDirectly(to: camClose.cameraID) == .blocked(.targetOffline))

        camClose.linkStatus = .connected(host: "192.168.8.102")
        camClose.recordingState = .unknown
        #expect(switcher.cutDirectly(to: camClose.cameraID) == .blocked(.targetRecordingStateUnknown))

        camClose.recordingState = .stopped
        #expect(switcher.cutDirectly(to: camClose.cameraID) == .blocked(.targetNotRecording))

        camClose.recordingState = .recording(elapsedSeconds: 5)
        camClose.linkHealth = .degraded
        #expect(switcher.cutDirectly(to: camClose.cameraID) == .blocked(.targetLinkUnhealthy))

        // 3. Valid cut to healthy Close-Up succeeds; engaging safety lock while director wasn't active logs the return-to-Wide cue!
        camClose.linkHealth = .good
        clock.advance(seconds: 5.0)
        #expect(switcher.cutDirectly(to: camClose.cameraID).isSwitched)
        #expect(switcher.programCameraID == camClose.cameraID)
        #expect(persistedCues.count == 1)

        // Dwell guardrail blocks immediate non-safety cut within minimumDwellSeconds.
        let dwellBlocked = switcher.cutDirectly(to: camThird.cameraID)
        let isDwellBlock: Bool = {
            if case .blocked(.dwellTimeNotElapsed) = dwellBlocked { return true }
            return false
        }()
        #expect(isDwellBlock)

        // First safety lock while director was inactive activates AND logs return-to-Wide cue.
        clock.advance(seconds: 3.0)
        #expect(!director.isActive)
        #expect(switcher.setSafetyLockEngaged(true))
        #expect(switcher.programCameraID == camWide.cameraID)
        #expect(persistedCues.count == 2)
        #expect(persistedCues.last?.targetCameraID == camWide.cameraID)
        #expect(persistedCues.last?.isWideSafetyFallback == true)

        // 4. Release lock, cut to Close-Up via LiveDirectorSheet (direct LiveDirectorService call),
        // then verify reconcileCameras() syncs Program with LiveDirectorService.
        #expect(switcher.setSafetyLockEngaged(false))
        clock.advance(seconds: 3.0)
        let sheetCut = await director.requestAngleSwitch(to: camClose.cameraID, reason: "Sheet cut")
        #expect(sheetCut.didSwitch)
        switcher.reconcileCameras()
        #expect(switcher.programCameraID == camClose.cameraID)

        // 5. If Wide goes offline while director is active, engaging safety lock MUST fail without switching Program to Wide.
        camWide.linkStatus = .disconnected
        #expect(!switcher.setSafetyLockEngaged(true))
        #expect(switcher.programCameraID == camClose.cameraID)
    }

    @Test("Individually started take anchors take start before first cut and resets previous take undo history")
    @MainActor
    func individuallyStartedTakeAnchorsTimingAndResetsUndoHistory() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_050_000)
        let clock = SwitcherTestClock(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-switcher-adhoc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let wideCam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let closeCam = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-Up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let transport = SwitcherIntegrationTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [wideCam, closeCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            dateNow: { clock.date },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let wideSession = try #require(store.sessions[wideCam.id])
        let closeSession = try #require(store.sessions[closeCam.id])
        await wideSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await closeSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        // Simulate cameras already recording individually for 30s without Start All (activeTake == nil).
        func makeElapsedStatusFrame(elapsedSeconds: UInt16) -> Duml.Frame {
            var payload = [UInt8](repeating: 0, count: 58)
            payload[0] = 0x81
            payload[29] = UInt8(elapsedSeconds & 0xFF)
            payload[30] = UInt8((elapsedSeconds >> 8) & 0xFF)
            payload[57] = ShootingMode.video.rawValue
            return Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 9,
                flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
            )
        }

        // First, log a rehearsal/prior cut before take starts so undoStack is non-empty.
        transport.onFrameByHost["192.168.8.101"]?(makeSwitcherStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeSwitcherStatusFrame(recording: false))
        #expect(store.virtualSwitcher.cutDirectly(to: closeCam.id).isSwitched)
        #expect(store.virtualSwitcher.undoStack.count == 1)

        // Now cameras roll individually for 30s; activeTake is still nil.
        clock.advance(seconds: 30.0)
        transport.onFrameByHost["192.168.8.101"]?(makeElapsedStatusFrame(elapsedSeconds: 30))
        transport.onFrameByHost["192.168.8.102"]?(makeElapsedStatusFrame(elapsedSeconds: 30))
        #expect(store.activeTake == nil)

        // First cut on the individually started take MUST anchor take start 30s earlier -> 29.75s (NOT 0.0s),
        // AND reset old undo history so only this take's cut is undoable!
        let firstTakeCut = try #require(store.virtualSwitcher.cutDirectly(to: wideCam.id).loggedCue)
        #expect(abs(firstTakeCut.elapsedSeconds - 29.75) < 1e-6)
        #expect(store.virtualSwitcher.undoStack.count == 1)

        // Undoing once reverts this take's cut; a second undo returns .nothingToUndo.
        let undo1 = store.virtualSwitcher.undoLastCut()
        #expect(undo1 == .undone(removedCue: firstTakeCut, persisted: true))
        #expect(store.virtualSwitcher.undoLastCut() == .nothingToUndo)

        wideSession.disconnect()
        closeSession.disconnect()
    }

    @Test("Consecutive AUTO dissolves on short segments are strictly bounded without overlapping in FCPXMLTakeExporter")
    func consecutiveDissolvesNeverOverlapInFCPXMLTakeExporter() throws {
        let start = Date(timeIntervalSince1970: 1_801_060_000)
        let camA = UUID()
        let camB = UUID()

        // Two 1.0s dissolves separated by 10 frames (1/3 s at 30 fps): frames 60 and 70.
        let take = ShowTakeSidecar(
            showTitle: "Rapid Dissolve Test",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(10.0),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(cameraID: camA, nickname: "Cam A", role: "Wide", modelName: "Osmo Pocket 3", frameRate: 30, confirmedStart: true, confirmedStop: true),
                TakeCameraRecord(cameraID: camB, nickname: "Cam B", role: "Tight", modelName: "Osmo Pocket 4 Pro", frameRate: 30, confirmedStart: true, confirmedStop: true),
            ],
            directorCues: [
                LiveDirectorCue(timestampUTC: start.addingTimeInterval(2.0), elapsedSeconds: 2.0, targetCameraID: camB, targetAngleName: "Tight — Cam B", reason: "Dissolve 1", transitionStyle: .dissolve, transitionDurationSeconds: 1.0, previousProgramCameraID: camA),
                LiveDirectorCue(timestampUTC: start.addingTimeInterval(70.0 / 30.0), elapsedSeconds: 70.0 / 30.0, targetCameraID: camA, targetAngleName: "Wide — Cam A", reason: "Dissolve 2", transitionStyle: .dissolve, transitionDurationSeconds: 1.0, previousProgramCameraID: camB),
            ]
        )

        let xml = FCPXMLTakeExporter.render(take, fps: 30)
        #if os(macOS)
        let doc = try XMLDocument(xmlString: xml, options: [.nodePreserveWhitespace])
        let transitions = try doc.nodes(forXPath: "//spine/transition").compactMap { $0 as? XMLElement }
        #expect(transitions.count == 2)

        func parseFrames(_ str: String?) -> Int? {
            guard let str, str.hasSuffix("/30s") else { return nil }
            return Int(str.dropLast(4))
        }
        let t1Off = try #require(parseFrames(transitions[0].attribute(forName: "offset")?.stringValue))
        let t1Dur = try #require(parseFrames(transitions[0].attribute(forName: "duration")?.stringValue))
        let t2Off = try #require(parseFrames(transitions[1].attribute(forName: "offset")?.stringValue))
        let t2Dur = try #require(parseFrames(transitions[1].attribute(forName: "duration")?.stringValue))

        // First transition ends at or before second transition begins (zero overlap!).
        #expect(t1Off + t1Dur <= t2Off)
        #expect(t1Dur == 10)
        #expect(t2Dur == 10)
        #endif
    }

    @Test("Switcher undo refuses to override a newer LiveDirectorSheet cut, and ad-hoc takes preserve per-camera start offsets and detect full restarts")
    @MainActor
    func undoInvalidationAfterSheetCutAndPerCameraAdHocOffsets() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_070_000)
        let clock = SwitcherTestClock(baseDate)
        let camWide = SwitcherSpyEndpoint(nickname: "Pocket 3", role: "Wide", modelName: "Osmo Pocket 3")
        let camClose = SwitcherSpyEndpoint(nickname: "Pocket 4P", role: "Close-Up", modelName: "Osmo Pocket 4 Pro")
        let camSide = SwitcherSpyEndpoint(nickname: "Action 6", role: "Stage", modelName: "Osmo Action 6")

        let director = LiveDirectorService(
            endpointsProvider: { [camWide, camClose, camSide] },
            activeTakeStartProvider: { baseDate },
            dateNow: { clock.date },
            monotonicNow: clock.monotonicNow
        )
        let switcher = VirtualLiveSwitcherService(liveDirector: director)
        #expect(director.activate() == nil)
        switcher.setDirectorModeActive(true)

        // Switcher cuts Wide -> Close.
        clock.advance(seconds: 5.0)
        #expect(switcher.cutDirectly(to: camClose.cameraID).isSwitched)
        #expect(switcher.canUndo)

        // Newer cut made via LiveDirectorSheet (Close -> Side).
        clock.advance(seconds: 5.0)
        let sheetOutcome = await director.requestAngleSwitch(to: camSide.cameraID, reason: "Sheet override")
        #expect(sheetOutcome.didSwitch)
        #expect(!switcher.canUndo)

        // Switcher undo MUST NOT remove the older Close cue or revert behind Side!
        #expect(switcher.undoLastCut() == .nothingToUndo)
        #expect(switcher.programCameraID == camSide.cameraID)
        #expect(director.loggedCues.count == 2)

        // Ad-hoc take with staggered individual camera start times (30s and 10s) preserves both camera offsets.
        let wideKit = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let closeKit = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-Up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = SwitcherIntegrationTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [wideKit, closeKit])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            dateNow: { clock.date },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let wideSession = try #require(store.sessions[wideKit.id])
        let closeSession = try #require(store.sessions[closeKit.id])
        await wideSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await closeSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        func statusFrame(recording: Bool, elapsed: UInt16) -> Duml.Frame {
            var payload = [UInt8](repeating: 0, count: 58)
            payload[0] = recording ? 0x81 : 0x01
            payload[29] = UInt8(elapsed & 0xFF)
            payload[30] = UInt8((elapsed >> 8) & 0xFF)
            payload[57] = ShootingMode.video.rawValue
            return Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 3,
                flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
            )
        }

        // Wide started 30s ago, Close started 10s ago.
        transport.onFrameByHost["192.168.8.101"]?(statusFrame(recording: true, elapsed: 30))
        transport.onFrameByHost["192.168.8.102"]?(statusFrame(recording: true, elapsed: 10))
        let cut1 = try #require(store.virtualSwitcher.cutDirectly(to: closeKit.id).loggedCue)
        #expect(abs(cut1.elapsedSeconds - 29.75) < 1e-6)
        let firstTake = try #require(store.activeTake)
        let wideRec = try #require(firstTake.cameras.first { $0.cameraID == wideKit.id })
        let closeRec = try #require(firstTake.cameras.first { $0.cameraID == closeKit.id })
        let wideStart = try #require(wideRec.startedAtUTC)
        let closeStart = try #require(closeRec.startedAtUTC)
        let startDelta = closeStart.timeIntervalSince(wideStart)
        #expect(abs(startDelta - 20.0) < 1e-6)

        // Both cameras stop and restart individually -> next cut MUST start a brand-new take & reset undo!
        clock.advance(seconds: 15.0)
        transport.onFrameByHost["192.168.8.101"]?(statusFrame(recording: false, elapsed: 0))
        transport.onFrameByHost["192.168.8.102"]?(statusFrame(recording: false, elapsed: 0))
        clock.advance(seconds: 5.0)
        transport.onFrameByHost["192.168.8.101"]?(statusFrame(recording: true, elapsed: 5))
        transport.onFrameByHost["192.168.8.102"]?(statusFrame(recording: true, elapsed: 5))

        let cut2 = try #require(store.virtualSwitcher.cutDirectly(to: wideKit.id).loggedCue)
        let secondTake = try #require(store.activeTake)
        #expect(secondTake.id != firstTake.id)
        #expect(abs(cut2.elapsedSeconds - 4.75) < 1e-6)
        #expect(store.virtualSwitcher.undoStack.count == 1)

        wideSession.disconnect()
        closeSession.disconnect()
    }
}
