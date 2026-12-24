import Foundation
import OpenCineCore
import OpenCineDJI
import OpenCineMedia
#if os(iOS)
import OpenCineDJIApple
#endif

// MARK: - Media Transfer Integrity, Framing & Browse Retention Helpers

/// Strongly retains a weakly-referenced media port alongside its service across the full
/// browse lifecycle (through `browse.close()` and `service.retire()`), preventing optimized
/// Release builds from deallocating the port mid-browse.
@MainActor
internal final class ActiveMediaBrowseRetention<Port: AnyObject, Service: AnyObject> {
    let port: Port
    let service: Service
    private var retired = false

    init(port: Port, service: Service) {
        self.port = port
        self.service = service
    }

    func keepingPortAlive<T>(_ body: () async throws -> T) async rethrows -> T {
        defer { withExtendedLifetime(port) {} }
        return try await body()
    }

    func retire(_ teardown: (Service, Port) -> Void) {
        guard !retired else { return }
        retired = true
        withExtendedLifetime(port) {
            teardown(service, port)
        }
    }
}

internal final class ActiveBrowseRetentionStore: @unchecked Sendable {
    @MainActor var entries: [UUID: AnyObject] = [:]
    init() {}
}

/// Guards `0x00/0x27` (`0x4A`) manifest framing against premature `4A 03` state/end frames
/// arriving before data chunks, deduplicates non-zero-seq retransmits, and preserves wrap-safe
/// DUML sequence chunk order on both iOS (`DjiAppleMediaService`) and macOS direct browse.
internal struct MediaManifestFrameFilter: Sendable {
    enum StreamingDirective: Sendable {
        case drop
        case forwardImmediate(Duml.Frame)
        case buffered(counter: UInt8)
        case flush(counter: UInt8, frames: [Duml.Frame])
    }

    private struct BufferedChunk: Sendable {
        let seq: UInt16
        let arrivalOrder: Int
        let frame: Duml.Frame
    }

    private var dataCountersSeen: Set<UInt8> = []
    private var startFramesByCounter: [UInt8: Duml.Frame] = [:]
    private var dataChunksByCounter: [UInt8: [BufferedChunk]] = [:]
    private var seenNonZeroSeqsByCounter: [UInt8: [UInt16: [UInt8]]] = [:]
    private var endFramesByCounter: [UInt8: Duml.Frame] = [:]
    private var nextArrivalOrder = 0
    #if os(iOS)
    private var lastAdmission: DjiAppleMediaIngress?
    #endif

    init() {}

    mutating func resetQuery() {
        dataCountersSeen.removeAll()
        startFramesByCounter.removeAll()
        dataChunksByCounter.removeAll()
        seenNonZeroSeqsByCounter.removeAll()
        endFramesByCounter.removeAll()
        nextArrivalOrder = 0
    }

    /// Processes a streaming `0x00/0x27` frame for OpenCine's `DjiAppleMediaService` on iOS,
    /// resetting per-query state when the admission ticket advances.
    #if os(iOS)
    mutating func ingestForOpenCine(
        _ frame: Duml.Frame,
        admission: DjiAppleMediaIngress
    ) -> StreamingDirective {
        if lastAdmission != admission {
            lastAdmission = admission
            resetQuery()
        }
        return ingestStreaming(frame)
    }
    #endif

    /// Streaming state machine used on iOS (and unit-tested on macOS):
    /// - Forwards `4A 04` start frames immediately (resetting that counter's buffer).
    /// - Buffers and deduplicates `4A 01` chunks per counter so out-of-order UDP chunks are
    ///   reordered in wrap-safe DUML sequence order before OpenCine decodes the manifest.
    /// - Drops premature `4A 03` state/end frames arriving before any `4A 01` chunk for that counter.
    /// - On valid `4A 03`, flushes all buffered `4A 01` chunks in sequence order followed by `4A 03`.
    mutating func ingestStreaming(_ frame: Duml.Frame) -> StreamingDirective {
        guard frame.cmdSet == 0x00, frame.cmdId == 0x27 else { return .drop }
        let payload = frame.payload
        guard payload.count >= 10, payload[0] == 0x4A else { return .drop }
        let subtype = payload[1]
        let counter = payload[4]
        switch subtype {
        case 0x04:
            dataCountersSeen.remove(counter)
            dataChunksByCounter[counter] = nil
            seenNonZeroSeqsByCounter[counter] = nil
            return .forwardImmediate(frame)
        case 0x01:
            guard payload.count > 10 else { return .drop }
            if frame.seq != 0, seenNonZeroSeqsByCounter[counter]?[frame.seq] == payload {
                return .drop
            }
            if frame.seq != 0 {
                seenNonZeroSeqsByCounter[counter, default: [:]][frame.seq] = payload
            }
            dataCountersSeen.insert(counter)
            let order = nextArrivalOrder
            nextArrivalOrder += 1
            dataChunksByCounter[counter, default: []].append(
                BufferedChunk(seq: frame.seq, arrivalOrder: order, frame: frame)
            )
            return .buffered(counter: counter)
        case 0x03:
            guard dataCountersSeen.contains(counter) else { return .drop }
            var out = flushBufferedChunks(forCounter: counter)
            out.append(frame)
            return .flush(counter: counter, frames: out)
        default:
            return .forwardImmediate(frame)
        }
    }

