import Foundation
import Observation

/// Entry stored on `VirtualLiveSwitcherService`'s undo stack so `UNDO` restores prior
/// Program/Preview bus state and removes the exact cue from `LiveDirectorService` and `show-take.json`.
public struct VirtualSwitcherUndoEntry: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let cue: LiveDirectorCue
    public let previousProgramCameraID: UUID?
    public let previousPreviewCameraID: UUID?
    public let resultingProgramCameraID: UUID
    public let resultingPreviewCameraID: UUID?

    public init(
        cue: LiveDirectorCue,
        previousProgramCameraID: UUID?,
        previousPreviewCameraID: UUID?,
        resultingProgramCameraID: UUID,
        resultingPreviewCameraID: UUID?
    ) {
        self.id = cue.id
        self.cue = cue
        self.previousProgramCameraID = previousProgramCameraID
        self.previousPreviewCameraID = previousPreviewCameraID
        self.resultingProgramCameraID = resultingProgramCameraID
        self.resultingPreviewCameraID = resultingPreviewCameraID
    }
}

/// Typed result of a Virtual Live Switcher operation.
public enum VirtualSwitcherActionOutcome: Equatable, Sendable {
    case switched(cue: LiveDirectorCue, persisted: Bool)
    case previewSelected(cameraID: UUID)
    case undone(removedCue: LiveDirectorCue, persisted: Bool)
    case alreadyOnProgram(cameraID: UUID)
    case nothingToUndo
    case blocked(LiveDirectorBlockReason)

    public var isSwitched: Bool {
        if case .switched = self { return true }
        return false
    }

    public var loggedCue: LiveDirectorCue? {
        if case .switched(let cue, _) = self { return cue }
        return nil
    }
}

/// Broadcast-style M/E Virtual Live Switcher coordinator for Woodstock Director Mode (Issue #64).
///
/// Manages Program (`PGM`) and Preview (`PVW`) camera buses, configurable preview-latency
/// compensation, non-destructive `CUT` / `AUTO` (dissolve) / direct tap-to-cut logging via
/// `LiveDirectorService`, and multi-step `UNDO` synced atomically with `show-take.json`.
///
/// Hard safety invariants:
/// - **Structurally incapable of stopping recording**: holds zero references to recording commands
///   or camera transports, interacting solely through `LiveDirectorService` and `LiveDirectorCameraEndpoint`.
/// - **Preserves wide-angle safety lock**: never clears or disables `liveDirector.safetyWideCameraID`,
///   and strictly blocks switching away while `liveDirector.isSafetyLockEngaged` is active.
/// - **Non-disruptive mode lifecycle**: toggling Director Mode on/off or dismissing Woodstock never
///   interrupts, restarts, or delays active recordings on any camera.
@MainActor
@Observable
public final class VirtualLiveSwitcherService {
    public static let defaultPreviewLatencyOffsetSeconds: Double = 0.25
    public static let previewLatencyOffsetRange: ClosedRange<Double> = 0.0...2.0
    public static let defaultAutoDissolveDurationSeconds: Double = 0.5
    public static let autoDissolveDurationRange: ClosedRange<Double> = 0.1...5.0
    public static let dissolveDurationPresets: [Double] = [0.25, 0.5, 1.0, 1.5, 2.0]

    public private(set) var isDirectorModeActive: Bool = false
    public private(set) var programCameraID: UUID?
    public private(set) var previewCameraID: UUID?
    /// Off by default for safety: when `false`, tapping a Woodstock pane stages Preview (`PVW`);
    /// when `true`, tapping a Woodstock pane cuts directly to Program (`PGM`).
    public private(set) var directTapToCutEnabled: Bool = false
    public private(set) var previewLatencyOffsetSeconds: Double = VirtualLiveSwitcherService.defaultPreviewLatencyOffsetSeconds
    public private(set) var autoDissolveDurationSeconds: Double = VirtualLiveSwitcherService.defaultAutoDissolveDurationSeconds
    public private(set) var undoStack: [VirtualSwitcherUndoEntry] = []
    public private(set) var lastOutcome: VirtualSwitcherActionOutcome?
    public private(set) var lastStatusMessage: String?

