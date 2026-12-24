import Foundation

/// Thread-safe `URLSessionDownloadDelegate` streaming responses directly to disk files and
/// preserving `resumeData` on cancellation without ever holding video payloads in RAM.
internal final class StreamingDownloadRouter: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Entry {
        let destinationURL: URL
        let storageSlot: Int
        let isResumedTransfer: Bool
        let fallbackExpectedBytes: UInt64?
        let exactExpectedBytes: UInt64?
        let onProgress: @Sendable (MediaTransferProgress) -> Void
        var continuation: CheckedContinuation<MediaDownloadOutcome, Error>?
        var bytesWritten: UInt64 = 0
        var cancellingForResume = false
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var cancelledBeforeRegister: Set<Int> = []

    /// Registers the download task atomically and checks whether cancellation already raced ahead
    /// of registration. Returns `true` only when the caller may safely call `task.resume()`.
    func registerAndCheckStart(
        task: URLSessionDownloadTask,
        destinationURL: URL,
        storageSlot: Int,
        isResumedTransfer: Bool,
        fallbackExpectedBytes: UInt64?,
        exactExpectedBytes: UInt64?,
        isTaskCancelled: Bool,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void,
        continuation: CheckedContinuation<MediaDownloadOutcome, Error>
    ) -> Bool {
        let taskID = task.taskIdentifier
        let alreadyCancelled: Bool = lock.withLock {
            let raced = cancelledBeforeRegister.remove(taskID) != nil
            if isTaskCancelled || raced {
                return true
            }
            entries[taskID] = Entry(
                destinationURL: destinationURL,
                storageSlot: storageSlot,
                isResumedTransfer: isResumedTransfer,
                fallbackExpectedBytes: fallbackExpectedBytes,
                exactExpectedBytes: exactExpectedBytes,
                onProgress: onProgress,
                continuation: continuation
            )
            return false
        }
        if alreadyCancelled {
            task.cancel()
            try? FileManager.default.removeItem(at: destinationURL.deletingLastPathComponent())
            continuation.resume(
                throwing: MediaTransferCancelledError(
                    resumeData: nil,
                    bytesWritten: 0,
                    resolvedStorageSlot: storageSlot
                )
            )
            return false
        }
        return true
    }

    func cancelTaskProducingResumeData(_ task: URLSessionDownloadTask) {
        let taskID = task.taskIdentifier
        let shouldCancel: Bool = lock.withLock {
            guard var entry = entries[taskID] else {
                // onCancel fired before registerAndCheckStart ran: record tombstone so the task
                // never starts when registration reaches the lock.
                cancelledBeforeRegister.insert(taskID)
                return false
            }
            guard !entry.cancellingForResume else { return false }
            entry.cancellingForResume = true
            entries[taskID] = entry
            return true
        }
        guard shouldCancel else { return }

        task.cancel { [weak self] resumeData in
            guard let self else { return }
            let resolved: (CheckedContinuation<MediaDownloadOutcome, Error>?, UInt64, Int, URL?) = self.lock.withLock {
                guard let entry = self.entries.removeValue(forKey: taskID) else {
                    return (nil, 0, 0, nil)
                }
                return (
                    entry.continuation,
                    entry.bytesWritten,
                    entry.storageSlot,
                    entry.destinationURL.deletingLastPathComponent()
                )
            }
            if let dir = resolved.3 {
                try? FileManager.default.removeItem(at: dir)
            }
            resolved.0?.resume(
                throwing: MediaTransferCancelledError(
                    resumeData: resumeData,
                    bytesWritten: resolved.1,
                    resolvedStorageSlot: resolved.2
                )
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let written = totalBytesWritten > 0 ? UInt64(totalBytesWritten) : 0
        let (callback, expected): ((@Sendable (MediaTransferProgress) -> Void)?, UInt64?) = lock.withLock {
            guard var entry = entries[downloadTask.taskIdentifier] else { return (nil, nil) }
            entry.bytesWritten = written
            entries[downloadTask.taskIdentifier] = entry
            let exp: UInt64? = totalBytesExpectedToWrite > 0
                ? UInt64(totalBytesExpectedToWrite)
                : entry.fallbackExpectedBytes
            return (entry.onProgress, exp)
        }
        callback?(MediaTransferProgress(bytesWritten: written, totalBytesExpected: expected))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let entry = lock.withLock { entries.removeValue(forKey: taskID) }
        guard let entry, let continuation = entry.continuation else { return }

        let httpResponse = downloadTask.response as? HTTPURLResponse
        if let httpResponse, !(200...299).contains(httpResponse.statusCode) {
            try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
            continuation.resume(throwing: MediaOffloadError.httpError(statusCode: httpResponse.statusCode))
            return
        }

        do {
            if FileManager.default.fileExists(atPath: entry.destinationURL.path) {
                try FileManager.default.removeItem(at: entry.destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: entry.destinationURL)
            let attrs = try? FileManager.default.attributesOfItem(atPath: entry.destinationURL.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? entry.bytesWritten

            let validationFailure = MediaHTTPTransferValidator.validate(
                statusCode: httpResponse?.statusCode ?? 200,
                expectedContentLength: httpResponse?.expectedContentLength ?? -1,
                contentRangeHeader: httpResponse?.value(forHTTPHeaderField: "Content-Range"),
                isResumedTransfer: entry.isResumedTransfer,
                fileSizeOnDisk: fileSize,
                exactManifestBytes: entry.exactExpectedBytes
            )
            if let validationFailure {
                try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
                continuation.resume(throwing: MediaOffloadError.transferFailed(validationFailure))
                return
            }

            continuation.resume(
                returning: MediaDownloadOutcome(
                    localFileURL: entry.destinationURL,
                    bytesWritten: fileSize,
                    resolvedStorageSlot: entry.storageSlot
                )
            )
        } catch {
            try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
            continuation.resume(throwing: MediaOffloadError.transferFailed(error.localizedDescription))
        }
    }

    /// Extracts `NSURLSessionDownloadTaskResumeData` from any `URLSession` error (both cancellation
    /// and recoverable network drops such as connection resets or timeouts).
    static func extractResumeData(from error: Error) -> Data? {
        let nsError = error as NSError
        if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !data.isEmpty {
            return data
        }
        return nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        let resolved: Entry? = lock.withLock {
            guard let existing = entries[taskID] else { return nil }
            // If `cancelTaskProducingResumeData` is handling completion, let its callback resume
            // with the produced `resumeData`.
            if existing.cancellingForResume {
                return nil
            }
            return entries.removeValue(forKey: taskID)
        }
        guard let entry = resolved, let continuation = entry.continuation else { return }
        try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())

        let mapped = DJIMediaOffloadTransport.mapDownloadCompletionError(
            error,
            bytesWritten: entry.bytesWritten,
            storageSlot: entry.storageSlot
        )
        continuation.resume(throwing: mapped)
    }
}
