import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMedia
#if os(iOS)
import OpenCineDJIApple
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

// MARK: - Real DJI / OpenCine Media Offload Transport

/// Real streaming wireless offload transport wrapping OpenCine's `DjiAppleMediaService` (iOS),
/// `MediaManifest` (`0x00/0x26` -> `0x00/0x27`), and `MediaHTTP.Route(host:, addressing: .storageQuery)`
/// over `URLSessionDownloadTask` (streams directly to disk — never holds 4K clips in RAM).
public final class DJIMediaOffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    private let downloadRouter: StreamingDownloadRouter
    private let urlSession: URLSession
    private let maxBrowsePages: Int
    private let browseRetentions = ActiveBrowseRetentionStore()

    public init(maxBrowsePages: Int = 5) {
        let router = StreamingDownloadRouter()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        self.downloadRouter = router
        self.urlSession = URLSession(configuration: config, delegate: router, delegateQueue: nil)
        self.maxBrowsePages = max(1, maxBrowsePages)
    }

    deinit {
        urlSession.invalidateAndCancel()
    }

    /// Maps a `URLSessionTask` completion error into the appropriate offload error while preserving
    /// `NSURLSessionDownloadTaskResumeData` across BOTH explicit cancellations AND recoverable
    /// network drops (e.g. `.networkConnectionLost`, `.timedOut`, `.notConnectedToInternet`).
    internal static func mapDownloadCompletionError(
        _ error: Error,
        bytesWritten: UInt64,
        storageSlot: Int
    ) -> Error {
        let resumeData = StreamingDownloadRouter.extractResumeData(from: error)
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return MediaTransferCancelledError(
                resumeData: resumeData,
                bytesWritten: bytesWritten,
                resolvedStorageSlot: storageSlot
            )
        }
        if let resumeData {
            return MediaTransferInterruptedError(
                underlyingDescription: error.localizedDescription,
                resumeData: resumeData,
                bytesWritten: bytesWritten,
                resolvedStorageSlot: storageSlot
            )
        }
        return MediaOffloadError.transferFailed(error.localizedDescription)
    }

    /// Extracts the resolved storage slot (`0` or `1`) from `URLSessionDownloadTask` resumeData
    /// so a download resumed after cross-mount fallback preserves its actual mount.
    internal static func storageSlot(fromResumeData resumeData: Data) -> Int? {
        if let plist = try? PropertyListSerialization.propertyList(
            from: resumeData,
            options: [],
            format: nil
        ) as? [String: Any] {
            for key in ["NSURLSessionResumeCurrentRequest", "NSURLSessionResumeOriginalRequest"] {
                if let reqData = plist[key] as? Data,
                   let request = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURLRequest.self, from: reqData),
                   let url = request.url,
                   let slot = storageSlot(from: url)
                {
                    return slot
                }
            }
            if let urlString = plist["NSURLSessionDownloadURL"] as? String,
               let url = URL(string: urlString),
               let slot = storageSlot(from: url)
            {
                return slot
            }
        }
        let text = String(decoding: resumeData, as: UTF8.self)
        let hasZero = text.contains("storage=0")
        let hasOne = text.contains("storage=1")
        if hasOne && !hasZero { return 1 }
        if hasZero && !hasOne { return 0 }
        return nil
    }

    private static func storageSlot(from url: URL) -> Int? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "storage" })?.value,
              let slot = Int(value),
              slot == 0 || slot == 1
        else { return nil }
        return slot
    }

    /// Builds ordered `/v2?storage=<slot>&path=<path>` candidate URLs for `host` using OpenCine's
    /// `MediaHTTP.Route(host:, addressing: .storageQuery)`.
    /// When `clip.storageKnown` is `true` (or `singleSDStorage` is `true`), restricts strictly to
    /// the confirmed storage mount so a missing file or proxy can never silently export a different
    /// clip sharing the same path on the other mount.
    public static func candidateDownloadURLs(
        for clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool
    ) throws -> [(storage: Int, url: URL)] {
        guard let targetPath = clip.effectiveRemotePath(for: quality) else {
            throw MediaOffloadError.proxyUnavailable(fileName: clip.fileName)
        }
        let route = MediaHTTP.Route(host: host, addressing: .storageQuery)
        let primarySlot = singleSDStorage ? 0 : ((clip.storageSlot == 0 || clip.storageSlot == 1) ? clip.storageSlot : 0)
        let slots: [Int]
        if singleSDStorage {
            slots = [0]
        } else if clip.storageKnown {
            slots = [primarySlot]
        } else {
            slots = [primarySlot, primarySlot == 0 ? 1 : 0]
        }
        let candidates: [(storage: Int, url: URL)] = slots.compactMap { slot in
            guard let url = MediaHTTP.pathURL(storage: slot, path: targetPath, route: route) else {
                return nil
            }
            return (storage: slot, url: url)
        }
        guard !candidates.isEmpty else {
            throw MediaOffloadError.invalidMediaURL
        }
        return candidates
    }

    @MainActor
    public func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        guard session.linkStatus.isConnected else {
            throw MediaOffloadError.cameraDisconnected(nickname: session.camera.nickname)
        }
        guard session.telemetry.recording.isConfirmedStopped else {
            if session.telemetry.recording.isConfirmedRecording {
                throw MediaOffloadError.recordingInProgress(cameraNames: [session.camera.nickname])
            }
            throw MediaOffloadError.recordingStateUnknown(cameraNames: [session.camera.nickname])
        }

        #if os(iOS)
        return try await listClipsViaDjiAppleMediaService(session: session)
        #else
        return try await listClipsViaManifestDirect(session: session)
        #endif
    }

    public func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        var candidates = try Self.candidateDownloadURLs(
            for: clip,
            host: host,
            quality: quality,
            singleSDStorage: singleSDStorage
        )
        let localFileName = clip.exportFileName(for: quality, taggedAsQuickTime: false)
        let exactExpected = clip.exactManifestBytes(for: quality)

        if let resumeData, !resumeData.isEmpty {
            let parsedResumeSlot = Self.storageSlot(fromResumeData: resumeData)
            let resumeSlotAllowed: Bool = {
                guard let parsedResumeSlot else { return true }
                if singleSDStorage { return parsedResumeSlot == 0 }
                if clip.storageKnown { return parsedResumeSlot == clip.storageSlot }
                return true
            }()
            if resumeSlotAllowed {
                let effectiveResumeSlot = singleSDStorage ? 0 : (parsedResumeSlot ?? candidates[0].storage)
                // Promote the resolved resume slot to the front if resumeData falls through to fresh GETs.
                if let matchIdx = candidates.firstIndex(where: { $0.storage == effectiveResumeSlot }), matchIdx != 0 {
                    let matched = candidates.remove(at: matchIdx)
                    candidates.insert(matched, at: 0)
                }
                do {
                    return try await performStreamingDownload(
                        url: nil,
                        resumeData: resumeData,
                        storageSlot: effectiveResumeSlot,
                        fileName: localFileName,
                        progressExpectedBytes: clip.estimatedBytes(for: quality),
                        exactExpectedBytes: exactExpected,
                        onProgress: onProgress
                    )
                } catch let cancelled as MediaTransferCancelledError {
                    throw cancelled
                } catch let interrupted as MediaTransferInterruptedError {
                    throw interrupted
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to fresh candidate download if stale resumeData is rejected.
                }
            }
        }

        var lastError: Error = MediaOffloadError.transferFailed("No reachable storage slot.")
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            do {
                return try await performStreamingDownload(
                    url: candidate.url,
                    resumeData: nil,
                    storageSlot: candidate.storage,
                    fileName: localFileName,
                    progressExpectedBytes: clip.estimatedBytes(for: quality),
                    exactExpectedBytes: exactExpected,
                    onProgress: onProgress
                )
            } catch let cancelled as MediaTransferCancelledError {
                throw cancelled
            } catch let interrupted as MediaTransferInterruptedError {
                throw interrupted
            } catch is CancellationError {
                throw CancellationError()
            } catch let offloadErr as MediaOffloadError {
                lastError = offloadErr
                let shouldRetryNextSlot: Bool
                if case .httpError(let code) = offloadErr {
                    shouldRetryNextSlot = (code == 404 || (400...499).contains(code))
                } else {
                    shouldRetryNextSlot = false
                }
                if !shouldRetryNextSlot || index == candidates.count - 1 {
                    if quality == .proxyLRF, case .httpError(404) = offloadErr, index == candidates.count - 1 {
                        throw MediaOffloadError.proxyUnavailable(fileName: clip.fileName)
                    }
                    throw offloadErr
                }
            } catch {
                lastError = error
                if index == candidates.count - 1 {
                    throw MediaOffloadError.transferFailed(error.localizedDescription)
                }
            }
        }
        throw lastError
    }

    private func performStreamingDownload(
        url: URL?,
        resumeData: Data?,
        storageSlot: Int,
        fileName: String,
        progressExpectedBytes: UInt64?,
        exactExpectedBytes: UInt64?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        let task: URLSessionDownloadTask
        let isResumed = (resumeData != nil)
        if let resumeData {
            task = urlSession.downloadTask(withResumeData: resumeData)
        } else if let url {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            task = urlSession.downloadTask(with: request)
        } else {
            throw MediaOffloadError.invalidMediaURL
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamOffload/\(UUID().uuidString)", isDirectory: true)
        try StorageProtection.ensureDirectory(at: stagingDir, excludeFromBackup: true, protect: true)
        let destinationURL = stagingDir.appendingPathComponent(fileName)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = downloadRouter.registerAndCheckStart(
                    task: task,
                    destinationURL: destinationURL,
                    storageSlot: storageSlot,
                    isResumedTransfer: isResumed,
                    fallbackExpectedBytes: progressExpectedBytes,
                    exactExpectedBytes: exactExpectedBytes,
                    isTaskCancelled: Task.isCancelled,
                    onProgress: onProgress,
                    continuation: continuation
                )
                if shouldStart {
                    task.resume()
                }
            }
        } onCancel: { [downloadRouter] in
            downloadRouter.cancelTaskProducingResumeData(task)
        }
    }

    #if os(iOS)
    @MainActor
    private func listClipsViaDjiAppleMediaService(session: DJIStationSession) async throws -> [CameraMediaClip] {
        let browseOpID = UUID()
        let sessionID = DJICameraSessionID(session.cameraID)
        let epoch = DJIControlEpoch(session.connectionGeneration)
        let identity = DjiAppleMediaIdentity(
            session: sessionID,
            epoch: epoch,
            cameraID: session.cameraID.uuidString
        )
        let port = SessionDjiAppleMediaPort(
            session: session,
            identity: identity,
            ownerID: browseOpID
        )
        // Bind DjiAppleMediaService directly to the datalink's ingress slot so tickets are captured
        // on the raw receive queue before hopping to @MainActor, rejecting stale chunks.
        let ingressSlot = session.mediaIngressSlot ?? DjiAppleMediaIngressSlot()
        let service = DjiAppleMediaService(
            session: sessionID,
            port: port,
            ingress: ingressSlot,
            journal: { line in
                SessionLogStore.shared.append("offload", line)
            }
        )
        // Strongly retain `port` alongside `service` through `browse.close()` and `service.retire()`
        // so optimized Release builds cannot deallocate OpenCine's weak `port` reference mid-browse.
        let retention = ActiveMediaBrowseRetention(port: port, service: service)
        browseRetentions.entries[browseOpID] = retention

        @MainActor final class StreamingReorderBox {
            var filter = MediaManifestFrameFilter()
            var quietFlushTasks: [UInt8: Task<Void, Never>] = [:]
            var lastAdmission: DjiAppleMediaIngress?

            func cancelAllFlushes() {
                for task in quietFlushTasks.values {
                    task.cancel()
                }
                quietFlushTasks.removeAll()
            }
        }
        let reorderBox = StreamingReorderBox()

        session.installMediaFrameHandler(ownerID: browseOpID) { [weak service, weak reorderBox] frame, admission in
            guard let service, let reorderBox, let admission else { return }
            if reorderBox.lastAdmission != admission {
                reorderBox.cancelAllFlushes()
                reorderBox.lastAdmission = admission
            }
            switch reorderBox.filter.ingestForOpenCine(frame, admission: admission) {
            case .drop:
                return
            case .forwardImmediate(let immediate):
                if immediate.payload.count >= 5 {
                    let counter = immediate.payload[4]
                    reorderBox.quietFlushTasks.removeValue(forKey: counter)?.cancel()
                }
                _ = service.ingest(immediate, admission: admission)
            case .buffered(let counter):
                reorderBox.quietFlushTasks[counter]?.cancel()
                reorderBox.quietFlushTasks[counter] = Task { @MainActor [weak service, weak reorderBox] in
                    try? await hostSleep(for: .milliseconds(200))
                    guard !Task.isCancelled,
                          let service,
                          let reorderBox,
                          reorderBox.lastAdmission == admission
                    else { return }
                    reorderBox.quietFlushTasks.removeValue(forKey: counter)
                    let ordered = reorderBox.filter.flushBufferedChunks(forCounter: counter)
                    for orderedFrame in ordered {
                        _ = service.ingest(orderedFrame, admission: admission)
                    }
                }
            case .flush(let counter, let frames):
                reorderBox.quietFlushTasks.removeValue(forKey: counter)?.cancel()
                for orderedFrame in frames {
                    _ = service.ingest(orderedFrame, admission: admission)
                }
            }
        }
        defer {
            reorderBox.cancelAllFlushes()
            retention.retire { service, port in
                session.clearMediaFrameHandler(ownerID: browseOpID)
                service.retire()
                port.releaseOwnership()
            }
            browseRetentions.entries.removeValue(forKey: browseOpID)
        }

        let browse: any CameraMediaBrowse
        do {
            browse = try await retention.keepingPortAlive {
                try await service.openBrowse()
            }
        } catch {
            throw MediaOffloadError.browseUnavailable(error.localizedDescription)
        }

        // Run `browse.close()` in a non-cancelled MainActor task while strongly retaining `port`
        // so playback exit (`0x02/0x0C`) and fresh `0x02/0x80` verification complete cleanly even
        // when the browse task was cancelled for an upcoming Start Record.
        @MainActor func closeBrowseCleanly() async {
            let cleanup: Task<Void, Never> = Task { @MainActor in
                await retention.keepingPortAlive {
                    await browse.close()
                }
            }
            _ = await cleanup.value
        }

        var clips: [CameraMediaClip] = []
        var seenIDs = Set<String>()
        let singleSD = session.isSingleSDStorage

        do {
            let cursor = try await retention.keepingPortAlive {
                try await browse.catalog()
            }
            defer { cursor.close() }

            var pagesRead = 0
            while pagesRead < maxBrowsePages {
                try Task.checkCancellation()
                guard let delta = try await retention.keepingPortAlive({
                    try await cursor.next()
                }) else { break }
                pagesRead += 1
                for asset in delta.upserts {
                    if let record = service.mediaCatalogRecord(asset.id, binding: browse.binding) {
                        let clip = CameraMediaClip(
                            mediaFile: record.file,
                            cameraID: session.cameraID,
                            cameraNickname: session.camera.nickname,
                            singleSDStorage: singleSD
                        )
                        if seenIDs.insert(clip.id).inserted {
                            clips.append(clip)
                        }
                    }
                }
                if delta.complete { break }
            }
        } catch {
            await closeBrowseCleanly()
            throw error
        }

        await closeBrowseCleanly()
        return clips
    }
    #endif

    #if !os(iOS)
    /// Platform-neutral DUML manifest browse used when `OpenCineDJIApple` is not linked (macOS host).
    @MainActor
    private func listClipsViaManifestDirect(session: DJIStationSession) async throws -> [CameraMediaClip] {
        let browseOpID = UUID()
        let startGen = session.connectionGeneration
        var frameFilter = MediaManifestFrameFilter()

        session.setMediaBrowseActive(true, ownerID: browseOpID, expectedGeneration: startGen)
        session.setMediaWireHeld(true, ownerID: browseOpID, expectedGeneration: startGen)
        session.installMediaChunkFrameHandler(ownerID: browseOpID) { frame in
            _ = frameFilter.bufferForOrderedAssembly(frame)
        }

        // Run exit-playback and ownership release inside a non-cancelled MainActor cleanup task
        // so inspector/tracking/preview traffic never resumes before playback exit finishes.
        @MainActor func closeDirectBrowseCleanly() async {
            let cleanup = Task { @MainActor in
                session.clearMediaChunkFrameHandler(ownerID: browseOpID)
                if session.connectionGeneration == startGen && session.telemetry.recording.isConfirmedStopped {
                    let tracker = MediaPlaybackReturnTracker(session: session, expectedEpoch: startGen)
                    var exitAcked = false
                    for attempt in 1...3 {
                        guard tracker.isCurrent() else { break }
                        if !tracker.inPlayback() { break }
                        let acked = await tracker.exitPlayback()
                        exitAcked = exitAcked || acked
                        if !tracker.inPlayback() { break }
                        if attempt < 3 {
                            try? await hostSleep(for: .milliseconds(180))
                        }
                    }
                    tracker.completed(restored: !tracker.inPlayback() && exitAcked)
                }
                session.setMediaWireHeld(false, ownerID: browseOpID, expectedGeneration: startGen)
                session.setMediaBrowseActive(false, ownerID: browseOpID, expectedGeneration: startGen)
            }
            await cleanup.value
        }

        do {
            session.noteMediaPlaybackEntered()
            _ = try? await session.requestMediaPlaybackFrame(Commands.enterPlayback(seq: 0), timeout: .milliseconds(900))
            guard session.sendMediaQueryFrame(Commands.mediaList(counter: MediaListCommand.sdCounter, cursor: MediaListCommand.newestSD)) != nil else {
                throw MediaOffloadError.browseUnavailable("Datalink unavailable or camera not stopped.")
            }
            try await hostSleep(for: .milliseconds(300))
            _ = session.sendMediaQueryFrame(Commands.mediaListTrigger())
            try await hostSleep(for: .milliseconds(200))
            _ = session.sendMediaQueryFrame(Commands.mediaList(counter: MediaListCommand.internalCounter, cursor: MediaListCommand.newestInternal))
            try await hostSleep(for: .milliseconds(300))

            let assembler = frameFilter.makeOrderedAssembler()
            guard assembler.hasResponse else {
                throw MediaOffloadError.browseUnavailable("No media manifest chunks received.")
            }
            let files = MediaManifest.decodeStores(assembler: assembler)
            let singleSD = session.isSingleSDStorage
            let clips = files.map {
                CameraMediaClip(
                    mediaFile: $0,
                    cameraID: session.cameraID,
                    cameraNickname: session.camera.nickname,
                    singleSDStorage: singleSD
                )
            }
            await closeDirectBrowseCleanly()
            return clips
        } catch {
            await closeDirectBrowseCleanly()
            throw error
        }
    }
    #endif
}

