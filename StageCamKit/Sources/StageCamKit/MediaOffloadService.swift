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

/// Requested media transfer quality. Defaults to `.proxyLRF` so 64 GB iPads stay safe and transfers
/// finish quickly over show Wi-Fi.
public enum OffloadQuality: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case proxyLRF
    case original

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .proxyLRF: ".LRF Proxy"
        case .original: "Full .MP4"
        }
    }

    public var detailLabel: String {
        switch self {
        case .proxyLRF: "Lightweight 720p proxy (fast, iPad-friendly)"
        case .original: "Full-resolution camera original"
        }
    }
}

/// Brand-neutral media clip discovered on a connected camera's storage card or internal memory.
public struct CameraMediaClip: Equatable, Hashable, Identifiable, Codable, Sendable {
    public var id: String
    public var fileName: String
    public var remotePath: String
    public var proxyPath: String?
    public var sizeBytes: UInt64
    public var proxySizeBytes: UInt64?
    public var createdAt: Date?
    public var durationSeconds: Double?
    /// Storage mount index (`0` = microSD card, `1` = internal memory).
    public var storageSlot: Int
    /// True when the camera manifest confirmed `storageSlot` via a store-specific query counter
    /// or single-mount hardware policy. Prevents falling back to another mount with the same path.
    public var storageKnown: Bool
    public var cameraID: UUID
    public var cameraNickname: String

    public init(
        id: String? = nil,
        fileName: String,
        remotePath: String,
        proxyPath: String? = nil,
        sizeBytes: UInt64,
        proxySizeBytes: UInt64? = nil,
        createdAt: Date? = nil,
        durationSeconds: Double? = nil,
        storageSlot: Int = 0,
        storageKnown: Bool = false,
        cameraID: UUID,
        cameraNickname: String
    ) {
        if let id {
            self.id = id
        } else {
            let stampPart = createdAt.map { "|ts=\(Int($0.timeIntervalSince1970))" } ?? ""
            let sizePart = sizeBytes > 0 ? "|size=\(sizeBytes)" : ""
            self.id = "\(cameraID.uuidString):\(storageSlot):\(remotePath)\(stampPart)\(sizePart)"
        }
        self.fileName = fileName
        self.remotePath = remotePath
        self.proxyPath = proxyPath
        self.sizeBytes = sizeBytes
        self.proxySizeBytes = proxySizeBytes
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.storageSlot = storageSlot
        self.storageKnown = storageKnown
        self.cameraID = cameraID
        self.cameraNickname = cameraNickname
    }

    /// Maps an OpenCine `MediaFile` manifest record into a brand-neutral `CameraMediaClip`.
    public init(
        mediaFile: MediaFile,
        cameraID: UUID,
        cameraNickname: String,
        singleSDStorage: Bool = false
    ) {
        let resolvedSlot = MediaHTTP.resolvedStorage(
            stamped: mediaFile.storage,
            handle: mediaFile.handle != 0 ? mediaFile.handle : mediaFile.cmdHandle,
            winner: nil,
            singleSdStorage: singleSDStorage
        )
        let proxy = MediaHTTP.proxyPaths(mediaFile).first
        let stampPart = mediaFile.filenameTimestamp.map { "|stamp=\($0)" } ?? ""
        let sizePart = mediaFile.sizeBytes > 0 ? "|size=\(mediaFile.sizeBytes)" : ""
        let contentQualifiedID = "\(cameraID.uuidString):\(resolvedSlot):\(mediaFile.path)\(stampPart)\(sizePart)"
        self.init(
            id: contentQualifiedID,
            fileName: mediaFile.filename,
            remotePath: mediaFile.path,
            proxyPath: proxy,
            sizeBytes: mediaFile.sizeBytes,
            proxySizeBytes: nil,
            createdAt: mediaFile.captureDate,
            durationSeconds: mediaFile.durationSeconds > 0 ? Double(mediaFile.durationSeconds) : nil,
            storageSlot: resolvedSlot,
            storageKnown: singleSDStorage || (mediaFile.storageKnown == true),
            cameraID: cameraID,
            cameraNickname: cameraNickname
        )
    }

    public var hasProxy: Bool {
        guard let proxyPath else { return false }
        return !proxyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var fileExtension: String {
        (fileName as NSString).pathExtension.uppercased()
    }

    public var isVideo: Bool {
        MediaKind.from(extension: fileExtension) == .video
    }

    public var storageLabel: String {
        storageSlot == 1 ? "Internal" : "SD"
    }

    public func effectiveRemotePath(for quality: OffloadQuality) -> String? {
        switch quality {
        case .original:
            return remotePath
        case .proxyLRF:
            return hasProxy ? proxyPath : nil
        }
    }

    /// Exact byte size reported by the camera manifest for `quality` (nil when estimated/unknown).
    public func exactManifestBytes(for quality: OffloadQuality) -> UInt64? {
        switch quality {
        case .original:
            return sizeBytes > 0 ? sizeBytes : nil
        case .proxyLRF:
            if let proxySizeBytes, proxySizeBytes > 0 {
                return proxySizeBytes
            }
            return nil
        }
    }

    public func estimatedBytes(for quality: OffloadQuality) -> UInt64? {
        switch quality {
        case .original:
            return sizeBytes > 0 ? sizeBytes : nil
        case .proxyLRF:
            if let proxySizeBytes, proxySizeBytes > 0 {
                return proxySizeBytes
            }
            // Conservative ~8% estimate of original when camera manifest omits LRF byte count,
            // bounded below by 2 MB when duration/size is known so preflight stays realistic.
            if sizeBytes > 0 {
                return max(2_000_000, sizeBytes / 12)
            }
            return nil
        }
    }

    /// Produces a Photos/Files-friendly local file name. DJI `.LRF` / `.XRF` / `.LRV` proxies are
    /// standard MP4 streams in disguise; renaming to `_proxy.mp4` ensures Photos and QuickTime import
    /// them without rejecting the vendor extension.
    public func exportFileName(for quality: OffloadQuality, taggedAsQuickTime: Bool = false) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let safeStem = stem.isEmpty ? "StageCamClip" : stem
        switch quality {
        case .proxyLRF:
            return taggedAsQuickTime ? "\(safeStem)_proxy.mov" : "\(safeStem)_proxy.mp4"
        case .original:
            if taggedAsQuickTime && isVideo {
                return "\(safeStem).mov"
            }
            let ext = (fileName as NSString).pathExtension
            return ext.isEmpty ? "\(safeStem).mp4" : fileName
        }
    }

    public var formattedDuration: String? {
        guard let durationSeconds, durationSeconds > 0 else { return nil }
        return MediaClipFormatting.durationLabel(seconds: Int(durationSeconds.rounded()))
    }

    public func formattedSize(for quality: OffloadQuality) -> String {
        switch quality {
        case .original:
            return sizeBytes > 0 ? Self.formatByteCount(sizeBytes) : "Size unknown"
        case .proxyLRF:
            if let proxySizeBytes, proxySizeBytes > 0 {
                return Self.formatByteCount(proxySizeBytes)
            }
            if let est = estimatedBytes(for: .proxyLRF) {
                return "~\(Self.formatByteCount(est)) (.LRF)"
            }
            return ".LRF proxy"
        }
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
}

/// Real-time streaming transfer progress snapshot.
public struct MediaTransferProgress: Equatable, Sendable {
    public var bytesWritten: UInt64
    public var totalBytesExpected: UInt64?

    public init(bytesWritten: UInt64, totalBytesExpected: UInt64? = nil) {
        self.bytesWritten = bytesWritten
        self.totalBytesExpected = totalBytesExpected
    }

    public var fractionCompleted: Double? {
        guard let total = totalBytesExpected, total > 0 else { return nil }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(total)))
    }
}

/// Completed streaming download pointing to a file on disk (never buffered in memory).
public struct MediaDownloadOutcome: Equatable, Sendable {
    public var localFileURL: URL
    public var bytesWritten: UInt64
    public var resolvedStorageSlot: Int

    public init(localFileURL: URL, bytesWritten: UInt64, resolvedStorageSlot: Int) {
        self.localFileURL = localFileURL
        self.bytesWritten = bytesWritten
        self.resolvedStorageSlot = resolvedStorageSlot
    }
}

/// Thrown when an in-flight download is cancelled/paused, optionally carrying URLSession resumeData
/// and the storage slot that was actually resolved (including after cross-mount fallback).
public struct MediaTransferCancelledError: Error, Sendable {
    public let resumeData: Data?
    public let bytesWritten: UInt64
    public let resolvedStorageSlot: Int?