    @ObservationIgnored private let liveDirector: LiveDirectorService
    @ObservationIgnored private let orderedCameraIDsProvider: @MainActor () -> [UUID]
    @ObservationIgnored private let persistenceStatusProvider: @MainActor () -> Bool
    @ObservationIgnored private var lastSyncedDirectorProgramID: UUID?

    public init(
        liveDirector: LiveDirectorService,
        orderedCameraIDsProvider: (@MainActor () -> [UUID])? = nil,
        persistenceStatusProvider: (@MainActor () -> Bool)? = nil
    ) {
        self.liveDirector = liveDirector
        self.orderedCameraIDsProvider = orderedCameraIDsProvider ?? { [weak liveDirector] in
            liveDirector?.endpoints.map(\.cameraID) ?? []
        }
        self.persistenceStatusProvider = persistenceStatusProvider ?? { true }
        reconcileCameras()
    }

    public var canUndo: Bool {
        guard let top = undoStack.last else { return false }
        return liveDirector.loggedCues.last?.id == top.id
    }

    public var loggedCutCount: Int {
        undoStack.count
    }

    public var safetyWideCameraID: UUID? {
        liveDirector.safetyWideCameraID
    }

    public var isSafetyLockEngaged: Bool {
        liveDirector.isSafetyLockEngaged
    }

    public var availableCameraIDs: [UUID] {
        orderedCameraIDsProvider()
    }

    /// Clamps a raw latency offset cleanly into `0.0...2.0` seconds (NaN- and infinity-safe).
    public static func clampedLatencyOffset(_ seconds: Double) -> Double {
        guard !seconds.isNaN else { return previewLatencyOffsetRange.lowerBound }
        if seconds == .infinity { return previewLatencyOffsetRange.upperBound }
        if seconds == -.infinity { return previewLatencyOffsetRange.lowerBound }
        let clamped = min(max(seconds, previewLatencyOffsetRange.lowerBound), previewLatencyOffsetRange.upperBound)
        return (clamped * 100.0).rounded() / 100.0
    }

    /// Clamps a raw dissolve duration cleanly into `0.1...5.0` seconds (NaN- and infinity-safe).
    public static func clampedDissolveDuration(_ seconds: Double) -> Double {
        guard !seconds.isNaN else { return defaultAutoDissolveDurationSeconds }
        if seconds == .infinity { return autoDissolveDurationRange.upperBound }
        if seconds == -.infinity { return autoDissolveDurationRange.lowerBound }
        let clamped = min(max(seconds, autoDissolveDurationRange.lowerBound), autoDissolveDurationRange.upperBound)
        return (clamped * 100.0).rounded() / 100.0
    }

    public func setPreviewLatencyOffset(_ seconds: Double) {
        previewLatencyOffsetSeconds = Self.clampedLatencyOffset(seconds)
    }

    public func adjustPreviewLatencyOffset(by delta: Double) {
        setPreviewLatencyOffset(previewLatencyOffsetSeconds + delta)
    }

    public func setAutoDissolveDuration(_ seconds: Double) {
        autoDissolveDurationSeconds = Self.clampedDissolveDuration(seconds)
    }

    public func setDirectTapToCutEnabled(_ enabled: Bool) {
        directTapToCutEnabled = enabled
        lastStatusMessage = enabled ? "Direct Tap-to-Cut ON" : "Direct Tap-to-Cut OFF (tap stages PVW)"
    }

    /// Toggles Director Mode cleanly without ever interrupting recordings or clearing safety locks.
    public func toggleDirectorMode() {
        setDirectorModeActive(!isDirectorModeActive)
    }

    /// Enables or disables Director Mode without ever affecting recordings or wide safety lock.
    public func setDirectorModeActive(_ active: Bool) {
        guard isDirectorModeActive != active else {
            if active { reconcileCameras() }
            return
        }
        isDirectorModeActive = active
        if active {
            // Preserve any existing wide safety designation; if none is set yet, suggest one
            // without ever forcing or clearing the operator's lock.
            if liveDirector.safetyWideCameraID == nil,
               let suggested = liveDirector.suggestedSafetyWideCameraID()
            {
                _ = liveDirector.setSafetyWideCamera(suggested)
            }
            reconcileCameras()
        }
    }