#if os(iOS)
/// Bridges StageCam's `DJIStationSession` into OpenCine's `DjiAppleMediaPort` while enforcing
/// exclusive playback ownership, recording safety, and fresh post-exit `0x02/0x80` verification.
@MainActor
private final class SessionDjiAppleMediaPort: DjiAppleMediaPort {
    private weak var session: DJIStationSession?
    private let identity: DjiAppleMediaIdentity
    private let ownerID: UUID

    init(session: DJIStationSession, identity: DjiAppleMediaIdentity, ownerID: UUID) {
        self.session = session
        self.identity = identity
        self.ownerID = ownerID
    }

    var mediaFacts: DjiAppleMediaFacts? {
        guard let session,
              session.linkStatus.isConnected,
              session.connectionGeneration == identity.epoch.value
        else { return nil }
        let canQuery = session.telemetry.recording.isConfirmedStopped
            && !session.isCommandInFlight
            && !session.isControlCommandInFlight
            && !session.hasActiveGimbalNudge
            && !session.isTestingCapabilities
        return DjiAppleMediaFacts(
            identity: identity,
            canQuery: canQuery,
            bodyGalleryOpen: false,
            inPlayback: session.isInPlaybackMode,
            model: session.resolvedModel,
            sourcePolicy: DJIMediaSourcePolicy(
                model: session.resolvedModel,
                inPlayback: session.isInPlaybackMode,
                internalTotalMB: session.isSingleSDStorage ? 0 : 1
            )
        )
    }

