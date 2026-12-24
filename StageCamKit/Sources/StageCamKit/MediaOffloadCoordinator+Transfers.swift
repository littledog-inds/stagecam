import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMedia
#if canImport(AVFoundation)
import AVFoundation
#endif

@MainActor
extension MediaOffloadCoordinator {
    /// Streams `clip` at `quality` directly to a temporary file on disk, enforcing recording and
    /// storage guardrails and optionally remuxing matching take metadata losslessly.
    @discardableResult
    public func downloadClip(_ clip: CameraMediaClip, quality: OffloadQuality? = nil) async -> URL? {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        lastError = nil
        lastNotice = nil
        lastTransferPausedByBackgroundExpiration = false

        if let existingTask = activeDownloadTasks[key] {
            return await existingTask.value
        }

        if let block = recordingBlockReason() {
            lastError = block.message
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: resolvedQuality, status: .failed(block.message)
            )
            logStore?.append("offload", "download blocked: \(block.message)")
            return nil
        }

        // Check staging index health BEFORE downloading bytes over Wi-Fi so a corrupt/unreadable
        // index fails fast without wasting bandwidth or disk space.
        if indexLoadFailed {
            loadAndReconcilePersistedIndex()
            if indexLoadFailed {
                let err = MediaOffloadError.transferFailed(
                    "Existing offload staging index could not be recovered; refusing to overwrite staged clips."
                )
                lastError = err.localizedDescription
                transfers[key] = MediaOffloadTransferRecord(
                    id: key, clip: clip, quality: resolvedQuality, status: .failed(err.localizedDescription)
                )
                logStore?.append("offload", "download blocked before transfer: \(err.localizedDescription)")
                return nil
            }
        }

