import Foundation

@MainActor
extension MediaOffloadCoordinator {
    // MARK: - Durable Offload Staging & Index Persistence

    private var indexFileURL: URL {
        stagingDirectory.appendingPathComponent("ready-index.json")
    }

    private var readyClipsDirectoryURL: URL {
        stagingDirectory.appendingPathComponent("Ready", isDirectory: true)
    }

    internal func handleBackgroundExpiration(forKey key: String, operationID: UUID) {
        guard activeDownloadOperationIDs[key] == operationID else { return }
        guard let task = activeDownloadTasks[key] else { return }
        lastTransferPausedByBackgroundExpiration = true
        // Preserve any pre-existing explicit user cancel, recording start, or storage failure disposition.
        if cancelReasons[key] == nil {
            cancelReasons[key] = .backgroundExpired
        }
        task.cancel()
        logStore?.append("offload", "background task expired for transfer \(key); pausing/checkpointing safely")
    }

    internal func promoteCompletedClipToStaging(
        from sourceURL: URL,
        clip: CameraMediaClip,
        quality: OffloadQuality,
        metadataTagged: Bool
    ) throws -> (url: URL, relativePath: String, fileSizeBytes: UInt64) {
        let fm = FileManager.default
        let sourceParent = sourceURL.deletingLastPathComponent()
        func cleanupSourceOnFailure() {
            if fm.fileExists(atPath: sourceURL.path) {
                try? fm.removeItem(at: sourceURL)
            }
            if sourceParent.path.contains("StageCamOffload"),
               let remaining = try? fm.contentsOfDirectory(atPath: sourceParent.path),
               remaining.isEmpty
            {
                try? fm.removeItem(at: sourceParent)
            }
        }

        var createdDestFolder: URL?
        do {
            try StorageProtection.ensureDirectory(at: stagingDirectory, excludeFromBackup: true, protect: true)
            try StorageProtection.ensureDirectory(at: readyClipsDirectoryURL, excludeFromBackup: true, protect: true)

            let folderName = UUID().uuidString
            let destFolder = readyClipsDirectoryURL.appendingPathComponent(folderName, isDirectory: true)
            try StorageProtection.ensureDirectory(at: destFolder, excludeFromBackup: true, protect: true)
            createdDestFolder = destFolder

            let exportName = clip.exportFileName(for: quality, taggedAsQuickTime: metadataTagged)
            let destURL = destFolder.appendingPathComponent(exportName)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            do {
                try fm.moveItem(at: sourceURL, to: destURL)
            } catch {
                // Cross-volume fallback: copy then remove source.
                try fm.copyItem(at: sourceURL, to: destURL)
                try? fm.removeItem(at: sourceURL)
            }

            try? StorageProtection.applyFileProtection(at: destURL)
            try? StorageProtection.setExcludedFromBackup(true, at: destURL)

            // Clean up empty per-transfer temp directory if source came from tmp/StageCamOffload.
            if sourceParent.path.contains("StageCamOffload"),
               let remaining = try? fm.contentsOfDirectory(atPath: sourceParent.path),
               remaining.isEmpty
            {
                try? fm.removeItem(at: sourceParent)
            }

            let attrs = try fm.attributesOfItem(atPath: destURL.path)
            guard (attrs[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  size > 0
            else {
                throw MediaOffloadError.transferFailed("Staged clip is empty (0 bytes) or unreadable.")
            }
            return (
                url: destURL,
                relativePath: "Ready/\(folderName)/\(exportName)",
                fileSizeBytes: size
            )
        } catch {
            if let createdDestFolder {
                try? fm.removeItem(at: createdDestFolder)
            }
            cleanupSourceOnFailure()
            throw error
        }
    }

    internal func removeStagedFile(at url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        ownedTempFiles.remove(url)
        let parent = url.deletingLastPathComponent().standardizedFileURL
        let readyRoot = readyClipsDirectoryURL.standardizedFileURL
        if parent.deletingLastPathComponent() == readyRoot,
           let remaining = try? fm.contentsOfDirectory(atPath: parent.path),
           remaining.isEmpty
        {
            try? fm.removeItem(at: parent)
        }
    }

    internal func resolvedStagedURL(for relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        // Require the exact `Ready/<UUID>/<filename>` layout so damaged index entries pointing at
        // `Ready` or another directory can never trigger recursive folder deletion.
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count == 3,
              components[0] == "Ready",
              UUID(uuidString: components[1]) != nil,
              !components[2].isEmpty,
              components[2] != ".",
              components[2] != ".."
        else { return nil }
        let root = stagingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root
            .appendingPathComponent(components[0], isDirectory: true)
            .appendingPathComponent(components[1], isDirectory: true)
            .appendingPathComponent(components[2], isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let readyPrefix = root.appendingPathComponent("Ready", isDirectory: true).path
        let normalizedPrefix = readyPrefix.hasSuffix("/") ? readyPrefix : readyPrefix + "/"
        guard candidate.path.hasPrefix(normalizedPrefix) else { return nil }
        return candidate
    }

    internal func rollbackCommittedEntry(
        key: String,
        activeURL: URL,
        activeEntry: PersistedReadyClipEntry,
        priorEntry: PersistedReadyClipEntry?
    ) -> Bool {
        if let priorEntry {
            persistedEntriesByKey[key] = priorEntry
        } else {
            persistedEntriesByKey.removeValue(forKey: key)
        }
        do {
            try persistReadyIndex()
            removeStagedFile(at: activeURL)
            return true
        } catch {
            // Keep `activeEntry` and `activeURL` intact when the index cannot be rewritten so the
            // on-disk index never points to a deleted file.
            persistedEntriesByKey[key] = activeEntry
            logStore?.append(
                "offload",
                "rollback index write failed for \(key); kept staged file on disk: \(error.localizedDescription)",
                severity: .warning
            )
            return false
        }
    }

    internal func loadAndReconcilePersistedIndex() {
        let fm = FileManager.default
        let data: Data
        do {
            data = try Data(contentsOf: indexFileURL)
        } catch {
            if Self.isConfirmedNotFoundError(error) {
                indexLoadFailed = false
            } else {
                // Existing index could not be read: block automatic overwrites so previously
                // staged clips are never silently orphaned or wiped on a subsequent launch.
                indexLoadFailed = true
                logStore?.append(
                    "offload",
                    "could not read offload staging index (\(error.localizedDescription)); preserving existing staging directory",
                    severity: .warning
                )
            }
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let index: PersistedOffloadStagingIndex
        do {
            index = try decoder.decode(PersistedOffloadStagingIndex.self, from: data)
        } catch {
            indexLoadFailed = true
            logStore?.append(
                "offload",
                "could not decode offload staging index (\(error.localizedDescription)); preserving existing staging directory",
                severity: .warning
            )
            return
        }
        guard index.schemaVersion >= 1,
              index.schemaVersion <= PersistedOffloadStagingIndex.currentSchemaVersion
        else {
            indexLoadFailed = true
            logStore?.append(
                "offload",
                "unsupported offload staging index schemaVersion=\(index.schemaVersion); preserving existing staging directory",
                severity: .warning
            )
            return
        }
        indexLoadFailed = false

        var needsRewrite = false
        var sawUnreadableOrDamagedEntry = false
        var preservedUnresolved: [PersistedReadyClipEntry] = []
        var truncatedNames: [String] = []
        var referencedReadyItems: Set<String> = []
        for entry in index.entries {
            guard let url = resolvedStagedURL(for: entry.relativePath) else {
                // Preserve damaged/uninterpretable entry across restarts so subsequent launches
                // never mistake the index as clean and run destructive orphan cleanup.
                sawUnreadableOrDamagedEntry = true
                preservedUnresolved.append(entry)
                continue
            }

            // Always protect any folder referenced by the index BEFORE attempting metadata reads
            // so a transient read/access error can never cause orphan cleanup to delete a valid file.
            let parentCanonical = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let fileCanonical = url.standardizedFileURL.resolvingSymlinksInPath().path

            let attrs: [FileAttributeKey: Any]
            do {
                attrs = try fm.attributesOfItem(atPath: url.path)
            } catch {
                if Self.isConfirmedNotFoundError(error) {
                    // If the parent `Ready/<UUID>` folder still exists and is non-empty, the index
                    // entry may have a damaged filename while a valid recording still lives inside
                    // that folder — preserve it unresolved instead of letting orphan cleanup delete it!
                    let parentDir = url.deletingLastPathComponent()
                    if let siblings = try? fm.contentsOfDirectory(atPath: parentDir.path), !siblings.isEmpty {
                        sawUnreadableOrDamagedEntry = true
                        preservedUnresolved.append(entry)
                        referencedReadyItems.insert(parentCanonical)
                    } else {
                        // Confirmed missing on disk with no surviving files in its folder: prune from index.
                        needsRewrite = true
                    }
                } else {
                    // Transient access/permission/I/O error: preserve both the index entry and its
                    // folder on disk instead of deleting or pruning them!
                    sawUnreadableOrDamagedEntry = true
                    referencedReadyItems.insert(parentCanonical)
                    referencedReadyItems.insert(fileCanonical)
                    persistedEntriesByKey[entry.transferID] = entry
                    logStore?.append(
                        "offload",
                        "could not verify staged clip \(entry.clip.fileName) on launch (\(error.localizedDescription)); preserved on disk",
                        severity: .warning
                    )
                }
                continue
            }

            guard let fileType = attrs[.type] as? FileAttributeType else {
                sawUnreadableOrDamagedEntry = true
                referencedReadyItems.insert(parentCanonical)
                referencedReadyItems.insert(fileCanonical)
                persistedEntriesByKey[entry.transferID] = entry
                continue
            }
            guard fileType == .typeRegular else {
                // Non-regular item (e.g. unexpected directory): preserve entry unresolved and never recursively delete it.
                sawUnreadableOrDamagedEntry = true
                preservedUnresolved.append(entry)
                referencedReadyItems.insert(parentCanonical)
                continue
            }
            guard let fileSize = (attrs[.size] as? NSNumber)?.uint64Value else {
                sawUnreadableOrDamagedEntry = true
                referencedReadyItems.insert(parentCanonical)
                referencedReadyItems.insert(fileCanonical)
                persistedEntriesByKey[entry.transferID] = entry
                continue
            }

            // Reject truncated or size-mismatched staged clips rather than silently accepting
            // an incomplete file for export.
            if entry.fileSizeBytes == 0 || fileSize == 0 || fileSize != entry.fileSizeBytes {
                removeStagedFile(at: url)
                truncatedNames.append(entry.clip.fileName)
                needsRewrite = true
                logStore?.append(
                    "offload",
                    "pruned incomplete staged clip \(entry.clip.fileName) (expected \(entry.fileSizeBytes) B, found \(fileSize) B); download again",
                    severity: .warning
                )
                continue
            }

            try? StorageProtection.applyFileProtection(at: url)
            try? StorageProtection.setExcludedFromBackup(true, at: url)

            let meta = entry.completedMetadata
            persistedEntriesByKey[entry.transferID] = entry
            ownedTempFiles.insert(url)
            referencedReadyItems.insert(parentCanonical)
            referencedReadyItems.insert(fileCanonical)
            completedMetadataByKey[entry.transferID] = meta
            previousCompletedByKey[entry.transferID] = CompletedTransferSnapshot(
                localFileURL: url,
                metadataTagged: entry.metadataTagged,
                metadata: meta,
                persistedEntry: entry
            )
            transfers[entry.transferID] = MediaOffloadTransferRecord(
                id: entry.transferID,
                clip: entry.clip,
                quality: entry.quality,
                status: .completed(localFileURL: url, metadataTagged: entry.metadataTagged)
            )
        }

        // Also protect any files already tracked in `persistedEntriesByKey` (e.g. pending in-flight
        // entries) before removing unreferenced folders under `Ready/`.
        for existing in persistedEntriesByKey.values {
            if let existingURL = resolvedStagedURL(for: existing.relativePath) {
                referencedReadyItems.insert(existingURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path)
                referencedReadyItems.insert(existingURL.standardizedFileURL.resolvingSymlinksInPath().path)
            }
        }

        // Remove any abandoned folders/files under `Ready/` that are no longer referenced by the
        // decoded index — ONLY when every entry in the index was cleanly interpreted so a damaged
        // entry can never cause orphan cleanup to delete a valid recording.
        if !sawUnreadableOrDamagedEntry,
           fm.fileExists(atPath: readyClipsDirectoryURL.path),
           let children = try? fm.contentsOfDirectory(
               at: readyClipsDirectoryURL,
               includingPropertiesForKeys: nil,
               options: []
           )
        {
            for child in children {
                let canonical = child.standardizedFileURL.resolvingSymlinksInPath().path
                if !referencedReadyItems.contains(canonical) {
                    try? fm.removeItem(at: child)
                }
            }
        }

        unresolvedPersistedEntries = preservedUnresolved

        if !truncatedNames.isEmpty {
            let list = truncatedNames.joined(separator: ", ")
            lastNotice = "Removed incomplete staged clip\(truncatedNames.count == 1 ? "" : "s") (\(list)). Download again to export."
        }

        if needsRewrite && !sawUnreadableOrDamagedEntry {
            try? persistReadyIndex()
        }
    }

    private static func isConfirmedNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
        {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(ENOENT) || nsError.code == Int(ENOTDIR)
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isConfirmedNotFoundError(underlying)
        }
        return false
    }

    internal func persistReadyIndex() throws {
        if indexLoadFailed {
            // Re-attempt recovery before refusing to overwrite an unreadable/corrupt index file.
            loadAndReconcilePersistedIndex()
            if indexLoadFailed {
                throw MediaOffloadError.transferFailed(
                    "Existing offload staging index could not be recovered; refusing to overwrite staged clips."
                )
            }
        }
        let sortedEntries = (Array(persistedEntriesByKey.values) + unresolvedPersistedEntries).sorted { lhs, rhs in
            if lhs.completedAtUTC != rhs.completedAtUTC {
                return lhs.completedAtUTC > rhs.completedAtUTC
            }
            return lhs.transferID < rhs.transferID
        }
        let index = PersistedOffloadStagingIndex(entries: sortedEntries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(index)
        try StorageProtection.ensureDirectory(at: stagingDirectory, excludeFromBackup: true, protect: true)
        try StorageProtection.writeProtectedAtomically(data, to: indexFileURL, excludeFromBackup: true)
    }

}