    func mediaBrowseChanged(_ active: Bool, binding: MediaBrowseBinding, source: DjiAppleMediaIdentity) {
        guard source == identity, let session else { return }
        session.setMediaBrowseActive(active, ownerID: ownerID, expectedGeneration: identity.epoch.value)
        if !active {
            session.setMediaWireHeld(false, ownerID: ownerID, expectedGeneration: identity.epoch.value)
        }
    }

    func setMediaWireHeld(_ held: Bool, source: DjiAppleMediaIdentity) {
        guard source == identity, let session else { return }
        session.setMediaWireHeld(held, ownerID: ownerID, expectedGeneration: identity.epoch.value)
    }

    /// Fallback ownership release called strictly after `browse.close()` and `service.retire()`.
    func releaseOwnership() {
        guard let session else { return }
        session.setMediaWireHeld(false, ownerID: ownerID, expectedGeneration: identity.epoch.value)
        session.setMediaBrowseActive(false, ownerID: ownerID, expectedGeneration: identity.epoch.value)
    }

    func writeMedia(_ frame: Duml.Frame, source: DjiAppleMediaIdentity) throws {
        guard source == identity,
              let session,
              session.connectionGeneration == identity.epoch.value,
              session.sendMediaQueryFrame(frame) != nil
        else {
            throw MediaServiceError.retired
        }
    }