        if resolvedQuality == .proxyLRF && !clip.hasProxy {
            let err = MediaOffloadError.proxyUnavailable(fileName: clip.fileName)
            lastError = err.localizedDescription
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: resolvedQuality, status: .failed(err.localizedDescription)
            )
            return nil
        }

        guard let session = sessionsProvider().first(where: { $0.cameraID == clip.cameraID }),
              let host = session.connectedHost
        else {
            let err = MediaOffloadError.cameraDisconnected(nickname: clip.cameraNickname)
            lastError = err.localizedDescription
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: resolvedQuality, status: .failed(err.localizedDescription)
            )
            return nil
        }

        // Capture tagging decision and matched take up front so preflight storage reservation and
        // post-download remuxing always agree even if the operator toggles settings mid-transfer.
        let matchResolution = sidecarMatchResolution(for: clip)
        let plannedMetadataMatch: (take: ShowTakeSidecar, camera: TakeCameraRecord?)? =
            (embedTakeMetadata && clip.isVideo) ? matchingTake(for: clip) : nil
        let ambiguousMatchSkippedTagging = embedTakeMetadata
            && clip.isVideo
            && plannedMetadataMatch == nil
            && matchResolution.isAmbiguous
        let willRemux = (plannedMetadataMatch != nil)

        let effectiveAvail = effectiveAvailableBytes(excluding: key, refresh: true)
        let preflight = DeviceStoragePreflight.evaluate(
            availableBytes: effectiveAvail,
            requiredBytes: clip.estimatedBytes(for: resolvedQuality),
            quality: resolvedQuality,
            willRemuxMetadata: willRemux
        )
        if preflight.severity == .blocked {
            let err = MediaOffloadError.insufficientStorage(
                requiredBytes: preflight.estimatedRequiredBytes ?? 0,
                availableBytes: preflight.availableBytes ?? 0
            )
            lastError = preflight.message ?? err.localizedDescription
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: resolvedQuality, status: .failed(lastError!)
            )
            logStore?.append("offload", "storage preflight blocked: \(lastError!)")
            return nil
        } else if preflight.severity == .warning, let warning = preflight.message {
            lastNotice = warning
        }

        let singleSD = session.isSingleSDStorage
        let currentGen = session.connectionGeneration
        let estimatedDownloadBytes = clip.estimatedBytes(for: resolvedQuality) ?? 0
        let totalReservedBytes = preflight.estimatedRequiredBytes ?? estimatedDownloadBytes
        activeReservationsByKey[key] = ActiveStorageReservation(
            downloadBytes: estimatedDownloadBytes,
            totalReservedBytes: totalReservedBytes,
            willRemux: willRemux
        )

        // Bind saved resumeData to the exact camera host and connection generation so a DHCP IP
        // change or reconnect never resumes against a different camera body. Discard saved resume
        // state if its resolved storage slot conflicts with confirmed storage or single-SD policy.
        let savedResume = resumeStateByKey.removeValue(forKey: key)
        let priorResume: Data?
        let startingBytes: UInt64
        var effectiveClip = clip
        let resumeSlotCompatible: Bool = {
            guard let savedSlot = savedResume?.resolvedStorageSlot else { return true }
            if singleSD { return savedSlot == 0 }
            if clip.storageKnown { return savedSlot == clip.storageSlot }
            return true
        }()
        if let savedResume,
           savedResume.host == host,
           savedResume.connectionGeneration == currentGen,
           resumeSlotCompatible
        {
            priorResume = savedResume.data
            startingBytes = savedResume.bytesWritten
            if !singleSD && !clip.storageKnown, let resolvedSlot = savedResume.resolvedStorageSlot {
                effectiveClip.storageSlot = resolvedSlot
            }
        } else {
            priorResume = nil
            startingBytes = 0
        }
        activeWrittenBytesByKey[key] = startingBytes
        cancelReasons.removeValue(forKey: key)

        // Capture any previously completed snapshot BEFORE overwriting `transfers[key]` so:
        // - cancelling an in-flight replacement restores the previous completed file, and
        // - completing a replacement deletes the superseded staged file ONLY after index commit.
        if case .completed(let existingURL, let existingTagged) = transfers[key]?.status {
            let existingMeta = completedMetadataByKey[key]
                ?? CompletedClipMetadata(metadataTagged: existingTagged)
            previousCompletedByKey[key] = CompletedTransferSnapshot(
                localFileURL: existingURL,
                metadataTagged: existingTagged,
                metadata: existingMeta,
                persistedEntry: persistedEntriesByKey[key]
            )
        }
        let priorCompleted = previousCompletedByKey[key]

        let downloadOpID = UUID()
        activeDownloadOperationIDs[key] = downloadOpID

        let initialProgress = MediaTransferProgress(
            bytesWritten: startingBytes,
            totalBytesExpected: clip.estimatedBytes(for: resolvedQuality)
        )
        clearProgressThrottle(forKey: key, removeModel: false)
        let progressModel = MediaOffloadTransferProgress(transferID: key, progress: initialProgress)
        progressStateByKey[key] = progressModel
        progressThrottleByKey[key] = ProgressThrottleState(
            lastPublishedAt: progressClock(),
            pendingProgress: nil,
            trailingFlushTask: nil
        )
        transfers[key] = MediaOffloadTransferRecord(
            id: key,
            clip: clip,
            quality: resolvedQuality,
            status: .downloading(progress: initialProgress)
        )

        let bgAssertion = BackgroundTaskAssertion.begin(
            name: "StageCam.Offload.\(clip.fileName)",
            driver: backgroundTaskDriver
        ) { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleBackgroundExpiration(forKey: key, operationID: downloadOpID)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleBackgroundExpiration(forKey: key, operationID: downloadOpID)
                }
            }
        }

        let task = Task<URL?, Never> { @MainActor [weak self] in
            defer {
                bgAssertion.end()
                if let self, self.activeDownloadOperationIDs[key] == downloadOpID {
                    self.clearProgressThrottle(forKey: key, removeModel: true)
                    self.activeDownloadTasks.removeValue(forKey: key)
                    self.activeDownloadOperationIDs.removeValue(forKey: key)
                    self.activeReservationsByKey.removeValue(forKey: key)
                    self.activeWrittenBytesByKey.removeValue(forKey: key)
                    self.cancelReasons.removeValue(forKey: key)
                    self.refreshAvailableStorage()
                }
            }
            guard let self else { return nil }

            do {
                let outcome = try await self.transport.downloadClip(
                    effectiveClip,
                    host: host,
                    quality: resolvedQuality,
                    singleSDStorage: singleSD,
                    resumeData: priorResume,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.activeDownloadOperationIDs[key] == downloadOpID,
                                  self.cancelReasons[key] == nil,
                                  let activeTask = self.activeDownloadTasks[key]
                            else { return }
                            self.activeWrittenBytesByKey[key] = progress.bytesWritten
                            // Dynamically grow reservation if actual HTTP Content-Length or written
                            // bytes exceed the initial estimate, and abort immediately before
                            // consuming headroom (never delayed by progress UI throttling).
                            if let currentRes = self.activeReservationsByKey[key] {
                                let actualDownload = max(
                                    currentRes.downloadBytes,
                                    progress.bytesWritten,
                                    progress.totalBytesExpected ?? 0
                                )
                                if actualDownload > currentRes.downloadBytes {
                                    let neededTotal: UInt64
                                    if currentRes.willRemux {
                                        let (doubled, overflow) = actualDownload.multipliedReportingOverflow(by: 2)
                                        neededTotal = overflow ? UInt64.max : doubled
                                    } else {
                                        neededTotal = actualDownload
                                    }
                                    self.activeReservationsByKey[key] = ActiveStorageReservation(
                                        downloadBytes: actualDownload,
                                        totalReservedBytes: neededTotal,
                                        willRemux: currentRes.willRemux
                                    )
                                    let availNow = self.effectiveAvailableBytes(excluding: key, refresh: true)
                                    let remainingNeeded = neededTotal > progress.bytesWritten
                                        ? (neededTotal - progress.bytesWritten)
                                        : 0
                                    let liveCheck = DeviceStoragePreflight.evaluate(
                                        availableBytes: availNow,
                                        requiredBytes: remainingNeeded,
                                        quality: resolvedQuality,
                                        willRemuxMetadata: false
                                    )
                                    if liveCheck.severity == .blocked {
                                        self.cancelReasons[key] = .insufficientStorage(
                                            requiredBytes: neededTotal,
                                            availableBytes: availNow ?? 0
                                        )
                                        self.clearProgressThrottle(forKey: key, removeModel: false)
                                        activeTask.cancel()
                                        return
                                    }
                                }
                            }
                            self.publishThrottledProgress(
                                forKey: key,
                                operationID: downloadOpID,
                                progress: progress
                            )
                        }
                    }
                )

                // Always flush/cancel any pending byte-progress timer immediately once download completes.
                self.clearProgressThrottle(forKey: key, removeModel: true)

                // Never publish `.completed` if this download was cancelled, superseded by a newer
                // operation token, or its camera session disconnected/reconnected mid-transfer.
                guard self.activeDownloadOperationIDs[key] == downloadOpID else {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    return nil
                }
                if Task.isCancelled || self.cancelReasons[key] != nil {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    self.applyCancellationState(
                        key: key,
                        clip: clip,
                        quality: resolvedQuality,
                        host: host,
                        connectionGeneration: currentGen,
                        resumeData: nil,
                        bytesWritten: 0,
                        resolvedStorageSlot: outcome.resolvedStorageSlot
                    )
                    return nil
                }
                guard self.isSessionCurrent(
                    cameraID: clip.cameraID,
                    expectedHost: host,
                    expectedGeneration: currentGen
                ) else {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    let err = MediaOffloadError.cameraDisconnected(nickname: clip.cameraNickname)
                    self.lastError = err.localizedDescription
                    self.transfers[key] = MediaOffloadTransferRecord(
                        id: key,
                        clip: clip,
                        quality: resolvedQuality,
                        status: .failed(err.localizedDescription)
                    )
                    return nil
                }

                // Reject empty, truncated, or oversized downloads against known exact manifest size.
                guard outcome.bytesWritten > 0 else {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    throw MediaOffloadError.transferFailed("Downloaded file is empty (0 bytes).")
                }
                if let exactExpected = clip.exactManifestBytes(for: resolvedQuality),
                   outcome.bytesWritten != exactExpected
                {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    let adjective = outcome.bytesWritten < exactExpected ? "incomplete" : "size mismatch"
                    throw MediaOffloadError.transferFailed(
                        "Downloaded file \(adjective) (\(CameraMediaClip.formatByteCount(outcome.bytesWritten)) vs expected \(CameraMediaClip.formatByteCount(exactExpected)))."
                    )
                }

                // If startup index recovery previously failed, retry recovery BEFORE promoting any
                // new file into `Ready/` so reconciliation never deletes the newly staged folder.
                if self.indexLoadFailed {
                    self.loadAndReconcilePersistedIndex()
                    if self.indexLoadFailed {
                        try? FileManager.default.removeItem(at: outcome.localFileURL)
                        throw MediaOffloadError.transferFailed(
                            "Existing offload staging index could not be recovered; refusing to overwrite staged clips."
                        )
                    }
                }

                // Record the actual resolved storage slot (e.g. after dual-mount SD -> Internal fallback)
                // so persisted ready clips display and reconcile the true source mount after relaunch.
                var persistedClip = clip
                if !singleSD && !clip.storageKnown && outcome.resolvedStorageSlot != clip.storageSlot {
                    persistedClip.storageSlot = outcome.resolvedStorageSlot
                }

                // At this point the clip is completely downloaded and size-validated on disk.
                // Immediately promote and durably index the validated untagged clip BEFORE any
                // asynchronous local metadata remuxing so even a hard iOS termination during
                // background expiration or remuxing leaves the clip recoverable on next launch.
                let rawPromoted = try self.promoteCompletedClipToStaging(
                    from: outcome.localFileURL,
                    clip: persistedClip,
                    quality: resolvedQuality,
                    metadataTagged: false
                )
                let rawMetadata = CompletedClipMetadata(
                    metadataTagged: false,
                    takeTitle: nil,
                    embeddedGPS: false
                )
                let rawEntry = PersistedReadyClipEntry(
                    transferID: key,
                    clip: persistedClip,
                    quality: resolvedQuality,
                    relativePath: rawPromoted.relativePath,
                    metadataTagged: false,
                    embeddedTakeTitle: nil,
                    embeddedGPSLocation: false,
                    completedAtUTC: Date(),
                    fileSizeBytes: rawPromoted.fileSizeBytes
                )

                // Commit the durable index for the raw validated clip BEFORE removing any prior copy.
                let priorEntry = priorCompleted?.persistedEntry ?? self.persistedEntriesByKey[key]
                let priorURL = self.previousCompletedByKey[key]?.localFileURL ?? priorCompleted?.localFileURL
                do {
                    self.persistedEntriesByKey[key] = rawEntry
                    try self.persistReadyIndex()
                } catch {
                    if let priorEntry {
                        self.persistedEntriesByKey[key] = priorEntry
                    } else {
                        self.persistedEntriesByKey.removeValue(forKey: key)
                    }
                    self.removeStagedFile(at: rawPromoted.url)
                    let msg = "Could not persist offload staging index: \(error.localizedDescription)"
                    self.lastError = msg
                    if let prior = priorCompleted, FileManager.default.fileExists(atPath: prior.localFileURL.path) {
                        self.completedMetadataByKey[key] = prior.metadata
                        self.transfers[key] = MediaOffloadTransferRecord(
                            id: key,
                            clip: clip,
                            quality: resolvedQuality,
                            status: .completed(
                                localFileURL: prior.localFileURL,
                                metadataTagged: prior.metadataTagged
                            )
                        )
                        self.logStore?.append("offload", "index persist failed for \(clip.fileName); kept prior completed copy: \(error.localizedDescription)")
                        return nil
                    }
                    throw MediaOffloadError.transferFailed(msg)
                }

                var activeURL = rawPromoted.url
                var activeEntry = rawEntry
                var activeMetadata = rawMetadata
                var metadataTagged = false

                if ambiguousMatchSkippedTagging {
                    self.lastNotice = "Downloaded \(clip.fileName) without automatic metadata/GPS because multiple takes matched. Confirm the take before re-tagging."
                    self.logStore?.append("offload", "skipped automatic metadata/GPS tagging for \(clip.fileName): ambiguous multi-take match")
                } else if let plannedMatch = plannedMetadataMatch {
                    // Re-check current offload mode, live take sidecar, and GPS policy AT REMUX TIME
                    // directly against `takesProvider()` so disabling GPS or switching to Original
                    // mid-download ALWAYS wins over any cached or pre-download snapshot.
                    let currentVideoPrefs = self.metadataPreferencesProvider?()
                    let stillTagging = self.embedTakeMetadata && (currentVideoPrefs?.output.offloadMode != .original)
                    let liveTakes = self.takesProvider()
                    let freshCandidate = TakeSidecarMatcher.resolve(clip: clip, in: liveTakes).candidates
                        .first(where: { $0.take.id == plannedMatch.take.id })
                    let freshTake = freshCandidate?.take
                        ?? liveTakes.first(where: { $0.id == plannedMatch.take.id })
                    let freshCamera = freshCandidate?.camera
                        ?? freshTake?.cameras.first(where: { $0.cameraID == clip.cameraID })
                        ?? plannedMatch.camera

                    if !stillTagging {
                        self.lastNotice = "Downloaded \(clip.fileName) as untouched original (tagging disabled before remux)."
                        self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): offloadMode switched to original mid-download")
                    } else if let freshTake {
                        if self.recordingBlockReason() != nil {
                            self.lastNotice = "Downloaded \(clip.fileName), but skipped lossless metadata tagging because recording started."
                            self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): recording started")
                        } else if let protectedReason = QuickTimeContainerSafety.protected360RejectionReason(for: activeURL) {
                            self.lastNotice = "Downloaded \(clip.fileName) untouched (\(protectedReason))."
                            self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): \(protectedReason)")
                        } else if self.thermalStateProvider() == .serious || self.thermalStateProvider() == .critical {
                            self.lastNotice = "Downloaded \(clip.fileName), but paused QuickTime metadata stamping because iPad thermal state is elevated."
                            self.logStore?.append("offload", "metadata injection paused for \(clip.fileName): thermal state elevated")
                        } else {
                            // Re-verify sufficient free disk space exists for the temporary remux copy.
                            let availBeforeRemux = self.effectiveAvailableBytes(excluding: key, refresh: true)
                            let remuxCheck = DeviceStoragePreflight.evaluate(
                                availableBytes: availBeforeRemux,
                                requiredBytes: outcome.bytesWritten,
                                quality: resolvedQuality,
                                willRemuxMetadata: false
                            )
                            if remuxCheck.severity == .blocked {
                                self.lastNotice = "Downloaded \(clip.fileName), but skipped lossless metadata tagging because iPad storage is too tight for a temporary copy."
                            } else {
                                // Enforce triple-gate GPS consent at embed time:
                                // takePolicy AND currentPreference AND explicitVideoEmbedConsent.
                                let currentLocationEnabled = self.locationTaggingEnabledProvider?() ?? true
                                let effectiveAllowGPS: Bool = {
                                    guard freshTake.locationTaggingEnabled else { return false }
                                    if let policy = freshTake.metadataPolicy {
                                        guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
                                    }
                                    guard currentLocationEnabled else { return false }
                                    if let currentVideoPrefs {
                                        guard currentVideoPrefs.sensitive.embedGPSInVideo else { return false }
                                    }
                                    return true
                                }()
                                let sanitizedTakeForEmbed = freshTake.sanitizedForPrivacy(
                                    locationTaggingEnabled: effectiveAllowGPS
                                )
                                let clipContext = ClipMetadataContext(
                                    clipStartUTC: persistedClip.createdAt,
                                    clipDurationSeconds: persistedClip.durationSeconds
                                )

                                self.transfers[key] = MediaOffloadTransferRecord(
                                    id: key,
                                    clip: clip,
                                    quality: resolvedQuality,
                                    status: .taggingMetadata
                                )
                                let taggedName = clip.exportFileName(for: resolvedQuality, taggedAsQuickTime: true)
                                let taggedTempURL = FileManager.default.temporaryDirectory
                                    .appendingPathComponent("stagecam-tagged-\(UUID().uuidString)-\(taggedName)")
                                self.localRemuxingKeys.insert(key)
                                defer { self.localRemuxingKeys.remove(key) }
                                do {
                                    if let legacyInjector = self.customLegacyMetadataInjector {
                                        try await legacyInjector(
                                            activeURL,
                                            taggedTempURL,
                                            sanitizedTakeForEmbed,
                                            freshCamera
                                        )
                                    } else {
                                        try await self.contextualMetadataInjector(
                                            activeURL,
                                            taggedTempURL,
                                            sanitizedTakeForEmbed,
                                            freshCamera,
                                            clipContext,
                                            currentVideoPrefs,
                                            effectiveAllowGPS
                                        )
                                    }
                                    if FileManager.default.fileExists(atPath: taggedTempURL.path) {
                                        // Respect explicit user cancellation before replacing the raw staged clip.
                                        if self.cancelReasons[key] == .userCancel {
                                            try? FileManager.default.removeItem(at: taggedTempURL)
                                        } else {
                                            do {
                                                let taggedPromoted = try self.promoteCompletedClipToStaging(
                                                    from: taggedTempURL,
                                                    clip: persistedClip,
                                                    quality: resolvedQuality,
                                                    metadataTagged: true
                                                )
                                                let hasGPS = effectiveAllowGPS
                                                    && sanitizedTakeForEmbed.locationTaggingEnabled
                                                    && (sanitizedTakeForEmbed.startLocation != nil || !sanitizedTakeForEmbed.locationTrack.isEmpty)
                                                let taggedMeta = CompletedClipMetadata(
                                                    metadataTagged: true,
                                                    takeTitle: sanitizedTakeForEmbed.displayTitle,
                                                    embeddedGPS: hasGPS
                                                )
                                                let taggedEntry = PersistedReadyClipEntry(
                                                    transferID: key,
                                                    clip: persistedClip,
                                                    quality: resolvedQuality,
                                                    relativePath: taggedPromoted.relativePath,
                                                    metadataTagged: true,
                                                    embeddedTakeTitle: sanitizedTakeForEmbed.displayTitle,
                                                    embeddedGPSLocation: hasGPS,
                                                    completedAtUTC: Date(),
                                                    fileSizeBytes: taggedPromoted.fileSizeBytes
                                                )
                                                // Commit the index with the tagged copy BEFORE deleting the raw copy.
                                                do {
                                                    self.persistedEntriesByKey[key] = taggedEntry
                                                    try self.persistReadyIndex()
                                                    let oldRawURL = activeURL
                                                    activeURL = taggedPromoted.url
                                                    activeEntry = taggedEntry
                                                    activeMetadata = taggedMeta
                                                    metadataTagged = true
                                                    if oldRawURL != activeURL {
                                                        self.removeStagedFile(at: oldRawURL)
                                                    }
                                                } catch {
                                                    // Roll back to the already-committed raw staged clip.
                                                    self.persistedEntriesByKey[key] = activeEntry
                                                    self.removeStagedFile(at: taggedPromoted.url)
                                                    self.lastNotice = "Downloaded \(clip.fileName), but could not commit tagged metadata index: \(error.localizedDescription)"
                                                    self.logStore?.append("offload", "tagged index commit failed for \(clip.fileName); retained validated raw clip")
                                                }
                                            } catch {
                                                // Empty/unreadable tagged output: discard it and preserve the validated raw clip!
                                                try? FileManager.default.removeItem(at: taggedTempURL)
                                                self.lastNotice = "Downloaded \(clip.fileName), but lossless metadata tagging produced an unreadable file and was skipped."
                                                self.logStore?.append("offload", "tagged clip promotion failed for \(clip.fileName); retained validated raw clip: \(error.localizedDescription)")
                                            }
                                        }
                                    }
                                } catch is CancellationError {
                                    try? FileManager.default.removeItem(at: taggedTempURL)
                                    guard self.activeDownloadOperationIDs[key] == downloadOpID else {
                                        _ = self.rollbackCommittedEntry(
                                            key: key,
                                            activeURL: activeURL,
                                            activeEntry: activeEntry,
                                            priorEntry: priorEntry
                                        )
                                        return nil
                                    }
                                    if self.cancelReasons[key] == .userCancel {
                                        let rolledBack = self.rollbackCommittedEntry(
                                            key: key,
                                            activeURL: activeURL,
                                            activeEntry: activeEntry,
                                            priorEntry: priorEntry
                                        )
                                        if rolledBack {
                                            self.applyCancellationState(
                                                key: key, clip: clip, quality: resolvedQuality,
                                                host: host, connectionGeneration: currentGen,
                                                resumeData: nil, bytesWritten: 0,
                                                resolvedStorageSlot: outcome.resolvedStorageSlot
                                            )
                                        } else {
                                            // On-disk index still references `activeURL`; keep memory and UI
                                            // consistent with the durable copy rather than stranding it.
                                            self.previousCompletedByKey[key] = CompletedTransferSnapshot(
                                                localFileURL: activeURL,
                                                metadataTagged: metadataTagged,
                                                metadata: activeMetadata,
                                                persistedEntry: activeEntry
                                            )
                                            self.ownedTempFiles.insert(activeURL)
                                            self.completedMetadataByKey[key] = activeMetadata
                                            self.transfers[key] = MediaOffloadTransferRecord(
                                                id: key,
                                                clip: clip,
                                                quality: resolvedQuality,
                                                status: .completed(localFileURL: activeURL, metadataTagged: metadataTagged)
                                            )
                                            self.lastError = "Could not roll back offload index after cancellation; kept downloaded clip on disk."
                                        }
                                        return nil
                                    }
                                    // Background expiration or recording start during local remux: keep
                                    // the already-staged, already-indexed validated untagged clip safely!
                                    let reasonLabel: String = (self.cancelReasons[key] == .backgroundExpired)
                                        ? "iOS background time expired"
                                        : "recording started"
                                    self.lastNotice = "Downloaded \(clip.fileName), but skipped lossless metadata tagging because \(reasonLabel)."
                                    self.logStore?.append("offload", "metadata injection cancelled for \(clip.fileName) (\(reasonLabel)); kept validated raw clip")
                                } catch {
                                    // Never lose a downloaded clip if passthrough remuxing rejects a codec/container.
                                    try? FileManager.default.removeItem(at: taggedTempURL)
                                    if self.activeDownloadOperationIDs[key] == downloadOpID {
                                        self.lastNotice = "Downloaded \(clip.fileName), but lossless metadata tagging was skipped: \(error.localizedDescription)"
                                        self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): \(error.localizedDescription)")
                                    }
                                }
                            }
                        }
                    } else {
                        self.lastNotice = "Downloaded \(clip.fileName) without metadata tagging because the matching take sidecar is no longer available."
                        self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): matched take removed mid-download")
                    }
                }

                // Final ownership and explicit user-cancel check before publishing `.completed`.
                // Intentionally does NOT fail or delete if the camera disconnected during local tagging.
                guard self.activeDownloadOperationIDs[key] == downloadOpID else {
                    _ = self.rollbackCommittedEntry(
                        key: key,
                        activeURL: activeURL,
                        activeEntry: activeEntry,
                        priorEntry: priorEntry
                    )
                    return nil
                }
                if self.cancelReasons[key] == .userCancel {
                    let rolledBack = self.rollbackCommittedEntry(
                        key: key,
                        activeURL: activeURL,
                        activeEntry: activeEntry,
                        priorEntry: priorEntry
                    )
                    if rolledBack {
                        self.applyCancellationState(
                            key: key,
                            clip: clip,
                            quality: resolvedQuality,
                            host: host,
                            connectionGeneration: currentGen,
                            resumeData: nil,
                            bytesWritten: 0,
                            resolvedStorageSlot: outcome.resolvedStorageSlot
                        )
                    } else {
                        self.previousCompletedByKey[key] = CompletedTransferSnapshot(
                            localFileURL: activeURL,
                            metadataTagged: metadataTagged,
                            metadata: activeMetadata,
                            persistedEntry: activeEntry
                        )
                        self.ownedTempFiles.insert(activeURL)
                        self.completedMetadataByKey[key] = activeMetadata
                        self.transfers[key] = MediaOffloadTransferRecord(
                            id: key,
                            clip: clip,
                            quality: resolvedQuality,
                            status: .completed(localFileURL: activeURL, metadataTagged: metadataTagged)
                        )
                        self.lastError = "Could not roll back offload index after cancellation; kept downloaded clip on disk."
                    }
                    return nil
                }

                // Index is already durably committed; now it is safe to delete any superseded prior copy.
                if let priorURL, priorURL != activeURL {
                    self.removeStagedFile(at: priorURL)
                }
                self.previousCompletedByKey[key] = CompletedTransferSnapshot(
                    localFileURL: activeURL,
                    metadataTagged: metadataTagged,
                    metadata: activeMetadata,
                    persistedEntry: activeEntry
                )
                self.ownedTempFiles.insert(activeURL)
                self.completedMetadataByKey[key] = activeMetadata
                self.transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: persistedClip,
                    quality: resolvedQuality,
                    status: .completed(localFileURL: activeURL, metadataTagged: metadataTagged)
                )
                self.logStore?.append(
                    "offload",
                    "completed \(clip.fileName) quality=\(resolvedQuality.rawValue) bytes=\(outcome.bytesWritten) slot=\(outcome.resolvedStorageSlot) tagged=\(metadataTagged) gps=\(activeMetadata.embeddedGPS)"
                )
                return activeURL
            } catch let cancelled as MediaTransferCancelledError {
                guard self.activeDownloadOperationIDs[key] == downloadOpID else { return nil }
                self.applyCancellationState(
                    key: key,
                    clip: clip,
                    quality: resolvedQuality,
                    host: host,
                    connectionGeneration: currentGen,
                    resumeData: cancelled.resumeData,
                    bytesWritten: max(cancelled.bytesWritten, self.activeWrittenBytesByKey[key] ?? 0),
                    resolvedStorageSlot: cancelled.resolvedStorageSlot ?? effectiveClip.storageSlot
                )
                return nil
            } catch let interrupted as MediaTransferInterruptedError {
                guard self.activeDownloadOperationIDs[key] == downloadOpID else { return nil }
                let savedBytes = max(interrupted.bytesWritten, self.activeWrittenBytesByKey[key] ?? 0)
                let resolvedSlot = interrupted.resolvedStorageSlot ?? effectiveClip.storageSlot
                if self.cancelReasons[key] != nil {
                    self.applyCancellationState(
                        key: key,
                        clip: clip,
                        quality: resolvedQuality,
                        host: host,
                        connectionGeneration: currentGen,
                        resumeData: interrupted.resumeData,
                        bytesWritten: savedBytes,
                        resolvedStorageSlot: resolvedSlot
                    )
                    return nil
                }
                self.resumeStateByKey[key] = SavedResumeState(
                    data: interrupted.resumeData,
                    host: host,
                    connectionGeneration: currentGen,
                    bytesWritten: savedBytes,
                    resolvedStorageSlot: resolvedSlot
                )
                self.lastError = interrupted.localizedDescription
                self.transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: resolvedQuality,
                    status: .paused(
                        resumeBytes: savedBytes,
                        reason: "Network interrupted — \(interrupted.underlyingDescription)"
                    )
                )
                self.logStore?.append(
                    "offload",
                    "download interrupted \(clip.fileName) (resumeData=\(interrupted.resumeData.count)B bytes=\(savedBytes)): \(interrupted.underlyingDescription)"
                )
                return nil
            } catch is CancellationError {
                guard self.activeDownloadOperationIDs[key] == downloadOpID else { return nil }
                self.applyCancellationState(
                    key: key,
                    clip: clip,
                    quality: resolvedQuality,
                    host: host,
                    connectionGeneration: currentGen,
                    resumeData: nil,
                    bytesWritten: 0,
                    resolvedStorageSlot: effectiveClip.storageSlot
                )
                return nil
            } catch {
                guard self.activeDownloadOperationIDs[key] == downloadOpID else { return nil }
                self.lastError = error.localizedDescription
                // If a replacement re-pull fails while a previous completed copy still exists on
                // disk, keep the prior copy exportable while surfacing the error banner!
                if let prev = self.previousCompletedByKey[key],
                   FileManager.default.fileExists(atPath: prev.localFileURL.path)
                {
                    self.completedMetadataByKey[key] = prev.metadata
                    self.transfers[key] = MediaOffloadTransferRecord(
                        id: key,
                        clip: clip,
                        quality: resolvedQuality,
                        status: .completed(
                            localFileURL: prev.localFileURL,
                            metadataTagged: prev.metadataTagged
                        )
                    )
                } else {
                    self.transfers[key] = MediaOffloadTransferRecord(
                        id: key,
                        clip: clip,
                        quality: resolvedQuality,
                        status: .failed(error.localizedDescription)
                    )
                }
                self.logStore?.append("offload", "download failed \(clip.fileName): \(error.localizedDescription)")
                return nil
            }
        }

        activeDownloadTasks[key] = task
        return await task.value
    }

    /// Pauses an active transfer and retains resume data (if supported by the camera HTTP server).
}