    public init(
        resumeData: Data? = nil,
        bytesWritten: UInt64 = 0,
        resolvedStorageSlot: Int? = nil
    ) {
        self.resumeData = resumeData
        self.bytesWritten = bytesWritten
        self.resolvedStorageSlot = resolvedStorageSlot
    }
}

/// Thrown when a recoverable network error interrupts a download while `URLSession` captured
/// `NSURLSessionDownloadTaskResumeData`, preserving partial progress for resume.
public struct MediaTransferInterruptedError: Error, LocalizedError, Sendable {
    public let underlyingDescription: String
    public let resumeData: Data
    public let bytesWritten: UInt64
    public let resolvedStorageSlot: Int?

    public init(
        underlyingDescription: String,
        resumeData: Data,
        bytesWritten: UInt64 = 0,
        resolvedStorageSlot: Int? = nil
    ) {
        self.underlyingDescription = underlyingDescription
        self.resumeData = resumeData
        self.bytesWritten = bytesWritten
        self.resolvedStorageSlot = resolvedStorageSlot
    }

    public var errorDescription: String? {
        "Clip download interrupted (\(underlyingDescription)). Partial progress saved for resume."
    }
}

/// Errors raised by wireless clip browsing and offload.
public enum MediaOffloadError: Error, Equatable, LocalizedError, Sendable {
    case recordingInProgress(cameraNames: [String])
    case recordingStateUnknown(cameraNames: [String])
    case cameraDisconnected(nickname: String)
    case insufficientStorage(requiredBytes: UInt64, availableBytes: UInt64)
    case proxyUnavailable(fileName: String)
    case cancelled
    case invalidMediaURL
    case httpError(statusCode: Int)
    case browseUnavailable(String)
    case transferFailed(String)

    public var errorDescription: String? {
        switch self {
        case .recordingInProgress(let names):
            let list = names.joined(separator: ", ")
            return "Clip offload is blocked while recording (\(list)). Stop all cameras before browsing or downloading clips."
        case .recordingStateUnknown(let names):
            let list = names.joined(separator: ", ")
            return "Clip offload is blocked because recording state is unknown (\(list)). Wait for confirmed STOPPED telemetry."
        case .cameraDisconnected(let nickname):
            return "\(nickname) is not connected on the show Wi-Fi network."
        case .insufficientStorage(let required, let available):
            let reqStr = CameraMediaClip.formatByteCount(required)
            let availStr = CameraMediaClip.formatByteCount(available)
            return "Not enough iPad storage (\(availStr) free; need \(reqStr) plus safety headroom). Switch to .LRF Proxy or offload to a USB-C SSD."
        case .proxyUnavailable(let fileName):
            return "\(fileName) has no .LRF proxy file on the camera. Switch to Full .MP4 to download the original."
        case .cancelled:
            return "Transfer cancelled."
        case .invalidMediaURL:
            return "Could not build camera media URL."
        case .httpError(let code):
            return "Camera media server returned HTTP \(code)."
        case .browseUnavailable(let detail):
            return "Could not browse camera clips: \(detail)"
        case .transferFailed(let detail):
            return "Clip download failed: \(detail)"
        }
    }
}

/// Safety reason explaining why wireless offload is currently blocked.
public enum MediaOffloadBlockReason: Equatable, Sendable {
    case recordingInProgress(cameraNames: [String])
    case recordingStateUnknown(cameraNames: [String])

    public var error: MediaOffloadError {
        switch self {
        case .recordingInProgress(let names): .recordingInProgress(cameraNames: names)
        case .recordingStateUnknown(let names): .recordingStateUnknown(cameraNames: names)
        }
    }

    public var message: String {
        error.localizedDescription
    }
}

/// Severity tier returned by local device storage preflight checks.
public enum StoragePreflightSeverity: String, Equatable, Hashable, Sendable {
    case ok
    case warning
    case blocked
}

/// Result of preflight free-space evaluation before downloading one or more clips.
public struct StoragePreflightResult: Equatable, Sendable {
    public var availableBytes: UInt64?
    public var estimatedRequiredBytes: UInt64?
    public var severity: StoragePreflightSeverity
    public var message: String?
    public var suggestsProxy: Bool

    public init(
        availableBytes: UInt64?,
        estimatedRequiredBytes: UInt64?,
        severity: StoragePreflightSeverity,
        message: String? = nil,
        suggestsProxy: Bool = false
    ) {
        self.availableBytes = availableBytes
        self.estimatedRequiredBytes = estimatedRequiredBytes
        self.severity = severity
        self.message = message
        self.suggestsProxy = suggestsProxy
    }
}

/// Pure storage preflight evaluator protecting 64 GB iPads from filling local disk.
public enum DeviceStoragePreflight {
    /// Minimum free headroom always preserved on the iPad (1 GiB).
    public static let defaultMinimumHeadroomBytes: UInt64 = 1_073_741_824
    /// Tight-space warning threshold remaining after download (4 GiB).
    public static let defaultLowSpaceWarningBytes: UInt64 = 4_294_967_296

    /// Queries the iPad/Mac home volume using `volumeAvailableCapacityForImportantUsageKey`
    /// (falling back to `volumeAvailableCapacityKey` when unavailable).
    public static func systemAvailableCapacityBytes() -> UInt64? {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let values = try? homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important >= 0 {
            return UInt64(important)
        }
        if let standard = values.volumeAvailableCapacity, standard >= 0 {
            return UInt64(standard)
        }
        return nil
    }

    /// Evaluates whether downloading `requiredBytes` at `quality` leaves safe headroom.
    public static func evaluate(
        availableBytes: UInt64?,
        requiredBytes: UInt64?,
        quality: OffloadQuality,
        willRemuxMetadata: Bool = false,
        minimumHeadroomBytes: UInt64 = defaultMinimumHeadroomBytes,
        lowSpaceWarningBytes: UInt64 = defaultLowSpaceWarningBytes
    ) -> StoragePreflightResult {
        // Lossless passthrough metadata remux writes a temporary sibling copy before replacing.
        let effectiveRequired: UInt64?
        if let requiredBytes {
            if willRemuxMetadata {
                let (doubled, overflow) = requiredBytes.multipliedReportingOverflow(by: 2)
                effectiveRequired = overflow ? UInt64.max : doubled
            } else {
                effectiveRequired = requiredBytes
            }
        } else {
            effectiveRequired = nil
        }

        guard let availableBytes else {
            return StoragePreflightResult(
                availableBytes: nil,
                estimatedRequiredBytes: effectiveRequired,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        }

        let suggestProxy = (quality == .original)

        if let effectiveRequired {
            let (neededWithHeadroom, overflow) = effectiveRequired.addingReportingOverflow(minimumHeadroomBytes)
            let floorBytes = overflow ? UInt64.max : neededWithHeadroom
            if availableBytes < floorBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                let reqStr = CameraMediaClip.formatByteCount(effectiveRequired)
                let tip = suggestProxy
                    ? "Switch to .LRF Proxy or export directly to a USB-C SSD."
                    : "Free space on this iPad or export to a USB-C SSD."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: effectiveRequired,
                    severity: .blocked,
                    message: "Only \(availStr) free on iPad (need \(reqStr) + 1 GB headroom). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            let remainingAfter = availableBytes - effectiveRequired
            if remainingAfter < lowSpaceWarningBytes {
                let remStr = CameraMediaClip.formatByteCount(remainingAfter)
                let tip = suggestProxy
                    ? "Consider .LRF Proxy to save space or move files to a USB-C SSD."
                    : "Consider exporting to Files / USB-C SSD and clearing local cache afterwards."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: effectiveRequired,
                    severity: .warning,
                    message: "Storage is tight (\(remStr) would remain). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            return StoragePreflightResult(
                availableBytes: availableBytes,
                estimatedRequiredBytes: effectiveRequired,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        } else {
            if availableBytes < minimumHeadroomBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: nil,
                    severity: .blocked,
                    message: "Critically low iPad storage (\(availStr) free). Free space before offloading clips.",
                    suggestsProxy: suggestProxy
                )
            }
            if availableBytes < lowSpaceWarningBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                let tip = suggestProxy
                    ? "Use .LRF Proxy or offload to a USB-C SSD."
                    : "Export to Files / USB-C SSD and clear local cache afterwards."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: nil,
                    severity: .warning,
                    message: "Low iPad storage (\(availStr) free). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            return StoragePreflightResult(
                availableBytes: availableBytes,
                estimatedRequiredBytes: nil,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        }
    }
}

