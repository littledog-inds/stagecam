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
@Observable
public final class MediaOffloadCoordinator {
    public var selectedQuality: OffloadQuality = .proxyLRF
    public var embedTakeMetadata: Bool = true {
        didSet {
            guard !isSyncingFromPreferences, oldValue != embedTakeMetadata else { return }
            onOffloadModeChanged?(embedTakeMetadata ? .taggedQuickTime : .original)
        }
    }
    public internal(set) var clipsByCameraID: [UUID: [CameraMediaClip]] = [:]
    public internal(set) var browseGenerationByCameraID: [UUID: UInt64] = [:]
    public internal(set) var browsingCameraID: UUID?
    public internal(set) var hasActiveTransfers: Bool = false
    public internal(set) var transfers: [String: MediaOffloadTransferRecord] = [:]
    public internal(set) var completedMetadataByKey: [String: CompletedClipMetadata] = [:]
    public internal(set) var confirmedTakeIDByClipID: [String: UUID] = [:]
    public internal(set) var availableStorageBytes: UInt64?
    public internal(set) var lastTransferPausedByBackgroundExpiration: Bool = false
    public internal(set) var lastNotice: String?
    public internal(set) var lastError: String?

    /// Default minimum interval between published byte-progress UI updates (`0.25 s` -> `<= 4 Hz`).
    public static let defaultProgressPublishIntervalSeconds: TimeInterval = 0.25

    @ObservationIgnored public let stagingDirectory: URL
    @ObservationIgnored internal let transport: any MediaOffloadTransport
    @ObservationIgnored internal let sessionsProvider: @MainActor () -> [DJIStationSession]
    @ObservationIgnored internal let recordingSafetySnapshotsProvider: (@MainActor () -> [DirectSoftAPCameraSnapshot])?
    @ObservationIgnored internal let takesProvider: @MainActor () -> [ShowTakeSidecar]
    @ObservationIgnored internal let takesRevisionProvider: (@MainActor () -> UInt64)?
    @ObservationIgnored internal let locationTaggingEnabledProvider: (@MainActor () -> Bool)?
    @ObservationIgnored internal let metadataPreferencesProvider: (@MainActor () -> VideoMetadataPreferences)?
    @ObservationIgnored internal let onOffloadModeChanged: (@MainActor (VideoOffloadMode) -> Void)?
    @ObservationIgnored internal let availableStorageProvider: @Sendable () -> UInt64?
    @ObservationIgnored internal let customLegacyMetadataInjector: MediaMetadataInjector?
    @ObservationIgnored internal let contextualMetadataInjector: ContextualMediaMetadataInjector
    @ObservationIgnored internal let backgroundTaskDriver: any BackgroundTaskDriver
    @ObservationIgnored internal let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    @ObservationIgnored internal let progressClock: @Sendable () -> TimeInterval
    @ObservationIgnored internal let progressPublishIntervalSeconds: TimeInterval
    @ObservationIgnored internal let logStore: SessionLogStore?
    @ObservationIgnored internal var isSyncingFromPreferences: Bool = false

    @ObservationIgnored internal var manifestClipIDsByCameraID: [UUID: (generation: UInt64, clipIDs: Set<String>)] = [:]
    @ObservationIgnored internal var cachedTakesRevision: UInt64?
    @ObservationIgnored internal var cachedTakesForRevision: [ShowTakeSidecar]?
    @ObservationIgnored internal var clipMatchCacheByClipID: [String: CachedClipMatch] = [:]
    @ObservationIgnored internal private(set) var clipMatchResolveCount: Int = 0
    @ObservationIgnored internal var progressStateByKey: [String: MediaOffloadTransferProgress] = [:]
    @ObservationIgnored internal var progressThrottleByKey: [String: ProgressThrottleState] = [:]
    @ObservationIgnored internal var browsingTask: Task<[CameraMediaClip], Error>? {
        didSet { syncActiveTransferState() }
    }
    @ObservationIgnored internal var browsingOperationID: UUID?
    @ObservationIgnored internal var browsingTaskOwnerID: UUID?
    @ObservationIgnored internal var recordingDrainDepth: Int = 0
    @ObservationIgnored internal var activeDownloadTasks: [String: Task<URL?, Never>] = [:] {
        didSet { syncActiveTransferState() }
    }
    @ObservationIgnored internal var activeDownloadOperationIDs: [String: UUID] = [:]
    @ObservationIgnored internal var localRemuxingKeys: Set<String> = []
    @ObservationIgnored internal var cancelReasons: [String: CancelDisposition] = [:]
    @ObservationIgnored internal var resumeStateByKey: [String: SavedResumeState] = [:]
    @ObservationIgnored internal var activeWrittenBytesByKey: [String: UInt64] = [:]
    @ObservationIgnored internal var activeReservationsByKey: [String: ActiveStorageReservation] = [:]
    @ObservationIgnored internal var previousCompletedByKey: [String: CompletedTransferSnapshot] = [:]
    @ObservationIgnored internal var persistedEntriesByKey: [String: PersistedReadyClipEntry] = [:]
    @ObservationIgnored internal var unresolvedPersistedEntries: [PersistedReadyClipEntry] = []
    @ObservationIgnored internal var indexLoadFailed: Bool = false
    @ObservationIgnored internal var ownedTempFiles: Set<URL> = []

    internal struct ClipMatchFingerprint: Equatable {
        let cameraID: UUID
        let createdAt: Date?
        let durationSeconds: Double?
        let confirmedTakeID: UUID?
    }

    internal struct CachedClipMatch {
        let fingerprint: ClipMatchFingerprint
        let snapshot: ClipMatchSnapshot
    }

    internal struct ProgressThrottleState {
        var lastPublishedAt: TimeInterval
        var pendingProgress: MediaTransferProgress?
        var trailingFlushTask: Task<Void, Never>?
    }

    internal struct CompletedTransferSnapshot {
        let localFileURL: URL
        let metadataTagged: Bool
        let metadata: CompletedClipMetadata
        let persistedEntry: PersistedReadyClipEntry?
    }

    internal struct SavedResumeState {
        let data: Data
        let host: String
        let connectionGeneration: UInt64
        let bytesWritten: UInt64
        let resolvedStorageSlot: Int?
    }

    internal struct ActiveStorageReservation {
        let downloadBytes: UInt64
        let totalReservedBytes: UInt64
        let willRemux: Bool
    }

    internal enum CancelDisposition: Equatable {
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

    internal func syncActiveTransferState() {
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
    internal func reservedBytesForOtherActiveTransfers(excluding key: String?) -> UInt64 {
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

    internal func effectiveAvailableBytes(excluding key: String?, refresh: Bool) -> UInt64? {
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
}
