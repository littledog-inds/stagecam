import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(AVFoundation) && canImport(CoreVideo)
import AVFoundation
import CoreVideo
#endif
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class PrefsTestLocationProvider: LocationTaggingProvider {
    var latestSample: LocationSample?
    var onSample: (@MainActor (LocationSample) -> Void)?
    private(set) var isActive = false

    init(sample: LocationSample? = nil) {
        self.latestSample = sample
    }

    func setEnabled(_ enabled: Bool) {
        isActive = enabled
    }
}

@MainActor
private final class PrefsTestHandle: DJIDatalinkHandle {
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
private final class PrefsTestStationTransport: DJIStationTransport {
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
        let handle = PrefsTestHandle(host: host)
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makePrefsStatusFrame(recording: starting))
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

private func makePrefsStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private final class SuspendedMockOffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    let downloadStarted: AsyncStream<Void>
    private let downloadStartedCont: AsyncStream<Void>.Continuation
    private let releaseDownloadStream: AsyncStream<Void>
    private let releaseDownloadCont: AsyncStream<Void>.Continuation
    private let payloadBytes: Data

    init(payloadBytes: Data = Data(repeating: 0x42, count: 1024)) {
        self.payloadBytes = payloadBytes
        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (release, releaseCont) = AsyncStream<Void>.makeStream()
        self.downloadStarted = started
        self.downloadStartedCont = startedCont
        self.releaseDownloadStream = release
        self.releaseDownloadCont = releaseCont
    }

    func releaseDownload() {
        releaseDownloadCont.yield()
    }

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] { [] }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        onProgress(MediaTransferProgress(bytesWritten: 256, totalBytesExpected: UInt64(payloadBytes.count)))
        downloadStartedCont.yield()
        var iter = releaseDownloadStream.makeAsyncIterator()
        _ = await iter.next()
        try Task.checkCancellation()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-prefs-dl-\(UUID().uuidString).mp4")
        try payloadBytes.write(to: tmp)
        return MediaDownloadOutcome(
            localFileURL: tmp,
            bytesWritten: UInt64(payloadBytes.count),
            resolvedStorageSlot: clip.storageSlot
        )
    }
}

private final class PrefsMutableClock: @unchecked Sendable {
    var now: Date
    init(_ initial: Date) { self.now = initial }
}

// MARK: - Suite

@Suite("Issue #166 VideoMetadataPreferences, Policy Snapshot & Offload Tagging Fixes", .serialized)
struct VideoMetadataPreferencesTests {
    // MARK: 1. Profiles, Derived Custom, Sensitive Opt-In Isolation & Legacy Decoding

    @Test("Profiles derive .custom accurately and NEVER enable sensitive opt-ins or alter GPS")
    func profilesNeverEnableSensitiveOptInsAndDeriveCustom() {
        var prefs = VideoMetadataPreferences()
        #expect(prefs.resolvedProfile == .nleMulticam)
        #expect(prefs.output.offloadMode == .taggedQuickTime)
        #expect(prefs.sensitive.embedGPSInVideo == false)
        #expect(prefs.sensitive.venueName == false)
        #expect(prefs.sensitive.manualVenueLabel.isEmpty)
        #expect(prefs.sensitive.compassHeading == false)
        #expect(prefs.sensitive.motionLog == false)

        // Switching across every profile leaves all sensitive opt-ins strictly FALSE.
        for profile in VideoMetadataProfile.allCases {
            prefs.apply(profile: profile)
            #expect(prefs.sensitive.embedGPSInVideo == false)
            #expect(prefs.sensitive.venueName == false)
            #expect(prefs.sensitive.compassHeading == false)
            #expect(prefs.sensitive.motionLog == false)
        }

        // Verify .minimal, .nleMulticam, .broadcast derive cleanly.
        prefs.apply(profile: .minimal)
        #expect(prefs.resolvedProfile == .minimal)
        #expect(prefs.identity.role == false)
        #expect(prefs.cameraAudio.optics == .off)

        prefs.apply(profile: .broadcast)
        #expect(prefs.resolvedProfile == .broadcast)
        #expect(prefs.sync.timecodePolicy == .generateWhenVerified)
        #expect(prefs.cameraAudio.optics == .full)
        #expect(prefs.cameraAudio.audioContext == .sourceAndSPL)
        #expect(prefs.cameraAudio.roomLevelSemantics == AudioRoomLevelSemantics(unit: "dBFS", calibrated: false))
        #expect(prefs.sensitive.embedGPSInVideo == false)
        #expect(prefs.sensitive.venueName == false)
        #expect(prefs.sensitive.compassHeading == false)
        #expect(prefs.sensitive.motionLog == false)

        // Mutating a single content field derives .custom automatically; restoring snaps back.
        prefs.identity.firmware = false
        #expect(prefs.resolvedProfile == .custom)
        prefs.identity.firmware = true
        #expect(prefs.resolvedProfile == .broadcast)

        // Output mode, scene label, and sensitive opt-ins do NOT distort resolvedProfile.
        prefs.output.offloadMode = .original
        prefs.scene = "Act II"
        #expect(prefs.resolvedProfile == .broadcast)

        // Existing operator sensitive choices are preserved (not clobbered) when switching profiles.
        prefs.sensitive.embedGPSInVideo = true
        prefs.sensitive.venueName = true
        prefs.sensitive.manualVenueLabel = "Main Auditorium"
        prefs.apply(profile: .minimal)
        #expect(prefs.resolvedProfile == .minimal)
        #expect(prefs.sensitive.embedGPSInVideo == true)
        #expect(prefs.sensitive.venueName == true)
        #expect(prefs.sensitive.manualVenueLabel == "Main Auditorium")

        // ControllerPreferences.locationTaggingEnabled is untouched by profile switching.
        var controllerPrefs = ControllerPreferences(locationTaggingEnabled: false)
        controllerPrefs.videoMetadata.apply(profile: .broadcast)
        #expect(controllerPrefs.locationTaggingEnabled == false)
        #expect(controllerPrefs.videoMetadata.sensitive.embedGPSInVideo == false)
    }

