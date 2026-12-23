import Foundation
import Observation

/// Primary live-show console workspace modes exposed to iPadOS keyboard shortcuts and Menu Bar commands.
public enum StageCamWorkspaceMode: String, Equatable, Hashable, Sendable, CaseIterable {
    case controls
    case woodstock
}

/// Hardware-keyboard and iPadOS Menu Bar command actions supported by StageCam's controller console.
public enum StageCamCommandAction: String, Equatable, Hashable, Sendable, CaseIterable {
    /// `Cmd+R`: Non-toggling Start All across eligible cameras (never stops rolling cameras).
    case startAllEligible
    /// `Cmd+Shift+.`: Prepares an epoch-bound Stop All confirmation dialog (never stops silently).
    case prepareStopAll
    /// `Cmd+1`: Switch to Controls view (or return to Controls from Woodstock / Activity Log).
    case switchToControls
    /// `Cmd+2`: Switch to full-screen Woodstock mosaic view when cameras exist.
    case switchToWoodstock
    /// `Cmd+D`: Toggle Auditorium Dim Mode.
    case toggleAuditoriumDimMode
    /// `Cmd+M`: Drop a quick cue marker during an active recording / open take.
    case dropQuickCueMarker
    /// `Cmd+L`: Open Activity Log.
    case openActivityLog
    /// `Cmd+,`: Open Preferences.
    case openPreferences
}

/// UI navigation commands routed from `StageCamCommands` to `ControllerView`.
public enum StageCamNavigationCommand: String, Equatable, Hashable, Sendable {
    case switchToControls
    case switchToWoodstock
    case openActivityLog
    case openPreferences
}

/// Unique, one-shot navigation command envelope observed by `ControllerView`.
public struct StageCamNavigationRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let command: StageCamNavigationCommand

    public init(id: UUID = UUID(), command: StageCamNavigationCommand) {
        self.id = id
        self.command = command
    }
}

/// Explicit reason why a hardware keyboard or menu command was suppressed by safety/focus guards.
public enum StageCamCommandBlockReason: String, Equatable, Hashable, Sendable {
    case controllerInactive
    case editingTextField
    case modalSheetPresented
    case activityLogPresented
    case stopAllConfirmationPending
    case storeUnavailable
    case groupCommandInFlight
    case noEligibleCameras
    case notRecording
    case alreadyInWorkspace
    case showKitLocked
}

/// Outcome of routing a command through `StageCamCommandRouter`.
public enum StageCamCommandDispatchResult: Equatable, Sendable {
    case executed
    case blocked(StageCamCommandBlockReason)

    public var isExecuted: Bool {
        if case .executed = self { return true }
        return false
    }
}

/// Coordinates iPadOS Menu Bar `.commands` and hardware keyboard shortcuts with StageCam's live
/// show safety guarantees:
/// - `Cmd+R` (`startAllEligible`) is strictly non-toggling and never stops rolling cameras.
/// - `Cmd+Shift+.` (`prepareStopAll`) ALWAYS prepares an epoch-bound confirmation dialog on the
///   currently visible workspace (`controller` or `woodstock`) and NEVER invokes `confirmStopAll`
///   or stops any camera silently.
/// - All shortcuts are suppressed while any text field/editor is active (`isEditingTextField`)
///   or when the device is in iPhone Camera Node mode (`!isControllerActive`).
@MainActor
@Observable
public final class StageCamCommandRouter {
    public var isControllerActive: Bool = false
    public var activeWorkspace: StageCamWorkspaceMode = .controls
    private var topLevelModalSheetPresented: Bool = false
    public private(set) var activeModalPresentationIDs: Set<String> = []
    public var isActivityLogPresented: Bool = false
    public private(set) var activeTextFieldIDs: Set<String> = []
    public private(set) var pendingNavigationRequest: StageCamNavigationRequest?
    public private(set) var lastExecutedCommand: StageCamCommandAction?
    public private(set) var lastCueAddResult: ShowCueAddResult?
    public private(set) var dispatchCount: Int = 0

    /// Optional platform probe (wired by the iOS app shell) that inspects live UIKit modal
    /// presentation depth so nested covers/sheets owned by child views (such as Woodstock's
    /// Activity Log cover) also block console shortcuts behind covered screens.
    @ObservationIgnored
    public var modalPresentationProbe: (@MainActor (StageCamWorkspaceMode) -> Bool)?

    public init() {}

    /// `true` whenever a top-level or nested modal sheet/cover is presenting above the console.
    public var isModalSheetPresented: Bool {
        get { topLevelModalSheetPresented || !activeModalPresentationIDs.isEmpty }
        set { topLevelModalSheetPresented = newValue }
    }

