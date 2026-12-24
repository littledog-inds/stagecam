import Foundation
import Observation

/// Coordinates active multi-camera take sidecars, typed cue markers, Live Director cuts,
/// opt-in GPS location tracking, stop-epoch/elapsed continuity invariants, atomic sidecar
/// persistence/retry, fail-closed GPS cleanup blocks, and #168 phone take-context/cue relay.
@MainActor
@Observable
public final class TakeCoordinator {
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

    @ObservationIgnored public private(set) var lastDirectorCuePersisted: Bool = true
    @ObservationIgnored private var locationEnabledAt: Date?

    @ObservationIgnored private let takeSidecars: any ShowTakeSidecarPersistence
    @ObservationIgnored private let locationProvider: any LocationTaggingProvider
    @ObservationIgnored private let activityLog: SessionLogStore
    @ObservationIgnored private let notifications: ActivityNotificationController
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sessionsProvider: @MainActor () -> [ManagedCameraSession]
    @ObservationIgnored private let managedSessionProvider: @MainActor (UUID) -> ManagedCameraSession?
    @ObservationIgnored private let phoneSessionsProvider: @MainActor () -> [PhoneCameraSession]
    @ObservationIgnored private let kitProvider: @MainActor () -> ShowKit
    @ObservationIgnored private let showKitLoadErrorProvider: @MainActor () -> String?
    @ObservationIgnored private let gearInventoryLoadErrorProvider: @MainActor () -> String?
    @ObservationIgnored private let loadGPSCleanupBlockedTakeIDs: @MainActor () throws -> Set<UUID>
    @ObservationIgnored private let saveGPSCleanupBlockedTakeIDs: @MainActor (Set<UUID>) throws -> Void
    @ObservationIgnored private let persistKitGPSCleanupBlockedTakeIDs: @MainActor ([UUID]) -> Void
    @ObservationIgnored private let mutateKitForTake: @MainActor ((inout ShowKit) -> Bool) -> Void
    @ObservationIgnored private let activePreRollJamRecordProvider: @MainActor () -> TimecodeJamSidecarRecord?
    @ObservationIgnored private let evaluateTakeDrift: @MainActor (ShowTakeSidecar, Date) -> TimecodeDriftSummary?
    @ObservationIgnored private let invalidatePreRollJam: @MainActor () -> Void
    @ObservationIgnored private let onNewTakeStarted: @MainActor () -> Void
    @ObservationIgnored private let getLastError: @MainActor () -> String?
    @ObservationIgnored private let setLastError: @MainActor (String?) -> Void