    /// Engages or releases the wide-angle safety lock from Director Mode without ever clearing
    /// `safetyWideCameraID` or interrupting active recordings.
    ///
    /// - Logs a wide-safety return cue whenever engaging the lock moves Program back to Wide.
    /// - Keeps `programCameraID` unchanged and reports failure when the wide safety camera is
    ///   missing or unhealthy.
    @discardableResult
    public func setSafetyLockEngaged(_ engaged: Bool) -> Bool {
        reconcileCameras()
        if engaged {
            let previousPGM = programCameraID
            let previousPVW = previewCameraID
            if !liveDirector.isActive {
                let candidate = liveDirector.safetyWideCameraID ?? liveDirector.suggestedSafetyWideCameraID()
                if let error = liveDirector.activate(safetyWideCameraID: candidate, engageSafetyLock: true) {
                    lastOutcome = .blocked(error)
                    lastStatusMessage = error.summary
                    return false
                }
                guard let safetyID = liveDirector.safetyWideCameraID else {
                    lastOutcome = .blocked(.missingWideSafetyAngle)
                    lastStatusMessage = LiveDirectorBlockReason.missingWideSafetyAngle.summary
                    return false
                }
                if let previousPGM, previousPGM != safetyID {
                    let returnOutcome = liveDirector.logSwitcherCut(
                        to: safetyID,
                        previousProgramCameraID: previousPGM,
                        transitionStyle: .cut,
                        transitionDurationSeconds: nil,
                        latencyOffsetSeconds: previewLatencyOffsetSeconds,
                        reason: "Director safety wide lock",
                        isWideSafetyFallback: true
                    )
                    switch returnOutcome {
                    case .blocked(let reason):
                        lastOutcome = .blocked(reason)
                        lastStatusMessage = reason.summary
                        return false
                    case .switched(let cue), .fellBackToSafetyWide(let cue, _, _):
                        let newPVW = (previousPGM != safetyID && availableCameraIDs.contains(previousPGM))
                            ? previousPGM
                            : (previousPVW ?? availableCameraIDs.first(where: { $0 != safetyID }) ?? safetyID)
                        programCameraID = safetyID
                        previewCameraID = newPVW
                        lastSyncedDirectorProgramID = safetyID
                        undoStack.append(
                            VirtualSwitcherUndoEntry(
                                cue: cue,
                                previousProgramCameraID: previousPGM,
                                previousPreviewCameraID: previousPVW,
                                resultingProgramCameraID: safetyID,
                                resultingPreviewCameraID: newPVW
                            )
                        )
                    }
                } else {
                    programCameraID = safetyID
                    lastSyncedDirectorProgramID = safetyID
                }
            } else {
                let loggedCue = liveDirector.setSafetyLockEngaged(true, reason: "Director safety wide lock")
                if case .blocked(let reason) = liveDirector.lastOutcome {
                    lastOutcome = .blocked(reason)
                    lastStatusMessage = reason.summary
                    return false
                }
                guard liveDirector.isSafetyLockEngaged,
                      let safetyID = liveDirector.safetyWideCameraID,
                      liveDirector.activeProgramCameraID == safetyID
                else {
                    let reason = liveDirector.lastOutcome?.blockReason ?? .missingWideSafetyAngle
                    lastOutcome = .blocked(reason)
                    lastStatusMessage = reason.summary
                    return false
                }
                let newPVW: UUID?
                if let previousPGM, previousPGM != safetyID, availableCameraIDs.contains(previousPGM) {
                    newPVW = previousPGM
                } else if previewCameraID == safetyID,
                          let other = availableCameraIDs.first(where: { $0 != safetyID })
                {
                    newPVW = other
                } else {
                    newPVW = previewCameraID ?? safetyID
                }
                programCameraID = safetyID
                previewCameraID = newPVW
                lastSyncedDirectorProgramID = safetyID
                if let loggedCue {
                    undoStack.append(
                        VirtualSwitcherUndoEntry(
                            cue: loggedCue,
                            previousProgramCameraID: previousPGM,
                            previousPreviewCameraID: previousPVW,
                            resultingProgramCameraID: safetyID,
                            resultingPreviewCameraID: newPVW
                        )
                    )
                }
            }
            lastStatusMessage = "Wide Safety Lock engaged"
            return true
        } else {
            _ = liveDirector.setSafetyLockEngaged(false)
            lastStatusMessage = "Wide Safety Lock released"
            return true
        }
    }

