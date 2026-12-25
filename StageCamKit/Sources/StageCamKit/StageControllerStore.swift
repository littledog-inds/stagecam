import Foundation
import Observation
#if canImport(Network)
import Network
#endif
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam

/// Identifies the sole SwiftUI view currently owning the `pendingStopAllPlan` confirmation dialog
/// so `ControllerView` and `WoodstockMosaicView` never compete to present or dismiss it.
public enum StopAllDialogPresenter: Equatable, Hashable, Sendable {
    case controller
    case woodstock
}

/// Top-level `@MainActor` controller coordinating the minimal saved kit, Keychain-backed `SHOW`
/// credentials, BLE discovery/station commissioning, Bonjour iPhone Camera Node discovery,
/// manual IP fallback, and active multi-vendor sessions.
@MainActor
@Observable
public final class StageControllerStore {
    public static let showPasswordAccount = "show-network-password"
    public static let memoryWarningRetainedLogEntries = PreviewCoordinator.memoryWarningRetainedLogEntries
    public static func phoneAuthAccount(for cameraID: UUID) -> String {
        "phone-node-auth-\(cameraID.uuidString)"
    }

    public internal(set) var kit: ShowKit {
        didSet {
            reconcileRoster()
        }
    }
    public internal(set) var localStationIP: String?
    public internal(set) var sessions: [UUID: DJIStationSession] = [:] {
        didSet {
            reconcileRoster()
        }
    }
    public internal(set) var phoneSessions: [UUID: PhoneCameraSession] = [:] {
        didSet {
            reconcileRoster()
        }
    }
    /// Structural camera roster that rebuilds and notifies observers ONLY on kit membership,
    /// session identity, or Woodstock pane-order changes (never on telemetry, timer, or preference edits).
    public let roster = CameraRoster()
    public internal(set) var discoveredCameras: [DJIDiscoveredCamera] = []
    public internal(set) var discoveredPhoneNodes: [PhoneCameraDiscoveredNode] = []
    public internal(set) var isScanningBLE = false
    public internal(set) var isBrowsingPhoneNodes = false
    public internal(set) var commissioningStatus: String?
    public internal(set) var restoringCameraIDs: Set<UUID> = []
    public internal(set) var isGroupCommandInFlight = false
    public internal(set) var isConnectingAll = false
    public internal(set) var lastGroupSummary: String?
    public internal(set) var lastGroupOutcomeSucceeded = true
    public internal(set) var lastGroupExclusions: [GroupExclusion] = []
    public internal(set) var groupOutcomeSequence: UInt64 = 0
    public internal(set) var pendingStopAllPlan: PendingGroupStopPlan?
    public internal(set) var pendingStopAllPresenter: StopAllDialogPresenter?
    public internal(set) var lastError: String?
    /// Non-nil when `show-kit.json` failed to load; locks `persistKit()` until reloaded or explicitly
    /// reset so corrupt/unreadable saved show-kit data is never silently overwritten.
    public internal(set) var showKitLoadError: String? {
        didSet { takeCoordinator?.bumpTakeSidecarRevision() }
    }
    /// Preserved `.corrupt` backup file URL when `show-kit.json` failed to load, if backed by a file.
    public internal(set) var showKitCorruptBackupURL: URL?
    public internal(set) var previewCoordinator: PreviewCoordinator!
    public internal(set) var sessionFactory: CameraSessionFactory!

    public var isWoodstockPreviewActive: Bool { previewCoordinator.isWoodstockPreviewActive }
    public var woodstockSoloCameraID: UUID? { previewCoordinator.woodstockSoloCameraID }
    public var inlinePreviewEnabledIDs: Set<UUID> { previewCoordinator.inlinePreviewEnabledIDs }
    public var expandedInlinePreviewCameraID: UUID? { previewCoordinator.expandedInlinePreviewCameraID }
    public var thermalLevel: PreviewThermalLevel { previewCoordinator.thermalLevel }
    internal var thermalPolicyRefreshCount: UInt64 { previewCoordinator.thermalPolicyRefreshCount }
    public internal(set) var lastPresetSummary: String?
    public internal(set) var lastPresetOutcomeSucceeded = true
    public internal(set) var lastStealthSummary: AuditoriumStealthSummary?
    public internal(set) var isApplyingStealthMode = false
    public internal(set) var lastVoiceControlSummary: DJIVoiceControlBatchSummary?
    public internal(set) var isApplyingVoiceControlKillSwitch = false
    public internal(set) var lastVenueAudioPresetResult: VenueAudioPresetApplyResult?
    public internal(set) var isApplyingVenueAudioPreset = false
    /// True while the Venue Sound Check ambient dB monitor or camera PPM sampler is actively running.
    public internal(set) var isSoundCheckActive = false
    public internal(set) var takeCoordinator: TakeCoordinator!