    public init(
        initialKit: ShowKit,
        takeSidecars: any ShowTakeSidecarPersistence,
        locationProvider: any LocationTaggingProvider,
        activityLog: SessionLogStore,
        notifications: ActivityNotificationController,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        sessionsProvider: @escaping @MainActor () -> [ManagedCameraSession],
        managedSessionProvider: (@MainActor (UUID) -> ManagedCameraSession?)? = nil,
        phoneSessionsProvider: (@MainActor () -> [PhoneCameraSession])? = nil,
        kitProvider: @escaping @MainActor () -> ShowKit,
        showKitLoadErrorProvider: @escaping @MainActor () -> String? = { nil },
        gearInventoryLoadErrorProvider: @escaping @MainActor () -> String? = { nil },
        loadGPSCleanupBlockedTakeIDs: @escaping @MainActor () throws -> Set<UUID>,
        saveGPSCleanupBlockedTakeIDs: @escaping @MainActor (Set<UUID>) throws -> Void,
        persistKitGPSCleanupBlockedTakeIDs: @escaping @MainActor ([UUID]) -> Void,
        mutateKitForTake: @escaping @MainActor ((inout ShowKit) -> Bool) -> Void,
        activePreRollJamRecordProvider: @escaping @MainActor () -> TimecodeJamSidecarRecord? = { nil },
        evaluateTakeDrift: @escaping @MainActor (ShowTakeSidecar, Date) -> TimecodeDriftSummary? = { _, _ in nil },
        invalidatePreRollJam: @escaping @MainActor () -> Void = {},
        onNewTakeStarted: @escaping @MainActor () -> Void = {},
        getLastError: @escaping @MainActor () -> String? = { nil },
        setLastError: @escaping @MainActor (String?) -> Void = { _ in }
    ) {
        self.takeSidecars = takeSidecars
        self.locationProvider = locationProvider
        self.activityLog = activityLog
        self.notifications = notifications
        self.dateNow = dateNow
        self.sessionsProvider = sessionsProvider
        self.managedSessionProvider = managedSessionProvider ?? { id in
            sessionsProvider().first(where: { $0.cameraID == id })
        }
        self.phoneSessionsProvider = phoneSessionsProvider ?? {
            sessionsProvider().compactMap { managed in
                if case .phone(let phone) = managed { return phone }
                return nil
            }
        }
        self.kitProvider = kitProvider
        self.showKitLoadErrorProvider = showKitLoadErrorProvider
        self.gearInventoryLoadErrorProvider = gearInventoryLoadErrorProvider
        self.loadGPSCleanupBlockedTakeIDs = loadGPSCleanupBlockedTakeIDs
        self.saveGPSCleanupBlockedTakeIDs = saveGPSCleanupBlockedTakeIDs
        self.persistKitGPSCleanupBlockedTakeIDs = persistKitGPSCleanupBlockedTakeIDs
        self.mutateKitForTake = mutateKitForTake
        self.activePreRollJamRecordProvider = activePreRollJamRecordProvider
        self.evaluateTakeDrift = evaluateTakeDrift
        self.invalidatePreRollJam = invalidatePreRollJam
        self.onNewTakeStarted = onNewTakeStarted
        self.getLastError = getLastError
        self.setLastError = setLastError

        self.recentTakes = (try? takeSidecars.loadAll()) ?? []

        // Fail closed: restore all persisted GPS-cleanup export blocks from BOTH `show-kit.json`
        // and the independent sibling store so corrupt-kit recovery or Reset Show Kit never loses them.
        var persistedBlocked = Set(initialKit.gpsCleanupBlockedTakeIDs)
        do {
            let siblingBlocked = try loadGPSCleanupBlockedTakeIDs()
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
        if initialKit.preferences.locationTaggingEnabled {
            self.locationEnabledAt = self.dateNow()
            self.locationProvider.setEnabled(true)
            self.locationTaggingStatus = self.locationProvider.status
        }
    }

    // MARK: - Revision & Offload Snapshots

    public func bumpTakeSidecarRevision() {
        takeSidecarRevision &+= 1
    }

    public func offloadTakesSnapshot() -> [ShowTakeSidecar] {
        let blocked = gpsCleanupBlockedTakeIDs
        let failClosedAllGPS = showKitLoadErrorProvider() != nil
            || gpsCleanupStateUnreadable
            || gpsCleanupStateSaveFailed
        let sanitizeIfBlocked: (ShowTakeSidecar) -> ShowTakeSidecar = { take in
            if blocked.contains(take.id)
                || (failClosedAllGPS && (take.locationTaggingEnabled || take.startLocation != nil || !take.locationTrack.isEmpty))
            {
                return take.sanitizedForPrivacy(locationTaggingEnabled: false)
            }
            return take
        }
        if let active = activeTake {
            return [sanitizeIfBlocked(active)]
                + recentTakes.filter { $0.id != active.id }.map(sanitizeIfBlocked)
        }
        return recentTakes.map(sanitizeIfBlocked)
    }

    public func isLocationTaggingAllowedForOffload() -> Bool {
        let failClosed = showKitLoadErrorProvider() != nil
            || gpsCleanupStateUnreadable
            || gpsCleanupStateSaveFailed
        if failClosed { return false }
        return kitProvider().preferences.locationTaggingEnabled
    }

    // MARK: - Location & Kit Lifecycle Integration

    /// Propagates iOS scene background/foreground transitions to `LocationTaggingProvider` so GPS
    /// hardware stays stopped while idle/backgrounded and resumes cleanly for active takes.
    public func setAppInBackground(_ inBackground: Bool) {
        locationProvider.setAppInBackground(inBackground)
        locationTaggingStatus = locationProvider.status
    }

    private func syncLocationProviderTakeState() {
        let needsGPSForTake = kitProvider().preferences.locationTaggingEnabled
            && activeTake != nil
            && activeTake?.stoppedAtUTC == nil
        locationProvider.setTakeActive(needsGPSForTake)
        locationTaggingStatus = locationProvider.status
    }

    /// Returns the active take if disabling location tagging requires sanitizing recorded GPS data.
    public func activeTakeRequiringGPSCleanupWhenDisabling(
        previousEnabled: Bool,
        nextEnabled: Bool
    ) -> ShowTakeSidecar? {
        guard previousEnabled && !nextEnabled,
              let take = activeTake
        else { return nil }
        let hadLocationState = take.locationTaggingEnabled
            || take.startLocation != nil
            || !take.locationTrack.isEmpty
        return hadLocationState ? take : nil
    }

    /// Writes a provisional sibling GPS cleanup block before persisting a preference change.
    /// Returns `true` if a provisional block was written and should be reverted on kit-save rollback.
    @discardableResult
    public func writeProvisionalSiblingGPSCleanupBlock(for takeID: UUID) -> Bool {
        guard !gpsCleanupStateUnreadable else { return false }
        do {
            try saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs.union([takeID]))
            return true
        } catch {
            gpsCleanupStateSaveFailed = true
            return false
        }
    }