    public func setModalPresentation(id: String, isPresented: Bool) {
        if isPresented {
            activeModalPresentationIDs.insert(id)
        } else {
            activeModalPresentationIDs.remove(id)
        }
    }

    /// `true` whenever a text input responder is currently focused so hardware shortcuts never
    /// collide with text entry inside sheets or search fields.
    public var isEditingTextField: Bool {
        !activeTextFieldIDs.isEmpty
    }

    /// Confirmation-dialog owner matching whichever live console surface is currently on screen.
    public var stopAllPresenter: StopAllDialogPresenter {
        activeWorkspace == .woodstock ? .woodstock : .controller
    }

    public func beginTextFieldEditing(id: String) {
        activeTextFieldIDs.insert(id)
    }

    public func endTextFieldEditing(id: String) {
        activeTextFieldIDs.remove(id)
    }

    /// Reconciles tracked text-field IDs when the scene returns to `.active` after an interruption
    /// (such as Control Center), preserving focus if a text input responder is still active and
    /// clearing stale IDs otherwise.
    public func reconcileTextFieldEditing(activeID: String?) {
        if let activeID {
            activeTextFieldIDs = [activeID]
        } else {
            activeTextFieldIDs.removeAll()
        }
    }

    public func clearTextFieldEditing() {
        activeTextFieldIDs.removeAll()
    }

    public func consumeNavigationRequest(id: UUID) {
        if pendingNavigationRequest?.id == id {
            pendingNavigationRequest = nil
        }
    }

    public static func hasActiveRecordingOrOpenTake(store: StageControllerStore) -> Bool {
        let hasRollingCamera = store.allOrderedSessions.contains {
            $0.telemetry.recording.isConfirmedRecording
        }
        let hasOpenTake = store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil
        return hasRollingCamera || hasOpenTake
    }

    /// Evaluates whether `action` is currently permitted under focus, workspace, and show-safety rules.
    ///
    /// - Parameter includeProbe: Pass `false` for SwiftUI menu `.disabled(...)` binding so non-observable
    ///   UIKit presentation probes never leave commands stuck disabled after a nested cover dismisses,
    ///   and `true` (default) at dispatch time so untracked nested covers still block execution safely.
    public func blockReason(
        for action: StageCamCommandAction,
        store: StageControllerStore?,
        includeProbe: Bool = true
    ) -> StageCamCommandBlockReason? {
        guard isControllerActive else {
            return .controllerInactive
        }
        guard !isEditingTextField else {
            return .editingTextField
        }

        let covered = isModalSheetPresented || (includeProbe && (modalPresentationProbe?(activeWorkspace) ?? false))

        switch action {
        case .toggleAuditoriumDimMode:
            guard let store else { return .storeUnavailable }
            guard store.showKitLoadError == nil else { return .showKitLocked }
            return nil

        case .switchToControls:
            guard !covered else { return .modalSheetPresented }
            if store?.pendingStopAllPlan != nil { return .stopAllConfirmationPending }
            if activeWorkspace == .controls && !isActivityLogPresented {
                return .alreadyInWorkspace
            }
            return nil

        case .switchToWoodstock:
            guard !covered else { return .modalSheetPresented }
            if store?.pendingStopAllPlan != nil { return .stopAllConfirmationPending }
            guard let store else { return .storeUnavailable }
            guard !store.allOrderedSessions.isEmpty else { return .noEligibleCameras }
            if activeWorkspace == .woodstock && !isActivityLogPresented {
                return .alreadyInWorkspace
            }
            return nil

        case .openActivityLog:
            guard !covered else { return .modalSheetPresented }
            if store?.pendingStopAllPlan != nil { return .stopAllConfirmationPending }
            guard !isActivityLogPresented else { return .activityLogPresented }
            return nil

        case .openPreferences:
            guard !covered else { return .modalSheetPresented }
            if store?.pendingStopAllPlan != nil { return .stopAllConfirmationPending }
            return nil

        case .startAllEligible:
            guard !covered else { return .modalSheetPresented }
            guard !isActivityLogPresented else { return .activityLogPresented }
            guard let store else { return .storeUnavailable }
            guard store.pendingStopAllPlan == nil else { return .stopAllConfirmationPending }
            guard !store.isGroupCommandInFlight else { return .groupCommandInFlight }
            guard store.groupEligibility.startCount > 0 else { return .noEligibleCameras }
            return nil

        case .prepareStopAll:
            guard !covered else { return .modalSheetPresented }
            guard !isActivityLogPresented else { return .activityLogPresented }
            guard let store else { return .storeUnavailable }
            guard store.pendingStopAllPlan == nil else { return .stopAllConfirmationPending }
            guard !store.isGroupCommandInFlight else { return .groupCommandInFlight }
            guard store.groupEligibility.stopCount > 0 else { return .noEligibleCameras }
            return nil

        case .dropQuickCueMarker:
            guard !covered else { return .modalSheetPresented }
            guard !isActivityLogPresented else { return .activityLogPresented }
            guard let store else { return .storeUnavailable }
            guard Self.hasActiveRecordingOrOpenTake(store: store) else { return .notRecording }
            return nil
        }
    }