    /// Monotonic revision bumped whenever `activeTake`, `recentTakes`, or GPS-block/load-lock
    /// state changes so `MediaOffloadCoordinator.clipMatchSnapshot` can validate its cache in `O(1)`.
    public var takeSidecarRevision: UInt64 { takeCoordinator.takeSidecarRevision }
    public var activeTake: ShowTakeSidecar? { takeCoordinator.activeTake }
    public var locationTaggingStatus: LocationTaggingStatus { takeCoordinator.locationTaggingStatus }
    public var locationTaggingWarning: String? { takeCoordinator.locationTaggingWarning }
    public var recentTakes: [ShowTakeSidecar] { takeCoordinator.recentTakes }
    /// Finalized or GPS-sanitized take snapshots whose sidecar persistence failed and must be retried.
    public var pendingFailedTakeSaves: [ShowTakeSidecar] { takeCoordinator.pendingFailedTakeSaves }
    /// Non-nil when finalizing or saving a take sidecar failed and retry is pending.
    public var takeSidecarSaveError: String? { takeCoordinator.takeSidecarSaveError }
    /// Take IDs whose GPS opt-out cleanup rewrite failed on disk; export is blocked until cleanup succeeds.
    public var gpsCleanupBlockedTakeIDs: Set<UUID> { takeCoordinator.gpsCleanupBlockedTakeIDs }
    /// True when the independent GPS cleanup block file could not be read/decoded; fails closed
    /// without overwriting the unreadable file until it is recovered.
    public var gpsCleanupStateUnreadable: Bool { takeCoordinator.gpsCleanupStateUnreadable }
    /// True when persisting updated GPS cleanup blocks to the sibling file failed and needs retry.
    public var gpsCleanupStateSaveFailed: Bool { takeCoordinator.gpsCleanupStateSaveFailed }
    /// Non-nil when disabling GPS failed to rewrite/clean up sidecar files on disk.
    public var gpsCleanupError: String? { takeCoordinator.gpsCleanupError }
    public var cameraCatalog: CameraCatalog = .bundled
    public var firmwareCatalog: FirmwareCatalog = .bundled
    public internal(set) var mediaOffload: MediaOffloadCoordinator!
    public internal(set) var directSoftAP: DirectSoftAPCoordinator!
    public internal(set) var currentWiFiCommissioning: BringAllToCurrentWiFiCoordinator!
    public internal(set) var gearInventory: GearInventory = GearInventory()
    /// Non-nil when `gear-inventory.json` failed to load; locks persistence until reloaded or explicitly reset
    /// so corrupt/unreadable saved gear data is never silently overwritten.
    public internal(set) var gearInventoryLoadError: String?
    public internal(set) var timecodeJam: TimecodeJamService!
    public internal(set) var liveDirector: LiveDirectorService!
    public internal(set) var virtualSwitcher: VirtualLiveSwitcherService!
    public internal(set) var gimbalAutoAim: GimbalAutoAimService!
    public struct CameraAlertHapticEvent: Equatable, Sendable {
        public let sequence: UInt64
        public let isCritical: Bool

        public init(sequence: UInt64, isCritical: Bool) {
            self.sequence = sequence
            self.isCritical = isCritical
        }
    }

    public let activityLog: SessionLogStore
    /// Strictly read-only opt-in live protocol inspector (off by default, nil wireTap during shows).
    public let protocolInspector = ProtocolInspectorStore()
    public let notifications: ActivityNotificationController
    public internal(set) var latestCameraAlertHapticEvent: CameraAlertHapticEvent?

