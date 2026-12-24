import Foundation
import Observation
#if canImport(Network)
import Network
#endif
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam

/// Unified handle for rendering and controlling both DJI station cameras and iPhone Camera Nodes
/// in the show roster and Woodstock mosaic.
@MainActor
public enum ManagedCameraSession: Identifiable {
    case dji(DJIStationSession)
    case phone(PhoneCameraSession)

    nonisolated public var id: UUID { cameraID }

    nonisolated public var cameraID: UUID {
        switch self {
        case .dji(let s): s.cameraID
        case .phone(let s): s.cameraID
        }
    }

    public var camera: KitCamera {
        switch self {
        case .dji(let s): s.camera
        case .phone(let s): s.camera
        }
    }

    public var presentation: CameraPresentationState {
        switch self {
        case .dji(let s): s.presentation
        case .phone(let s): s.presentation
        }
    }

    public var linkStatus: CameraLinkStatus {
        switch self {
        case .dji(let s): s.linkStatus
        case .phone(let s): s.linkStatus
        }
    }

    public var telemetry: CameraTelemetry {
        switch self {
        case .dji(let s): s.telemetry
        case .phone(let s): s.telemetry
        }
    }

    public var activeStorageMedium: CameraStorageMedium {
        switch self {
        case .dji(let s): s.activeStorageMedium
        case .phone(let s): s.activeStorageMedium
        }
    }

    public var linkMetrics: CameraLinkMetrics {
        switch self {
        case .dji(let s): s.linkMetrics
        case .phone(let s): s.linkMetrics
        }
    }

    public var timecode: String? {
        switch self {
        case .dji(let s): s.timecode
        case .phone(let s): s.timecode
        }
    }

    public var audioLevels: AudioChannelLevel? {
        switch self {
        case .dji(let s): s.audioLevels
        case .phone(let s): s.audioLevels
        }
    }

    public var commandLog: [CommandTimingEntry] {
        switch self {
        case .dji(let s): s.commandLog
        case .phone(let s): s.commandLog
        }
    }

    public var isCommandInFlight: Bool {
        switch self {
        case .dji(let s): s.isCommandInFlight
        case .phone(let s): s.isCommandInFlight
        }
    }

    public var isTestingCapabilities: Bool {
        switch self {
        case .dji(let s): s.isTestingCapabilities
        case .phone(let s): s.isTestingCapabilities
        }
    }

    public var connectionGeneration: UInt64 {
        switch self {
        case .dji(let s): s.connectionGeneration
        case .phone(let s): s.connectionGeneration
        }
    }

    public var recordingEpoch: UInt64 {
        switch self {
        case .dji(let s): s.recordingEpoch
        case .phone(let s): s.recordingEpoch
        }
    }

    public var confirmedStopCount: UInt64 {
        switch self {
        case .dji(let s): s.confirmedStopCount
        case .phone(let s): s.confirmedStopCount
        }
    }

    public var activeTakeID: UUID? {
        switch self {
        case .dji: nil
        case .phone(let s): s.activeTakeID
        }
    }

    public var sessionObjectID: ObjectIdentifier {
        switch self {
        case .dji(let s): ObjectIdentifier(s)
        case .phone(let s): ObjectIdentifier(s)
        }
    }

    public var asGroupSession: any GroupRecordableSession {
        switch self {
        case .dji(let s): s
        case .phone(let s): s
        }
    }

    public var shotRecallCapability: ShotRecallCapability {
        switch self {
        case .dji(let s): s.shotRecallCapability
        case .phone(let s): s.shotRecallCapability
        }
    }

    public var featureProfile: CameraFeatureProfile {
        switch self {
        case .dji(let s): s.featureProfile
        case .phone(let s): s.featureProfile
        }
    }

    public var activeShotPresetID: UUID? {
        switch self {
        case .dji(let s): s.activeShotPresetID
        case .phone(let s): s.activeShotPresetID
        }
    }

    public var pendingShotPresetID: UUID? {
        switch self {
        case .dji(let s): s.pendingShotPresetID
        case .phone(let s): s.pendingShotPresetID
        }
    }

    public var lastShotRecallResult: ShotRecallResult? {
        switch self {
        case .dji(let s): s.lastShotRecallResult
        case .phone(let s): s.lastShotRecallResult
        }
    }
}

/// Identifies the sole SwiftUI view currently owning the `pendingStopAllPlan` confirmation dialog
/// so `ControllerView` and `WoodstockMosaicView` never compete to present or dismiss it.
public enum StopAllDialogPresenter: Equatable, Hashable, Sendable {
    case controller
    case woodstock
}

/// Summary of caches shed in response to an iOS memory warning (`UIApplication.didReceiveMemoryWarningNotification`).
public struct MemoryWarningReport: Equatable, Sendable {
    public let shedInlinePreviewCount: Int
    public let clearedPhoneCacheCount: Int
    public let flushedDisplayLayerCount: Int
    public let preservedWarmDecoderCount: Int
    public let trimmedLogEntryCount: Int

    public init(
        shedInlinePreviewCount: Int,
        clearedPhoneCacheCount: Int,
        flushedDisplayLayerCount: Int,
        preservedWarmDecoderCount: Int,
        trimmedLogEntryCount: Int
    ) {
        self.shedInlinePreviewCount = shedInlinePreviewCount
        self.clearedPhoneCacheCount = clearedPhoneCacheCount
        self.flushedDisplayLayerCount = flushedDisplayLayerCount
        self.preservedWarmDecoderCount = preservedWarmDecoderCount
        self.trimmedLogEntryCount = trimmedLogEntryCount
    }
}

/// Top-level `@MainActor` controller coordinating the minimal saved kit, Keychain-backed `SHOW`
/// credentials, BLE discovery/station commissioning, Bonjour iPhone Camera Node discovery,
/// manual IP fallback, and active multi-vendor sessions.
@MainActor
@Observable
public final class StageControllerStore {
    public static let showPasswordAccount = "show-network-password"
    public static let memoryWarningRetainedLogEntries = 100
    public static func phoneAuthAccount(for cameraID: UUID) -> String {
        "phone-node-auth-\(cameraID.uuidString)"
    }

    public private(set) var kit: ShowKit {
        didSet {
            reconcileRoster()
        }
    }
    public private(set) var localStationIP: String?
    public private(set) var sessions: [UUID: DJIStationSession] = [:] {
        didSet {
            reconcileRoster()
        }
    }
    public private(set) var phoneSessions: [UUID: PhoneCameraSession] = [:] {
        didSet {
            reconcileRoster()
        }
    }
    /// Structural camera roster that rebuilds and notifies observers ONLY on kit membership,
    /// session identity, or Woodstock pane-order changes (never on telemetry, timer, or preference edits).
    public let roster = CameraRoster()
    public private(set) var discoveredCameras: [DJIDiscoveredCamera] = []
    public private(set) var discoveredPhoneNodes: [PhoneCameraDiscoveredNode] = []
    public private(set) var isScanningBLE = false
    public private(set) var isBrowsingPhoneNodes = false
    public private(set) var commissioningStatus: String?
    public private(set) var restoringCameraIDs: Set<UUID> = []
    public private(set) var isGroupCommandInFlight = false
    public private(set) var isConnectingAll = false
    public private(set) var lastGroupSummary: String?
    public private(set) var lastGroupOutcomeSucceeded = true
    public private(set) var lastGroupExclusions: [GroupExclusion] = []
    public private(set) var groupOutcomeSequence: UInt64 = 0
    public private(set) var pendingStopAllPlan: PendingGroupStopPlan?
    public private(set) var pendingStopAllPresenter: StopAllDialogPresenter?
    public private(set) var lastError: String?
    /// Non-nil when `show-kit.json` failed to load; locks `persistKit()` until reloaded or explicitly
    /// reset so corrupt/unreadable saved show-kit data is never silently overwritten.
    public private(set) var showKitLoadError: String? {
        didSet { takeSidecarRevision &+= 1 }
    }
    /// Preserved `.corrupt` backup file URL when `show-kit.json` failed to load, if backed by a file.
    public private(set) var showKitCorruptBackupURL: URL?
    public private(set) var isWoodstockPreviewActive = false
    public private(set) var woodstockSoloCameraID: UUID?
    public private(set) var inlinePreviewEnabledIDs: Set<UUID> = []
    /// Cameras whose inline preview the operator explicitly hid during this session so transient
    /// reconnects never fight manual dismissal.
    private var manuallyDismissedInlinePreviewIDs: Set<UUID> = []
    public private(set) var expandedInlinePreviewCameraID: UUID?
    public private(set) var thermalLevel: PreviewThermalLevel = .current
    public private(set) var lastPresetSummary: String?
    public private(set) var lastPresetOutcomeSucceeded = true
    public private(set) var lastStealthSummary: AuditoriumStealthSummary?
    public private(set) var isApplyingStealthMode = false
    public private(set) var lastVoiceControlSummary: DJIVoiceControlBatchSummary?
    public private(set) var isApplyingVoiceControlKillSwitch = false
    public private(set) var lastVenueAudioPresetResult: VenueAudioPresetApplyResult?
    public private(set) var isApplyingVenueAudioPreset = false
    private struct ActiveTakeParticipantToken {
        let sessionID: ObjectIdentifier
        let recordingEpoch: UInt64
        let confirmedStopCount: UInt64
        let phoneTakeID: UUID?
        var maxObservedElapsedSeconds: Int?
        var detectedElapsedReset: Bool = false
    }

    private struct ObservedTakeStopSnapshot {
        let stoppedAtUTC: Date
        let firmwareVersion: String?
        let timecodeAtStop: String?
    }

    /// Monotonic revision bumped whenever `activeTake`, `recentTakes`, or GPS-block/load-lock
    /// state changes so `MediaOffloadCoordinator.clipMatchSnapshot` can validate its cache in `O(1)`.
    @ObservationIgnored public private(set) var takeSidecarRevision: UInt64 = 0

    public private(set) var activeTake: ShowTakeSidecar? {
        didSet {
            takeSidecarRevision &+= 1
            syncLocationProviderTakeState()
        }
    }
    public private(set) var locationTaggingStatus: LocationTaggingStatus = .disabled
    public var locationTaggingWarning: String? { locationTaggingStatus.warningMessage }
    private var activeTakeGlobalOverrideAtStart = false
    private var activeTakeHasKnownRecordingStart = false
    private var activeTakeParticipantTokens: [UUID: ActiveTakeParticipantToken] = [:]
    private var activeTakeObservedStops: [UUID: ObservedTakeStopSnapshot] = [:]
    public private(set) var recentTakes: [ShowTakeSidecar] = [] {
        didSet { takeSidecarRevision &+= 1 }
    }
    /// Finalized or GPS-sanitized take snapshots whose sidecar persistence failed and must be retried.
    public private(set) var pendingFailedTakeSaves: [ShowTakeSidecar] = []
    /// Non-nil when finalizing or saving a take sidecar failed and retry is pending.
    public private(set) var takeSidecarSaveError: String?
    /// Take IDs whose GPS opt-out cleanup rewrite failed on disk; export is blocked until cleanup succeeds.
    public private(set) var gpsCleanupBlockedTakeIDs: Set<UUID> = [] {
        didSet { takeSidecarRevision &+= 1 }
    }
    /// True when the independent GPS cleanup block file could not be read/decoded; fails closed
    /// without overwriting the unreadable file until it is recovered.
    public private(set) var gpsCleanupStateUnreadable = false {
        didSet { takeSidecarRevision &+= 1 }
    }
    /// True when persisting updated GPS cleanup blocks to the sibling file failed and needs retry.
    public private(set) var gpsCleanupStateSaveFailed = false {
        didSet { takeSidecarRevision &+= 1 }
    }
    /// Non-nil when disabling GPS failed to rewrite/clean up sidecar files on disk.
    public private(set) var gpsCleanupError: String?
    public var cameraCatalog: CameraCatalog = .bundled
    public var firmwareCatalog: FirmwareCatalog = .bundled
    public private(set) var mediaOffload: MediaOffloadCoordinator!
    public private(set) var directSoftAP: DirectSoftAPCoordinator!
    public private(set) var currentWiFiCommissioning: BringAllToCurrentWiFiCoordinator!
    public private(set) var gearInventory: GearInventory = GearInventory()
    /// Non-nil when `gear-inventory.json` failed to load; locks persistence until reloaded or explicitly reset
    /// so corrupt/unreadable saved gear data is never silently overwritten.
    public private(set) var gearInventoryLoadError: String?
    public private(set) var timecodeJam: TimecodeJamService!
    public private(set) var liveDirector: LiveDirectorService!
    public private(set) var virtualSwitcher: VirtualLiveSwitcherService!
    public private(set) var gimbalAutoAim: GimbalAutoAimService!
    public struct CameraAlertHapticEvent: Equatable, Sendable {
        public let sequence: UInt64
        public let isCritical: Bool

        public init(sequence: UInt64, isCritical: Bool) {
            self.sequence = sequence
            self.isCritical = isCritical
        }
    }

    public let activityLog: SessionLogStore
    public let notifications: ActivityNotificationController
    public private(set) var latestCameraAlertHapticEvent: CameraAlertHapticEvent?

    @ObservationIgnored private var lastDirectorCuePersisted: Bool = true
    @ObservationIgnored private var activeRecordingPreparationCount: Int = 0
    @ObservationIgnored private var cameraAlertTransitionTracker = CameraAlertTransitionTracker()
    @ObservationIgnored private var cameraAlertHapticSequence: UInt64 = 0

    @ObservationIgnored private let transport: any DJIStationTransport
    @ObservationIgnored private let phoneTransport: (any PhoneCameraTransport)?
    @ObservationIgnored private let bluetoothGate = BluetoothSerialGate()
    @ObservationIgnored private let persistence: any ShowKitPersistence
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let takeSidecars: any ShowTakeSidecarPersistence
    @ObservationIgnored private let persistenceActor: StageCamPersistenceActor
    @ObservationIgnored private var kitSaveRevision: UInt64 = 0
    @ObservationIgnored private let gearInventoryStore: GearInventoryStore
    @ObservationIgnored private let locationProvider: any LocationTaggingProvider
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private var locationEnabledAt: Date?
    @ObservationIgnored private let timing: DJIStationSession.TimingPolicy
    @ObservationIgnored private let phoneTiming: PhoneCameraSession.TimingPolicy
    @ObservationIgnored private let stealthWireProfileProvider: (@Sendable (KitCamera) -> DJIStealthWireProfile?)?
    @ObservationIgnored private let controllerID = UUID()
    @ObservationIgnored private var bleScanTask: Task<Void, Never>?
    @ObservationIgnored private var phoneBrowseTask: Task<Void, Never>?
    #if canImport(Network)
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    #endif
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let thermalLevelProvider: @Sendable () -> PreviewThermalLevel
    @ObservationIgnored nonisolated(unsafe) private var thermalObserverToken: NSObjectProtocol?
    @ObservationIgnored internal private(set) var thermalPolicyRefreshCount: UInt64 = 0

    public init(
        transport: any DJIStationTransport,
        phoneTransport: (any PhoneCameraTransport)? = nil,
        persistence: any ShowKitPersistence = JSONFileShowKitStore(fileURL: JSONFileShowKitStore.defaultURL()),
        secrets: any SecretStore = KeychainSecretStore(),
        takeSidecars: any ShowTakeSidecarPersistence = FileShowTakeSidecarStore(),
        gearInventoryPersistence: (any GearInventoryPersistence)? = nil,
        cameraCatalog: CameraCatalog = .bundled,
        locationProvider: (any LocationTaggingProvider)? = nil,
        mediaOffloadTransport: (any MediaOffloadTransport)? = nil,
        directSoftAPTransport: (any DirectSoftAPTransport)? = nil,
        currentWiFiProvider: (any CurrentWiFiNetworkProvider)? = nil,
        availableStorageProvider: (@Sendable () -> UInt64?)? = nil,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        timing: DJIStationSession.TimingPolicy = .init(),
        phoneTiming: PhoneCameraSession.TimingPolicy = .init(),
        stealthWireProfileProvider: (@Sendable (KitCamera) -> DJIStealthWireProfile?)? = nil,
        activityLog: SessionLogStore = .shared,
        notificationSleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        notificationCenter: NotificationCenter = .default,
        thermalLevelProvider: @escaping @Sendable () -> PreviewThermalLevel = { PreviewThermalLevel.current }
    ) {
        self.transport = transport
        #if canImport(Network)
        self.phoneTransport = phoneTransport ?? PhoneCameraAppleTransport()
        #else
        self.phoneTransport = phoneTransport
        #endif
        self.persistence = persistence
        self.secrets = secrets
        self.takeSidecars = takeSidecars
        self.persistenceActor = StageCamPersistenceActor(
            kitStore: persistence,
            sidecarStore: takeSidecars,
            secretStore: secrets
        )
        self.notificationCenter = notificationCenter
        self.thermalLevelProvider = thermalLevelProvider
        let resolvedGearPersistence: any GearInventoryPersistence
        if let gearInventoryPersistence {
            resolvedGearPersistence = gearInventoryPersistence
        } else if let fileKitStore = persistence as? JSONFileShowKitStore {
            let siblingURL = fileKitStore.fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("gear-inventory.json")
            resolvedGearPersistence = JSONFileGearInventoryStore(fileURL: siblingURL)
        } else {
            resolvedGearPersistence = InMemoryGearInventoryStore()
        }
        self.gearInventoryStore = GearInventoryStore(persistence: resolvedGearPersistence)
        self.cameraCatalog = cameraCatalog
        self.firmwareCatalog = cameraCatalog.firmwareCatalog()
        #if canImport(CoreLocation)
        self.locationProvider = locationProvider ?? CoreLocationTaggingProvider()
        #else
        self.locationProvider = locationProvider ?? NullLocationTaggingProvider()
        #endif
        self.dateNow = dateNow
        self.timing = timing
        self.phoneTiming = phoneTiming
        self.stealthWireProfileProvider = stealthWireProfileProvider
        self.activityLog = activityLog
        self.localStationIP = transport.localStationAddress()

        let loadedKit: ShowKit
        let initialLoadError: String?
        let initialCorruptBackupURL: URL?
        do {
            loadedKit = try persistence.load()
            initialLoadError = nil
            initialCorruptBackupURL = nil
        } catch {
            loadedKit = ShowKit()
            initialCorruptBackupURL = persistence.preserveCorruptBackup()
            if let backupURL = initialCorruptBackupURL {
                initialLoadError = "Could not load saved show kit: \(error.localizedDescription) (backup saved as \(backupURL.lastPathComponent))"
            } else {
                initialLoadError = "Could not load saved show kit: \(error.localizedDescription)"
            }
        }
        self.kit = loadedKit
        self.showKitLoadError = initialLoadError
        self.showKitCorruptBackupURL = initialCorruptBackupURL
        self.lastError = initialLoadError

        self.notifications = ActivityNotificationController(
            logStore: activityLog,
            lifespan: loadedKit.preferences.notificationLifespan,
            dateNow: dateNow,
            sleep: notificationSleep
        )
        if let initialLoadError {
            let initErrorID = UUID()
            notifications.markEntryHandledByDedicatedBanner(initErrorID)
            activityLog.append("system", initialLoadError, severity: .warning, id: initErrorID)
        }

        self.recentTakes = (try? takeSidecars.loadAll()) ?? []
        // Fail closed: restore all persisted GPS-cleanup export blocks from BOTH `show-kit.json`
        // and the independent sibling store so corrupt-kit recovery or Reset Show Kit never loses them.
        var persistedBlocked = Set(loadedKit.gpsCleanupBlockedTakeIDs)
        do {
            let siblingBlocked = try persistence.loadGPSCleanupBlockedTakeIDs()
            persistedBlocked.formUnion(siblingBlocked)
            self.gpsCleanupStateUnreadable = false
        } catch {
            self.gpsCleanupStateUnreadable = true
            self.gpsCleanupError = "Could not load GPS cleanup state (\(error.localizedDescription)). GPS take exports are blocked until cleanup state is recovered."
        }
        if !persistedBlocked.isEmpty {
            self.gpsCleanupBlockedTakeIDs = persistedBlocked
            if self.gpsCleanupError == nil {
                self.gpsCleanupError = "GPS cleanup is still pending for \(persistedBlocked.count) saved take\(persistedBlocked.count == 1 ? "" : "s"). Export is blocked until cleanup succeeds."
            }
        }
        self.mediaOffload = MediaOffloadCoordinator(
            transport: mediaOffloadTransport ?? DJIMediaOffloadTransport(),
            sessionsProvider: { [weak self] in self?.mediaOffloadSessions ?? [] },
            recordingSafetySnapshotsProvider: { [weak self] in
                self?.allRecordingSafetySnapshots() ?? []
            },
            takesProvider: { [weak self] in
                guard let self else { return [] }
                let blocked = self.gpsCleanupBlockedTakeIDs
                let failClosedAllGPS = self.showKitLoadError != nil
                    || self.gpsCleanupStateUnreadable
                    || self.gpsCleanupStateSaveFailed
                let sanitizeIfBlocked: (ShowTakeSidecar) -> ShowTakeSidecar = { take in
                    if blocked.contains(take.id)
                        || (failClosedAllGPS && (take.locationTaggingEnabled || take.startLocation != nil || !take.locationTrack.isEmpty))
                    {
                        return take.sanitizedForPrivacy(locationTaggingEnabled: false)
                    }
                    return take
                }
                if let active = self.activeTake {
                    return [sanitizeIfBlocked(active)]
                        + self.recentTakes.filter { $0.id != active.id }.map(sanitizeIfBlocked)
                }
                return self.recentTakes.map(sanitizeIfBlocked)
            },
            takesRevisionProvider: { [weak self] in
                self?.takeSidecarRevision ?? 0
            },
            locationTaggingEnabledProvider: { [weak self] in
                guard let self else { return false }
                let failClosed = self.showKitLoadError != nil
                    || self.gpsCleanupStateUnreadable
                    || self.gpsCleanupStateSaveFailed
                if failClosed { return false }
                return self.kit.preferences.locationTaggingEnabled
            },
            metadataPreferencesProvider: { [weak self] in
                self?.kit.preferences.videoMetadata ?? VideoMetadataPreferences()
            },
            onOffloadModeChanged: { [weak self] mode in
                guard let self else { return }
                let saved = self.updatePreferences { prefs in
                    prefs.videoMetadata.output.offloadMode = mode
                }
                if !saved {
                    self.mediaOffload.syncFromPreferences(self.kit.preferences.videoMetadata)
                }
            },
            availableStorageProvider: availableStorageProvider,
            logStore: activityLog
        )
        let resolvedDirectSoftAPTransport: any DirectSoftAPTransport
        if let directSoftAPTransport {
            resolvedDirectSoftAPTransport = directSoftAPTransport
        } else {
            #if os(iOS)
            resolvedDirectSoftAPTransport = DJIAppleDirectSoftAPTransport()
            #else
            resolvedDirectSoftAPTransport = UnavailableDirectSoftAPTransport()
            #endif
        }
        self.directSoftAP = DirectSoftAPCoordinator(
            transport: resolvedDirectSoftAPTransport,
            cameraSnapshotsProvider: { [weak self] in
                guard let self else { return [] }
                return self.allOrderedSessions.map { managed in
                    DirectSoftAPCameraSnapshot(
                        cameraID: managed.cameraID,
                        nickname: managed.camera.nickname,
                        isConnected: managed.linkStatus.isConnected,
                        recording: managed.telemetry.recording,
                        isCommandInFlight: managed.isCommandInFlight
                    )
                }
            },
            isGroupCommandInFlightProvider: { [weak self] in
                guard let self else { return false }
                return self.isGroupCommandInFlight || self.activeRecordingPreparationCount > 0
            },
            isCommissioningProvider: { [weak self] in
                self?.isCommissioning == true
            },
            kitCamerasProvider: { [weak self] in
                self?.kit.cameras ?? []
            },
            bluetoothGate: self.bluetoothGate,
            onBeforeEnteringDirectMode: { [weak self] in
                self?.stopBLEScan()
            },
            onSessionCreated: { [weak self] directSession in
                guard let self else { return }
                let directID = directSession.cameraID
                directSession.onRecordingWillStart = { [weak self] in
                    guard let self else { return }
                    self.activeRecordingPreparationCount += 1
                    defer { self.activeRecordingPreparationCount = max(0, self.activeRecordingPreparationCount - 1) }
                    await self.directSoftAP.cancelAndDrainPendingEntryForRecording()
                    await self.currentWiFiCommissioning.cancelAndDrainForRecording()
                    await self.mediaOffload.cancelAndDrainForRecording()
                }
                directSession.onRecordingStateChanged = { [weak self, weak directSession] nextState in
                    guard let self, let directSession else { return }
                    if nextState.isConfirmedRecording
                        || (directSession.linkStatus.isConnected && nextState == .unknown)
                    {
                        // Only cancel pending Direct entry for an already-committed Direct session
                        // (or if confirmed recording starts), never on a provisional session's
                        // initial `.unknown` handshake before its first 02/80 status frame.
                        if nextState.isConfirmedRecording
                            || self.directSoftAP.activeDJISession === directSession
                        {
                            self.directSoftAP.cancelPendingEntryForRecording()
                            self.currentWiFiCommissioning.cancelForRecording()
                        }
                        self.mediaOffload.cancelActiveTransfersForRecording()
                    }
                }
                directSession.onLinkConnected = { [weak self] in
                    guard let self else { return }
                    self.handleSessionLinkConnected(for: directID)
                    if self.expandedInlinePreviewCameraID == directID {
                        self.syncSessionInlinePreview(for: directID)
                    }
                }
                directSession.applyPreviewPolicy(
                    PreviewThermalPolicy.policy(
                        for: self.thermalLevel,
                        paneIndex: 0,
                        continuousDecode: directSession.usesContinuousWarmPreview
                    )
                )
            },
            onBeforeDisconnect: { [weak self] disconnectingID in
                await self?.mediaOffload.cancelAndDrain(for: disconnectingID)
            },
            onDisconnected: { [weak self] disconnectedID in
                guard let self else { return }
                if let disconnectedID {
                    self.mediaOffload.cleanupDisconnectedSession(for: disconnectedID)
                    self.handleSessionLinkDropped(for: disconnectedID)
                    self.manuallyDismissedInlinePreviewIDs.remove(disconnectedID)
                    if self.expandedInlinePreviewCameraID == disconnectedID {
                        self.setExpandedInlinePreviewCamera(nil)
                    }
                }
                self.refreshLocalStationIP()
            },
            timing: timing,
            dateNow: dateNow
        )
        let resolvedCurrentWiFiProvider: any CurrentWiFiNetworkProvider
        if let currentWiFiProvider {
            resolvedCurrentWiFiProvider = currentWiFiProvider
        } else {
            #if os(iOS)
            resolvedCurrentWiFiProvider = AppleCurrentWiFiNetworkProvider()
            #else
            resolvedCurrentWiFiProvider = UnavailableCurrentWiFiNetworkProvider(
                localIPProvider: { [weak self] in self?.transport.localStationAddress() }
            )
            #endif
        }
        self.currentWiFiCommissioning = BringAllToCurrentWiFiCoordinator(
            vault: WiFiSSIDCredentialVault(secrets: self.secrets),
            networkProvider: resolvedCurrentWiFiProvider,
            transport: self.transport,
            bluetoothGate: self.bluetoothGate,
            localStationIPProvider: { [weak self] in
                self?.transport.localStationAddress()
            },
            savedShowSSIDProvider: { [weak self] in
                self?.kit.showNetworkSSID ?? ""
            },
            kitCamerasProvider: { [weak self] in
                self?.kit.cameras ?? []
            },
            discoveredCamerasProvider: { [weak self] in
                self?.discoveredCameras ?? []
            },
            djiSessionProvider: { [weak self] id in
                self?.sessions[id]
            },
            phoneSessionProvider: { [weak self] id in
                self?.phoneSessions[id]
            },
            safetySnapshotsProvider: { [weak self] in
                self?.allCurrentWiFiPreFlightSnapshots() ?? []
            },
            isGroupCommandInFlightProvider: { [weak self] in
                guard let self else { return false }
                return self.isGroupCommandInFlight || self.activeRecordingPreparationCount > 0
            },
            isExternalCommissioningProvider: { [weak self] in
                guard let self else { return false }
                return self.commissioningStatus != nil
                    || self.isConnectingAll
                    || !self.restoringCameraIDs.isEmpty
            },
            isDirectSoftAPActiveOrBusyProvider: { [weak self] in
                guard let self else { return false }
                return self.directSoftAP.isDirectModeActive || self.directSoftAP.state.isBusy
            },
            claimedHostsProvider: { [weak self] excludedID in
                self?.claimedHosts(excludingCameraID: excludedID) ?? []
            },
            onBeforeCommissioning: { [weak self] in
                self?.stopBLEScan()
                self?.stopPhoneBonjourBrowse()
            },
            onUpsertCommissionedCamera: { [weak self] saved, replaceSession in
                guard let self else { return }
                self.upsertCamera(saved, replaceSession: replaceSession)
                if !replaceSession {
                    self.sessions[saved.id]?.applyMetadataUpdate(saved)
                }
            },
            onSaveAsDefaultShowWiFi: { [weak self] ssid, password in
                self?.saveShowNetwork(ssid: ssid, password: password) ?? false
            },
            dateNow: dateNow
        )
        self.timecodeJam = TimecodeJamService(
            endpointsProvider: { [weak self] in
                guard let self else { return [] }
                return self.orderedSessions.map { session in
                    let id = session.cameraID
                    return DJIStationNativeTimecodeEndpoint(
                        session: session,
                        extraBusyCheck: { [weak self] in
                            guard let self else { return false }
                            return self.isGroupCommandInFlight || self.isRestoringCamera(id)
                        }
                    )
                }
            },
            clock: HostClock(now: MonotonicInstant.now, date: dateNow, sleep: hostSleep(for:))
        )
        self.liveDirector = LiveDirectorService(
            endpointsProvider: { [weak self] in
                guard let self else { return [] }
                return self.allOrderedSessions.map { managed -> any LiveDirectorCameraEndpoint in
                    switch managed {
                    case .dji(let session):
                        DJIStationDirectorEndpoint(session: session)
                    case .phone(let session):
                        PhoneCameraDirectorEndpoint(session: session)
                    }
                }
            },
            activeTakeStartProvider: { [weak self] in
                self?.activeTake?.startedAtUTC
            },
            prepareTakeBeforeCut: { [weak self] in
                self?.ensureActiveTakeForRollingCamerasIfNeeded()
            },
            onCueLogged: { [weak self] cue in
                _ = self?.recordLiveDirectorCue(cue)
            },
            onCueRemoved: { [weak self] cueID in
                _ = self?.removeLiveDirectorCue(id: cueID)
            },
            dateNow: dateNow
        )
        self.virtualSwitcher = VirtualLiveSwitcherService(
            liveDirector: self.liveDirector,
            orderedCameraIDsProvider: { [weak self] in
                self?.woodstockAllOrderedSessions.map(\.cameraID) ?? []
            },
            persistenceStatusProvider: { [weak self] in
                self?.lastDirectorCuePersisted ?? false
            }
        )
        self.gimbalAutoAim = GimbalAutoAimService(
            endpointsProvider: { [weak self] in
                self?.orderedSessions ?? []
            },
            singleCameraEndpointProvider: { [weak self] cameraID in
                guard let self else { return nil }
                if case .dji(let session) = self.previewSession(for: cameraID) {
                    return session
                }
                return self.sessions[cameraID]
            },
            allowWhileRecordingProvider: { [weak self] in
                self?.kit.preferences.allowAutoAimWhileRecording ?? false
            },
            dateNow: dateNow,
            logStore: activityLog
        )
        self.locationProvider.onSample = { [weak self] sample in
            self?.recordLocationSample(sample)
        }
        self.locationProvider.onStatusChanged = { [weak self] nextStatus in
            guard let self else { return }
            let previous = self.locationTaggingStatus
            self.locationTaggingStatus = nextStatus
            if case .denied(let reason) = nextStatus, previous != nextStatus {
                self.activityLog.append("system", "GPS tagging denied: \(reason)", severity: .warning)
            } else if case .unavailable(let reason) = nextStatus, previous != nextStatus {
                self.activityLog.append("system", "GPS tagging unavailable: \(reason)", severity: .warning)
            }
        }
        // Strictly opt-in: never touch CoreLocation unless already explicitly enabled by the user.
        if self.kit.preferences.locationTaggingEnabled {
            self.locationEnabledAt = self.dateNow()
            self.locationProvider.setEnabled(true)
            self.locationTaggingStatus = self.locationProvider.status
        }

        for saved in kit.cameras {
            switch saved.family {
            case .djiStation:
                sessions[saved.id] = makeSession(for: saved)
            case .iPhoneCamera:
                if let phoneSession = makePhoneSession(for: saved) {
                    phoneSessions[saved.id] = phoneSession
                }
            default:
                break
            }
        }
        reconcileRoster()
        self.virtualSwitcher.reconcileCameras()
        do {
            let loadedInventory = try gearInventoryStore.load()
            let reconciled = GearInventoryStore.reconcile(
                existing: loadedInventory,
                kit: self.kit,
                healthSnapshots: [],
                catalog: self.cameraCatalog,
                now: self.dateNow()
            )
            self.gearInventory = reconciled
            self.gearInventoryLoadError = nil
            if reconciled != loadedInventory {
                try? gearInventoryStore.save(reconciled)
            }
        } catch {
            // Keep an in-memory view from the active kit without writing to disk, protecting any
            // recoverable saved inventory file until the user reloads or explicitly resets it.
            self.gearInventory = GearInventoryStore.reconcile(
                existing: GearInventory(),
                kit: self.kit,
                healthSnapshots: [],
                catalog: self.cameraCatalog,
                now: self.dateNow()
            )
            let message = "Could not load gear inventory: \(error.localizedDescription)"
            self.gearInventoryLoadError = message
            if self.lastError == nil {
                self.lastError = message
            }
        }
        startNetworkPathMonitor()
        startThermalMonitor()
        applyThermalLevel(thermalLevelProvider())
    }