    /// Reconciles `programCameraID` and `previewCameraID` safely whenever cameras connect,
    /// disconnect, reorder, or are changed via `LiveDirectorSheet`.
    /// Preserves explicit user Preview selections (including matching Program) instead of silently
    /// rewriting them to another camera. Never interrupts recordings.
    public func reconcileCameras() {
        let ids = availableCameraIDs
        guard !ids.isEmpty else {
            programCameraID = nil
            previewCameraID = nil
            lastSyncedDirectorProgramID = nil
            return
        }
        let idSet = Set(ids)

        // Sync Program with LiveDirectorService when LiveDirectorSheet changed activeProgramCameraID
        // or engaged a safety lock outside VirtualLiveSwitcherService.
        if let directorPGM = liveDirector.activeProgramCameraID,
           idSet.contains(directorPGM),
           (programCameraID == nil
               || !idSet.contains(programCameraID!)
               || directorPGM != lastSyncedDirectorProgramID
               || (liveDirector.isSafetyLockEngaged && directorPGM == liveDirector.safetyWideCameraID))
        {
            programCameraID = directorPGM
            lastSyncedDirectorProgramID = directorPGM
        } else if let currentPGM = programCameraID, idSet.contains(currentPGM) {
            // Keep current Program.
        } else if let safetyID = liveDirector.safetyWideCameraID, idSet.contains(safetyID) {
            programCameraID = safetyID
            lastSyncedDirectorProgramID = liveDirector.activeProgramCameraID
        } else {
            programCameraID = ids.first
            lastSyncedDirectorProgramID = liveDirector.activeProgramCameraID
        }

        // Preserve any valid user-selected Preview camera (even if it currently matches Program)
        // so CUT/AUTO never silently jump to an unrequested camera.
        if let currentPVW = previewCameraID, idSet.contains(currentPVW) {
            // Keep current Preview.
        } else if let alternate = ids.first(where: { $0 != programCameraID }) {
            previewCameraID = alternate
        } else {
            previewCameraID = programCameraID
        }
    }

    /// Reconciles bus selections when a camera is removed from the kit.
    public func handleCameraRemoved(_ cameraID: UUID) {
        if programCameraID == cameraID {
            programCameraID = nil
        }
        if previewCameraID == cameraID {
            previewCameraID = nil
        }
        reconcileCameras()
    }

    /// Clears the undo history when a fresh take starts (preserving Director Mode, latency, and buses).
    public func resetHistoryForNewTake() {
        undoStack.removeAll()
        lastOutcome = nil
        lastStatusMessage = nil
    }

    /// Stages `cameraID` onto the Preview (`PVW`) bus without logging a cut.
    @discardableResult
    public func selectPreview(_ cameraID: UUID) -> VirtualSwitcherActionOutcome {
        let ids = availableCameraIDs
        guard ids.contains(cameraID) else {
            return recordOutcome(.blocked(.targetNotFound), message: LiveDirectorBlockReason.targetNotFound.summary)
        }
        if programCameraID == nil {
            reconcileCameras()
        }
        previewCameraID = cameraID
        let name = displayName(for: cameraID)
        return recordOutcome(.previewSelected(cameraID: cameraID), message: "PVW → \(name)")
    }

    /// Handles tapping a Woodstock pane while Director Mode is active:
    /// stages Preview (`PVW`) when `directTapToCutEnabled == false`, or cuts directly to Program
    /// (`PGM`) when `directTapToCutEnabled == true`.
    @discardableResult
    public func handlePaneTap(cameraID: UUID) -> VirtualSwitcherActionOutcome {
        if directTapToCutEnabled {
            return cutDirectly(to: cameraID, transitionStyle: .cut, reason: "Direct tap-to-cut")
        }
        return selectPreview(cameraID)
    }