    /// Drains any buffered `4A 01` chunks for `counter` in wrap-safe DUML sequence order (used
    /// both on `4A 03` end arrival and on quiet-window flush when a camera omits `4A 03`).
    mutating func flushBufferedChunks(forCounter counter: UInt8) -> [Duml.Frame] {
        guard let chunks = dataChunksByCounter.removeValue(forKey: counter), !chunks.isEmpty else {
            return []
        }
        return Self.sortChunks(chunks).map(\.frame)
    }

    /// Buffers a `0x00/0x27` frame for ordered assembly (used on macOS direct manifest browse
    /// and deterministic tests). Drops early `4A 03` frames and exact non-zero-seq duplicates.
    @discardableResult
    mutating func bufferForOrderedAssembly(_ frame: Duml.Frame) -> Bool {
        guard frame.cmdSet == 0x00, frame.cmdId == 0x27 else { return false }
        let payload = frame.payload
        guard payload.count >= 10, payload[0] == 0x4A else { return false }
        let subtype = payload[1]
        let counter = payload[4]

        switch subtype {
        case 0x04:
            if startFramesByCounter[counter] == nil {
                startFramesByCounter[counter] = frame
            }
            return true
        case 0x01:
            guard payload.count > 10 else { return false }
            if frame.seq != 0, seenNonZeroSeqsByCounter[counter]?[frame.seq] == payload {
                return false
            }
            if frame.seq != 0 {
                seenNonZeroSeqsByCounter[counter, default: [:]][frame.seq] = payload
            }
            dataCountersSeen.insert(counter)
            let order = nextArrivalOrder
            nextArrivalOrder += 1
            dataChunksByCounter[counter, default: []].append(
                BufferedChunk(seq: frame.seq, arrivalOrder: order, frame: frame)
            )
            return true
        case 0x03:
            // Ignore premature 4A 03 state frames before any 4A 01 data chunk for this counter.
            guard dataCountersSeen.contains(counter) else { return false }
            endFramesByCounter[counter] = frame
            return true
        default:
            return false
        }
    }

    /// Replays buffered frames into a fresh `MediaChunkAssembler` in wrap-safe DUML sequence order
    /// (preserving arrival order when sequence numbers are zero).
    func makeOrderedAssembler() -> MediaChunkAssembler {
        var assembler = MediaChunkAssembler()
        let counters = Set(startFramesByCounter.keys)
            .union(dataChunksByCounter.keys)
            .union(endFramesByCounter.keys)
            .sorted()

        for counter in counters {
            if let start = startFramesByCounter[counter] {
                _ = assembler.ingest(start)
            }
            if let chunks = dataChunksByCounter[counter], !chunks.isEmpty {
                for chunk in Self.sortChunks(chunks) {
                    _ = assembler.ingest(chunk.frame)
                }
            }
            if let end = endFramesByCounter[counter] {
                _ = assembler.ingest(end)
            }
        }
        return assembler
    }

    private static func sortChunks(_ chunks: [BufferedChunk]) -> [BufferedChunk] {
        if chunks.allSatisfy({ $0.seq != 0 }), let pivot = chunks.first?.seq {
            return chunks.sorted { lhs, rhs in
                let lOffset = Int16(bitPattern: lhs.seq &- pivot)
                let rOffset = Int16(bitPattern: rhs.seq &- pivot)
                if lOffset != rOffset { return lOffset < rOffset }
                return lhs.arrivalOrder < rhs.arrivalOrder
            }
        }
        return chunks.sorted { $0.arrivalOrder < $1.arrivalOrder }
    }
}

