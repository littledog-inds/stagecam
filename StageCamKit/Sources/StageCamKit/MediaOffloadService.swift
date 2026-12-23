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

/// Thrown when an in-flight download is cancelled/paused, optionally carrying URLSession resumeData.
public struct MediaTransferCancelledError: Error, Sendable {
    public let resumeData: Data?
    public let bytesWritten: UInt64

    public init(resumeData: Data? = nil, bytesWritten: UInt64 = 0) {
        self.resumeData = resumeData
        self.bytesWritten = bytesWritten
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

/// Matches an offloaded camera clip to its corresponding `ShowTakeSidecar` ONLY when both the
/// exact camera UUID AND capture timestamp window match. Never falls back to nickname or timestamp
/// alone so two bodies with the same model-name nickname or independent recordings can never
/// cross-contaminate take metadata or opt-in GPS coordinates.
public enum TakeSidecarMatcher {
    public static func match(
        clip: CameraMediaClip,
        in takes: [ShowTakeSidecar],
        toleranceSeconds: TimeInterval = 120
    ) -> (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        guard let clipDate = clip.createdAt, !takes.isEmpty else { return nil }
        let safeTolerance = max(0, toleranceSeconds)

        var bestCameraMatched: (distance: TimeInterval, take: ShowTakeSidecar, camera: TakeCameraRecord)?

        for take in takes {
            let start = take.startedAtUTC
            let end = take.stoppedAtUTC ?? start.addingTimeInterval(max(clip.durationSeconds ?? 0, 60))
            let windowStart = start.addingTimeInterval(-safeTolerance)
            let windowEnd = end.addingTimeInterval(safeTolerance)
            guard clipDate >= windowStart && clipDate <= windowEnd else { continue }

            let distance = abs(clipDate.timeIntervalSince(start))
            if let camRecord = take.cameras.first(where: { $0.cameraID == clip.cameraID }) {
                if bestCameraMatched == nil || distance < bestCameraMatched!.distance {
                    bestCameraMatched = (distance, take, camRecord)
                }
            }
        }

        if let hit = bestCameraMatched {
            return (hit.take, hit.camera)
        }
        return nil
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

/// Coordinator enforcing recording-safety guardrails, preflight free-space checks, streaming
/// downloads with pause/cancel/resume, and optional lossless take-metadata tagging.
@MainActor
@Observable
public final class MediaOffloadCoordinator {
    public var selectedQuality: OffloadQuality = .proxyLRF
    public var embedTakeMetadata: Bool = true
    public private(set) var clipsByCameraID: [UUID: [CameraMediaClip]] = [:]
    public private(set) var browsingCameraID: UUID?
    public private(set) var transfers: [String: MediaOffloadTransferRecord] = [:]
    public private(set) var availableStorageBytes: UInt64?
    public private(set) var lastNotice: String?
    public private(set) var lastError: String?

    @ObservationIgnored private let transport: any MediaOffloadTransport
    @ObservationIgnored private let sessionsProvider: @MainActor () -> [DJIStationSession]
    @ObservationIgnored private let takesProvider: @MainActor () -> [ShowTakeSidecar]
    @ObservationIgnored private let availableStorageProvider: @Sendable () -> UInt64?
    @ObservationIgnored private let metadataInjector: MediaMetadataInjector
    @ObservationIgnored private let logStore: SessionLogStore?

    @ObservationIgnored private var browsingTask: Task<[CameraMediaClip], Error>?
    @ObservationIgnored private var browsingOperationID: UUID?
    @ObservationIgnored private var activeDownloadTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private var cancelReasons: [String: CancelDisposition] = [:]
    @ObservationIgnored private var resumeStateByKey: [String: SavedResumeState] = [:]
    @ObservationIgnored private var activeWrittenBytesByKey: [String: UInt64] = [:]
    @ObservationIgnored private var activeReservationsByKey: [String: ActiveStorageReservation] = [:]
    @ObservationIgnored private var ownedTempFiles: Set<URL> = []

    private struct SavedResumeState {
        let data: Data
        let host: String
        let connectionGeneration: UInt64
        let bytesWritten: UInt64
    }

    private struct ActiveStorageReservation {
        let downloadBytes: UInt64
        let totalReservedBytes: UInt64
        let willRemux: Bool
    }

    private enum CancelDisposition {
        case userCancel
        case userPause
        case recordingStarted
        case insufficientStorage(requiredBytes: UInt64, availableBytes: UInt64)
    }

    public init(
        transport: any MediaOffloadTransport = DJIMediaOffloadTransport(),
        sessionsProvider: @escaping @MainActor () -> [DJIStationSession],
        takesProvider: @escaping @MainActor () -> [ShowTakeSidecar] = { [] },
        availableStorageProvider: (@Sendable () -> UInt64?)? = nil,
        metadataInjector: MediaMetadataInjector? = nil,
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.transport = transport
        self.sessionsProvider = sessionsProvider
        self.takesProvider = takesProvider
        self.availableStorageProvider = availableStorageProvider ?? DeviceStoragePreflight.systemAvailableCapacityBytes
        self.metadataInjector = metadataInjector ?? defaultLosslessMediaMetadataInject
        self.logStore = logStore
        self.availableStorageBytes = self.availableStorageProvider()
    }

    /// Evaluates hard recording safety across ALL cameras.
    /// Blocks browsing and downloads whenever ANY camera is confirmed recording OR any connected
    /// camera has `.unknown` recording state. Offline/disconnected cameras do not block idle cameras.
    public func recordingBlockReason() -> MediaOffloadBlockReason? {
        let sessions = sessionsProvider()
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        for session in sessions {
            if session.telemetry.recording.isConfirmedRecording {
                recordingNames.append(session.camera.nickname)
            } else if session.linkStatus.isConnected && session.telemetry.recording == .unknown {
                unknownNames.append(session.camera.nickname)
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

    public var hasActiveTransfers: Bool {
        browsingTask != nil || !activeDownloadTasks.isEmpty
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

    public func matchingTake(for clip: CameraMediaClip) -> (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        TakeSidecarMatcher.match(clip: clip, in: takesProvider())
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
    public func cachedPreflightStorage(for clip: CameraMediaClip, quality: OffloadQuality? = nil) -> StoragePreflightResult {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        let effectiveAvail = effectiveAvailableBytes(excluding: key, refresh: false)
        let willRemux = embedTakeMetadata && clip.isVideo && matchingTake(for: clip) != nil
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

        // Cancel and drain any prior browse before starting a new one so playback mode cleanup
        // never overlaps or clears a newer browse's task state.
        if let priorBrowse = browsingTask {
            priorBrowse.cancel()
            _ = try? await priorBrowse.value
        }

        if let block = recordingBlockReason() {
            lastError = block.message
            logStore?.append("offload", "browse blocked: \(block.message)")
            return clipsByCameraID[cameraID] ?? []
        }

        guard let session = sessionsProvider().first(where: { $0.cameraID == cameraID }) else {
            lastError = MediaOffloadError.cameraDisconnected(nickname: "Camera").localizedDescription
            return []
        }
        guard session.linkStatus.isConnected else {
            lastError = MediaOffloadError.cameraDisconnected(nickname: session.camera.nickname).localizedDescription
            return []
        }

        let opID = UUID()
        browsingOperationID = opID
        browsingCameraID = cameraID
        let task = Task { @MainActor [transport] in
            try await transport.listClips(for: session)
        }
        browsingTask = task

        defer {
            if browsingOperationID == opID {
                browsingCameraID = nil
                browsingTask = nil
                browsingOperationID = nil
            }
        }

        do {
            let clips = try await task.value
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
            logStore?.append("offload", "listed \(sorted.count) clip(s) from \(session.camera.nickname)", severity: .info)
            return sorted
        } catch is CancellationError {
            return clipsByCameraID[cameraID] ?? []
        } catch {
            lastError = error.localizedDescription
            logStore?.append("offload", "browse failed on \(session.camera.nickname): \(error.localizedDescription)")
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
        let plannedMetadataMatch: (take: ShowTakeSidecar, camera: TakeCameraRecord?)? =
            (embedTakeMetadata && clip.isVideo) ? matchingTake(for: clip) : nil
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
        // change or reconnect never resumes against a different camera body.
        let savedResume = resumeStateByKey.removeValue(forKey: key)
        let priorResume: Data?
        let startingBytes: UInt64
        if let savedResume,
           savedResume.host == host,
           savedResume.connectionGeneration == currentGen
        {
            priorResume = savedResume.data
            startingBytes = savedResume.bytesWritten
        } else {
            priorResume = nil
            startingBytes = 0
        }
        activeWrittenBytesByKey[key] = startingBytes
        cancelReasons.removeValue(forKey: key)

        transfers[key] = MediaOffloadTransferRecord(
            id: key,
            clip: clip,
            quality: resolvedQuality,
            status: .downloading(
                progress: MediaTransferProgress(
                    bytesWritten: startingBytes,
                    totalBytesExpected: clip.estimatedBytes(for: resolvedQuality)
                )
            )
        )

        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                self.activeDownloadTasks.removeValue(forKey: key)
                self.activeReservationsByKey.removeValue(forKey: key)
                self.activeWrittenBytesByKey.removeValue(forKey: key)
                self.cancelReasons.removeValue(forKey: key)
                self.refreshAvailableStorage()
            }

            do {
                let outcome = try await self.transport.downloadClip(
                    clip,
                    host: host,
                    quality: resolvedQuality,
                    singleSDStorage: singleSD,
                    resumeData: priorResume,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, let activeTask = self.activeDownloadTasks[key] else { return }
                            self.activeWrittenBytesByKey[key] = progress.bytesWritten
                            // Dynamically grow reservation if actual HTTP Content-Length or written
                            // bytes exceed the initial estimate, and abort before consuming headroom.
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
                                        activeTask.cancel()
                                        return
                                    }
                                }
                            }
                            self.transfers[key] = MediaOffloadTransferRecord(
                                id: key,
                                clip: clip,
                                quality: resolvedQuality,
                                status: .downloading(progress: progress)
                            )
                        }
                    }
                )

                // Reject empty or truncated downloads before marking complete.
                guard outcome.bytesWritten > 0 else {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    throw MediaOffloadError.transferFailed("Downloaded file is empty (0 bytes).")
                }
                if let exactExpected = clip.exactManifestBytes(for: resolvedQuality),
                   outcome.bytesWritten < exactExpected
                {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    throw MediaOffloadError.transferFailed(
                        "Downloaded file is incomplete (\(CameraMediaClip.formatByteCount(outcome.bytesWritten)) of \(CameraMediaClip.formatByteCount(exactExpected)))."
                    )
                }

                // Re-check hard recording safety before optional remuxing or completing.
                if let block = self.recordingBlockReason() {
                    try? FileManager.default.removeItem(at: outcome.localFileURL)
                    self.transfers[key] = MediaOffloadTransferRecord(
                        id: key,
                        clip: clip,
                        quality: resolvedQuality,
                        status: .paused(resumeBytes: 0, reason: block.message)
                    )
                    self.lastError = block.message
                    return nil
                }

                var finalURL = outcome.localFileURL
                var metadataTagged = false

                if let match = plannedMetadataMatch {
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
                        self.transfers[key] = MediaOffloadTransferRecord(
                            id: key,
                            clip: clip,
                            quality: resolvedQuality,
                            status: .taggingMetadata
                        )
                        let taggedName = clip.exportFileName(for: resolvedQuality, taggedAsQuickTime: true)
                        let taggedURL = finalURL
                            .deletingLastPathComponent()
                            .appendingPathComponent("tagged-\(UUID().uuidString)-\(taggedName)")
                        do {
                            try await self.metadataInjector(finalURL, taggedURL, match.take, match.camera)
                            if FileManager.default.fileExists(atPath: taggedURL.path) {
                                try? FileManager.default.removeItem(at: finalURL)
                                finalURL = taggedURL
                                metadataTagged = true
                            }
                        } catch is CancellationError {
                            try? FileManager.default.removeItem(at: taggedURL)
                            try? FileManager.default.removeItem(at: finalURL)
                            self.applyCancellationState(
                                key: key, clip: clip, quality: resolvedQuality,
                                host: host, connectionGeneration: currentGen,
                                resumeData: nil, bytesWritten: 0
                            )
                            return nil
                        } catch {
                            // Never lose a downloaded clip if passthrough remuxing rejects a codec/container.
                            try? FileManager.default.removeItem(at: taggedURL)
                            self.lastNotice = "Downloaded \(clip.fileName), but lossless metadata tagging was skipped: \(error.localizedDescription)"
                            self.logStore?.append("offload", "metadata injection skipped for \(clip.fileName): \(error.localizedDescription)")
                        }
                    }
                }

                // Replace any previously completed temp file for this key cleanly.
                if let priorURL = self.transfers[key]?.status.completedFileURL, priorURL != finalURL {
                    try? FileManager.default.removeItem(at: priorURL)
                    self.ownedTempFiles.remove(priorURL)
                }
                self.ownedTempFiles.insert(finalURL)
                self.transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: resolvedQuality,
                    status: .completed(localFileURL: finalURL, metadataTagged: metadataTagged)
                )
                self.logStore?.append(
                    "offload",
                    "completed \(clip.fileName) quality=\(resolvedQuality.rawValue) bytes=\(outcome.bytesWritten) tagged=\(metadataTagged)"
                )
                return finalURL
            } catch let cancelled as MediaTransferCancelledError {
                self.applyCancellationState(
                    key: key,
                    clip: clip,
                    quality: resolvedQuality,
                    host: host,
                    connectionGeneration: currentGen,
                    resumeData: cancelled.resumeData,
                    bytesWritten: max(cancelled.bytesWritten, self.activeWrittenBytesByKey[key] ?? 0)
                )
                return nil
            } catch is CancellationError {
                self.applyCancellationState(
                    key: key,
                    clip: clip,
                    quality: resolvedQuality,
                    host: host,
                    connectionGeneration: currentGen,
                    resumeData: nil,
                    bytesWritten: 0
                )
                return nil
            } catch {
                self.lastError = error.localizedDescription
                self.transfers[key] = MediaOffloadTransferRecord(
                    id: key,
                    clip: clip,
                    quality: resolvedQuality,
                    status: .failed(error.localizedDescription)
                )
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

    /// Cancels an active or paused transfer, discarding any resume data and removing its temp file.
    public func cancelTransfer(for clip: CameraMediaClip, quality: OffloadQuality? = nil) {
        let resolvedQuality = quality ?? selectedQuality
        let key = transferKey(for: clip, quality: resolvedQuality)
        resumeStateByKey.removeValue(forKey: key)
        activeWrittenBytesByKey.removeValue(forKey: key)
        if let task = activeDownloadTasks[key] {
            cancelReasons[key] = .userCancel
            task.cancel()
        } else {
            if let existingURL = transfers[key]?.status.completedFileURL {
                try? FileManager.default.removeItem(at: existingURL)
                ownedTempFiles.remove(existingURL)
            }
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: resolvedQuality, status: .idle
            )
            refreshAvailableStorage()
        }
    }

    /// Hard safety guardrail: immediately cancels any active clip browse and all in-flight HTTP
    /// downloads the moment recording starts (or telemetry enters `.unknown`), preserving Wi-Fi
    /// bandwidth for control and live preview.
    public func cancelActiveTransfersForRecording() {
        let hadWork = (browsingTask != nil) || !activeDownloadTasks.isEmpty
        browsingTask?.cancel()
        browsingCameraID = nil

        for (key, task) in activeDownloadTasks {
            cancelReasons[key] = .recordingStarted
            task.cancel()
            if var record = transfers[key] {
                record.status = .paused(
                    resumeBytes: 0,
                    reason: "Paused automatically — recording started."
                )
                transfers[key] = record
            }
        }

        if hadWork {
            lastNotice = "Clip offload paused automatically because recording started."
            logStore?.append("offload", "cancelled active offload transfers because recording started")
        }
    }

    /// Cancels all active offload work and awaits any in-progress media browse cleanup (such as
    /// sending `0x02/0x0C` exit-playback) BEFORE returning so a recording Start command is never
    /// transmitted while a camera is still in playback mode.
    public func cancelAndDrainForRecording() async {
        let browseToDrain = browsingTask
        cancelActiveTransfersForRecording()
        if let browseToDrain {
            _ = try? await browseToDrain.value
        }
    }

    /// Deletes all completed temporary staging files owned by StageCam and frees local iPad storage.
    public func clearDownloadedCache() {
        for url in ownedTempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        ownedTempFiles.removeAll()
        resumeStateByKey.removeAll()
        activeWrittenBytesByKey.removeAll()
        for (key, record) in transfers where !record.status.isInFlight {
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: record.clip, quality: record.quality, status: .idle
            )
        }
        refreshAvailableStorage()
    }

    private func applyCancellationState(
        key: String,
        clip: CameraMediaClip,
        quality: OffloadQuality,
        host: String,
        connectionGeneration: UInt64,
        resumeData: Data?,
        bytesWritten: UInt64
    ) {
        let disposition = cancelReasons[key] ?? .userCancel
        switch disposition {
        case .userCancel:
            resumeStateByKey.removeValue(forKey: key)
            transfers[key] = MediaOffloadTransferRecord(
                id: key, clip: clip, quality: quality, status: .idle
            )
        case .userPause:
            if let resumeData, !resumeData.isEmpty {
                resumeStateByKey[key] = SavedResumeState(
                    data: resumeData,
                    host: host,
                    connectionGeneration: connectionGeneration,
                    bytesWritten: bytesWritten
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
        case .recordingStarted:
            if let resumeData, !resumeData.isEmpty {
                resumeStateByKey[key] = SavedResumeState(
                    data: resumeData,
                    host: host,
                    connectionGeneration: connectionGeneration,
                    bytesWritten: bytesWritten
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

// MARK: - Real DJI / OpenCine Media Offload Transport

/// Real streaming wireless offload transport wrapping OpenCine's `DjiAppleMediaService` (iOS),
/// `MediaManifest` (`0x00/0x26` -> `0x00/0x27`), and `MediaHTTP.Route(host:, addressing: .storageQuery)`
/// over `URLSessionDownloadTask` (streams directly to disk — never holds 4K clips in RAM).
public final class DJIMediaOffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    private let downloadRouter: StreamingDownloadRouter
    private let urlSession: URLSession
    private let maxBrowsePages: Int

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
        let candidates = try Self.candidateDownloadURLs(
            for: clip,
            host: host,
            quality: quality,
            singleSDStorage: singleSDStorage
        )
        let localFileName = clip.exportFileName(for: quality, taggedAsQuickTime: false)
        let exactExpected = clip.exactManifestBytes(for: quality)

        if let resumeData, !resumeData.isEmpty {
            do {
                let primarySlot = candidates[0].storage
                return try await performStreamingDownload(
                    url: nil,
                    resumeData: resumeData,
                    storageSlot: primarySlot,
                    fileName: localFileName,
                    progressExpectedBytes: clip.estimatedBytes(for: quality),
                    exactExpectedBytes: exactExpected,
                    onProgress: onProgress
                )
            } catch let cancelled as MediaTransferCancelledError {
                throw cancelled
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall through to fresh candidate download if stale resumeData is rejected.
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
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let destinationURL = stagingDir.appendingPathComponent(fileName)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = downloadRouter.registerAndCheckStart(
                    task: task,
                    destinationURL: destinationURL,
                    storageSlot: storageSlot,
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
        let sessionID = DJICameraSessionID(session.cameraID)
        let epoch = DJIControlEpoch(session.connectionGeneration)
        let identity = DjiAppleMediaIdentity(
            session: sessionID,
            epoch: epoch,
            cameraID: session.cameraID.uuidString
        )
        let port = SessionDjiAppleMediaPort(session: session, identity: identity)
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

        session.setMediaFrameHandler { [weak service] frame, admission in
            guard let service, let admission else { return }
            _ = service.ingest(frame, admission: admission)
        }
        defer {
            session.setMediaFrameHandler(nil)
            service.retire()
        }

        let browse: any CameraMediaBrowse
        do {
            browse = try await service.openBrowse()
        } catch {
            throw MediaOffloadError.browseUnavailable(error.localizedDescription)
        }

        // Run `browse.close()` in a non-cancelled MainActor task so playback exit (`0x02/0x0C`)
        // completes cleanly even when the browse task was cancelled for an upcoming Start Record;
        // `claimMediaReturn`'s `isCurrent` still aborts immediately if recording is already active.
        @MainActor func closeBrowseCleanly() async {
            let cleanup = Task { @MainActor in
                await browse.close()
            }
            await cleanup.value
        }

        var clips: [CameraMediaClip] = []
        var seenIDs = Set<String>()
        let singleSD = session.isSingleSDStorage

        do {
            let cursor = try await browse.catalog()
            defer { cursor.close() }

            var pagesRead = 0
            while pagesRead < maxBrowsePages {
                try Task.checkCancellation()
                guard let delta = try await cursor.next() else { break }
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
        var assembler = MediaChunkAssembler()
        let previousChunkHandler = session.onMediaChunkFrame
        session.onMediaChunkFrame = { frame in
            _ = assembler.ingest(frame)
        }
        defer {
            session.onMediaChunkFrame = previousChunkHandler
            if session.telemetry.recording.isConfirmedStopped {
                _ = session.sendMediaQueryFrame(Commands.exitPlayback(seq: 0))
            }
        }

        _ = try? await session.requestMediaPlaybackFrame(Commands.enterPlayback(seq: 0), timeout: .milliseconds(900))
        guard session.sendMediaQueryFrame(Commands.mediaList(counter: MediaListCommand.sdCounter, cursor: MediaListCommand.newestSD)) != nil else {
            throw MediaOffloadError.browseUnavailable("Datalink unavailable or camera not stopped.")
        }
        try await hostSleep(for: .milliseconds(300))
        _ = session.sendMediaQueryFrame(Commands.mediaListTrigger())
        try await hostSleep(for: .milliseconds(200))
        _ = session.sendMediaQueryFrame(Commands.mediaList(counter: MediaListCommand.internalCounter, cursor: MediaListCommand.newestInternal))
        try await hostSleep(for: .milliseconds(300))

        guard assembler.hasResponse else {
            throw MediaOffloadError.browseUnavailable("No media manifest chunks received.")
        }
        let files = MediaManifest.decodeStores(assembler: assembler)
        let singleSD = session.isSingleSDStorage
        return files.map {
            CameraMediaClip(
                mediaFile: $0,
                cameraID: session.cameraID,
                cameraNickname: session.camera.nickname,
                singleSDStorage: singleSD
            )
        }
    }
    #endif
}

#if os(iOS)
/// Bridges StageCam's `DJIStationSession` into OpenCine's `DjiAppleMediaPort` while enforcing
/// recording safety on every frame and cleanly exiting playback when browse closes.
@MainActor
private final class SessionDjiAppleMediaPort: DjiAppleMediaPort {
    private weak var session: DJIStationSession?
    private let identity: DjiAppleMediaIdentity

    init(session: DJIStationSession, identity: DjiAppleMediaIdentity) {
        self.session = session
        self.identity = identity
    }

    var mediaFacts: DjiAppleMediaFacts? {
        guard let session,
              session.linkStatus.isConnected,
              session.connectionGeneration == identity.epoch.value
        else { return nil }
        let canQuery = session.telemetry.recording.isConfirmedStopped
            && !session.isCommandInFlight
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

    func mediaBrowseChanged(_ active: Bool, binding: MediaBrowseBinding, source: DjiAppleMediaIdentity) {}
    func setMediaWireHeld(_ held: Bool, source: DjiAppleMediaIdentity) {}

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
        return try await session.requestMediaPlaybackFrame(Commands.enterPlayback(seq: 0), timeout: timeout)
    }

    func claimMediaReturn(
        binding: MediaBrowseBinding,
        source: DjiAppleMediaIdentity,
        operation: @escaping @MainActor (DjiAppleMediaReturnAuthority) async -> Void
    ) async {
        guard source == identity, let session else { return }
        let expectedEpoch = identity.epoch.value
        let baselineEnqueuedFrames = session.liveVideo.enqueuedFrames
        let authority = DjiAppleMediaReturnAuthority(
            isCurrent: { [weak session] in
                guard let session else { return false }
                // Hard safety rule: NEVER send exitPlayback or liveView if recording started!
                return session.linkStatus.isConnected
                    && session.connectionGeneration == expectedEpoch
                    && session.telemetry.recording.isConfirmedStopped
            },
            inPlayback: { [weak session] in
                session?.isInPlaybackMode ?? false
            },
            pictureFresh: { [weak session] in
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
            },
            exitPlayback: { [weak session] in
                guard let session, session.telemetry.recording.isConfirmedStopped else { return false }
                do {
                    let reply = try await session.requestMediaPlaybackFrame(
                        Commands.exitPlayback(seq: 0),
                        timeout: .milliseconds(900)
                    )
                    return CameraReply.parse(reply.payload).isSuccess || !session.isInPlaybackMode
                } catch {
                    return !session.isInPlaybackMode
                }
            },
            enableLiveView: { [weak session] in
                session?.restoreLiveViewAfterMediaBrowse() ?? false
            },
            completed: { [weak session] result in
                guard let session else { return }
                if result == .exhausted {
                    session.setPlaybackExitUncertain(true)
                } else if result == .restored {
                    session.setPlaybackExitUncertain(false)
                }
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
            continuation.resume(throwing: MediaTransferCancelledError(resumeData: nil, bytesWritten: 0))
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
            let resolved: (CheckedContinuation<MediaDownloadOutcome, Error>?, UInt64, URL?) = self.lock.withLock {
                guard let entry = self.entries.removeValue(forKey: taskID) else {
                    return (nil, 0, nil)
                }
                return (entry.continuation, entry.bytesWritten, entry.destinationURL.deletingLastPathComponent())
            }
            if let dir = resolved.2 {
                try? FileManager.default.removeItem(at: dir)
            }
            resolved.0?.resume(
                throwing: MediaTransferCancelledError(resumeData: resumeData, bytesWritten: resolved.1)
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

        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode)
        {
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
            guard fileSize > 0 else {
                try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
                continuation.resume(
                    throwing: MediaOffloadError.transferFailed("Downloaded file is empty (0 bytes).")
                )
                return
            }
            if let httpResponse = downloadTask.response as? HTTPURLResponse,
               httpResponse.expectedContentLength > 0,
               fileSize < UInt64(httpResponse.expectedContentLength)
            {
                try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
                continuation.resume(
                    throwing: MediaOffloadError.transferFailed(
                        "Truncated download (\(CameraMediaClip.formatByteCount(fileSize)) of \(CameraMediaClip.formatByteCount(UInt64(httpResponse.expectedContentLength))))."
                    )
                )
                return
            }
            if let exactExpected = entry.exactExpectedBytes, fileSize < exactExpected {
                try? FileManager.default.removeItem(at: entry.destinationURL.deletingLastPathComponent())
                continuation.resume(
                    throwing: MediaOffloadError.transferFailed(
                        "Incomplete download (\(CameraMediaClip.formatByteCount(fileSize)) of \(CameraMediaClip.formatByteCount(exactExpected)))."
                    )
                )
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

        if let urlError = error as? URLError, urlError.code == .cancelled {
            let resumeData = urlError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            continuation.resume(
                throwing: MediaTransferCancelledError(resumeData: resumeData, bytesWritten: entry.bytesWritten)
            )
            return
        }
        continuation.resume(throwing: MediaOffloadError.transferFailed(error.localizedDescription))
    }
}
