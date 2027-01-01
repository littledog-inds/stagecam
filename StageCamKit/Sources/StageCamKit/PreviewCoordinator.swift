import Foundation
import Observation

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

/// Coordinates Woodstock mosaic and inline Controls preview attachment/detachment, A12 thermal
/// degradation policies, Pocket 3 warm-decode preservation, remembered preview restoration,
/// and memory-warning cache shedding without ever affecting recording or control links.
@MainActor
@Observable
public final class PreviewCoordinator {
    public static let memoryWarningRetainedLogEntries = 100

    public private(set) var isWoodstockPreviewActive = false
    public private(set) var woodstockSoloCameraID: UUID?
    public private(set) var inlinePreviewEnabledIDs: Set<UUID> = []
    /// Cameras whose inline preview the operator explicitly hid during this session so transient
    /// reconnects never fight manual dismissal.
    private var manuallyDismissedInlinePreviewIDs: Set<UUID> = []
    public private(set) var expandedInlinePreviewCameraID: UUID?
    public private(set) var thermalLevel: PreviewThermalLevel = .current
    public private(set) var isAppInBackground = false

    @ObservationIgnored internal private(set) var thermalPolicyRefreshCount: UInt64 = 0

    @ObservationIgnored private let activityLog: SessionLogStore
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let thermalLevelProvider: @Sendable () -> PreviewThermalLevel
    @ObservationIgnored nonisolated(unsafe) private var thermalObserverToken: NSObjectProtocol?

    @ObservationIgnored private let allOrderedSessionsProvider: @MainActor () -> [ManagedCameraSession]
    @ObservationIgnored private let woodstockAllOrderedSessionsProvider: @MainActor () -> [ManagedCameraSession]
    @ObservationIgnored private let djiSessionsProvider: @MainActor () -> [UUID: DJIStationSession]
    @ObservationIgnored private let phoneSessionsProvider: @MainActor () -> [UUID: PhoneCameraSession]
    @ObservationIgnored private let activeDirectDJISessionProvider: @MainActor () -> DJIStationSession?
    @ObservationIgnored private let managedSessionProvider: @MainActor (UUID) -> ManagedCameraSession?
    @ObservationIgnored private let previewSessionProvider: @MainActor (UUID) -> ManagedCameraSession?
    @ObservationIgnored private let kitProvider: @MainActor () -> ShowKit
    @ObservationIgnored private let mutateKitAndPersist: @MainActor ((inout ShowKit) -> Void) -> Bool

    public init(
        activityLog: SessionLogStore,
        notificationCenter: NotificationCenter = .default,
        thermalLevelProvider: @escaping @Sendable () -> PreviewThermalLevel = { PreviewThermalLevel.current },
        allOrderedSessionsProvider: @escaping @MainActor () -> [ManagedCameraSession],
        woodstockAllOrderedSessionsProvider: @escaping @MainActor () -> [ManagedCameraSession],
        djiSessionsProvider: @escaping @MainActor () -> [UUID: DJIStationSession],
        phoneSessionsProvider: @escaping @MainActor () -> [UUID: PhoneCameraSession],
        activeDirectDJISessionProvider: @escaping @MainActor () -> DJIStationSession?,
        managedSessionProvider: @escaping @MainActor (UUID) -> ManagedCameraSession?,
        previewSessionProvider: @escaping @MainActor (UUID) -> ManagedCameraSession?,
        kitProvider: @escaping @MainActor () -> ShowKit,
        mutateKitAndPersist: @escaping @MainActor ((inout ShowKit) -> Void) -> Bool
    ) {
        self.activityLog = activityLog
        self.notificationCenter = notificationCenter
        self.thermalLevelProvider = thermalLevelProvider
        self.allOrderedSessionsProvider = allOrderedSessionsProvider
        self.woodstockAllOrderedSessionsProvider = woodstockAllOrderedSessionsProvider
        self.djiSessionsProvider = djiSessionsProvider
        self.phoneSessionsProvider = phoneSessionsProvider
        self.activeDirectDJISessionProvider = activeDirectDJISessionProvider
        self.managedSessionProvider = managedSessionProvider
        self.previewSessionProvider = previewSessionProvider
        self.kitProvider = kitProvider
        self.mutateKitAndPersist = mutateKitAndPersist
    }

    deinit {
        if let thermalObserverToken {
            notificationCenter.removeObserver(thermalObserverToken)
        }
    }

    // MARK: - Thermal Monitoring

    public func startThermalMonitoring() {
        guard thermalObserverToken == nil else { return }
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
        thermalLevel = thermalLevelProvider()
        activityLog.append("thermal", "controller initial=\(thermalLevel)", severity: .info)
        refreshLivePreviewPolicies()
    }

    private func handleThermalStateNotification() {
        applyThermalLevel(thermalLevelProvider())
    }

    /// Applies an updated thermal tier across all sessions' live preview controllers.
    public func applyThermalLevel(_ level: PreviewThermalLevel) {
        if thermalLevel != level {
            let previous = thermalLevel
            thermalLevel = level
            activityLog.append("thermal", "controller previous=\(previous) current=\(level)", severity: .info)
        }
        refreshLivePreviewPolicies()
    }