/// A candidate `ShowTakeSidecar` matched against a camera's recording interval for a clip.
public struct TakeSidecarMatchCandidate: Equatable, Identifiable, Sendable {
    public var id: UUID { take.id }
    public let take: ShowTakeSidecar
    public let camera: TakeCameraRecord
    public let intervalStart: Date
    public let intervalEnd: Date
    public let overlapSeconds: TimeInterval
    public let boundaryGapSeconds: TimeInterval

    public var isDirectIntervalMatch: Bool {
        boundaryGapSeconds == 0
    }

    public init(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord,
        intervalStart: Date,
        intervalEnd: Date,
        overlapSeconds: TimeInterval,
        boundaryGapSeconds: TimeInterval
    ) {
        self.take = take
        self.camera = camera
        self.intervalStart = intervalStart
        self.intervalEnd = intervalEnd
        self.overlapSeconds = overlapSeconds
        self.boundaryGapSeconds = boundaryGapSeconds
    }
}

/// Resolution produced by `TakeSidecarMatcher.resolve(clip:in:toleranceSeconds:)`.
/// Ambiguous multi-take matches require explicit operator confirmation before metadata/GPS injection.
public enum TakeSidecarMatchResolution: Equatable, Sendable {
    case none
    case unambiguous(TakeSidecarMatchCandidate)
    case ambiguous(candidates: [TakeSidecarMatchCandidate])

    public var unambiguousCandidate: TakeSidecarMatchCandidate? {
        if case .unambiguous(let candidate) = self { return candidate }
        return nil
    }

    public var candidates: [TakeSidecarMatchCandidate] {
        switch self {
        case .none: []
        case .unambiguous(let candidate): [candidate]
        case .ambiguous(let candidates): candidates
        }
    }

    public var isAmbiguous: Bool {
        if case .ambiguous = self { return true }
        return false
    }
}

/// Matches an offloaded camera clip to its corresponding `ShowTakeSidecar` ONLY when both the
/// exact camera UUID AND per-camera recording interval (`startedAtUTC..stoppedAtUTC`) match.
/// Prefers direct interval overlap (accurately matching split clips inside long takes) over
/// tolerance-margin hits, and flags ambiguous multi-take matches so automatic GPS injection is
/// skipped until the operator explicitly confirms the take.
public enum TakeSidecarMatcher {
    public static func resolve(
        clip: CameraMediaClip,
        in takes: [ShowTakeSidecar],
        toleranceSeconds: TimeInterval = 120
    ) -> TakeSidecarMatchResolution {
        guard let clipDate = clip.createdAt, !takes.isEmpty else { return .none }
        let safeTolerance = max(0, toleranceSeconds.isFinite ? toleranceSeconds : 0)
        let clipDuration: TimeInterval
        if let rawDur = clip.durationSeconds, rawDur.isFinite, rawDur > 0 {
            clipDuration = rawDur
        } else {
            clipDuration = 0
        }
        let clipStart = clipDate
        let clipEnd = clipDate.addingTimeInterval(clipDuration)

        var directMatches: [TakeSidecarMatchCandidate] = []
        var marginMatches: [TakeSidecarMatchCandidate] = []

        for take in takes {
            guard let camRecord = take.cameras.first(where: { $0.cameraID == clip.cameraID }) else {
                continue
            }
            let intervalStart = camRecord.startedAtUTC ?? take.startedAtUTC
            let fallbackEnd = intervalStart.addingTimeInterval(max(clipDuration, 60))
            let rawIntervalEnd = camRecord.stoppedAtUTC ?? take.stoppedAtUTC ?? fallbackEnd
            let intervalEnd = max(intervalStart, rawIntervalEnd)

            let overlaps: Bool
            let overlapSeconds: TimeInterval
            let boundaryGapSeconds: TimeInterval
            if clipDuration > 0 && intervalEnd > intervalStart {
                let overlapStart = max(clipStart, intervalStart)
                let overlapEnd = min(clipEnd, intervalEnd)
                let duration = overlapEnd.timeIntervalSince(overlapStart)
                overlaps = duration > 0
                overlapSeconds = max(0, duration)
            } else {
                overlaps = (clipStart >= intervalStart && clipStart <= intervalEnd)
                overlapSeconds = 0
            }
            if overlaps {
                boundaryGapSeconds = 0
            } else if clipStart < intervalStart {
                // Non-overlapping pre-take clip: measure from clipStart so a long independent
                // earlier recording whose tail merely touches or ends near take start never attaches.
                boundaryGapSeconds = intervalStart.timeIntervalSince(clipStart)
            } else {
                boundaryGapSeconds = clipStart.timeIntervalSince(intervalEnd)
            }

            guard boundaryGapSeconds <= safeTolerance else { continue }

            let candidate = TakeSidecarMatchCandidate(
                take: take,
                camera: camRecord,
                intervalStart: intervalStart,
                intervalEnd: intervalEnd,
                overlapSeconds: overlapSeconds,
                boundaryGapSeconds: boundaryGapSeconds
            )
            if overlaps {
                directMatches.append(candidate)
            } else {
                marginMatches.append(candidate)
            }
        }

        if directMatches.count == 1 {
            return .unambiguous(directMatches[0])
        }
        if directMatches.count > 1 {
            let sorted = directMatches.sorted { lhs, rhs in
                if lhs.overlapSeconds != rhs.overlapSeconds {
                    return lhs.overlapSeconds > rhs.overlapSeconds
                }
                let lStartDist = abs(clipStart.timeIntervalSince(lhs.intervalStart))
                let rStartDist = abs(clipStart.timeIntervalSince(rhs.intervalStart))
                if lStartDist != rStartDist {
                    return lStartDist < rStartDist
                }
                if lhs.take.startedAtUTC != rhs.take.startedAtUTC {
                    return lhs.take.startedAtUTC < rhs.take.startedAtUTC
                }
                return lhs.take.id.uuidString < rhs.take.id.uuidString
            }
            return .ambiguous(candidates: sorted)
        }

        if marginMatches.count == 1 {
            return .unambiguous(marginMatches[0])
        }
        if marginMatches.count > 1 {
            let sorted = marginMatches.sorted { lhs, rhs in
                if lhs.boundaryGapSeconds != rhs.boundaryGapSeconds {
                    return lhs.boundaryGapSeconds < rhs.boundaryGapSeconds
                }
                let lStartDist = abs(clipStart.timeIntervalSince(lhs.intervalStart))
                let rStartDist = abs(clipStart.timeIntervalSince(rhs.intervalStart))
                if lStartDist != rStartDist {
                    return lStartDist < rStartDist
                }
                if lhs.take.startedAtUTC != rhs.take.startedAtUTC {
                    return lhs.take.startedAtUTC < rhs.take.startedAtUTC
                }
                return lhs.take.id.uuidString < rhs.take.id.uuidString
            }
            return .ambiguous(candidates: sorted)
        }

        return .none
    }

    /// Returns a matched `(take, camera)` pair ONLY when the match is unambiguous.
    /// Returns `nil` for `.none` or `.ambiguous` matches so automatic tagging/GPS never guesses.
    public static func match(
        clip: CameraMediaClip,
        in takes: [ShowTakeSidecar],
        toleranceSeconds: TimeInterval = 120
    ) -> (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        switch resolve(clip: clip, in: takes, toleranceSeconds: toleranceSeconds) {
        case .unambiguous(let candidate):
            return (candidate.take, candidate.camera)
        case .none, .ambiguous:
            return nil
        }
    }
}

/// Metadata actually embedded inside a completed, ready-to-export local clip on disk.
/// Stored alongside the persisted ready index so UI badges always reflect the exported file
/// rather than transient next-download selection state.
public struct CompletedClipMetadata: Codable, Equatable, Sendable {
    public var metadataTagged: Bool
    public var takeTitle: String?
    public var embeddedGPS: Bool

    public init(
        metadataTagged: Bool,
        takeTitle: String? = nil,
        embeddedGPS: Bool = false
    ) {
        self.metadataTagged = metadataTagged
        self.takeTitle = takeTitle
        self.embeddedGPS = embeddedGPS
    }
}