/// Validates HTTP status, `Content-Length`, `Content-Range` coverage (for `206 Partial Content`),
/// and exact known manifest byte sizes against the final file size written to disk.
internal enum MediaHTTPTransferValidator {
    struct ContentRange: Equatable, Sendable {
        let start: UInt64
        let end: UInt64
        let total: UInt64?
    }

    /// Parses RFC 9110 `Content-Range: bytes <start>-<end>/<total|*>`.
    /// Returns `nil` for unsatisfied ranges (`bytes */N`), malformed syntax, or invalid bounds.
    static func parseContentRange(_ rawHeader: String) -> ContentRange? {
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6 else { return nil }
        let prefix = trimmed.prefix(6).lowercased()
        guard prefix == "bytes " else { return nil }
        let remainder = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
        let slashParts = remainder.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }

        let rangePart = slashParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let totalPart = slashParts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard rangePart != "*" else { return nil }

        let bounds = rangePart.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = UInt64(bounds[0]),
              let end = UInt64(bounds[1]),
              start <= end
        else { return nil }

        let total: UInt64?
        if totalPart == "*" {
            total = nil
        } else {
            guard let parsedTotal = UInt64(totalPart), end < parsedTotal else { return nil }
            total = parsedTotal
        }
        return ContentRange(start: start, end: end, total: total)
    }

    /// Returns `nil` when the completed download satisfies all integrity invariants, or a
    /// human-readable failure reason when the file must be rejected and deleted.
    static func validate(
        statusCode: Int,
        expectedContentLength: Int64,
        contentRangeHeader: String?,
        isResumedTransfer: Bool,
        fileSizeOnDisk: UInt64,
        exactManifestBytes: UInt64?
    ) -> String? {
        guard fileSizeOnDisk > 0 else {
            return "Downloaded file is empty (0 bytes)."
        }

        if statusCode == 206 {
            guard let contentRangeHeader,
                  let range = parseContentRange(contentRangeHeader),
                  let total = range.total,
                  total > 0
            else {
                return "HTTP 206 partial download missing valid Content-Range header."
            }
            guard range.end + 1 == total else {
                return "HTTP 206 Content-Range does not reach end of file (\(range.start)-\(range.end)/\(total))."
            }
            if !isResumedTransfer && range.start != 0 {
                return "Unexpected partial HTTP 206 response starting at byte \(range.start) for a fresh download."
            }
            let rangeSpan = (range.end - range.start) + 1
            if expectedContentLength > 0 && UInt64(expectedContentLength) != rangeSpan {
                return "HTTP 206 Content-Length (\(expectedContentLength)) does not match Content-Range span (\(rangeSpan))."
            }
            if fileSizeOnDisk != total {
                return "Resumed download size mismatch (\(CameraMediaClip.formatByteCount(fileSizeOnDisk)) vs Content-Range total \(CameraMediaClip.formatByteCount(total)))."
            }
            if let exactManifestBytes,
               total != exactManifestBytes || fileSizeOnDisk != exactManifestBytes
            {
                return "Resumed download size mismatch (\(CameraMediaClip.formatByteCount(fileSizeOnDisk)) vs manifest \(CameraMediaClip.formatByteCount(exactManifestBytes)))."
            }
            return nil
        }

        guard statusCode == 200 else {
            return "Unexpected HTTP \(statusCode) response for media download."
        }

        if expectedContentLength > 0 && fileSizeOnDisk != UInt64(expectedContentLength) {
            let expected = UInt64(expectedContentLength)
            let kind = fileSizeOnDisk < expected ? "Truncated" : "Oversized"
            return "\(kind) download (\(CameraMediaClip.formatByteCount(fileSizeOnDisk)) vs HTTP Content-Length \(CameraMediaClip.formatByteCount(expected)))."
        }

        if let exactManifestBytes, fileSizeOnDisk != exactManifestBytes {
            let kind = fileSizeOnDisk < exactManifestBytes ? "Incomplete" : "Oversized"
            return "\(kind) download (\(CameraMediaClip.formatByteCount(fileSizeOnDisk)) vs manifest \(CameraMediaClip.formatByteCount(exactManifestBytes)))."
        }

        return nil
    }
}