    func enterMediaPlayback(source: DjiAppleMediaIdentity, timeout: Duration) async throws -> Duml.Frame {
        guard source == identity,
              let session,
              session.connectionGeneration == identity.epoch.value
        else {
            throw MediaServiceError.retired
        }
        // Mark playback exit uncertain immediately upon entering playback so Start Recording
        // cannot fire until exitPlayback is sent and confirmed by a fresh post-exit 0x02/0x80.
        session.noteMediaPlaybackEntered()
        return try await session.requestMediaPlaybackFrame(Commands.enterPlayback(seq: 0), timeout: timeout)
    }

    func claimMediaReturn(
        binding: MediaBrowseBinding,
        source: DjiAppleMediaIdentity,
        operation: @escaping @MainActor (DjiAppleMediaReturnAuthority) async -> Void
    ) async {
        guard source == identity, let session else { return }
        let tracker = MediaPlaybackReturnTracker(
            session: session,
            expectedEpoch: identity.epoch.value
        )
        let authority = DjiAppleMediaReturnAuthority(
            isCurrent: { tracker.isCurrent() },
            inPlayback: { tracker.inPlayback() },
            pictureFresh: { tracker.pictureFresh() },
            exitPlayback: { await tracker.exitPlayback() },
            enableLiveView: { tracker.enableLiveView() },
            completed: { result in
                tracker.completed(restored: result == .restored)
            }
        )
        await operation(authority)
    }
}
#endif

