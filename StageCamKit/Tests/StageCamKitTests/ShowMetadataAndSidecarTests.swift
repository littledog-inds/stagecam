import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(AVFoundation) && canImport(CoreVideo)
import AVFoundation
import CoreVideo
#endif
@testable import StageCamKit

@MainActor
private final class SpyLocationProvider: LocationTaggingProvider {
    var latestSample: LocationSample?
    private(set) var isActive = false
    private(set) var enableCalls: [Bool] = []
    var onSample: (@MainActor (LocationSample) -> Void)?

    init(sample: LocationSample? = nil) {
        self.latestSample = sample
    }

    func setEnabled(_ enabled: Bool) {
        isActive = enabled
        enableCalls.append(enabled)
    }

    func emit(_ sample: LocationSample) {
        latestSample = sample
        onSample?(sample)
    }
}

@MainActor
private final class MetadataTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xC000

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
private final class MetadataTestTransport: DJIStationTransport {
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
        let handle = MetadataTestHandle(host: host)
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeMetaStatusFrame(recording: starting))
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

private func makeMetaStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private final class MutableTestClock: @unchecked Sendable {
    var now: Date
    init(_ initial: Date) { self.now = initial }
}

@Suite("Issue #12 Show Metadata, Live Cue Markers & Opt-In GPS Sidecars", .serialized)
struct ShowMetadataAndSidecarTests {
    @Test("Location tagging defaults to OFF and strips all GPS data from sidecars, GPX, and video metadata")
    @MainActor
    func optInPrivacyGateBlocksGPSWhenDisabled() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_797_900_000)
        let clock = MutableTestClock(baseDate)
        let fix = try #require(LocationSample(
            timestampUTC: baseDate,
            latitude: 37.33182,
            longitude: -122.03118,
            altitudeMeters: 15.0
        ))
        let spyLocation = SpyLocationProvider(sample: fix)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-meta-priv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = MetadataTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            locationProvider: spyLocation,
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Default preference is strictly OFF; provider must NEVER be enabled.
        #expect(store.kit.preferences.locationTaggingEnabled == false)
        #expect(spyLocation.enableCalls.isEmpty)
        #expect(!spyLocation.isActive)

        let session = store.sessions[cam.id]!
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeMetaStatusFrame(recording: false))

        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs == [cam.id])

        // Even if a stray GPS fix arrives, disabled opt-in must ignore it completely.
        spyLocation.emit(fix)
        clock.now = baseDate.addingTimeInterval(42.5)
        let marker = store.addCueMarker(label: "Solo & Encore <1>")
        #expect(marker?.elapsedSeconds == 42.5)

        clock.now = baseDate.addingTimeInterval(120.0)
        let plan = store.prepareStopAll()
        _ = await store.confirmStopAll(plan)

        #expect(store.activeTake == nil)
        let savedTakes = try fileStore.loadAll()
        #expect(savedTakes.count == 1)
        let saved = savedTakes[0]
        #expect(saved.locationTaggingEnabled == false)
        #expect(saved.startLocation == nil)
        #expect(saved.locationTrack.isEmpty)
        #expect(saved.markers.count == 1)
        #expect(saved.markers[0].label == "Solo & Encore <1>")
        #expect(saved.cameras.count == 1)
        #expect(saved.cameras[0].role == "Wide")
        #expect(saved.cameras[0].confirmedStart)
        #expect(saved.cameras[0].confirmedStop)

        // GPX must NOT be generated or written on disk when disabled.
        #expect(GPXTrackExporter.render(saved) == nil)
        let exportedFiles = fileStore.exportURLs(for: saved).map(\.lastPathComponent)
        #expect(exportedFiles.contains("show-take.json"))
        #expect(exportedFiles.contains("take.fcpxml"))
        #expect(!exportedFiles.contains("track.gpx"))

        // Fractional-second UTC timestamp survives JSON encode/decode round-trip cleanly.
        let reloadedMarkerTime = saved.markers[0].timestampUTC.timeIntervalSince1970
        #expect(abs(reloadedMarkerTime - baseDate.addingTimeInterval(42.5).timeIntervalSince1970) < 0.005)

        // Active (unstopped) take FCPXML timeline must still extend past its cue marker frame!
        var activeUnstopped = saved
        activeUnstopped.stoppedAtUTC = nil
        let activeFCPXML = FCPXMLTakeExporter.render(activeUnstopped, fps: 30)
        #expect(activeFCPXML.contains(#"duration="1290/30s""#))

        // FCPXML escapes XML characters cleanly and carries the cue marker at 42.5s * 30 = 1275/30s.
        let fcpxml = FCPXMLTakeExporter.render(saved, fps: 30)
        #expect(fcpxml.contains("Solo &amp; Encore &lt;1&gt;"))
        #expect(fcpxml.contains(#"start="1275/30s""#))
        #expect(!fcpxml.contains("GPS "))

        // Video metadata injector must emit ZERO location atom when disabled.
        #if canImport(AVFoundation)
        let atoms = LosslessVideoMetadataInjector.makeMetadataItems(take: saved, camera: saved.cameras[0])
        #expect(!atoms.contains(where: { $0.identifier == .commonIdentifierLocation }))
        #endif

        session.disconnect()
    }

    @Test("Opt-in GPS records track, writes GPX 1.1 + FCPXML, and strips GPS if toggled off mid-take")
    @MainActor
    func optInLocationCaptureAndSidecarExport() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_797_901_000)
        let clock = MutableTestClock(baseDate)
        let fix1 = try #require(LocationSample(
            timestampUTC: baseDate,
            latitude: 41.8781,
            longitude: -87.6298,
            altitudeMeters: 181.5,
            speedMetersPerSecond: 0.2,
            courseDegrees: 90.0
        ))
        let fix2 = try #require(LocationSample(
            timestampUTC: baseDate.addingTimeInterval(30),
            latitude: 41.8782,
            longitude: -87.6299,
            altitudeMeters: 182.0
        ))
        let spyLocation = SpyLocationProvider(sample: fix1)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-meta-optin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)

        let cam = KitCamera(
            nickname: "Action 6",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.104",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = MetadataTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            locationProvider: spyLocation,
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.updatePreferences { prefs in
            prefs.showTitle = "Winter Recital & Showcase"
            prefs.locationTaggingEnabled = true
        })
        #expect(spyLocation.enableCalls == [true])

        let session = store.sessions[cam.id]!
        await session.connect(explicitHost: "192.168.8.104", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.104"]?(makeMetaStatusFrame(recording: false))

        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(30)
        spyLocation.emit(fix2)
        _ = store.addCueMarker(label: "Act I Finale", note: "Brass & strings")

        clock.now = baseDate.addingTimeInterval(90)
        let plan = store.prepareStopAll()
        _ = await store.confirmStopAll(plan)

        let saved = try #require(try fileStore.loadAll().first)
        #expect(saved.showTitle == "Winter Recital & Showcase")
        #expect(saved.locationTaggingEnabled == true)
        #expect(saved.startLocation == fix1)
        #expect(saved.locationTrack.count >= 2)

        let gpx = try #require(GPXTrackExporter.render(saved))
        #expect(gpx.contains("Winter Recital &amp; Showcase"))
        #expect(gpx.contains(#"xmlns:stagecam="https://stagecam.littledog-inds.org/gpx/1""#))
        #expect(gpx.contains("<stagecam:speed>0.200</stagecam:speed>"))
        #expect(gpx.contains("<stagecam:course>90.00</stagecam:course>"))
        #expect(gpx.contains("<wpt lat=\"41.8782000\" lon=\"-87.6299000\">"))
        #expect(gpx.contains("<name>Act I Finale</name>"))
        #expect(gpx.contains("<desc>Brass &amp; strings</desc>"))
        #expect(gpx.contains("<trkpt lat=\"41.8781000\" lon=\"-87.6298000\">"))
        #expect(fileStore.exportURLs(for: saved).map(\.lastPathComponent).contains("track.gpx"))
        #expect(fix1.iso6709String == "+41.878100-087.629800+181.5/")
        // FCPXML never embeds GPS coordinates.
        #expect(!FCPXMLTakeExporter.render(saved).contains("GPS "))

        // Mid-take opt-out: start a second take with GPS enabled, verify track.gpx exists, then
        // toggle GPS OFF mid-take and verify track.gpx is deleted and stripped from activeTake.
        clock.now = baseDate.addingTimeInterval(200)
        let fix3 = try #require(LocationSample(timestampUTC: clock.now, latitude: 41.88, longitude: -87.63))
        spyLocation.latestSample = fix3
        _ = await store.startAllEligible()
        let activeWithGPS = try #require(store.activeTake)
        #expect(activeWithGPS.startLocation == fix3)
        #expect(fileStore.exportURLs(for: activeWithGPS).map(\.lastPathComponent).contains("track.gpx"))

        #expect(store.updatePreferences { prefs in prefs.locationTaggingEnabled = false })
        let activeAfterOptOut = try #require(store.activeTake)
        #expect(activeAfterOptOut.locationTaggingEnabled == false)
        #expect(activeAfterOptOut.startLocation == nil)
        #expect(activeAfterOptOut.locationTrack.isEmpty)
        #expect(!fileStore.exportURLs(for: activeAfterOptOut).map(\.lastPathComponent).contains("track.gpx"))
        let plan2 = store.prepareStopAll()
        _ = await store.confirmStopAll(plan2)

        // Legacy ShowKit JSON without showTitle/locationTaggingEnabled defaults safely to empty/false.
        let legacy = try JSONDecoder().decode(
            ControllerPreferences.self,
            from: Data(#"{"lowBatteryWarningPercent":25,"lowBatteryCriticalPercent":15}"#.utf8)
        )
        #expect(legacy.showTitle == "")
        #expect(legacy.locationTaggingEnabled == false)

        // Invalid coordinates must be rejected by LocationSample.
        #expect(LocationSample(timestampUTC: baseDate, latitude: 95, longitude: 0) == nil)
        #expect(LocationSample(timestampUTC: baseDate, latitude: .nan, longitude: 0) == nil)

        session.disconnect()
    }

    #if canImport(AVFoundation) && canImport(CoreVideo)
    @Test("Lossless passthrough injector writes QuickTime title, description, and opt-in ISO-6709 location without re-encoding")
    func losslessPassthroughVideoMetadataInjection() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-remux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("source.mov")
        let destWithGPS = dir.appendingPathComponent("tagged-gps.mov")
        let destNoGPS = dir.appendingPathComponent("tagged-nogps.mov")

        try await writeTinyTestMovie(to: sourceURL)

        let startDate = Date(timeIntervalSince1970: 1_797_902_000)
        let loc = try #require(LocationSample(timestampUTC: startDate, latitude: 34.0522, longitude: -118.2437, altitudeMeters: 89.0))
        let camRecord = TakeCameraRecord(
            cameraID: UUID(),
            nickname: "Pocket 3",
            role: "Piano",
            modelName: "Osmo Pocket 3",
            firmwareVersion: "01.06.10.04",
            timecodeAtStart: "01:02:03:04",
            startedAtUTC: startDate,
            confirmedStart: true
        )
        let takeWithGPS = ShowTakeSidecar(
            showTitle: "Spring Concert",
            startedAtUTC: startDate,
            stoppedAtUTC: startDate.addingTimeInterval(60),
            locationTaggingEnabled: true,
            startLocation: loc,
            locationTrack: [loc],
            cameras: [camRecord],
            markers: [ShowCueMarker(timestampUTC: startDate.addingTimeInterval(15), elapsedSeconds: 15, label: "Cue 1")]
        )
        let takeNoGPS = ShowTakeSidecar(
            showTitle: "Spring Concert",
            startedAtUTC: startDate,
            stoppedAtUTC: startDate.addingTimeInterval(60),
            locationTaggingEnabled: false,
            startLocation: loc,
            locationTrack: [loc],
            cameras: [camRecord],
            markers: []
        )

        try await LosslessVideoMetadataInjector.injectLosslessly(
            sourceURL: sourceURL,
            destinationURL: destWithGPS,
            take: takeWithGPS,
            camera: camRecord,
            fileType: .mov
        )
        try await LosslessVideoMetadataInjector.injectLosslessly(
            sourceURL: sourceURL,
            destinationURL: destNoGPS,
            take: takeNoGPS,
            camera: camRecord,
            fileType: .mov
        )

        let taggedAsset = AVURLAsset(url: destWithGPS)
        let taggedMeta = try await taggedAsset.load(.commonMetadata)
        let titleItem = AVMetadataItem.metadataItems(from: taggedMeta, filteredByIdentifier: .commonIdentifierTitle).first
        let locItem = AVMetadataItem.metadataItems(from: taggedMeta, filteredByIdentifier: .commonIdentifierLocation).first
        let descItem = AVMetadataItem.metadataItems(from: taggedMeta, filteredByIdentifier: .commonIdentifierDescription).first
        #expect(try await titleItem?.load(.stringValue) == "Spring Concert — Piano — Pocket 3")
        #expect(try await locItem?.load(.stringValue) == "+34.052200-118.243700+89.0/")
        #expect((try await descItem?.load(.stringValue))?.contains("Firmware: 01.06.10.04") == true)
        #expect((try await taggedAsset.loadTracks(withMediaType: .video)).count == 1)

        // Opt-out remux must NOT contain a location atom.
        let noGPSAsset = AVURLAsset(url: destNoGPS)
        let noGPSMeta = try await noGPSAsset.load(.commonMetadata)
        let noGPSLoc = AVMetadataItem.metadataItems(from: noGPSMeta, filteredByIdentifier: .commonIdentifierLocation)
        #expect(noGPSLoc.isEmpty)

        // Same source & destination URL must be rejected cleanly without deleting source footage.
        do {
            try await LosslessVideoMetadataInjector.injectLosslessly(
                sourceURL: sourceURL,
                destinationURL: sourceURL,
                take: takeNoGPS,
                camera: camRecord,
                fileType: .mov
            )
            Issue.record("Expected sameSourceAndDestination error")
        } catch let error as LosslessVideoMetadataInjector.InjectionError {
            #expect(error == .sameSourceAndDestination)
        }
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    private func writeTinyTestMovie(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32ARGB, nil, &pixelBuffer)
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw NSError(domain: "StageCamTest", code: 1)
        }
        for frame in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let err = writer.error { throw err }
    }
    #endif
}