/// Durable persisted entry for a completed "Ready on iPad" offloaded clip stored under
/// `Library/Application Support/StageCam/OffloadStaging/` (excluded from iCloud Backup).
public struct PersistedReadyClipEntry: Codable, Equatable, Sendable {
    public var transferID: String
    public var clip: CameraMediaClip
    public var quality: OffloadQuality
    /// Path relative to the staging directory so container UUID shifts across app updates never break recovery.
    public var relativePath: String
    public var metadataTagged: Bool
    public var embeddedTakeTitle: String?
    public var embeddedGPSLocation: Bool
    public var completedAtUTC: Date
    public var fileSizeBytes: UInt64

    public init(
        transferID: String,
        clip: CameraMediaClip,
        quality: OffloadQuality,
        relativePath: String,
        metadataTagged: Bool,
        embeddedTakeTitle: String? = nil,
        embeddedGPSLocation: Bool = false,
        completedAtUTC: Date = Date(),
        fileSizeBytes: UInt64
    ) {
        self.transferID = transferID
        self.clip = clip
        self.quality = quality
        self.relativePath = relativePath
        self.metadataTagged = metadataTagged
        self.embeddedTakeTitle = embeddedTakeTitle
        self.embeddedGPSLocation = embeddedGPSLocation
        self.completedAtUTC = completedAtUTC
        self.fileSizeBytes = fileSizeBytes
    }

    private enum CodingKeys: String, CodingKey {
        case transferID
        case clip
        case quality
        case relativePath
        case metadataTagged
        case embeddedTakeTitle
        case embeddedGPSLocation
        case completedAtUTC
        case fileSizeBytes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.transferID = try c.decode(String.self, forKey: .transferID)
        self.clip = try c.decode(CameraMediaClip.self, forKey: .clip)
        self.quality = try c.decode(OffloadQuality.self, forKey: .quality)
        self.relativePath = try c.decode(String.self, forKey: .relativePath)
        self.metadataTagged = try c.decode(Bool.self, forKey: .metadataTagged)
        self.embeddedTakeTitle = try c.decodeIfPresent(String.self, forKey: .embeddedTakeTitle)
        self.embeddedGPSLocation = try c.decodeIfPresent(Bool.self, forKey: .embeddedGPSLocation) ?? false
        self.completedAtUTC = try c.decode(Date.self, forKey: .completedAtUTC)
        self.fileSizeBytes = try c.decode(UInt64.self, forKey: .fileSizeBytes)
    }

    public var completedMetadata: CompletedClipMetadata {
        CompletedClipMetadata(
            metadataTagged: metadataTagged,
            takeTitle: embeddedTakeTitle,
            embeddedGPS: embeddedGPSLocation
        )
    }
}

/// Atomic on-disk index of completed offloaded clips reconciled on app launch.
public struct PersistedOffloadStagingIndex: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var entries: [PersistedReadyClipEntry]

    public init(
        schemaVersion: Int = PersistedOffloadStagingIndex.currentSchemaVersion,
        entries: [PersistedReadyClipEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }
}

/// Lifecycle state for a single clip offload transfer.
public enum MediaOffloadTransferStatus: Equatable, Sendable {
    case idle
    case downloading(progress: MediaTransferProgress)
    case taggingMetadata
    case paused(resumeBytes: UInt64, reason: String)
    case completed(localFileURL: URL, metadataTagged: Bool)
    case failed(String)

    public var isInFlight: Bool {
        switch self {
        case .downloading, .taggingMetadata: true
        case .idle, .paused, .completed, .failed: false
        }
    }

    public var completedFileURL: URL? {
        if case .completed(let url, _) = self { return url }
        return nil
    }
}

/// Cached per-clip take-sidecar resolution snapshot keyed by `(clip, takesRevision, confirmedTakeID)`
/// so each clip row resolves matching takes once per revision instead of re-scanning on every badge,
/// preflight check, and action button.
public struct ClipMatchSnapshot: Equatable, Sendable {
    public let clipID: String
    public let resolution: TakeSidecarMatchResolution
    public let matchedTake: ShowTakeSidecar?
    public let matchedCamera: TakeCameraRecord?
    public let hasStaleConfirmedTake: Bool

    public var matchedPair: (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        guard let matchedTake else { return nil }
        return (matchedTake, matchedCamera)
    }

    public init(
        clipID: String,
        resolution: TakeSidecarMatchResolution,
        matchedTake: ShowTakeSidecar?,
        matchedCamera: TakeCameraRecord?,
        hasStaleConfirmedTake: Bool
    ) {
        self.clipID = clipID
        self.resolution = resolution
        self.matchedTake = matchedTake
        self.matchedCamera = matchedCamera
        self.hasStaleConfirmedTake = hasStaleConfirmedTake
    }
}

/// Isolated per-transfer observable byte-progress state so streaming progress ticks (throttled to
/// `<= 4 Hz`) only invalidate the single active transfer's progress subview instead of invalidating
/// the entire `MediaOffloadCoordinator.transfers` dictionary.
@MainActor
@Observable
public final class MediaOffloadTransferProgress {
    public let transferID: String
    public private(set) var progress: MediaTransferProgress

    public init(transferID: String, progress: MediaTransferProgress) {
        self.transferID = transferID
        self.progress = progress
    }

    public func update(_ next: MediaTransferProgress) {
        guard progress != next else { return }
        progress = next
    }
}

/// Observable transfer state record for one `(clip, quality)` pair.
public struct MediaOffloadTransferRecord: Equatable, Identifiable, Sendable {
    public let id: String
    public let clip: CameraMediaClip
    public let quality: OffloadQuality
    public var status: MediaOffloadTransferStatus

    public init(id: String, clip: CameraMediaClip, quality: OffloadQuality, status: MediaOffloadTransferStatus) {
        self.id = id
        self.clip = clip
        self.quality = quality
        self.status = status
    }
}

/// Injectable transport contract separating clip listing & streaming HTTP downloads from UI and
/// safety guardrails so every edge case is unit-tested deterministically on macOS and iPad Simulator.
public protocol MediaOffloadTransport: Sendable {
    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip]

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome
}

/// Lossless metadata injection closure signature (avoids Swift 6.2 closure-literal async default).
public typealias MediaMetadataInjector = @Sendable (
    _ sourceURL: URL,
    _ destinationURL: URL,
    _ take: ShowTakeSidecar,
    _ camera: TakeCameraRecord?
) async throws -> Void

/// Context-aware lossless metadata injection closure carrying clip-relative timing and live
/// `VideoMetadataPreferences` / GPS policy decisions re-checked at embed time.
public typealias ContextualMediaMetadataInjector = @Sendable (
    _ sourceURL: URL,
    _ destinationURL: URL,
    _ take: ShowTakeSidecar,
    _ camera: TakeCameraRecord?,
    _ clipContext: ClipMetadataContext,
    _ preferences: VideoMetadataPreferences?,
    _ allowGPSInVideo: Bool
) async throws -> Void

/// Named default lossless metadata injector (avoids `swiftlang/swift#92017` closure-literal async default).
public func defaultLosslessMediaMetadataInject(
    sourceURL: URL,
    destinationURL: URL,
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?
) async throws {
    #if canImport(AVFoundation)
    try await LosslessVideoMetadataInjector.injectLosslessly(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        take: take,
        camera: camera,
        fileType: .mov
    )
    #else
    throw MediaOffloadError.transferFailed("AVFoundation is unavailable on this platform.")
    #endif
}

/// Named default context-aware lossless metadata injector (avoids Swift 6.2 closure-literal async defaults).
/// Routes through `QuickTimeMovieStampingEngine` so stamped `.mov` clips carry verified SMPTE `tmcd`
/// (only when policy allows AND uncertainty is within threshold), clip-relative QuickTime `chap`
/// chapter tracks, and ProApps studio metadata without re-encoding or breaking vendor tracks.
public func defaultContextualLosslessMediaMetadataInject(
    sourceURL: URL,
    destinationURL: URL,
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?,
    clipContext: ClipMetadataContext,
    preferences: VideoMetadataPreferences?,
    allowGPSInVideo: Bool
) async throws {
    #if canImport(AVFoundation) && canImport(CoreMedia)
    let effectivePrefs = preferences ?? take.metadataPolicy?.asVideoMetadataPreferences ?? .nleMulticam
    let tcRequest = buildVerifiedTimecodeStampRequest(
        take: take,
        camera: camera,
        preferences: effectivePrefs
    )
    let studio = QuickTimeStudioMetadata.build(
        take: take,
        camera: camera,
        originalFileName: sourceURL.lastPathComponent
    )
    let request = QuickTimeStampRequest(
        take: take,
        camera: camera,
        clipContext: clipContext,
        preferences: effectivePrefs,
        allowGPSInVideo: allowGPSInVideo,
        timecode: tcRequest,
        chapters: [],
        studioMetadata: studio
    )
    _ = try await QuickTimeMovieStampingEngine.stamp(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        request: request
    )
    #else
    throw MediaOffloadError.transferFailed("AVFoundation is unavailable on this platform.")
    #endif
}