/// Platform-neutral state bridge backing `DjiAppleMediaReturnAuthority` so fresh post-exit
/// `0x02/0x80` verification and hidden-preview behavior are enforced and unit-tested cleanly.
@MainActor
internal final class MediaPlaybackReturnTracker {
    private weak var session: DJIStationSession?
    private let expectedEpoch: UInt64
    private let baselineEnqueuedFrames: Int
    private var exitBaseline0280: UInt64?
    private var didTransmitExit = false
    private(set) var playbackExitConfirmed = false

    init(session: DJIStationSession, expectedEpoch: UInt64) {
        self.session = session
        self.expectedEpoch = expectedEpoch
        self.baselineEnqueuedFrames = session.liveVideo.enqueuedFrames
    }

    func isCurrent() -> Bool {
        guard let session else { return false }
        // Hard safety rule: NEVER send exitPlayback or liveView if recording started!
        return session.linkStatus.isConnected
            && session.connectionGeneration == expectedEpoch
            && session.telemetry.recording.isConfirmedStopped
    }

    func inPlayback() -> Bool {
        guard let session else { return false }
        if playbackExitConfirmed {
            return session.isInPlaybackMode
        }
        // Treat the camera as still in playback until exitPlayback has been transmitted AND
        // a strictly newer post-exit 0x02/0x80 observation confirms inPlayback == false.
        guard let baseline = exitBaseline0280 else {
            return session.isInPlaybackMode || session.isPlaybackExitUncertain
        }
        if session.isInPlaybackMode { return true }
        if session.hasConfirmedPlaybackExited(since: baseline) {
            playbackExitConfirmed = true
            return false
        }
        return true
    }

    func pictureFresh() -> Bool {
        guard let session else { return true }
        // If live preview isn't active or is thermally paused (cannot decode/present),
        // exiting playback alone completes return cleanly without blocking recording Start.
        guard session.isLivePreviewRequested, session.liveVideo.policy.canPresentVideo else {
            return true
        }
        // Require at least one newly decoded/enqueued preview frame AFTER exiting playback
        // so a stale pre-browse `hasRenderedPicture` never skips re-enabling live view.
        return session.liveVideo.enqueuedFrames > baselineEnqueuedFrames
            && session.liveVideo.hasRenderedPicture
    }

    func exitPlayback() async -> Bool {
        guard let session,
              session.connectionGeneration == expectedEpoch,
              session.telemetry.recording.isConfirmedStopped
        else { return false }

        // Preserve already-confirmed exit across retries (e.g., if preview is still warming up).
        if playbackExitConfirmed {
            return true
        }
        if let existing = exitBaseline0280, session.hasConfirmedPlaybackExited(since: existing) {
            playbackExitConfirmed = true
            return true
        }

        let result = await session.requestMediaExitPlayback(timeout: .milliseconds(900))
        guard result.transmitted else { return false }
        didTransmitExit = true
        if let baseline = result.baseline0280, exitBaseline0280 == nil {
            exitBaseline0280 = baseline
        }
        if result.confirmedByTelemetry {
            playbackExitConfirmed = true
            return true
        }
        if let baseline = exitBaseline0280, session.hasConfirmedPlaybackExited(since: baseline) {
            playbackExitConfirmed = true
            return true
        }
        return result.replyAccepted
    }

    func enableLiveView() -> Bool {
        guard let session, session.connectionGeneration == expectedEpoch else { return false }
        return session.restoreLiveViewAfterMediaBrowse()
    }

    func completed(restored: Bool) {
        guard let session, session.connectionGeneration == expectedEpoch else { return }
        let exitVerified = playbackExitConfirmed
            || (exitBaseline0280.map { session.hasConfirmedPlaybackExited(since: $0) } ?? false)
        if exitVerified {
            // Keep confirmed playback exit independent of preview recovery exhaustion so a live
            // preview stall never wedges Start Recording once 0x02/0x80 confirmed !inPlayback.
            playbackExitConfirmed = true
            session.setPlaybackExitUncertain(false)
            if !restored {
                SessionLogStore.shared.append(
                    "offload",
                    "playback exit confirmed for \(session.camera.nickname), but live preview did not render before deadline"
                )
            }
        } else if didTransmitExit {
            session.setPlaybackExitUncertain(true)
        }
    }
}