    @ObservationIgnored internal var activeRecordingPreparationCount: Int = 0
    @ObservationIgnored internal var cameraAlertTransitionTracker = CameraAlertTransitionTracker()
    @ObservationIgnored internal var cameraAlertHapticSequence: UInt64 = 0

    @ObservationIgnored internal let transport: any DJIStationTransport
    @ObservationIgnored internal let phoneTransport: (any PhoneCameraTransport)?
    @ObservationIgnored internal let bluetoothGate = BluetoothSerialGate()
    @ObservationIgnored internal let persistence: any ShowKitPersistence
    @ObservationIgnored internal let secrets: any SecretStore
    @ObservationIgnored internal let takeSidecars: any ShowTakeSidecarPersistence
    @ObservationIgnored internal let persistenceActor: StageCamPersistenceActor
    @ObservationIgnored internal var kitSaveRevision: UInt64 = 0
    @ObservationIgnored internal let gearInventoryStore: GearInventoryStore
    @ObservationIgnored internal let locationProvider: any LocationTaggingProvider
    @ObservationIgnored internal let dateNow: @Sendable () -> Date
    @ObservationIgnored internal let timing: DJIStationSession.TimingPolicy
    @ObservationIgnored internal let phoneTiming: PhoneCameraSession.TimingPolicy
    @ObservationIgnored internal let stealthWireProfileProvider: (@Sendable (KitCamera) -> DJIStealthWireProfile?)?
    @ObservationIgnored internal let controllerID = UUID()
    @ObservationIgnored internal var bleScanTask: Task<Void, Never>?
    @ObservationIgnored internal var phoneBrowseTask: Task<Void, Never>?
    #if canImport(Network)
    @ObservationIgnored internal var pathMonitor: NWPathMonitor?
    #endif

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