    deinit {
        #if canImport(Network)
        pathMonitor?.cancel()
        #endif
        if let thermalObserverToken {
            notificationCenter.removeObserver(thermalObserverToken)
        }
    }

    private func startThermalMonitor() {
        thermalObserverToken = notificationCenter.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleThermalStateNotification()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleThermalStateNotification()
                }
            }
        }
    }

    private func handleThermalStateNotification() {
        applyThermalLevel(thermalLevelProvider())
    }

    private func reconcileRoster() {
        let controls: [ManagedCameraSession] = kit.cameras.compactMap { cam in
            if let dji = sessions[cam.id] { return .dji(dji) }
            if let phone = phoneSessions[cam.id] { return .phone(phone) }
            return nil
        }
        let baseIDs = controls.map(\.cameraID)
        let resolvedIDs = WoodstockPaneOrdering.resolvedOrder(
            savedOrder: kit.woodstockPaneOrder,
            availableIDs: baseIDs
        )
        let woodstock: [ManagedCameraSession] = resolvedIDs.compactMap { managedSession(for: $0) }
        roster.reconcile(controls: controls, woodstock: woodstock)
    }

    private func startNetworkPathMonitor() {
        #if canImport(Network)
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLocalStationIP()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.littledoginds.stagecam.wifi-monitor"))
        pathMonitor = monitor
        #endif
    }

    public var isCommissioning: Bool {
        commissioningStatus != nil || (currentWiFiCommissioning?.state.isBusy == true)
    }

    public func isRestoringCamera(_ id: UUID) -> Bool {
        restoringCameraIDs.contains(id)
    }

    public var orderedSessions: [DJIStationSession] {
        kit.cameras.compactMap { sessions[$0.id] }
    }

    /// Active ephemeral DJI session opened over Direct Camera Wi-Fi (SoftAP), if any.
    /// Never stored in `ShowKit` and never included in group `Start All` / `Stop All`.
    public var activeDirectDJISession: DJIStationSession? {
        directSoftAP?.activeDJISession
    }

    /// DJI sessions eligible for wireless clip offload (`MediaOffloadView` / `MediaOffloadCoordinator`),
    /// placing an active Direct SoftAP camera first alongside saved station cameras.
    public var mediaOffloadSessions: [DJIStationSession] {
        if let direct = activeDirectDJISession {
            return [direct] + orderedSessions.filter { $0.cameraID != direct.cameraID }
        }
        return orderedSessions
    }

    /// True when at least one completed local clip download exists on disk awaiting Photos / Files / SSD export,
    /// even if its source ephemeral Direct SoftAP session has since disconnected.
    public var hasCompletedMediaDownloads: Bool {
        mediaOffload.transfers.values.contains { $0.status.completedFileURL != nil }
    }

    private func allCurrentWiFiPreFlightSnapshots() -> [CurrentWiFiCameraPreFlightSnapshot] {
        var result = allOrderedSessions.map { managed in
            let connectedHost: String?
            if case .connected(let host) = managed.linkStatus {
                connectedHost = host
            } else {
                connectedHost = nil
            }
            let busy: Bool
            switch managed {
            case .dji(let dji):
                busy = dji.hasAnyCommandInFlight
                    || dji.isMediaBrowseHoldingCamera
                    || isRestoringCamera(dji.cameraID)
            case .phone(let phone):
                busy = phone.isCommandInFlight
                    || phone.isTestingCapabilities
                    || isRestoringCamera(phone.cameraID)
            }
            return CurrentWiFiCameraPreFlightSnapshot(
                cameraID: managed.cameraID,
                nickname: managed.camera.nickname,
                modelName: managed.camera.modelName,
                modelId: managed.camera.modelId,
                family: managed.camera.family,
                isConnected: managed.linkStatus.isConnected,
                connectedHost: connectedHost,
                lastKnownHost: managed.camera.lastKnownHost,
                recording: managed.telemetry.recording,
                isCommandInFlight: busy,
                hasBLEIdentifier: managed.camera.bleIdentifier != nil
            )
        }
        if let direct = activeDirectDJISession,
           !result.contains(where: { $0.cameraID == direct.cameraID })
        {
            let connectedHost: String?
            if case .connected(let host) = direct.linkStatus {
                connectedHost = host
            } else {
                connectedHost = nil
            }
            result.append(
                CurrentWiFiCameraPreFlightSnapshot(
                    cameraID: direct.cameraID,
                    nickname: direct.camera.nickname,
                    modelName: direct.camera.modelName,
                    modelId: direct.camera.modelId,
                    family: direct.camera.family,
                    isConnected: direct.linkStatus.isConnected,
                    connectedHost: connectedHost,
                    lastKnownHost: direct.camera.lastKnownHost,
                    recording: direct.telemetry.recording,
                    isCommandInFlight: direct.hasAnyCommandInFlight || direct.isMediaBrowseHoldingCamera,
                    hasBLEIdentifier: direct.camera.bleIdentifier != nil
                )
            )
        }
        return result
    }

    /// Unified recording-safety snapshots across saved DJI cameras, iPhone Camera Nodes, and any
    /// active ephemeral Direct SoftAP camera.
    private func allRecordingSafetySnapshots() -> [DirectSoftAPCameraSnapshot] {
        var result = allOrderedSessions.map { managed in
            DirectSoftAPCameraSnapshot(
                cameraID: managed.cameraID,
                nickname: managed.camera.nickname,
                isConnected: managed.linkStatus.isConnected,
                recording: managed.telemetry.recording,
                isCommandInFlight: managed.isCommandInFlight
            )
        }
        if let direct = activeDirectDJISession,
           !result.contains(where: { $0.cameraID == direct.cameraID })
        {
            result.append(
                DirectSoftAPCameraSnapshot(
                    cameraID: direct.cameraID,
                    nickname: direct.camera.nickname,
                    isConnected: direct.linkStatus.isConnected,
                    recording: direct.telemetry.recording,
                    isCommandInFlight: direct.isCommandInFlight
                )
            )
        }
        return result
    }

    /// Resolves any saved or active Direct SoftAP session for single-camera expanded live preview.
    public func previewSession(for id: UUID) -> ManagedCameraSession? {
        if let dji = sessions[id] { return .dji(dji) }
        if let phone = phoneSessions[id] { return .phone(phone) }
        if let direct = activeDirectDJISession, direct.cameraID == id {
            return .dji(direct)
        }
        return nil
    }

    /// Sessions ordered for the full-screen Woodstock mosaic (index 0 = 62% hero top-left box),
    /// applying persisted `kit.woodstockPaneOrder` reconciled against active DJI cameras.
    public var woodstockOrderedSessions: [DJIStationSession] {
        let baseIDs = orderedSessions.map(\.cameraID)
        let resolvedIDs = WoodstockPaneOrdering.resolvedOrder(
            savedOrder: kit.woodstockPaneOrder,
            availableIDs: baseIDs
        )
        return resolvedIDs.compactMap { sessions[$0] }
    }

    /// Ordered multi-vendor camera roster across DJI station cameras and iPhone Camera Nodes.
    /// Backed by `roster.controlsSessions` so observers rebuild ONLY on membership/identity changes.
    public var allOrderedSessions: [ManagedCameraSession] {
        roster.controlsSessions
    }

    /// Multi-vendor sessions ordered for the full-screen Woodstock mosaic (index 0 = 62% hero box),
    /// applying persisted `kit.woodstockPaneOrder` across both DJI and iPhone Camera Nodes.
    /// Backed by `roster.woodstockSessions` so observers rebuild ONLY on membership/identity/order changes.
    public var woodstockAllOrderedSessions: [ManagedCameraSession] {
        roster.woodstockSessions
    }

    public var allGroupSessions: [any GroupRecordableSession] {
        allOrderedSessions.map(\.asGroupSession)
    }

    /// Keeps the iPad display awake whenever enabled in Preferences and at least one camera is
    /// connected or confirmed recording (including an active Direct SoftAP session).
    public var shouldKeepScreenAwake: Bool {
        let kitActive = allOrderedSessions.contains {
            let status = $0.presentation.rosterStatus
            return status.isConnected || status.recordingPhase.isConfirmedRecording
        }
        let directActive = activeDirectDJISession.map {
            let status = $0.presentation.rosterStatus
            return status.isConnected || status.recordingPhase.isConfirmedRecording
        } ?? false
        return kit.preferences.keepScreenAwake && (kitActive || directActive)
    }

    /// True when Auditorium Dim Mode is enabled and at least one camera is confirmed recording,
    /// allowing the controller UI to dim bright accents and hide non-essential secondary badges
    /// while preserving REC tally, battery warnings, and Stop safety.
    public var isAuditoriumDimActive: Bool {
        kit.preferences.auditoriumDimModeEnabled
            && allOrderedSessions.contains { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }
    }

    /// Evaluates Start All and Stop All eligible camera counts in a single context pass, reading
    /// each session's isolated `presentation.rosterStatus` so SwiftUI refreshes on mode/capability
    /// changes without observing 1 Hz elapsed seconds, throughput, battery, or audio.
    public var groupEligibility: (startCount: Int, stopCount: Int) {
        let managedList = allOrderedSessions
        let sessionsList = managedList.map(\.asGroupSession)
        var unresolvedPokeIDs = Set<UUID>()
        for managed in managedList {
            let status = managed.presentation.rosterStatus
            _ = status.admissionRevision
            _ = status.isCommandInFlight
            _ = status.isStopBlockedByCommandInFlight
            _ = status.isTestingCapabilities
            _ = status.linkStatus
            if status.hasUnresolvedFormatPoke || status.isFormatPokeInFlight {
                unresolvedPokeIDs.insert(managed.cameraID)
            }
        }
        let startContext = GroupRecordCoordinator.buildContext(
            sessions: sessionsList,
            busyCameraIDs: restoringCameraIDs.union(unresolvedPokeIDs)
        )
        let stopContext = GroupRecordCoordinator.buildContext(
            sessions: sessionsList,
            busyCameraIDs: restoringCameraIDs,
            forStop: true
        )
        let startCount = GroupRecordCoordinator.makePlan(.start, context: startContext).targets.count
        let stopCount = GroupRecordCoordinator.makePlan(.stop, context: stopContext).targets.count
        return (startCount: startCount, stopCount: stopCount)
    }

    /// Number of configured cameras currently offline and idle (eligible for `connectAllOffline`).
    public var disconnectedCount: Int {
        allOrderedSessions.filter {
            let status = $0.presentation.rosterStatus.linkStatus
            return !status.isConnected
                && !status.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }.count
    }

    /// Number of connected verified cameras currently eligible for Start All.
    public var eligibleStartCount: Int { groupEligibility.startCount }

    /// Number of connected verified cameras currently eligible for Stop All.
    public var eligibleStopCount: Int { groupEligibility.stopCount }

    /// Updates and persists operator preferences, rolling back in-memory state on save failure.
    @discardableResult
    public func updatePreferences(_ mutate: (inout ControllerPreferences) -> Void) -> Bool {
        let previous = kit.preferences
        let previousBlockedIDs = kit.gpsCleanupBlockedTakeIDs
        var next = previous
        mutate(&next)
        next.normalize()
        kit.preferences = next

        let disablingGPSForActiveTake: ShowTakeSidecar? = {
            guard previous.locationTaggingEnabled && !next.locationTaggingEnabled,
                  let take = activeTake
            else { return nil }
            let hadLocationState = take.locationTaggingEnabled
                || take.startLocation != nil
                || !take.locationTrack.isEmpty
            return hadLocationState ? take : nil
        }()

        // Persist a provisional GPS-cleanup block atomically WITH the preference change so even if
        // both the sidecar rewrite AND any subsequent kit save fail, a restart still blocks export.
        // Never overwrite an already-unreadable sibling block file (preserve it for recovery).
        var wroteProvisionalSiblingBlock = false
        if let gpsTake = disablingGPSForActiveTake {
            var mergedBlocked = Set(kit.gpsCleanupBlockedTakeIDs)
            mergedBlocked.insert(gpsTake.id)
            kit.gpsCleanupBlockedTakeIDs = mergedBlocked.sorted { $0.uuidString < $1.uuidString }
            if !gpsCleanupStateUnreadable {
                do {
                    try persistence.saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs.union([gpsTake.id]))
                    wroteProvisionalSiblingBlock = true
                } catch {
                    gpsCleanupStateSaveFailed = true
                }
            }
        }

        guard persistKit() else {
            kit.preferences = previous
            kit.gpsCleanupBlockedTakeIDs = previousBlockedIDs
            if wroteProvisionalSiblingBlock && !gpsCleanupStateUnreadable {
                try? persistence.saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs)
            }
            return false
        }
        if previous.notificationLifespan != next.notificationLifespan {
            notifications.updateLifespan(next.notificationLifespan)
        }
        if previous.videoMetadata.output.offloadMode != next.videoMetadata.output.offloadMode {
            mediaOffload.syncFromPreferences(next.videoMetadata)
        }
        if previous.lowBatteryWarningPercent != next.lowBatteryWarningPercent
            || previous.lowBatteryCriticalPercent != next.lowBatteryCriticalPercent
        {
            cameraAlertTransitionTracker.rebaseBatteryLevels(snapshots: cameraAlertSnapshots)
            handleAlertTelemetryChanged()
        }
        if previous.locationTaggingEnabled != next.locationTaggingEnabled {
            locationEnabledAt = next.locationTaggingEnabled ? dateNow() : nil
            locationProvider.setEnabled(next.locationTaggingEnabled)
            syncLocationProviderTakeState()
            if !next.locationTaggingEnabled, let take = activeTake {
                // Immediately strip GPS from any in-flight take if the user disables location tagging.
                let sanitized = take.sanitizedForPrivacy(locationTaggingEnabled: false)
                activeTake = sanitized
                if disablingGPSForActiveTake != nil {
                    gpsCleanupBlockedTakeIDs.insert(sanitized.id)
                }
                guard persistActiveTake(includeRenderedExports: true) else {
                    if disablingGPSForActiveTake != nil {
                        markTakeBlockedForGPSCleanup(sanitized, underlyingError: lastError)
                    }
                    // Preserve the save/cleanup error so the operator knows stale GPS files remain.
                    return false
                }
                clearGPSCleanupBlock(for: sanitized.id)
            }
        }
        lastError = nil
        return true
    }

    /// Updates and persists `showTitle` off `@MainActor` via `StageCamPersistenceActor` (used by
    /// debounced `PreferencesView` edits so typing never stalls MainActor disk I/O).
    @discardableResult
    public func updateShowTitleAsync(_ title: String) async -> Bool {
        if let loadError = showKitLoadError {
            lastError = "\(loadError) Retry loading or explicitly reset Show Kit before saving changes."
            return false
        }
        var nextPrefs = kit.preferences
        nextPrefs.showTitle = title
        nextPrefs.normalize()
        guard nextPrefs.showTitle != kit.preferences.showTitle else { return true }

        let previousTitle = kit.preferences.showTitle
        kit.preferences.showTitle = nextPrefs.showTitle
        kitSaveRevision &+= 1
        let saveRevision = kitSaveRevision
        let kitSnapshot = kit
        do {
            try await persistenceActor.saveKit(kitSnapshot)
            // If another mutation ran concurrently while the off-main save was in flight,
            // converge on disk with the latest in-memory ShowKit snapshot.
            if kitSaveRevision != saveRevision, showKitLoadError == nil {
                try await persistenceActor.saveKit(kit)
            }
            lastError = nil
            return true
        } catch {
            if kitSaveRevision == saveRevision && kit.preferences.showTitle == nextPrefs.showTitle {
                kit.preferences.showTitle = previousTitle
            }
            lastError = "Failed to save show title: \(error.localizedDescription)"
            return false
        }
    }

    /// Propagates iOS scene background/foreground transitions to `LocationTaggingProvider` so GPS
    /// hardware stays stopped while idle/backgrounded and resumes cleanly for active takes.
    public func setAppInBackground(_ inBackground: Bool) {
        locationProvider.setAppInBackground(inBackground)
        locationTaggingStatus = locationProvider.status
    }

    private func syncLocationProviderTakeState() {
        let needsGPSForTake = kit.preferences.locationTaggingEnabled
            && activeTake != nil
            && activeTake?.stoppedAtUTC == nil
        locationProvider.setTakeActive(needsGPSForTake)
        locationTaggingStatus = locationProvider.status
    }

    /// True when any configured camera is currently confirmed recording, executing a command,
    /// connected with unresolved `.unknown` recording state, OR an unresolved (including
    /// disconnected) participant of the active take.
    private var hasAnyLiveRecordingSession: Bool {
        if let take = activeTake, take.stoppedAtUTC == nil,
           hasActiveOrUnresolvedTakeParticipant(in: take)
        {
            return true
        }
        return allOrderedSessions.contains {
            $0.telemetry.recording.isConfirmedRecording
                || $0.isCommandInFlight
                || ($0.linkStatus.isConnected && $0.telemetry.recording == .unknown)
        }
    }

    /// Retries loading `show-kit.json` after a startup load/decode failure, unlocking `persistKit()`
    /// and restoring saved camera sessions on success. Refuses to tear down live recording sessions.
    @discardableResult
    public func retryLoadShowKit() -> Bool {
        guard !hasAnyLiveRecordingSession else {
            lastError = "Stop active recordings before reloading the saved show kit."
            return false
        }
        do {
            let loaded = try persistence.load()
            replaceKitAndRebuildSessions(with: loaded)
            showKitLoadError = nil
            showKitCorruptBackupURL = nil
            restorePersistedGPSCleanupBlocks(from: loaded)
            lastError = nil
            activityLog.append("system", "reloaded show-kit.json (\(loaded.cameras.count) cameras)", severity: .info)
            return true
        } catch {
            showKitCorruptBackupURL = persistence.preserveCorruptBackup()
            let message: String
            if let backupURL = showKitCorruptBackupURL {
                message = "Could not load saved show kit: \(error.localizedDescription) (backup saved as \(backupURL.lastPathComponent))"
            } else {
                message = "Could not load saved show kit: \(error.localizedDescription)"
            }
            showKitLoadError = message
            lastError = message
            return false
        }
    }

    /// Explicitly resets an unreadable `show-kit.json` to an empty `ShowKit` ONLY after preserving
    /// and verifying a `.corrupt` backup matching the current on-disk file bytes. Refuses to
    /// overwrite the file if a current backup cannot be verified or if any camera is recording.
    @discardableResult
    public func resetShowKit() -> Bool {
        guard !hasAnyLiveRecordingSession else {
            lastError = "Stop active recordings before resetting the show kit."
            return false
        }
        // Always capture a fresh backup against the current on-disk contents (never trust a cached
        // startup backup URL if the file changed or the initial backup failed).
        let freshBackupURL = persistence.preserveCorruptBackup()
        if persistence.requiresCorruptBackupBeforeReset && freshBackupURL == nil {
            lastError = "Cannot reset show kit: failed to preserve a verified .corrupt backup of the current show-kit.json."
            return false
        }
        if let freshBackupURL {
            showKitCorruptBackupURL = freshBackupURL
        }
        var freshKit = ShowKit()
        if !gpsCleanupBlockedTakeIDs.isEmpty {
            freshKit.gpsCleanupBlockedTakeIDs = gpsCleanupBlockedTakeIDs.sorted { $0.uuidString < $1.uuidString }
        }
        // Fail closed when resetting from a corrupt kit if the sibling GPS-block file was unreadable:
        // keep `gpsCleanupStateUnreadable = true` so unsanitized GPS takes stay export-blocked.
        if showKitLoadError != nil {
            do {
                let siblingBlocked = try persistence.loadGPSCleanupBlockedTakeIDs()
                gpsCleanupBlockedTakeIDs.formUnion(siblingBlocked)
                if !gpsCleanupBlockedTakeIDs.isEmpty {
                    freshKit.gpsCleanupBlockedTakeIDs = gpsCleanupBlockedTakeIDs.sorted { $0.uuidString < $1.uuidString }
                }
            } catch {
                gpsCleanupStateUnreadable = true
            }
        }
        do {
            try persistence.save(freshKit)
        } catch {
            lastError = "Failed to reset show kit: \(error.localizedDescription)"
            return false
        }
        replaceKitAndRebuildSessions(with: freshKit)
        showKitLoadError = nil
        lastError = nil
        activityLog.append("system", "reset show-kit.json to empty kit after operator confirmation", severity: .warning)
        return true
    }

    private func restorePersistedGPSCleanupBlocks(from loadedKit: ShowKit) {
        for takeID in loadedKit.gpsCleanupBlockedTakeIDs {
            gpsCleanupBlockedTakeIDs.insert(takeID)
        }
        if !gpsCleanupBlockedTakeIDs.isEmpty && gpsCleanupError == nil {
            gpsCleanupError = "GPS cleanup is still pending for \(gpsCleanupBlockedTakeIDs.count) saved take\(gpsCleanupBlockedTakeIDs.count == 1 ? "" : "s"). Export is blocked until cleanup succeeds."
        }
    }

    private func replaceKitAndRebuildSessions(with nextKit: ShowKit) {
        pendingStopAllPlan = nil
        pendingStopAllPresenter = nil
        woodstockSoloCameraID = nil
        inlinePreviewEnabledIDs.removeAll()
        manuallyDismissedInlinePreviewIDs.removeAll()
        expandedInlinePreviewCameraID = nil
        for session in sessions.values {
            session.disconnect()
        }
        for session in phoneSessions.values {
            session.disconnect()
        }
        sessions.removeAll()
        phoneSessions.removeAll()

        kit = nextKit
        notifications.updateLifespan(nextKit.preferences.notificationLifespan)
        mediaOffload.syncFromPreferences(nextKit.preferences.videoMetadata)
        locationEnabledAt = nextKit.preferences.locationTaggingEnabled ? dateNow() : nil
        locationProvider.setEnabled(nextKit.preferences.locationTaggingEnabled)
        syncLocationProviderTakeState()

        for saved in nextKit.cameras {
            switch saved.family {
            case .djiStation:
                sessions[saved.id] = makeSession(for: saved)
            case .iPhoneCamera:
                if let phoneSession = makePhoneSession(for: saved) {
                    phoneSessions[saved.id] = phoneSession
                }
            default:
                break
            }
        }
        refreshLivePreviewPolicies()
        _ = reconcileGearInventory()
        virtualSwitcher?.reconcileCameras()
    }

    public func firmwareStatus(for session: DJIStationSession) -> FirmwareStatus {
        let status = session.presentation.rosterStatus
        return firmwareCatalog.status(
            forModel: status.modelName,
            reportedFirmware: status.firmware
        )
    }

    public func hasFirmwareChangedSinceTest(for session: DJIStationSession) -> Bool {
        FirmwareCatalog.hasDriftedSinceTest(
            reported: session.presentation.rosterStatus.firmware,
            tested: session.camera.firmwareWhenTested
        )
    }

    /// Resolves the unified `CameraFeatureProfile` for any camera in the show kit, layering live
    /// session probes when active or falling back cleanly to catalog + driver defaults when offline.
    public func featureProfile(for camera: KitCamera) -> CameraFeatureProfile {
        if let djiSession = sessions[camera.id] {
            return djiSession.featureProfile
        }
        if let phoneSession = phoneSessions[camera.id] {
            return phoneSession.featureProfile
        }
        return CameraFeatureProfile.resolve(camera: camera, catalog: cameraCatalog)
    }

    /// Resolves the unified `CameraFeatureProfile` for an owned Gear Inventory unit.
    /// Prefers live session telemetry when connected; when offline or telemetry firmware is absent,
    /// distinguishes Gear Inventory `lastSeenFirmware` from `verifiedFirmware` / `firmwareWhenTested`.
    public func featureProfile(for unit: OwnedCameraUnit) -> CameraFeatureProfile {
        if let djiSession = sessions[unit.id]
            ?? (unit.bleIdentifier.flatMap { ble in sessions.values.first(where: { $0.camera.bleIdentifier == ble }) })
        {
            if djiSession.linkStatus.isConnected, djiSession.telemetry.firmware != nil {
                return djiSession.featureProfile
            }
            let isConnected = djiSession.linkStatus.isConnected
            return CameraFeatureProfile.resolve(
                camera: djiSession.camera,
                catalog: cameraCatalog,
                driver: .dji(
                    model: djiSession.resolvedModel,
                    modelId: djiSession.camera.modelId,
                    captureProfile: djiSession.resolvedModel.captureProfile,
                    controlCapabilities: djiSession.controlCapabilities,
                    stealthCapability: djiSession.stealthCapability,
                    voiceControlCapability: djiSession.voiceControlCapability,
                    shotRecallCapability: djiSession.shotRecallCapability
                ),
                probe: CameraFeatureRuntimeProbe(
                    telemetryFirmware: isConnected ? djiSession.telemetry.firmware : nil,
                    lastSeenInventoryFirmware: unit.lastSeenFirmware,
                    captureContext: isConnected ? djiSession.opticalCaptureContext : OpticalCaptureContext(),
                    recordingState: isConnected ? djiSession.telemetry.recording : .unknown,
                    linkStatus: djiSession.linkStatus,
                    isInPlaybackMode: isConnected && (djiSession.isInPlaybackMode || djiSession.isPlaybackExitUncertain || djiSession.isMediaBrowseHoldingCamera),
                    reportedZoomFactor: isConnected ? djiSession.reportedZoomFactor : nil,
                    lastAcceptedZoomRequest: isConnected ? djiSession.lastAcceptedZoomRequest : nil
                )
            )
        }
        if let phoneSession = phoneSessions[unit.id] {
            if phoneSession.linkStatus.isConnected, phoneSession.telemetry.firmware != nil {
                return phoneSession.featureProfile
            }
            let isConnected = phoneSession.linkStatus.isConnected
            return CameraFeatureProfile.resolve(
                camera: phoneSession.camera,
                catalog: cameraCatalog,
                driver: .phoneNode(
                    platform: phoneSession.nodePlatform,
                    shotRecallCapability: phoneSession.shotRecallCapability
                ),
                probe: CameraFeatureRuntimeProbe(
                    telemetryFirmware: isConnected ? phoneSession.telemetry.firmware : nil,
                    lastSeenInventoryFirmware: unit.lastSeenFirmware,
                    recordingState: isConnected ? phoneSession.telemetry.recording : .unknown,
                    linkStatus: phoneSession.linkStatus,
                    reportedZoomFactor: (isConnected && phoneSession.activeLens != nil) ? phoneSession.currentZoomFactor : nil,
                    phoneLenses: (isConnected && !phoneSession.availableLenses.isEmpty) ? phoneSession.availableLenses : nil,
                    phonePlatform: isConnected ? phoneSession.nodePlatform : nil
                )
            )
        }
        if let entry = unit.catalogEntry(in: cameraCatalog) {
            return CameraFeatureProfile.resolve(
                catalogEntry: entry,
                lastSeenFirmware: unit.lastSeenFirmware,
                recordedFirmware: unit.verifiedFirmware
            )
        }
        return CameraFeatureProfile.unlisted(
            modelID: unit.catalogModelID,
            modelName: unit.resolvedModelName(in: cameraCatalog),
            lastSeenFirmware: unit.lastSeenFirmware,
            verifiedFirmware: unit.verifiedFirmware
        )
    }

    // MARK: - Owned-Unit Gear Inventory

    /// Returns `true` when `unit` corresponds to a camera currently in the active `ShowKit`,
    /// matching by unit UUID or shared Bluetooth peripheral identifier (same rules as reconciliation).
    public func isUnitInActiveKit(_ unit: OwnedCameraUnit) -> Bool {
        kit.cameras.contains { cam in
            cam.id == unit.id || (unit.bleIdentifier != nil && cam.bleIdentifier == unit.bleIdentifier)
        }
    }

    /// Retries loading persisted gear inventory after a load failure, unlocking writes on success.
    @discardableResult
    public func retryLoadGearInventory() -> Bool {
        do {
            let loaded = try gearInventoryStore.load()
            let reconciled = GearInventoryStore.reconcile(
                existing: loaded,
                kit: kit,
                healthSnapshots: cameraHealthSnapshots(),
                catalog: cameraCatalog,
                now: dateNow()
            )
            gearInventory = reconciled
            gearInventoryLoadError = nil
            if reconciled != loaded {
                return persistGearInventory()
            }
            lastError = nil
            return true
        } catch {
            let message = "Could not load gear inventory: \(error.localizedDescription)"
            gearInventoryLoadError = message
            lastError = message
            return false
        }
    }

    /// Explicitly resets the persisted gear inventory from the active `ShowKit` (operator recovery
    /// action after an unrecoverable corrupt file).
    @discardableResult
    public func resetGearInventoryFromActiveKit() -> Bool {
        let rebuilt = GearInventoryStore.reconcile(
            existing: GearInventory(),
            kit: kit,
            healthSnapshots: cameraHealthSnapshots(),
            catalog: cameraCatalog,
            now: dateNow()
        )
        let previous = gearInventory
        let previousLoadError = gearInventoryLoadError
        gearInventory = rebuilt
        gearInventoryLoadError = nil
        guard persistGearInventory() else {
            gearInventory = previous
            gearInventoryLoadError = previousLoadError
            return false
        }
        lastError = nil
        return true
    }

    /// Builds live `CameraHealth` snapshots from all active camera sessions.
    public func cameraHealthSnapshots() -> [CameraHealth] {
        let now = dateNow()
        return orderedSessions.map { session in
            CameraHealth.from(session: session, observedAt: now)
        }
    }

    /// Non-destructively reconciles `gearInventory` against `kit` and live `CameraHealth` snapshots.
    /// Never removes retired units or wipes operator-entered serials/notes.
    @discardableResult
    public func reconcileGearInventory(healthSnapshots: [CameraHealth]? = nil) -> Bool {
        let snapshots = healthSnapshots ?? cameraHealthSnapshots()
        let reconciled = GearInventoryStore.reconcile(
            existing: gearInventory,
            kit: kit,
            healthSnapshots: snapshots,
            catalog: cameraCatalog,
            now: dateNow()
        )
        guard reconciled != gearInventory else { return gearInventoryLoadError == nil }
        if gearInventoryLoadError != nil {
            // Keep in-memory state fresh without clobbering the unreadable on-disk file.
            gearInventory = reconciled
            return false
        }
        let previous = gearInventory
        gearInventory = reconciled
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        return true
    }

    /// Adds or replaces an owned camera unit in the persisted gear inventory.
    @discardableResult
    public func upsertOwnedUnit(_ unit: OwnedCameraUnit) -> Bool {
        let trimmedNickname = unit.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNickname.isEmpty else {
            lastError = "Camera unit nickname cannot be empty."
            return false
        }
        var cleaned = unit
        cleaned.nickname = trimmedNickname
        let previous = gearInventory
        if let idx = gearInventory.units.firstIndex(where: { $0.id == cleaned.id }) {
            gearInventory.units[idx] = cleaned
        } else {
            gearInventory.units.append(cleaned)
        }
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Updates operator-managed metadata for one owned camera unit.
    @discardableResult
    public func updateOwnedUnit(
        _ id: UUID,
        nickname: String,
        serialNumber: String?,
        macAddress: String?,
        notes: String,
        catalogModelID: String? = nil
    ) -> Bool {
        guard let idx = gearInventory.units.firstIndex(where: { $0.id == id }) else { return false }
        let trimmedNickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNickname.isEmpty else {
            lastError = "Camera unit nickname cannot be empty."
            return false
        }
        let previous = gearInventory
        var updated = gearInventory.units[idx]
        updated.nickname = trimmedNickname
        updated.serialNumber = OwnedCameraUnit.cleanOptionalText(serialNumber)
        updated.macAddress = OwnedCameraUnit.cleanOptionalText(macAddress)
        updated.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if let catalogModelID {
            let trimmedModel = catalogModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModel.isEmpty && trimmedModel != updated.catalogModelID {
                guard !isUnitInActiveKit(updated) else {
                    lastError = "Remove \(updated.nickname) from the active show kit before changing its camera model."
                    return false
                }
                updated.catalogModelID = trimmedModel
                if let entry = cameraCatalog.model(id: trimmedModel) {
                    updated.modelNameFallback = entry.modelName
                }
                // Changing hardware model invalidates prior body verification and firmware baselines.
                updated.verifiedCapabilities = [:]
                updated.verifiedAt = nil
                updated.verifiedFirmware = nil
                updated.lastSeenFirmware = nil
            }
        }
        gearInventory.units[idx] = updated
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Removes a retired camera unit from the persisted gear inventory.
    /// Refuses removal while the camera is still in the active `ShowKit` so reconciliation never
    /// silently recreates it without its serial number or notes.
    @discardableResult
    public func removeOwnedUnit(_ id: UUID) -> Bool {
        guard let unit = gearInventory.units.first(where: { $0.id == id }) else { return false }
        guard !isUnitInActiveKit(unit) else {
            lastError = "Remove \(unit.nickname) from the active show kit before retiring it from Gear Inventory."
            return false
        }
        let previous = gearInventory
        gearInventory.units.removeAll { $0.id == id }
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Explicit Start All across all eligible cameras via `OpenCineMulticam.RecordPlan.make(.eligibleSubset)`.
    /// Never toggles; never stops rolling cameras on partial failure.
    @discardableResult
    public func startAllEligible() async -> GroupRecordResult? {
        guard !isGroupCommandInFlight else { return nil }
        pendingStopAllPlan = nil
        pendingStopAllPresenter = nil
        isGroupCommandInFlight = true
        defer { isGroupCommandInFlight = false }
        lastError = nil
        // Hard safety rule: cancel any pending Direct SoftAP entry, current-Wi-Fi commissioning,
        // and wireless offload (waiting for playback exit) BEFORE transmitting Start All commands.
        activeRecordingPreparationCount += 1
        defer { activeRecordingPreparationCount = max(0, activeRecordingPreparationCount - 1) }
        await directSoftAP.cancelAndDrainPendingEntryForRecording()
        await currentWiFiCommissioning.cancelAndDrainForRecording()
        await mediaOffload.cancelAndDrainForRecording()

        let dispatchedAt = dateNow()
        let stopCountsAtDispatch = Dictionary(
            uniqueKeysWithValues: allOrderedSessions.map { ($0.cameraID, $0.confirmedStopCount) }
        )
        let result = await GroupRecordCoordinator.startAll(
            sessions: allGroupSessions,
            busyCameraIDs: restoringCameraIDs
        )
        let groupSeverity: ActivityLogSeverity = result.isFullSuccess
            ? .info
            : (result.failedCameraIDs.isEmpty ? .warning : .critical)
        let entryID = UUID()
        if !result.isFullSuccess {
            notifications.markEntryHandledByDedicatedBanner(entryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "group",
            "startAll targets=\(result.targetCount) confirmed=\(result.confirmedCameraIDs.count) failed=\(result.failedCameraIDs.count) skipped=\(result.exclusions.count) summary=\(result.summaryText)",
            severity: groupSeverity,
            id: entryID
        )
        lastGroupSummary = result.summaryText
        lastGroupOutcomeSucceeded = result.isFullSuccess
        lastGroupExclusions = result.exclusions
        groupOutcomeSequence &+= 1
        if result.isFullSuccess {
            notifications.post(
                category: "group",
                message: result.summaryText,
                severity: .info,
                logToStore: false
            )
        }
        if !result.confirmedCameraIDs.isEmpty {
            beginOrExtendTakeSidecar(
                confirmedStartIDs: Set(result.confirmedCameraIDs),
                anchoredStartUTC: dispatchedAt,
                hasKnownRecordingStart: true,
                stopCountsAtDispatch: stopCountsAtDispatch
            )
        }
        return result
    }

    /// Evaluates a Stop All plan for confirmation UI without transmitting any Stop command,
    /// binding presentation strictly to `presenter` so only one view owns the confirmation dialog.
    @discardableResult
    public func prepareStopAll(presenter: StopAllDialogPresenter = .controller) -> PendingGroupStopPlan? {
        guard !isGroupCommandInFlight else { return nil }
        let plan = GroupRecordCoordinator.prepareStopAll(
            sessions: allGroupSessions,
            busyCameraIDs: restoringCameraIDs
        )
        pendingStopAllPlan = plan
        pendingStopAllPresenter = plan != nil ? presenter : nil
        if plan == nil {
            let message = "No verified cameras confirmed recording to stop."
            lastGroupSummary = message
            lastGroupOutcomeSucceeded = false
            lastGroupExclusions = []
            groupOutcomeSequence &+= 1
            notifications.dismissInfoToast()
            let entryID = UUID()
            notifications.markEntryHandledByDedicatedBanner(entryID)
            activityLog.append("group", "prepareStopAll: \(message)", severity: .warning, id: entryID)
        }
        return plan
    }

    /// Returns `true` only for the single view currently owning `pendingStopAllPlan`.
    public func shouldPresentStopAllDialog(for presenter: StopAllDialogPresenter) -> Bool {
        pendingStopAllPlan != nil && pendingStopAllPresenter == presenter
    }

    /// Cancels `pendingStopAllPlan`. When `presenter` is specified, ignores dismissal callbacks
    /// from any non-owning view so hidden views can never cancel the active confirmation dialog.
    public func cancelStopAll(for presenter: StopAllDialogPresenter? = nil) {
        if let presenter, pendingStopAllPresenter != presenter {
            return
        }
        pendingStopAllPlan = nil
        pendingStopAllPresenter = nil
    }

    public func dismissGroupSummary() {
        lastGroupSummary = nil
        lastGroupOutcomeSucceeded = true
        lastGroupExclusions = []
    }

    public func dismissLastError() {
        lastError = nil
    }

    /// Revalidates `approvedPlan` (or `pendingStopAllPlan` when omitted) via `RecordPlan.isCurrent`
    /// and per-take tokens, then stops every confirmed target. Passing the plan captured synchronously
    /// in a confirmation button prevents SwiftUI's dismissal binding from racing the async Task.
    @discardableResult
    public func confirmStopAll(_ approvedPlan: PendingGroupStopPlan? = nil) async -> GroupRecordResult? {
        guard !isGroupCommandInFlight, let pending = approvedPlan ?? pendingStopAllPlan else { return nil }
        pendingStopAllPlan = nil
        pendingStopAllPresenter = nil
        isGroupCommandInFlight = true
        defer { isGroupCommandInFlight = false }
        lastError = nil

        guard let result = await GroupRecordCoordinator.confirmStopAll(
            pending,
            sessions: allGroupSessions,
            busyCameraIDs: restoringCameraIDs
        ) else {
            notifications.dismissInfoToast()
            let staleID = UUID()
            notifications.markEntryHandledByDedicatedBanner(staleID)
            activityLog.append(
                "group",
                "stopAll stale targets=\(pending.targetNames.joined(separator: ","))",
                severity: .warning,
                id: staleID
            )
            lastGroupSummary = "Cameras changed — review tiles and tap Stop All again."
            lastGroupOutcomeSucceeded = false
            lastGroupExclusions = []
            groupOutcomeSequence &+= 1
            return nil
        }
        let stopSeverity: ActivityLogSeverity = result.isFullSuccess
            ? .info
            : (result.failedCameraIDs.isEmpty ? .warning : .critical)
        let stopEntryID = UUID()
        if !result.isFullSuccess {
            notifications.markEntryHandledByDedicatedBanner(stopEntryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "group",
            "stopAll targets=\(result.targetCount) confirmed=\(result.confirmedCameraIDs.count) failed=\(result.failedCameraIDs.count) skipped=\(result.exclusions.count) summary=\(result.summaryText)",
            severity: stopSeverity,
            id: stopEntryID
        )
        lastGroupSummary = result.summaryText
        lastGroupOutcomeSucceeded = result.isFullSuccess
        lastGroupExclusions = result.exclusions
        groupOutcomeSequence &+= 1
        if result.isFullSuccess {
            notifications.post(
                category: "group",
                message: result.summaryText,
                severity: .info,
                logToStore: false
            )
        }
        if activeTake != nil {
            handleStopResultsForActiveTake(confirmedStopIDs: Set(result.confirmedCameraIDs))
        }
        return result
    }

    /// Single recording-aware candidate set shared by the cue pad indicator and saved `Slo-Mo` cue
    /// notes: includes ONLY live sessions confirmed recording right now with currently valid live
    /// frame-rate telemetry (never falls back to stale or invalidated take frame rates).
    private func activeRecordingCameraRecords() -> [TakeCameraRecord] {
        allOrderedSessions.compactMap { session -> TakeCameraRecord? in
            guard session.telemetry.recording.isConfirmedRecording else { return nil }
            return TakeCameraRecord(
                cameraID: session.cameraID,
                nickname: session.camera.nickname,
                role: session.camera.role,
                modelName: session.camera.modelName,
                frameRate: session.telemetry.frameRate,
                confirmedStart: true
            )
        }
    }

    /// Compact summary of actively recording high-speed slow-motion candidate cameras (e.g. 60/120 fps),
    /// or `nil` when no slow-motion candidate camera is currently recording this take.
    public var sloMoCandidateCameraSummary: String? {
        ShowTakeSidecar.sloMoCandidateSummary(in: activeRecordingCameraRecords())
    }

    /// Drops a live cue/chapter/ranged marker during the active take (or creates an ad-hoc take
    /// anchored to camera-reported elapsed recording time if cameras were started individually)
    /// and atomically updates `show-take.json` + `take.fcpxml`.
    @discardableResult
    public func addCueMarker(
        type: ShowCueType? = nil,
        label: String? = nil,
        note: String? = nil,
        window: ShowCueRangeWindow? = nil
    ) -> ShowCueMarker? {
        addCueMarkerWithOutcome(type: type, label: label, note: note, window: window)?.marker
    }

    /// Drops a live cue marker and returns both the created marker and whether atomic sidecar
    /// persistence succeeded so Controls and Woodstock HUD can warn immediately on write failures.
    @discardableResult
    public func addCueMarkerWithOutcome(
        type: ShowCueType? = nil,
        label: String? = nil,
        note: String? = nil,
        window: ShowCueRangeWindow? = nil
    ) -> ShowCueAddResult? {
        let nowDate = dateNow()
        // Reconcile participant recording epochs and unresolved disconnects before attaching any
        // cue so stopping/restarting an individual camera after Start All starts a fresh take
        // instead of attaching cues to the previous take.
        ensureActiveTakeForRollingCamerasIfNeeded()
        guard var take = activeTake, take.stoppedAtUTC == nil else { return nil }
        let resolvedType = type ?? .mark
        let nextTypeIndex = take.markers.filter { $0.effectiveCueType == resolvedType }.count + 1
        let trimmedLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmedLabel.isEmpty
            ? "\(resolvedType.defaultLabelPrefix) \(nextTypeIndex)"
            : trimmedLabel
        let elapsed = max(0, nowDate.timeIntervalSince(take.startedAtUTC))
        var resolvedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedNote?.isEmpty == true {
            resolvedNote = nil
        }
        if resolvedType == .sloMo,
           let sloMoCameras = ShowTakeSidecar.sloMoCandidateSummary(in: activeRecordingCameraRecords())
        {
            let retimeNote = "Retime: \(sloMoCameras)"
            if let existing = resolvedNote {
                resolvedNote = "\(existing) — \(retimeNote)"
            } else {
                resolvedNote = retimeNote
            }
        }
        let marker = ShowCueMarker.makeTyped(
            type: resolvedType,
            timestampUTC: nowDate,
            elapsedSeconds: elapsed,
            label: resolvedLabel,
            note: resolvedNote,
            window: window
        )
        take.markers.append(marker)
        activeTake = take
        let cuePayload = PhoneNodeCuePayload(from: marker)
        for phone in phoneSessions.values
            where phone.linkStatus.isConnected
                && phone.telemetry.recording.isConfirmedRecording
                && phone.remoteMetadataExtensionVersion != nil
                && isPhoneBoundParticipantInActiveTake(phone)
        {
            let expectedTakeID = activeTakeParticipantTokens[phone.cameraID]?.phoneTakeID ?? phone.activeTakeID
            Task { @MainActor [weak phone] in
                await phone?.sendLiveCue(cuePayload, expectedTakeID: expectedTakeID)
            }
        }
        let persisted = persistActiveTake()
        let saveError = persisted ? nil : lastError
        if !persisted {
            // Present cue-sidecar write failures via one shared pinned alert across Controls and Woodstock
            // (cleared automatically when a subsequent save succeeds) rather than duplicating `lastError`.
            lastError = nil
        }
        let rangeSuffix: String
        if let start = marker.rangeStartOffsetSeconds, let end = marker.rangeEndOffsetSeconds {
            rangeSuffix = String(format: " range=%.2fs..%.2fs", start, end)
        } else {
            rangeSuffix = ""
        }
        let markerEntryID = UUID()
        if !persisted {
            notifications.markEntryHandledByDedicatedBanner(markerEntryID)
        }
        let markerEntry = activityLog.append(
            "marker",
            "added type=\(resolvedType.rawValue) label=\(resolvedLabel) elapsed=\(String(format: "%.2fs", elapsed))\(rangeSuffix) persisted=\(persisted)",
            severity: persisted ? .info : .warning,
            id: markerEntryID
        )
        if !persisted {
            notifications.routeExistingEntry(
                markerEntry,
                detail: saveError ?? "Sidecar write failed",
                dedupeKey: "marker-save-failure"
            )
        }
        return ShowCueAddResult(
            marker: marker,
            persisted: persisted,
            errorMessage: saveError
        )
    }

    /// Updates a rolling DJI camera's elapsed-time high-water mark immediately from live telemetry
    /// before any disconnect or telemetry gap can clear its recording state. Retains any detected
    /// backward reset (`detectedElapsedReset = true`) until take reconciliation starts a new take.
    private func recordParticipantElapsedObserved(cameraID: UUID, elapsedSeconds: Int) {
        guard let take = activeTake, take.stoppedAtUTC == nil,
              let session = managedSession(for: cameraID),
              var token = activeTakeParticipantTokens[cameraID],
              session.sessionObjectID == token.sessionID,
              session.confirmedStopCount == token.confirmedStopCount
        else {
            return
        }
        if token.detectedElapsedReset {
            return
        }
        if let prevMax = token.maxObservedElapsedSeconds, elapsedSeconds + 2 < prevMax {
            // Retain the discontinuity so even if the new recording later exceeds `prevMax`
            // before the next cue arrives, it can never re-merge into the previous take.
            token.detectedElapsedReset = true
            activeTakeParticipantTokens[cameraID] = token
            return
        }
        if token.maxObservedElapsedSeconds.map({ elapsedSeconds > $0 }) ?? true {
            token.maxObservedElapsedSeconds = elapsedSeconds
            activeTakeParticipantTokens[cameraID] = token
        }
    }

    /// Unified continuity predicate for a rolling camera against its active-take participant token.
    /// Shared by participant reconciliation, newly-rolling classification, and finalization so
    /// elapsed-time resets and offline phone take-ID switches are classified identically everywhere.
    private func isParticipantContinuousInActiveTake(session: ManagedCameraSession) -> Bool {
        guard case .recording(let elapsedSec) = session.telemetry.recording else { return false }
        guard let token = activeTakeParticipantTokens[session.cameraID] else { return true }
        guard !token.detectedElapsedReset,
              session.sessionObjectID == token.sessionID,
              session.confirmedStopCount == token.confirmedStopCount
        else {
            return false
        }
        if let expectedTakeID = token.phoneTakeID,
           let liveTakeID = session.activeTakeID,
           liveTakeID != expectedTakeID
        {
            return false
        }
        if let elapsed = elapsedSec,
           let prevMax = token.maxObservedElapsedSeconds,
           elapsed + 2 < prevMax
        {
            return false
        }
        return true
    }

    /// Refreshes the observed elapsed-time high-water mark for EVERY active participant in `take`
    /// independently of short-circuiting searches so later cameras also track elapsed maxima.
    private func refreshActiveTakeElapsedHighWaterMarks(for take: ShowTakeSidecar) {
        for record in take.cameras where !record.confirmedStop {
            guard let session = managedSession(for: record.cameraID),
                  case .recording(let elapsedSec?) = session.telemetry.recording
            else {
                continue
            }
            recordParticipantElapsedObserved(cameraID: record.cameraID, elapsedSeconds: elapsedSec)
        }
    }

    /// Captures a participant's stop metadata at the exact moment it transitions to `.stopped`
    /// (without mutating `activeTake.cameras` mid-take so live Slo-Mo/historical records stay intact).
    private func recordParticipantStopSnapshotIfNeeded(for session: ManagedCameraSession) {
        guard let take = activeTake, take.stoppedAtUTC == nil else { return }
        guard take.cameras.contains(where: { $0.cameraID == session.cameraID }) else { return }
        guard activeTakeObservedStops[session.cameraID] == nil else { return }
        if let token = activeTakeParticipantTokens[session.cameraID],
           session.sessionObjectID == token.sessionID
        {
            // Only capture the first stop immediately following this take's start.
            guard session.confirmedStopCount <= token.confirmedStopCount + 1 else { return }
        }
        activeTakeObservedStops[session.cameraID] = ObservedTakeStopSnapshot(
            stoppedAtUTC: dateNow(),
            firmwareVersion: session.telemetry.firmware,
            timecodeAtStop: session.timecode
        )
    }

    /// Returns `true` when at least one camera that participated in `take` is still rolling in the
    /// same recording epoch OR remains unresolved (`.unknown`, including across unexpected Wi-Fi /
    /// TCP disconnects where the camera keeps rolling autonomously on stage).
    private func hasActiveOrUnresolvedTakeParticipant(
        in take: ShowTakeSidecar,
        confirmedStopIDs: Set<UUID> = [],
        excludingCameraIDs: Set<UUID> = []
    ) -> Bool {
        refreshActiveTakeElapsedHighWaterMarks(for: take)
        for record in take.cameras {
            if record.confirmedStop
                || confirmedStopIDs.contains(record.cameraID)
                || excludingCameraIDs.contains(record.cameraID)
            {
                continue
            }
            guard let session = managedSession(for: record.cameraID) else {
                continue
            }
            switch session.telemetry.recording {
            case .unknown:
                // Retain unresolved participants even when `linkStatus.isConnected == false`
                // (e.g. phone/DJI disconnect mid-take) until stop is actually confirmed.
                if let token = activeTakeParticipantTokens[record.cameraID] {
                    if session.sessionObjectID == token.sessionID
                        && session.confirmedStopCount == token.confirmedStopCount
                    {
                        return true
                    }
                } else {
                    return true
                }
            case .recording:
                if isParticipantContinuousInActiveTake(session: session) {
                    return true
                }
            case .stopped:
                continue
            }
        }
        return false
    }

    /// Detaches an already-finalized `activeTake` whose save failed so a brand-new live take can
    /// start without losing the unsaved finalized snapshot (which remains in `pendingFailedTakeSaves`).
    private func detachFinalizedActiveTakeForNextTakeIfNeeded() {
        guard let existing = activeTake, existing.stoppedAtUTC != nil else { return }
        if finalizeActiveTake() {
            return
        }
        upsertPendingFailedTakeSave(existing)
        activeTake = nil
        activeTakeGlobalOverrideAtStart = false
        activeTakeHasKnownRecordingStart = false
        activeTakeParticipantTokens.removeAll()
        activeTakeObservedStops.removeAll()
    }

    /// Ensures an active take sidecar is anchored to rolling cameras' elapsed recording time
    /// before a cue or live switcher/director cut calculates its timestamp:
    /// - Retains unresolved take participants across disconnects (`.unknown` even when offline).
    /// - Closes stale takes when all participants stopped (or stopped & restarted in a new epoch).
    /// - Extends an unbroken active take with any newly recording individual camera(s) while
    ///   preserving each camera's individual `startedAtUTC`.
    /// - Creates a fresh ad-hoc take anchored to the earliest rolling camera when `activeTake == nil`.
    private func ensureActiveTakeForRollingCamerasIfNeeded() {
        let rollingSessions = allOrderedSessions.filter { $0.telemetry.recording.isConfirmedRecording }
        let anyConnectedUnknown = allOrderedSessions.contains {
            $0.linkStatus.isConnected && $0.telemetry.recording == .unknown
        }
        let nowDate = dateNow()

        if let existing = activeTake {
            if existing.stoppedAtUTC != nil {
                if rollingSessions.isEmpty {
                    // Retry finalizing the already-stopped take if possible; do not open a new take.
                    _ = finalizeActiveTake()
                    return
                }
                detachFinalizedActiveTakeForNextTakeIfNeeded()
            } else {
                let hasUnresolvedOrActive = hasActiveOrUnresolvedTakeParticipant(in: existing)
                if rollingSessions.isEmpty {
                    if !anyConnectedUnknown && !hasUnresolvedOrActive {
                        _ = finalizeActiveTake()
                    }
                    return
                }
                // If every tracked participant stopped/restarted (new recordingEpoch or confirmedStopCount)
                // and no participant is unresolved across a disconnect (nor any connected camera unknown),
                // close the ended take before starting the new one.
                if !anyConnectedUnknown && !hasUnresolvedOrActive {
                    if !finalizeActiveTake() {
                        detachFinalizedActiveTakeForNextTakeIfNeeded()
                    }
                }
            }
        }

        if let existing = activeTake, existing.stoppedAtUTC == nil {
            // Extend active take with any individually started rolling camera not yet recorded as rolling.
            let newlyRolling = rollingSessions.filter { session in
                guard let record = existing.cameras.first(where: { $0.cameraID == session.cameraID }) else {
                    return true
                }
                // A camera already tracked as continuously rolling in this take is NOT newly rolling.
                if isParticipantContinuousInActiveTake(session: session) {
                    return false
                }
                return record.confirmedStop || !record.confirmedStart
            }
            if !newlyRolling.isEmpty {
                var perCameraStarts: [UUID: Date] = [:]
                for session in newlyRolling {
                    if case .recording(let sec?) = session.telemetry.recording {
                        perCameraStarts[session.cameraID] = nowDate.addingTimeInterval(-Double(max(0, sec)))
                    } else {
                        perCameraStarts[session.cameraID] = nowDate
                    }
                }
                beginOrExtendTakeSidecar(
                    confirmedStartIDs: Set(newlyRolling.map(\.cameraID)),
                    anchoredStartUTC: existing.startedAtUTC,
                    hasKnownRecordingStart: activeTakeHasKnownRecordingStart,
                    perCameraStartUTC: perCameraStarts
                )
            }
            return
        }

        guard !rollingSessions.isEmpty else { return }
        var perCameraStarts: [UUID: Date] = [:]
        var reportedElapsed: [Int] = []
        for session in rollingSessions {
            if case .recording(let sec?) = session.telemetry.recording {
                let safeSec = max(0, sec)
                reportedElapsed.append(safeSec)
                perCameraStarts[session.cameraID] = nowDate.addingTimeInterval(-Double(safeSec))
            } else {
                perCameraStarts[session.cameraID] = nowDate
            }
        }
        let maxElapsedSec = reportedElapsed.max() ?? 0
        let anchoredStart = nowDate.addingTimeInterval(-Double(maxElapsedSec))
        beginOrExtendTakeSidecar(
            confirmedStartIDs: Set(rollingSessions.map(\.cameraID)),
            anchoredStartUTC: anchoredStart,
            hasKnownRecordingStart: !reportedElapsed.isEmpty,
            perCameraStartUTC: perCameraStarts
        )
    }

    /// Appends a guardrailed `LiveDirectorCue` to the active take (creating an ad-hoc take sidecar
    /// if cameras are already rolling individually) and atomically updates `show-take.json` and
    /// `take.fcpxml`.
    @discardableResult
    public func recordLiveDirectorCue(_ cue: LiveDirectorCue) -> Bool {
        ensureActiveTakeForRollingCamerasIfNeeded()
        guard var take = activeTake, take.stoppedAtUTC == nil else {
            lastDirectorCuePersisted = false
            return false
        }
        var cues = take.directorCues ?? []
        cues.append(cue)
        take.directorCues = cues
        activeTake = take
        let persisted = persistActiveTake()
        lastDirectorCuePersisted = persisted
        return persisted
    }

    /// Removes a reverted `LiveDirectorCue` (for example after Virtual Live Switcher `UNDO`) from
    /// the active take and atomically rewrites `show-take.json` and `take.fcpxml`.
    @discardableResult
    public func removeLiveDirectorCue(id: UUID) -> Bool {
        // Never mutate a finalized snapshot retained for save retry.
        guard var take = activeTake, take.stoppedAtUTC == nil else {
            lastDirectorCuePersisted = false
            return false
        }
        var cues = take.directorCues ?? []
        let beforeCount = cues.count
        cues.removeAll { $0.id == id }
        guard cues.count != beforeCount else {
            lastDirectorCuePersisted = false
            return false
        }
        take.directorCues = cues.isEmpty ? nil : cues
        activeTake = take
        let persisted = persistActiveTake()
        lastDirectorCuePersisted = persisted
        return persisted
    }

    /// Updates per-camera stop records on the active take and finalizes it ONLY when no camera is
    /// still confirmed recording or in an unknown state.
    private func handleStopResultsForActiveTake(confirmedStopIDs: Set<UUID>) {
        // Never mutate an already-finalized snapshot retained for save retry.
        guard var take = activeTake, take.stoppedAtUTC == nil else { return }
        let stopDate = dateNow()
        for idx in take.cameras.indices {
            let camID = take.cameras[idx].cameraID
            let didConfirmStop = confirmedStopIDs.contains(camID)
                || managedSession(for: camID)?.telemetry.recording.isConfirmedStopped == true
            guard didConfirmStop else { continue }
            let wasAlreadyStopped = take.cameras[idx].stoppedAtUTC != nil
            if let priorStop = activeTakeObservedStops[camID], !wasAlreadyStopped {
                if let fw = priorStop.firmwareVersion {
                    take.cameras[idx].firmwareVersion = fw
                }
                take.cameras[idx].timecodeAtStop = priorStop.timecodeAtStop ?? take.cameras[idx].timecodeAtStop
                if priorStop.timecodeAtStop != nil {
                    take.cameras[idx].timecodeAtStopCapturedAtUTC = priorStop.stoppedAtUTC
                }
                take.cameras[idx].confirmedStop = true
                take.cameras[idx].stoppedAtUTC = priorStop.stoppedAtUTC
            } else {
                if let session = managedSession(for: camID) {
                    if let fw = session.telemetry.firmware {
                        take.cameras[idx].firmwareVersion = fw
                    }
                    if !wasAlreadyStopped || take.cameras[idx].timecodeAtStop == nil,
                       let liveTC = session.timecode
                    {
                        take.cameras[idx].timecodeAtStop = liveTC
                        take.cameras[idx].timecodeAtStopCapturedAtUTC = stopDate
                    }
                }
                take.cameras[idx].confirmedStop = true
                if take.cameras[idx].stoppedAtUTC == nil {
                    take.cameras[idx].stoppedAtUTC = stopDate
                }
            }
        }
        activeTake = take

        let anyStillRollingOrConnectedUnknown = allOrderedSessions.contains { session in
            session.telemetry.recording.isConfirmedRecording
                || (session.linkStatus.isConnected && session.telemetry.recording == .unknown)
        }
        let hasUnresolvedParticipant = hasActiveOrUnresolvedTakeParticipant(
            in: take,
            confirmedStopIDs: confirmedStopIDs
        )
        if anyStillRollingOrConnectedUnknown || hasUnresolvedParticipant {
            // Keep take open while any camera still records, refused Stop, or disconnected with
            // unknown recording state (may still be rolling on stage).
            _ = persistActiveTake()
        } else {
            _ = finalizeActiveTake(confirmedStopIDs: confirmedStopIDs)
        }
    }

    /// Finalizes the active take sidecar (called automatically when all cameras stop, or manually).
    /// Retains the exact final take snapshot in `activeTake` (and `pendingFailedTakeSaves`) until
    /// atomic JSON/GPX/FCPXML persistence succeeds; never clears `activeTake` before save succeeds.
    @discardableResult
    public func finalizeActiveTake(confirmedStopIDs: Set<UUID> = []) -> Bool {
        guard var take = activeTake else { return true }
        let alreadyStampedFinal = take.stoppedAtUTC != nil
        if !alreadyStampedFinal {
            // Freeze all stop-time metadata (timestamp, per-camera stop timecodes/firmware,
            // stop location, timecode drift) on the first finalization pass so later save retries
            // never pull in post-take metadata or overwrite a newer take's pre-roll jam baseline.
            let nowDate = dateNow()
            var observedStopTimes: [Date] = []
            var allCamerasStoppedEarlier = !take.cameras.isEmpty && confirmedStopIDs.isEmpty
            for idx in take.cameras.indices {
                let camID = take.cameras[idx].cameraID
                let wasAlreadyStopped = take.cameras[idx].stoppedAtUTC != nil
                if let priorStop = activeTakeObservedStops[camID], !wasAlreadyStopped {
                    // Prefer the observed stop snapshot captured when this camera stopped over any
                    // provisional or post-restart live telemetry.
                    if let fw = priorStop.firmwareVersion {
                        take.cameras[idx].firmwareVersion = fw
                    }
                    if let tc = priorStop.timecodeAtStop {
                        take.cameras[idx].timecodeAtStop = tc
                        take.cameras[idx].timecodeAtStopCapturedAtUTC = priorStop.stoppedAtUTC
                    }
                    take.cameras[idx].confirmedStop = true
                    take.cameras[idx].stoppedAtUTC = priorStop.stoppedAtUTC
                    observedStopTimes.append(priorStop.stoppedAtUTC)
                    continue
                }
                if let existingStop = take.cameras[idx].stoppedAtUTC {
                    observedStopTimes.append(existingStop)
                    continue
                }
                allCamerasStoppedEarlier = false
                if let session = managedSession(for: camID) {
                    let isInDifferentEpoch: Bool = {
                        guard let token = activeTakeParticipantTokens[camID] else { return false }
                        if session.sessionObjectID != token.sessionID { return true }
                        if session.telemetry.recording.isConfirmedRecording {
                            return !isParticipantContinuousInActiveTake(session: session)
                        }
                        return false
                    }()
                    if !isInDifferentEpoch {
                        if let fw = session.telemetry.firmware {
                            take.cameras[idx].firmwareVersion = fw
                        }
                        if take.cameras[idx].timecodeAtStop == nil,
                           let liveTC = session.timecode
                        {
                            take.cameras[idx].timecodeAtStop = liveTC
                            take.cameras[idx].timecodeAtStopCapturedAtUTC = nowDate
                        }
                    }
                }
                if confirmedStopIDs.contains(camID) || managedSession(for: camID)?.telemetry.recording.isConfirmedStopped == true {
                    take.cameras[idx].confirmedStop = true
                    if take.cameras[idx].stoppedAtUTC == nil {
                        take.cameras[idx].stoppedAtUTC = nowDate
                    }
                }
            }
            let stopDate: Date = if allCamerasStoppedEarlier, let latestPriorStop = observedStopTimes.max() {
                latestPriorStop
            } else {
                nowDate
            }
            take.stoppedAtUTC = stopDate
            // Exclude any GPS samples collected after the actual stop timestamp (e.g. between
            // individual stops and later reconciliation) from both show-take.json and track.gpx.
            if allCamerasStoppedEarlier {
                take.locationTrack.removeAll { $0.timestampUTC > stopDate }
                if let startLoc = take.startLocation, startLoc.timestampUTC > stopDate {
                    take.startLocation = take.locationTrack.first
                }
            }
            if let fix = freshOptInLocationSample(at: stopDate), fix.timestampUTC <= stopDate {
                take.appendLocation(fix)
            }
            if let drift = timecodeJam.evaluateTakeDrift(for: take, measuredAtUTC: stopDate) {
                take.timecodeDrift = drift
            }
            // Invalidate the pre-roll jam immediately when the take ends (independent of disk
            // persistence) so a failed save never leaks this take's baseline into the next take,
            // and a later save retry never invalidates a newer take's pre-roll jam.
            timecodeJam.invalidatePreRollJam()
        }
        let sanitizedTake = gpsCleanupBlockedTakeIDs.contains(take.id)
            ? take.sanitizedForPrivacy(locationTaggingEnabled: false)
            : take.sanitizedForPrivacy()
        // Persist BEFORE clearing `activeTake` so a disk failure retains the exact final snapshot.
        activeTake = sanitizedTake
        do {
            _ = try takeSidecars.save(sanitizedTake)
            activeTake = nil
            activeTakeGlobalOverrideAtStart = false
            activeTakeHasKnownRecordingStart = false
            activeTakeParticipantTokens.removeAll()
            activeTakeObservedStops.removeAll()
            pendingFailedTakeSaves.removeAll { $0.id == sanitizedTake.id }
            if !sanitizedTake.locationTaggingEnabled {
                clearGPSCleanupBlock(for: sanitizedTake.id)
            }
            recentTakes.removeAll { $0.id == sanitizedTake.id }
            recentTakes.insert(sanitizedTake, at: 0)
            if pendingFailedTakeSaves.isEmpty {
                takeSidecarSaveError = nil
                notifications.dismissPinnedAlerts(dedupeKey: "take-finalization-failure")
            }
            return true
        } catch {
            upsertPendingFailedTakeSave(sanitizedTake)
            let message = "Failed to save take sidecar: \(error.localizedDescription)"
            takeSidecarSaveError = message
            lastError = message
            let entryID = UUID()
            notifications.markEntryHandledByDedicatedBanner(entryID)
            let entry = activityLog.append(
                "take",
                "finalization save failed id=\(sanitizedTake.id.uuidString.prefix(8)) error=\(error.localizedDescription)",
                severity: .critical,
                id: entryID
            )
            notifications.routeExistingEntry(
                entry,
                detail: message,
                dedupeKey: "take-finalization-failure"
            )
            return false
        }
    }

    /// True when one or more finalized or GPS-sanitized takes (or GPS block state writes) failed
    /// to persist and await retry.
    public var hasPendingTakeSaveRetries: Bool {
        !pendingFailedTakeSaves.isEmpty
            || !gpsCleanupBlockedTakeIDs.isEmpty
            || gpsCleanupStateUnreadable
            || gpsCleanupStateSaveFailed
    }

    /// True when export for `takeID` is blocked because disabling GPS failed to rewrite sanitized files.
    public func isTakeExportBlockedForGPSCleanup(_ takeID: UUID) -> Bool {
        gpsCleanupBlockedTakeIDs.contains(takeID)
    }

    /// Retries persisting any unsaved finalized takes and/or failed GPS-sanitization rewrites.
    @discardableResult
    public func retryFailedTakeSaves() -> Bool {
        var allSucceeded = true
        var handledIDs = Set<UUID>()

        // If the sibling GPS cleanup state file was unreadable at startup, attempt to recover its
        // persisted block IDs before writing anything back so unknown blocked takes are never lost.
        if gpsCleanupStateUnreadable {
            do {
                let recovered = try persistence.loadGPSCleanupBlockedTakeIDs()
                gpsCleanupBlockedTakeIDs.formUnion(recovered)
                gpsCleanupStateUnreadable = false
            } catch {
                allSucceeded = false
                let msg = "Could not load GPS cleanup state (\(error.localizedDescription)). GPS take exports remain blocked."
                gpsCleanupError = msg
                lastError = msg
            }
        }

        if let active = activeTake {
            if active.stoppedAtUTC != nil {
                handledIDs.insert(active.id)
                if !finalizeActiveTake() {
                    allSucceeded = false
                }
            } else if gpsCleanupBlockedTakeIDs.contains(active.id) {
                handledIDs.insert(active.id)
                let sanitized = active.sanitizedForPrivacy(locationTaggingEnabled: false)
                activeTake = sanitized
                if persistActiveTake(includeRenderedExports: true) {
                    pendingFailedTakeSaves.removeAll { $0.id == sanitized.id }
                    clearGPSCleanupBlock(for: sanitized.id)
                } else {
                    markTakeBlockedForGPSCleanup(sanitized, underlyingError: lastError)
                    allSucceeded = false
                }
            }
        }

        let remainingPending = pendingFailedTakeSaves.filter { !handledIDs.contains($0.id) }
        for take in remainingPending {
            handledIDs.insert(take.id)
            let candidate = gpsCleanupBlockedTakeIDs.contains(take.id)
                ? take.sanitizedForPrivacy(locationTaggingEnabled: false)
                : take.sanitizedForPrivacy()
            do {
                _ = try takeSidecars.save(candidate)
                pendingFailedTakeSaves.removeAll { $0.id == candidate.id }
                recentTakes.removeAll { $0.id == candidate.id }
                recentTakes.insert(candidate, at: 0)
                if !candidate.locationTaggingEnabled {
                    clearGPSCleanupBlock(for: candidate.id)
                }
            } catch {
                allSucceeded = false
                let message = "Failed to save take sidecar: \(error.localizedDescription)"
                takeSidecarSaveError = message
                lastError = message
                if gpsCleanupBlockedTakeIDs.contains(candidate.id) {
                    markTakeBlockedForGPSCleanup(candidate, underlyingError: error.localizedDescription)
                }
            }
        }

        let remainingBlockedIDs = gpsCleanupBlockedTakeIDs.filter { !handledIDs.contains($0) }
        if !remainingBlockedIDs.isEmpty {
            let reloadedOnDisk = (try? takeSidecars.loadAll()) ?? []
            for blockedID in remainingBlockedIDs {
                // Fail closed: if a blocked sidecar is temporarily unreadable or missing from
                // `recentTakes`, NEVER clear its export block until a sanitized write or explicit
                // deletion succeeds.
                guard let candidate = recentTakes.first(where: { $0.id == blockedID })
                    ?? reloadedOnDisk.first(where: { $0.id == blockedID })
                else {
                    allSucceeded = false
                    let msg = "GPS cleanup still pending: saved sidecar could not be read for sanitization. Export remains blocked."
                    gpsCleanupError = msg
                    lastError = msg
                    continue
                }
                let sanitized = candidate.sanitizedForPrivacy(locationTaggingEnabled: false)
                do {
                    _ = try takeSidecars.save(sanitized)
                    recentTakes.removeAll { $0.id == sanitized.id }
                    recentTakes.insert(sanitized, at: 0)
                    clearGPSCleanupBlock(for: sanitized.id)
                } catch {
                    allSucceeded = false
                    markTakeBlockedForGPSCleanup(sanitized, underlyingError: error.localizedDescription)
                }
            }
        }

        if gpsCleanupStateSaveFailed && !gpsCleanupStateUnreadable {
            syncPersistedGPSCleanupBlocks()
            if gpsCleanupStateSaveFailed {
                allSucceeded = false
            }
        }

        if pendingFailedTakeSaves.isEmpty {
            takeSidecarSaveError = nil
            notifications.dismissPinnedAlerts(dedupeKey: "take-finalization-failure")
        }
        if gpsCleanupBlockedTakeIDs.isEmpty && !gpsCleanupStateUnreadable && !gpsCleanupStateSaveFailed {
            gpsCleanupError = nil
            notifications.dismissPinnedAlerts(dedupeKey: "gps-cleanup-failure")
        }
        if allSucceeded && showKitLoadError == nil && gearInventoryLoadError == nil {
            lastError = nil
        }
        return allSucceeded
    }

    /// Retries rewriting sanitized sidecar files for one GPS-blocked take (or all blocked takes when `nil`).
    @discardableResult
    public func retryGPSCleanup(for takeID: UUID? = nil) -> Bool {
        guard let takeID else {
            return retryFailedTakeSaves()
        }
        guard gpsCleanupBlockedTakeIDs.contains(takeID) else { return true }
        if let active = activeTake, active.id == takeID {
            let sanitized = active.sanitizedForPrivacy(locationTaggingEnabled: false)
            activeTake = sanitized
            if active.stoppedAtUTC != nil {
                return finalizeActiveTake()
            }
            guard persistActiveTake(includeRenderedExports: true) else {
                markTakeBlockedForGPSCleanup(sanitized, underlyingError: lastError)
                return false
            }
            pendingFailedTakeSaves.removeAll { $0.id == takeID }
            clearGPSCleanupBlock(for: takeID)
            if showKitLoadError == nil && gearInventoryLoadError == nil {
                lastError = nil
            }
            return true
        }
        let reloadedOnDisk = (try? takeSidecars.loadAll()) ?? []
        let source = pendingFailedTakeSaves.first(where: { $0.id == takeID })
            ?? recentTakes.first(where: { $0.id == takeID })
            ?? reloadedOnDisk.first(where: { $0.id == takeID })
        guard let source else {
            // Fail closed: never clear a GPS block when the sidecar could not be loaded/verified.
            let msg = "GPS cleanup still pending: saved sidecar could not be read for sanitization. Export remains blocked."
            gpsCleanupError = msg
            lastError = msg
            return false
        }
        let sanitized = source.sanitizedForPrivacy(locationTaggingEnabled: false)
        do {
            _ = try takeSidecars.save(sanitized)
            pendingFailedTakeSaves.removeAll { $0.id == takeID }
            recentTakes.removeAll { $0.id == takeID }
            recentTakes.insert(sanitized, at: 0)
            clearGPSCleanupBlock(for: takeID)
            if pendingFailedTakeSaves.isEmpty {
                takeSidecarSaveError = nil
                notifications.dismissPinnedAlerts(dedupeKey: "take-finalization-failure")
            }
            if showKitLoadError == nil && gearInventoryLoadError == nil {
                lastError = nil
            }
            return true
        } catch {
            markTakeBlockedForGPSCleanup(sanitized, underlyingError: error.localizedDescription)
            return false
        }
    }

    private func upsertPendingFailedTakeSave(_ take: ShowTakeSidecar) {
        if let idx = pendingFailedTakeSaves.firstIndex(where: { $0.id == take.id }) {
            pendingFailedTakeSaves[idx] = take
        } else {
            pendingFailedTakeSaves.insert(take, at: 0)
        }
    }

    private func markTakeBlockedForGPSCleanup(_ sanitizedTake: ShowTakeSidecar, underlyingError: String?) {
        gpsCleanupBlockedTakeIDs.insert(sanitizedTake.id)
        syncPersistedGPSCleanupBlocks()
        upsertPendingFailedTakeSave(sanitizedTake)
        let detail = underlyingError?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message: String
        if let detail, !detail.isEmpty {
            message = "GPS disabled, but failed to rewrite sanitized sidecar files (\(detail)). Export for this take is blocked until cleanup succeeds."
        } else {
            message = "GPS disabled, but failed to rewrite sanitized sidecar files. Export for this take is blocked until cleanup succeeds."
        }
        gpsCleanupError = message
        lastError = message
        let entryID = UUID()
        notifications.markEntryHandledByDedicatedBanner(entryID)
        let entry = activityLog.append(
            "privacy",
            "gps cleanup failed take=\(sanitizedTake.id.uuidString.prefix(8)) exportBlocked=true",
            severity: .critical,
            id: entryID
        )
        notifications.routeExistingEntry(
            entry,
            detail: message,
            dedupeKey: "gps-cleanup-failure"
        )
    }

    private func clearGPSCleanupBlock(for takeID: UUID) {
        let removed = gpsCleanupBlockedTakeIDs.remove(takeID) != nil
        if removed {
            syncPersistedGPSCleanupBlocks()
        }
        if gpsCleanupBlockedTakeIDs.isEmpty && !gpsCleanupStateUnreadable && !gpsCleanupStateSaveFailed {
            gpsCleanupError = nil
            notifications.dismissPinnedAlerts(dedupeKey: "gps-cleanup-failure")
        }
    }

    private func syncPersistedGPSCleanupBlocks() {
        // Never overwrite an unreadable sibling block file with a potentially incomplete in-memory set.
        if !gpsCleanupStateUnreadable {
            do {
                try persistence.saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs)
                gpsCleanupStateSaveFailed = false
            } catch {
                gpsCleanupStateSaveFailed = true
                let msg = "Failed to persist GPS cleanup block state (\(error.localizedDescription)). GPS exports remain blocked."
                gpsCleanupError = msg
                lastError = msg
            }
        }
        let sortedIDs = gpsCleanupBlockedTakeIDs.sorted { $0.uuidString < $1.uuidString }
        guard kit.gpsCleanupBlockedTakeIDs != sortedIDs else { return }
        let previous = kit.gpsCleanupBlockedTakeIDs
        kit.gpsCleanupBlockedTakeIDs = sortedIDs
        if showKitLoadError == nil {
            let saved = persistKit()
            if !saved {
                kit.gpsCleanupBlockedTakeIDs = previous
            }
        }
    }

    /// Starts a fresh show session (new `showID`, resets `nextTakeNumber` to 1, clears show-scoped
    /// camera aliases). Refuses while an active take or live recording is in progress.
    @discardableResult
    public func resetShowTakeNumbering() -> Bool {
        guard activeTake == nil && !hasAnyLiveRecordingSession else {
            lastError = "Stop active recordings before starting a new show numbering session."
            return false
        }
        if let loadError = showKitLoadError {
            lastError = "\(loadError) Retry loading or explicitly reset Show Kit before saving changes."
            return false
        }
        let previousShowID = kit.showID
        let previousNextTake = kit.nextTakeNumber
        let previousAliases = kit.cameraAliases
        kit.showID = UUID()
        kit.nextTakeNumber = 1
        kit.cameraAliases = [:]
        guard persistKit() else {
            kit.showID = previousShowID
            kit.nextTakeNumber = previousNextTake
            kit.cameraAliases = previousAliases
            return false
        }
        lastError = nil
        return true
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        guard !gpsCleanupBlockedTakeIDs.contains(take.id) else {
            return []
        }
        // Fail closed when `show-kit.json` or the sibling GPS cleanup block file could not load/save:
        // persisted GPS cleanup blocks could not be verified, so block GPS-tagged take exports.
        if (showKitLoadError != nil || gpsCleanupStateUnreadable || gpsCleanupStateSaveFailed),
           (take.locationTaggingEnabled || take.startLocation != nil || !take.locationTrack.isEmpty)
        {
            return []
        }
        let rawURLs = takeSidecars.exportURLs(for: take)
        let output = kit.preferences.videoMetadata.output
        let allowGPX = VideoMetadataEffectivePolicy.allowsGPXExport(
            take: take,
            currentLocationTaggingEnabled: kit.preferences.locationTaggingEnabled,
            currentPreferences: kit.preferences.videoMetadata
        )
        return rawURLs.filter { url in
            switch url.lastPathComponent {
            case "show-take.json":
                return output.exportJSON
            case "take.fcpxml":
                return output.exportFCPXML
            case "track.gpx":
                return allowGPX
            default:
                return true
            }
        }
    }

    public func deleteTake(_ take: ShowTakeSidecar) {
        do {
            try takeSidecars.delete(take)
            recentTakes.removeAll { $0.id == take.id }
            pendingFailedTakeSaves.removeAll { $0.id == take.id }
            if activeTake?.id == take.id && activeTake?.stoppedAtUTC != nil {
                // Drop matching finalized snapshot retained for save retry so a later retry or
                // new take start never recreates the deleted files.
                activeTake = nil
                activeTakeGlobalOverrideAtStart = false
                activeTakeHasKnownRecordingStart = false
                activeTakeParticipantTokens.removeAll()
                activeTakeObservedStops.removeAll()
            }
            clearGPSCleanupBlock(for: take.id)
            if pendingFailedTakeSaves.isEmpty {
                takeSidecarSaveError = nil
                notifications.dismissPinnedAlerts(dedupeKey: "take-finalization-failure")
            }
        } catch {
            lastError = "Failed to delete take sidecar: \(error.localizedDescription)"
        }
    }

    private func freshOptInLocationSample(at nowDate: Date) -> LocationSample? {
        guard kit.preferences.locationTaggingEnabled,
              let sample = locationProvider.latestSample
        else { return nil }
        guard LocationFixValidator.accepts(
            timestamp: sample.timestampUTC,
            horizontalAccuracyMeters: sample.horizontalAccuracyMeters,
            now: nowDate,
            enabledAt: locationEnabledAt
        ) else {
            return nil
        }
        return sample
    }

    /// Starts a new take sidecar or merges newly started cameras into the active take if an earlier
    /// camera is already rolling (e.g., partial Start All retry), preserving prior cues and timestamps.
    private func beginOrExtendTakeSidecar(
        confirmedStartIDs: Set<UUID>,
        anchoredStartUTC: Date,
        hasKnownRecordingStart: Bool = true,
        stopCountsAtDispatch: [UUID: UInt64] = [:],
        perCameraStartUTC: [UUID: Date] = [:]
    ) {
        if var existing = activeTake {
            if existing.stoppedAtUTC != nil {
                detachFinalizedActiveTakeForNextTakeIfNeeded()
            } else {
                let previousCameraStillActive = hasActiveOrUnresolvedTakeParticipant(
                    in: existing,
                    excludingCameraIDs: confirmedStartIDs
                )
                if previousCameraStillActive {
                    let existingTimerValid = currentTakeStartUTCForActiveRecording != nil
                    if !existingTimerValid {
                        activeTakeHasKnownRecordingStart = false
                    }
                    let tcSampledAt = dateNow()
                    for session in allOrderedSessions where confirmedStartIDs.contains(session.cameraID) {
                        let expectedStops = stopCountsAtDispatch[session.cameraID] ?? session.confirmedStopCount
                        if session.telemetry.recording.isConfirmedRecording && session.confirmedStopCount == expectedStops {
                            let initialElapsed: Int? = if case .recording(let sec) = session.telemetry.recording { sec } else { nil }
                            activeTakeParticipantTokens[session.cameraID] = ActiveTakeParticipantToken(
                                sessionID: session.sessionObjectID,
                                recordingEpoch: session.recordingEpoch,
                                confirmedStopCount: expectedStops,
                                phoneTakeID: session.activeTakeID,
                                maxObservedElapsedSeconds: initialElapsed
                            )
                        }
                        let camStartUTC = perCameraStartUTC[session.cameraID] ?? anchoredStartUTC
                        // Clear any prior stop snapshot/timecode when this camera rejoins the take
                        // so its next stop captures a fresh timestamp >= its new start timestamp.
                        activeTakeObservedStops.removeValue(forKey: session.cameraID)
                        let previousAliasCount = kit.cameraAliases.count
                        let resolvedAlias = ShowCameraAliasGenerator.resolveOrAssign(
                            for: session.cameraID,
                            in: &kit.cameraAliases
                        )
                        if kit.cameraAliases.count != previousAliasCount && showKitLoadError == nil {
                            kitSaveRevision &+= 1
                            try? persistence.save(kit)
                        }
                        if let idx = existing.cameras.firstIndex(where: { $0.cameraID == session.cameraID }) {
                            existing.cameras[idx].confirmedStart = true
                            existing.cameras[idx].startedAtUTC = camStartUTC
                            existing.cameras[idx].confirmedStop = false
                            existing.cameras[idx].stoppedAtUTC = nil
                            existing.cameras[idx].frameRate = session.telemetry.frameRate
                            existing.cameras[idx].mixedFrameRateOverride = session.camera.allowMixedFrameRateOverride
                            existing.cameras[idx].timecodeAtStart = session.timecode
                            existing.cameras[idx].timecodeAtStartCapturedAtUTC = session.timecode != nil ? tcSampledAt : nil
                            existing.cameras[idx].timecodeAtStop = nil
                            existing.cameras[idx].timecodeAtStopCapturedAtUTC = nil
                            if existing.cameras[idx].cameraAlias == nil {
                                existing.cameras[idx].cameraAlias = resolvedAlias
                            }
                        } else {
                            existing.cameras.append(
                                TakeCameraRecord(
                                    cameraID: session.cameraID,
                                    nickname: session.camera.nickname,
                                    role: session.camera.role,
                                    modelName: session.camera.modelName,
                                    firmwareVersion: session.telemetry.firmware ?? session.camera.firmwareWhenTested,
                                    frameRate: session.telemetry.frameRate,
                                    mixedFrameRateOverride: session.camera.allowMixedFrameRateOverride,
                                    timecodeAtStart: session.timecode,
                                    timecodeAtStartCapturedAtUTC: session.timecode != nil ? tcSampledAt : nil,
                                    startedAtUTC: camStartUTC,
                                    confirmedStart: true,
                                    cameraAlias: resolvedAlias
                                )
                            )
                        }
                    }
                    let takeAudit = FrameRateAudit.evaluate(
                        samples: existing.cameras.map { record in
                            FrameRateCameraSample(
                                cameraID: record.cameraID,
                                nickname: record.nickname,
                                fps: record.frameRate,
                                isConnected: true,
                                isOverrideAllowed: record.mixedFrameRateOverride
                            )
                        },
                        globalOverrideEnabled: activeTakeGlobalOverrideAtStart || kit.preferences.allowMixedFrameRates
                    )
                    existing.frameRateAuditStatus = takeAudit.sidecarStatusTag
                    existing.mixedFrameRateOverrideActive = takeAudit.isOverrideActive
                    activeTake = existing
                    _ = persistActiveTake()
                    relayTakeContextToPhoneNodes(for: existing, cameraIDs: confirmedStartIDs)
                    return
                } else {
                    if !finalizeActiveTake() {
                        detachFinalizedActiveTakeForNextTakeIfNeeded()
                    }
                }
            }
        }

        let optIn = kit.preferences.locationTaggingEnabled
        let initialLocation = freshOptInLocationSample(at: anchoredStartUTC)
        let tcSampledAt = dateNow()
        activeTakeGlobalOverrideAtStart = kit.preferences.allowMixedFrameRates
        activeTakeHasKnownRecordingStart = hasKnownRecordingStart
        activeTakeParticipantTokens.removeAll()
        activeTakeObservedStops.removeAll()
        liveDirector.clearCueLog()
        virtualSwitcher.resetHistoryForNewTake()
        let participatingSessions = allOrderedSessions.filter {
            confirmedStartIDs.contains($0.cameraID) || $0.telemetry.recording.isConfirmedRecording
        }
        // Ensure a stable showID, monotonic persistent takeNumber, and stable show-scoped camera aliases.
        let activeShowID: UUID
        if let existingShowID = kit.showID {
            activeShowID = existingShowID
        } else {
            activeShowID = UUID()
            kit.showID = activeShowID
        }
        let maxExistingTakeForShow = recentTakes
            .filter { $0.showID == activeShowID }
            .compactMap(\.takeNumber)
            .max() ?? 0
        let assignedTakeNumber = max(1, max(kit.nextTakeNumber, maxExistingTakeForShow + 1))
        kit.nextTakeNumber = assignedTakeNumber + 1
        var aliasesByCameraID: [UUID: String] = [:]
        for session in participatingSessions {
            aliasesByCameraID[session.cameraID] = ShowCameraAliasGenerator.resolveOrAssign(
                for: session.cameraID,
                in: &kit.cameraAliases
            )
            let expectedStops = stopCountsAtDispatch[session.cameraID] ?? session.confirmedStopCount
            if session.telemetry.recording.isConfirmedRecording && session.confirmedStopCount == expectedStops {
                let initialElapsed: Int? = if case .recording(let sec) = session.telemetry.recording { sec } else { nil }
                activeTakeParticipantTokens[session.cameraID] = ActiveTakeParticipantToken(
                    sessionID: session.sessionObjectID,
                    recordingEpoch: session.recordingEpoch,
                    confirmedStopCount: expectedStops,
                    phoneTakeID: session.activeTakeID,
                    maxObservedElapsedSeconds: initialElapsed
                )
            }
        }
        if showKitLoadError == nil {
            kitSaveRevision &+= 1
            try? persistence.save(kit)
        }
        let cameraRecords: [TakeCameraRecord] = participatingSessions
            .map { session in
                TakeCameraRecord(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    role: session.camera.role,
                    modelName: session.camera.modelName,
                    firmwareVersion: session.telemetry.firmware ?? session.camera.firmwareWhenTested,
                    frameRate: session.telemetry.frameRate,
                    mixedFrameRateOverride: session.camera.allowMixedFrameRateOverride,
                    timecodeAtStart: session.timecode,
                    timecodeAtStartCapturedAtUTC: session.timecode != nil ? tcSampledAt : nil,
                    startedAtUTC: perCameraStartUTC[session.cameraID] ?? anchoredStartUTC,
                    confirmedStart: confirmedStartIDs.contains(session.cameraID) || session.telemetry.recording.isConfirmedRecording,
                    cameraAlias: aliasesByCameraID[session.cameraID]
                )
            }
        let takeAudit = FrameRateAudit.evaluate(
            samples: cameraRecords.map { record in
                FrameRateCameraSample(
                    cameraID: record.cameraID,
                    nickname: record.nickname,
                    fps: record.frameRate,
                    isConnected: true,
                    isOverrideAllowed: record.mixedFrameRateOverride
                )
            },
            globalOverrideEnabled: kit.preferences.allowMixedFrameRates
        )
        let policySnapshot = TakeMetadataPolicySnapshot.capture(
            from: kit.preferences,
            at: anchoredStartUTC
        )
        let take = ShowTakeSidecar(
            showTitle: kit.preferences.showTitle,
            startedAtUTC: anchoredStartUTC,
            locationTaggingEnabled: optIn,
            startLocation: initialLocation,
            locationTrack: initialLocation.map { [$0] } ?? [],
            cameras: cameraRecords,
            markers: [],
            frameRateAuditStatus: takeAudit.sidecarStatusTag,
            mixedFrameRateOverrideActive: takeAudit.isOverrideActive,
            timecodeJam: timecodeJam.activePreRollJamRecord,
            showID: activeShowID,
            takeNumber: assignedTakeNumber,
            scene: kit.preferences.videoMetadata.trimmedScene,
            metadataPolicy: policySnapshot
        )
        activeTake = take
        _ = persistActiveTake()
        relayTakeContextToPhoneNodes(for: take)
    }

    private func makePhoneTakeContext(for camera: KitCamera, activeTake take: ShowTakeSidecar?) -> PhoneNodeTakeContext {
        let openTake = (take?.stoppedAtUTC == nil) ? take : nil
        let showID = openTake?.showID ?? kit.showID
        let showTitle = openTake?.showTitle ?? kit.preferences.showTitle
        // Only supply an authoritative assigned `takeNumber` from an open take so individual
        // starts never reuse an unreserved `nextTakeNumber` (synced via `syncTakeContext` once assigned).
        let takeNumber = openTake?.takeNumber
        let scene = openTake?.scene ?? kit.preferences.videoMetadata.trimmedScene
        let alias = openTake?.cameras.first(where: { $0.cameraID == camera.id })?.cameraAlias
            ?? kit.cameraAliases[camera.id]
        let policy = openTake?.metadataPolicy
            ?? TakeMetadataPolicySnapshot.capture(from: kit.preferences, at: dateNow())
        return PhoneNodeTakeContext(
            showID: showID,
            showTitle: showTitle,
            takeNumber: takeNumber,
            scene: scene,
            cameraAlias: alias,
            cameraNickname: camera.nickname,
            cameraRole: camera.role,
            takeStartedAtUTC: openTake?.startedAtUTC,
            metadataPolicy: policy
        )
    }

    /// Requires a stored participant token for `phone` AND continuity in the active take so an
    /// independently rolling phone connecting mid-show never receives another take's identity or cues.
    private func isPhoneBoundParticipantInActiveTake(_ phone: PhoneCameraSession) -> Bool {
        guard let token = activeTakeParticipantTokens[phone.cameraID] else { return false }
        if let expected = token.phoneTakeID, let live = phone.activeTakeID, expected != live {
            return false
        }
        return isParticipantContinuousInActiveTake(session: .phone(phone))
    }

    private func relayTakeContextToPhoneNodes(
        for take: ShowTakeSidecar,
        cameraIDs: Set<UUID>? = nil
    ) {
        guard take.stoppedAtUTC == nil else { return }
        let cues = take.markers.map(PhoneNodeCuePayload.init(from:))
        for phone in phoneSessions.values {
            if let cameraIDs, !cameraIDs.contains(phone.cameraID) { continue }
            guard phone.linkStatus.isConnected,
                  phone.remoteMetadataExtensionVersion != nil,
                  isPhoneBoundParticipantInActiveTake(phone)
            else { continue }
            let expectedTakeID = activeTakeParticipantTokens[phone.cameraID]?.phoneTakeID ?? phone.activeTakeID
            let context = makePhoneTakeContext(for: phone.camera, activeTake: take)
            Task { @MainActor [weak phone] in
                await phone?.syncTakeContextAndCues(context, cues: cues, expectedTakeID: expectedTakeID)
            }
        }
    }

    private func recordLocationSample(_ sample: LocationSample) {
        // Freeze finalized take snapshots awaiting save retry: never append GPS samples after Stop.
        guard kit.preferences.locationTaggingEnabled,
              _activeTake != nil,
              _activeTake?.stoppedAtUTC == nil
        else { return }
        guard LocationFixValidator.accepts(
            timestamp: sample.timestampUTC,
            horizontalAccuracyMeters: sample.horizontalAccuracyMeters,
            now: dateNow(),
            enabledAt: locationEnabledAt
        ) else {
            return
        }
        // Mutate `_activeTake` directly in place to avoid Copy-on-Write duplication of
        // `locationTrack` on every 1 Hz GPS tick; publish an `@Observable` notification only when
        // the first fix populates `startLocation`.
        let hadStartLocation = _activeTake?.startLocation != nil
        if hadStartLocation {
            _activeTake?.appendLocation(sample)
        } else {
            withMutation(keyPath: \.activeTake) {
                _activeTake?.appendLocation(sample)
            }
        }
    }

    @discardableResult
    private func persistActiveTake(includeRenderedExports: Bool = false) -> Bool {
        guard let take = activeTake else { return true }
        do {
            if includeRenderedExports {
                _ = try takeSidecars.save(take)
            } else {
                _ = try takeSidecars.saveManifestOnly(take)
            }
            if let idx = recentTakes.firstIndex(where: { $0.id == take.id }) {
                recentTakes[idx] = take
            } else {
                recentTakes.insert(take, at: 0)
            }
            if !take.locationTaggingEnabled {
                pendingFailedTakeSaves.removeAll { $0.id == take.id }
                clearGPSCleanupBlock(for: take.id)
                if pendingFailedTakeSaves.isEmpty {
                    takeSidecarSaveError = nil
                    notifications.dismissPinnedAlerts(dedupeKey: "take-finalization-failure")
                }
            }
            notifications.dismissPinnedAlerts(dedupeKey: "marker-save-failure")
            return true
        } catch {
            lastError = "Failed to save active take sidecar: \(error.localizedDescription)"
            return false
        }
    }

    public func refreshLocalStationIP() {
        let current = transport.localStationAddress()
        if current != localStationIP {
            localStationIP = current
        }
    }

    /// Reads the stored `SHOW` Wi-Fi password from Keychain, propagating Keychain errors instead of
    /// silently collapsing them to an empty string.
    public func loadShowNetworkPassword() throws -> String? {
        try secrets.readSecret(account: Self.showPasswordAccount)
    }

    /// Reads the stored `SHOW` Wi-Fi password off `@MainActor` through `StageCamPersistenceActor`.
    public func loadShowNetworkPasswordAsync() async throws -> String? {
        try await persistenceActor.readSecret(account: Self.showPasswordAccount)
    }

    /// Saves `ssid` to the kit JSON and updates the Keychain password when `password` is non-nil.
    /// Passing `password: nil` leaves any existing Keychain entry untouched.
    @discardableResult
    public func saveShowNetwork(ssid: String, password: String?) -> Bool {
        if let loadError = showKitLoadError {
            lastError = "\(loadError) Retry loading or explicitly reset Show Kit before saving changes."
            return false
        }
        let trimmed = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Show network SSID cannot be empty."
            return false
        }
        var nextKit = kit
        nextKit.showNetworkSSID = trimmed
        do {
            // Write Keychain first so a Keychain failure never leaves show-kit.json diverged.
            if let password {
                if password.isEmpty {
                    try secrets.deleteSecret(account: Self.showPasswordAccount)
                } else {
                    try secrets.writeSecret(password, account: Self.showPasswordAccount)
                }
            }
            try persistence.save(nextKit)
            kit = nextKit
            lastError = nil
            return true
        } catch {
            lastError = "Failed to save show network settings: \(error.localizedDescription)"
            return false
        }
    }

    public func startBLEScan() {
        stopBLEScan()
        discoveredCameras.removeAll()
        lastError = nil
        isScanningBLE = true
        let stream = transport.scanBLE()
        bleScanTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .discovered(let found):
                    if let idx = self.discoveredCameras.firstIndex(where: { $0.id == found.id }) {
                        self.discoveredCameras[idx] = found
                    } else {
                        self.discoveredCameras.append(found)
                    }
                case .unavailable(let reason):
                    self.lastError = reason
                }
            }
            self?.isScanningBLE = false
        }
    }

    public func stopBLEScan() {
        bleScanTask?.cancel()
        bleScanTask = nil
        transport.stopBLEScan()
        isScanningBLE = false
    }

    /// Result of adding a camera, separating kit save from immediate LAN connection outcome.
    public struct AddCameraOutcome: Equatable, Sendable {
        public let camera: KitCamera
        public let connected: Bool
    }

    /// Commissions a discovered DJI camera onto the `SHOW` network over BLE, verifies its `07/07`
    /// LAN identity on the subnet (excluding sibling hosts), saves/upserts it in the kit, and
    /// connects its datalink.
    @discardableResult
    public func addCameraByCommissioning(
        _ discovered: DJIDiscoveredCamera,
        nickname: String,
        role: String
    ) async -> AddCameraOutcome? {
        guard !isCommissioning else {
            lastError = "A camera commissioning operation is already in progress."
            return nil
        }
        guard !directSoftAP.isDirectModeActive && !directSoftAP.state.isBusy else {
            lastError = "Disconnect Direct Camera Wi-Fi before commissioning cameras onto \(kit.showNetworkSSID)."
            return nil
        }

        stopBLEScan()
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Pairing with \(discovered.name) over Bluetooth — tap Accept on the camera screen if prompted…"
        defer { commissioningStatus = nil }

        let ssid = kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            lastError = "Configure your Show Wi-Fi network name (SSID) first."
            return nil
        }
        do {
            _ = try loadShowNetworkPassword()
        } catch {
            lastError = "Could not read show network password from Keychain: \(error.localizedDescription)"
            return nil
        }

        let existingMatch = kit.cameras.first(where: { $0.bleIdentifier == discovered.id })
        if let existingMatch, restoringCameraIDs.contains(existingMatch.id) {
            lastError = "\(existingMatch.nickname) is currently restoring its Wi-Fi AP."
            return nil
        }
        if let existingMatch, let existingSession = sessions[existingMatch.id] {
            if existingSession.telemetry.recording.isConfirmedRecording {
                lastError = "\(existingMatch.nickname) is currently recording. Stop recording before re-joining it over Bluetooth."
                return nil
            }
            if existingSession.linkStatus.isConnected || existingSession.linkStatus.isAttemptingConnection {
                lastError = "\(existingMatch.nickname) is already connected on \(kit.showNetworkSSID)."
                return nil
            }
        }
        do {
            let result = try await bluetoothGate.withExclusiveAccess(
                onWaiting: { [weak self] in
                    self?.commissioningStatus = "Waiting for Bluetooth…"
                },
                operation: {
                    guard !self.directSoftAP.isDirectModeActive && !self.directSoftAP.state.isBusy else {
                        throw DirectSoftAPError.stationCommissioningForbiddenInDirectMode
                    }
                    let freshSSID = self.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !freshSSID.isEmpty else {
                        throw DJIStationError.noLocalStationNetwork
                    }
                    let freshPassword = try self.loadShowNetworkPassword() ?? ""
                    let freshExcluded = self.claimedHosts(excludingCameraID: existingMatch?.id)
                    self.commissioningStatus = "Pairing with \(discovered.name) over Bluetooth — tap Accept on the camera screen if prompted…"
                    return try await self.transport.commissionToStation(
                        camera: discovered,
                        ssid: freshSSID,
                        password: freshPassword,
                        excludingHosts: freshExcluded,
                        progress: { [weak self] step in
                            self?.commissioningStatus = step
                        }
                    )
                }
            )

            let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)

            var saved: KitCamera
            if var existing = existingMatch {
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.modelName = discovered.modelName
                existing.modelId = discovered.modelId ?? existing.modelId
                existing.bleAdvertisedName = discovered.name
                existing.stationIdentity = result.stationIdentity
                existing.lastKnownHost = result.verifiedHost ?? existing.lastKnownHost
                existing.capabilities[.discover] = .confirmed
                existing.capabilities[.pair] = .confirmed
                if result.verifiedHost != nil {
                    existing.capabilities[.joinShowNetwork] = .confirmed
                }
                saved = existing
            } else {
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? discovered.modelName : cleanName,
                    role: cleanRole,
                    family: .djiStation,
                    modelName: discovered.modelName,
                    modelId: discovered.modelId,
                    bleIdentifier: discovered.id,
                    bleAdvertisedName: discovered.name,
                    stationIdentity: result.stationIdentity,
                    lastKnownHost: result.verifiedHost,
                    capabilities: [
                        .discover: .confirmed,
                        .pair: .confirmed,
                        .joinShowNetwork: result.verifiedHost != nil ? .confirmed : .unknown,
                    ]
                )
            }

            upsertCamera(saved, replaceSession: existingMatch != nil)
            if let postJoinError = result.postJoinLANError {
                lastError = postJoinError.localizedDescription
                let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
                return AddCameraOutcome(camera: finalCamera, connected: false)
            }
            if let session = sessions[saved.id] {
                // Initial commissioning just ran BLE join; never trigger a second BLE join if LAN lags.
                await session.connect(explicitHost: result.verifiedHost, allowBLEFallback: false)
                let connected = session.linkStatus.isConnected
                if !connected, let err = session.lastError {
                    lastError = err
                }
                let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
                return AddCameraOutcome(camera: finalCamera, connected: connected)
            }
            return AddCameraOutcome(camera: saved, connected: false)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Manual IP fallback when a camera is already on `SHOW` or subnet discovery is unavailable.
    @discardableResult
    public func addCameraByManualIP(
        host: String,
        nickname: String,
        role: String,
        modelName: String = "Osmo Pocket 4 Pro"
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidIPv4(trimmedHost) else {
            lastError = DJIStationError.invalidHost(trimmedHost).localizedDescription
            return nil
        }
        stopBLEScan()
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(trimmedHost)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingMatch = kit.cameras.first(where: {
            $0.family == .djiStation && $0.lastKnownHost == trimmedHost
        })

        let saved: KitCamera
        let replaceExistingSession: Bool
        if var existing = existingMatch {
            if existing.stationIdentity != nil {
                // Hard safety rule: never disconnect or hijack a camera that is actively recording
                // or connected with unknown recording state.
                if let existingSession = sessions[existing.id],
                   existingSession.telemetry.recording.isConfirmedRecording
                       || (existingSession.linkStatus.isConnected && existingSession.telemetry.recording == .unknown)
                {
                    lastError = "Stop \(existing.nickname) before reassigning \(trimmedHost)."
                    return nil
                }
                // N14: Disconnect the original BLE-paired session before releasing its stale DHCP
                // lease so it releases its active host claim while preserving `stationIdentity`.
                sessions[existing.id]?.disconnect()
                if let oldIdx = kit.cameras.firstIndex(where: { $0.id == existing.id }) {
                    var released = kit.cameras[oldIdx]
                    released.lastKnownHost = nil
                    kit.cameras[oldIdx] = released
                    sessions[released.id]?.applyMetadataUpdate(released)
                }
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? modelName : cleanName,
                    role: cleanRole,
                    family: .djiStation,
                    modelName: modelName,
                    lastKnownHost: trimmedHost,
                    capabilities: [:]
                )
                replaceExistingSession = false
            } else {
                let previousBLEIdentifier = existing.bleIdentifier
                let modelChanged = existing.modelName != modelName
                // N14: Verify gear-inventory invalidation persists BEFORE reusing the UUID so
                // stale capability evidence cannot resurrect across an app restart.
                if gearInventoryLoadError != nil {
                    lastError = "Reload or reset Gear Inventory before replacing \(existing.nickname) at \(trimmedHost)."
                    return nil
                }
                let previousInventory = gearInventory
                guard clearGearInventoryVerification(
                    cameraID: existing.id,
                    bleIdentifier: previousBLEIdentifier,
                    clearBLEIdentifier: true,
                    resetCatalogModel: modelChanged,
                    persistImmediately: true
                ) else {
                    gearInventory = previousInventory
                    return nil
                }
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.modelName = modelName
                // N14: Manual-IP reuse of a DHCP address does not verify hardware identity;
                // clear stale capability evidence and prior unverified metadata before reconnecting.
                existing.modelId = nil
                existing.bleIdentifier = nil
                existing.bleAdvertisedName = nil
                existing.capabilities = [:]
                existing.lastTestedAt = nil
                existing.firmwareWhenTested = nil
                saved = existing
                replaceExistingSession = true
            }
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? modelName : cleanName,
                role: cleanRole,
                family: .djiStation,
                modelName: modelName,
                lastKnownHost: trimmedHost,
                capabilities: [:]
            )
            replaceExistingSession = false
        }
        upsertCamera(saved, replaceSession: replaceExistingSession)
        if let session = sessions[saved.id] {
            await session.connect(explicitHost: trimmedHost, allowBLEFallback: false)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    // MARK: - iPhone Camera Node Discovery & Management

    public func startPhoneBonjourBrowse() {
        stopPhoneBonjourBrowse()
        guard let phoneTransport else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return
        }
        discoveredPhoneNodes.removeAll()
        lastError = nil
        isBrowsingPhoneNodes = true
        let stream = phoneTransport.browseBonjour()
        phoneBrowseTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .discovered(let node):
                    if let idx = self.discoveredPhoneNodes.firstIndex(where: { $0.serviceName == node.serviceName }) {
                        self.discoveredPhoneNodes[idx] = node
                    } else {
                        self.discoveredPhoneNodes.append(node)
                    }
                case .removed(let name):
                    self.discoveredPhoneNodes.removeAll { $0.serviceName == name }
                case .unavailable(let reason):
                    self.lastError = reason
                }
            }
            self?.isBrowsingPhoneNodes = false
        }
    }

    public func stopPhoneBonjourBrowse() {
        phoneBrowseTask?.cancel()
        phoneBrowseTask = nil
        phoneTransport?.stopBonjourBrowse()
        isBrowsingPhoneNodes = false
    }

    /// Adds or updates an iPhone Camera Node discovered over Bonjour (`_stagecam._tcp`).
    @discardableResult
    public func addPhoneCameraFromDiscovery(
        _ node: PhoneCameraDiscoveredNode,
        nickname: String,
        role: String,
        authToken: String? = nil
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        guard phoneTransport != nil else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return nil
        }
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(node.displayName)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)

        // Match strictly by durable `nodeID` when both sides have one so a different iPhone using
        // the same Bonjour service name never inherits another unit's hardware verification.
        let existingMatch = kit.cameras.first(where: { cam in
            guard cam.family == .iPhoneCamera else { return false }
            if let incomingID = node.nodeID, let savedID = cam.phoneNodeID {
                return incomingID == savedID
            }
            if node.nodeID != nil, cam.phoneNodeID == nil {
                return cam.bonjourServiceName == node.serviceName && !cam.isHardwareVerified
            }
            return cam.bonjourServiceName == node.serviceName && cam.phoneNodeID == nil
        })

        var saved: KitCamera
        if var existing = existingMatch {
            if !cleanName.isEmpty { existing.nickname = cleanName }
            if !cleanRole.isEmpty { existing.role = cleanRole }
            existing.modelName = node.modelName
            existing.bonjourServiceName = node.serviceName
            existing.phoneNodeID = node.nodeID ?? existing.phoneNodeID
            if let host = node.host, Self.isValidIPv4(host) {
                existing.lastKnownHost = host
            }
            if let port = node.port, port > 0 {
                existing.lastKnownPort = port
            }
            existing.capabilities[.discover] = .confirmed
            saved = existing
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? node.displayName : cleanName,
                role: cleanRole,
                family: .iPhoneCamera,
                modelName: node.modelName,
                lastKnownHost: node.host,
                lastKnownPort: node.port ?? PhoneCameraProtocol.defaultPort,
                bonjourServiceName: node.serviceName,
                phoneNodeID: node.nodeID,
                capabilities: [.discover: .confirmed]
            )
        }

        if let authToken {
            savePhoneAuthToken(authToken, for: saved.id)
        }

        upsertCamera(saved, replaceSession: existingMatch != nil)
        if let session = phoneSessions[saved.id] {
            await session.connect(explicitHost: node.host, explicitPort: node.port)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    /// Manual IP:port fallback for adding an iPhone Camera Node when Bonjour is unavailable.
    @discardableResult
    public func addPhoneCameraByManualIP(
        host: String,
        port: UInt16 = PhoneCameraProtocol.defaultPort,
        nickname: String,
        role: String,
        authToken: String? = nil
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        guard phoneTransport != nil else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return nil
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidIPv4(trimmedHost) else {
            lastError = PhoneCameraTransportError.invalidHost(trimmedHost).localizedDescription
            return nil
        }
        guard port > 0 else {
            lastError = PhoneCameraTransportError.invalidPort(port).localizedDescription
            return nil
        }

        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(trimmedHost):\(port)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingMatch = kit.cameras.first(where: {
            $0.family == .iPhoneCamera && $0.lastKnownHost == trimmedHost
        })

        let saved: KitCamera
        let replaceExistingSession: Bool
        if var existing = existingMatch {
            if existing.phoneNodeID != nil {
                // Hard safety rule: never disconnect or hijack a phone node that is recording or
                // connected in unknown recording state.
                if let existingSession = phoneSessions[existing.id],
                   existingSession.telemetry.recording.isConfirmedRecording
                       || (existingSession.linkStatus.isConnected && existingSession.telemetry.recording == .unknown)
                {
                    lastError = "Stop \(existing.nickname) before reassigning \(trimmedHost)."
                    return nil
                }
                // N14: Disconnect the original phone session BEFORE releasing its DHCP lease so
                // any pending reconnect cannot transmit its Keychain token to a replacement phone.
                phoneSessions[existing.id]?.disconnect()
                if let oldIdx = kit.cameras.firstIndex(where: { $0.id == existing.id }) {
                    var released = kit.cameras[oldIdx]
                    released.lastKnownHost = nil
                    kit.cameras[oldIdx] = released
                    phoneSessions[released.id]?.applyMetadataUpdate(released)
                }
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? "iPhone Camera" : cleanName,
                    role: cleanRole,
                    family: .iPhoneCamera,
                    modelName: "iPhone",
                    lastKnownHost: trimmedHost,
                    lastKnownPort: port,
                    capabilities: [:]
                )
                replaceExistingSession = false
            } else {
                // N14: Verify Keychain credential cleanup and inventory invalidation BEFORE
                // reusing an identity-free manual-IP UUID so a replacement phone never receives
                // the previous phone's saved passcode or inherits stale Verified badges.
                if gearInventoryLoadError != nil {
                    lastError = "Reload or reset Gear Inventory before replacing \(existing.nickname) at \(trimmedHost)."
                    return nil
                }
                do {
                    try updatePhoneAuthTokenOrThrow(authToken, for: existing.id)
                } catch {
                    lastError = "Unable to update phone passcode before connecting: \(error.localizedDescription)"
                    return nil
                }
                let previousInventory = gearInventory
                guard clearGearInventoryVerification(
                    cameraID: existing.id,
                    bleIdentifier: existing.bleIdentifier,
                    clearBLEIdentifier: false,
                    resetCatalogModel: false,
                    persistImmediately: true
                ) else {
                    gearInventory = previousInventory
                    return nil
                }
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.lastKnownPort = port
                existing.bonjourServiceName = nil
                existing.capabilities = [:]
                existing.lastTestedAt = nil
                existing.firmwareWhenTested = nil
                saved = existing
                replaceExistingSession = true
            }
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? "iPhone Camera" : cleanName,
                role: cleanRole,
                family: .iPhoneCamera,
                modelName: "iPhone",
                lastKnownHost: trimmedHost,
                lastKnownPort: port,
                capabilities: [:]
            )
            replaceExistingSession = false
        }

        if !replaceExistingSession, let authToken {
            do {
                try updatePhoneAuthTokenOrThrow(authToken, for: saved.id)
            } catch {
                lastError = "Unable to save phone passcode before connecting: \(error.localizedDescription)"
                return nil
            }
        }

        upsertCamera(saved, replaceSession: replaceExistingSession)
        if let session = phoneSessions[saved.id] {
            await session.connect(explicitHost: trimmedHost, explicitPort: port)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            // N14 deduplication: if the newly connected manual-IP phone authenticated with the
            // exact same durable `phoneNodeID` as an existing phone entry (e.g., operator re-added
            // the same reachable phone manually), merge back into the original UUID so duplicate
            // entries with identical `phoneNodeID` never accumulate.
            if connected,
               let authenticatedNodeID = finalCamera.phoneNodeID,
               let existingIdx = kit.cameras.firstIndex(where: {
                   $0.id != saved.id && $0.family == .iPhoneCamera && $0.phoneNodeID == authenticatedNodeID
               })
            {
                let originalID = kit.cameras[existingIdx].id
                session.disconnect()
                phoneSessions.removeValue(forKey: saved.id)
                kit.cameras.removeAll { $0.id == saved.id }
                gearInventory.units.removeAll { $0.id == saved.id }
                try? secrets.deleteSecret(account: Self.phoneAuthAccount(for: saved.id))

                guard let refreshedIdx = kit.cameras.firstIndex(where: { $0.id == originalID }) else {
                    return AddCameraOutcome(camera: finalCamera, connected: false)
                }
                var mergedOriginal = kit.cameras[refreshedIdx]
                if !cleanName.isEmpty { mergedOriginal.nickname = cleanName }
                if !cleanRole.isEmpty { mergedOriginal.role = cleanRole }
                mergedOriginal.lastKnownHost = trimmedHost
                mergedOriginal.lastKnownPort = port
                mergedOriginal.modelName = finalCamera.modelName
                kit.cameras[refreshedIdx] = mergedOriginal
                if let authToken {
                    try? updatePhoneAuthTokenOrThrow(authToken, for: originalID)
                }
                phoneSessions[originalID]?.applyMetadataUpdate(mergedOriginal)
                persistKit()
                _ = reconcileGearInventory()
                virtualSwitcher?.reconcileCameras()
                if let originalSession = phoneSessions[originalID] {
                    await originalSession.connect(explicitHost: trimmedHost, explicitPort: port)
                    let reconnected = originalSession.linkStatus.isConnected
                    if !reconnected, let err = originalSession.lastError {
                        lastError = err
                    }
                    let mergedFinal = kit.cameras.first(where: { $0.id == originalID }) ?? mergedOriginal
                    return AddCameraOutcome(camera: mergedFinal, connected: reconnected)
                }
                return AddCameraOutcome(camera: mergedOriginal, connected: false)
            }
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    private func updatePhoneAuthTokenOrThrow(_ token: String?, for cameraID: UUID) throws {
        let account = Self.phoneAuthAccount(for: cameraID)
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try secrets.deleteSecret(account: account)
        } else {
            try secrets.writeSecret(trimmed, account: account)
        }
    }

    public func savePhoneAuthToken(_ token: String, for cameraID: UUID) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = Self.phoneAuthAccount(for: cameraID)
        if trimmed.isEmpty {
            try? secrets.deleteSecret(account: account)
        } else {
            try? secrets.writeSecret(trimmed, account: account)
        }
    }

    public func loadPhoneAuthToken(for cameraID: UUID) -> String? {
        try? secrets.readSecret(account: Self.phoneAuthAccount(for: cameraID))
    }

    /// Edits an existing camera's nickname, role, and optional manual IP without re-commissioning.
    /// Clears hardware-verified evidence when an identity-free camera changes host so an untested
    /// camera body is never treated as verified.
    @discardableResult
    public func updateCamera(
        _ id: UUID,
        nickname: String,
        role: String,
        host: String?,
        port: UInt16? = nil,
        allowMixedFrameRateOverride: Bool? = nil
    ) -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "Wait for AP restoration to finish before editing this camera."
            return false
        }
        guard let idx = kit.cameras.firstIndex(where: { $0.id == id }) else { return false }
        let previous = kit.cameras[idx]
        var updated = previous
        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty {
            updated.nickname = cleanName
        }
        updated.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        if let allowMixedFrameRateOverride {
            updated.allowMixedFrameRateOverride = allowMixedFrameRateOverride
        }
        var hostChangedWithoutIdentity = false
        if let port, port > 0 {
            updated.lastKnownPort = port
        }
        if let host {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                updated.lastKnownHost = nil
            } else {
                guard Self.isValidIPv4(trimmed) else {
                    lastError = DJIStationError.invalidHost(trimmed).localizedDescription
                    return false
                }
                updated.lastKnownHost = trimmed
            }
            if updated.stationIdentity == nil && updated.phoneNodeID == nil && updated.lastKnownHost != previous.lastKnownHost {
                updated.capabilities = [:]
                updated.lastTestedAt = nil
                updated.firmwareWhenTested = nil
                hostChangedWithoutIdentity = true
            }
        }
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previous
            return false
        }
        sessions[id]?.applyMetadataUpdate(updated)
        phoneSessions[id]?.applyMetadataUpdate(updated)
        if hostChangedWithoutIdentity {
            if !clearGearInventoryVerification(
                cameraID: id,
                bleIdentifier: updated.bleIdentifier,
                clearBLEIdentifier: false,
                resetCatalogModel: false,
                persistImmediately: true
            ) {
                return true
            }
        }
        lastError = nil
        return true
    }

    @discardableResult
    private func clearGearInventoryVerification(
        cameraID: UUID,
        bleIdentifier: UUID?,
        clearBLEIdentifier: Bool,
        resetCatalogModel: Bool,
        persistImmediately: Bool
    ) -> Bool {
        guard let unitIdx = gearInventory.units.firstIndex(where: {
            $0.id == cameraID || (bleIdentifier != nil && $0.bleIdentifier == bleIdentifier)
        }) else { return true }
        gearInventory.units[unitIdx].verifiedCapabilities = [:]
        gearInventory.units[unitIdx].verifiedAt = nil
        gearInventory.units[unitIdx].verifiedFirmware = nil
        gearInventory.units[unitIdx].lastSeenFirmware = nil
        if clearBLEIdentifier {
            gearInventory.units[unitIdx].bleIdentifier = nil
        }
        if resetCatalogModel {
            gearInventory.units[unitIdx].catalogModelID = ""
            gearInventory.units[unitIdx].modelNameFallback = ""
        }
        if persistImmediately, gearInventoryLoadError == nil {
            return persistGearInventory()
        }
        return true
    }

    public func connectCamera(_ id: UUID) async {
        refreshLocalStationIP()
        guard !restoringCameraIDs.contains(id) else {
            lastError = "Wait for AP restoration to finish before connecting."
            return
        }
        if let dji = sessions[id] {
            await dji.connect()
        } else if let phone = phoneSessions[id] {
            await phone.connect()
        }
        restoreRememberedInlinePreviewsIfSafe(for: id)
    }

    public func disconnectCamera(_ id: UUID) {
        let hadInline = inlinePreviewEnabledIDs.remove(id) != nil
        manuallyDismissedInlinePreviewIDs.remove(id)
        let hadExpanded = expandedInlinePreviewCameraID == id
        if hadExpanded {
            expandedInlinePreviewCameraID = nil
        }
        sessions[id]?.setInlinePreviewEnabled(false)
        phoneSessions[id]?.setInlinePreviewEnabled(false)
        sessions[id]?.disconnect()
        phoneSessions[id]?.disconnect()
        if hadInline || hadExpanded {
            refreshLivePreviewPolicies()
        }
        timecodeJam.invalidatePreRollJam()
    }

    private func restoreAccessPointSafetyBlockReason(
        for id: UUID,
        nickname _: String
    ) -> String? {
        sessions[id]?.accessPointRestoreBlockReason()
    }

    /// Removes a camera from the kit without stopping any active recording.
    /// When `restoreAccessPoint` is `true`, refuses to disconnect or restore AP unless the camera
    /// is confirmed stopped and idle, runs BLE AP restoration first, and retains the camera if
    /// restoration fails so the operator keeps its Bluetooth identifier to retry or remove anyway.
    @discardableResult
    public func removeCamera(_ id: UUID, restoreAccessPoint: Bool = false) async -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "AP restoration is already in progress for this camera."
            return false
        }
        guard let saved = kit.cameras.first(where: { $0.id == id }) else { return false }
        if restoreAccessPoint, saved.bleIdentifier != nil,
           let blockReason = restoreAccessPointSafetyBlockReason(for: id, nickname: saved.nickname)
        {
            lastError = blockReason
            return false
        }
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        if restoreAccessPoint, let bleID = saved.bleIdentifier {
            var safetyBlockReason: String?
            let restored: Bool
            do {
                restored = try await bluetoothGate.withExclusiveAccess {
                    if let reason = self.restoreAccessPointSafetyBlockReason(
                        for: id,
                        nickname: saved.nickname
                    ) {
                        safetyBlockReason = reason
                        return false
                    }
                    self.sessions[id]?.disconnect()
                    return await self.transport.restoreAccessPoint(
                        bleIdentifier: bleID,
                        name: saved.bleAdvertisedName ?? saved.modelName,
                        modelId: saved.modelId
                    )
                }
            } catch {
                restored = false
            }
            if let safetyBlockReason {
                lastError = safetyBlockReason
                return false
            }
            if !restored {
                lastError = "Could not restore \(saved.nickname)'s Wi-Fi AP over Bluetooth. Camera was kept so you can retry or remove without AP restore."
                return false
            }
        } else {
            sessions[id]?.disconnect()
        }

        // Disconnect again in case anything raced before removal.
        sessions[id]?.disconnect()
        phoneSessions[id]?.disconnect()
        let previousCameras = kit.cameras
        let previousPaneOrder = kit.woodstockPaneOrder
        let previousStagePlot = kit.stagePlot
        kit.cameras.removeAll { $0.id == id }
        kit.woodstockPaneOrder.removeAll { $0 == id }
        kit.stagePlot.removePlacement(for: id)
        guard persistKit() else {
            kit.cameras = previousCameras
            kit.woodstockPaneOrder = previousPaneOrder
            kit.stagePlot = previousStagePlot
            return false
        }
        if woodstockSoloCameraID == id {
            woodstockSoloCameraID = nil
        }
        inlinePreviewEnabledIDs.remove(id)
        if expandedInlinePreviewCameraID == id {
            expandedInlinePreviewCameraID = nil
        }
        sessions.removeValue(forKey: id)
        phoneSessions.removeValue(forKey: id)
        if saved.family == .iPhoneCamera {
            try? secrets.deleteSecret(account: Self.phoneAuthAccount(for: id))
        }
        refreshLivePreviewPolicies()
        timecodeJam.invalidatePreRollJam()
        liveDirector.handleCameraRemoved(id)
        virtualSwitcher.handleCameraRemoved(id)
        gimbalAutoAim.clearUndoSnapshot(for: id)
        handleAlertTelemetryChanged()
        lastError = nil
        return true
    }

    @discardableResult
    public func restoreAccessPoint(for id: UUID) async -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "AP restoration is already in progress for this camera."
            return false
        }
        guard let saved = kit.cameras.first(where: { $0.id == id }),
            let bleID = saved.bleIdentifier
        else {
            lastError = "Camera has no saved Bluetooth identifier for AP restore."
            return false
        }
        if let blockReason = restoreAccessPointSafetyBlockReason(for: id, nickname: saved.nickname) {
            lastError = blockReason
            return false
        }
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        var safetyBlockReason: String?
        let ok: Bool
        do {
            ok = try await bluetoothGate.withExclusiveAccess {
                if let reason = self.restoreAccessPointSafetyBlockReason(
                    for: id,
                    nickname: saved.nickname
                ) {
                    safetyBlockReason = reason
                    return false
                }
                self.sessions[id]?.disconnect()
                return await self.transport.restoreAccessPoint(
                    bleIdentifier: bleID,
                    name: saved.bleAdvertisedName ?? saved.modelName,
                    modelId: saved.modelId
                )
            }
        } catch {
            ok = false
        }
        if let safetyBlockReason {
            lastError = safetyBlockReason
            return false
        }
        if !ok {
            lastError = "Could not restore \(saved.nickname) to its own Wi-Fi AP."
        }
        return ok
    }

    /// Connects all offline cameras using a two-phase strategy:
    /// 1. Parallel LAN fast-path (`allowBLEFallback: false`) so cameras already on the show Wi-Fi
    ///    come online together in 1-2 seconds without contending over CoreBluetooth.
    /// 2. Serial Bluetooth-to-Wi-Fi fallback (`allowBLEFallback: true`) one camera at a time for
    ///    any camera that still needs commissioning after a power cycle.
    public func connectAllOffline() async {
        refreshLocalStationIP()
        guard !isConnectingAll, !isCommissioning else { return }
        let djiCandidates = orderedSessions.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }
        let phoneCandidates = kit.cameras.compactMap { phoneSessions[$0.id] }.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }
        let totalCount = djiCandidates.count + phoneCandidates.count
        guard totalCount > 0 else { return }

        isConnectingAll = true
        lastError = nil
        activityLog.append("connectAll", "starting for \(totalCount) offline camera(s)", severity: .info)

        // Phase 1: parallel LAN fast-path across both DJI and iPhone Camera Nodes.
        let djiLanTasks: [Task<Void, Never>] = djiCandidates.map { session in
            Task { @MainActor in
                await session.connect(explicitHost: nil, allowBLEFallback: false)
            }
        }
        let phoneTasks: [Task<Void, Never>] = phoneCandidates.map { session in
            Task { @MainActor in
                await session.connect()
            }
        }
        for task in djiLanTasks {
            await task.value
        }
        for task in phoneTasks {
            await task.value
        }

        // Phase 2: serial BLE fallback for DJI cameras still offline with a saved Bluetooth identifier.
        for session in djiCandidates {
            guard !Task.isCancelled else { break }
            guard !session.linkStatus.isConnected,
                  !session.linkStatus.isAttemptingConnection,
                  !isRestoringCamera(session.cameraID),
                  session.camera.bleIdentifier != nil
            else { continue }
            await session.connect(explicitHost: nil, allowBLEFallback: true)
        }

        let onlineNow = djiCandidates.filter { $0.linkStatus.isConnected }.count
            + phoneCandidates.filter { $0.linkStatus.isConnected }.count
        if onlineNow == totalCount {
            notifications.dismissPinnedAlerts(dedupeKey: "connectAll-partial")
            notifications.post(
                category: "connectAll",
                message: "Connected \(onlineNow)/\(totalCount) camera\(totalCount == 1 ? "" : "s")",
                severity: .info,
                logToStore: true
            )
        } else {
            let offlineCount = totalCount - onlineNow
            notifications.post(
                category: "connectAll",
                message: "Connected \(onlineNow)/\(totalCount) cameras — \(offlineCount) still offline.",
                severity: .warning,
                dedupeKey: "connectAll-partial",
                logToStore: true
            )
        }
        isConnectingAll = false
        restoreRememberedInlinePreviewsIfSafe()
    }

    /// Activates or pauses live previews across all ordered cameras (used by Woodstock mode),
    /// applying A12 thermal policies without ever affecting recording or control links.
    public func setWoodstockPreviewActive(_ active: Bool) {
        isWoodstockPreviewActive = active
        if active {
            thermalLevel = .current
            // Apply Woodstock thermal policies BEFORE activating streams.
            refreshLivePreviewPolicies()
            for managed in woodstockAllOrderedSessions {
                switch managed {
                case .dji(let session):
                    session.setLivePreviewActive(true)
                case .phone(let session):
                    session.setLivePreviewActive(true)
                }
            }
        } else {
            woodstockSoloCameraID = nil
            // Clear Woodstock preview demand BEFORE relaxing idle policies so non-inline cameras
            // do not receive a spurious full-rate start immediately before stopping.
            for managed in woodstockAllOrderedSessions {
                switch managed {
                case .dji(let session):
                    session.setLivePreviewActive(false)
                case .phone(let session):
                    session.setLivePreviewActive(false)
                }
            }
            refreshLivePreviewPolicies()
        }
    }

    /// Sets or clears the currently soloed Woodstock camera so thermal throttling prioritizes it
    /// as the hero feed without ever interrupting recording or datalinks.
    public func setWoodstockSoloCamera(_ cameraID: UUID?) {
        if let cameraID, (sessions[cameraID] != nil || phoneSessions[cameraID] != nil) {
            woodstockSoloCameraID = cameraID
        } else {
            woodstockSoloCameraID = nil
        }
        if isWoodstockPreviewActive {
            refreshLivePreviewPolicies()
        }
    }

    /// Returns `true` when `cameraID` belongs to a preview-capable family (DJI station or
    /// iPhone/Android Camera Node) and can display an inline Controls preview.
    public func isInlinePreviewSupported(for cameraID: UUID) -> Bool {
        if let managed = previewSession(for: cameraID) {
            return InlinePreviewPolicy.supportsInlinePreview(camera: managed.camera)
        }
        guard let saved = kit.cameras.first(where: { $0.id == cameraID }) else {
            return false
        }
        return InlinePreviewPolicy.supportsInlinePreview(camera: saved)
    }

    /// Returns whether inline live preview is currently enabled on the Controls card for `cameraID`.
    /// Default is `false` for all cameras to protect A12 iPad thermal and battery headroom.
    public func isInlinePreviewEnabled(for cameraID: UUID) -> Bool {
        inlinePreviewEnabledIDs.contains(cameraID)
    }

    /// Evaluates the current thermal/capacity decision for `cameraID`'s inline Controls preview.
    public func inlinePreviewDecision(for cameraID: UUID) -> InlinePreviewDecision {
        let orderedIDs = allOrderedSessions.map(\.cameraID)
        if let dji = sessions[cameraID] {
            return InlinePreviewPolicy.decision(
                for: cameraID,
                family: dji.camera.family,
                enabledIDs: inlinePreviewEnabledIDs,
                expandedCameraID: expandedInlinePreviewCameraID,
                orderedCameraIDs: orderedIDs,
                thermal: thermalLevel,
                continuousDecode: dji.usesContinuousWarmPreview
            )
        }
        if let direct = activeDirectDJISession, direct.cameraID == cameraID {
            return InlinePreviewPolicy.decision(
                for: cameraID,
                family: direct.camera.family,
                enabledIDs: inlinePreviewEnabledIDs,
                expandedCameraID: expandedInlinePreviewCameraID,
                orderedCameraIDs: [cameraID] + orderedIDs,
                thermal: thermalLevel,
                continuousDecode: direct.usesContinuousWarmPreview
            )
        }
        if let phone = phoneSessions[cameraID] {
            return InlinePreviewPolicy.decision(
                for: cameraID,
                family: phone.camera.family,
                enabledIDs: inlinePreviewEnabledIDs,
                expandedCameraID: expandedInlinePreviewCameraID,
                orderedCameraIDs: orderedIDs,
                thermal: thermalLevel,
                continuousDecode: false
            )
        }
        let family = kit.cameras.first(where: { $0.id == cameraID })?.family ?? .zoomBTA1
        return InlinePreviewPolicy.decision(
            for: cameraID,
            family: family,
            enabledIDs: inlinePreviewEnabledIDs,
            expandedCameraID: expandedInlinePreviewCameraID,
            orderedCameraIDs: orderedIDs,
            thermal: thermalLevel,
            continuousDecode: false
        )
    }

    /// Enables or disables inline live preview on the Controls screen card for one preview-capable
    /// camera. Respects `PreviewThermalPolicy` guardrails and never interrupts active recordings.
    /// Rolls back and returns `false` if saving a remembered preference fails.
    @discardableResult
    public func setInlinePreviewEnabled(_ enabled: Bool, for cameraID: UUID) -> Bool {
        guard managedSession(for: cameraID) != nil, isInlinePreviewSupported(for: cameraID) else {
            return false
        }
        let previouslyEnabled = inlinePreviewEnabledIDs.contains(cameraID)
        if kit.preferences.rememberInlinePreviewPerCamera,
           let idx = kit.cameras.firstIndex(where: { $0.id == cameraID }),
           kit.cameras[idx].inlinePreviewPreferenceOverride != enabled
        {
            let previousOverride = kit.cameras[idx].inlinePreviewPreferenceOverride
            kit.cameras[idx].inlinePreviewPreferenceOverride = enabled
            guard persistKit() else {
                kit.cameras[idx].inlinePreviewPreferenceOverride = previousOverride
                return false
            }
        }
        if enabled {
            manuallyDismissedInlinePreviewIDs.remove(cameraID)
            inlinePreviewEnabledIDs.insert(cameraID)
            // Apply thermal/slot policy BEFORE starting preview so capped/throttled cameras never
            // briefly burst full-rate video before policy takes effect.
            refreshLivePreviewPolicies()
            syncSessionInlinePreview(for: cameraID)
        } else {
            manuallyDismissedInlinePreviewIDs.insert(cameraID)
            inlinePreviewEnabledIDs.remove(cameraID)
            // Clear session preview demand BEFORE relaxing policy on the disabled camera so a
            // previously cap-paused camera never sends a spurious startPreview/startLiveView.
            syncSessionInlinePreview(for: cameraID)
            if previouslyEnabled {
                refreshLivePreviewPolicies()
            }
        }
        return true
    }

    /// Toggles inline live preview on the Controls screen card for one preview-capable camera.
    @discardableResult
    public func toggleInlinePreview(for cameraID: UUID) -> Bool {
        setInlinePreviewEnabled(!inlinePreviewEnabledIDs.contains(cameraID), for: cameraID)
    }

    /// Tracks the currently expanded single-camera preview modal so it receives slot-0 thermal
    /// priority and cleanly releases transient preview streams on dismiss without affecting recording.
    public func setExpandedInlinePreviewCamera(_ cameraID: UUID?) {
        let previousID = expandedInlinePreviewCameraID
        if let cameraID, previewSession(for: cameraID) != nil, isInlinePreviewSupported(for: cameraID) {
            expandedInlinePreviewCameraID = cameraID
        } else {
            expandedInlinePreviewCameraID = nil
        }
        // Clear demand on a dismissed transient expanded camera BEFORE refreshing policies so
        // it never starts decoding as it returns to idle.
        if let previousID, previousID != expandedInlinePreviewCameraID, !inlinePreviewEnabledIDs.contains(previousID) {
            syncSessionInlinePreview(for: previousID)
        }
        refreshLivePreviewPolicies()
        if let previousID, previousID != expandedInlinePreviewCameraID, inlinePreviewEnabledIDs.contains(previousID) {
            syncSessionInlinePreview(for: previousID)
        }
        if let currentID = expandedInlinePreviewCameraID {
            syncSessionInlinePreview(for: currentID)
        }
    }

    /// Turns off all inline and expanded Controls previews without affecting Woodstock or recording.
    public func disableAllInlinePreviews() {
        let affected = inlinePreviewEnabledIDs.union(expandedInlinePreviewCameraID.map { [$0] } ?? [])
        manuallyDismissedInlinePreviewIDs.formUnion(inlinePreviewEnabledIDs)
        inlinePreviewEnabledIDs.removeAll()
        expandedInlinePreviewCameraID = nil
        // Clear session preview demand BEFORE relaxing policies so cap-paused cameras never
        // send a spurious startPreview/startLiveView while disabling.
        for id in affected {
            syncSessionInlinePreview(for: id)
        }
        refreshLivePreviewPolicies()
    }

    /// Suspends all optional controller preview demand when switching device role from Controller
    /// to Camera Node so controller previews do not compete with local `AVCaptureSession` capture.
    /// Hard safety rule: NEVER stops active recordings or drops camera control datalinks.
    public func suspendControllerPreviewsForRoleSwitch() {
        if isWoodstockPreviewActive {
            setWoodstockPreviewActive(false)
        }
        disableAllInlinePreviews()
        for phone in phoneSessions.values {
            phone.clearDecodedPreviewCache()
        }
        for dji in sessions.values {
            dji.liveVideo.flushDisplayBufferForMemoryWarning(removeDisplayedImage: true)
        }
        if let direct = activeDirectDJISession {
            direct.liveVideo.flushDisplayBufferForMemoryWarning(removeDisplayedImage: true)
        }
        activityLog.append(
            "system",
            "suspended optional controller previews for Camera Node role switch (recordings and links preserved)",
            severity: .info
        )
    }

    /// Handles `UIApplication.didReceiveMemoryWarningNotification` by shedding optional/non-solo
    /// preview caches and trimming in-memory log buffers without touching `session.log` on disk,
    /// without ever stopping active recordings or dropping camera control links, and without
    /// breaking Pocket 3's warm hardware decode reference chain.
    @discardableResult
    public func handleMemoryWarning() -> MemoryWarningReport {
        var shedInlineCount = 0
        var clearedPhoneCount = 0
        var flushedDisplayCount = 0
        var preservedWarmCount = 0

        // Snapshot which phone sessions hold preview caches BEFORE disabling inline previews
        // (since disabling inline preview also drops the session's preview buffer).
        var phoneIDsWithPreviewCache = Set<UUID>()
        for phone in phoneSessions.values {
            let hadCache = phone.latestPreviewJPEG != nil
            #if canImport(CoreGraphics)
            let hadDecoded = phone.latestDecodedPreviewCGImage != nil
            #else
            let hadDecoded = false
            #endif
            if hadCache || hadDecoded {
                phoneIDsWithPreviewCache.insert(phone.cameraID)
            }
        }

        // 1. Shed non-expanded inline Controls previews (transient only; never mutates saved preferences).
        let retainedExpandedID = expandedInlinePreviewCameraID
        let nonExpandedInlineIDs = inlinePreviewEnabledIDs.filter { $0 != retainedExpandedID }
        if !nonExpandedInlineIDs.isEmpty {
            shedInlineCount = nonExpandedInlineIDs.count
            for id in nonExpandedInlineIDs {
                inlinePreviewEnabledIDs.remove(id)
                syncSessionInlinePreview(for: id)
            }
            refreshLivePreviewPolicies()
        }

        // 2. Clear decoded Phone Camera Node preview JPEG caches (active links & recordings untouched).
        clearedPhoneCount = phoneIDsWithPreviewCache.count
        for phone in phoneSessions.values {
            phone.clearDecodedPreviewCache()
        }

        // 3. Flush non-essential DJI display buffers while preserving Pocket 3 warm reference chains.
        let soloID = isWoodstockPreviewActive ? woodstockSoloCameraID : nil
        let allDJISessions: [DJIStationSession] = Array(sessions.values)
            + (activeDirectDJISession.map { [$0] } ?? [])
        for dji in allDJISessions {
            let isHero = (soloID == dji.cameraID) || (retainedExpandedID == dji.cameraID)
            if dji.liveVideo.isWarmDecodingActive {
                preservedWarmCount += 1
                // Never reset warm VT or drop Pocket 3's DPB reference chain; only flush display
                // surfaces when this warm feed is hidden or non-solo.
                if !dji.liveVideo.isPresentationActive || (soloID != nil && !isHero) {
                    dji.liveVideo.flushDisplayBufferForMemoryWarning(removeDisplayedImage: true)
                    flushedDisplayCount += 1
                }
            } else if !isHero {
                let removeImage = !dji.liveVideo.isPresentationActive || (soloID != nil && !isHero)
                dji.liveVideo.flushDisplayBufferForMemoryWarning(removeDisplayedImage: removeImage)
                flushedDisplayCount += 1
            }
        }

        // 4. Trim in-memory Activity Log ring buffer without touching on-disk `session.log`.
        let trimmedLogs = activityLog.trimInMemoryEntries(keepingLatest: Self.memoryWarningRetainedLogEntries)

        activityLog.append(
            "system",
            "memory warning: shed inline=\(shedInlineCount) phoneCaches=\(clearedPhoneCount) displayBuffers=\(flushedDisplayCount) warmPreserved=\(preservedWarmCount) trimmedLogs=\(trimmedLogs) (recordings and links preserved)",
            severity: .warning
        )

        return MemoryWarningReport(
            shedInlinePreviewCount: shedInlineCount,
            clearedPhoneCacheCount: clearedPhoneCount,
            flushedDisplayLayerCount: flushedDisplayCount,
            preservedWarmDecoderCount: preservedWarmCount,
            trimmedLogEntryCount: trimmedLogs
        )
    }

    /// Opt-in toggle controlling whether per-camera inline preview selections are remembered for
    /// future reconnects when thermal headroom is healthy (`.nominal`/`.fair`).
    @discardableResult
    public func setRememberInlinePreviewPerCamera(_ remember: Bool) -> Bool {
        let previousPrefs = kit.preferences
        let previousCameras = kit.cameras
        kit.preferences.rememberInlinePreviewPerCamera = remember
        for idx in kit.cameras.indices {
            if remember && InlinePreviewPolicy.supportsInlinePreview(camera: kit.cameras[idx]) {
                let id = kit.cameras[idx].id
                let isConnected = managedSession(for: id)?.linkStatus.isConnected == true
                if isConnected {
                    kit.cameras[idx].inlinePreviewPreferenceOverride = inlinePreviewEnabledIDs.contains(id)
                }
            } else {
                kit.cameras[idx].inlinePreviewPreferenceOverride = nil
            }
        }
        guard persistKit() else {
            kit.preferences = previousPrefs
            kit.cameras = previousCameras
            return false
        }
        return true
    }

    /// Restores or auto-enables inline previews when a preview-capable camera connects under
    /// healthy thermal headroom (`.nominal`/`.fair`), bounded by `InlinePreviewPolicy` concurrent
    /// caps and respecting manual per-session dismissal or remembered per-camera preferences.
    public func restoreRememberedInlinePreviewsIfSafe(for cameraID: UUID? = nil) {
        guard InlinePreviewPolicy.canAutoRestoreRememberedPreview(thermal: thermalLevel) else { return }
        let cap = InlinePreviewPolicy.maxConcurrentInlinePreviews(for: thermalLevel)
        guard cap > 0 else { return }

        let rememberPerCamera = kit.preferences.rememberInlinePreviewPerCamera
        let autoShowOnConnect = kit.preferences.autoShowInlinePreviewOnConnect
        guard rememberPerCamera || autoShowOnConnect else { return }

        let candidates: [ManagedCameraSession] = if let cameraID {
            managedSession(for: cameraID).map { [$0] } ?? []
        } else {
            allOrderedSessions
        }

        let overrideByID = Dictionary(
            uniqueKeysWithValues: kit.cameras.compactMap { cam -> (UUID, Bool)? in
                guard let explicit = cam.inlinePreviewPreferenceOverride else { return nil }
                return (cam.id, explicit)
            }
        )
        var newlyEnabled: [UUID] = []
        for managed in candidates {
            let id = managed.cameraID
            let shouldEnable: Bool
            if rememberPerCamera, let remembered = overrideByID[id] {
                shouldEnable = remembered
            } else {
                shouldEnable = autoShowOnConnect && !manuallyDismissedInlinePreviewIDs.contains(id)
            }
            guard managed.linkStatus.isConnected,
                  InlinePreviewPolicy.supportsInlinePreview(camera: managed.camera),
                  shouldEnable,
                  !inlinePreviewEnabledIDs.contains(id)
            else { continue }
            guard inlinePreviewEnabledIDs.count < cap else { break }
            inlinePreviewEnabledIDs.insert(id)
            newlyEnabled.append(id)
        }

        guard !newlyEnabled.isEmpty else { return }
        refreshLivePreviewPolicies()
        for id in newlyEnabled {
            syncSessionInlinePreview(for: id)
        }
    }

    private func handleSessionLinkDropped(for cameraID: UUID) {
        let hadInline = inlinePreviewEnabledIDs.remove(cameraID) != nil
        let hadExpanded = expandedInlinePreviewCameraID == cameraID
        if hadExpanded {
            expandedInlinePreviewCameraID = nil
        }
        if hadInline || hadExpanded {
            refreshLivePreviewPolicies()
        }
    }

    private func handleSessionLinkConnected(for cameraID: UUID) {
        restoreRememberedInlinePreviewsIfSafe(for: cameraID)
    }

    private func syncSessionInlinePreview(for cameraID: UUID) {
        let active = inlinePreviewEnabledIDs.contains(cameraID) || (expandedInlinePreviewCameraID == cameraID)
        sessions[cameraID]?.setInlinePreviewEnabled(active)
        phoneSessions[cameraID]?.setInlinePreviewEnabled(active)
        if let direct = activeDirectDJISession, direct.cameraID == cameraID {
            direct.setInlinePreviewEnabled(active)
        }
    }

    /// Swaps two camera panes in Woodstock mosaic order and persists `woodstockPaneOrder` into
    /// `ShowKit`. Rolls back on persistence failure and never affects recording.
    @discardableResult
    public func swapWoodstockPanes(_ sourceID: UUID, with targetID: UUID) -> Bool {
        let availableIDs = kit.cameras.map(\.id)
        let currentOrder = WoodstockPaneOrdering.resolvedOrder(
            savedOrder: kit.woodstockPaneOrder,
            availableIDs: availableIDs
        )
        let nextOrder = WoodstockPaneOrdering.swapping(
            sourceID,
            with: targetID,
            in: currentOrder,
            availableIDs: availableIDs
        )
        guard nextOrder != currentOrder else { return false }

        let previousOrder = kit.woodstockPaneOrder
        kit.woodstockPaneOrder = nextOrder
        guard persistKit() else {
            kit.woodstockPaneOrder = previousOrder
            return false
        }
        if isWoodstockPreviewActive {
            refreshLivePreviewPolicies()
        }
        let sourceName = managedSession(for: sourceID)?.camera.nickname ?? sourceID.uuidString
        let targetName = managedSession(for: targetID)?.camera.nickname ?? targetID.uuidString
        activityLog.append("woodstock", "swapped panes \(sourceName) <-> \(targetName)", severity: .info)
        notifications.post(
            category: "woodstock",
            message: "Swapped \(sourceName) ↔ \(targetName)",
            severity: .info,
            logToStore: false
        )
        lastError = nil
        return true
    }

    /// Returns `activeTake?.startedAtUTC` only when the take has a known recording start time AND
    /// at least one participating camera has remained continuously confirmed recording in its
    /// original `(recordingEpoch, confirmedStopCount)`. Excludes cue-anchored takes with unknown
    /// elapsed time, individual stop+restarts, and unverified offline restarts while allowing
    /// monotonic 1 Hz progression during brief telemetry pauses.
    public var currentTakeStartUTCForActiveRecording: Date? {
        guard let take = activeTake,
              take.stoppedAtUTC == nil,
              activeTakeHasKnownRecordingStart
        else { return nil }
        let hasUnbrokenParticipant = activeTakeParticipantTokens.contains { cameraID, token in
            guard let session = managedSession(for: cameraID) else { return false }
            return session.sessionObjectID == token.sessionID
                && session.presentation.rosterStatus.recordingPhase.isConfirmedRecording
                && session.recordingEpoch == token.recordingEpoch
                && session.confirmedStopCount == token.confirmedStopCount
        }
        return hasUnbrokenParticipant ? take.startedAtUTC : nil
    }

    /// Routes a live zoom change for one camera through its session, strictly clamped to
    /// `DJICaptureCapabilityProfile` zoom stops. Safe while recording; returns `false` without
    /// transmitting on non-zoom bodies or restricted shooting modes.
    @discardableResult
    public func setZoom(for cameraID: UUID, factor: Double) async -> Bool {
        guard let session = sessions[cameraID] else { return false }
        guard let clamped = WoodstockZoomGestureMath.clampedFactor(
            factor,
            supportedStops: session.supportedZoomStops
        ) else {
            return false
        }
        return await session.setZoom(factor: clamped)
    }

    /// Applies an updated thermal tier across all sessions' live preview controllers.
    public func applyThermalLevel(_ level: PreviewThermalLevel) {
        if thermalLevel != level {
            thermalLevel = level
        }
        refreshLivePreviewPolicies()
    }

    private func refreshLivePreviewPolicies() {
        thermalPolicyRefreshCount &+= 1
        if isWoodstockPreviewActive {
            let ordered = woodstockAllOrderedSessions
            for (index, managed) in ordered.enumerated() {
                let effectiveIndex: Int
                if let soloID = woodstockSoloCameraID {
                    effectiveIndex = (managed.cameraID == soloID) ? 0 : (index + 1)
                } else {
                    effectiveIndex = index
                }
                switch managed {
                case .dji(let session):
                    let policy = PreviewThermalPolicy.policy(
                        for: thermalLevel,
                        paneIndex: effectiveIndex,
                        continuousDecode: session.usesContinuousWarmPreview
                    )
                    session.applyPreviewPolicy(policy)
                case .phone(let session):
                    let policy = PreviewThermalPolicy.policy(
                        for: thermalLevel,
                        paneIndex: effectiveIndex
                    )
                    session.applyPreviewPolicy(policy)
                }
            }
            return
        }

        let ordered = allOrderedSessions
        let orderedIDs = ordered.map(\.cameraID)
        for managed in ordered {
            switch managed {
            case .dji(let session):
                let decision = InlinePreviewPolicy.decision(
                    for: session.cameraID,
                    family: session.camera.family,
                    enabledIDs: inlinePreviewEnabledIDs,
                    expandedCameraID: expandedInlinePreviewCameraID,
                    orderedCameraIDs: orderedIDs,
                    thermal: thermalLevel,
                    continuousDecode: session.usesContinuousWarmPreview
                )
                session.applyPreviewPolicy(decision.panePolicy)
            case .phone(let session):
                let decision = InlinePreviewPolicy.decision(
                    for: session.cameraID,
                    family: session.camera.family,
                    enabledIDs: inlinePreviewEnabledIDs,
                    expandedCameraID: expandedInlinePreviewCameraID,
                    orderedCameraIDs: orderedIDs,
                    thermal: thermalLevel,
                    continuousDecode: false
                )
                session.applyPreviewPolicy(decision.panePolicy)
            }
        }
        if let direct = activeDirectDJISession {
            let decision = InlinePreviewPolicy.decision(
                for: direct.cameraID,
                family: direct.camera.family,
                enabledIDs: inlinePreviewEnabledIDs,
                expandedCameraID: expandedInlinePreviewCameraID,
                orderedCameraIDs: [direct.cameraID] + orderedIDs,
                thermal: thermalLevel,
                continuousDecode: direct.usesContinuousWarmPreview
            )
            direct.applyPreviewPolicy(decision.panePolicy)
        }
    }

    /// Evaluates whether the iPad's active Wi-Fi IPv4 `/24` subnet matches saved cameras' last-known
    /// show subnet. Advisory only — clears automatically once any camera connects on the active router.
    public var showSubnetAudit: ShowSubnetAudit {
        ShowSubnetAudit.evaluate(
            localStationIP: localStationIP,
            cameras: allOrderedSessions.map {
                let status = $0.presentation.rosterStatus
                return SubnetCameraHost(
                    lastKnownHost: status.lastKnownHost,
                    isConnected: status.isConnected
                )
            }
        )
    }

    /// Evaluates frame rate consistency across all connected cameras, respecting global and
    /// per-camera intentional overrides. Advisory only — never blocks recording.
    public var frameRateAudit: FrameRateAudit {
        let samples = allOrderedSessions.map { session in
            let status = session.presentation.rosterStatus
            return FrameRateCameraSample(
                cameraID: session.cameraID,
                nickname: status.nickname,
                fps: status.frameRate,
                isConnected: status.isConnected,
                isOverrideAllowed: status.allowMixedFrameRateOverride
            )
        }
        return FrameRateAudit.evaluate(
            samples: samples,
            globalOverrideEnabled: kit.preferences.allowMixedFrameRates
        )
    }

    /// Toggles the show-level intentional mixed frame-rate override and persists to `ShowKit`.
    @discardableResult
    public func setGlobalMixedFrameRateOverride(_ allow: Bool) -> Bool {
        let ok = updatePreferences { prefs in
            prefs.allowMixedFrameRates = allow
        }
        if ok {
            activityLog.append("fps", "globalMixedFPSOverride=\(allow)", severity: .info)
        }
        return ok
    }

    /// Toggles a per-camera intentional mixed frame-rate override (e.g., slow-mo B-cam) and persists.
    @discardableResult
    public func setCameraMixedFrameRateOverride(_ id: UUID, allow: Bool) -> Bool {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == id }) else { return false }
        let previous = kit.cameras[idx]
        var updated = previous
        updated.allowMixedFrameRateOverride = allow
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previous
            return false
        }
        sessions[id]?.applyMetadataUpdate(updated)
        phoneSessions[id]?.applyMetadataUpdate(updated)
        activityLog.append("fps", "cameraOverride \(updated.nickname)=\(allow)", severity: .info)
        return true
    }

    /// Clears both the global and all per-camera mixed frame-rate overrides.
    @discardableResult
    public func resetAllMixedFrameRateOverrides() -> Bool {
        let previousKit = kit
        kit.preferences.allowMixedFrameRates = false
        for idx in kit.cameras.indices {
            kit.cameras[idx].allowMixedFrameRateOverride = false
        }
        guard persistKit() else {
            kit = previousKit
            return false
        }
        for cam in kit.cameras {
            sessions[cam.id]?.applyMetadataUpdate(cam)
            phoneSessions[cam.id]?.applyMetadataUpdate(cam)
        }
        activityLog.append("fps", "resetAllMixedFPSOverrides", severity: .info)
        return true
    }

    /// One-tap pre-roll alignment: updates ONLY frame rate while preserving each camera's current
    /// resolution and color profile. Touches only connected, confirmed-stopped, idle cameras whose
    /// known reported FPS differs from `targetFPS` and that do not have a per-camera override.
    @discardableResult
    public func alignIdleCamerasToFrameRate(_ targetFPS: PresetFrameRate) async -> PresetBatchResult {
        var eligible: [ManagedCameraSession] = []
        var skipped: [String] = []
        for session in allOrderedSessions {
            guard session.linkStatus.isConnected else { continue }
            if session.camera.allowMixedFrameRateOverride {
                skipped.append("\(session.camera.nickname): override")
                continue
            }
            guard let currentFPS = session.telemetry.frameRate else {
                skipped.append("\(session.camera.nickname): FPS unknown")
                continue
            }
            if abs(currentFPS - Double(targetFPS.rawValue)) <= FrameRateAudit.matchTolerance {
                continue
            }
            guard !session.isCommandInFlight && !session.isTestingCapabilities && !isRestoringCamera(session.cameraID) else {
                skipped.append("\(session.camera.nickname): busy")
                continue
            }
            guard session.telemetry.recording.isConfirmedStopped else {
                let reason = session.telemetry.recording.isConfirmedRecording ? "recording" : "state unknown"
                skipped.append("\(session.camera.nickname): \(reason)")
                continue
            }
            eligible.append(session)
        }

        let tasks = eligible.map { managed in
            Task { @MainActor () -> (String, DJIStationSession.DJISettingWriteOutcome) in
                switch managed {
                case .dji(let s):
                    let outcome = await s.setFrameRateOutcome(targetFPS)
                    return (s.camera.nickname, outcome)
                case .phone(let s):
                    let ok = await s.setFrameRate(targetFPS)
                    return (s.camera.nickname, ok ? .confirmed : .rejected(s.lastError ?? "rejected"))
                }
            }
        }
        var applied: [String] = []
        var pendingReadback: [String] = []
        for task in tasks {
            let (name, outcome) = await task.value
            switch outcome {
            case .confirmed:
                applied.append(name)
            case .acceptedAwaitingReadback:
                pendingReadback.append(name)
            case .rejected(let reason):
                skipped.append("\(name): \(reason)")
            }
        }

        let result = PresetBatchResult(
            presetName: "Align \(targetFPS.label)",
            appliedCameraNames: applied,
            pendingReadbackCameraNames: pendingReadback,
            skippedReasons: skipped
        )
        lastPresetSummary = result.summary
        lastPresetOutcomeSucceeded = result.skippedReasons.isEmpty
            && !result.appliedCameraNames.isEmpty
            && result.pendingReadbackCameraNames.isEmpty
        let alignEntryID = UUID()
        if !lastPresetOutcomeSucceeded {
            notifications.markEntryHandledByDedicatedBanner(alignEntryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "fps",
            result.summary,
            severity: lastPresetOutcomeSucceeded ? .info : .warning,
            id: alignEntryID
        )
        if lastPresetOutcomeSucceeded {
            notifications.post(
                category: "fps",
                message: result.summary,
                severity: .info,
                logToStore: false
            )
        }
        return result
    }

    /// Pushes a pre-roll camera preset concurrently to every connected, confirmed-stopped, idle
    /// camera and waits for camera ACK replies. Cameras that are recording, busy, offline, or in
    /// unknown state are skipped safely.
    @discardableResult
    public func applyPresetToAllIdle(_ preset: CameraPreset) async -> PresetBatchResult {
        var eligible: [ManagedCameraSession] = []
        var skipped: [String] = []
        for session in allOrderedSessions {
            guard session.linkStatus.isConnected else {
                skipped.append("\(session.camera.nickname): offline")
                continue
            }
            guard !session.isCommandInFlight && !session.isTestingCapabilities && !isRestoringCamera(session.cameraID) else {
                skipped.append("\(session.camera.nickname): busy")
                continue
            }
            guard session.telemetry.recording.isConfirmedStopped else {
                let reason = session.telemetry.recording.isConfirmedRecording ? "recording" : "state unknown"
                skipped.append("\(session.camera.nickname): \(reason)")
                continue
            }
            eligible.append(session)
        }

        let tasks = eligible.map { managed in
            Task { @MainActor () -> (String, DJIStationSession.DJISettingWriteOutcome) in
                switch managed {
                case .dji(let s):
                    let outcome = await s.applyPresetOutcome(preset)
                    return (s.camera.nickname, outcome)
                case .phone(let s):
                    let ok = await s.applyPreset(preset)
                    return (s.camera.nickname, ok ? .confirmed : .rejected(s.lastError ?? "rejected"))
                }
            }
        }
        var applied: [String] = []
        var pendingReadback: [String] = []
        for task in tasks {
            let (name, outcome) = await task.value
            switch outcome {
            case .confirmed:
                applied.append(name)
            case .acceptedAwaitingReadback:
                pendingReadback.append(name)
            case .rejected(let reason):
                skipped.append("\(name): \(reason)")
            }
        }

        let result = PresetBatchResult(
            presetName: preset.name,
            appliedCameraNames: applied,
            pendingReadbackCameraNames: pendingReadback,
            skippedReasons: skipped
        )
        lastPresetSummary = result.summary
        lastPresetOutcomeSucceeded = result.skippedReasons.isEmpty
            && !result.appliedCameraNames.isEmpty
            && result.pendingReadbackCameraNames.isEmpty
        let presetEntryID = UUID()
        if !lastPresetOutcomeSucceeded {
            notifications.markEntryHandledByDedicatedBanner(presetEntryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "preset",
            result.summary,
            severity: lastPresetOutcomeSucceeded ? .info : .warning,
            id: presetEntryID
        )
        if lastPresetOutcomeSucceeded {
            notifications.post(
                category: "preset",
                message: result.summary,
                severity: .info,
                logToStore: false
            )
        }
        return result
    }

    public func dismissPresetSummary() {
        lastPresetSummary = nil
        lastPresetOutcomeSucceeded = true
    }

    public func dismissStealthSummary() {
        lastStealthSummary = nil
    }

    public func dismissVenueAudioPresetResult() {
        lastVenueAudioPresetResult = nil
    }

    /// Validates a `VenueAudioPreset` candidate without mutating store state or `lastError`.
    public func validateVenueAudioPreset(_ preset: VenueAudioPreset) -> String? {
        let trimmed = VenueAudioPreset.cleanedName(preset.name)
        guard !trimmed.isEmpty else {
            return "Venue preset name cannot be empty."
        }
        guard trimmed.count <= 60 else {
            return "Venue preset name must be 60 characters or fewer."
        }
        let normalizedKey = trimmed.lowercased()
        if kit.venueAudioPresets.contains(where: {
            $0.id != preset.id
                && VenueAudioPreset.cleanedName($0.name).lowercased() == normalizedKey
        }) {
            return "A venue audio preset named \"\(trimmed)\" already exists."
        }
        return nil
    }

    /// Persists an updated `StagePlotLayout` inside `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func saveStagePlot(_ layout: StagePlotLayout) -> Bool {
        let previous = kit.stagePlot
        let normalized = layout.normalized()
        kit.stagePlot = normalized
        if !persistKit() {
            kit.stagePlot = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Applies an in-place mutation to `kit.stagePlot` and persists atomically with rollback on failure.
    @discardableResult
    public func updateStagePlot(_ mutate: (inout StagePlotLayout) -> Void) -> Bool {
        var draft = kit.stagePlot
        mutate(&draft)
        return saveStagePlot(draft)
    }

    /// Clears in-memory Stage Plot layout and Gimbal Auto-Aim undo/status history during explicit
    /// full local data erasure (`StageCamDataEraser.eraseAllLocalData`) without rewriting disk files.
    public func resetStagePlotAndAutoAimAfterDataErasure() {
        kit.stagePlot = StagePlotLayout()
        gimbalAutoAim.resetAfterDataErasure()
    }

    /// Saves or updates a named `VenueAudioPreset` inside `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func saveVenueAudioPreset(_ preset: VenueAudioPreset) -> Bool {
        if let validationError = validateVenueAudioPreset(preset) {
            lastError = validationError
            return false
        }
        let updated = preset.normalized()
        let previous = kit.venueAudioPresets
        if let idx = kit.venueAudioPresets.firstIndex(where: { $0.id == updated.id }) {
            kit.venueAudioPresets[idx] = updated
        } else {
            kit.venueAudioPresets.append(updated)
        }
        if !persistKit() {
            kit.venueAudioPresets = previous
            return false
        }
        lastError = nil
        activityLog.append("audioPreset", "Saved venue audio preset \"\(updated.name)\" (\(updated.dspSummary)).")
        return true
    }

    /// Deletes a saved `VenueAudioPreset` from `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func deleteVenueAudioPreset(_ id: UUID) -> Bool {
        guard let target = kit.venueAudioPresets.first(where: { $0.id == id }) else {
            lastError = "Venue audio preset not found."
            return false
        }
        let previous = kit.venueAudioPresets
        kit.venueAudioPresets.removeAll { $0.id == id }
        if !persistKit() {
            kit.venueAudioPresets = previous
            return false
        }
        lastError = nil
        activityLog.append("audioPreset", "Deleted venue audio preset \"\(target.name)\".")
        return true
    }

    /// Applies ONLY verified DJI pre-roll audio DSP settings (`setAudioChannel`, `setVocalBoost`,
    /// `setWindNoiseReduction`, `setDirectionalAudio`) from `preset` to idle connected DJI cameras
    /// with mandatory readback confirmation.
    ///
    /// Hard recording-safety invariant: refuses the entire batch before sending any wire packet if
    /// ANY connected camera in the kit is recording or in unknown recording state, or while a group
    /// recording command is in flight. Never transmits unverified dB gain wire bytes.
    @discardableResult
    public func applyVenueAudioPreset(_ preset: VenueAudioPreset) async -> VenueAudioPresetApplyResult {
        let displayName = VenueAudioPreset.sanitizedName(preset.name).isEmpty
            ? "Sound Check Audio"
            : VenueAudioPreset.sanitizedName(preset.name)

        guard !isApplyingVenueAudioPreset else {
            return VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: "Another venue audio preset apply is already in progress."
            )
        }

        guard preset.hasVerifiedDSPSettings else {
            let result = VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: "\"\(displayName)\" contains manual gain notes only — no DJI audio DSP controls to push."
            )
            lastVenueAudioPresetResult = result
            return result
        }

        // Hard recording-safety invariant: if a group command is active or ANY connected camera
        // is recording or in unknown recording state, refuse the entire batch immediately.
        if let safetyBlock = kitWidePreRollAudioSafetyBlockReason(presetDisplayName: displayName) {
            let result = VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: safetyBlock
            )
            lastVenueAudioPresetResult = result
            activityLog.append("audioPreset", safetyBlock, severity: .warning)
            return result
        }

        isApplyingVenueAudioPreset = true
        defer { isApplyingVenueAudioPreset = false }

        var eligible: [DJIStationSession] = []
        var outcomesByID: [UUID: VenueAudioCameraApplyOutcome] = [:]

        for managed in allOrderedSessions {
            switch managed {
            case .phone(let phoneSession):
                let reason = phoneSession.linkStatus.isConnected
                    ? "iPhone Camera Node — adjust audio gain on-device"
                    : "Offline"
                outcomesByID[phoneSession.cameraID] = VenueAudioCameraApplyOutcome(
                    cameraID: phoneSession.cameraID,
                    nickname: phoneSession.camera.nickname,
                    status: .skipped(reason: reason)
                )
            case .dji(let djiSession):
                guard djiSession.linkStatus.isConnected else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "Offline")
                    )
                    continue
                }
                guard !djiSession.isCommandInFlight,
                      !djiSession.isControlCommandInFlight,
                      !djiSession.isTestingCapabilities,
                      !djiSession.isMediaBrowseHoldingCamera,
                      !isRestoringCamera(djiSession.cameraID)
                else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "Camera busy")
                    )
                    continue
                }
                guard djiSession.controls.capabilities.hasAudioControls else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "\(djiSession.camera.modelName) has no verified DJI audio DSP controls")
                    )
                    continue
                }
                eligible.append(djiSession)
            }
        }

        let tasks = eligible.map { session in
            Task { @MainActor () -> VenueAudioCameraApplyOutcome in
                let status = await self.applyVerifiedAudioDSP(preset, presetDisplayName: displayName, to: session)
                return VenueAudioCameraApplyOutcome(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    status: status
                )
            }
        }
        for task in tasks {
            let outcome = await task.value
            outcomesByID[outcome.cameraID] = outcome
        }

        let orderedOutcomes = allOrderedSessions.compactMap { outcomesByID[$0.cameraID] }
        let result = VenueAudioPresetApplyResult(
            presetName: displayName,
            refusedReason: nil,
            outcomes: orderedOutcomes
        )
        lastVenueAudioPresetResult = result

        let entryID = UUID()
        if !result.isFullConfirmedSuccess {
            notifications.markEntryHandledByDedicatedBanner(entryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "audioPreset",
            result.summary,
            severity: result.isFullConfirmedSuccess ? .info : .warning,
            id: entryID
        )
        if result.isFullConfirmedSuccess {
            notifications.post(
                category: "audioPreset",
                message: result.summary,
                severity: .info,
                logToStore: false
            )
        }
        return result
    }

    private func kitWidePreRollAudioSafetyBlockReason(presetDisplayName: String) -> String? {
        if isGroupCommandInFlight || activeRecordingPreparationCount > 0 {
            return "Refused \(presetDisplayName): wait for the active group recording command to finish before applying audio settings."
        }
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        for managed in allOrderedSessions where managed.linkStatus.isConnected {
            if managed.telemetry.recording.isConfirmedRecording {
                recordingNames.append(managed.camera.nickname)
            } else if !managed.telemetry.recording.isConfirmedStopped {
                unknownNames.append(managed.camera.nickname)
            }
        }
        if !recordingNames.isEmpty || !unknownNames.isEmpty {
            var blocks: [String] = []
            if !recordingNames.isEmpty {
                blocks.append("recording: \(recordingNames.joined(separator: ", "))")
            }
            if !unknownNames.isEmpty {
                blocks.append("state unknown: \(unknownNames.joined(separator: ", "))")
            }
            return "Refused \(presetDisplayName): all connected cameras must be confirmed stopped (\(blocks.joined(separator: "; ")))."
        }
        return nil
    }

    private func applyVerifiedAudioDSP(
        _ preset: VenueAudioPreset,
        presetDisplayName: String,
        to session: DJIStationSession
    ) async -> VenueAudioCameraApplyStatus {
        let caps = session.controls.capabilities

        var expectedChannel: AudioChannel?
        var channelConfirmedDuringWrite = false
        var channelRevAfterWrite: UInt64 = 0

        var expectedVocal: VocalBoost?
        var vocalConfirmedDuringWrite = false
        var vocalRevAfterWrite: UInt64 = 0

        var expectedWind: WindNoiseReduction?
        var expectedDirectional: DirectionalAudio?
        var dspConfirmedDuringWrite = false
        var dspRevAfterWrite: UInt64 = 0

        var appliedControls: [String] = []
        var notes: [String] = []

        func verifyKitAndCameraSafety() -> String? {
            if let kitBlock = kitWidePreRollAudioSafetyBlockReason(presetDisplayName: presetDisplayName) {
                return kitBlock
            }
            guard session.linkStatus.isConnected else {
                return "\(session.camera.nickname) disconnected before audio settings finished."
            }
            guard session.telemetry.recording.isConfirmedStopped else {
                return "\(session.camera.nickname) recording state changed; stopped applying audio settings."
            }
            return nil
        }

        if let channel = preset.audioChannel {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsAudioChannel {
                let outcome = await session.controls.setAudioChannel(channel.djiValue)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Audio Channel write failed.")
                }
                expectedChannel = channel.djiValue
                channelConfirmedDuringWrite = (outcome == .confirmed)
                channelRevAfterWrite = session.readbackRevisions.audioChannel
                appliedControls.append(channel.label)
            } else {
                notes.append("Audio Channel unsupported on \(session.camera.modelName)")
            }
        }

        if let vocalBoost = preset.vocalBoostEnabled {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsVocalBoost {
                let target: VocalBoost = vocalBoost ? .on : .off
                let outcome = await session.controls.setVocalBoost(target)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Vocal Boost write failed.")
                }
                expectedVocal = target
                vocalConfirmedDuringWrite = (outcome == .confirmed)
                vocalRevAfterWrite = session.readbackRevisions.vocalBoost
                appliedControls.append("Vocal \(vocalBoost ? "On" : "Off")")
            } else {
                notes.append("Vocal Boost unsupported on \(session.camera.modelName)")
            }
        }

        // DJI couples Wind NR and Directional Mic into byte @2 of the 0x02/0x9F Audio DSP blob:
        // Wind NR Off clears directional patterns; Directional patterns require Wind NR On.
        // Capture `dspRevAfterWrite` AFTER the write finishes because `patchAndWriteAudioDSP`
        // performs a pre-write 0x02/0xA0 GET that increments `readbackRevisions.audioDsp`.
        if preset.windNoiseReductionEnabled == false {
            if preset.directionalAudio != nil {
                notes.append("Directional Mic omitted because Wind NR Off takes precedence on DJI DSP")
            }
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsWindNoiseReduction {
                let outcome = await session.controls.setWindNoiseReduction(.off)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR Off write failed.")
                }
                expectedWind = .off
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR Off")
            } else {
                notes.append("Wind NR unsupported on \(session.camera.modelName)")
            }
        } else if let directional = preset.directionalAudio {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsDirectionalAudio || session.controlState.directionalAudio != nil {
                let outcome = await session.controls.setDirectionalAudio(directional.djiValue)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Directional Mic write failed.")
                }
                expectedDirectional = directional.djiValue
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Mic \(directional.label)")
            } else if preset.windNoiseReductionEnabled == true, caps.supportsWindNoiseReduction {
                notes.append("Directional Mic unsupported on \(session.camera.modelName); applied Wind NR On")
                let outcome = await session.controls.setWindNoiseReduction(.on)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR On write failed.")
                }
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR On")
            } else {
                notes.append("Directional Mic unsupported on \(session.camera.modelName)")
            }
        } else if preset.windNoiseReductionEnabled == true {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsWindNoiseReduction {
                let outcome = await session.controls.setWindNoiseReduction(.on)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR On write failed.")
                }
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR On")
            } else {
                notes.append("Wind NR unsupported on \(session.camera.modelName)")
            }
        }

        guard !appliedControls.isEmpty else {
            return .skipped(reason: notes.first ?? "No supported audio DSP controls on \(session.camera.modelName).")
        }

        // Mandatory post-write readback confirmation pass via read-only GET probes.
        await session.controls.refreshState()

        var allConfirmed = true
        var mismatches: [String] = []

        if let expectedChannel {
            let fresh = channelConfirmedDuringWrite || session.readbackRevisions.audioChannel != channelRevAfterWrite
            if fresh && session.controlState.audioChannel == expectedChannel {
                // confirmed
            } else if fresh, let actual = session.controlState.audioChannel {
                mismatches.append("Audio Channel read back \(actual.label) (expected \(expectedChannel.label))")
            } else {
                allConfirmed = false
            }
        }

        if let expectedVocal {
            let fresh = vocalConfirmedDuringWrite || session.readbackRevisions.vocalBoost != vocalRevAfterWrite
            if fresh && session.controlState.vocalBoost == expectedVocal {
                // confirmed
            } else if fresh, let actual = session.controlState.vocalBoost {
                mismatches.append("Vocal Boost read back \(actual.label) (expected \(expectedVocal.label))")
            } else {
                allConfirmed = false
            }
        }

        if expectedWind != nil || expectedDirectional != nil {
            let fresh = dspConfirmedDuringWrite || session.readbackRevisions.audioDsp != dspRevAfterWrite
            if !fresh {
                allConfirmed = false
            } else {
                if let expectedWind, session.controlState.windNoiseReduction != expectedWind {
                    let actualLabel = session.controlState.windNoiseReduction?.label ?? "unknown"
                    mismatches.append("Wind NR read back \(actualLabel) (expected \(expectedWind.label))")
                }
                if let expectedDirectional, session.controlState.directionalAudio != expectedDirectional {
                    let actualLabel = session.controlState.directionalAudio?.label ?? "none"
                    mismatches.append("Directional Mic read back \(actualLabel) (expected \(expectedDirectional.label))")
                }
            }
        }

        if !mismatches.isEmpty {
            return .failed(reason: "Readback mismatch: \(mismatches.joined(separator: "; ")).")
        }
        return allConfirmed
            ? .confirmed(appliedControls: appliedControls, notes: notes)
            : .acceptedAwaitingReadback(appliedControls: appliedControls, notes: notes)
    }

    /// One-tap Auditorium Stealth Mode across all DJI station cameras in the kit.
    ///
    /// Targets only connected, idle, confirmed-stopped cameras that declare hardware-verified
    /// DUML stealth capabilities. Cameras that are recording, in unknown recording state,
    /// disconnected, busy, or lack verified DUML wire bytes are never sent speculative packets
    /// and are reported honestly in `AuditoriumStealthSummary`.
    @discardableResult
    public func applyAuditoriumStealthMode() async -> AuditoriumStealthSummary {
        let djiSessions = orderedSessions
        guard !isApplyingStealthMode else {
            let busyResults = djiSessions.map {
                DJIStealthCameraResult(
                    cameraID: $0.cameraID,
                    nickname: $0.camera.nickname,
                    modelName: $0.camera.modelName,
                    status: .skippedBusy
                )
            }
            return AuditoriumStealthSummary(results: busyResults)
        }

        isApplyingStealthMode = true
        defer { isApplyingStealthMode = false }

        var preclassified: [UUID: DJIStealthCameraResult] = [:]
        var eligible: [DJIStationSession] = []

        for session in djiSessions {
            if !session.linkStatus.isConnected {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedDisconnected
                )
                continue
            }
            if session.isCommandInFlight
                || session.isControlCommandInFlight
                || session.isTestingCapabilities
                || isRestoringCamera(session.cameraID)
            {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedBusy
                )
                continue
            }
            switch session.telemetry.recording {
            case .recording:
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecording
                )
                continue
            case .unknown:
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecordingStateUnknown
                )
                continue
            case .stopped:
                break
            }
            let cap = session.stealthCapability
            guard cap.isSupportedBody, cap.supportsAuditoriumStealth else {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .unsupported(cap.statusExplanation)
                )
                continue
            }
            eligible.append(session)
        }

        let tasks = eligible.map { session in
            Task { @MainActor in
                await session.applyAuditoriumStealthMode()
            }
        }
        var executed: [UUID: DJIStealthCameraResult] = [:]
        for task in tasks {
            let result = await task.value
            executed[result.cameraID] = result
        }

        let orderedResults: [DJIStealthCameraResult] = djiSessions.compactMap { session in
            executed[session.cameraID] ?? preclassified[session.cameraID]
        }
        let summary = AuditoriumStealthSummary(results: orderedResults)
        lastStealthSummary = summary
        let stealthEntryID = UUID()
        if !summary.isFullSuccess {
            notifications.markEntryHandledByDedicatedBanner(stealthEntryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "stealth",
            summary.summaryText,
            severity: summary.isFullSuccess ? .info : .warning,
            id: stealthEntryID
        )
        if summary.isFullSuccess {
            notifications.post(
                category: "stealth",
                message: summary.summaryText,
                severity: .info,
                logToStore: false
            )
        }
        return summary
    }

    /// Ordered DJI Osmo Action 6 (`0x0018`) sessions eligible for the Voice Control kill-switch.
    public var action6Sessions: [DJIStationSession] {
        orderedSessions.filter(\.voiceControlCapability.isSupported)
    }

    public func dismissVoiceControlSummary() {
        lastVoiceControlSummary = nil
    }

    /// Queries Voice Control status (`0x02/0x8E` PID `0x000A`) on connected, idle, confirmed-stopped
    /// Action 6 (`0x0018`) cameras only. Never transmits to non-Action-6, recording, or unknown bodies.
    /// Uses structured concurrency so parent cancellation propagates immediately.
    public func queryAction6VoiceControl() async {
        let eligible = action6Sessions.filter { session in
            session.linkStatus.isConnected
                && session.telemetry.recording.isConfirmedStopped
                && !session.isCommandInFlight
                && !session.isControlCommandInFlight
                && !session.isTestingCapabilities
                && !isRestoringCamera(session.cameraID)
        }
        guard !eligible.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for session in eligible {
                group.addTask {
                    _ = await session.queryVoiceControlState()
                }
            }
        }
    }

    /// One-tap pre-show Action 6 (`0x0018`) Voice Control kill-switch (`0x02/0x8E` PID `0x000A = 00`)
    /// with strict `0x00` ACK + GET readback verification.
    ///
    /// Separate from Auditorium Stealth (LEDs/beeps). Only targets Action 6 (`0x0018`) cameras and
    /// strictly skips recording, unknown-state, offline, or busy bodies without sending packets.
    @discardableResult
    public func disableAction6VoiceControl() async -> DJIVoiceControlBatchSummary {
        let targets = action6Sessions
        guard !isApplyingVoiceControlKillSwitch else {
            let busyResults = targets.map {
                DJIVoiceControlCameraResult(
                    cameraID: $0.cameraID,
                    nickname: $0.camera.nickname,
                    modelName: $0.camera.modelName,
                    status: .skippedBusy
                )
            }
            return DJIVoiceControlBatchSummary(results: busyResults)
        }

        isApplyingVoiceControlKillSwitch = true
        defer { isApplyingVoiceControlKillSwitch = false }

        var preclassified: [UUID: DJIVoiceControlCameraResult] = [:]
        var eligible: [DJIStationSession] = []

        for session in targets {
            if !session.linkStatus.isConnected {
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedDisconnected
                )
                continue
            }
            if session.isCommandInFlight
                || session.isControlCommandInFlight
                || session.isTestingCapabilities
                || isRestoringCamera(session.cameraID)
            {
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedBusy
                )
                continue
            }
            switch session.telemetry.recording {
            case .recording:
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecording
                )
                continue
            case .unknown:
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecordingStateUnknown
                )
                continue
            case .stopped:
                break
            }
            eligible.append(session)
        }

        var executed: [UUID: DJIVoiceControlCameraResult] = [:]
        await withTaskGroup(of: DJIVoiceControlCameraResult.self) { group in
            for session in eligible {
                let cameraID = session.cameraID
                let nickname = session.camera.nickname
                let modelName = session.camera.modelName
                group.addTask {
                    let outcome = await session.disableVoiceControl()
                    let status: DJIVoiceControlCameraResult.Status
                    switch outcome {
                    case .confirmedOff:
                        status = .confirmedOff
                    case .readbackMismatch(let reported):
                        status = .readbackMismatch(reported: reported)
                    case .unsupported(let reason):
                        status = .unsupported(reason)
                    case .skippedRecording:
                        status = .skippedRecording
                    case .skippedRecordingStateUnknown:
                        status = .skippedRecordingStateUnknown
                    case .skippedDisconnected:
                        status = .skippedDisconnected
                    case .skippedBusy:
                        status = .skippedBusy
                    default:
                        status = .failed(outcome.userMessage ?? "Voice Control disable failed.")
                    }
                    return DJIVoiceControlCameraResult(
                        cameraID: cameraID,
                        nickname: nickname,
                        modelName: modelName,
                        status: status
                    )
                }
            }
            for await result in group {
                executed[result.cameraID] = result
            }
        }

        let orderedResults: [DJIVoiceControlCameraResult] = targets.compactMap { session in
            executed[session.cameraID] ?? preclassified[session.cameraID]
        }
        let summary = DJIVoiceControlBatchSummary(results: orderedResults)
        lastVoiceControlSummary = summary
        SessionLogStore.shared.append("voiceControlSafety", summary.summaryText)
        return summary
    }

    /// Validates a preset candidate without mutating store state or `lastError`.
    public func validatePreset(_ preset: CameraPreset) -> String? {
        let trimmed = Self.sanitizedPresetName(preset.name)
        guard !trimmed.isEmpty else {
            return "Preset name cannot be empty."
        }
        guard trimmed.count <= 60 else {
            return "Preset name must be 60 characters or fewer."
        }
        let normalizedKey = trimmed.lowercased()
        if kit.presets.contains(where: {
            $0.id != preset.id
                && Self.sanitizedPresetName($0.name).lowercased() == normalizedKey
        }) {
            return "A preset named \"\(trimmed)\" already exists."
        }
        return nil
    }

    private static func sanitizedPresetName(_ name: String) -> String {
        name
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public func savePreset(_ preset: CameraPreset) -> Bool {
        if let validationError = validatePreset(preset) {
            lastError = validationError
            return false
        }
        var updated = preset
        updated.name = Self.sanitizedPresetName(preset.name)
        let previous = kit.presets
        if let idx = kit.presets.firstIndex(where: { $0.id == updated.id }) {
            kit.presets[idx] = updated
        } else {
            kit.presets.append(updated)
        }
        if !persistKit() {
            kit.presets = previous
            return false
        }
        lastError = nil
        return true
    }

    @discardableResult
    public func deletePreset(_ id: UUID) -> Bool {
        guard kit.presets.contains(where: { $0.id == id }) else {
            lastError = "Preset not found."
            return false
        }
        guard kit.presets.count > 1 else {
            lastError = "Keep at least one camera preset."
            return false
        }
        let previous = kit.presets
        kit.presets.removeAll { $0.id == id }
        if !persistKit() {
            kit.presets = previous
            return false
        }
        lastError = nil
        return true
    }

    // MARK: - Shot Recall Presets (Gimbal & Lens Framing)

    /// Returns the ordered Shot Recall presets saved for `cameraID`.
    public func shotPresets(for cameraID: UUID) -> [ShotRecallPreset] {
        kit.cameras.first(where: { $0.id == cameraID })?.shotPresets ?? []
    }

    /// Returns the hardware-derived Shot Recall capability for `cameraID`.
    public func shotRecallCapability(for cameraID: UUID) -> ShotRecallCapability {
        if let dji = sessions[cameraID] {
            return dji.shotRecallCapability
        }
        if let phone = phoneSessions[cameraID] {
            return phone.shotRecallCapability
        }
        if let cam = kit.cameras.first(where: { $0.id == cameraID }) {
            return ShotRecallCapability.make(for: cam)
        }
        return .unsupported(reason: "Camera not found in active show kit.")
    }

    /// Adds a new Shot Recall preset or updates an existing one (by `id`) for `cameraID`,
    /// enforcing per-model capability sanitization, the max-5 cap, and atomic persistence.
    @discardableResult
    public func saveShotPreset(_ preset: ShotRecallPreset, for cameraID: UUID) -> Bool {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == cameraID }) else {
            lastError = "Camera not found in active show kit."
            return false
        }
        let cap = shotRecallCapability(for: cameraID)
        guard cap.isSupported else {
            lastError = cap.summaryReason
            return false
        }

        let cleaned = preset.sanitized(for: cap)
        guard !cleaned.name.isEmpty else {
            lastError = "Shot preset name cannot be empty."
            return false
        }
        guard cleaned.hasActionableTarget else {
            lastError = "Configure at least a gimbal position, optical lens, or zoom stop."
            return false
        }

        let previousCamera = kit.cameras[idx]
        var updated = previousCamera
        var framingChanged = false
        if let existingIdx = updated.shotPresets.firstIndex(where: { $0.id == cleaned.id }) {
            let old = updated.shotPresets[existingIdx]
            framingChanged = old.gimbalFraming != cleaned.gimbalFraming
                || old.opticalLensID != cleaned.opticalLensID
                || old.zoomFactor != cleaned.zoomFactor
            updated.shotPresets[existingIdx] = cleaned
        } else {
            guard updated.shotPresets.count < ShotRecallPreset.maxPresetsPerCamera else {
                lastError = "Maximum \(ShotRecallPreset.maxPresetsPerCamera) shot presets per camera."
                return false
            }
            updated.shotPresets.append(cleaned)
        }

        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previousCamera
            return false
        }
        sessions[cameraID]?.applyMetadataUpdate(updated)
        phoneSessions[cameraID]?.applyMetadataUpdate(updated)
        if framingChanged {
            sessions[cameraID]?.clearActiveShotPresetIfMatches(cleaned.id)
            phoneSessions[cameraID]?.clearActiveShotPresetIfMatches(cleaned.id)
        }
        activityLog.append("shotRecall", "saved \(cleaned.name) for \(updated.nickname)", severity: .info)
        notifications.post(
            category: "shotRecall",
            message: "Saved shot \(cleaned.name) for \(updated.nickname)",
            severity: .info,
            logToStore: false
        )
        lastError = nil
        return true
    }

    /// Renames one saved Shot Recall preset on `cameraID` with atomic persistence.
    @discardableResult
    public func renameShotPreset(_ presetID: UUID, to newName: String, for cameraID: UUID) -> Bool {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == cameraID }) else {
            lastError = "Camera not found in active show kit."
            return false
        }
        let cleanedName = ShotRecallPreset.sanitizeName(newName)
        guard !cleanedName.isEmpty else {
            lastError = "Shot preset name cannot be empty."
            return false
        }
        let previousCamera = kit.cameras[idx]
        var updated = previousCamera
        guard let presetIdx = updated.shotPresets.firstIndex(where: { $0.id == presetID }) else {
            lastError = "Shot preset not found."
            return false
        }
        updated.shotPresets[presetIdx].name = cleanedName
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previousCamera
            return false
        }
        sessions[cameraID]?.applyMetadataUpdate(updated)
        phoneSessions[cameraID]?.applyMetadataUpdate(updated)
        lastError = nil
        return true
    }

    /// Moves a saved Shot Recall preset up (`offset < 0`) or down (`offset > 0`) in slot order.
    @discardableResult
    public func moveShotPreset(_ presetID: UUID, offset: Int, for cameraID: UUID) -> Bool {
        guard offset != 0,
              let idx = kit.cameras.firstIndex(where: { $0.id == cameraID })
        else { return false }
        let previousCamera = kit.cameras[idx]
        var updated = previousCamera
        guard let currentIdx = updated.shotPresets.firstIndex(where: { $0.id == presetID }) else {
            return false
        }
        let targetIdx = currentIdx + offset
        guard updated.shotPresets.indices.contains(targetIdx) else { return false }
        let item = updated.shotPresets.remove(at: currentIdx)
        updated.shotPresets.insert(item, at: targetIdx)

        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previousCamera
            return false
        }
        sessions[cameraID]?.applyMetadataUpdate(updated)
        phoneSessions[cameraID]?.applyMetadataUpdate(updated)
        lastError = nil
        return true
    }

    /// Reorders all saved Shot Recall presets for `cameraID` according to `orderedIDs`.
    @discardableResult
    public func reorderShotPresets(for cameraID: UUID, orderedIDs: [UUID]) -> Bool {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == cameraID }) else { return false }
        let previousCamera = kit.cameras[idx]
        let existing = previousCamera.shotPresets
        guard !existing.isEmpty else { return false }

        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var reordered: [ShotRecallPreset] = []
        for id in orderedIDs where seen.insert(id).inserted {
            if let preset = byID[id] {
                reordered.append(preset)
            }
        }
        for preset in existing where seen.insert(preset.id).inserted {
            reordered.append(preset)
        }
        guard reordered != existing else { return true }

        var updated = previousCamera
        updated.shotPresets = reordered
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previousCamera
            return false
        }
        sessions[cameraID]?.applyMetadataUpdate(updated)
        phoneSessions[cameraID]?.applyMetadataUpdate(updated)
        lastError = nil
        return true
    }

    /// Deletes one saved Shot Recall preset from `cameraID` with atomic persistence.
    @discardableResult
    public func deleteShotPreset(_ presetID: UUID, for cameraID: UUID) -> Bool {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == cameraID }) else { return false }
        let previousCamera = kit.cameras[idx]
        var updated = previousCamera
        let originalCount = updated.shotPresets.count
        updated.shotPresets.removeAll { $0.id == presetID }
        guard updated.shotPresets.count != originalCount else { return false }

        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previousCamera
            return false
        }
        sessions[cameraID]?.applyMetadataUpdate(updated)
        sessions[cameraID]?.clearActiveShotPresetIfMatches(presetID)
        phoneSessions[cameraID]?.applyMetadataUpdate(updated)
        phoneSessions[cameraID]?.clearActiveShotPresetIfMatches(presetID)
        lastError = nil
        return true
    }

    /// Recalls a saved Shot Recall preset on `cameraID`, routing through its serial session gate.
    @discardableResult
    public func recallShotPreset(_ presetID: UUID, for cameraID: UUID) async -> ShotRecallResult {
        guard let camera = kit.cameras.first(where: { $0.id == cameraID }) else {
            return ShotRecallResult(
                presetID: presetID,
                presetName: "Shot",
                outcome: .blockedUnsupported("Camera not found in active show kit."),
                gimbalStage: .skipped(reason: "Not found"),
                lensOrZoomStage: .skipped(reason: "Not found"),
                summaryMessage: "Camera not found in active show kit."
            )
        }
        guard let preset = camera.shotPresets.first(where: { $0.id == presetID }) else {
            let reason = "Shot preset not found on \(camera.nickname)."
            return ShotRecallResult(
                presetID: presetID,
                presetName: "Shot",
                outcome: .failed(reason),
                gimbalStage: .skipped(reason: "Not found"),
                lensOrZoomStage: .skipped(reason: "Not found"),
                summaryMessage: reason
            )
        }
        if let dji = sessions[cameraID] {
            return await dji.recallShotPreset(preset)
        }
        if let phone = phoneSessions[cameraID] {
            return await phone.recallShotPreset(preset)
        }
        let cap = ShotRecallCapability.make(for: camera)
        return ShotRecallResult(
            presetID: preset.id,
            presetName: preset.name,
            outcome: .blockedUnsupported(cap.summaryReason),
            gimbalStage: .skipped(reason: "Unsupported"),
            lensOrZoomStage: .skipped(reason: "Unsupported"),
            summaryMessage: cap.summaryReason
        )
    }

    // MARK: - Private helpers

    private func managedSession(for id: UUID) -> ManagedCameraSession? {
        if let dji = sessions[id] { return .dji(dji) }
        if let phone = phoneSessions[id] { return .phone(phone) }
        return nil
    }

    private func upsertCamera(_ saved: KitCamera, replaceSession: Bool) {
        if let idx = kit.cameras.firstIndex(where: { $0.id == saved.id }) {
            kit.cameras[idx] = saved
        } else {
            kit.cameras.append(saved)
        }
        var didReplaceSession = false
        switch saved.family {
        case .djiStation:
            if replaceSession {
                didReplaceSession = true
                activeTakeParticipantTokens.removeValue(forKey: saved.id)
                inlinePreviewEnabledIDs.remove(saved.id)
                if expandedInlinePreviewCameraID == saved.id {
                    expandedInlinePreviewCameraID = nil
                }
                sessions[saved.id]?.disconnect()
                sessions[saved.id] = makeSession(for: saved)
            } else if sessions[saved.id] == nil {
                sessions[saved.id] = makeSession(for: saved)
            }
        case .iPhoneCamera:
            if replaceSession {
                didReplaceSession = true
                activeTakeParticipantTokens.removeValue(forKey: saved.id)
                inlinePreviewEnabledIDs.remove(saved.id)
                if expandedInlinePreviewCameraID == saved.id {
                    expandedInlinePreviewCameraID = nil
                }
                phoneSessions[saved.id]?.disconnect()
                if let created = makePhoneSession(for: saved) {
                    phoneSessions[saved.id] = created
                }
            } else if phoneSessions[saved.id] == nil, let created = makePhoneSession(for: saved) {
                phoneSessions[saved.id] = created
            }
        default:
            break
        }
        if didReplaceSession {
            refreshLivePreviewPolicies()
        }
        persistKit()
        _ = reconcileGearInventory()
        virtualSwitcher?.reconcileCameras()
    }

    @MainActor
    private final class WeakSessionRef<Session: AnyObject> {
        weak var value: Session?
    }

    private func makePhoneSession(for saved: KitCamera) -> PhoneCameraSession? {
        guard let phoneTransport else { return nil }
        let ownerRef = WeakSessionRef<PhoneCameraSession>()
        let session = PhoneCameraSession(
            camera: saved,
            transport: phoneTransport,
            controllerID: controllerID,
            controllerName: "StageCam Controller",
            authTokenProvider: { [weak self] in
                guard let self, let owner = ownerRef.value, self.phoneSessions[saved.id] === owner else {
                    return nil
                }
                return self.loadPhoneAuthToken(for: saved.id)
            },
            onCameraUpdated: { [weak self] updated in
                guard let self, let owner = ownerRef.value, self.phoneSessions[updated.id] === owner else {
                    return
                }
                if let idx = self.kit.cameras.firstIndex(where: { $0.id == updated.id }) {
                    var merged = updated
                    merged.inlinePreviewPreferenceOverride = self.kit.cameras[idx].inlinePreviewPreferenceOverride
                    self.kit.cameras[idx] = merged
                    self.persistKit()
                }
            },
            timing: phoneTiming,
            logStore: activityLog
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = { [weak self] in
            guard let self else { return nil }
            return self.gearInventory.units.first(where: { unit in
                unit.id == saved.id || (saved.bleIdentifier != nil && unit.bleIdentifier == saved.bleIdentifier)
            })?.lastSeenFirmware
        }
        session.takeContextProvider = { [weak self, weak session] in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return nil }
            return self.makePhoneTakeContext(for: session.camera, activeTake: self.activeTake)
        }
        session.reconnectTakeReconciliationProvider = { [weak self, weak session] liveTakeID in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return nil }
            guard let take = self.activeTake, take.stoppedAtUTC == nil else { return nil }
            guard let token = self.activeTakeParticipantTokens[saved.id] else { return nil }
            if let expected = token.phoneTakeID, let liveTakeID, expected != liveTakeID {
                return nil
            }
            guard self.isParticipantContinuousInActiveTake(session: .phone(session)) else {
                return nil
            }
            let context = self.makePhoneTakeContext(for: session.camera, activeTake: take)
            let cues = take.markers.map(PhoneNodeCuePayload.init(from:))
            return (context, cues)
        }
        session.onRecordingWillStart = { [weak self] in
            guard let self else { return }
            self.activeRecordingPreparationCount += 1
            defer { self.activeRecordingPreparationCount = max(0, self.activeRecordingPreparationCount - 1) }
            await self.directSoftAP.cancelAndDrainPendingEntryForRecording()
            await self.currentWiFiCommissioning.cancelAndDrainForRecording()
            await self.mediaOffload.cancelAndDrainForRecording()
        }
        session.onRecordingStateChanged = { [weak self, weak session] nextState in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return }
            if nextState.isConfirmedRecording || (session.linkStatus.isConnected && nextState == .unknown) {
                self.directSoftAP.cancelPendingEntryForRecording()
                self.currentWiFiCommissioning.cancelForRecording()
                self.mediaOffload.cancelActiveTransfersForRecording()
            } else if nextState.isConfirmedStopped {
                self.recordParticipantStopSnapshotIfNeeded(for: .phone(session))
            }
        }
        session.onLinkDropped = { [weak self, weak session] in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return }
            self.handleSessionLinkDropped(for: saved.id)
        }
        session.onLinkConnected = { [weak self, weak session] in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return }
            self.handleSessionLinkConnected(for: saved.id)
        }
        session.onAlertTelemetryChanged = { [weak self, weak session] in
            guard let self, let session, self.phoneSessions[saved.id] === session else { return }
            self.handleAlertTelemetryChanged()
        }
        let paneIndex = kit.cameras.firstIndex(where: { $0.id == saved.id }) ?? phoneSessions.count
        session.applyPreviewPolicy(
            PreviewThermalPolicy.policy(
                for: thermalLevel,
                paneIndex: paneIndex
            )
        )
        return session
    }

    private func makeSession(for saved: KitCamera) -> DJIStationSession {
        let ownerRef = WeakSessionRef<DJIStationSession>()
        let session = DJIStationSession(
            camera: saved,
            transport: transport,
            bluetoothGate: bluetoothGate,
            claimedHosts: { [weak self] in self?.claimedHosts(excludingCameraID: saved.id) ?? [] },
            showNetworkCredentials: { [weak self] in
                guard let self else { return nil }
                // Hard Direct SoftAP invariant: never fetch SHOW credentials or BLE-commission any
                // camera while Direct SoftAP mode is active or entering.
                guard !self.directSoftAP.isDirectModeActive && !self.directSoftAP.state.isBusy else {
                    return nil
                }
                let ssid = self.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ssid.isEmpty else { return nil }
                let password = try self.loadShowNetworkPassword() ?? ""
                return (ssid: ssid, password: password)
            },
            onCameraUpdated: { [weak self] updated in
                guard let self, let owner = ownerRef.value, self.sessions[updated.id] === owner else {
                    return
                }
                if let idx = self.kit.cameras.firstIndex(where: { $0.id == updated.id }) {
                    var merged = updated
                    merged.inlinePreviewPreferenceOverride = self.kit.cameras[idx].inlinePreviewPreferenceOverride
                    self.kit.cameras[idx] = merged
                    self.persistKit()
                    _ = self.reconcileGearInventory()
                }
            },
            onFirmwareObserved: { [weak self] cameraID, _ in
                guard let self, let owner = ownerRef.value, self.sessions[cameraID] === owner else {
                    return
                }
                _ = self.reconcileGearInventory()
            },
            timing: timing,
            logStore: activityLog,
            stealthWireProfileOverride: stealthWireProfileProvider?(saved)
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = { [weak self] in
            guard let self else { return nil }
            return self.gearInventory.units.first(where: { unit in
                unit.id == saved.id || (saved.bleIdentifier != nil && unit.bleIdentifier == saved.bleIdentifier)
            })?.lastSeenFirmware
        }
        session.onRecordingWillStart = { [weak self] in
            guard let self else { return }
            self.activeRecordingPreparationCount += 1
            defer { self.activeRecordingPreparationCount = max(0, self.activeRecordingPreparationCount - 1) }
            await self.directSoftAP.cancelAndDrainPendingEntryForRecording()
            await self.currentWiFiCommissioning.cancelAndDrainForRecording()
            await self.mediaOffload.cancelAndDrainForRecording()
        }
        session.onRecordingElapsedObserved = { [weak self, weak session] elapsedSec in
            guard let self, let session, self.sessions[saved.id] === session else { return }
            self.recordParticipantElapsedObserved(cameraID: saved.id, elapsedSeconds: elapsedSec)
        }
        session.onRecordingStateChanged = { [weak self, weak session] nextState in
            guard let self, let session, self.sessions[saved.id] === session else { return }
            if nextState.isConfirmedRecording || (session.linkStatus.isConnected && nextState == .unknown) {
                self.directSoftAP.cancelPendingEntryForRecording()
                let isInitialConnectHandshake = session.status0280ObservationCount == 0
                    && self.currentWiFiCommissioning.isInternallyConnectingCamera(session.cameraID)
                if nextState.isConfirmedRecording || !isInitialConnectHandshake {
                    self.currentWiFiCommissioning.cancelForRecording()
                }
                self.mediaOffload.cancelActiveTransfersForRecording()
            } else if nextState.isConfirmedStopped {
                self.recordParticipantStopSnapshotIfNeeded(for: .dji(session))
            }
        }
        session.onLinkDropped = { [weak self, weak session] in
            guard let self, let session, self.sessions[saved.id] === session else { return }
            self.handleSessionLinkDropped(for: saved.id)
        }
        session.onLinkConnected = { [weak self, weak session] in
            guard let self, let session, self.sessions[saved.id] === session else { return }
            self.handleSessionLinkConnected(for: saved.id)
        }
        session.onAlertTelemetryChanged = { [weak self, weak session] in
            guard let self, let session, self.sessions[saved.id] === session else { return }
            self.handleAlertTelemetryChanged()
        }
        let paneIndex = kit.cameras.firstIndex(where: { $0.id == saved.id }) ?? sessions.count
        session.applyPreviewPolicy(
            PreviewThermalPolicy.policy(
                for: thermalLevel,
                paneIndex: paneIndex,
                continuousDecode: session.usesContinuousWarmPreview
            )
        )
        return session
    }

    @discardableResult
    private func persistGearInventory() -> Bool {
        if let loadError = gearInventoryLoadError {
            lastError = "\(loadError) Reload or explicitly reset Gear Inventory before saving changes."
            return false
        }
        do {
            try gearInventoryStore.save(gearInventory)
            return true
        } catch {
            lastError = "Failed to save gear inventory: \(error.localizedDescription)"
            return false
        }
    }

    /// Current per-camera battery and storage alert snapshots in show-kit display order.
    /// Reads ONLY `presentation.rosterStatus`, `presentation.battery`, and `presentation.storage`
    /// so 1 Hz REC elapsed-seconds ticks and link throughput updates never invalidate alert observers.
    public var cameraAlertSnapshots: [CameraAlertSnapshot] {
        let prefs = kit.preferences
        return allOrderedSessions.map { session in
            let presentation = session.presentation
            let status = presentation.rosterStatus
            return CameraAlertSnapshot(
                cameraID: session.cameraID,
                nickname: status.nickname,
                role: status.role,
                isConnected: status.isConnected,
                battery: presentation.battery,
                storage: presentation.storage,
                preferences: prefs
            )
        }
    }

    /// Consumes and clears the latest pending haptic event so subsequent alerts start fresh
    /// without downgrading an unconsumed critical haptic.
    @discardableResult
    public func consumePendingCameraAlertHapticEvent() -> CameraAlertHapticEvent? {
        guard let event = latestCameraAlertHapticEvent else { return nil }
        latestCameraAlertHapticEvent = nil
        return event
    }

    private func handleAlertTelemetryChanged() {
        let result = evaluateCameraAlertTransitions()
        if result.worstNewBatteryAlert > .normal || result.worstNewStorageAlert >= .critical {
            cameraAlertHapticSequence &+= 1
            let incomingCritical = result.worstNewBatteryAlert == .critical
                || result.worstNewStorageAlert >= .critical
            let preservedCritical = (latestCameraAlertHapticEvent?.isCritical ?? false) || incomingCritical
            latestCameraAlertHapticEvent = CameraAlertHapticEvent(
                sequence: cameraAlertHapticSequence,
                isCritical: preservedCritical
            )
        }
    }

    /// Lightweight transition keys so SwiftUI views only re-evaluate Activity Log transitions
    /// when connectivity, battery/storage alert thresholds, or recovery hysteresis boundaries change.
    public var cameraAlertTransitionKeys: [CameraAlertTransitionKey] {
        cameraAlertSnapshots.map { snapshot in
            CameraAlertTransitionKey(
                cameraID: snapshot.cameraID,
                isConnected: snapshot.isConnected,
                batteryAlertLevel: snapshot.batteryAlertLevel,
                storageAlertLevel: snapshot.storageAlertLevel,
                isBatteryClearOfHysteresis: CameraAlertTransitionTracker.hasBatteryRecoveredClearly(snapshot: snapshot),
                isStorageClearOfHysteresis: CameraAlertTransitionTracker.hasStorageRecoveredClearly(snapshot: snapshot)
            )
        }
    }

    /// Evaluates battery and storage threshold transitions across all configured cameras, emitting
    /// deduplicated named `.warning`/`.critical` entries to `activityLog` (and updating
    /// `notifications.unreadAlertCount`) only when a camera newly escalates.
    @discardableResult
    public func evaluateCameraAlertTransitions() -> CameraAlertTransitionTracker.TransitionResult {
        let result = cameraAlertTransitionTracker.update(snapshots: cameraAlertSnapshots)
        for event in result.events {
            let entryID = UUID()
            if event.severity == .critical {
                // Dedicated critical battery/storage banners in ControllerView & WoodstockMosaicView
                // present live aggregate state, so suppress a duplicate pinned banner while still
                // logging the named event and incrementing `notifications.unreadAlertCount`.
                notifications.markEntryHandledByDedicatedBanner(entryID)
                notifications.dismissInfoToast()
            }
            activityLog.append(
                event.rawCategory,
                event.message,
                severity: event.severity,
                id: entryID
            )
        }
        return result
    }

    private func claimedHosts(excludingCameraID excludedID: UUID? = nil) -> Set<String> {
        var hosts = Set<String>()
        for (id, session) in sessions where id != excludedID {
            if case .connected(let host) = session.linkStatus {
                hosts.insert(host)
            }
        }
        for (id, session) in phoneSessions where id != excludedID {
            if case .connected(let host) = session.linkStatus {
                hosts.insert(host)
            }
        }
        return hosts
    }

    @discardableResult
    private func persistKit() -> Bool {
        if let loadError = showKitLoadError {
            lastError = "\(loadError) Retry loading or explicitly reset Show Kit before saving changes."
            return false
        }
        kitSaveRevision &+= 1
        do {
            try persistence.save(kit)
            return true
        } catch {
            lastError = "Failed to save kit: \(error.localizedDescription)"
            return false
        }
    }

    /// Strict dotted-quad IPv4 check matching `inet_pton` (ASCII digits only, no signs or leading zeros).
    public static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return false }
            guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return false }
            if part.count > 1, part.first == "0" { return false }
            guard let num = Int(part), (0...255).contains(num) else { return false }
            octets.append(num)
        }
        return octets[0] > 0 && octets[0] < 224 && octets[0] != 127
    }
}
