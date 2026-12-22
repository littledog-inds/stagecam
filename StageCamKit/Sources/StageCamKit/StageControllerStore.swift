import Foundation
import Observation
#if canImport(Network)
import Network
#endif
import OpenCineCore
import OpenCineMulticam

/// Top-level `@MainActor` controller coordinating the minimal saved kit, Keychain-backed `SHOW`
/// credentials, BLE discovery/station commissioning, manual IP fallback, and active DJI sessions.
@MainActor
@Observable
public final class StageControllerStore {
    public static let showPasswordAccount = "show-network-password"

    public private(set) var kit: ShowKit
    public private(set) var localStationIP: String?
    public private(set) var sessions: [UUID: DJIStationSession] = [:]
    public private(set) var discoveredCameras: [DJIDiscoveredCamera] = []
    public private(set) var isScanningBLE = false
    public private(set) var commissioningStatus: String?
    public private(set) var restoringCameraIDs: Set<UUID> = []
    public private(set) var isGroupCommandInFlight = false
    public private(set) var isConnectingAll = false
    public private(set) var lastGroupSummary: String?
    public private(set) var lastGroupOutcomeSucceeded = true
    public private(set) var lastGroupExclusions: [GroupExclusion] = []
    public private(set) var pendingStopAllPlan: PendingGroupStopPlan?
    public private(set) var lastError: String?
    public private(set) var isWoodstockPreviewActive = false
    public private(set) var woodstockSoloCameraID: UUID?
    public private(set) var thermalLevel: PreviewThermalLevel = .current
    public private(set) var lastPresetSummary: String?
    public private(set) var lastPresetOutcomeSucceeded = true
    public private(set) var activeTake: ShowTakeSidecar?
    private var activeTakeGlobalOverrideAtStart = false
    private var activeTakeHasKnownRecordingStart = false
    private var activeTakeParticipantTokens: [UUID: (sessionID: ObjectIdentifier, recordingEpoch: UInt64, confirmedStopCount: UInt64)] = [:]
    public private(set) var recentTakes: [ShowTakeSidecar] = []
    public var cameraCatalog: CameraCatalog = .bundled
    public var firmwareCatalog: FirmwareCatalog = .bundled
    public private(set) var mediaOffload: MediaOffloadCoordinator!
    public private(set) var gearInventory: GearInventory = GearInventory()
    /// Non-nil when `gear-inventory.json` failed to load; locks persistence until reloaded or explicitly reset
    /// so corrupt/unreadable saved gear data is never silently overwritten.
    public private(set) var gearInventoryLoadError: String?

    @ObservationIgnored private let transport: any DJIStationTransport
    @ObservationIgnored private let bluetoothGate = BluetoothSerialGate()
    @ObservationIgnored private let persistence: any ShowKitPersistence
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let takeSidecars: any ShowTakeSidecarPersistence
    @ObservationIgnored private let gearInventoryStore: GearInventoryStore
    @ObservationIgnored private let locationProvider: any LocationTaggingProvider
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private var locationEnabledAt: Date?
    @ObservationIgnored private let timing: DJIStationSession.TimingPolicy
    @ObservationIgnored private var bleScanTask: Task<Void, Never>?
    #if canImport(Network)
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    #endif
    @ObservationIgnored nonisolated(unsafe) private var thermalObserverToken: NSObjectProtocol?

    public init(
        transport: any DJIStationTransport,
        persistence: any ShowKitPersistence = JSONFileShowKitStore(fileURL: JSONFileShowKitStore.defaultURL()),
        secrets: any SecretStore = KeychainSecretStore(),
        takeSidecars: any ShowTakeSidecarPersistence = FileShowTakeSidecarStore(),
        gearInventoryPersistence: (any GearInventoryPersistence)? = nil,
        cameraCatalog: CameraCatalog = .bundled,
        locationProvider: (any LocationTaggingProvider)? = nil,
        mediaOffloadTransport: (any MediaOffloadTransport)? = nil,
        availableStorageProvider: (@Sendable () -> UInt64?)? = nil,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        timing: DJIStationSession.TimingPolicy = .init()
    ) {
        self.transport = transport
        self.persistence = persistence
        self.secrets = secrets
        self.takeSidecars = takeSidecars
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
        self.localStationIP = transport.localStationAddress()

        do {
            self.kit = try persistence.load()
        } catch {
            self.kit = ShowKit()
            self.lastError = "Could not load saved kit: \(error.localizedDescription)"
        }

        self.recentTakes = (try? takeSidecars.loadAll()) ?? []
        self.mediaOffload = MediaOffloadCoordinator(
            transport: mediaOffloadTransport ?? DJIMediaOffloadTransport(),
            sessionsProvider: { [weak self] in self?.orderedSessions ?? [] },
            takesProvider: { [weak self] in
                guard let self else { return [] }
                if let active = self.activeTake {
                    return [active] + self.recentTakes.filter { $0.id != active.id }
                }
                return self.recentTakes
            },
            availableStorageProvider: availableStorageProvider
        )
        self.locationProvider.onSample = { [weak self] sample in
            self?.recordLocationSample(sample)
        }
        // Strictly opt-in: never touch CoreLocation unless already explicitly enabled by the user.
        if self.kit.preferences.locationTaggingEnabled {
            self.locationEnabledAt = self.dateNow()
            self.locationProvider.setEnabled(true)
        }

        for saved in kit.cameras where saved.family == .djiStation {
            sessions[saved.id] = makeSession(for: saved)
        }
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
        applyThermalLevel(.current)
    }

