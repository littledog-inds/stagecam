import Foundation

extension StageControllerStore {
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
            takeCoordinator.beginOrExtendTakeSidecar(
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
            takeCoordinator.handleStopResultsForActiveTake(confirmedStopIDs: Set(result.confirmedCameraIDs))
        }
        return result
    }

    /// Compact summary of actively recording high-speed slow-motion candidate cameras (e.g. 60/120 fps),
    /// or `nil` when no slow-motion candidate camera is currently recording this take.
    public var sloMoCandidateCameraSummary: String? {
        takeCoordinator.sloMoCandidateCameraSummary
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
        takeCoordinator.addCueMarker(type: type, label: label, note: note, window: window)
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
        takeCoordinator.addCueMarkerWithOutcome(type: type, label: label, note: note, window: window)
    }

    /// Appends a guardrailed `LiveDirectorCue` to the active take (creating an ad-hoc take sidecar
    /// if cameras are already rolling individually) and atomically updates `show-take.json` and
    /// `take.fcpxml`.
    @discardableResult
    public func recordLiveDirectorCue(_ cue: LiveDirectorCue) -> Bool {
        takeCoordinator.recordLiveDirectorCue(cue)
    }

    /// Removes a reverted `LiveDirectorCue` (for example after Virtual Live Switcher `UNDO`) from
    /// the active take and atomically rewrites `show-take.json` and `take.fcpxml`.
    @discardableResult
    public func removeLiveDirectorCue(id: UUID) -> Bool {
        takeCoordinator.removeLiveDirectorCue(id: id)
    }

    /// Finalizes the active take sidecar (called automatically when all cameras stop, or manually).
    /// Retains the exact final take snapshot in `activeTake` (and `pendingFailedTakeSaves`) until
    /// atomic JSON/GPX/FCPXML persistence succeeds; never clears `activeTake` before save succeeds.
    @discardableResult
    public func finalizeActiveTake(confirmedStopIDs: Set<UUID> = []) -> Bool {
        takeCoordinator.finalizeActiveTake(confirmedStopIDs: confirmedStopIDs)
    }

    /// True when one or more finalized or GPS-sanitized takes (or GPS block state writes) failed
    /// to persist and await retry.
    public var hasPendingTakeSaveRetries: Bool {
        takeCoordinator.hasPendingTakeSaveRetries
    }

    /// True when export for `takeID` is blocked because disabling GPS failed to rewrite sanitized files.
    public func isTakeExportBlockedForGPSCleanup(_ takeID: UUID) -> Bool {
        takeCoordinator.isTakeExportBlockedForGPSCleanup(takeID)
    }

    /// Retries persisting any unsaved finalized takes and/or failed GPS-sanitization rewrites.
    @discardableResult
    public func retryFailedTakeSaves() -> Bool {
        takeCoordinator.retryFailedTakeSaves()
    }

    /// Retries rewriting sanitized sidecar files for one GPS-blocked take (or all blocked takes when `nil`).
    @discardableResult
    public func retryGPSCleanup(for takeID: UUID? = nil) -> Bool {
        takeCoordinator.retryGPSCleanup(for: takeID)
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
        takeCoordinator.exportURLs(for: take)
    }

    public func deleteTake(_ take: ShowTakeSidecar) {
        takeCoordinator.deleteTake(take)
    }

    /// Activates or pauses live previews across all ordered cameras (used by Woodstock mode),
    /// applying A12 thermal policies without ever affecting recording or control links.
    public func setWoodstockPreviewActive(_ active: Bool) {
        previewCoordinator.setWoodstockPreviewActive(active)
    }

    /// Sets or clears the currently soloed Woodstock camera so thermal throttling prioritizes it
    /// as the hero feed without ever interrupting recording or datalinks.
    public func setWoodstockSoloCamera(_ cameraID: UUID?) {
        previewCoordinator.setWoodstockSoloCamera(cameraID)
    }

    /// Returns `true` when `cameraID` belongs to a preview-capable family (DJI station or
    /// iPhone/Android Camera Node) and can display an inline Controls preview.
    public func isInlinePreviewSupported(for cameraID: UUID) -> Bool {
        previewCoordinator.isInlinePreviewSupported(for: cameraID)
    }

    /// Returns whether inline live preview is currently enabled on the Controls card for `cameraID`.
    /// Default is `false` for all cameras to protect A12 iPad thermal and battery headroom.
    public func isInlinePreviewEnabled(for cameraID: UUID) -> Bool {
        previewCoordinator.isInlinePreviewEnabled(for: cameraID)
    }

    /// Evaluates the current thermal/capacity decision for `cameraID`'s inline Controls preview.
    public func inlinePreviewDecision(for cameraID: UUID) -> InlinePreviewDecision {
        previewCoordinator.inlinePreviewDecision(for: cameraID)
    }

    /// Enables or disables inline live preview on the Controls screen card for one preview-capable
    /// camera. Respects `PreviewThermalPolicy` guardrails and never interrupts active recordings.
    /// Rolls back and returns `false` if saving a remembered preference fails.
    @discardableResult
    public func setInlinePreviewEnabled(_ enabled: Bool, for cameraID: UUID) -> Bool {
        previewCoordinator.setInlinePreviewEnabled(enabled, for: cameraID)
    }

    /// Toggles inline live preview on the Controls screen card for one preview-capable camera.
    @discardableResult
    public func toggleInlinePreview(for cameraID: UUID) -> Bool {
        previewCoordinator.toggleInlinePreview(for: cameraID)
    }

    /// Tracks the currently expanded single-camera preview modal so it receives slot-0 thermal
    /// priority and cleanly releases transient preview streams on dismiss without affecting recording.
    public func setExpandedInlinePreviewCamera(_ cameraID: UUID?) {
        previewCoordinator.setExpandedInlinePreviewCamera(cameraID)
    }

    /// Turns off all inline and expanded Controls previews without affecting Woodstock or recording.
    public func disableAllInlinePreviews() {
        previewCoordinator.disableAllInlinePreviews()
    }

    /// Suspends all optional controller preview demand when switching device role from Controller
    /// to Camera Node so controller previews do not compete with local `AVCaptureSession` capture.
    /// Hard safety rule: NEVER stops active recordings or drops camera control datalinks.
    public func suspendControllerPreviewsForRoleSwitch() {
        previewCoordinator.suspendControllerPreviewsForRoleSwitch()
    }

    /// Handles `UIApplication.didReceiveMemoryWarningNotification` by shedding optional/non-solo
    /// preview caches and trimming in-memory log buffers without touching `session.log` on disk,
    /// without ever stopping active recordings or dropping camera control links, and without
    /// breaking Pocket 3's warm hardware decode reference chain.
    @discardableResult
    public func handleMemoryWarning() -> MemoryWarningReport {
        previewCoordinator.handleMemoryWarning()
    }

    /// Opt-in toggle controlling whether per-camera inline preview selections are remembered for
    /// future reconnects when thermal headroom is healthy (`.nominal`/`.fair`).
    @discardableResult
    public func setRememberInlinePreviewPerCamera(_ remember: Bool) -> Bool {
        previewCoordinator.setRememberInlinePreviewPerCamera(remember)
    }

    /// Restores or auto-enables inline previews when a preview-capable camera connects under
    /// healthy thermal headroom (`.nominal`/`.fair`), bounded by `InlinePreviewPolicy` concurrent
    /// caps and respecting manual per-session dismissal or remembered per-camera preferences.
    public func restoreRememberedInlinePreviewsIfSafe(for cameraID: UUID? = nil) {
        previewCoordinator.restoreRememberedInlinePreviewsIfSafe(for: cameraID)
    }

    internal func handleSessionLinkDropped(for cameraID: UUID) {
        previewCoordinator.handleSessionLinkDropped(for: cameraID)
    }

    internal func handleSessionLinkConnected(for cameraID: UUID) {
        previewCoordinator.handleSessionLinkConnected(for: cameraID)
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
        takeCoordinator.currentTakeStartUTCForActiveRecording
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
        previewCoordinator.applyThermalLevel(level)
    }

    internal func refreshLivePreviewPolicies() {
        previewCoordinator.refreshLivePreviewPolicies()
    }
}