        self.previewCoordinator = PreviewCoordinator(
            activityLog: activityLog,
            notificationCenter: notificationCenter,
            thermalLevelProvider: thermalLevelProvider,
            allOrderedSessionsProvider: { [weak self] in
                self?.allOrderedSessions ?? []
            },
            woodstockAllOrderedSessionsProvider: { [weak self] in
                self?.woodstockAllOrderedSessions ?? []
            },
            djiSessionsProvider: { [weak self] in
                self?.sessions ?? [:]
            },
            phoneSessionsProvider: { [weak self] in
                self?.phoneSessions ?? [:]
            },
            activeDirectDJISessionProvider: { [weak self] in
                self?.activeDirectDJISession
            },
            managedSessionProvider: { [weak self] id in
                self?.managedSession(for: id)
            },
            previewSessionProvider: { [weak self] id in
                self?.previewSession(for: id)
            },
            kitProvider: { [weak self] in
                self?.kit ?? ShowKit()
            },
            mutateKitAndPersist: { [weak self] mutate in
                guard let self else { return false }
                let previous = self.kit
                mutate(&self.kit)
                guard self.persistKit() else {
                    self.kit = previous
                    return false
                }
                return true
            }
        )
        let kitPersistence = self.persistence
        self.takeCoordinator = TakeCoordinator(
            initialKit: loadedKit,
            takeSidecars: self.takeSidecars,
            locationProvider: self.locationProvider,
            activityLog: activityLog,
            notifications: self.notifications,
            dateNow: dateNow,
            sessionsProvider: { [weak self] in
                self?.allOrderedSessions ?? []
            },
            managedSessionProvider: { [weak self] id in
                self?.managedSession(for: id)
            },
            phoneSessionsProvider: { [weak self] in
                guard let self else { return [] }
                return Array(self.phoneSessions.values)
            },
            kitProvider: { [weak self] in
                self?.kit ?? ShowKit()
            },
            showKitLoadErrorProvider: { [weak self] in
                guard let self else {
                    return "Show controller released; take exports are blocked."
                }
                return self.showKitLoadError
            },
            gearInventoryLoadErrorProvider: { [weak self] in
                guard let self else {
                    return "Show controller released."
                }
                return self.gearInventoryLoadError
            },
            loadGPSCleanupBlockedTakeIDs: {
                try kitPersistence.loadGPSCleanupBlockedTakeIDs()
            },
            saveGPSCleanupBlockedTakeIDs: { blockedIDs in
                try kitPersistence.saveGPSCleanupBlockedTakeIDs(blockedIDs)
            },
            persistKitGPSCleanupBlockedTakeIDs: { [weak self] sortedIDs in
                guard let self else { return }
                guard self.kit.gpsCleanupBlockedTakeIDs != sortedIDs else { return }
                let previous = self.kit.gpsCleanupBlockedTakeIDs
                self.kit.gpsCleanupBlockedTakeIDs = sortedIDs
                if self.showKitLoadError == nil {
                    let saved = self.persistKit()
                    if !saved {
                        self.kit.gpsCleanupBlockedTakeIDs = previous
                    }
                }
            },
            mutateKitForTake: { [weak self] mutate in
                guard let self else { return }
                let shouldPersist = mutate(&self.kit)
                if shouldPersist && self.showKitLoadError == nil {
                    self.kitSaveRevision &+= 1
                    try? self.persistence.save(self.kit)
                }
            },
            activePreRollJamRecordProvider: { [weak self] in
                self?.timecodeJam.activePreRollJamRecord
            },
            evaluateTakeDrift: { [weak self] take, stopDate in
                self?.timecodeJam.evaluateTakeDrift(for: take, measuredAtUTC: stopDate)
            },
            invalidatePreRollJam: { [weak self] in
                self?.timecodeJam.invalidatePreRollJam()
            },
            onNewTakeStarted: { [weak self] in
                self?.liveDirector.clearCueLog()
                self?.virtualSwitcher.resetHistoryForNewTake()
            },
            getLastError: { [weak self] in
                self?.lastError
            },
            setLastError: { [weak self] message in
                self?.lastError = message
            }
        )
        self.mediaOffload = MediaOffloadCoordinator(
            transport: mediaOffloadTransport ?? DJIMediaOffloadTransport(),
            sessionsProvider: { [weak self] in self?.mediaOffloadSessions ?? [] },
            recordingSafetySnapshotsProvider: { [weak self] in
                self?.allRecordingSafetySnapshots() ?? []
            },
            takesProvider: { [weak self] in
                self?.takeCoordinator.offloadTakesSnapshot() ?? []
            },
            takesRevisionProvider: { [weak self] in
                self?.takeCoordinator.takeSidecarRevision ?? 0
            },
            locationTaggingEnabledProvider: { [weak self] in
                self?.takeCoordinator.isLocationTaggingAllowedForOffload() ?? false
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
                directSession.wireTap = self.protocolInspector.makeWireTap()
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
                    self?.previewCoordinator.handleDirectSessionConnected(for: directID)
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
                    self.previewCoordinator.handleDirectSessionDisconnected(for: disconnectedID)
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
                self?.takeCoordinator.activeTake?.startedAtUTC
            },
            prepareTakeBeforeCut: { [weak self] in
                self?.takeCoordinator.ensureActiveTakeForRollingCamerasIfNeeded()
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
                self?.takeCoordinator.lastDirectorCuePersisted ?? false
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
        self.sessionFactory = CameraSessionFactory(
            djiTransport: self.transport,
            phoneTransport: self.phoneTransport,
            bluetoothGate: self.bluetoothGate,
            controllerID: self.controllerID,
            djiTiming: self.timing,
            phoneTiming: self.phoneTiming,
            stealthWireProfileProvider: self.stealthWireProfileProvider,
            activityLog: self.activityLog,
            dateNow: self.dateNow,
            isCurrentDJISession: { [weak self] id, session in
                self?.sessions[id] === session
            },
            isCurrentPhoneSession: { [weak self] id, session in
                self?.phoneSessions[id] === session
            },
            claimedHostsProvider: { [weak self] excludedID in
                self?.claimedHosts(excludingCameraID: excludedID) ?? []
            },
            showNetworkCredentialsProvider: { [weak self] in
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
            loadPhoneAuthToken: { [weak self] id in
                self?.loadPhoneAuthToken(for: id)
            },
            onDJICameraUpdated: { [weak self] updated in
                guard let self else { return }
                if let idx = self.kit.cameras.firstIndex(where: { $0.id == updated.id }) {
                    var merged = updated
                    merged.inlinePreviewPreferenceOverride = self.kit.cameras[idx].inlinePreviewPreferenceOverride
                    self.kit.cameras[idx] = merged
                    self.persistKit()
                    _ = self.reconcileGearInventory()
                }
            },
            onPhoneCameraUpdated: { [weak self] updated in
                guard let self else { return }
                if let idx = self.kit.cameras.firstIndex(where: { $0.id == updated.id }) {
                    var merged = updated
                    merged.inlinePreviewPreferenceOverride = self.kit.cameras[idx].inlinePreviewPreferenceOverride
                    self.kit.cameras[idx] = merged
                    self.persistKit()
                }
            },
            onFirmwareObserved: { [weak self] _ in
                _ = self?.reconcileGearInventory()
            },
            lastSeenInventoryFirmwareProvider: { [weak self] saved in
                guard let self else { return nil }
                return self.gearInventory.units.first(where: { unit in
                    unit.id == saved.id || (saved.bleIdentifier != nil && unit.bleIdentifier == saved.bleIdentifier)
                })?.lastSeenFirmware
            },
            onRecordingWillStart: { [weak self] in
                guard let self else { return }
                self.activeRecordingPreparationCount += 1
                defer { self.activeRecordingPreparationCount = max(0, self.activeRecordingPreparationCount - 1) }
                await self.directSoftAP.cancelAndDrainPendingEntryForRecording()
                await self.currentWiFiCommissioning.cancelAndDrainForRecording()
                await self.mediaOffload.cancelAndDrainForRecording()
            },
            onDJIRecordingElapsedObserved: { [weak self] id, elapsedSec in
                self?.takeCoordinator.recordParticipantElapsedObserved(cameraID: id, elapsedSeconds: elapsedSec)
            },
            onDJIRecordingStateChanged: { [weak self] session, nextState in
                guard let self else { return }
                if nextState.isConfirmedRecording || (session.linkStatus.isConnected && nextState == .unknown) {
                    self.directSoftAP.cancelPendingEntryForRecording()
                    let isInitialConnectHandshake = session.status0280ObservationCount == 0
                        && self.currentWiFiCommissioning.isInternallyConnectingCamera(session.cameraID)
                    if nextState.isConfirmedRecording || !isInitialConnectHandshake {
                        self.currentWiFiCommissioning.cancelForRecording()
                    }
                    self.mediaOffload.cancelActiveTransfersForRecording()
                } else if nextState.isConfirmedStopped {
                    self.takeCoordinator.recordParticipantStopSnapshotIfNeeded(for: .dji(session))
                }
            },
            onPhoneRecordingStateChanged: { [weak self] session, nextState in
                guard let self else { return }
                if nextState.isConfirmedRecording || (session.linkStatus.isConnected && nextState == .unknown) {
                    self.directSoftAP.cancelPendingEntryForRecording()
                    self.currentWiFiCommissioning.cancelForRecording()
                    self.mediaOffload.cancelActiveTransfersForRecording()
                } else if nextState.isConfirmedStopped {
                    self.takeCoordinator.recordParticipantStopSnapshotIfNeeded(for: .phone(session))
                }
            },
            phoneTakeContextProvider: { [weak self] camera in
                self?.takeCoordinator.makePhoneTakeContext(for: camera)
            },
            phoneReconnectTakeReconciliationProvider: { [weak self] session, liveTakeID in
                self?.takeCoordinator.reconnectTakeReconciliation(for: session, liveTakeID: liveTakeID)
            },
            onLinkDropped: { [weak self] id in
                self?.handleSessionLinkDropped(for: id)
            },
            onLinkConnected: { [weak self] id in
                self?.handleSessionLinkConnected(for: id)
            },
            onAlertTelemetryChanged: { [weak self] in
                self?.handleAlertTelemetryChanged()
            },
            initialDJIPaneIndexProvider: { [weak self] id in
                guard let self else { return 0 }
                return self.kit.cameras.firstIndex(where: { $0.id == id }) ?? self.sessions.count
            },
            initialPhonePaneIndexProvider: { [weak self] id in
                guard let self else { return 0 }
                return self.kit.cameras.firstIndex(where: { $0.id == id }) ?? self.phoneSessions.count
            },
            thermalLevelProvider: { [weak self] in
                self?.thermalLevel ?? .current
            },
            wireTapProvider: { [weak self] in
                self?.protocolInspector.makeWireTap()
            }
        )
        self.protocolInspector.setEnabled(self.kit.preferences.protocolInspectorEnabled)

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
        previewCoordinator.startThermalMonitoring()
    }

    deinit {
        #if canImport(Network)
        pathMonitor?.cancel()
        #endif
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

    /// Human-readable reason StageCam should prevent iPad auto-lock right now, or `nil` when idle.
    ///
    /// Active recording, unresolved active takes, and in-progress Media Offload transfers ALWAYS
    /// keep the screen awake so iOS never suspends sockets or aborts transfers mid-show. Other
    /// active work (connected cameras, connecting/reconnecting, commissioning, Direct SoftAP,
    /// scanning, commands, Sound Check) keeps the screen awake when `keepScreenAwake` is enabled.
    /// Reads only low-frequency `@Observable` slices (never 1 Hz timers, battery, audio, or links).
    public var screenWakeReason: String? {
        let sessions = allOrderedSessions
        let direct = activeDirectDJISession

        // Mandatory safety wake locks: active recording, unresolved take, or active media offload.
        if sessions.contains(where: { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording })
            || direct?.presentation.rosterStatus.recordingPhase.isConfirmedRecording == true
        {
            return "recording"
        }
        if let activeTake = takeCoordinator?.activeTake, activeTake.stoppedAtUTC == nil {
            return "active-take"
        }
        if mediaOffload?.hasActiveTransfers == true {
            return "media-offload"
        }

        guard kit.preferences.keepScreenAwake else { return nil }

        if sessions.contains(where: { $0.presentation.rosterStatus.isConnected })
            || direct?.presentation.rosterStatus.isConnected == true
        {
            return "connected"
        }
        if isConnectingAll
            || sessions.contains(where: { $0.presentation.rosterStatus.linkStatus.isAttemptingConnection })
            || direct?.presentation.rosterStatus.linkStatus.isAttemptingConnection == true
        {
            return "connecting"
        }
        if directSoftAP?.isDirectModeActive == true || directSoftAP?.state.isBusy == true {
            return "direct-softap"
        }
        if isCommissioning || currentWiFiCommissioning?.state.isBusy == true {
            return "commissioning"
        }
        if isGroupCommandInFlight
            || !restoringCameraIDs.isEmpty
            || isApplyingStealthMode
            || isApplyingVoiceControlKillSwitch
            || isApplyingVenueAudioPreset
            || sessions.contains(where: {
                let status = $0.presentation.rosterStatus
                return status.isCommandInFlight || status.isTestingCapabilities || status.isFormatPokeInFlight
            })
            || (direct.map {
                let status = $0.presentation.rosterStatus
                return status.isCommandInFlight || status.isTestingCapabilities || status.isFormatPokeInFlight
            } ?? false)
        {
            return "command"
        }
        if isScanningBLE || isBrowsingPhoneNodes {
            return "scanning"
        }
        if isSoundCheckActive {
            return "sound-check"
        }
        return nil
    }

    /// Keeps the iPad display awake whenever StageCam is actively working.
    public var shouldKeepScreenAwake: Bool {
        screenWakeReason != nil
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

        let disablingGPSForActiveTake = takeCoordinator.activeTakeRequiringGPSCleanupWhenDisabling(
            previousEnabled: previous.locationTaggingEnabled,
            nextEnabled: next.locationTaggingEnabled
        )

        // Persist a provisional GPS-cleanup block atomically WITH the preference change so even if
        // both the sidecar rewrite AND any subsequent kit save fail, a restart still blocks export.
        // Never overwrite an already-unreadable sibling block file (preserve it for recovery).
        var wroteProvisionalSiblingBlock = false
        if let gpsTake = disablingGPSForActiveTake {
            var mergedBlocked = Set(kit.gpsCleanupBlockedTakeIDs)
            mergedBlocked.insert(gpsTake.id)
            kit.gpsCleanupBlockedTakeIDs = mergedBlocked.sorted { $0.uuidString < $1.uuidString }
            wroteProvisionalSiblingBlock = takeCoordinator.writeProvisionalSiblingGPSCleanupBlock(for: gpsTake.id)
        }

        guard persistKit() else {
            kit.preferences = previous
            kit.gpsCleanupBlockedTakeIDs = previousBlockedIDs
            if wroteProvisionalSiblingBlock {
                takeCoordinator.revertProvisionalSiblingGPSCleanupBlock()
            }
            return false
        }
        if previous.notificationLifespan != next.notificationLifespan {
            notifications.updateLifespan(next.notificationLifespan)
        }
        if previous.protocolInspectorEnabled != next.protocolInspectorEnabled {
            syncProtocolInspectorEnabled(next.protocolInspectorEnabled)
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
            guard takeCoordinator.handleLocationTaggingPreferenceChanged(
                enabled: next.locationTaggingEnabled,
                disablingGPSForActiveTake: disablingGPSForActiveTake != nil
            ) else {
                return false
            }
        }
        lastError = nil
        return true
    }

    /// Synchronizes the opt-in read-only Protocol Inspector enable state and attaches/detaches
    /// zero-overhead optional wire taps across all active camera sessions (DJI, Direct SoftAP,
    /// and factory-created Insta360 CE80 / Luna sessions).
    public func syncProtocolInspectorEnabled(_ enabled: Bool) {
        protocolInspector.setEnabled(enabled)
        let tap = protocolInspector.makeWireTap()
        for session in sessions.values {
            session.wireTap = tap
        }
        activeDirectDJISession?.wireTap = tap
        sessionFactory.syncInsta360WireTaps(tap)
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

    /// Updates whether Venue Sound Check is actively sampling room or camera audio.
    public func setSoundCheckActive(_ active: Bool) {
        if isSoundCheckActive != active {
            isSoundCheckActive = active
        }
    }

    /// Propagates iOS scene background/foreground transitions to `LocationTaggingProvider` and
    /// `PreviewCoordinator` so GPS stays stopped and local VideoToolbox/CoreAnimation preview
    /// decoders pause cleanly in `.background` (preventing iOS background GPU kills) without ever
    /// stopping active recordings or sending camera wire commands.
    public func setAppInBackground(_ inBackground: Bool) {
        takeCoordinator.setAppInBackground(inBackground)
        previewCoordinator.setAppInBackground(inBackground)
    }

    /// True when any configured camera is currently confirmed recording, executing a command,
    /// connected with unresolved `.unknown` recording state, OR an unresolved (including
    /// disconnected) participant of the active take.
    internal var hasAnyLiveRecordingSession: Bool {
        if takeCoordinator.hasUnresolvedActiveTake {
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
            takeCoordinator.restorePersistedGPSCleanupBlocks(from: loaded)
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
            takeCoordinator.reloadSiblingGPSCleanupBlocksOnReset()
            if !gpsCleanupBlockedTakeIDs.isEmpty {
                freshKit.gpsCleanupBlockedTakeIDs = gpsCleanupBlockedTakeIDs.sorted { $0.uuidString < $1.uuidString }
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

    private func replaceKitAndRebuildSessions(with nextKit: ShowKit) {
        pendingStopAllPlan = nil
        pendingStopAllPresenter = nil
        previewCoordinator.resetStateForKitReplacement()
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
        takeCoordinator.syncLocationTaggingAfterKitReplace(enabled: nextKit.preferences.locationTaggingEnabled)
        protocolInspector.setEnabled(nextKit.preferences.protocolInspectorEnabled)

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

    // MARK: - Internal helpers

    internal func managedSession(for id: UUID) -> ManagedCameraSession? {
        if let dji = sessions[id] { return .dji(dji) }
        if let phone = phoneSessions[id] { return .phone(phone) }
        return nil
    }

    internal func makePhoneSession(for saved: KitCamera) -> PhoneCameraSession? {
        sessionFactory.makePhoneSession(for: saved)
    }

    internal func makeSession(for saved: KitCamera) -> DJIStationSession {
        sessionFactory.makeDJISession(for: saved)
    }

    @discardableResult
    internal func persistKit() -> Bool {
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
}