    deinit {
        #if canImport(Network)
        pathMonitor?.cancel()
        #endif
        if let thermalObserverToken {
            NotificationCenter.default.removeObserver(thermalObserverToken)
        }
    }

    private func startThermalMonitor() {
        thermalObserverToken = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyThermalLevel(.current)
            }
        }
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
        commissioningStatus != nil
    }

    public func isRestoringCamera(_ id: UUID) -> Bool {
        restoringCameraIDs.contains(id)
    }

    public var orderedSessions: [DJIStationSession] {
        kit.cameras.compactMap { sessions[$0.id] }
    }

    /// Sessions ordered for the full-screen Woodstock mosaic (index 0 = 62% hero top-left box),
    /// applying persisted `kit.woodstockPaneOrder` reconciled against active cameras.
    public var woodstockOrderedSessions: [DJIStationSession] {
        let baseIDs = orderedSessions.map(\.cameraID)
        let resolvedIDs = WoodstockPaneOrdering.resolvedOrder(
            savedOrder: kit.woodstockPaneOrder,
            availableIDs: baseIDs
        )
        return resolvedIDs.compactMap { sessions[$0] }
    }

    /// Keeps the iPad display awake whenever enabled in Preferences and at least one camera is
    /// connected or confirmed recording.
    public var shouldKeepScreenAwake: Bool {
        kit.preferences.keepScreenAwake
            && orderedSessions.contains { $0.linkStatus.isConnected || $0.telemetry.recording.isConfirmedRecording }
    }

    /// Evaluates Start All and Stop All eligible camera counts in a single context pass, reading
    /// each session's observable `admissionRevision` so SwiftUI refreshes on mode/capability changes.
    public var groupEligibility: (startCount: Int, stopCount: Int) {
        let sessionsList = orderedSessions
        for session in sessionsList {
            _ = session.admissionRevision
            _ = session.isCommandInFlight
            _ = session.isTestingCapabilities
            _ = session.linkStatus
        }
        let context = GroupRecordCoordinator.buildContext(
            sessions: sessionsList,
            busyCameraIDs: restoringCameraIDs
        )
        let startCount = GroupRecordCoordinator.makePlan(.start, context: context).targets.count
        let stopCount = GroupRecordCoordinator.makePlan(.stop, context: context).targets.count
        return (startCount: startCount, stopCount: stopCount)
    }

    /// Number of configured cameras currently offline and idle (eligible for `connectAllOffline`).
    public var disconnectedCount: Int {
        orderedSessions.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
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
        var next = previous
        mutate(&next)
        next.normalize()
        kit.preferences = next
        guard persistKit() else {
            kit.preferences = previous
            return false
        }
        if previous.locationTaggingEnabled != next.locationTaggingEnabled {
            locationEnabledAt = next.locationTaggingEnabled ? dateNow() : nil
            locationProvider.setEnabled(next.locationTaggingEnabled)
            if !next.locationTaggingEnabled, var take = activeTake {
                // Immediately strip GPS from any in-flight take if the user disables location tagging.
                take = ShowTakeSidecar(
                    schemaVersion: take.schemaVersion,
                    id: take.id,
                    showTitle: take.showTitle,
                    startedAtUTC: take.startedAtUTC,
                    stoppedAtUTC: take.stoppedAtUTC,
                    locationTaggingEnabled: false,
                    startLocation: nil,
                    locationTrack: [],
                    cameras: take.cameras,
                    markers: take.markers,
                    frameRateAuditStatus: take.frameRateAuditStatus,
                    mixedFrameRateOverrideActive: take.mixedFrameRateOverrideActive
                )
                activeTake = take
                guard persistActiveTake() else {
                    // Preserve the save/cleanup error so the operator knows stale GPS files remain.
                    return false
                }
            }
        }
        lastError = nil
        return true
    }

    public func firmwareStatus(for session: DJIStationSession) -> FirmwareStatus {
        firmwareCatalog.status(
            forModel: session.camera.modelName,
            reportedFirmware: session.telemetry.firmware
        )
    }

    public func hasFirmwareChangedSinceTest(for session: DJIStationSession) -> Bool {
        FirmwareCatalog.hasDriftedSinceTest(
            reported: session.telemetry.firmware,
            tested: session.camera.firmwareWhenTested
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
        isGroupCommandInFlight = true
        defer { isGroupCommandInFlight = false }
        lastError = nil
        // Hard safety rule: cancel active wireless offload and wait for playback exit before
        // transmitting Start All commands to cameras.
        await mediaOffload.cancelAndDrainForRecording()

        let dispatchedAt = dateNow()
        let stopCountsAtDispatch = sessions.mapValues(\.confirmedStopCount)
        let result = await GroupRecordCoordinator.startAll(
            sessions: orderedSessions,
            busyCameraIDs: restoringCameraIDs
        )
        SessionLogStore.shared.append("group", "startAll targets=\(result.targetCount) confirmed=\(result.confirmedCameraIDs.count) failed=\(result.failedCameraIDs.count) skipped=\(result.exclusions.count) summary=\(result.summaryText)")
        lastGroupSummary = result.summaryText
        lastGroupOutcomeSucceeded = result.isFullSuccess
        lastGroupExclusions = result.exclusions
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

    /// Evaluates a Stop All plan for confirmation UI without transmitting any Stop command.
    @discardableResult
    public func prepareStopAll() -> PendingGroupStopPlan? {
        guard !isGroupCommandInFlight else { return nil }
        let plan = GroupRecordCoordinator.prepareStopAll(
            sessions: orderedSessions,
            busyCameraIDs: restoringCameraIDs
        )
        pendingStopAllPlan = plan
        if plan == nil {
            lastGroupSummary = "No verified cameras confirmed recording to stop."
            lastGroupOutcomeSucceeded = false
            lastGroupExclusions = []
        }
        return plan
    }

    public func cancelStopAll() {
        pendingStopAllPlan = nil
    }

    /// Revalidates `approvedPlan` (or `pendingStopAllPlan` when omitted) via `RecordPlan.isCurrent`
    /// and per-take tokens, then stops every confirmed target. Passing the plan captured synchronously
    /// in a confirmation button prevents SwiftUI's dismissal binding from racing the async Task.
    @discardableResult
    public func confirmStopAll(_ approvedPlan: PendingGroupStopPlan? = nil) async -> GroupRecordResult? {
        guard !isGroupCommandInFlight, let pending = approvedPlan ?? pendingStopAllPlan else { return nil }
        pendingStopAllPlan = nil
        isGroupCommandInFlight = true
        defer { isGroupCommandInFlight = false }
        lastError = nil

        guard let result = await GroupRecordCoordinator.confirmStopAll(
            pending,
            sessions: orderedSessions,
            busyCameraIDs: restoringCameraIDs
        ) else {
            SessionLogStore.shared.append("group", "stopAll stale targets=\(pending.targetNames.joined(separator: ","))")
            lastGroupSummary = "Cameras changed — review tiles and tap Stop All again."
            lastGroupOutcomeSucceeded = false
            lastGroupExclusions = []
            return nil
        }
        SessionLogStore.shared.append("group", "stopAll targets=\(result.targetCount) confirmed=\(result.confirmedCameraIDs.count) failed=\(result.failedCameraIDs.count) skipped=\(result.exclusions.count) summary=\(result.summaryText)")
        lastGroupSummary = result.summaryText
        lastGroupOutcomeSucceeded = result.isFullSuccess
        lastGroupExclusions = result.exclusions
        if activeTake != nil {
            handleStopResultsForActiveTake(confirmedStopIDs: Set(result.confirmedCameraIDs))
        }
        return result
    }

    /// Drops a live cue/chapter marker during the active take (or creates an ad-hoc take anchored to
    /// camera-reported elapsed recording time if cameras were started individually) and atomically
    /// updates `show-take.json` + `take.fcpxml`.
    @discardableResult
    public func addCueMarker(label: String? = nil, note: String? = nil) -> ShowCueMarker? {
        let nowDate = dateNow()
        let rollingSessions = orderedSessions.filter { $0.telemetry.recording.isConfirmedRecording }
        // If an earlier take's cameras all stopped individually, close it before starting a new take.
        if activeTake != nil && rollingSessions.isEmpty {
            let anyUnknown = orderedSessions.contains { $0.linkStatus.isConnected && $0.telemetry.recording == .unknown }
            if !anyUnknown {
                finalizeActiveTake()
            }
        }
        if activeTake == nil {
            guard !rollingSessions.isEmpty else { return nil }
            let reportedElapsed: [Int] = rollingSessions.compactMap { session in
                if case .recording(let sec) = session.telemetry.recording { return sec }
                return nil
            }
            let maxElapsedSec = reportedElapsed.max() ?? 0
            let anchoredStart = nowDate.addingTimeInterval(-Double(maxElapsedSec))
            beginOrExtendTakeSidecar(
                confirmedStartIDs: Set(rollingSessions.map(\.cameraID)),
                anchoredStartUTC: anchoredStart,
                hasKnownRecordingStart: !reportedElapsed.isEmpty
            )
        }
        guard var take = activeTake else { return nil }
        let nextIndex = take.markers.count + 1
        let trimmedLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmedLabel.isEmpty ? "Cue \(nextIndex)" : trimmedLabel
        let elapsed = max(0, nowDate.timeIntervalSince(take.startedAtUTC))
        let marker = ShowCueMarker(
            timestampUTC: nowDate,
            elapsedSeconds: elapsed,
            label: resolvedLabel,
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        take.markers.append(marker)
        activeTake = take
        _ = persistActiveTake()
        SessionLogStore.shared.append("marker", "added label=\(resolvedLabel) elapsed=\(String(format: "%.2fs", elapsed))")
        return marker
    }

    /// Updates per-camera stop records on the active take and finalizes it ONLY when no camera is
    /// still confirmed recording or in an unknown state.
    private func handleStopResultsForActiveTake(confirmedStopIDs: Set<UUID>) {
        guard var take = activeTake else { return }
        let stopDate = dateNow()
        for idx in take.cameras.indices {
            let camID = take.cameras[idx].cameraID
            if let session = sessions[camID] {
                take.cameras[idx].timecodeAtStop = session.timecode
                if let fw = session.telemetry.firmware {
                    take.cameras[idx].firmwareVersion = fw
                }
            }
            if confirmedStopIDs.contains(camID) || sessions[camID]?.telemetry.recording.isConfirmedStopped == true {
                take.cameras[idx].confirmedStop = true
                if take.cameras[idx].stoppedAtUTC == nil {
                    take.cameras[idx].stoppedAtUTC = stopDate
                }
            }
        }
        activeTake = take

        let anyStillRollingOrUnknown = orderedSessions.contains { session in
            session.telemetry.recording.isConfirmedRecording
                || (session.linkStatus.isConnected && session.telemetry.recording == .unknown)
        }
        if anyStillRollingOrUnknown {
            // Keep take open while any camera still records or refused Stop.
            _ = persistActiveTake()
        } else {
            finalizeActiveTake(confirmedStopIDs: confirmedStopIDs)
        }
    }

    /// Finalizes the active take sidecar (called automatically when all cameras stop, or manually).
    public func finalizeActiveTake(confirmedStopIDs: Set<UUID> = []) {
        guard var take = activeTake else { return }
        activeTakeGlobalOverrideAtStart = false
        activeTakeHasKnownRecordingStart = false
        activeTakeParticipantTokens.removeAll()
        let stopDate = dateNow()
        take.stoppedAtUTC = stopDate
        for idx in take.cameras.indices {
            let camID = take.cameras[idx].cameraID
            if let session = sessions[camID] {
                take.cameras[idx].timecodeAtStop = session.timecode
                if let fw = session.telemetry.firmware {
                    take.cameras[idx].firmwareVersion = fw
                }
            }
            if confirmedStopIDs.contains(camID) || sessions[camID]?.telemetry.recording.isConfirmedStopped == true {
                take.cameras[idx].confirmedStop = true
                if take.cameras[idx].stoppedAtUTC == nil {
                    take.cameras[idx].stoppedAtUTC = stopDate
                }
            }
        }
        if let fix = freshOptInLocationSample(at: stopDate) {
            take.appendLocation(fix)
        }
        activeTake = nil
        do {
            _ = try takeSidecars.save(take)
            recentTakes.removeAll { $0.id == take.id }
            recentTakes.insert(take, at: 0)
        } catch {
            lastError = "Failed to save take sidecar: \(error.localizedDescription)"
        }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        takeSidecars.exportURLs(for: take)
    }

    public func deleteTake(_ take: ShowTakeSidecar) {
        do {
            try takeSidecars.delete(take)
            recentTakes.removeAll { $0.id == take.id }
        } catch {
            lastError = "Failed to delete take sidecar: \(error.localizedDescription)"
        }
    }

    private func freshOptInLocationSample(at nowDate: Date) -> LocationSample? {
        guard kit.preferences.locationTaggingEnabled,
              let sample = locationProvider.latestSample
        else { return nil }
        let age = abs(nowDate.timeIntervalSince(sample.timestampUTC))
        guard age <= 60 else { return nil }
        if let consentAt = locationEnabledAt, sample.timestampUTC < consentAt.addingTimeInterval(-1) {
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
        stopCountsAtDispatch: [UUID: UInt64] = [:]
    ) {
        if var existing = activeTake {
            let previousCameraStillActive = existing.cameras.contains { record in
                guard !confirmedStartIDs.contains(record.cameraID) else { return false }
                guard let s = sessions[record.cameraID] else { return false }
                return s.telemetry.recording.isConfirmedRecording
                    || (s.linkStatus.isConnected && s.telemetry.recording == .unknown)
            }
            if previousCameraStillActive {
                let existingTimerValid = currentTakeStartUTCForActiveRecording != nil
                if !existingTimerValid {
                    activeTakeHasKnownRecordingStart = false
                    activeTakeParticipantTokens.removeAll()
                }
                for session in orderedSessions where confirmedStartIDs.contains(session.cameraID) {
                    if existingTimerValid {
                        let expectedStops = stopCountsAtDispatch[session.cameraID] ?? session.confirmedStopCount
                        if session.telemetry.recording.isConfirmedRecording && session.confirmedStopCount == expectedStops {
                            activeTakeParticipantTokens[session.cameraID] = (
                                sessionID: ObjectIdentifier(session),
                                recordingEpoch: session.recordingEpoch,
                                confirmedStopCount: expectedStops
                            )
                        }
                    }
                    if let idx = existing.cameras.firstIndex(where: { $0.cameraID == session.cameraID }) {
                        existing.cameras[idx].confirmedStart = true
                        existing.cameras[idx].startedAtUTC = anchoredStartUTC
                        existing.cameras[idx].confirmedStop = false
                        existing.cameras[idx].stoppedAtUTC = nil
                        existing.cameras[idx].frameRate = session.telemetry.frameRate
                        existing.cameras[idx].mixedFrameRateOverride = session.camera.allowMixedFrameRateOverride
                        existing.cameras[idx].timecodeAtStart = session.timecode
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
                                startedAtUTC: anchoredStartUTC,
                                confirmedStart: true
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
                return
            } else {
                finalizeActiveTake()
            }
        }

        let optIn = kit.preferences.locationTaggingEnabled
        let initialLocation = freshOptInLocationSample(at: anchoredStartUTC)
        activeTakeGlobalOverrideAtStart = kit.preferences.allowMixedFrameRates
        activeTakeHasKnownRecordingStart = hasKnownRecordingStart
        activeTakeParticipantTokens.removeAll()
        let participatingSessions = orderedSessions.filter {
            confirmedStartIDs.contains($0.cameraID) || $0.telemetry.recording.isConfirmedRecording
        }
        for session in participatingSessions {
            let expectedStops = stopCountsAtDispatch[session.cameraID] ?? session.confirmedStopCount
            if session.telemetry.recording.isConfirmedRecording && session.confirmedStopCount == expectedStops {
                activeTakeParticipantTokens[session.cameraID] = (
                    sessionID: ObjectIdentifier(session),
                    recordingEpoch: session.recordingEpoch,
                    confirmedStopCount: expectedStops
                )
            }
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
                    startedAtUTC: anchoredStartUTC,
                    confirmedStart: confirmedStartIDs.contains(session.cameraID)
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
        let take = ShowTakeSidecar(
            showTitle: kit.preferences.showTitle,
            startedAtUTC: anchoredStartUTC,
            locationTaggingEnabled: optIn,
            startLocation: initialLocation,
            locationTrack: initialLocation.map { [$0] } ?? [],
            cameras: cameraRecords,
            markers: [],
            frameRateAuditStatus: takeAudit.sidecarStatusTag,
            mixedFrameRateOverrideActive: takeAudit.isOverrideActive
        )
        activeTake = take
        _ = persistActiveTake()
    }

    private func recordLocationSample(_ sample: LocationSample) {
        guard kit.preferences.locationTaggingEnabled, var take = activeTake else { return }
        if let consentAt = locationEnabledAt, sample.timestampUTC < consentAt.addingTimeInterval(-1) {
            return
        }
        take.appendLocation(sample)
        activeTake = take
    }

    @discardableResult
    private func persistActiveTake() -> Bool {
        guard let take = activeTake else { return true }
        do {
            _ = try takeSidecars.save(take)
            if let idx = recentTakes.firstIndex(where: { $0.id == take.id }) {
                recentTakes[idx] = take
            } else {
                recentTakes.insert(take, at: 0)
            }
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

    /// Saves `ssid` to the kit JSON and updates the Keychain password when `password` is non-nil.
    /// Passing `password: nil` leaves any existing Keychain entry untouched.
    @discardableResult
    public func saveShowNetwork(ssid: String, password: String?) -> Bool {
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
        guard commissioningStatus == nil else {
            lastError = "A camera is already being joined to \(kit.showNetworkSSID)."
            return nil
        }

        stopBLEScan()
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
        lastError = nil
        commissioningStatus = "Connecting to \(trimmedHost)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingMatch = kit.cameras.first(where: { $0.lastKnownHost == trimmedHost })

        let saved: KitCamera
        if var existing = existingMatch {
            if !cleanName.isEmpty { existing.nickname = cleanName }
            if !cleanRole.isEmpty { existing.role = cleanRole }
            existing.modelName = modelName
            saved = existing
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? modelName : cleanName,
                role: cleanRole,
                family: .djiStation,
                modelName: modelName,
                lastKnownHost: trimmedHost,
                capabilities: [:]
            )
        }
        upsertCamera(saved, replaceSession: existingMatch != nil)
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

    /// Edits an existing camera's nickname, role, and optional manual IP without re-commissioning.
    /// Clears hardware-verified evidence when an identity-free camera changes host so an untested
    /// camera body is never treated as verified.
    @discardableResult
    public func updateCamera(
        _ id: UUID,
        nickname: String,
        role: String,
        host: String?,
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
            if updated.stationIdentity == nil && updated.lastKnownHost != previous.lastKnownHost {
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
        if hostChangedWithoutIdentity,
           let unitIdx = gearInventory.units.firstIndex(where: {
               $0.id == id || (updated.bleIdentifier != nil && $0.bleIdentifier == updated.bleIdentifier)
           })
        {
            gearInventory.units[unitIdx].verifiedCapabilities = [:]
            gearInventory.units[unitIdx].verifiedAt = nil
            gearInventory.units[unitIdx].verifiedFirmware = nil
            gearInventory.units[unitIdx].lastSeenFirmware = nil
            // Keep the in-memory invalidation even if saving inventory fails so an untested body
            // is never presented as Verified, and surface the persistence error honestly.
            if gearInventoryLoadError == nil, !persistGearInventory() {
                return true
            }
        }
        lastError = nil
        return true
    }

    public func connectCamera(_ id: UUID) async {
        refreshLocalStationIP()
        guard !restoringCameraIDs.contains(id) else {
            lastError = "Wait for AP restoration to finish before connecting."
            return
        }
        await sessions[id]?.connect()
    }

    public func disconnectCamera(_ id: UUID) {
        sessions[id]?.disconnect()
    }

    /// Removes a camera from the kit without stopping any active recording.
    /// When `restoreAccessPoint` is `true`, runs BLE AP restoration first and retains the camera
    /// if restoration fails so the operator keeps its Bluetooth identifier to retry or remove anyway.
    @discardableResult
    public func removeCamera(_ id: UUID, restoreAccessPoint: Bool = false) async -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "AP restoration is already in progress for this camera."
            return false
        }
        guard let saved = kit.cameras.first(where: { $0.id == id }) else { return false }
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        sessions[id]?.disconnect()

        if restoreAccessPoint, let bleID = saved.bleIdentifier {
            let restored: Bool
            do {
                restored = try await bluetoothGate.withExclusiveAccess {
                    await self.transport.restoreAccessPoint(
                        bleIdentifier: bleID,
                        name: saved.bleAdvertisedName ?? saved.modelName,
                        modelId: saved.modelId
                    )
                }
            } catch {
                restored = false
            }
            if !restored {
                lastError = "Could not restore \(saved.nickname)'s Wi-Fi AP over Bluetooth. Camera was kept so you can retry or remove without AP restore."
                return false
            }
        }

        // Disconnect again in case anything raced before removal.
        sessions[id]?.disconnect()
        let previousCameras = kit.cameras
        let previousPaneOrder = kit.woodstockPaneOrder
        kit.cameras.removeAll { $0.id == id }
        kit.woodstockPaneOrder.removeAll { $0 == id }
        guard persistKit() else {
            kit.cameras = previousCameras
            kit.woodstockPaneOrder = previousPaneOrder
            return false
        }
        if woodstockSoloCameraID == id {
            woodstockSoloCameraID = nil
        }
        sessions.removeValue(forKey: id)
        if isWoodstockPreviewActive {
            refreshWoodstockPreviewPolicies()
        }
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
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        sessions[id]?.disconnect()
        let ok: Bool
        do {
            ok = try await bluetoothGate.withExclusiveAccess {
                await self.transport.restoreAccessPoint(
                    bleIdentifier: bleID,
                    name: saved.bleAdvertisedName ?? saved.modelName,
                    modelId: saved.modelId
                )
            }
        } catch {
            ok = false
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
        guard !isConnectingAll, commissioningStatus == nil else { return }
        let candidates = orderedSessions.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }
        guard !candidates.isEmpty else { return }

        isConnectingAll = true
        lastError = nil
        SessionLogStore.shared.append("connectAll", "starting for \(candidates.count) offline camera(s)")

        // Phase 1: parallel LAN fast-path.
        let lanTasks: [Task<Void, Never>] = candidates.map { session in
            Task { @MainActor in
                await session.connect(explicitHost: nil, allowBLEFallback: false)
            }
        }
        for task in lanTasks {
            await task.value
        }

        // Phase 2: serial BLE fallback for cameras still offline with a saved Bluetooth identifier.
        for session in candidates {
            guard !Task.isCancelled else { break }
            guard !session.linkStatus.isConnected,
                  !session.linkStatus.isAttemptingConnection,
                  !isRestoringCamera(session.cameraID),
                  session.camera.bleIdentifier != nil
            else { continue }
            await session.connect(explicitHost: nil, allowBLEFallback: true)
        }

        let onlineNow = candidates.filter { $0.linkStatus.isConnected }.count
        SessionLogStore.shared.append("connectAll", "finished \(onlineNow)/\(candidates.count) online")
        isConnectingAll = false
    }

    /// Activates or pauses live HEVC/AVC previews across all ordered cameras (used by Woodstock mode),
    /// applying A12 thermal policies without ever affecting recording or control links.
    public func setWoodstockPreviewActive(_ active: Bool) {
        isWoodstockPreviewActive = active
        if active {
            thermalLevel = .current
        } else {
            woodstockSoloCameraID = nil
        }
        refreshWoodstockPreviewPolicies()
        for session in woodstockOrderedSessions {
            session.setLivePreviewActive(active)
        }
    }

    /// Sets or clears the currently soloed Woodstock camera so thermal throttling prioritizes it
    /// as the hero feed without ever interrupting recording or datalinks.
    public func setWoodstockSoloCamera(_ cameraID: UUID?) {
        if let cameraID, sessions[cameraID] != nil {
            woodstockSoloCameraID = cameraID
        } else {
            woodstockSoloCameraID = nil
        }
        if isWoodstockPreviewActive {
            refreshWoodstockPreviewPolicies()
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
            refreshWoodstockPreviewPolicies()
        }
        let sourceName = sessions[sourceID]?.camera.nickname ?? sourceID.uuidString
        let targetName = sessions[targetID]?.camera.nickname ?? targetID.uuidString
        SessionLogStore.shared.append("woodstock", "swapped panes \(sourceName) <-> \(targetName)")
        lastError = nil
        return true
    }

    /// Returns `activeTake?.startedAtUTC` only when the take has a known recording start time AND
    /// at least one participating camera has remained continuously confirmed recording in its
    /// original `(recordingEpoch, confirmedStopCount)`. Excludes cue-anchored takes with unknown
    /// elapsed time, individual stop+restarts, and unverified offline restarts while allowing
    /// monotonic 1 Hz progression during brief telemetry pauses.
    public var currentTakeStartUTCForActiveRecording: Date? {
        guard let take = activeTake, activeTakeHasKnownRecordingStart else { return nil }
        let hasUnbrokenParticipant = activeTakeParticipantTokens.contains { cameraID, token in
            guard let session = sessions[cameraID] else { return false }
            return ObjectIdentifier(session) == token.sessionID
                && session.telemetry.recording.isConfirmedRecording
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
        thermalLevel = level
        refreshWoodstockPreviewPolicies()
    }

    private func refreshWoodstockPreviewPolicies() {
        let ordered = woodstockOrderedSessions
        for (index, session) in ordered.enumerated() {
            let effectiveIndex: Int
            if let soloID = woodstockSoloCameraID {
                effectiveIndex = (session.cameraID == soloID) ? 0 : (index + 1)
            } else {
                effectiveIndex = index
            }
            let policy = PreviewThermalPolicy.policy(
                for: thermalLevel,
                paneIndex: effectiveIndex,
                continuousDecode: session.usesContinuousWarmPreview
            )
            session.applyPreviewPolicy(policy)
        }
    }

    /// Evaluates whether the iPad's active Wi-Fi IPv4 `/24` subnet matches saved cameras' last-known
    /// show subnet. Advisory only — clears automatically once any camera connects on the active router.
    public var showSubnetAudit: ShowSubnetAudit {
        ShowSubnetAudit.evaluate(
            localStationIP: localStationIP,
            cameras: orderedSessions.map {
                SubnetCameraHost(
                    lastKnownHost: $0.camera.lastKnownHost,
                    isConnected: $0.linkStatus.isConnected
                )
            }
        )
    }

    /// Evaluates frame rate consistency across all connected cameras, respecting global and
    /// per-camera intentional overrides. Advisory only — never blocks recording.
    public var frameRateAudit: FrameRateAudit {
        let samples = orderedSessions.map { session in
            FrameRateCameraSample(
                cameraID: session.cameraID,
                nickname: session.camera.nickname,
                fps: session.telemetry.frameRate,
                isConnected: session.linkStatus.isConnected,
                isOverrideAllowed: session.camera.allowMixedFrameRateOverride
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
            SessionLogStore.shared.append("fps", "globalMixedFPSOverride=\(allow)")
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
        SessionLogStore.shared.append("fps", "cameraOverride \(updated.nickname)=\(allow)")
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
        }
        SessionLogStore.shared.append("fps", "resetAllMixedFPSOverrides")
        return true
    }

    /// One-tap pre-roll alignment: updates ONLY frame rate (`0x02/0x18`) while preserving each
    /// camera's current resolution and color profile. Touches only connected, confirmed-stopped,
    /// idle cameras whose known reported FPS differs from `targetFPS` and that do not have a
    /// per-camera intentional override enabled.
    @discardableResult
    public func alignIdleCamerasToFrameRate(_ targetFPS: PresetFrameRate) async -> PresetBatchResult {
        var eligible: [DJIStationSession] = []
        var skipped: [String] = []
        for session in orderedSessions {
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

        let tasks = eligible.map { session in
            Task { @MainActor in
                let ok = await session.setFrameRate(targetFPS)
                return (session.camera.nickname, ok, session.lastError)
            }
        }
        var applied: [String] = []
        for task in tasks {
            let (name, ok, error) = await task.value
            if ok {
                applied.append(name)
            } else {
                skipped.append("\(name): \(error ?? "rejected")")
            }
        }

        let result = PresetBatchResult(
            presetName: "Align \(targetFPS.label)",
            appliedCameraNames: applied,
            skippedReasons: skipped
        )
        lastPresetSummary = result.summary
        lastPresetOutcomeSucceeded = result.skippedReasons.isEmpty && !result.appliedCameraNames.isEmpty
        SessionLogStore.shared.append("fps", result.summary)
        return result
    }

    /// Pushes a pre-roll camera preset concurrently to every connected, confirmed-stopped, idle
    /// camera and waits for camera ACK replies. Cameras that are recording, busy, offline, or in
    /// unknown state are skipped safely.
    @discardableResult
    public func applyPresetToAllIdle(_ preset: CameraPreset) async -> PresetBatchResult {
        var eligible: [DJIStationSession] = []
        var skipped: [String] = []
        for session in orderedSessions {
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

        let tasks = eligible.map { session in
            Task { @MainActor in
                let ok = await session.applyPreset(preset)
                return (session.camera.nickname, ok, session.lastError)
            }
        }
        var applied: [String] = []
        for task in tasks {
            let (name, ok, error) = await task.value
            if ok {
                applied.append(name)
            } else {
                skipped.append("\(name): \(error ?? "rejected")")
            }
        }

        let result = PresetBatchResult(
            presetName: preset.name,
            appliedCameraNames: applied,
            skippedReasons: skipped
        )
        lastPresetSummary = result.summary
        lastPresetOutcomeSucceeded = result.skippedReasons.isEmpty && !result.appliedCameraNames.isEmpty
        SessionLogStore.shared.append("preset", result.summary)
        return result
    }

    public func dismissPresetSummary() {
        lastPresetSummary = nil
        lastPresetOutcomeSucceeded = true
    }

    @discardableResult
    public func savePreset(_ preset: CameraPreset) -> Bool {
        let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Preset name cannot be empty."
            return false
        }
        var updated = preset
        updated.name = trimmed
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

    // MARK: - Private helpers

    private func upsertCamera(_ saved: KitCamera, replaceSession: Bool) {
        if let idx = kit.cameras.firstIndex(where: { $0.id == saved.id }) {
            kit.cameras[idx] = saved
        } else {
            kit.cameras.append(saved)
        }
        if replaceSession {
            activeTakeParticipantTokens.removeValue(forKey: saved.id)
            sessions[saved.id]?.disconnect()
            sessions[saved.id] = makeSession(for: saved)
        } else if sessions[saved.id] == nil {
            sessions[saved.id] = makeSession(for: saved)
        }
        persistKit()
        _ = reconcileGearInventory()
    }

    private func makeSession(for saved: KitCamera) -> DJIStationSession {
        let session = DJIStationSession(
            camera: saved,
            transport: transport,
            bluetoothGate: bluetoothGate,
            claimedHosts: { [weak self] in self?.claimedHosts(excludingCameraID: saved.id) ?? [] },
            showNetworkCredentials: { [weak self] in
                guard let self else { return nil }
                let ssid = self.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ssid.isEmpty else { return nil }
                let password = try self.loadShowNetworkPassword() ?? ""
                return (ssid: ssid, password: password)
            },
            onCameraUpdated: { [weak self] updated in
                guard let self else { return }
                if let idx = self.kit.cameras.firstIndex(where: { $0.id == updated.id }) {
                    self.kit.cameras[idx] = updated
                    self.persistKit()
                    _ = self.reconcileGearInventory()
                }
            },
            onFirmwareObserved: { [weak self] _, _ in
                _ = self?.reconcileGearInventory()
            },
            timing: timing
        )
        session.onRecordingWillStart = { [weak self] in
            await self?.mediaOffload.cancelAndDrainForRecording()
        }
        session.onRecordingStateChanged = { [weak self, weak session] nextState in
            guard let self, let session else { return }
            if nextState.isConfirmedRecording || (session.linkStatus.isConnected && nextState == .unknown) {
                self.mediaOffload.cancelActiveTransfersForRecording()
            }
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

    private func claimedHosts(excludingCameraID excludedID: UUID? = nil) -> Set<String> {
        var hosts = Set<String>()
        for (id, session) in sessions where id != excludedID {
            if case .connected(let host) = session.linkStatus {
                hosts.insert(host)
            }
        }
        return hosts
    }

    @discardableResult
    private func persistKit() -> Bool {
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