    /// Observable enablement predicate for SwiftUI `.commands` menu items.
    /// Relies strictly on observable router/store state so dismissing an untracked nested cover
    /// can never leave menu items stuck disabled; `performSynchronous` / `performStartAllEligible`
    /// still enforce `modalPresentationProbe` at dispatch time.
    public func canExecute(_ action: StageCamCommandAction, store: StageControllerStore?) -> Bool {
        blockReason(for: action, store: store, includeProbe: false) == nil
    }

    /// Executes synchronous commands immediately (Stop All preparation, workspace/sheet navigation,
    /// Auditorium Dim Mode toggle, and quick cue marker drops).
    ///
    /// - Important: `.prepareStopAll` ALWAYS routes through `store.prepareStopAll(presenter:)`
    ///   to present the epoch-bound confirmation dialog and NEVER stops recording directly.
    @discardableResult
    public func performSynchronous(
        _ action: StageCamCommandAction,
        store: StageControllerStore?
    ) -> StageCamCommandDispatchResult {
        if let reason = blockReason(for: action, store: store) {
            return .blocked(reason)
        }

        switch action {
        case .prepareStopAll:
            guard let store else { return .blocked(.storeUnavailable) }
            guard store.prepareStopAll(presenter: stopAllPresenter) != nil else {
                return .blocked(.noEligibleCameras)
            }
            recordExecution(.prepareStopAll)
            return .executed

        case .switchToControls:
            pendingNavigationRequest = StageCamNavigationRequest(command: .switchToControls)
            recordExecution(.switchToControls)
            return .executed

        case .switchToWoodstock:
            pendingNavigationRequest = StageCamNavigationRequest(command: .switchToWoodstock)
            recordExecution(.switchToWoodstock)
            return .executed

        case .toggleAuditoriumDimMode:
            guard let store else { return .blocked(.storeUnavailable) }
            guard store.updatePreferences({ $0.auditoriumDimModeEnabled.toggle() }) else {
                return .blocked(.showKitLocked)
            }
            recordExecution(.toggleAuditoriumDimMode)
            return .executed

        case .dropQuickCueMarker:
            guard let store else { return .blocked(.storeUnavailable) }
            guard let result = store.addCueMarkerWithOutcome(type: .mark) else {
                return .blocked(.notRecording)
            }
            lastCueAddResult = result
            recordExecution(.dropQuickCueMarker)
            return .executed

        case .openActivityLog:
            pendingNavigationRequest = StageCamNavigationRequest(command: .openActivityLog)
            recordExecution(.openActivityLog)
            return .executed

        case .openPreferences:
            pendingNavigationRequest = StageCamNavigationRequest(command: .openPreferences)
            recordExecution(.openPreferences)
            return .executed

        case .startAllEligible:
            // Async command: callers must use `performStartAllEligible(store:)` or `execute(_:store:)`.
            return .blocked(.groupCommandInFlight)
        }
    }

    /// Executes the non-toggling `Cmd+R` Start All Eligible command asynchronously.
    /// Never toggles and never stops cameras already recording.
    @discardableResult
    public func performStartAllEligible(
        store: StageControllerStore?
    ) async -> StageCamCommandDispatchResult {
        if let reason = blockReason(for: .startAllEligible, store: store) {
            return .blocked(reason)
        }
        guard let store else { return .blocked(.storeUnavailable) }
        guard await store.startAllEligible() != nil else {
            return .blocked(.groupCommandInFlight)
        }
        recordExecution(.startAllEligible)
        return .executed
    }

    /// Unified async entry point supporting every `StageCamCommandAction`.
    @discardableResult
    public func execute(
        _ action: StageCamCommandAction,
        store: StageControllerStore?
    ) async -> StageCamCommandDispatchResult {
        if action == .startAllEligible {
            return await performStartAllEligible(store: store)
        }
        return performSynchronous(action, store: store)
    }

    private func recordExecution(_ action: StageCamCommandAction) {
        lastExecutedCommand = action
        dispatchCount &+= 1
    }
}