private func buildVerifiedTimecodeStampRequest(
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?,
    preferences: VideoMetadataPreferences
) -> QuickTimeTimecodeStampRequest? {
    guard preferences.sync.timecodePolicy == .generateWhenVerified,
          let camera,
          let rawTC = camera.timecodeAtStart?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawTC.isEmpty
    else {
        return nil
    }
    let rate = camera.frameRate.map { QuickTimeTimecodeRate.resolve(fps: $0, preferDropFrame: rawTC.contains(";")) }
        ?? FCPXMLTakeExporter.resolvedFrameRate(for: take)
    guard let parsedTC = try? QuickTimeSMPTETimecode.parse(rawTC, rate: rate) else {
        return nil
    }
    let source: QuickTimeTimecodeSource
    let uncertaintyMs: Double
    if let explicitSource = camera.timecodeSource, let explicitUnc = camera.timecodeUncertaintyMs {
        source = explicitSource
        uncertaintyMs = explicitUnc
    } else if let jamCam = take.timecodeJam?.record(for: camera.cameraID),
              jamCam.status == .verified,
              let offsetMs = jamCam.offsetMilliseconds
    {
        source = .hardwareVerified
        uncertaintyMs = abs(offsetMs)
    } else {
        // Honest fallback: unverified timecode stays in sidecar only.
        source = .sidecarFallback
        uncertaintyMs = .infinity
    }
    return QuickTimeTimecodeStampRequest(
        startTimecode: parsedTC,
        rate: rate,
        source: source,
        uncertaintyMs: uncertaintyMs
    )
}

/// Coordinator enforcing recording-safety guardrails, preflight free-space checks, streaming
/// downloads with pause/cancel/resume, and optional lossless take-metadata tagging.
@MainActor
@Observable
public final class MediaOffloadCoordinator {
    public var selectedQuality: OffloadQuality = .proxyLRF
    public var embedTakeMetadata: Bool = true {
        didSet {
            guard !isSyncingFromPreferences, oldValue != embedTakeMetadata else { return }
            onOffloadModeChanged?(embedTakeMetadata ? .taggedQuickTime : .original)
        }
    }
    public private(set) var clipsByCameraID: [UUID: [CameraMediaClip]] = [:]
    public private(set) var browseGenerationByCameraID: [UUID: UInt64] = [:]
    public private(set) var browsingCameraID: UUID?
    public private(set) var hasActiveTransfers: Bool = false
    public private(set) var transfers: [String: MediaOffloadTransferRecord] = [:]
    public private(set) var completedMetadataByKey: [String: CompletedClipMetadata] = [:]
    public private(set) var confirmedTakeIDByClipID: [String: UUID] = [:]
    public private(set) var availableStorageBytes: UInt64?
    public private(set) var lastTransferPausedByBackgroundExpiration: Bool = false
    public private(set) var lastNotice: String?
    public private(set) var lastError: String?

    /// Default minimum interval between published byte-progress UI updates (`0.25 s` -> `<= 4 Hz`).
    public static let defaultProgressPublishIntervalSeconds: TimeInterval = 0.25

    @ObservationIgnored public let stagingDirectory: URL
    @ObservationIgnored private let transport: any MediaOffloadTransport
    @ObservationIgnored private let sessionsProvider: @MainActor () -> [DJIStationSession]
    @ObservationIgnored private let recordingSafetySnapshotsProvider: (@MainActor () -> [DirectSoftAPCameraSnapshot])?
    @ObservationIgnored private let takesProvider: @MainActor () -> [ShowTakeSidecar]
    @ObservationIgnored private let takesRevisionProvider: (@MainActor () -> UInt64)?
    @ObservationIgnored private let locationTaggingEnabledProvider: (@MainActor () -> Bool)?
    @ObservationIgnored private let metadataPreferencesProvider: (@MainActor () -> VideoMetadataPreferences)?
    @ObservationIgnored private let onOffloadModeChanged: (@MainActor (VideoOffloadMode) -> Void)?
    @ObservationIgnored private let availableStorageProvider: @Sendable () -> UInt64?
    @ObservationIgnored private let customLegacyMetadataInjector: MediaMetadataInjector?
    @ObservationIgnored private let contextualMetadataInjector: ContextualMediaMetadataInjector
    @ObservationIgnored private let backgroundTaskDriver: any BackgroundTaskDriver
    @ObservationIgnored private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    @ObservationIgnored private let progressClock: @Sendable () -> TimeInterval
    @ObservationIgnored private let progressPublishIntervalSeconds: TimeInterval
    @ObservationIgnored private let logStore: SessionLogStore?
    @ObservationIgnored private var isSyncingFromPreferences: Bool = false

    @ObservationIgnored private var manifestClipIDsByCameraID: [UUID: (generation: UInt64, clipIDs: Set<String>)] = [:]
    @ObservationIgnored private var cachedTakesRevision: UInt64?
    @ObservationIgnored private var cachedTakesForRevision: [ShowTakeSidecar]?
    @ObservationIgnored private var clipMatchCacheByClipID: [String: CachedClipMatch] = [:]
    @ObservationIgnored internal private(set) var clipMatchResolveCount: Int = 0
    @ObservationIgnored private var progressStateByKey: [String: MediaOffloadTransferProgress] = [:]
    @ObservationIgnored private var progressThrottleByKey: [String: ProgressThrottleState] = [:]
    @ObservationIgnored private var browsingTask: Task<[CameraMediaClip], Error>? {
        didSet { syncActiveTransferState() }
    }
    @ObservationIgnored private var browsingOperationID: UUID?
    @ObservationIgnored private var browsingTaskOwnerID: UUID?
    @ObservationIgnored private var recordingDrainDepth: Int = 0
    @ObservationIgnored private var activeDownloadTasks: [String: Task<URL?, Never>] = [:] {
        didSet { syncActiveTransferState() }
    }
    @ObservationIgnored private var activeDownloadOperationIDs: [String: UUID] = [:]
    @ObservationIgnored private var localRemuxingKeys: Set<String> = []
    @ObservationIgnored private var cancelReasons: [String: CancelDisposition] = [:]
    @ObservationIgnored private var resumeStateByKey: [String: SavedResumeState] = [:]
    @ObservationIgnored private var activeWrittenBytesByKey: [String: UInt64] = [:]
    @ObservationIgnored private var activeReservationsByKey: [String: ActiveStorageReservation] = [:]
    @ObservationIgnored private var previousCompletedByKey: [String: CompletedTransferSnapshot] = [:]
    @ObservationIgnored private var persistedEntriesByKey: [String: PersistedReadyClipEntry] = [:]
    @ObservationIgnored private var unresolvedPersistedEntries: [PersistedReadyClipEntry] = []
    @ObservationIgnored private var indexLoadFailed: Bool = false
    @ObservationIgnored private var ownedTempFiles: Set<URL> = []

    private struct ClipMatchFingerprint: Equatable {
        let cameraID: UUID
        let createdAt: Date?
        let durationSeconds: Double?
        let confirmedTakeID: UUID?
    }

    private struct CachedClipMatch {
        let fingerprint: ClipMatchFingerprint
        let snapshot: ClipMatchSnapshot
    }

    private struct ProgressThrottleState {
        var lastPublishedAt: TimeInterval
        var pendingProgress: MediaTransferProgress?
        var trailingFlushTask: Task<Void, Never>?
    }

    private struct CompletedTransferSnapshot {
        let localFileURL: URL
        let metadataTagged: Bool
        let metadata: CompletedClipMetadata
        let persistedEntry: PersistedReadyClipEntry?
    }

    private struct SavedResumeState {
        let data: Data
        let host: String
        let connectionGeneration: UInt64
        let bytesWritten: UInt64
        let resolvedStorageSlot: Int?
    }

    private struct ActiveStorageReservation {
        let downloadBytes: UInt64
        let totalReservedBytes: UInt64
        let willRemux: Bool
    }

    private enum CancelDisposition: Equatable {
        case userCancel
        case userPause
        case recordingStarted
        case backgroundExpired
        case insufficientStorage(requiredBytes: UInt64, availableBytes: UInt64)
    }