    /// Executes a hard `CUT` promoting Preview (`PVW`) → Program (`PGM`) and flipping the previous
    /// Program camera onto Preview (`PVW`). Logs a latency-compensated cue to `LiveDirectorService`.
    @discardableResult
    public func performCut(reason: String = "Live CUT") -> VirtualSwitcherActionOutcome {
        reconcileCameras()
        guard let targetID = previewCameraID else {
            return recordOutcome(.blocked(.targetNotFound), message: LiveDirectorBlockReason.targetNotFound.summary)
        }
        return executeTransition(
            to: targetID,
            transitionStyle: .cut,
            dissolveDuration: nil,
            reason: reason
        )
    }

    /// Executes an `AUTO` dissolve promoting Preview (`PVW`) → Program (`PGM`) with dissolve metadata
    /// and flipping the previous Program camera onto Preview (`PVW`).
    @discardableResult
    public func performAuto(
        durationSeconds: Double? = nil,
        reason: String = "Live AUTO dissolve"
    ) -> VirtualSwitcherActionOutcome {
        reconcileCameras()
        guard let targetID = previewCameraID else {
            return recordOutcome(.blocked(.targetNotFound), message: LiveDirectorBlockReason.targetNotFound.summary)
        }
        let resolvedDuration = Self.clampedDissolveDuration(durationSeconds ?? autoDissolveDurationSeconds)
        return executeTransition(
            to: targetID,
            transitionStyle: .dissolve,
            dissolveDuration: resolvedDuration,
            reason: reason
        )
    }

    /// Cuts directly to `cameraID` on the Program (`PGM`) bus (used by PGM row taps and Direct Tap-to-Cut).
    @discardableResult
    public func cutDirectly(
        to cameraID: UUID,
        transitionStyle: LiveDirectorTransitionStyle = .cut,
        durationSeconds: Double? = nil,
        reason: String? = nil
    ) -> VirtualSwitcherActionOutcome {
        reconcileCameras()
        let resolvedDuration: Double? = transitionStyle == .dissolve
            ? Self.clampedDissolveDuration(durationSeconds ?? autoDissolveDurationSeconds)
            : nil
        let defaultReason = transitionStyle == .dissolve ? "Direct AUTO dissolve" : "Direct CUT"
        return executeTransition(
            to: cameraID,
            transitionStyle: transitionStyle,
            dissolveDuration: resolvedDuration,
            reason: reason ?? defaultReason
        )
    }

    /// Reverts the most recent live cut cleanly, restoring prior `PGM`/`PVW` selections and
    /// removing the cut entry from `LiveDirectorService` and `show-take.json`.
    /// Never overrides a newer cut logged externally (e.g. from `LiveDirectorSheet`).
    @discardableResult
    public func undoLastCut() -> VirtualSwitcherActionOutcome {
        reconcileCameras()
        guard let entry = undoStack.last else {
            return recordOutcome(.nothingToUndo, message: "Nothing to undo")
        }
        guard liveDirector.loggedCues.last?.id == entry.id else {
            // A newer cut was logged outside VirtualLiveSwitcherService (e.g. LiveDirectorSheet),
            // or the cue log was reset; invalidate stale switcher undo entries instead of
            // reverting behind a newer cut.
            undoStack.removeAll()
            return recordOutcome(.nothingToUndo, message: "Nothing to undo")
        }
        if liveDirector.isSafetyLockEngaged,
           let safetyID = liveDirector.safetyWideCameraID,
           entry.previousProgramCameraID != safetyID
        {
            return recordOutcome(.blocked(.safetyLockEngaged), message: LiveDirectorBlockReason.safetyLockEngaged.summary)
        }

        _ = undoStack.popLast()
        let ids = availableCameraIDs
        let idSet = Set(ids)

        let restoredPGM: UUID? = if let prev = entry.previousProgramCameraID, idSet.contains(prev) {
            prev
        } else {
            liveDirector.safetyWideCameraID.flatMap { idSet.contains($0) ? $0 : nil } ?? ids.first
        }
        let restoredPVW: UUID? = if let prev = entry.previousPreviewCameraID, idSet.contains(prev) {
            prev
        } else {
            ids.first(where: { $0 != restoredPGM }) ?? restoredPGM
        }

        programCameraID = restoredPGM
        previewCameraID = restoredPVW

        let removed = liveDirector.removeLoggedCue(id: entry.id, restoredProgramCameraID: restoredPGM) ?? entry.cue
        lastSyncedDirectorProgramID = liveDirector.activeProgramCameraID
        let persisted = persistenceStatusProvider()
        let restoredName = restoredPGM.map { displayName(for: $0) } ?? "Standby"
        return recordOutcome(
            .undone(removedCue: removed, persisted: persisted),
            message: persisted ? "Undid cut → PGM \(restoredName)" : "Undid cut (save failed)"
        )
    }

