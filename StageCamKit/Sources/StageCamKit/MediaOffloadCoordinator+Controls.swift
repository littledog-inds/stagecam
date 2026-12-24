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
    public func pauseTransfer(for clip: CameraMediaClip, quality: OffloadQuality? = nil) {
        let key = transferKey(for: clip, quality: quality ?? selectedQuality)
        guard let task = activeDownloadTasks[key] else { return }
        cancelReasons[key] = .userPause
        task.cancel()
    }

    /// Cancels an active or paused transfer, discarding any resume data.
    /// - If a replacement download is active while a previous completed copy still exists, cancelling
    ///   aborts the replacement and restores the previous completed copy.
    /// - If no transfer is active, explicitly deletes the completed temp file and resets to `.idle`.
    public func cancelTransfer(for clip: CameraMediaClip, quality: OffloadQuality? = nil) {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        resumeStateByKey.removeValue(forKey: key)
        activeWrittenBytesByKey.removeValue(forKey: key)
        if let task = activeDownloadTasks[key] {
            cancelReasons[key] = .userCancel
            task.cancel()
        } else {
            let currentStatus = transfers[key]?.status
            let isDeletingCompletedRow: Bool = {
                if case .completed = currentStatus { return true }
                return false
            }()
            // If discarding a paused/failed replacement while a previous completed copy still
            // exists on disk, restore the prior completed copy instead of deleting it!
            if !isDeletingCompletedRow,
               let prev = previousCompletedByKey[key],
               FileManager.default.fileExists(atPath: prev.localFileURL.path)
            {
                completedMetadataByKey[key] = prev.metadata
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: resolvedQuality,
                    status: .completed(
                        localFileURL: prev.localFileURL,
                        metadataTagged: prev.metadataTagged
                    )
                )
            } else {
                if let existingURL = previousCompletedByKey.removeValue(forKey: key)?.localFileURL
                    ?? transfers[key]?.status.completedFileURL
                {
                    removeStagedFile(at: existingURL)
                }
                completedMetadataByKey.removeValue(forKey: key)
                if persistedEntriesByKey.removeValue(forKey: key) != nil {
                    try? persistReadyIndex()
                }
                transfers[key] = MediaOffloadTransferRecord(
                    id: key, clip: clip, quality: resolvedQuality, status: .idle
                )
            }
            refreshAvailableStorage()
        }
    }

    /// Hard safety guardrail: immediately cancels any active clip browse and all in-flight HTTP
    /// downloads the moment recording starts (or telemetry enters `.unknown`), preserving Wi-Fi
    /// bandwidth for control and live preview.
    public func cancelActiveTransfersForRecording() {
        let hadWork = (browsingTask != nil) || !activeDownloadTasks.isEmpty
        // Invalidate stale browse publication while keeping `browsingCameraID` owned by
        // `browsingTaskOwnerID` until `browseClips` drains so `cancelAndDrain(for:)` still awaits it.
        browsingOperationID = nil
        browsingTask?.cancel()

        for (key, task) in activeDownloadTasks {
            clearProgressThrottle(forKey: key, removeModel: false)
            if cancelReasons[key] != .userCancel {
                cancelReasons[key] = .recordingStarted
                // Preserve `.taggingMetadata` visually while local remux unwinds into the
                // already-staged raw clip, rather than falsely showing `.paused`.
                if !localRemuxingKeys.contains(key), var record = transfers[key] {
                    record.status = .paused(
                        resumeBytes: 0,
                        reason: "Paused automatically — recording started."
                    )
                    transfers[key] = record
                }
            }
            task.cancel()
        }

        if hadWork {
            lastNotice = "Clip offload paused automatically because recording started."
            logStore?.append("offload", "cancelled active offload transfers because recording started")
        }
    }

    /// Cancels all active offload work, blocks any new browse/download from starting while draining,
    /// and awaits BOTH in-progress media browse cleanup (such as `0x02/0x0C` exit-playback) AND
    /// active HTTP download tasks BEFORE returning so recording Start never overlaps offload work.
    public func cancelAndDrainForRecording() async {
        recordingDrainDepth += 1
        defer { recordingDrainDepth = max(0, recordingDrainDepth - 1) }

        while true {
            let browseToDrain = browsingTask
            let downloadsToDrain = Array(activeDownloadTasks.values)
            cancelActiveTransfersForRecording()
            if browseToDrain == nil && downloadsToDrain.isEmpty {
                break
            }
            if let browseToDrain {
                _ = try? await browseToDrain.value
            }
            for downloadTask in downloadsToDrain {
                _ = await downloadTask.value
            }
        }
    }

    /// Cancels any in-flight browse or active network downloads belonging to `cameraID` (for
    /// example when disconnecting an ephemeral Direct Camera Wi-Fi session) without deleting
    /// already-completed local copies or aborting local metadata tagging of validated clips.
    public func cancelActiveTransfers(for cameraID: UUID) {
        if browsingCameraID == cameraID {
            browsingOperationID = nil
            browsingTask?.cancel()
        }
        for (key, task) in activeDownloadTasks {
            guard let record = transfers[key], record.clip.cameraID == cameraID else { continue }
            // Never abort purely local post-download metadata tagging on camera disconnect,
            // even if recording start is concurrently unwinding the remux.
            if localRemuxingKeys.contains(key) { continue }
            if case .taggingMetadata = record.status { continue }
            cancelReasons[key] = .userCancel
            resumeStateByKey.removeValue(forKey: key)
            task.cancel()
        }
    }

    /// Cancels and awaits any in-flight browse cleanup (such as sending `0x02/0x0C` exit-playback)
    /// and active network downloads for `cameraID` BEFORE closing its datalink.
    public func cancelAndDrain(for cameraID: UUID) async {
        while true {
            let browseToDrain = (browsingCameraID == cameraID) ? browsingTask : nil
            let downloadsToDrain = activeDownloadTasks.compactMap { key, task -> Task<URL?, Never>? in
                guard let record = transfers[key], record.clip.cameraID == cameraID else { return nil }
                if localRemuxingKeys.contains(key) { return nil }
                if case .taggingMetadata = record.status { return nil }
                return task
            }
            cancelActiveTransfers(for: cameraID)
            if browseToDrain == nil && downloadsToDrain.isEmpty {
                break
            }
            if let browseToDrain {
                _ = try? await browseToDrain.value
            }
            for downloadTask in downloadsToDrain {
                _ = await downloadTask.value
            }
        }
    }

    /// Prunes transient clip manifests and non-completed transfer entries for a disconnected
    /// ephemeral camera session while preserving completed local downloads for Photos/Files/SSD export.
    public func cleanupDisconnectedSession(for cameraID: UUID) {
        clipsByCameraID.removeValue(forKey: cameraID)
        browseGenerationByCameraID.removeValue(forKey: cameraID)
        manifestClipIDsByCameraID.removeValue(forKey: cameraID)
        for (key, record) in transfers where record.clip.cameraID == cameraID {
            guard record.status.completedFileURL == nil, !record.status.isInFlight else { continue }
            clearProgressThrottle(forKey: key, removeModel: true)
            transfers.removeValue(forKey: key)
            resumeStateByKey.removeValue(forKey: key)
        }
    }

    /// Completed local downloads whose source camera session is no longer in `activeCameraIDs`
    /// (for example after disconnecting an ephemeral Direct Camera Wi-Fi session), kept exportable.
    public func completedTransfersNotIn(cameraIDs activeCameraIDs: Set<UUID>) -> [MediaOffloadTransferRecord] {
        transfers.values
            .filter { $0.status.completedFileURL != nil && !activeCameraIDs.contains($0.clip.cameraID) }
            .sorted { lhs, rhs in
                if lhs.clip.fileName != rhs.clip.fileName {
                    return lhs.clip.fileName.localizedStandardCompare(rhs.clip.fileName) == .orderedDescending
                }
                return lhs.id < rhs.id
            }
    }

    /// Deletes all completed staged files owned by StageCam and frees local iPad storage.
    public func clearDownloadedCache() {
        for url in Array(ownedTempFiles) {
            removeStagedFile(at: url)
        }
        ownedTempFiles.removeAll()
        previousCompletedByKey.removeAll()
        completedMetadataByKey.removeAll()
        persistedEntriesByKey.removeAll()
        resumeStateByKey.removeAll()
        activeWrittenBytesByKey.removeAll()
        try? persistReadyIndex()
        for (key, record) in transfers where !record.status.isInFlight {
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: record.clip, quality: record.quality, status: .idle
            )
        }
        refreshAvailableStorage()
    }

    /// Cancels and awaits ALL active offload work (including in-flight browse cleanup, downloads,
    /// and local metadata remuxing) BEFORE erasing local disk data so no in-flight cancellation
    /// handler can recreate `ready-index.json` after `StageCamDataEraser` wipes `OffloadStaging/`.
    public func cancelAndDrainAllForDataErasure() async {
        while true {
            let browseToDrain = browsingTask
            let downloadsToDrain = Array(activeDownloadTasks.values)
            browsingOperationID = nil
            browsingTask?.cancel()
            for (key, task) in activeDownloadTasks {
                cancelReasons[key] = .userCancel
                task.cancel()
            }
            if browseToDrain == nil && downloadsToDrain.isEmpty {
                break
            }
            if let browseToDrain {
                _ = try? await browseToDrain.value
            }
            for downloadTask in downloadsToDrain {
                _ = await downloadTask.value
            }
        }
    }

    /// Resets all in-memory offload state after an explicit full local data erasure
    /// (`StageCamDataEraser.eraseAllLocalData`) without recreating `OffloadStaging/ready-index.json`.
    public func resetAfterDataErasure() {
        browsingOperationID = nil
        browsingTask?.cancel()
        for (key, task) in activeDownloadTasks {
            cancelReasons[key] = .userCancel
            task.cancel()
        }
        clipsByCameraID.removeAll()
        browseGenerationByCameraID.removeAll()
        manifestClipIDsByCameraID.removeAll()
        invalidateTakeMatchCache()
        for key in Array(progressThrottleByKey.keys) {
            clearProgressThrottle(forKey: key, removeModel: true)
        }
        progressStateByKey.removeAll()
        transfers.removeAll()
        completedMetadataByKey.removeAll()
        confirmedTakeIDByClipID.removeAll()
        previousCompletedByKey.removeAll()
        persistedEntriesByKey.removeAll()
        unresolvedPersistedEntries.removeAll()
        ownedTempFiles.removeAll()
        resumeStateByKey.removeAll()
        activeWrittenBytesByKey.removeAll()
        indexLoadFailed = false
        lastTransferPausedByBackgroundExpiration = false
        lastNotice = nil
        lastError = nil
        refreshAvailableStorage()
    }


    internal func isSessionCurrent(
        cameraID: UUID,
        expectedHost: String,
        expectedGeneration: UInt64
    ) -> Bool {
        guard let session = sessionsProvider().first(where: { $0.cameraID == cameraID }),
              session.linkStatus.isConnected,
              session.connectedHost == expectedHost,
              session.connectionGeneration == expectedGeneration
        else { return false }
        return true
    }

    internal func publishThrottledProgress(
        forKey key: String,
        operationID: UUID,
        progress: MediaTransferProgress
    ) {
        let now = progressClock()
        var state = progressThrottleByKey[key] ?? ProgressThrottleState(
            lastPublishedAt: -.infinity,
            pendingProgress: nil,
            trailingFlushTask: nil
        )
        let elapsed = now - state.lastPublishedAt
        if progressPublishIntervalSeconds <= 0 || elapsed >= progressPublishIntervalSeconds {
            state.trailingFlushTask?.cancel()
            state.trailingFlushTask = nil
            state.pendingProgress = nil
            state.lastPublishedAt = now
            progressThrottleByKey[key] = state
            if let model = progressStateByKey[key] {
                model.update(progress)
            } else {
                progressStateByKey[key] = MediaOffloadTransferProgress(transferID: key, progress: progress)
            }
        } else {
            state.pendingProgress = progress
            if state.trailingFlushTask == nil {
                let remaining = max(0.001, progressPublishIntervalSeconds - elapsed)
                state.trailingFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(remaining))
                    guard !Task.isCancelled,
                          let self,
                          self.activeDownloadOperationIDs[key] == operationID,
                          self.cancelReasons[key] == nil
                    else { return }
                    self.flushPendingProgressIfActive(forKey: key)
                }
            }
            progressThrottleByKey[key] = state
        }
    }

    internal func flushPendingProgressIfActive(forKey key: String) {
        guard var state = progressThrottleByKey[key] else { return }
        state.trailingFlushTask = nil
        if let pending = state.pendingProgress {
            state.pendingProgress = nil
            state.lastPublishedAt = progressClock()
            progressThrottleByKey[key] = state
            if let model = progressStateByKey[key] {
                model.update(pending)
            } else {
                progressStateByKey[key] = MediaOffloadTransferProgress(transferID: key, progress: pending)
            }
        } else {
            progressThrottleByKey[key] = state
        }
    }

    internal func clearProgressThrottle(forKey key: String, removeModel: Bool) {
        if let state = progressThrottleByKey.removeValue(forKey: key) {
            state.trailingFlushTask?.cancel()
        }
        if removeModel {
            progressStateByKey.removeValue(forKey: key)
        }
    }

    internal func applyCancellationState(
        key: String,
        clip: CameraMediaClip,
        quality: OffloadQuality,
        host: String,
        connectionGeneration: UInt64,
        resumeData: Data?,
        bytesWritten: UInt64,
        resolvedStorageSlot: Int? = nil
    ) {
        clearProgressThrottle(forKey: key, removeModel: true)
        let disposition = cancelReasons[key] ?? .userCancel
        switch disposition {
        case .userCancel:
            resumeStateByKey.removeValue(forKey: key)
            if let prev = previousCompletedByKey[key],
               FileManager.default.fileExists(atPath: prev.localFileURL.path)
            {
                completedMetadataByKey[key] = prev.metadata
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .completed(
                        localFileURL: prev.localFileURL,
                        metadataTagged: prev.metadataTagged
                    )
                )
            } else {
                previousCompletedByKey.removeValue(forKey: key)
                completedMetadataByKey.removeValue(forKey: key)
                transfers[key] = MediaOffloadTransferRecord(
                    id: key, clip: clip, quality: quality, status: .idle
                )
            }
        case .userPause:
            if let resumeData, !resumeData.isEmpty {
                resumeStateByKey[key] = SavedResumeState(
                    data: resumeData,
                    host: host,
                    connectionGeneration: connectionGeneration,
                    bytesWritten: bytesWritten,
                    resolvedStorageSlot: resolvedStorageSlot
                )
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(resumeBytes: bytesWritten, reason: "Paused by operator.")
                )
            } else {
                resumeStateByKey.removeValue(forKey: key)
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(
                        resumeBytes: 0,
                        reason: "Paused by operator — transfer will restart from beginning."
                    )
                )
            }
        case .insufficientStorage(let required, let available):
            resumeStateByKey.removeValue(forKey: key)
            let err = MediaOffloadError.insufficientStorage(
                requiredBytes: required,
                availableBytes: available
            )
            lastError = err.localizedDescription
            transfers[key] = MediaOffloadTransferRecord(
                id: key,
                clip: clip,
                quality: quality,
                status: .failed(err.localizedDescription)
            )
            logStore?.append("offload", "aborted \(clip.fileName) mid-transfer due to insufficient headroom")
        case .backgroundExpired:
            if let resumeData, !resumeData.isEmpty {
                resumeStateByKey[key] = SavedResumeState(
                    data: resumeData,
                    host: host,
                    connectionGeneration: connectionGeneration,
                    bytesWritten: bytesWritten,
                    resolvedStorageSlot: resolvedStorageSlot
                )
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(
                        resumeBytes: bytesWritten,
                        reason: "Paused — iOS background time expired. Resume when back in foreground."
                    )
                )
            } else {
                resumeStateByKey.removeValue(forKey: key)
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(
                        resumeBytes: 0,
                        reason: "Paused — iOS background time expired (will restart from beginning)."
                    )
                )
            }
        case .recordingStarted:
            if let resumeData, !resumeData.isEmpty {
                resumeStateByKey[key] = SavedResumeState(
                    data: resumeData,
                    host: host,
                    connectionGeneration: connectionGeneration,
                    bytesWritten: bytesWritten,
                    resolvedStorageSlot: resolvedStorageSlot
                )
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(
                        resumeBytes: bytesWritten,
                        reason: "Paused automatically — recording started."
                    )
                )
            } else {
                resumeStateByKey.removeValue(forKey: key)
                transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: quality,
                    status: .paused(
                        resumeBytes: 0,
                        reason: "Paused automatically — recording started (will restart from beginning)."
                    )
                )
            }
        }
    }
}