    @Test("Legacy show-kit.json and schema-v1 show-take.json decode with zero data loss and zero GPS drift")
    func legacyBackwardsCompatibleDecoding() throws {
        // Legacy show-kit.json with GPS OFF and no videoMetadata / showID / nextTakeNumber / cameraAliases.
        let legacyKitGPSOff = """
        {
          "showNetworkSSID": "SHOW",
          "cameras": [],
          "preferences": {
            "lowBatteryWarningPercent": 20,
            "lowBatteryCriticalPercent": 10,
            "showTitle": "Fall Gala",
            "locationTaggingEnabled": false
          }
        }
        """
        let decodedOff = try JSONDecoder().decode(ShowKit.self, from: Data(legacyKitGPSOff.utf8))
        #expect(decodedOff.showNetworkSSID == "SHOW")
        #expect(decodedOff.preferences.showTitle == "Fall Gala")
        #expect(decodedOff.preferences.locationTaggingEnabled == false)
        #expect(decodedOff.preferences.videoMetadata.resolvedProfile == .nleMulticam)
        #expect(decodedOff.preferences.videoMetadata.output.offloadMode == .taggedQuickTime)
        #expect(decodedOff.preferences.videoMetadata.sensitive.embedGPSInVideo == false)
        #expect(decodedOff.showID == nil)
        #expect(decodedOff.nextTakeNumber == 1)
        #expect(decodedOff.cameraAliases.isEmpty)

        // Legacy show-kit.json with GPS ON keeps locationTaggingEnabled == true while embedGPSInVideo defaults OFF.
        let legacyKitGPSOn = """
        {
          "showNetworkSSID": "SHOW",
          "cameras": [],
          "preferences": {
            "locationTaggingEnabled": true
          }
        }
        """
        let decodedOn = try JSONDecoder().decode(ShowKit.self, from: Data(legacyKitGPSOn.utf8))
        #expect(decodedOn.preferences.locationTaggingEnabled == true)
        #expect(decodedOn.preferences.videoMetadata.sensitive.embedGPSInVideo == false)

        // Legacy schema-v1 show-take.json without showID, takeNumber, scene, metadataPolicy, or cameraAlias.
        let takeID = UUID()
        let camID = UUID()
        let legacyTakeJSON = """
        {
          "schemaVersion": 1,
          "id": "\(takeID.uuidString)",
          "showTitle": "Legacy Recital",
          "startedAtUTC": "2026-08-14T18:00:00Z",
          "stoppedAtUTC": "2026-08-14T18:10:00Z",
          "locationTaggingEnabled": false,
          "locationTrack": [],
          "cameras": [
            {
              "cameraID": "\(camID.uuidString)",
              "nickname": "Pocket 3",
              "role": "Wide",
              "modelName": "Osmo Pocket 3",
              "confirmedStart": true,
              "confirmedStop": true
            }
          ],
          "markers": []
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedTake = try decoder.decode(ShowTakeSidecar.self, from: Data(legacyTakeJSON.utf8))
        #expect(decodedTake.id == takeID)
        #expect(decodedTake.showTitle == "Legacy Recital")
        #expect(decodedTake.showID == nil)
        #expect(decodedTake.takeNumber == nil)
        #expect(decodedTake.scene == nil)
        #expect(decodedTake.metadataPolicy == nil)
        #expect(decodedTake.cameras.first?.cameraAlias == nil)
        #expect(decodedTake.locationTaggingEnabled == false)
    }

    // MARK: 2. Bug 1 & Bug 2 Regression Tests (Split-Clip Creation Date & Clip-Relative Cues)

    #if canImport(AVFoundation)
    @Test("Bug 1 & Bug 2: Split-clip creation date uses clipStartUTC and cue offsets use markerUTC - clipStartUTC dropping out-of-window cues")
    func splitClipCreationDateAndRelativeCues() async throws {
        let takeStart = Date(timeIntervalSince1970: 1_798_000_000)
        let clip2Start = takeStart.addingTimeInterval(600) // Split file 2 starts 10 minutes into the take
        let clip2Duration: Double = 600 // Covers [T+600s, T+1200s]

        let camRecord = TakeCameraRecord(
            cameraID: UUID(),
            nickname: "Pocket 4P",
            role: "Wide",
            modelName: "Osmo Pocket 4 Pro",
            firmwareVersion: "01.02.03.04",
            startedAtUTC: takeStart,
            confirmedStart: true,
            cameraAlias: "CAM-A"
        )
        let markers = [
            ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(45), elapsedSeconds: 45, label: "Before Clip 2"),
            ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(615), elapsedSeconds: 615, label: "Clip 2 Cue A", cueType: .segment),
            ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(725), elapsedSeconds: 725, label: "Clip 2 Highlight", cueType: .highlight),
            ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(1300), elapsedSeconds: 1300, label: "After Clip 2"),
        ]
        let take = ShowTakeSidecar(
            showTitle: "Symphony Hall",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(1800),
            locationTaggingEnabled: false,
            cameras: [camRecord],
            markers: markers,
            showID: UUID(),
            takeNumber: 3,
            scene: "Act I"
        )

        // Direct helper check for clip-relative cue filtering and offsetting.
        let clip2Context = ClipMetadataContext(clipStartUTC: clip2Start, clipDurationSeconds: clip2Duration)
        let relative = LosslessVideoMetadataInjector.clipRelativeCues(
            for: take,
            clipStartUTC: clip2Start,
            clipEndUTC: clip2Context.clipEndUTC,
            cuePreferences: .nleMulticam
        )
        #expect(relative.count == 2)
        #expect(relative[0].marker.label == "Clip 2 Cue A")
        #expect(abs(relative[0].offsetSeconds - 15) < 0.001)
        #expect(relative[1].marker.label == "Clip 2 Highlight")
        #expect(abs(relative[1].offsetSeconds - 125) < 0.001)

        // Minimal profile drops highlights while keeping song/segment cues.
        let minimalRelative = LosslessVideoMetadataInjector.clipRelativeCues(
            for: take,
            clipStartUTC: clip2Start,
            clipEndUTC: clip2Context.clipEndUTC,
            cuePreferences: .minimal
        )
        #expect(minimalRelative.count == 1)
        #expect(minimalRelative[0].marker.label == "Clip 2 Cue A")

        // Verify AVMetadataItems carry clip2Start as creationDate and clip-relative cue times.
        let items = LosslessVideoMetadataInjector.makeMetadataItems(
            take: take,
            camera: camRecord,
            clipContext: clip2Context,
            preferences: .nleMulticam
        )
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let createdItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierCreationDate).first
        let descItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierDescription).first
        let titleItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first
        let locItems = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierLocation)

        let createdStr = try await createdItem?.load(.stringValue)
        let titleStr = try await titleItem?.load(.stringValue)
        let descStr = try await descItem?.load(.stringValue)
        #expect(createdStr == iso.string(from: clip2Start))
        #expect(createdStr != iso.string(from: takeStart))
        #expect(titleStr == "Symphony Hall — Take 3 — Wide — Pocket 4P")

        let desc = try #require(descStr)
        #expect(desc.contains("00:15 Clip 2 Cue A"))
        #expect(desc.contains("02:05 Clip 2 Highlight"))
        #expect(!desc.contains("Before Clip 2"))
        #expect(!desc.contains("After Clip 2"))
        #expect(!desc.contains("10:15")) // must NOT be take-relative!
        #expect(desc.contains("Camera Alias: CAM-A"))
        #expect(locItems.isEmpty)

        // Raw hardware identifiers must NEVER appear in emitted metadata.
        var allValues: [String] = []
        for item in items {
            if let s = try await item.load(.stringValue) {
                allValues.append(s)
            }
        }
        let combinedValues = allValues.joined(separator: " ")
        #expect(!combinedValues.contains(camRecord.cameraID.uuidString))
        #expect(!combinedValues.contains("192.168."))
    }
    #endif

    // MARK: 3. Bug 3 Regression Test (Mid-Download GPS Revocation Leak)

    @Test("Bug 3: Revoking GPS or embedGPSInVideo mid-download prevents GPS embedding at remux time")
    @MainActor
    func midDownloadGPSRevocationNeverEmbedsCoordinates() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_010_000)
        let loc = try #require(LocationSample(
            timestampUTC: baseDate,
            latitude: 41.8781,
            longitude: -87.6298,
            altitudeMeters: 180.0
        ))
        let cam = KitCamera(
            nickname: "Action 6",
            role: "Stage",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.104",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        var initialPrefs = ControllerPreferences(showTitle: "Outdoor Fest", locationTaggingEnabled: true)
        initialPrefs.videoMetadata.sensitive.embedGPSInVideo = true
        let policy = TakeMetadataPolicySnapshot.capture(from: initialPrefs, at: baseDate)
        let camRecord = TakeCameraRecord(
            cameraID: cam.id,
            nickname: cam.nickname,
            role: cam.role,
            modelName: cam.modelName,
            startedAtUTC: baseDate,
            stoppedAtUTC: baseDate.addingTimeInterval(120),
            confirmedStart: true,
            confirmedStop: true,
            cameraAlias: "CAM-A"
        )
        let take = ShowTakeSidecar(
            showTitle: "Outdoor Fest",
            startedAtUTC: baseDate,
            stoppedAtUTC: baseDate.addingTimeInterval(120),
            locationTaggingEnabled: true,
            startLocation: loc,
            locationTrack: [loc],
            cameras: [camRecord],
            showID: UUID(),
            takeNumber: 1,
            metadataPolicy: policy
        )

        let sidecarStore = InMemoryShowTakeSidecarStore()
        _ = try sidecarStore.save(take)
        let stationTransport = PrefsTestStationTransport()
        let mockOffload = SuspendedMockOffloadTransport()
        let store = StageControllerStore(
            transport: stationTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam], preferences: initialPrefs)),
            secrets: InMemorySecretStore(),
            takeSidecars: sidecarStore,
            locationProvider: PrefsTestLocationProvider(sample: loc),
            mediaOffloadTransport: mockOffload,
            availableStorageProvider: { 32_000_000_000 },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Wrap a dedicated coordinator wired to store's live preferences & custom contextual spy
        // to inspect the exact take and allowGPSInVideo boolean passed at remux time.
        final class EmbedSpy: @unchecked Sendable {
            private let lock = NSLock()
            var receivedTake: ShowTakeSidecar?
            var receivedAllowGPS: Bool?
            var receivedClipContext: ClipMetadataContext?
            func record(take: ShowTakeSidecar, allowGPS: Bool, ctx: ClipMetadataContext) {
                lock.withLock {
                    receivedTake = take
                    receivedAllowGPS = allowGPS
                    receivedClipContext = ctx
                }
            }
        }
        let spy = EmbedSpy()
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-midrev-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let coord = MediaOffloadCoordinator(
            transport: mockOffload,
            sessionsProvider: { [weak store] in store?.orderedSessions ?? [] },
            takesProvider: { [weak store] in store?.recentTakes ?? [] },
            locationTaggingEnabledProvider: { [weak store] in store?.kit.preferences.locationTaggingEnabled ?? false },
            metadataPreferencesProvider: { [weak store] in store?.kit.preferences.videoMetadata ?? VideoMetadataPreferences() },
            availableStorageProvider: { 32_000_000_000 },
            contextualMetadataInjector: { _, dest, embedTake, _, ctx, _, allowGPS in
                spy.record(take: embedTake, allowGPS: allowGPS, ctx: ctx)
                try Data("tagged".utf8).write(to: dest)
            },
            stagingDirectory: stagingDir,
            logStore: nil
        )

        await store.connectCamera(cam.id)
        stationTransport.onFrameByHost["192.168.8.104"]?(makePrefsStatusFrame(recording: false))

        let clip = CameraMediaClip(
            fileName: "DJI_20260814120000_0001_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814120000_0001_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814120000_0001_D.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 1024,
            createdAt: baseDate.addingTimeInterval(30),
            durationSeconds: 60,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        let downloadTask = Task { @MainActor in
            await coord.downloadClip(clip, quality: .proxyLRF)
        }
        var startedIter = mockOffload.downloadStarted.makeAsyncIterator()
        _ = await startedIter.next()

        // MID-DOWNLOAD: revoke explicit video GPS consent while download is still running!
        #expect(store.updatePreferences { $0.videoMetadata.sensitive.embedGPSInVideo = false })

        mockOffload.releaseDownload()
        let outURL = await downloadTask.value
        #expect(outURL != nil)
        #expect(spy.receivedAllowGPS == false)
        #expect(spy.receivedTake?.locationTaggingEnabled == false)
        #expect(spy.receivedTake?.startLocation == nil)
        #expect(spy.receivedTake?.locationTrack.isEmpty == true)
        #expect(spy.receivedClipContext?.clipStartUTC == baseDate.addingTimeInterval(30))
        #expect(spy.receivedClipContext?.clipDurationSeconds == 60)
        #expect(coord.completedMetadata(for: clip, quality: .proxyLRF)?.embeddedGPS == false)

        // Also verify revoking master locationTaggingEnabled mid-download blocks GPS even if embedGPSInVideo stays true.
        let mockOffload2 = SuspendedMockOffloadTransport()
        let spy2 = EmbedSpy()
        #expect(store.updatePreferences {
            $0.locationTaggingEnabled = true
            $0.videoMetadata.sensitive.embedGPSInVideo = true
        })
        let coord2 = MediaOffloadCoordinator(
            transport: mockOffload2,
            sessionsProvider: { [weak store] in store?.orderedSessions ?? [] },
            takesProvider: { [weak store] in store?.recentTakes ?? [] },
            locationTaggingEnabledProvider: { [weak store] in store?.kit.preferences.locationTaggingEnabled ?? false },
            metadataPreferencesProvider: { [weak store] in store?.kit.preferences.videoMetadata ?? VideoMetadataPreferences() },
            availableStorageProvider: { 32_000_000_000 },
            contextualMetadataInjector: { _, dest, embedTake, _, ctx, _, allowGPS in
                spy2.record(take: embedTake, allowGPS: allowGPS, ctx: ctx)
                try Data("tagged2".utf8).write(to: dest)
            },
            stagingDirectory: stagingDir.appendingPathComponent("run2", isDirectory: true),
            logStore: nil
        )
        let downloadTask2 = Task { @MainActor in
            await coord2.downloadClip(clip, quality: .proxyLRF)
        }
        var startedIter2 = mockOffload2.downloadStarted.makeAsyncIterator()
        _ = await startedIter2.next()

        #expect(store.updatePreferences { $0.locationTaggingEnabled = false })
        mockOffload2.releaseDownload()
        _ = await downloadTask2.value
        #expect(spy2.receivedAllowGPS == false)
        #expect(spy2.receivedTake?.startLocation == nil)
        #expect(coord2.completedMetadata(for: clip, quality: .proxyLRF)?.embeddedGPS == false)

        store.sessions[cam.id]?.disconnect()
    }

    // MARK: 4. Bug 4 Regression Tests (Merge Source Metadata + Strip Source Location + Persist offloadMode)

    #if canImport(AVFoundation) && canImport(CoreVideo)
    @Test("Bug 4a: LosslessVideoMetadataInjector merges source camera metadata while stripping source location keys when GPS is off")
    func mergeSourceMetadataAndStripSourceLocationWhenGPSDisabled() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("source-with-camera-meta-and-gps.mov")
        let destURL = dir.appendingPathComponent("remuxed-nogps.mov")

        // Write source .mov containing camera Make, Software, AND a source GPS location atom.
        let sourceMake = AVMutableMetadataItem()
        sourceMake.identifier = .commonIdentifierMake
        sourceMake.value = "DJI" as NSString
        let sourceSoftware = AVMutableMetadataItem()
        sourceSoftware.identifier = .commonIdentifierSoftware
        sourceSoftware.value = "OsmoFW 01.07.02" as NSString
        let sourceLoc = AVMutableMetadataItem()
        sourceLoc.identifier = .commonIdentifierLocation
        sourceLoc.value = "+37.331820-122.031180+015.0/" as NSString

        try await writeTestMovie(to: sourceURL, metadata: [sourceMake, sourceSoftware, sourceLoc])

        // Confirm source file actually carries the location atom and camera make before remux.
        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceMeta = try await sourceAsset.load(.commonMetadata)
        let sourceHadLoc = !AVMetadataItem.metadataItems(from: sourceMeta, filteredByIdentifier: .commonIdentifierLocation).isEmpty
        #expect(sourceHadLoc == true)

        let takeStart = Date(timeIntervalSince1970: 1_798_020_000)
        let clipStart = takeStart.addingTimeInterval(300)
        let camRecord = TakeCameraRecord(
            cameraID: UUID(),
            nickname: "Pocket 3",
            role: "Center",
            modelName: "Osmo Pocket 3",
            startedAtUTC: takeStart,
            confirmedStart: true,
            cameraAlias: "CAM-A"
        )
        let take = ShowTakeSidecar(
            showTitle: "Jazz Night",
            startedAtUTC: takeStart,
            locationTaggingEnabled: false,
            cameras: [camRecord],
            showID: UUID(),
            takeNumber: 2
        )

        try await LosslessVideoMetadataInjector.injectLosslessly(
            sourceURL: sourceURL,
            destinationURL: destURL,
            take: take,
            camera: camRecord,
            clipContext: ClipMetadataContext(clipStartUTC: clipStart, clipDurationSeconds: 180),
            preferences: .nleMulticam,
            allowGPSInVideo: false,
            fileType: .mov
        )

        let outAsset = AVURLAsset(url: destURL)
        let outCommon = try await outAsset.load(.commonMetadata)
        let outAll = try await outAsset.load(.metadata)

        // Source non-location camera metadata MUST be preserved!
        let makeItem = AVMetadataItem.metadataItems(from: outCommon, filteredByIdentifier: .commonIdentifierMake).first
        let swItem = AVMetadataItem.metadataItems(from: outCommon, filteredByIdentifier: .commonIdentifierSoftware).first
        #expect(try await makeItem?.load(.stringValue) == "DJI")
        #expect(try await swItem?.load(.stringValue) == "OsmoFW 01.07.02")

        // Source GPS location atom MUST be stripped when GPS embedding is disabled!
        let hasAnyOutLocation = outAll.contains { LosslessVideoMetadataInjector.isLocationMetadataItem($0) }
        #expect(hasAnyOutLocation == false)

        // StageCam metadata MUST be present with clip-relative creation date.
        let titleItem = AVMetadataItem.metadataItems(from: outCommon, filteredByIdentifier: .commonIdentifierTitle).first
        #expect(try await titleItem?.load(.stringValue) == "Jazz Night — Take 2 — Center — Pocket 3")

        // Unit check on mergedMetadataItems with QuickTime location, heading, and 4CC NSNumber atoms.
        let qtLoc = AVMutableMetadataItem()
        qtLoc.identifier = .quickTimeMetadataLocationISO6709
        qtLoc.value = "+40.000000-074.000000/" as NSString
        let qtHeading = AVMutableMetadataItem()
        qtHeading.identifier = .quickTimeMetadataDirectionFacing
        qtHeading.value = "180.0" as NSString
        let fourCCXYZ = AVMutableMetadataItem()
        fourCCXYZ.keySpace = .quickTimeUserData
        fourCCXYZ.key = NSNumber(value: UInt32(0xA978797A))
        fourCCXYZ.value = "+40.000000-074.000000/" as NSString
        let fourCCLoci = AVMutableMetadataItem()
        fourCCLoci.keySpace = .isoUserData
        fourCCLoci.key = NSNumber(value: UInt32(0x6C6F6369))
        fourCCLoci.value = Data([0x00, 0x01]) as NSData
        let qtMake = AVMutableMetadataItem()
        qtMake.identifier = .commonIdentifierMake
        qtMake.value = "DJI" as NSString

        let mergedNoGPS = LosslessVideoMetadataInjector.mergedMetadataItems(
            existing: [qtLoc, qtHeading, fourCCXYZ, fourCCLoci, qtMake],
            adding: [],
            allowLocation: false
        )
        #expect(mergedNoGPS.count == 1)
        #expect(mergedNoGPS[0].identifier == .commonIdentifierMake)

        // Fail-closed conjunction: preferences.sensitive.embedGPSInVideo == false ALWAYS blocks GPS
        // even if allowGPSInVideo: true is passed, AND a take recorded with embedGPSInVideo == false
        // stays GPS-free in video even if current preferences later enable embedGPSInVideo == true.
        let fix = try #require(LocationSample(timestampUTC: takeStart, latitude: 37.33, longitude: -122.03))
        var policyNoVideoGPS = ControllerPreferences(locationTaggingEnabled: true)
        policyNoVideoGPS.videoMetadata.sensitive.embedGPSInVideo = false
        let takeWithSidecarGPSOnly = ShowTakeSidecar(
            showTitle: "Sidecar GPS Only",
            startedAtUTC: takeStart,
            locationTaggingEnabled: true,
            startLocation: fix,
            locationTrack: [fix],
            cameras: [camRecord],
            metadataPolicy: TakeMetadataPolicySnapshot.capture(from: policyNoVideoGPS, at: takeStart)
        )
        var currentWithVideoGPS = VideoMetadataPreferences()
        currentWithVideoGPS.sensitive.embedGPSInVideo = true
        #expect(
            VideoMetadataEffectivePolicy.allowsGPSVideoEmbedding(
                take: takeWithSidecarGPSOnly,
                currentLocationTaggingEnabled: true,
                currentPreferences: currentWithVideoGPS
            ) == false
        )
        let itemsRetroactive = LosslessVideoMetadataInjector.makeMetadataItems(
            take: takeWithSidecarGPSOnly,
            camera: camRecord,
            preferences: currentWithVideoGPS,
            allowGPSInVideo: true
        )
        let retroactiveHasLoc = itemsRetroactive.contains { LosslessVideoMetadataInjector.isLocationMetadataItem($0) }
        #expect(retroactiveHasLoc == false)
    }
    #endif

    @Test("Bug 4b: offloadMode persists in ControllerPreferences and syncs bidirectionally with MediaOffloadCoordinator.embedTakeMetadata")
    @MainActor
    func offloadModePersistsAcrossLaunches() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-offloadmode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let kitURL = dir.appendingPathComponent("show-kit.json")
        let kitStore = JSONFileShowKitStore(fileURL: kitURL)

        let store1 = StageControllerStore(
            transport: PrefsTestStationTransport(),
            persistence: kitStore,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: PrefsTestLocationProvider()
        )
        // Defaults to taggedQuickTime -> embedTakeMetadata == true
        #expect(store1.kit.preferences.videoMetadata.output.offloadMode == .taggedQuickTime)
        #expect(store1.mediaOffload.embedTakeMetadata == true)

        // Toggling embedTakeMetadata on coordinator persists .original into show-kit.json
        store1.mediaOffload.embedTakeMetadata = false
        #expect(store1.kit.preferences.videoMetadata.output.offloadMode == .original)

        // Relaunching a fresh store restores .original and embedTakeMetadata == false
        let store2 = StageControllerStore(
            transport: PrefsTestStationTransport(),
            persistence: kitStore,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: PrefsTestLocationProvider()
        )
        #expect(store2.kit.preferences.videoMetadata.output.offloadMode == .original)
        #expect(store2.mediaOffload.embedTakeMetadata == false)

        // Updating via updatePreferences syncs back to coordinator immediately
        #expect(store2.updatePreferences { $0.videoMetadata.output.offloadMode = .taggedQuickTime })
        #expect(store2.mediaOffload.embedTakeMetadata == true)
    }

    // MARK: 5. Persistent Take Numbering, Camera Aliases, Policy Snapshot & Sidecar Export Filtering

    @Test("Takes capture persistent monotonic takeNumber, showID, scene, stable cameraAlias, and immutable metadataPolicy snapshot")
    @MainActor
    func persistentTakeNumberingPolicySnapshotAndExportFiltering() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_030_000)
        let clock = PrefsMutableClock(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-takenum-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitStore = JSONFileShowKitStore(fileURL: tempDir.appendingPathComponent("show-kit.json"))
        let sidecarStore = FileShowTakeSidecarStore(baseDirectory: tempDir.appendingPathComponent("Takes", isDirectory: true))
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            bleIdentifier: UUID(),
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        try kitStore.save(ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))

        let transport = PrefsTestStationTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: InMemorySecretStore(),
            takeSidecars: sidecarStore,
            locationProvider: PrefsTestLocationProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.updatePreferences { prefs in
            prefs.showTitle = "Spring Dance"
            prefs.videoMetadata.apply(profile: .broadcast)
            prefs.videoMetadata.scene = "Act I"
            prefs.videoMetadata.sensitive.venueName = true
            prefs.videoMetadata.sensitive.manualVenueLabel = "Civic Theater"
        })

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makePrefsStatusFrame(recording: false))

        // Take 1
        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(30)
        _ = await store.confirmStopAll(store.prepareStopAll())

        let take1 = try #require(store.recentTakes.first)
        let showID1 = try #require(take1.showID)
        #expect(take1.takeNumber == 1)
        #expect(take1.scene == "Act I")
        #expect(take1.cameras.first?.cameraAlias == "CAM-A")
        #expect(take1.metadataPolicy?.profile == .broadcast)
        #expect(take1.metadataPolicy?.venueName == true)
        #expect(take1.metadataPolicy?.manualVenueLabel == "Civic Theater")
        #expect(take1.metadataPolicy?.roomLevelSemantics == AudioRoomLevelSemantics(unit: "dBFS", calibrated: false))
        #expect(take1.metadataPolicy?.locationTaggingEnabled == false)
        #expect(take1.metadataPolicy?.embedGPSInVideo == false)

        // On-disk show-take.json remains schemaVersion 1 and NEVER contains raw hardware identifiers.
        let takeJSONURL = sidecarStore.takeDirectory(for: take1).appendingPathComponent("show-take.json")
        let takeJSONString = try String(contentsOf: takeJSONURL, encoding: .utf8)
        #expect(takeJSONString.contains(#""schemaVersion" : 1"#))
        #expect(takeJSONString.contains(#""cameraAlias" : "CAM-A""#))
        if let bleID = cam.bleIdentifier?.uuidString {
            #expect(!takeJSONString.contains(bleID))
        }
        #expect(!takeJSONString.contains("192.168.8.101"))
        #expect(!takeJSONString.contains(#""SHOW""#))

        // Take 2 increments monotonically under the same showID and preserves CAM-A.
        clock.now = baseDate.addingTimeInterval(60)
        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(90)
        _ = await store.confirmStopAll(store.prepareStopAll())

        let take2 = try #require(store.recentTakes.first)
        #expect(take2.showID == showID1)
        #expect(take2.takeNumber == 2)
        #expect(take2.cameras.first?.cameraAlias == "CAM-A")
        #expect(store.kit.nextTakeNumber == 3)

        // sanitizedForPrivacy preserves showID, takeNumber, scene, and sanitizes metadataPolicy.
        let sanitized = take2.sanitizedForPrivacy(locationTaggingEnabled: false)
        #expect(sanitized.showID == showID1)
        #expect(sanitized.takeNumber == 2)
        #expect(sanitized.scene == "Act I")
        #expect(sanitized.metadataPolicy?.locationTaggingEnabled == false)
        #expect(sanitized.metadataPolicy?.embedGPSInVideo == false)

        // Internal show-take.json stays on disk even when exportJSON == false, while exportURLs filters it.
        #expect(store.updatePreferences { $0.videoMetadata.output.exportJSON = false })
        let exportedWithoutJSON = store.exportURLs(for: take2).map(\.lastPathComponent)
        #expect(!exportedWithoutJSON.contains("show-take.json"))
        #expect(exportedWithoutJSON.contains("take.fcpxml"))
        let onDiskTakes = try sidecarStore.loadAll()
        #expect(onDiskTakes.count == 2)

        // Reset show numbering starts fresh showID and resets nextTakeNumber to 1.
        #expect(store.resetShowTakeNumbering() == true)
        #expect(store.kit.nextTakeNumber == 1)
        #expect(store.kit.showID != showID1)

        clock.now = baseDate.addingTimeInterval(150)
        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(180)
        _ = await store.confirmStopAll(store.prepareStopAll())
        let takeNewShow = try #require(store.recentTakes.first)
        #expect(takeNewShow.takeNumber == 1)
        #expect(takeNewShow.showID != showID1)

        session.disconnect()
    }

    // MARK: 6. Honest Per-Camera Capability Matrix

    @Test("CameraMetadataCapabilityMatrix reports honest Supported / On Offload / Sidecar Only / Unavailable tiers")
    func perCameraCapabilityMatrixHonesty() {
        let djiWithTC = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            capabilities: [.readTimecode: .confirmed]
        )
        let phoneCam = KitCamera(
            nickname: "Stage iPhone",
            role: "Close",
            family: .iPhoneCamera,
            modelName: "iPhone 17 Pro"
        )
        let zoomAudio = KitCamera(
            nickname: "Board Mix",
            role: "Master Audio",
            family: .zoomBTA1,
            modelName: "Zoom H4essential"
        )

        var prefs = ControllerPreferences(locationTaggingEnabled: false)
        prefs.videoMetadata.output.offloadMode = .taggedQuickTime
        let kit = ShowKit(
            cameras: [djiWithTC, phoneCam, zoomAudio],
            preferences: prefs,
            cameraAliases: [djiWithTC.id: "CAM-A", phoneCam.id: "CAM-B"]
        )

        let summaries = CameraMetadataCapabilityMatrix.summaries(for: kit)
        #expect(summaries.count == 3)

        let djiRows = Dictionary(uniqueKeysWithValues: summaries[0].rows.map { ($0.id, $0.support) })
        #expect(summaries[0].cameraAlias == "CAM-A")
        #expect(djiRows["identity"] == .onOffload)
        #expect(djiRows["timecode"] == .supported)
        #expect(djiRows["optics"] == .sidecarOnly)
        #expect(djiRows["gps"] == .unavailable)
        #expect(djiRows["motion"] == .unavailable)

        let phoneRows = Dictionary(uniqueKeysWithValues: summaries[1].rows.map { ($0.id, $0.support) })
        #expect(phoneRows["identity"] == .supported)
        #expect(phoneRows["gps"] == .unavailable)

        let zoomRows = Dictionary(uniqueKeysWithValues: summaries[2].rows.map { ($0.id, $0.support) })
        #expect(zoomRows["audio"] == .sidecarOnly)
        #expect(zoomRows["optics"] == .unavailable)

        // Enabling GPS + embedGPSInVideo elevates DJI GPS row to .onOffload while keeping iPhone .sidecarOnly.
        var gpsKit = kit
        gpsKit.preferences.locationTaggingEnabled = true
        gpsKit.preferences.videoMetadata.sensitive.embedGPSInVideo = true
        let gpsSummaries = CameraMetadataCapabilityMatrix.summaries(for: gpsKit)
        let djiGPS = gpsSummaries[0].rows.first { $0.id == "gps" }?.support
        let phoneGPS = gpsSummaries[1].rows.first { $0.id == "gps" }?.support
        #expect(djiGPS == .onOffload)
        #expect(phoneGPS == .sidecarOnly)
    }

    // MARK: - Helpers

    #if canImport(AVFoundation) && canImport(CoreVideo)
    private func writeTestMovie(to url: URL, metadata: [AVMetadataItem]) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.metadata = metadata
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