    // MARK: - Private helpers

    private func executeTransition(
        to targetID: UUID,
        transitionStyle: LiveDirectorTransitionStyle,
        dissolveDuration: Double?,
        reason: String
    ) -> VirtualSwitcherActionOutcome {
        let ids = availableCameraIDs
        guard ids.contains(targetID) else {
            return recordOutcome(.blocked(.targetNotFound), message: LiveDirectorBlockReason.targetNotFound.summary)
        }
        if liveDirector.isSafetyLockEngaged {
            guard let safetyID = liveDirector.safetyWideCameraID else {
                return recordOutcome(.blocked(.missingWideSafetyAngle), message: LiveDirectorBlockReason.missingWideSafetyAngle.summary)
            }
            if targetID != safetyID {
                return recordOutcome(.blocked(.safetyLockEngaged), message: LiveDirectorBlockReason.safetyLockEngaged.summary)
            }
        }
        if programCameraID == targetID {
            let name = displayName(for: targetID)
            return recordOutcome(.alreadyOnProgram(cameraID: targetID), message: "\(name) already on PGM")
        }

        let prevPGM = programCameraID
        let prevPVW = previewCameraID

        let directorOutcome = liveDirector.logSwitcherCut(
            to: targetID,
            previousProgramCameraID: prevPGM,
            transitionStyle: transitionStyle,
            transitionDurationSeconds: dissolveDuration,
            latencyOffsetSeconds: previewLatencyOffsetSeconds,
            reason: reason
        )

        switch directorOutcome {
        case .blocked(let blockReason):
            return recordOutcome(.blocked(blockReason), message: blockReason.summary)
        case .switched(let cue), .fellBackToSafetyWide(let cue, _, _):
            let newPGM = cue.targetCameraID
            let newPVW: UUID?
            if let prevPGM, prevPGM != newPGM, ids.contains(prevPGM) {
                newPVW = prevPGM
            } else if let prevPVW, prevPVW != newPGM, ids.contains(prevPVW) {
                newPVW = prevPVW
            } else {
                newPVW = ids.first(where: { $0 != newPGM }) ?? newPGM
            }

            programCameraID = newPGM
            previewCameraID = newPVW
            lastSyncedDirectorProgramID = liveDirector.activeProgramCameraID

            let entry = VirtualSwitcherUndoEntry(
                cue: cue,
                previousProgramCameraID: prevPGM,
                previousPreviewCameraID: prevPVW,
                resultingProgramCameraID: newPGM,
                resultingPreviewCameraID: newPVW
            )
            undoStack.append(entry)

            let persisted = persistenceStatusProvider()
            let styleTag: String = if transitionStyle == .dissolve, let dur = cue.transitionDurationSeconds {
                String(format: "AUTO %.2gs", locale: Locale(identifier: "en_US_POSIX"), dur)
            } else {
                "CUT"
            }
            let status = persisted
                ? "\(styleTag) → \(displayName(for: newPGM))"
                : "\(styleTag) → \(displayName(for: newPGM)) (not saved)"
            return recordOutcome(.switched(cue: cue, persisted: persisted), message: status)
        }
    }

    private func displayName(for cameraID: UUID) -> String {
        if let ep = liveDirector.endpoints.first(where: { $0.cameraID == cameraID }) {
            return ep.nickname
        }
        return "Camera"
    }

    private func recordOutcome(
        _ outcome: VirtualSwitcherActionOutcome,
        message: String
    ) -> VirtualSwitcherActionOutcome {
        lastOutcome = outcome
        lastStatusMessage = message
        return outcome
    }
}