    /// Durable backup-excluded staging directory under `Library/Application Support/StageCam/OffloadStaging/`.
    public static func defaultStagingDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StageCam", isDirectory: true)
            .appendingPathComponent("OffloadStaging", isDirectory: true)
    }

    public init(
        transport: any MediaOffloadTransport = DJIMediaOffloadTransport(),
        sessionsProvider: @escaping @MainActor () -> [DJIStationSession],
        recordingSafetySnapshotsProvider: (@MainActor () -> [DirectSoftAPCameraSnapshot])? = nil,
        takesProvider: @escaping @MainActor () -> [ShowTakeSidecar] = { [] },
        takesRevisionProvider: (@MainActor () -> UInt64)? = nil,
        locationTaggingEnabledProvider: (@MainActor () -> Bool)? = nil,
        metadataPreferencesProvider: (@MainActor () -> VideoMetadataPreferences)? = nil,
        onOffloadModeChanged: (@MainActor (VideoOffloadMode) -> Void)? = nil,
        availableStorageProvider: (@Sendable () -> UInt64?)? = nil,
        metadataInjector: MediaMetadataInjector? = nil,
        contextualMetadataInjector: ContextualMediaMetadataInjector? = nil,
        stagingDirectory: URL? = nil,
        backgroundTaskDriver: (any BackgroundTaskDriver)? = nil,
        thermalStateProvider: (@Sendable () -> ProcessInfo.ThermalState)? = nil,
        progressClock: (@Sendable () -> TimeInterval)? = nil,
        progressPublishIntervalSeconds: TimeInterval = MediaOffloadCoordinator.defaultProgressPublishIntervalSeconds,
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.transport = transport
        self.sessionsProvider = sessionsProvider
        self.recordingSafetySnapshotsProvider = recordingSafetySnapshotsProvider
        self.takesProvider = takesProvider
        self.takesRevisionProvider = takesRevisionProvider
        self.locationTaggingEnabledProvider = locationTaggingEnabledProvider
        self.metadataPreferencesProvider = metadataPreferencesProvider
        self.onOffloadModeChanged = onOffloadModeChanged
        self.availableStorageProvider = availableStorageProvider ?? DeviceStoragePreflight.systemAvailableCapacityBytes
        self.customLegacyMetadataInjector = metadataInjector
        self.contextualMetadataInjector = contextualMetadataInjector ?? defaultContextualLosslessMediaMetadataInject
        self.backgroundTaskDriver = backgroundTaskDriver ?? SystemBackgroundTaskDriver.shared
        self.thermalStateProvider = thermalStateProvider ?? defaultQuickTimeStampingThermalState
        self.progressClock = progressClock ?? { ProcessInfo.processInfo.systemUptime }
        self.progressPublishIntervalSeconds = max(0, progressPublishIntervalSeconds)
        self.logStore = logStore
        if let initialPrefs = metadataPreferencesProvider?() {
            self.isSyncingFromPreferences = true
            self.embedTakeMetadata = (initialPrefs.output.offloadMode == .taggedQuickTime)
            self.isSyncingFromPreferences = false
        }
        if let stagingDirectory {
            self.stagingDirectory = stagingDirectory
        } else if transport is DJIMediaOffloadTransport {
            self.stagingDirectory = Self.defaultStagingDirectory()
        } else {
            // Isolate mock-transport coordinators unless a stagingDirectory is explicitly supplied
            // so concurrent test suites never collide on the shared Application Support index.
            self.stagingDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("StageCamOffloadStaging-\(UUID().uuidString)", isDirectory: true)
        }
        self.availableStorageBytes = self.availableStorageProvider()
        self.loadAndReconcilePersistedIndex()
    }

    /// Synchronizes `embedTakeMetadata` from persisted `VideoMetadataPreferences.output.offloadMode`
    /// without triggering a recursive preference write.
    public func syncFromPreferences(_ preferences: VideoMetadataPreferences) {
        let nextEmbed = (preferences.output.offloadMode == .taggedQuickTime)
        guard embedTakeMetadata != nextEmbed else { return }
        isSyncingFromPreferences = true
        embedTakeMetadata = nextEmbed
        isSyncingFromPreferences = false
    }

    /// Evaluates hard recording safety across ALL cameras (saved DJI, iPhone Camera Nodes, and
    /// any active Direct SoftAP camera when `recordingSafetySnapshotsProvider` is supplied).
    /// Blocks browsing and downloads whenever ANY camera is confirmed recording OR any connected
    /// camera has `.unknown` recording state. Offline/disconnected cameras do not block idle cameras.
    public func recordingBlockReason() -> MediaOffloadBlockReason? {
        if recordingDrainDepth > 0 {
            return .recordingInProgress(cameraNames: ["Recording starting"])
        }
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        if let recordingSafetySnapshotsProvider {
            for snap in recordingSafetySnapshotsProvider() {
                if snap.recording.isConfirmedRecording {
                    recordingNames.append(snap.nickname)
                } else if snap.isConnected && snap.recording == .unknown {
                    unknownNames.append(snap.nickname)
                }
            }
        } else {
            for session in sessionsProvider() {
                if session.telemetry.recording.isConfirmedRecording {
                    recordingNames.append(session.camera.nickname)
                } else if session.linkStatus.isConnected && session.telemetry.recording == .unknown {
                    unknownNames.append(session.camera.nickname)
                }
            }
        }
        if !recordingNames.isEmpty {
            return .recordingInProgress(cameraNames: recordingNames)
        }
        if !unknownNames.isEmpty {
            return .recordingStateUnknown(cameraNames: unknownNames)
        }
        return nil
    }

    public var isBlockedByRecording: Bool {
        recordingBlockReason() != nil
    }

    private func syncActiveTransferState() {
        let next = (browsingTask != nil) || !activeDownloadTasks.isEmpty
        if hasActiveTransfers != next {
            hasActiveTransfers = next
        }
    }

    public func refreshAvailableStorage() {
        availableStorageBytes = availableStorageProvider()
    }

    public func transferKey(for clip: CameraMediaClip, quality: OffloadQuality) -> String {
        "\(clip.id):\(quality.rawValue)"
    }

    public func transferRecord(for clip: CameraMediaClip, quality: OffloadQuality? = nil) -> MediaOffloadTransferRecord? {
        transfers[transferKey(for: clip, quality: quality ?? selectedQuality)]
    }

    /// Returns the isolated observable progress state for an active transfer so SwiftUI progress
    /// views observe only their own transfer instead of invalidating the full `transfers` dictionary.
    public func transferProgress(for key: String) -> MediaOffloadTransferProgress? {
        progressStateByKey[key]
    }

    public func transferProgress(for clip: CameraMediaClip, quality: OffloadQuality? = nil) -> MediaOffloadTransferProgress? {
        progressStateByKey[transferKey(for: clip, quality: quality ?? selectedQuality)]
    }

    /// Returns the actual metadata & GPS state embedded inside an already-completed clip on disk.
    public func completedMetadata(for clip: CameraMediaClip, quality: OffloadQuality? = nil) -> CompletedClipMetadata? {
        completedMetadataByKey[transferKey(for: clip, quality: quality ?? selectedQuality)]
    }

    /// Returns the actual metadata & GPS state embedded inside an already-completed transfer record.
    public func completedMetadata(for record: MediaOffloadTransferRecord) -> CompletedClipMetadata? {
        completedMetadataByKey[record.id]
    }

    /// Explicitly invalidates cached `ClipMatchSnapshot` entries (called automatically whenever
    /// takes revision or confirmed take selections change).
    public func invalidateTakeMatchCache() {
        cachedTakesRevision = nil
        cachedTakesForRevision = nil
        clipMatchCacheByClipID.removeAll(keepingCapacity: true)
    }

    /// Computes or returns the cached `ClipMatchSnapshot` for `clip` at the current takes revision,
    /// avoiding repeated `TakeSidecarMatcher.resolve` scans across row badges, preflight checks,
    /// and action buttons.
    public func clipMatchSnapshot(for clip: CameraMediaClip) -> ClipMatchSnapshot {
        let revision: UInt64
        var fetchedTakes: [ShowTakeSidecar]?
        if let takesRevisionProvider {
            revision = takesRevisionProvider()
        } else {
            let takes = takesProvider()
            fetchedTakes = takes
            revision = Self.takesStructuralRevision(takes)
        }

        if cachedTakesRevision != revision {
            cachedTakesRevision = revision
            cachedTakesForRevision = fetchedTakes
            clipMatchCacheByClipID.removeAll(keepingCapacity: true)
        }

        let confirmedID = confirmedTakeIDByClipID[clip.id]
        let fingerprint = ClipMatchFingerprint(
            cameraID: clip.cameraID,
            createdAt: clip.createdAt,
            durationSeconds: clip.durationSeconds,
            confirmedTakeID: confirmedID
        )

        if let cached = clipMatchCacheByClipID[clip.id], cached.fingerprint == fingerprint {
            return cached.snapshot
        }

        let takes: [ShowTakeSidecar]
        if let fetchedTakes {
            takes = fetchedTakes
        } else if let cachedTakes = cachedTakesForRevision {
            takes = cachedTakes
        } else {
            let loaded = takesProvider()
            cachedTakesForRevision = loaded
            takes = loaded
        }

        clipMatchResolveCount += 1
        let resolution = TakeSidecarMatcher.resolve(clip: clip, in: takes)
        let matchedTake: ShowTakeSidecar?
        let matchedCamera: TakeCameraRecord?
        let hasStaleConfirmed: Bool
        if let confirmedID {
            if let confirmed = resolution.candidates.first(where: { $0.take.id == confirmedID }) {
                matchedTake = confirmed.take
                matchedCamera = confirmed.camera
                hasStaleConfirmed = false
            } else {
                matchedTake = nil
                matchedCamera = nil
                hasStaleConfirmed = true
            }
        } else {
            hasStaleConfirmed = false
            switch resolution {
            case .none, .ambiguous:
                matchedTake = nil
                matchedCamera = nil
            case .unambiguous(let candidate):
                matchedTake = candidate.take
                matchedCamera = candidate.camera
            }
        }

        let snapshot = ClipMatchSnapshot(
            clipID: clip.id,
            resolution: resolution,
            matchedTake: matchedTake,
            matchedCamera: matchedCamera,
            hasStaleConfirmedTake: hasStaleConfirmed
        )
        clipMatchCacheByClipID[clip.id] = CachedClipMatch(fingerprint: fingerprint, snapshot: snapshot)
        return snapshot
    }

    private static func takesStructuralRevision(_ takes: [ShowTakeSidecar]) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        func mix(_ value: UInt64) {
            h ^= value
            h &*= 0x100000001b3
        }
        func mixString(_ s: String) {
            for b in s.utf8 {
                h ^= UInt64(b)
                h &*= 0x100000001b3
            }
            mix(0xff)
        }
        mix(UInt64(takes.count))
        for take in takes {
            let uuidBytes = take.id.uuid
            mix(UInt64(uuidBytes.0) | (UInt64(uuidBytes.1) << 8) | (UInt64(uuidBytes.2) << 16) | (UInt64(uuidBytes.3) << 24)
                | (UInt64(uuidBytes.4) << 32) | (UInt64(uuidBytes.5) << 40) | (UInt64(uuidBytes.6) << 48) | (UInt64(uuidBytes.7) << 56))
            mix(UInt64(uuidBytes.8) | (UInt64(uuidBytes.9) << 8) | (UInt64(uuidBytes.10) << 16) | (UInt64(uuidBytes.11) << 24)
                | (UInt64(uuidBytes.12) << 32) | (UInt64(uuidBytes.13) << 40) | (UInt64(uuidBytes.14) << 48) | (UInt64(uuidBytes.15) << 56))
            mix(take.startedAtUTC.timeIntervalSinceReferenceDate.bitPattern)
            mix(take.stoppedAtUTC?.timeIntervalSinceReferenceDate.bitPattern ?? 0)
            mix(take.locationTaggingEnabled ? 1 : 0)
            mix(take.metadataPolicy?.locationTaggingEnabled == true ? 1 : 0)
            mix(take.metadataPolicy?.embedGPSInVideo == true ? 1 : 0)
            mixString(take.showTitle)
            mix(UInt64(take.markers.count))
            mix(UInt64(take.cameras.count))
            for cam in take.cameras {
                let cBytes = cam.cameraID.uuid
                mix(UInt64(cBytes.0) | (UInt64(cBytes.1) << 8) | (UInt64(cBytes.2) << 16) | (UInt64(cBytes.3) << 24)
                    | (UInt64(cBytes.4) << 32) | (UInt64(cBytes.5) << 40) | (UInt64(cBytes.6) << 48) | (UInt64(cBytes.7) << 56))
                mix(cam.startedAtUTC?.timeIntervalSinceReferenceDate.bitPattern ?? 0)
                mix(cam.stoppedAtUTC?.timeIntervalSinceReferenceDate.bitPattern ?? 0)
            }
        }
        return h
    }

    public func sidecarMatchResolution(for clip: CameraMediaClip) -> TakeSidecarMatchResolution {
        clipMatchSnapshot(for: clip).resolution
    }

    /// Records the operator's explicit take selection for an ambiguous multi-take match so
    /// lossless metadata and opt-in GPS tagging can proceed safely for `clip`.
    public func confirmTakeMatch(_ takeID: UUID, for clip: CameraMediaClip) {
        confirmedTakeIDByClipID[clip.id] = takeID
        clipMatchCacheByClipID.removeValue(forKey: clip.id)
    }

    /// Clears any operator-confirmed take selection for `clip`.
    public func clearConfirmedTakeMatch(for clip: CameraMediaClip) {
        confirmedTakeIDByClipID.removeValue(forKey: clip.id)
        clipMatchCacheByClipID.removeValue(forKey: clip.id)
    }

    /// True when the operator previously confirmed a take for `clip` that is no longer among
    /// the current matching take candidates (e.g. its sidecar was deleted).
    public func hasStaleConfirmedTake(for clip: CameraMediaClip) -> Bool {
        clipMatchSnapshot(for: clip).hasStaleConfirmedTake
    }

    /// True ONLY when `clip` was listed by a fresh `browseClips` on `session`'s CURRENT
    /// `connectionGeneration` while connected, preventing stale post-reconnect pulls from
    /// hitting a swapped SD card at a reused path. Runs in `O(1)` via the manifest ID index.
    public func isClipInCurrentManifest(_ clip: CameraMediaClip, session: DJIStationSession?) -> Bool {
        guard let session,
              session.cameraID == clip.cameraID,
              session.linkStatus.isConnected,
              browseGenerationByCameraID[session.cameraID] == session.connectionGeneration,
              let entry = manifestClipIDsByCameraID[session.cameraID],
              entry.generation == session.connectionGeneration
        else { return false }
        return entry.clipIDs.contains(clip.id)
    }

    /// Returns all `.LRF` proxy-capable clips in `session`'s current manifest that are neither
    /// completed nor currently in flight, in strictly `O(N)` time via the `Set<String>` index.
    public func pendingProxyClips(for session: DJIStationSession?) -> [CameraMediaClip] {
        guard let session,
              session.linkStatus.isConnected,
              browseGenerationByCameraID[session.cameraID] == session.connectionGeneration,
              let entry = manifestClipIDsByCameraID[session.cameraID],
              entry.generation == session.connectionGeneration,
              let listed = clipsByCameraID[session.cameraID]
        else { return [] }
        let validIDs = entry.clipIDs
        return listed.filter { clip in
            guard clip.hasProxy, validIDs.contains(clip.id) else { return false }
            let status = transfers[transferKey(for: clip, quality: .proxyLRF)]?.status ?? .idle
            switch status {
            case .completed, .downloading, .taggingMetadata:
                return false
            case .idle, .paused, .failed:
                return true
            }
        }
    }

    public func matchingTake(for clip: CameraMediaClip) -> (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        clipMatchSnapshot(for: clip).matchedPair
    }

    /// Computes remaining bytes already reserved by OTHER active transfers (including temporary
    /// metadata remux copies) so concurrent downloads cannot overcommit local iPad storage.
    private func reservedBytesForOtherActiveTransfers(excluding key: String?) -> UInt64 {
        var total: UInt64 = 0
        for (otherKey, reservation) in activeReservationsByKey where otherKey != key {
            let written = min(activeWrittenBytesByKey[otherKey] ?? 0, reservation.downloadBytes)
            let remaining = reservation.totalReservedBytes > written
                ? (reservation.totalReservedBytes - written)
                : 0
            let (sum, overflow) = total.addingReportingOverflow(remaining)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    private func effectiveAvailableBytes(excluding key: String?, refresh: Bool) -> UInt64? {
        let raw: UInt64?
        if refresh {
            let fresh = availableStorageProvider()
            availableStorageBytes = fresh
            raw = fresh
        } else {
            raw = availableStorageBytes
        }
        guard let raw else { return nil }
        let reserved = reservedBytesForOtherActiveTransfers(excluding: key)
        return raw > reserved ? (raw - reserved) : 0
    }

    /// Side-effect-free preflight evaluation using the cached `availableStorageBytes` snapshot so
    /// SwiftUI view rendering never performs repeated disk syscalls or mutates observable state.
    public func cachedPreflightStorage(
        for clip: CameraMediaClip,
        quality: OffloadQuality? = nil,
        matchSnapshot: ClipMatchSnapshot? = nil
    ) -> StoragePreflightResult {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        let effectiveAvail = effectiveAvailableBytes(excluding: key, refresh: false)
        let hasMatchedTake = (matchSnapshot ?? clipMatchSnapshot(for: clip)).matchedTake != nil
        let willRemux = embedTakeMetadata && clip.isVideo && hasMatchedTake
        return DeviceStoragePreflight.evaluate(
            availableBytes: effectiveAvail,
            requiredBytes: clip.estimatedBytes(for: resolvedQuality),
            quality: resolvedQuality,
            willRemuxMetadata: willRemux
        )
    }

    /// Evaluates free-space safety before downloading a single clip (refreshing disk capacity and
    /// accounting for bytes reserved by other concurrent downloads).
    public func preflightStorage(for clip: CameraMediaClip, quality: OffloadQuality? = nil) -> StoragePreflightResult {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        let effectiveAvail = effectiveAvailableBytes(excluding: key, refresh: true)
        let willRemux = embedTakeMetadata && clip.isVideo && matchingTake(for: clip) != nil
        return DeviceStoragePreflight.evaluate(
            availableBytes: effectiveAvail,
            requiredBytes: clip.estimatedBytes(for: resolvedQuality),
            quality: resolvedQuality,
            willRemuxMetadata: willRemux
        )
    }

    /// Evaluates aggregate free-space safety for a batch of selected clips.
    public func preflightStorage(for clips: [CameraMediaClip], quality: OffloadQuality? = nil) -> StoragePreflightResult {
        let resolvedQuality = quality ?? selectedQuality
        let effectiveAvail = effectiveAvailableBytes(excluding: nil, refresh: true)
        var totalRequired: UInt64 = 0
        var hasKnownSize = false
        for clip in clips {
            if let est = clip.estimatedBytes(for: resolvedQuality) {
                hasKnownSize = true
                let (sum, overflow) = totalRequired.addingReportingOverflow(est)
                totalRequired = overflow ? UInt64.max : sum
            }
        }
        return DeviceStoragePreflight.evaluate(
            availableBytes: effectiveAvail,
            requiredBytes: hasKnownSize ? totalRequired : nil,
            quality: resolvedQuality,
            willRemuxMetadata: false
        )
    }

    /// Browses recorded clips on `cameraID` when all connected cameras are confirmed stopped.
    @discardableResult
    public func browseClips(for cameraID: UUID) async -> [CameraMediaClip] {
        lastError = nil
        lastNotice = nil
        refreshAvailableStorage()

        if let block = recordingBlockReason() {
            lastError = block.message
            logStore?.append("offload", "browse blocked: \(block.message)")
            return clipsByCameraID[cameraID] ?? []
        }

        // Allocate the browse operation token BEFORE any `await` suspension and immediately
        // install our draining wrapper into `browsingTask` so concurrent overlapping calls always
        // serialize cleanly and can never overwrite a newer browse's handler or catalog.
        let opID = UUID()
        let priorBrowse = browsingTask
        browsingOperationID = opID
        browsingTaskOwnerID = opID
        browsingCameraID = cameraID
        priorBrowse?.cancel()

        let initialBrowseGeneration = sessionsProvider()
            .first(where: { $0.cameraID == cameraID })?
            .connectionGeneration

        let task = Task<[CameraMediaClip], Error> { @MainActor [weak self, transport] in
            defer {
                if let self, self.browsingTaskOwnerID == opID {
                    self.browsingTask = nil
                    self.browsingTaskOwnerID = nil
                }
            }
            if let priorBrowse {
                _ = try? await priorBrowse.value
            }
            try Task.checkCancellation()
            guard let self, self.browsingOperationID == opID else {
                throw CancellationError()
            }
            if let block = self.recordingBlockReason() {
                throw block.error
            }
            guard let session = self.sessionsProvider().first(where: { $0.cameraID == cameraID }) else {
                throw MediaOffloadError.cameraDisconnected(nickname: "Camera")
            }
            guard session.linkStatus.isConnected else {
                throw MediaOffloadError.cameraDisconnected(nickname: session.camera.nickname)
            }
            return try await transport.listClips(for: session)
        }
        browsingTask = task

        defer {
            if browsingOperationID == opID {
                browsingCameraID = nil
                browsingOperationID = nil
            }
            if browsingTaskOwnerID == opID {
                if browsingCameraID == cameraID {
                    browsingCameraID = nil
                }
                browsingTask = nil
                browsingTaskOwnerID = nil
            }
        }

        do {
            let clips = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard browsingOperationID == opID, !Task.isCancelled else {
                return clipsByCameraID[cameraID] ?? []
            }
            // Re-verify recording did not begin while listing.
            if let block = recordingBlockReason() {
                lastError = block.message
                return clipsByCameraID[cameraID] ?? []
            }
            let sorted = clips.sorted { lhs, rhs in
                switch (lhs.createdAt, rhs.createdAt) {
                case let (l?, r?) where l != r: return l > r
                default: return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedDescending
                }
            }
            clipsByCameraID[cameraID] = sorted
            if let currentSession = sessionsProvider().first(where: { $0.cameraID == cameraID }),
               currentSession.linkStatus.isConnected,
               initialBrowseGeneration == nil || currentSession.connectionGeneration == initialBrowseGeneration
            {
                let gen = currentSession.connectionGeneration
                browseGenerationByCameraID[cameraID] = gen
                manifestClipIDsByCameraID[cameraID] = (generation: gen, clipIDs: Set(sorted.map(\.id)))
            } else {
                manifestClipIDsByCameraID.removeValue(forKey: cameraID)
            }
            let nickname = sessionsProvider().first(where: { $0.cameraID == cameraID })?.camera.nickname ?? "Camera"
            logStore?.append("offload", "listed \(sorted.count) clip(s) from \(nickname)", severity: .info)
            return sorted
        } catch is CancellationError {
            return clipsByCameraID[cameraID] ?? []
        } catch {
            if browsingOperationID == opID && !Task.isCancelled {
                lastError = error.localizedDescription
                let nickname = sessionsProvider().first(where: { $0.cameraID == cameraID })?.camera.nickname ?? "Camera"
                logStore?.append("offload", "browse failed on \(nickname): \(error.localizedDescription)")
            }
            return clipsByCameraID[cameraID] ?? []
        }
    }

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

    // MARK: - Durable Offload Staging & Index Persistence

    private var indexFileURL: URL {
        stagingDirectory.appendingPathComponent("ready-index.json")
    }

    private var readyClipsDirectoryURL: URL {
        stagingDirectory.appendingPathComponent("Ready", isDirectory: true)
    }

    private func handleBackgroundExpiration(forKey key: String, operationID: UUID) {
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

    private func promoteCompletedClipToStaging(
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

    private func removeStagedFile(at url: URL) {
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

    private func resolvedStagedURL(for relativePath: String) -> URL? {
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

    private func rollbackCommittedEntry(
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

    private func loadAndReconcilePersistedIndex() {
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

    private func persistReadyIndex() throws {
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

    private func isSessionCurrent(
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

    private func publishThrottledProgress(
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

    private func flushPendingProgressIfActive(forKey key: String) {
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

    private func clearProgressThrottle(forKey key: String, removeModel: Bool) {
        if let state = progressThrottleByKey.removeValue(forKey: key) {
            state.trailingFlushTask?.cancel()
        }
        if removeModel {
            progressStateByKey.removeValue(forKey: key)
        }
    }

    private func applyCancellationState(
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

private final class ActiveBrowseRetentionStore: @unchecked Sendable {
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

/// Thread-safe `URLSessionDownloadDelegate` streaming responses directly to disk files and
/// preserving `resumeData` on cancellation without ever holding video payloads in RAM.
private final class StreamingDownloadRouter: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
