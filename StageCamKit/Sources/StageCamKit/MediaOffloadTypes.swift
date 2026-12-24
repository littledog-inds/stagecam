import Foundation
import Observation
import OpenCineDJI
import OpenCineMedia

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