    // MARK: - Woodstock & Inline Preview Attachment / Detachment

    /// Activates or pauses live previews across all ordered cameras (used by Woodstock mode),
    /// applying A12 thermal policies without ever affecting recording or control links.
    public func setWoodstockPreviewActive(_ active: Bool) {
        isWoodstockPreviewActive = active
        if active {
            // Apply Woodstock thermal policies BEFORE activating streams.
            applyThermalLevel(thermalLevelProvider())
            for managed in woodstockAllOrderedSessionsProvider() {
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
            for managed in woodstockAllOrderedSessionsProvider() {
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
        let djiSessions = djiSessionsProvider()
        let phoneSessions = phoneSessionsProvider()
        if let cameraID, (djiSessions[cameraID] != nil || phoneSessions[cameraID] != nil) {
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
        if let managed = previewSessionProvider(cameraID) {
            return InlinePreviewPolicy.supportsInlinePreview(camera: managed.camera)
        }
        guard let saved = kitProvider().cameras.first(where: { $0.id == cameraID }) else {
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
        let orderedIDs = allOrderedSessionsProvider().map(\.cameraID)
        if let dji = djiSessionsProvider()[cameraID] {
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
        if let direct = activeDirectDJISessionProvider(), direct.cameraID == cameraID {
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
        if let phone = phoneSessionsProvider()[cameraID] {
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
        let family = kitProvider().cameras.first(where: { $0.id == cameraID })?.family ?? .zoomBTA1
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
        guard managedSessionProvider(cameraID) != nil, isInlinePreviewSupported(for: cameraID) else {
            return false
        }
        let previouslyEnabled = inlinePreviewEnabledIDs.contains(cameraID)
        let currentKit = kitProvider()
        if currentKit.preferences.rememberInlinePreviewPerCamera,
           let cam = currentKit.cameras.first(where: { $0.id == cameraID }),
           cam.inlinePreviewPreferenceOverride != enabled
        {
            guard mutateKitAndPersist({ mutableKit in
                if let idx = mutableKit.cameras.firstIndex(where: { $0.id == cameraID }) {
                    mutableKit.cameras[idx].inlinePreviewPreferenceOverride = enabled
                }
            }) else {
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
        if let cameraID, previewSessionProvider(cameraID) != nil, isInlinePreviewSupported(for: cameraID) {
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

    // MARK: - Background Suspension, Role Switch & Memory Warning Shedding

    /// Suspends or resumes local VideoToolbox/CoreAnimation preview decoders when iOS transitions
    /// the app into or out of `.background`, preventing background GPU termination while preserving
    /// active recordings, camera datalinks, and user preview selections.
    public func setAppInBackground(_ inBackground: Bool) {
        guard isAppInBackground != inBackground else { return }
        isAppInBackground = inBackground
        let djiSessions = djiSessionsProvider().values
        for dji in djiSessions {
            dji.liveVideo.setBackgroundSuspended(inBackground)
        }
        if let direct = activeDirectDJISessionProvider() {
            direct.liveVideo.setBackgroundSuspended(inBackground)
        }
        if inBackground {
            activityLog.append(
                "system",
                "paused local preview decoders for background (recordings and links preserved)",
                severity: .info
            )
        } else {
            refreshLivePreviewPolicies()
            activityLog.append(
                "system",
                "resumed local preview decoders after foreground return",
                severity: .info
            )
        }
    }

    /// Suspends all optional controller preview demand when switching device role from Controller
    /// to Camera Node so controller previews do not compete with local `AVCaptureSession` capture.
    /// Hard safety rule: NEVER stops active recordings or drops camera control datalinks.
    public func suspendControllerPreviewsForRoleSwitch() {
        if isWoodstockPreviewActive {
            setWoodstockPreviewActive(false)
        }
        disableAllInlinePreviews()
        for phone in phoneSessionsProvider().values {
            phone.clearDecodedPreviewCache()
        }
        for dji in djiSessionsProvider().values {
            dji.liveVideo.flushDisplayBufferForMemoryWarning(removeDisplayedImage: true)
        }
        if let direct = activeDirectDJISessionProvider() {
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

        let phoneSessions = phoneSessionsProvider()
        let djiSessions = djiSessionsProvider()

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
        let allDJISessions: [DJIStationSession] = Array(djiSessions.values)
            + (activeDirectDJISessionProvider().map { [$0] } ?? [])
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

    // MARK: - Remembered Preview Restoration & Session Hooks

    /// Opt-in toggle controlling whether per-camera inline preview selections are remembered for
    /// future reconnects when thermal headroom is healthy (`.nominal`/`.fair`).
    @discardableResult
    public func setRememberInlinePreviewPerCamera(_ remember: Bool) -> Bool {
        mutateKitAndPersist { mutableKit in
            mutableKit.preferences.rememberInlinePreviewPerCamera = remember
            for idx in mutableKit.cameras.indices {
                if remember && InlinePreviewPolicy.supportsInlinePreview(camera: mutableKit.cameras[idx]) {
                    let id = mutableKit.cameras[idx].id
                    let isConnected = self.managedSessionProvider(id)?.linkStatus.isConnected == true
                    if isConnected {
                        mutableKit.cameras[idx].inlinePreviewPreferenceOverride = self.inlinePreviewEnabledIDs.contains(id)
                    }
                } else {
                    mutableKit.cameras[idx].inlinePreviewPreferenceOverride = nil
                }
            }
        }
    }

    /// Restores or auto-enables inline previews when a preview-capable camera connects under
    /// healthy thermal headroom (`.nominal`/`.fair`), bounded by `InlinePreviewPolicy` concurrent
    /// caps and respecting manual per-session dismissal or remembered per-camera preferences.
    public func restoreRememberedInlinePreviewsIfSafe(for cameraID: UUID? = nil) {
        guard InlinePreviewPolicy.canAutoRestoreRememberedPreview(thermal: thermalLevel) else { return }
        let cap = InlinePreviewPolicy.maxConcurrentInlinePreviews(for: thermalLevel)
        guard cap > 0 else { return }

        let kit = kitProvider()
        let rememberPerCamera = kit.preferences.rememberInlinePreviewPerCamera
        let autoShowOnConnect = kit.preferences.autoShowInlinePreviewOnConnect
        guard rememberPerCamera || autoShowOnConnect else { return }

        let candidates: [ManagedCameraSession] = if let cameraID {
            managedSessionProvider(cameraID).map { [$0] } ?? []
        } else {
            allOrderedSessionsProvider()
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

    public func handleSessionLinkDropped(for cameraID: UUID) {
        let hadInline = inlinePreviewEnabledIDs.remove(cameraID) != nil
        let hadExpanded = expandedInlinePreviewCameraID == cameraID
        if hadExpanded {
            expandedInlinePreviewCameraID = nil
        }
        if hadInline || hadExpanded {
            refreshLivePreviewPolicies()
        }
    }

    public func handleSessionLinkConnected(for cameraID: UUID) {
        restoreRememberedInlinePreviewsIfSafe(for: cameraID)
    }

    public func handleDirectSessionConnected(for cameraID: UUID) {
        handleSessionLinkConnected(for: cameraID)
        if expandedInlinePreviewCameraID == cameraID {
            syncSessionInlinePreview(for: cameraID)
        }
    }

    public func handleDirectSessionDisconnected(for cameraID: UUID) {
        handleSessionLinkDropped(for: cameraID)
        manuallyDismissedInlinePreviewIDs.remove(cameraID)
        if expandedInlinePreviewCameraID == cameraID {
            setExpandedInlinePreviewCamera(nil)
        }
    }

    public func disconnectCameraPreview(for id: UUID, disconnectSessions: () -> Void) {
        let hadInline = inlinePreviewEnabledIDs.remove(id) != nil
        manuallyDismissedInlinePreviewIDs.remove(id)
        let hadExpanded = expandedInlinePreviewCameraID == id
        if hadExpanded {
            expandedInlinePreviewCameraID = nil
        }
        djiSessionsProvider()[id]?.setInlinePreviewEnabled(false)
        phoneSessionsProvider()[id]?.setInlinePreviewEnabled(false)
        disconnectSessions()
        if hadInline || hadExpanded {
            refreshLivePreviewPolicies()
        }
    }

    public func handleCameraRemoved(_ id: UUID) {
        if woodstockSoloCameraID == id {
            woodstockSoloCameraID = nil
        }
        inlinePreviewEnabledIDs.remove(id)
        if expandedInlinePreviewCameraID == id {
            expandedInlinePreviewCameraID = nil
        }
        refreshLivePreviewPolicies()
    }

    public func clearPreviewStateForSessionReplacement(_ id: UUID) {
        inlinePreviewEnabledIDs.remove(id)
        if expandedInlinePreviewCameraID == id {
            expandedInlinePreviewCameraID = nil
        }
    }

    public func resetStateForKitReplacement() {
        woodstockSoloCameraID = nil
        inlinePreviewEnabledIDs.removeAll()
        manuallyDismissedInlinePreviewIDs.removeAll()
        expandedInlinePreviewCameraID = nil
    }

    public func syncSessionInlinePreview(for cameraID: UUID) {
        let active = inlinePreviewEnabledIDs.contains(cameraID) || (expandedInlinePreviewCameraID == cameraID)
        djiSessionsProvider()[cameraID]?.setInlinePreviewEnabled(active)
        phoneSessionsProvider()[cameraID]?.setInlinePreviewEnabled(active)
        if let direct = activeDirectDJISessionProvider(), direct.cameraID == cameraID {
            direct.setInlinePreviewEnabled(active)
        }
    }

    public func refreshLivePreviewPolicies() {
        thermalPolicyRefreshCount &+= 1
        if isWoodstockPreviewActive {
            let ordered = woodstockAllOrderedSessionsProvider()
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

        let ordered = allOrderedSessionsProvider()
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
        if let direct = activeDirectDJISessionProvider() {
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
}