    public func revertProvisionalSiblingGPSCleanupBlock() {
        guard !gpsCleanupStateUnreadable else { return }
        try? saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs)
    }

    @discardableResult
    public func handleLocationTaggingPreferenceChanged(
        enabled: Bool,
        disablingGPSForActiveTake: Bool
    ) -> Bool {
        locationEnabledAt = enabled ? dateNow() : nil
        locationProvider.setEnabled(enabled)
        syncLocationProviderTakeState()
        if !enabled, let take = activeTake {
            // Immediately strip GPS from any in-flight take if the user disables location tagging.
            let sanitized = take.sanitizedForPrivacy(locationTaggingEnabled: false)
            activeTake = sanitized
            if disablingGPSForActiveTake {
                gpsCleanupBlockedTakeIDs.insert(sanitized.id)
            }
            guard persistActiveTake(includeRenderedExports: true) else {
                if disablingGPSForActiveTake {
                    markTakeBlockedForGPSCleanup(sanitized, underlyingError: getLastError())
                }
                // Preserve the save/cleanup error so the operator knows stale GPS files remain.
                return false
            }
            clearGPSCleanupBlock(for: sanitized.id)
        }
        return true
    }

    public func restorePersistedGPSCleanupBlocks(from loadedKit: ShowKit) {
        for takeID in loadedKit.gpsCleanupBlockedTakeIDs {
            gpsCleanupBlockedTakeIDs.insert(takeID)
        }
        if !gpsCleanupBlockedTakeIDs.isEmpty && gpsCleanupError == nil {
            gpsCleanupError = "GPS cleanup is still pending for \(gpsCleanupBlockedTakeIDs.count) saved take\(gpsCleanupBlockedTakeIDs.count == 1 ? "" : "s"). Export is blocked until cleanup succeeds."
        }
    }

    public func reloadSiblingGPSCleanupBlocksOnReset() {
        do {
            let siblingBlocked = try loadGPSCleanupBlockedTakeIDs()
            gpsCleanupBlockedTakeIDs.formUnion(siblingBlocked)
        } catch {
            gpsCleanupStateUnreadable = true
        }
    }

    public func syncLocationTaggingAfterKitReplace(enabled: Bool) {
        locationEnabledAt = enabled ? dateNow() : nil
        locationProvider.setEnabled(enabled)
        syncLocationProviderTakeState()
    }

    public func clearParticipantToken(for cameraID: UUID) {
        activeTakeParticipantTokens.removeValue(forKey: cameraID)
    }

    public var hasUnresolvedActiveTake: Bool {
        guard let take = activeTake, take.stoppedAtUTC == nil else { return false }
        return hasActiveOrUnresolvedTakeParticipant(in: take)
    }

    // MARK: - Active Recording Records & Typed Cue Markers

    /// Single recording-aware candidate set shared by the cue pad indicator and saved `Slo-Mo` cue
    /// notes: includes ONLY live sessions confirmed recording right now with currently valid live
    /// frame-rate telemetry (never falls back to stale or invalidated take frame rates).
    private func activeRecordingCameraRecords() -> [TakeCameraRecord] {
        sessionsProvider().compactMap { session -> TakeCameraRecord? in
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
        for phone in phoneSessionsProvider()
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
        let saveError = persisted ? nil : getLastError()
        if !persisted {
            // Present cue-sidecar write failures via one shared pinned alert across Controls and Woodstock
            // (cleared automatically when a subsequent save succeeds) rather than duplicating `lastError`.
            setLastError(nil)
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

    // MARK: - Participant Continuity & Reconciliation

    /// Updates a rolling DJI camera's elapsed-time high-water mark immediately from live telemetry
    /// before any disconnect or telemetry gap can clear its recording state. Retains any detected
    /// backward reset (`detectedElapsedReset = true`) until take reconciliation starts a new take.
    public func recordParticipantElapsedObserved(cameraID: UUID, elapsedSeconds: Int) {
        guard let take = activeTake, take.stoppedAtUTC == nil,
              let session = managedSessionProvider(cameraID),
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
    public func isParticipantContinuousInActiveTake(session: ManagedCameraSession) -> Bool {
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
            guard let session = managedSessionProvider(record.cameraID),
                  case .recording(let elapsedSec?) = session.telemetry.recording
            else {
                continue
            }
            recordParticipantElapsedObserved(cameraID: record.cameraID, elapsedSeconds: elapsedSec)
        }
    }

    /// Captures a participant's stop metadata at the exact moment it transitions to `.stopped`
    /// (without mutating `activeTake.cameras` mid-take so live Slo-Mo/historical records stay intact).
    public func recordParticipantStopSnapshotIfNeeded(for session: ManagedCameraSession) {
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
    public func hasActiveOrUnresolvedTakeParticipant(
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
            guard let session = managedSessionProvider(record.cameraID) else {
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
    public func ensureActiveTakeForRollingCamerasIfNeeded() {
        let allSessions = sessionsProvider()
        let rollingSessions = allSessions.filter { $0.telemetry.recording.isConfirmedRecording }
        let anyConnectedUnknown = allSessions.contains {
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

    // MARK: - Live Director Cues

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

    // MARK: - Stop & Finalization Lifecycle

    /// Updates per-camera stop records on the active take and finalizes it ONLY when no camera is
    /// still confirmed recording or in an unknown state.
    public func handleStopResultsForActiveTake(confirmedStopIDs: Set<UUID>) {
        // Never mutate an already-finalized snapshot retained for save retry.
        guard var take = activeTake, take.stoppedAtUTC == nil else { return }
        let stopDate = dateNow()
        for idx in take.cameras.indices {
            let camID = take.cameras[idx].cameraID
            let didConfirmStop = confirmedStopIDs.contains(camID)
                || managedSessionProvider(camID)?.telemetry.recording.isConfirmedStopped == true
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
                if let session = managedSessionProvider(camID) {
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

        let anyStillRollingOrConnectedUnknown = sessionsProvider().contains { session in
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
                if let session = managedSessionProvider(camID) {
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
                if confirmedStopIDs.contains(camID) || managedSessionProvider(camID)?.telemetry.recording.isConfirmedStopped == true {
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
            if let drift = evaluateTakeDrift(take, stopDate) {
                take.timecodeDrift = drift
            }
            // Invalidate the pre-roll jam immediately when the take ends (independent of disk
            // persistence) so a failed save never leaks this take's baseline into the next take,
            // and a later save retry never invalidates a newer take's pre-roll jam.
            invalidatePreRollJam()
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
            setLastError(message)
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

    // MARK: - Save Retry, GPS Cleanup & Exports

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
                let recovered = try loadGPSCleanupBlockedTakeIDs()
                gpsCleanupBlockedTakeIDs.formUnion(recovered)
                gpsCleanupStateUnreadable = false
            } catch {
                allSucceeded = false
                let msg = "Could not load GPS cleanup state (\(error.localizedDescription)). GPS take exports remain blocked."
                gpsCleanupError = msg
                setLastError(msg)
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
                    markTakeBlockedForGPSCleanup(sanitized, underlyingError: getLastError())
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
                setLastError(message)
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
                    setLastError(msg)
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
        if allSucceeded && showKitLoadErrorProvider() == nil && gearInventoryLoadErrorProvider() == nil {
            setLastError(nil)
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
                markTakeBlockedForGPSCleanup(sanitized, underlyingError: getLastError())
                return false
            }
            pendingFailedTakeSaves.removeAll { $0.id == takeID }
            clearGPSCleanupBlock(for: takeID)
            if showKitLoadErrorProvider() == nil && gearInventoryLoadErrorProvider() == nil {
                setLastError(nil)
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
            setLastError(msg)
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
            if showKitLoadErrorProvider() == nil && gearInventoryLoadErrorProvider() == nil {
                setLastError(nil)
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
        setLastError(message)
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
                try saveGPSCleanupBlockedTakeIDs(gpsCleanupBlockedTakeIDs)
                gpsCleanupStateSaveFailed = false
            } catch {
                gpsCleanupStateSaveFailed = true
                let msg = "Failed to persist GPS cleanup block state (\(error.localizedDescription)). GPS exports remain blocked."
                gpsCleanupError = msg
                setLastError(msg)
            }
        }
        let sortedIDs = gpsCleanupBlockedTakeIDs.sorted { $0.uuidString < $1.uuidString }
        persistKitGPSCleanupBlockedTakeIDs(sortedIDs)
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        guard !gpsCleanupBlockedTakeIDs.contains(take.id) else {
            return []
        }
        // Fail closed when `show-kit.json` or the sibling GPS cleanup block file could not load/save:
        // persisted GPS cleanup blocks could not be verified, so block GPS-tagged take exports.
        if (showKitLoadErrorProvider() != nil || gpsCleanupStateUnreadable || gpsCleanupStateSaveFailed),
           (take.locationTaggingEnabled || take.startLocation != nil || !take.locationTrack.isEmpty)
        {
            return []
        }
        let rawURLs = takeSidecars.exportURLs(for: take)
        let prefs = kitProvider().preferences
        let output = prefs.videoMetadata.output
        let allowGPX = VideoMetadataEffectivePolicy.allowsGPXExport(
            take: take,
            currentLocationTaggingEnabled: prefs.locationTaggingEnabled,
            currentPreferences: prefs.videoMetadata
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
            setLastError("Failed to delete take sidecar: \(error.localizedDescription)")
        }
    }

    // MARK: - Active Take Creation & Extension

    private func freshOptInLocationSample(at nowDate: Date) -> LocationSample? {
        guard kitProvider().preferences.locationTaggingEnabled,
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
    public func beginOrExtendTakeSidecar(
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
                    for session in sessionsProvider() where confirmedStartIDs.contains(session.cameraID) {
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
                        var resolvedAlias = ""
                        mutateKitForTake { kit in
                            let previousAliasCount = kit.cameraAliases.count
                            resolvedAlias = ShowCameraAliasGenerator.resolveOrAssign(
                                for: session.cameraID,
                                in: &kit.cameraAliases
                            )
                            return kit.cameraAliases.count != previousAliasCount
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
                        globalOverrideEnabled: activeTakeGlobalOverrideAtStart || kitProvider().preferences.allowMixedFrameRates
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

        let currentPrefs = kitProvider().preferences
        let optIn = currentPrefs.locationTaggingEnabled
        let initialLocation = freshOptInLocationSample(at: anchoredStartUTC)
        let tcSampledAt = dateNow()
        activeTakeGlobalOverrideAtStart = currentPrefs.allowMixedFrameRates
        activeTakeHasKnownRecordingStart = hasKnownRecordingStart
        activeTakeParticipantTokens.removeAll()
        activeTakeObservedStops.removeAll()
        onNewTakeStarted()
        let participatingSessions = sessionsProvider().filter {
            confirmedStartIDs.contains($0.cameraID) || $0.telemetry.recording.isConfirmedRecording
        }

        // Ensure a stable showID, monotonic persistent takeNumber, and stable show-scoped camera aliases.
        var activeShowID = UUID()
        var assignedTakeNumber = 1
        var aliasesByCameraID: [UUID: String] = [:]
        let existingRecentTakes = recentTakes
        mutateKitForTake { kit in
            if let existingShowID = kit.showID {
                activeShowID = existingShowID
            } else {
                activeShowID = UUID()
                kit.showID = activeShowID
            }
            let maxExistingTakeForShow = existingRecentTakes
                .filter { $0.showID == activeShowID }
                .compactMap(\.takeNumber)
                .max() ?? 0
            assignedTakeNumber = max(1, max(kit.nextTakeNumber, maxExistingTakeForShow + 1))
            kit.nextTakeNumber = assignedTakeNumber + 1
            for session in participatingSessions {
                aliasesByCameraID[session.cameraID] = ShowCameraAliasGenerator.resolveOrAssign(
                    for: session.cameraID,
                    in: &kit.cameraAliases
                )
            }
            return true
        }
        for session in participatingSessions {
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
            globalOverrideEnabled: currentPrefs.allowMixedFrameRates
        )
        let policySnapshot = TakeMetadataPolicySnapshot.capture(
            from: currentPrefs,
            at: anchoredStartUTC
        )
        let take = ShowTakeSidecar(
            showTitle: currentPrefs.showTitle,
            startedAtUTC: anchoredStartUTC,
            locationTaggingEnabled: optIn,
            startLocation: initialLocation,
            locationTrack: initialLocation.map { [$0] } ?? [],
            cameras: cameraRecords,
            markers: [],
            frameRateAuditStatus: takeAudit.sidecarStatusTag,
            mixedFrameRateOverrideActive: takeAudit.isOverrideActive,
            timecodeJam: activePreRollJamRecordProvider(),
            showID: activeShowID,
            takeNumber: assignedTakeNumber,
            scene: currentPrefs.videoMetadata.trimmedScene,
            metadataPolicy: policySnapshot
        )
        activeTake = take
        _ = persistActiveTake()
        relayTakeContextToPhoneNodes(for: take)
    }

    // MARK: - #168 Phone Take-Context & Cue Relay Helpers

    public func makePhoneTakeContext(
        for camera: KitCamera,
        activeTake take: ShowTakeSidecar? = nil
    ) -> PhoneNodeTakeContext {
        let resolvedTake = take ?? activeTake
        let openTake = (resolvedTake?.stoppedAtUTC == nil) ? resolvedTake : nil
        let kit = kitProvider()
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
    public func isPhoneBoundParticipantInActiveTake(_ phone: PhoneCameraSession) -> Bool {
        guard let token = activeTakeParticipantTokens[phone.cameraID] else { return false }
        if let expected = token.phoneTakeID, let live = phone.activeTakeID, expected != live {
            return false
        }
        return isParticipantContinuousInActiveTake(session: .phone(phone))
    }

    /// Resolves authoritative take context and cue payloads for a reconnecting phone node if and
    /// only if it remains a continuous bound participant of the open active take.
    public func reconnectTakeReconciliation(
        for session: PhoneCameraSession,
        liveTakeID: UUID?
    ) -> (PhoneNodeTakeContext, [PhoneNodeCuePayload])? {
        guard let take = activeTake, take.stoppedAtUTC == nil else { return nil }
        guard let token = activeTakeParticipantTokens[session.cameraID] else { return nil }
        if let expected = token.phoneTakeID, let liveTakeID, expected != liveTakeID {
            return nil
        }
        guard isParticipantContinuousInActiveTake(session: .phone(session)) else {
            return nil
        }
        let context = makePhoneTakeContext(for: session.camera, activeTake: take)
        let cues = take.markers.map(PhoneNodeCuePayload.init(from:))
        return (context, cues)
    }

    public func relayTakeContextToPhoneNodes(
        for take: ShowTakeSidecar,
        cameraIDs: Set<UUID>? = nil
    ) {
        guard take.stoppedAtUTC == nil,
              let currentActive = activeTake,
              currentActive.stoppedAtUTC == nil,
              currentActive.id == take.id
        else { return }
        let cues = take.markers.map(PhoneNodeCuePayload.init(from:))
        for phone in phoneSessionsProvider() {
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

    // MARK: - Location Samples & Active Recording Start Time

    public func recordLocationSample(_ sample: LocationSample) {
        // Freeze finalized take snapshots awaiting save retry: never append GPS samples after Stop.
        guard kitProvider().preferences.locationTaggingEnabled,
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
            guard let session = managedSessionProvider(cameraID) else { return false }
            return session.sessionObjectID == token.sessionID
                && session.presentation.rosterStatus.recordingPhase.isConfirmedRecording
                && session.recordingEpoch == token.recordingEpoch
                && session.confirmedStopCount == token.confirmedStopCount
        }
        return hasUnbrokenParticipant ? take.startedAtUTC : nil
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
            setLastError("Failed to save active take sidecar: \(error.localizedDescription)")
            return false
        }
    }
}
