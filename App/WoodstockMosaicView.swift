import AVFoundation
import Observation
import StageCamKit
import SwiftUI
import UIKit

// MARK: - Isolated Woodstock Controllers

/// Isolated zoom state and serialized live-zoom command controller for `WoodstockMosaicView`.
/// Keeps pinch-to-zoom feedback, quick-zoom pill state, and serialized command queues out of
/// the root mosaic view so zooming one pane never invalidates sibling panes or HUD chrome.
@MainActor
@Observable
final class WoodstockZoomController {
    enum ZoomBadgeFeedback: Equatable {
        case active(Double)
        case rejected(confirmed: Double)
    }

    private(set) var zoomPillCameraID: UUID?
    private(set) var pinchFeedback: [UUID: ZoomBadgeFeedback] = [:]

    @ObservationIgnored var isDismissing = false
    @ObservationIgnored var suppressDragUntil: Date = .distantPast
    @ObservationIgnored var suppressTapUntil: Date = .distantPast
    @ObservationIgnored private var activePinchBase: [UUID: Double] = [:]
    @ObservationIgnored private var lastPinchEnqueuedTarget: [UUID: Double] = [:]
    @ObservationIgnored private var lastZoomFailedCameras: Set<UUID> = []
    @ObservationIgnored private var pinchBadgeHideTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var zoomSendTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingZoomTargets: [UUID: Double] = [:]
    @ObservationIgnored private var inFlightZoomTargets: [UUID: Double] = [:]
    @ObservationIgnored private var zoomPillAutoHideTask: Task<Void, Never>?

    func feedback(for cameraID: UUID) -> ZoomBadgeFeedback? {
        pinchFeedback[cameraID]
    }

    func preferredBaseZoom(for session: DJIStationSession) -> Double {
        pendingZoomTargets[session.cameraID]
            ?? inFlightZoomTargets[session.cameraID]
            ?? session.currentZoomFactor
    }

    func openQuickZoomPill(
        for session: DJIStationSession,
        reduceMotion: Bool,
        isVoiceOverRunning: Bool
    ) -> Bool {
        guard WoodstockZoomGestureMath.isZoomSupported(supportedStops: session.supportedZoomStops) else {
            return false
        }
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.18)) {
            zoomPillCameraID = session.cameraID
        }
        suppressTapUntil = Date().addingTimeInterval(0.6)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        scheduleZoomPillAutoHide(reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
        return true
    }

    func dismissQuickZoomPill(reduceMotion: Bool) {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
        guard zoomPillCameraID != nil else { return }
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.18)) {
            zoomPillCameraID = nil
        }
    }

    func reconcile(availableIDs: [UUID]) {
        if let pillID = zoomPillCameraID, !availableIDs.contains(pillID) {
            zoomPillCameraID = nil
            zoomPillAutoHideTask?.cancel()
            zoomPillAutoHideTask = nil
        }
    }

    func cancelZoomPillAutoHide() {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
    }

    func scheduleZoomPillAutoHide(reduceMotion: Bool, isVoiceOverRunning: Bool) {
        zoomPillAutoHideTask?.cancel()
        guard !isVoiceOverRunning else { return }
        zoomPillAutoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                self.zoomPillCameraID = nil
            }
        }
    }

    func handlePinchUpdated(
        cameraID: UUID,
        baseZoom: Double,
        targetZoom: Double,
        isNewGesture: Bool,
        store: StageControllerStore
    ) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        if isNewGesture {
            lastPinchEnqueuedTarget[cameraID] = nil
            lastZoomFailedCameras.remove(cameraID)
        }
        activePinchBase[cameraID] = baseZoom
        pinchBadgeHideTasks[cameraID]?.cancel()
        pinchBadgeHideTasks[cameraID] = nil
        pinchFeedback[cameraID] = .active(targetZoom)

        let baseline = lastPinchEnqueuedTarget[cameraID]
            ?? pendingZoomTargets[cameraID]
            ?? inFlightZoomTargets[cameraID]
            ?? store.sessions[cameraID]?.currentZoomFactor
            ?? baseZoom
        if abs(targetZoom - baseline) >= 0.1 {
            lastPinchEnqueuedTarget[cameraID] = targetZoom
            enqueueZoomSend(for: cameraID, factor: targetZoom, store: store)
        }
    }

    func handlePinchEnded(
        for session: DJIStationSession,
        magnification: Double,
        store: StageControllerStore,
        reduceMotion: Bool
    ) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        let cameraID = session.cameraID
        let base = activePinchBase.removeValue(forKey: cameraID)
            ?? pendingZoomTargets[cameraID]
            ?? inFlightZoomTargets[cameraID]
            ?? session.currentZoomFactor
        let lastEnqueued = lastPinchEnqueuedTarget.removeValue(forKey: cameraID)
        if let target = WoodstockZoomGestureMath.clampedPinchFactor(
            baseFactor: base,
            magnification: magnification,
            supportedStops: session.supportedZoomStops
        ) {
            let reference = lastEnqueued
                ?? pendingZoomTargets[cameraID]
                ?? inFlightZoomTargets[cameraID]
                ?? session.currentZoomFactor
            if abs(target - reference) >= 0.05 {
                lastZoomFailedCameras.remove(cameraID)
                pinchFeedback[cameraID] = .active(target)
                enqueueZoomSend(for: cameraID, factor: target, store: store)
            } else if lastZoomFailedCameras.contains(cameraID) {
                pinchFeedback[cameraID] = .rejected(confirmed: session.currentZoomFactor)
            } else if case .rejected = pinchFeedback[cameraID] {
                // Preserve rejection feedback instead of overwriting with an unapplied target.
            } else {
                pinchFeedback[cameraID] = .active(target)
            }
        }
        if case .rejected = pinchFeedback[cameraID] {
            schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: reduceMotion)
        } else {
            schedulePinchBadgeHide(for: cameraID, reduceMotion: reduceMotion)
        }
    }

    func handlePinchCancelled(cameraID: UUID, reduceMotion: Bool) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        activePinchBase[cameraID] = nil
        lastPinchEnqueuedTarget[cameraID] = nil
        schedulePinchBadgeHide(for: cameraID, reduceMotion: reduceMotion)
    }

    func stepZoomAccessibility(
        for session: DJIStationSession,
        increase: Bool,
        store: StageControllerStore,
        reduceMotion: Bool
    ) {
        let current = preferredBaseZoom(for: session)
        guard let next = WoodstockAccessibilityHelper.steppedZoomFactor(
            currentFactor: current,
            increase: increase,
            supportedStops: session.supportedZoomStops
        ) else {
            return
        }
        pinchFeedback[session.cameraID] = .active(next)
        enqueueZoomSend(for: session.cameraID, factor: next, store: store)
        schedulePinchBadgeHide(for: session.cameraID, reduceMotion: reduceMotion)
    }

    func enqueueZoomSend(for cameraID: UUID, factor: Double, store: StageControllerStore) {
        guard !isDismissing else { return }
        pendingZoomTargets[cameraID] = factor
        guard zoomSendTasks[cameraID] == nil else { return }
        zoomSendTasks[cameraID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightZoomTargets[cameraID] = nil
                self.zoomSendTasks[cameraID] = nil
            }
            while !self.isDismissing, let next = self.pendingZoomTargets.removeValue(forKey: cameraID) {
                guard let session = store.sessions[cameraID], session.presentation.rosterStatus.isConnected else {
                    self.pendingZoomTargets[cameraID] = nil
                    let confirmed = store.sessions[cameraID]?.currentZoomFactor ?? 1.0
                    self.pinchFeedback[cameraID] = .rejected(confirmed: confirmed)
                    self.schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: false)
                    break
                }
                self.inFlightZoomTargets[cameraID] = next
                let ok = await store.setZoom(for: cameraID, factor: next)
                self.inFlightZoomTargets[cameraID] = nil
                guard !self.isDismissing else { break }
                if ok {
                    self.lastZoomFailedCameras.remove(cameraID)
                    if let confirmed = store.sessions[cameraID]?.currentZoomFactor,
                       self.pinchFeedback[cameraID] != nil
                    {
                        self.pinchFeedback[cameraID] = .active(confirmed)
                    }
                } else {
                    self.lastZoomFailedCameras.insert(cameraID)
                    let confirmed = store.sessions[cameraID]?.currentZoomFactor ?? 1.0
                    self.pinchFeedback[cameraID] = .rejected(confirmed: confirmed)
                    self.schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: false)
                }
                if self.pendingZoomTargets[cameraID] != nil {
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
        }
    }

    func schedulePinchBadgeHide(for cameraID: UUID, delay: Duration = .seconds(1.2), reduceMotion: Bool) {
        pinchBadgeHideTasks[cameraID]?.cancel()
        pinchBadgeHideTasks[cameraID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                self.pinchFeedback[cameraID] = nil
            }
        }
    }

    func cancelAllTransientTasks() {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
        for task in pinchBadgeHideTasks.values { task.cancel() }
        pinchBadgeHideTasks.removeAll()
        // Drop queued follow-up zoom commands while letting any already-transmitted zoom command
        // finish awaiting its camera ACK instead of spuriously reporting a timeout.
        pendingZoomTargets.removeAll()
        activePinchBase.removeAll()
        lastPinchEnqueuedTarget.removeAll()
        lastZoomFailedCameras.removeAll()
    }
}

/// Isolated HUD, solo, and transient banner state shared cleanly between `WoodstockStage` and
/// `WoodstockStatusOverlay` without invalidating `WoodstockMosaicView` root.
@MainActor
@Observable
final class WoodstockOverlayState {
    var hudVisible = false
    var showSubtleLabels = false
    var interaction = WoodstockInteractionState()
    var soloHintVisible = false
    var swapErrorMessage: String?

    @ObservationIgnored private var hudAutoHideTask: Task<Void, Never>?
    @ObservationIgnored private var soloHintTask: Task<Void, Never>?
    @ObservationIgnored private var swapErrorTask: Task<Void, Never>?

    func cancelHUDAutoHide() {
        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
    }

    func toggleHUD(
        store: StageControllerStore,
        reduceMotion: Bool,
        isVoiceOverRunning: Bool
    ) {
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
            hudVisible.toggle()
        }
        if hudVisible {
            scheduleHUDAutoHide(store: store, reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
        } else {
            cancelHUDAutoHide()
        }
    }

    func hideHUDIfNotVoiceOver(reduceMotion: Bool, isVoiceOverRunning: Bool) {
        guard hudVisible && !isVoiceOverRunning else { return }
        cancelHUDAutoHide()
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.18)) {
            hudVisible = false
        }
    }

    func scheduleHUDAutoHide(
        store: StageControllerStore,
        reduceMotion: Bool,
        isVoiceOverRunning: Bool
    ) {
        cancelHUDAutoHide()
        guard WoodstockAccessibilityHelper.shouldAutoHideHUD(
            isVoiceOverRunning: isVoiceOverRunning,
            hasPendingStopAll: store.pendingStopAllPlan != nil
        ) else {
            return
        }
        hudAutoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            guard WoodstockAccessibilityHelper.shouldAutoHideHUD(
                isVoiceOverRunning: isVoiceOverRunning,
                hasPendingStopAll: store.pendingStopAllPlan != nil
            ) else {
                return
            }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.25)) {
                self.hudVisible = false
            }
        }
    }

    func toggleSolo(
        cameraID: UUID,
        orderedIDs: [UUID],
        store: StageControllerStore,
        reduceMotion: Bool
    ) {
        if !interaction.isSoloActive && orderedIDs.count <= 1 {
            return
        }
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            interaction.toggleSolo(for: cameraID, availableIDs: orderedIDs)
        }
        store.setWoodstockSoloCamera(interaction.soloCameraID)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        soloHintTask?.cancel()
        if interaction.isSoloActive {
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                soloHintVisible = true
            }
            soloHintTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled, let self else { return }
                ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.3)) {
                    self.soloHintVisible = false
                }
            }
        } else {
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.15)) {
                soloHintVisible = false
            }
        }
    }

    func exitSolo(store: StageControllerStore, reduceMotion: Bool) {
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            interaction.exitSolo()
        }
        soloHintTask?.cancel()
        soloHintVisible = false
        store.setWoodstockSoloCamera(nil)
    }

    func showSwapError(_ message: String, reduceMotion: Bool) {
        swapErrorTask?.cancel()
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
            swapErrorMessage = message
        }
        swapErrorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled, let self else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.25)) {
                self.swapErrorMessage = nil
            }
        }
    }

    func cancelAllTransientTasks() {
        cancelHUDAutoHide()
        soloHintTask?.cancel()
        soloHintTask = nil
        swapErrorTask?.cancel()
        swapErrorTask = nil
    }
}

// MARK: - WoodstockMosaicView Root

/// Pure full-screen Woodstock cinema split-screen mosaic.
/// Shows all live camera video feeds edge-to-edge in asymmetric boxes separated only by thin
/// black gutters, with zero permanent control chrome:
/// - Single-tap toggles the auto-hiding HUD (or dismisses an open inline zoom pill).
/// - Double-tap any pane expands it to full-screen solo view; double-tap again returns to mosaic.
/// - Pinch or long-press on zoom-capable panes (gated by `DJICaptureCapabilityProfile`) adjusts
///   live zoom inline without opening a half-screen modal sheet.
/// - Drag any pane onto another pane to swap positions (including promoting to the 62% hero box),
///   persisted in `ShowKit.woodstockPaneOrder`.
/// - Optional low-luminance corner REC runtime indicator remains glanceable when the HUD hides.
struct WoodstockMosaicView: View {
    let store: StageControllerStore
    var demoMode: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    @State private var overlayState = WoodstockOverlayState()
    @State private var zoomController = WoodstockZoomController()
    @State private var showingActivityLogPage = false

    private var orderedSessions: [ManagedCameraSession] {
        store.roster.woodstockSessions
    }

    private var isStopAllDialogPresented: Binding<Bool> {
        Binding(
            get: { store.shouldPresentStopAllDialog(for: .woodstock) },
            set: { presented in
                if !presented && store.shouldPresentStopAllDialog(for: .woodstock) {
                    store.cancelStopAll(for: .woodstock)
                }
            }
        )
    }

    private var stopDialogMessage: String {
        guard let plan = store.pendingStopAllPlan else { return "" }
        let names = plan.targetNames.joined(separator: ", ")
        return "Stops recording on: \(names)."
    }

    var body: some View {
        let sessions = orderedSessions
        let sessionIDs = sessions.map(\.cameraID)

        ZStack {
            Color.black.ignoresSafeArea()

            if sessions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("No Cameras Configured")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("Back to Controls") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            } else {
                VStack(spacing: 0) {
                    WoodstockHUDToastBar(
                        store: store,
                        overlayState: overlayState,
                        onOpenLog: {
                            overlayState.cancelHUDAutoHide()
                            store.notifications.dismissInfoToast()
                            showingActivityLogPage = true
                        }
                    )

                    ZStack {
                        WoodstockStage(
                            store: store,
                            sessions: sessions,
                            sessionIDs: sessionIDs,
                            overlayState: overlayState,
                            zoomController: zoomController,
                            demoMode: demoMode
                        )

                        WoodstockStatusOverlay(
                            store: store,
                            sessions: sessions,
                            overlayState: overlayState,
                            zoomController: zoomController,
                            demoMode: demoMode,
                            onDismiss: { dismiss() },
                            onOpenActivityLog: {
                                overlayState.cancelHUDAutoHide()
                                showingActivityLogPage = true
                            }
                        )
                    }

                    if store.virtualSwitcher.isDirectorModeActive {
                        VirtualLiveSwitcherView(
                            store: store,
                            sessions: sessions,
                            onToggleHUD: {
                                overlayState.toggleHUD(
                                    store: store,
                                    reduceMotion: reduceMotion,
                                    isVoiceOverRunning: isVoiceOverRunning
                                )
                            },
                            onExitDirectorMode: {
                                ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                                    store.virtualSwitcher.setDirectorModeActive(false)
                                }
                            }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        }
        .modifier(WoodstockSystemChromeModifier(overlayState: overlayState))
        .onChange(of: sessionIDs) { _, newIDs in
            overlayState.interaction.reconcile(availableIDs: newIDs)
            zoomController.reconcile(availableIDs: newIDs)
            if overlayState.interaction.soloCameraID == nil {
                overlayState.soloHintVisible = false
            }
            store.setWoodstockSoloCamera(overlayState.interaction.soloCameraID)
            store.virtualSwitcher.reconcileCameras()
        }
        .onAppear {
            zoomController.isDismissing = false
            if WoodstockAccessibilityHelper.shouldShowHUDInitially(isVoiceOverRunning: isVoiceOverRunning) {
                overlayState.hudVisible = true
                overlayState.cancelHUDAutoHide()
            }
            if !demoMode {
                store.setWoodstockPreviewActive(true)
            }
        }
        .onChange(of: isVoiceOverRunning) { _, running in
            if running {
                overlayState.cancelHUDAutoHide()
                zoomController.cancelZoomPillAutoHide()
                overlayState.hudVisible = true
            } else {
                if overlayState.hudVisible {
                    overlayState.scheduleHUDAutoHide(
                        store: store,
                        reduceMotion: reduceMotion,
                        isVoiceOverRunning: false
                    )
                }
                if zoomController.zoomPillCameraID != nil {
                    zoomController.scheduleZoomPillAutoHide(
                        reduceMotion: reduceMotion,
                        isVoiceOverRunning: false
                    )
                }
            }
        }
        .onChange(of: store.pendingStopAllPlan == nil) { wasNil, isNil in
            if !wasNil && isNil && overlayState.hudVisible {
                overlayState.scheduleHUDAutoHide(
                    store: store,
                    reduceMotion: reduceMotion,
                    isVoiceOverRunning: isVoiceOverRunning
                )
            }
        }
        .accessibilityAction(.escape) {
            if zoomController.zoomPillCameraID != nil {
                zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
            } else if overlayState.interaction.isSoloActive {
                overlayState.exitSolo(store: store, reduceMotion: reduceMotion)
            } else {
                dismiss()
            }
        }
        .onDisappear {
            zoomController.isDismissing = true
            store.cancelStopAll(for: .woodstock)
            overlayState.cancelAllTransientTasks()
            zoomController.cancelAllTransientTasks()
            if !demoMode {
                store.setWoodstockSoloCamera(nil)
                store.setWoodstockPreviewActive(false)
            }
        }
        .fullScreenCover(
            isPresented: $showingActivityLogPage,
            onDismiss: {
                if overlayState.hudVisible {
                    overlayState.scheduleHUDAutoHide(
                        store: store,
                        reduceMotion: reduceMotion,
                        isVoiceOverRunning: isVoiceOverRunning
                    )
                }
            }
        ) {
            ActivityLogPageView(store: store)
        }
        .confirmationDialog(
            "Stop \(store.pendingStopAllPlan?.targetCameraIDs.count ?? 0) Recording Camera\(store.pendingStopAllPlan?.targetCameraIDs.count == 1 ? "" : "s")?",
            isPresented: isStopAllDialogPresented,
            titleVisibility: .visible
        ) {
            Button("Stop \(store.pendingStopAllPlan?.targetCameraIDs.count ?? 0) Cameras", role: .destructive) {
                let approvedPlan = store.pendingStopAllPlan
                Task { await store.confirmStopAll(approvedPlan) }
                overlayState.scheduleHUDAutoHide(
                    store: store,
                    reduceMotion: reduceMotion,
                    isVoiceOverRunning: isVoiceOverRunning
                )
            }
            Button("Keep Recording", role: .cancel) {
                store.cancelStopAll(for: .woodstock)
                overlayState.scheduleHUDAutoHide(
                    store: store,
                    reduceMotion: reduceMotion,
                    isVoiceOverRunning: isVoiceOverRunning
                )
            }
        } message: {
            Text(stopDialogMessage)
        }
    }
}

/// Isolates `.statusBarHidden` / `.persistentSystemOverlays` observation of `overlayState.hudVisible`
/// so toggling the HUD does not invalidate `WoodstockMosaicView.body`.
private struct WoodstockSystemChromeModifier: ViewModifier {
    let overlayState: WoodstockOverlayState

    func body(content: Content) -> some View {
        content
            .statusBarHidden(!overlayState.hudVisible)
            .persistentSystemOverlays(overlayState.hudVisible ? .automatic : .hidden)
    }
}

/// Isolated top info toast slot shown only when HUD is visible so interactive `.info` toasts never
/// sit over live video panes or cause `WoodstockMosaicView.body` to observe HUD visibility.
private struct WoodstockHUDToastBar: View {
    let store: StageControllerStore
    let overlayState: WoodstockOverlayState
    let onOpenLog: () -> Void

    var body: some View {
        if overlayState.hudVisible, let infoToast = store.notifications.activeInfoToast {
            HStack {
                Spacer(minLength: 0)
                ActivityToastPillView(
                    notification: infoToast,
                    isDimmed: store.isAuditoriumDimActive,
                    onOpenLog: onOpenLog,
                    onDismiss: {
                        store.notifications.dismissInfoToast()
                    }
                )
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.black)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - WoodstockStage (Video Panes + Gestures)

/// Isolated video stage owning `WoodstockCinemaLayout`, drag-to-swap geometry, and pane gesture
/// routing so HUD toggles, REC timers, and alert banners never invalidate the live video stage.
private struct WoodstockStage: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let sessionIDs: [UUID]
    let overlayState: WoodstockOverlayState
    let zoomController: WoodstockZoomController
    let demoMode: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    // Drag-to-swap geometry and transient drag overlay state.
    @State private var paneFrames: [UUID: CGRect] = [:]
    @GestureState private var activeDrag: ActivePaneDrag?
    @State private var cleanDragSourceID: UUID?

    // Two-finger pinch tracking local to stage gesture coordination.
    @GestureState private var isTwoFingerPinching = false
    @GestureState private var activePinch: ActivePanePinch?

    private struct ActivePaneDrag: Equatable {
        let sourceID: UUID
        let targetID: UUID?
        let location: CGPoint
        let isBlockedByPinch: Bool
    }

    private struct ActivePanePinch: Equatable {
        let cameraID: UUID
        let baseZoom: Double
        let targetZoom: Double
    }

    private var shownSessions: [ManagedCameraSession] {
        let visibleIDs = overlayState.interaction.visibleCameraIDs(orderedIDs: sessionIDs)
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.cameraID, $0) })
        return visibleIDs.compactMap { byID[$0] }
    }

    var body: some View {
        ZStack {
            WoodstockCinemaLayout(gutter: 2) {
                ForEach(Array(shownSessions.enumerated()), id: \.element.cameraID) { index, managed in
                    paneContainer(
                        managed: managed,
                        paneIndex: index,
                        totalCount: sessions.count
                    )
                }
            }
            .ignoresSafeArea(edges: store.virtualSwitcher.isDirectorModeActive ? [.top, .horizontal] : .all)

            if let drag = activeDrag,
               !drag.isBlockedByPinch,
               let sourceSession = sessions.first(where: { $0.cameraID == drag.sourceID })
            {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption2.weight(.semibold))
                    Text(sourceSession.presentation.rosterStatus.nickname)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.78), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast, defaultOpacity: 0.35),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
                )
                .position(x: drag.location.x, y: max(36, drag.location.y - 36))
                .allowsHitTesting(false)
            }
        }
        .coordinateSpace(.named("woodstockMosaic"))
        .onChange(of: sessionIDs) { _, newIDs in
            let validSet = Set(newIDs)
            paneFrames = paneFrames.filter { validSet.contains($0.key) }
        }
        .onChange(of: activeDrag) { previous, current in
            if let current {
                if previous == nil && !current.isBlockedByPinch && !isTwoFingerPinching && activePinch == nil && Date() >= zoomController.suppressDragUntil {
                    cleanDragSourceID = current.sourceID
                } else if current.isBlockedByPinch {
                    cleanDragSourceID = nil
                }
            } else {
                cleanDragSourceID = nil
            }
        }
        .onChange(of: isTwoFingerPinching) { _, pinching in
            // Block drag-to-swap across ALL panes whenever a two-finger pinch is active or just ended.
            cleanDragSourceID = nil
            zoomController.suppressDragUntil = Date().addingTimeInterval(0.45)
            if !pinching {
                cleanDragSourceID = nil
            }
        }
        .onChange(of: activePinch) { previous, current in
            if let current {
                cleanDragSourceID = nil
                let isNew = previous == nil || previous?.cameraID != current.cameraID
                zoomController.handlePinchUpdated(
                    cameraID: current.cameraID,
                    baseZoom: current.baseZoom,
                    targetZoom: current.targetZoom,
                    isNewGesture: isNew,
                    store: store
                )
            } else if let previous {
                cleanDragSourceID = nil
                zoomController.handlePinchCancelled(cameraID: previous.cameraID, reduceMotion: reduceMotion)
            }
        }
        .onDisappear {
            cleanDragSourceID = nil
        }
    }

    @ViewBuilder
    private func paneContainer(
        managed: ManagedCameraSession,
        paneIndex: Int,
        totalCount: Int
    ) -> some View {
        let rosterStatus = managed.presentation.rosterStatus
        let djiSession: DJIStationSession? = {
            if case .dji(let s) = managed { return s }
            return nil
        }()
        let supportedStops = djiSession?.supportedZoomStops ?? []
        let canZoom = djiSession != nil && WoodstockZoomGestureMath.isZoomSupported(supportedStops: supportedStops)
        let canPinchZoom = canZoom && rosterStatus.isConnected
        let isDraggedSource = activeDrag?.isBlockedByPinch == false && activeDrag?.sourceID == managed.cameraID
        let isDropTarget = activeDrag?.isBlockedByPinch == false && activeDrag?.targetID == managed.cameraID
        let canDragSwap = !overlayState.interaction.isSoloActive && totalCount > 1 && zoomController.zoomPillCameraID == nil

        let tapGestures = TapGesture(count: 2)
            .onEnded {
                handleDoubleTap(on: managed.cameraID)
            }
            .exclusively(
                before: TapGesture(count: 1).onEnded {
                    handleSingleTap(on: managed.cameraID)
                }
            )

        let longPressGesture = LongPressGesture(minimumDuration: 0.4, maximumDistance: 10)
            .onEnded { _ in
                guard let djiSession, canZoom, activeDrag == nil, !isTwoFingerPinching, activePinch == nil else { return }
                openQuickZoomPill(for: djiSession)
            }

        let dragSwapGesture = DragGesture(minimumDistance: 24, coordinateSpace: .named("woodstockMosaic"))
            .updating($activeDrag) { value, state, _ in
                guard canDragSwap else { return }
                let blocked = (state?.isBlockedByPinch == true)
                    || isTwoFingerPinching
                    || activePinch != nil
                    || Date() < zoomController.suppressDragUntil
                if blocked {
                    state = ActivePaneDrag(
                        sourceID: managed.cameraID,
                        targetID: nil,
                        location: value.location,
                        isBlockedByPinch: true
                    )
                    return
                }
                let target = WoodstockPaneOrdering.hitTestTargetPane(
                    at: value.location,
                    paneFrames: paneFrames,
                    excluding: managed.cameraID
                )
                state = ActivePaneDrag(
                    sourceID: managed.cameraID,
                    targetID: target,
                    location: value.location,
                    isBlockedByPinch: false
                )
            }
            .onEnded { value in
                let allowSwap = canDragSwap
                    && cleanDragSourceID == managed.cameraID
                    && !isTwoFingerPinching
                    && activePinch == nil
                    && Date() >= zoomController.suppressDragUntil
                cleanDragSourceID = nil
                guard allowSwap else { return }
                zoomController.suppressTapUntil = Date().addingTimeInterval(0.35)
                if let target = WoodstockPaneOrdering.hitTestTargetPane(
                    at: value.location,
                    paneFrames: paneFrames,
                    excluding: managed.cameraID
                ) {
                    let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
                        store.swapWoodstockPanes(managed.cameraID, with: target)
                    }
                    if swapped {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } else {
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
                    }
                }
            }

        let pinchZoomGesture = MagnifyGesture()
            .updating($isTwoFingerPinching) { _, state, _ in
                state = true
            }
            .updating($activePinch) { value, state, _ in
                guard let djiSession, canPinchZoom else { return }
                let base = (state?.cameraID == djiSession.cameraID ? state?.baseZoom : nil)
                    ?? zoomController.preferredBaseZoom(for: djiSession)
                guard let target = WoodstockZoomGestureMath.clampedPinchFactor(
                    baseFactor: base,
                    magnification: Double(value.magnification),
                    supportedStops: djiSession.supportedZoomStops
                ) else {
                    return
                }
                state = ActivePanePinch(
                    cameraID: djiSession.cameraID,
                    baseZoom: base,
                    targetZoom: target
                )
            }
            .onEnded { value in
                cleanDragSourceID = nil
                guard let djiSession, canPinchZoom else {
                    zoomController.suppressDragUntil = Date().addingTimeInterval(0.45)
                    return
                }
                zoomController.handlePinchEnded(
                    for: djiSession,
                    magnification: Double(value.magnification),
                    store: store,
                    reduceMotion: reduceMotion
                )
            }

        let directorRole = directorPaneRole(for: managed.cameraID)
        let isSoloThisPane = overlayState.interaction.soloCameraID == managed.cameraID
        let canToggleSolo = totalCount > 1 || overlayState.interaction.isSoloActive
        let canMoveEarlier = canDragSwap
            && WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: paneIndex, totalPanes: totalCount, isSolo: overlayState.interaction.isSoloActive)
        let canMoveLater = canDragSwap
            && WoodstockAccessibilityHelper.canMoveLater(paneIndex: paneIndex, totalPanes: totalCount, isSolo: overlayState.interaction.isSoloActive)
        let canPromoteHero = canDragSwap
            && WoodstockAccessibilityHelper.canPromoteToHero(paneIndex: paneIndex, isSolo: overlayState.interaction.isSoloActive)
        let activeLensLabel: String? = {
            switch managed {
            case .dji(let session):
                return session.activeOpticalLens?.displayLabel
            case .phone(let session):
                return session.activeLens?.shortLabel
            }
        }()
        let paneA11yHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: isSoloThisPane,
            canToggleSolo: canToggleSolo,
            canZoom: canZoom,
            canSwap: canDragSwap,
            isDirectorMode: store.virtualSwitcher.isDirectorModeActive,
            directTapToCutEnabled: store.virtualSwitcher.directTapToCutEnabled,
            isZoomPillOpen: zoomController.zoomPillCameraID != nil
        )
        let previewWarning = panePreviewStatusWarning(for: managed)

        ZStack {
            Group {
                switch managed {
                case .dji(let session):
                    WoodstockVideoPane(
                        session: session,
                        preferences: store.kit.preferences,
                        paneIndex: paneIndex,
                        overlayState: overlayState,
                        demoMode: demoMode
                    )
                case .phone(let session):
                    WoodstockPhoneVideoPane(
                        session: session,
                        preferences: store.kit.preferences,
                        paneIndex: paneIndex,
                        overlayState: overlayState,
                        demoMode: demoMode
                    )
                }
            }
            .opacity(isDraggedSource ? 0.58 : 1.0)
            .overlay {
                if isDraggedSource {
                    Rectangle()
                        .strokeBorder(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .allowsHitTesting(false)
                } else if isDropTarget {
                    Rectangle()
                        .strokeBorder(Color.blue.opacity(0.9), lineWidth: 3)
                        .background(Color.blue.opacity(0.14))
                        .overlay {
                            Text(paneIndex == 0 ? "Swap with Hero" : "Swap Pane")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.75), in: Capsule())
                        }
                        .allowsHitTesting(false)
                } else if store.virtualSwitcher.isDirectorModeActive {
                    WoodstockDirectorPaneOverlay(switcher: store.virtualSwitcher, cameraID: managed.cameraID)
                }
            }
            .contentShape(Rectangle())
            .gesture(tapGestures)
            .simultaneousGesture(longPressGesture)
            .simultaneousGesture(dragSwapGesture)
            .simultaneousGesture(pinchZoomGesture)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .modifier(
                WoodstockPaneAccessibilityLabelModifier(
                    presentation: managed.presentation,
                    activeLensLabel: activeLensLabel,
                    isSolo: isSoloThisPane,
                    paneIndex: paneIndex,
                    totalPanes: totalCount,
                    directorRole: directorRole,
                    isSafetyLocked: store.virtualSwitcher.isSafetyLockEngaged,
                    previewStatusWarning: previewWarning
                )
            )
            .accessibilityHint(paneA11yHint)
            .accessibilityAction {
                handleSingleTap(on: managed.cameraID)
            }
            .accessibilityAction(named: Text(overlayState.hudVisible ? "Hide Controls HUD" : "Show Controls HUD")) {
                overlayState.toggleHUD(store: store, reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
            }
            .modifier(
                WoodstockPaneAccessibilityActionsModifier(
                    canToggleSolo: canToggleSolo,
                    soloActionName: isSoloThisPane ? "Exit Solo View" : "Solo Camera",
                    canZoom: canZoom,
                    canPinchZoom: canPinchZoom,
                    canMoveEarlier: canMoveEarlier,
                    canMoveLater: canMoveLater,
                    canPromoteHero: canPromoteHero,
                    onToggleSolo: {
                        handleDoubleTap(on: managed.cameraID)
                    },
                    onAdjustZoom: {
                        if let djiSession {
                            openQuickZoomPill(for: djiSession)
                        }
                    },
                    onZoomIn: {
                        if let djiSession {
                            zoomController.stepZoomAccessibility(
                                for: djiSession,
                                increase: true,
                                store: store,
                                reduceMotion: reduceMotion
                            )
                        }
                    },
                    onZoomOut: {
                        if let djiSession {
                            zoomController.stepZoomAccessibility(
                                for: djiSession,
                                increase: false,
                                store: store,
                                reduceMotion: reduceMotion
                            )
                        }
                    },
                    onMoveEarlier: {
                        swapPaneAccessibility(managed.cameraID, direction: .earlier)
                    },
                    onMoveLater: {
                        swapPaneAccessibility(managed.cameraID, direction: .later)
                    },
                    onPromoteHero: {
                        promotePaneToHeroAccessibility(managed.cameraID)
                    }
                )
            )

            if let djiSession {
                WoodstockPaneZoomOverlay(
                    store: store,
                    session: djiSession,
                    zoomController: zoomController,
                    canZoom: canZoom
                )
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("woodstockMosaic"))
        } action: { rect in
            paneFrames[managed.cameraID] = rect
        }
    }

    private func handleSingleTap(on cameraID: UUID) {
        guard Date() >= zoomController.suppressTapUntil else { return }
        if zoomController.zoomPillCameraID != nil {
            zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
            return
        }
        if store.virtualSwitcher.isDirectorModeActive {
            let outcome = store.virtualSwitcher.handlePaneTap(cameraID: cameraID)
            switch outcome {
            case .switched:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .previewSelected, .alreadyOnProgram:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .blocked, .nothingToUndo:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .undone:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            return
        }
        overlayState.toggleHUD(store: store, reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
    }

    private func handleDoubleTap(on cameraID: UUID) {
        guard Date() >= zoomController.suppressTapUntil else { return }
        zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
        overlayState.toggleSolo(
            cameraID: cameraID,
            orderedIDs: sessionIDs,
            store: store,
            reduceMotion: reduceMotion
        )
    }

    private func openQuickZoomPill(for session: DJIStationSession) {
        let opened = zoomController.openQuickZoomPill(
            for: session,
            reduceMotion: reduceMotion,
            isVoiceOverRunning: isVoiceOverRunning
        )
        if opened {
            overlayState.hideHUDIfNotVoiceOver(reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
        }
    }

    private func swapPaneAccessibility(_ cameraID: UUID, direction: WoodstockPaneSwapDirection) {
        guard let target = WoodstockAccessibilityHelper.swapTargetID(
            for: cameraID,
            direction: direction,
            orderedIDs: sessionIDs
        ) else {
            return
        }
        let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            store.swapWoodstockPanes(cameraID, with: target)
        }
        if swapped {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
        }
    }

    private func promotePaneToHeroAccessibility(_ cameraID: UUID) {
        guard let heroID = sessionIDs.first, heroID != cameraID else { return }
        let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            store.swapWoodstockPanes(cameraID, with: heroID)
        }
        if swapped {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
        }
    }

    private func panePreviewStatusWarning(for managed: ManagedCameraSession) -> String? {
        guard !demoMode else { return nil }
        switch managed {
        case .dji(let session):
            switch session.liveVideo.state {
            case .pausedForThermal:
                return "Preview paused due to thermal state"
            case .stalled:
                return "Reconnecting video"
            case .waitingForKeyframe:
                return "Waiting for video frame"
            case .idle, .streaming:
                return nil
            }
        case .phone(let session):
            switch session.previewState {
            case .pausedForThermal:
                return "Preview paused due to thermal state"
            case .stalled:
                return "Reconnecting video"
            case .waitingForKeyframe:
                return "Waiting for video frame"
            case .idle, .streaming:
                return nil
            }
        }
    }

    private func directorPaneRole(for cameraID: UUID) -> WoodstockDirectorPaneRole {
        guard store.virtualSwitcher.isDirectorModeActive else { return .none }
        let isProgram = store.virtualSwitcher.programCameraID == cameraID
        let isPreview = store.virtualSwitcher.previewCameraID == cameraID && !isProgram
        let isSafety = store.virtualSwitcher.safetyWideCameraID == cameraID
        switch (isProgram, isPreview, isSafety) {
        case (true, _, true): return .programAndSafety
        case (true, _, false): return .program
        case (false, true, true): return .previewAndSafety
        case (false, true, false): return .preview
        case (false, false, true): return .safetyWide
        case (false, false, false): return .none
        }
    }
}

/// Isolated zoom badge + quick-zoom stop pill overlay for one DJI pane so pinch/zoom updates on
/// one camera never invalidate sibling panes.
private struct WoodstockPaneZoomOverlay: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let zoomController: WoodstockZoomController
    let canZoom: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    var body: some View {
        let isZoomPillOpen = zoomController.zoomPillCameraID == session.cameraID && canZoom
        let activeFeedback = zoomController.feedback(for: session.cameraID)

        ZStack {
            if let feedback = activeFeedback {
                VStack {
                    Spacer()
                    Group {
                        switch feedback {
                        case .active(let zoomValue):
                            Text(WoodstockZoomGestureMath.formatZoom(zoomValue))
                                .foregroundStyle(.white.opacity(0.9))
                        case .rejected(let confirmed):
                            Text("Zoom failed · \(WoodstockZoomGestureMath.formatZoom(confirmed))")
                                .foregroundStyle(.orange.opacity(0.95))
                        }
                    }
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.72), in: Capsule())
                    .padding(.bottom, isZoomPillOpen ? 56 : 14)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if isZoomPillOpen {
                VStack {
                    Spacer()
                    inlineQuickZoomPill
                        .padding(.horizontal, 10)
                        .padding(.bottom, 12)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.95)))
            }
        }
    }

    private var inlineQuickZoomPill: some View {
        let stops = session.supportedZoomStops
        let canSend = session.presentation.rosterStatus.isConnected
            && !session.isInPlaybackMode
            && !session.isPlaybackExitUncertain
            && session.opticalLensProfile.zoomWriteBlockReason(in: session.opticalCaptureContext) == nil
        return HStack(spacing: 6) {
            Text(session.presentation.rosterStatus.nickname)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .consoleTailTruncatingLabel()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(stops, id: \.self) { stop in
                        let isSelected = abs(session.currentZoomFactor - stop) < 0.05
                        Button {
                            zoomController.scheduleZoomPillAutoHide(
                                reduceMotion: reduceMotion,
                                isVoiceOverRunning: isVoiceOverRunning
                            )
                            zoomController.enqueueZoomSend(for: session.cameraID, factor: stop, store: store)
                        } label: {
                            Text(WoodstockZoomGestureMath.formatZoom(stop))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .consoleSingleLinePill()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 36)
                                .background(
                                    isSelected ? ConsolePalette.steelInteractive : Color.white.opacity(0.16),
                                    in: Capsule()
                                )
                                .consoleAccessibleHitTarget()
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .accessibilityLabel("\(session.presentation.rosterStatus.nickname) zoom \(WoodstockZoomGestureMath.formatZoom(stop))")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Button {
                zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.80))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss quick zoom controls")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
    }
}

/// Isolated PGM / PVW / SAFE Director Mode border and badge overlay for one Woodstock pane.
private struct WoodstockDirectorPaneOverlay: View {
    let switcher: VirtualLiveSwitcherService
    let cameraID: UUID
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let isProgram = switcher.programCameraID == cameraID
        let isPreview = switcher.previewCameraID == cameraID && !isProgram
        let isSafety = switcher.safetyWideCameraID == cameraID

        ZStack(alignment: .bottomLeading) {
            if isProgram {
                Rectangle()
                    .strokeBorder(Color(red: 0.92, green: 0.18, blue: 0.18), lineWidth: 3.5)
            } else if isPreview {
                Rectangle()
                    .strokeBorder(Color(red: 0.18, green: 0.78, blue: 0.36), lineWidth: 3.0)
            }

            if isProgram || isPreview || isSafety {
                HStack(spacing: 4) {
                    if isProgram {
                        Text("PGM")
                            .font(.caption2.weight(.heavy).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.84, green: 0.14, blue: 0.14), in: Capsule())
                    } else if isPreview {
                        Text("PVW")
                            .font(.caption2.weight(.heavy).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.12, green: 0.60, blue: 0.28), in: Capsule())
                    }
                    if isSafety {
                        Text(switcher.isSafetyLockEngaged ? "SAFE LOCK" : "SAFE")
                            .font(.caption2.weight(.bold).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                reduceTransparency
                                    ? Color(red: 0.14, green: 0.38, blue: 0.74)
                                    : Color(red: 0.14, green: 0.38, blue: 0.74).opacity(0.88),
                                in: Capsule()
                            )
                    }
                }
                .padding(8)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - WoodstockStatusOverlay (HUD, Alerts, Corner REC Timer)

/// Isolated sibling overlay rendering the auto-hiding Woodstock HUD, critical battery/storage
/// banners, solo/swap hints, and 1 Hz corner REC runtime timer without ever invalidating
/// `WoodstockStage` or live video panes.
private struct WoodstockStatusOverlay: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let overlayState: WoodstockOverlayState
    let zoomController: WoodstockZoomController
    let demoMode: Bool
    let onDismiss: () -> Void
    let onOpenActivityLog: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    @State private var focusedShotRecallCameraID: UUID?

    private var shownSessions: [ManagedCameraSession] {
        let orderedIDs = sessions.map(\.cameraID)
        let visibleIDs = overlayState.interaction.visibleCameraIDs(orderedIDs: orderedIDs)
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.cameraID, $0) })
        return visibleIDs.compactMap { byID[$0] }
    }

    private var recordingCount: Int {
        sessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    private var streamingCount: Int {
        sessions.filter { managed in
            switch managed {
            case .dji(let s):
                s.liveVideo.state == .streaming || (demoMode && s.presentation.rosterStatus.isConnected)
            case .phone(let s):
                s.previewState == .streaming || (demoMode && s.presentation.rosterStatus.isConnected)
            }
        }.count
    }

    private var woodstockCriticalBatteryMessage: String? {
        let items = CameraAlertSummaryFormatter.batteryAlertItems(from: store.cameraAlertSnapshots)
        return CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: items)
    }

    private var woodstockCriticalStorageBanner: (message: String, hasFull: Bool)? {
        let items = CameraAlertSummaryFormatter.storageAlertItems(from: store.cameraAlertSnapshots)
        guard let message = CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: items) else {
            return nil
        }
        return (message, items.contains { $0.level == .full })
    }

    private var hasPersistentWarningBanner: Bool {
        woodstockCriticalBatteryMessage != nil
            || woodstockCriticalStorageBanner != nil
            || (store.lastGroupSummary != nil && !store.lastGroupOutcomeSucceeded)
            || (store.lastPresetSummary != nil && !store.lastPresetOutcomeSucceeded)
            || !store.notifications.visiblePinnedAlerts.isEmpty
    }

    private func scheduleHUDAutoHide() {
        overlayState.scheduleHUDAutoHide(
            store: store,
            reduceMotion: reduceMotion,
            isVoiceOverRunning: isVoiceOverRunning
        )
    }

    var body: some View {
        ZStack {
            if let swapErrorMessage = overlayState.swapErrorMessage {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(swapErrorMessage)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.80), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.65),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                    )
                    .padding(.top, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            } else if overlayState.soloHintVisible,
                      !overlayState.hudVisible,
                      let soloID = overlayState.interaction.soloCameraID,
                      let soloSession = sessions.first(where: { $0.cameraID == soloID })
            {
                VStack {
                    Text("Solo · \(soloSession.presentation.rosterStatus.nickname) · Double-tap to return")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                                lineWidth: reduceTransparency || colorSchemeContrast == .increased ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                            )
                        )
                        .padding(.top, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if store.kit.preferences.woodstockCornerRecTimerEnabled && !overlayState.hudVisible && recordingCount > 0 {
                WoodstockCornerRecTimerOverlay(
                    store: store,
                    sessions: sessions,
                    demoMode: demoMode
                )
            }

            if demoMode {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text("DEMO · AI-GENERATED STILLS")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.62), in: Capsule())
                            .padding(10)
                    }
                }
                .allowsHitTesting(false)
            }

            if overlayState.hudVisible {
                floatingHUD
                    .transition(.opacity)
            } else if hasPersistentWarningBanner {
                VStack {
                    persistentWarningBannerView
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    Spacer()
                }
            }
        }
    }

    private func woodstockCriticalCameraBanner(_ message: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(ConsolePalette.crimsonBadge)
            Text(message)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ConsolePalette.smokedHUDGlass, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(ConsolePalette.crimsonBadge.opacity(0.75), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var persistentWarningBannerView: some View {
        VStack(spacing: 6) {
            if let criticalBattery = woodstockCriticalBatteryMessage {
                woodstockCriticalCameraBanner(criticalBattery, systemImage: "battery.25")
            }
            if let criticalStorage = woodstockCriticalStorageBanner {
                woodstockCriticalCameraBanner(
                    criticalStorage.message,
                    systemImage: criticalStorage.hasFull ? "internaldrive.fill" : "internaldrive"
                )
            }
            if let alertSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ConsolePalette.amberText)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(alertSummary)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        if let firstExclusion = store.lastGroupExclusions.first {
                            Text("\(firstExclusion.nickname): \(firstExclusion.reason)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    Spacer()
                    Button {
                        onDismiss()
                    } label: {
                        Text("Controls")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(ConsolePalette.amberWarning)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            ConsolePalette.amberWarning.opacity(colorSchemeContrast == .increased ? 0.95 : 0.75),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
            } else if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ConsolePalette.amberText)
                    Text(presetSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        store.dismissPresetSummary()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ConsolePalette.amberText)
                    .accessibilityLabel("Dismiss preset warning")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.vertical, 4)
                .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            ConsolePalette.amberWarning.opacity(colorSchemeContrast == .increased ? 0.95 : 0.75),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
            } else if let pinnedAlert = store.notifications.visiblePinnedAlerts.first {
                let overflow = max(0, store.notifications.pinnedAlerts.count - 1)
                VStack(spacing: 6) {
                    ActivityPinnedAlertBanner(
                        alert: pinnedAlert,
                        onOpenLog: onOpenActivityLog,
                        onDismiss: { store.notifications.dismissPinnedAlert(id: pinnedAlert.id) }
                    )
                    if overflow > 0 {
                        ActivityHiddenAlertsChip(
                            hiddenCount: overflow,
                            onOpenLog: onOpenActivityLog
                        )
                    }
                }
            }
        }
    }

    private var floatingHUD: some View {
        let shown = shownSessions
        let shownDJISessions: [DJIStationSession] = shown.compactMap {
            if case .dji(let s) = $0 { return s }
            return nil
        }
        return VStack {
            hudTopBar
            hudStatusBanners
            Spacer()
            hudMultiLensStrip(shownDJISessions: shownDJISessions)
            if !store.virtualSwitcher.isDirectorModeActive {
                hudTypedCuePad
            }
            hudShotRecallStrip(shownSessions: shown)
            hudBottomControlBar(shownDJISessions: shownDJISessions)
        }
    }

    @ViewBuilder
    private var hudTopBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Button {
                    onDismiss()
                } label: {
                    Label("Controls", systemImage: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)

                if overlayState.interaction.isSoloActive {
                    Button {
                        overlayState.exitSolo(store: store, reduceMotion: reduceMotion)
                        scheduleHUDAutoHide()
                    } label: {
                        Label("Mosaic", systemImage: "square.grid.2x2")
                            .font(.subheadline.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePalette.steelInteractive)
                }

                HStack(spacing: 10) {
                    WoodstockWordmarkView(fontSize: 13, isActive: true, isDimmed: false)
                    Text("\(streamingCount)/\(sessions.count) live")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .consoleSingleLinePill()
                        .foregroundStyle(.white.opacity(0.85))
                    if recordingCount > 0 {
                        HStack(spacing: 4) {
                            if differentiateWithoutColor {
                                Image(systemName: "record.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(ConsolePalette.crimsonBadge)
                            } else {
                                Circle().fill(ConsolePalette.crimsonBadge).frame(width: 7, height: 7)
                            }
                            Text("\(recordingCount) REC")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .consoleSingleLinePill()
                                .contentTransition(.numericText(value: Double(recordingCount)))
                                .foregroundStyle(ConsolePalette.crimsonBadge)
                        }
                    }
                    if store.thermalLevel >= .serious {
                        Label(
                            store.thermalLevel == .critical ? "Thermal pause" : "Thermal throttle",
                            systemImage: "thermometer.high"
                        )
                        .font(.caption2.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(ConsolePalette.amberText)
                    }
                }
                .padding(.horizontal, 6)

                Button {
                    _ = store.updatePreferences { prefs in
                        prefs.woodstockCornerRecTimerEnabled.toggle()
                    }
                    scheduleHUDAutoHide()
                } label: {
                    Image(
                        systemName: store.kit.preferences.woodstockCornerRecTimerEnabled
                            ? "timer.circle.fill"
                            : "timer"
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .font(.subheadline)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(store.kit.preferences.woodstockCornerRecTimerEnabled ? ConsolePalette.crimsonBadge : .white)
                .accessibilityLabel(
                    store.kit.preferences.woodstockCornerRecTimerEnabled
                        ? "Hide corner REC timer"
                        : "Show corner REC timer"
                )
                .accessibilityAddTraits(store.kit.preferences.woodstockCornerRecTimerEnabled ? .isSelected : [])

                Button {
                    ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .smooth(duration: 0.28)) {
                        store.virtualSwitcher.toggleDirectorMode()
                    }
                    scheduleHUDAutoHide()
                } label: {
                    Label(
                        "Director",
                        systemImage: store.virtualSwitcher.isDirectorModeActive
                            ? "rectangle.split.2x1.fill"
                            : "rectangle.split.2x1"
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(store.virtualSwitcher.isDirectorModeActive ? ConsolePalette.crimsonBadge : .white)
                .accessibilityLabel(
                    store.virtualSwitcher.isDirectorModeActive
                        ? "Hide Director Mode switcher"
                        : "Show Director Mode switcher"
                )
                .accessibilityAddTraits(store.virtualSwitcher.isDirectorModeActive ? .isSelected : [])

                Button {
                    overlayState.showSubtleLabels.toggle()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: overlayState.showSubtleLabels ? "tag.fill" : "tag")
                        .contentTransition(.symbolEffect(.replace))
                        .font(.subheadline)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(overlayState.showSubtleLabels ? ConsolePalette.steelHighlight : .white)
                .accessibilityLabel(overlayState.showSubtleLabels ? "Hide camera labels" : "Show camera labels")
                .accessibilityAddTraits(overlayState.showSubtleLabels ? .isSelected : [])

                Button {
                    onOpenActivityLog()
                } label: {
                    ActivityLogBadgeIcon(unreadCount: store.notifications.unreadAlertCount)
                        .font(.subheadline)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(store.notifications.unreadAlertCount > 0 ? ConsolePalette.amberText : .white)
                .accessibilityLabel(
                    store.notifications.unreadAlertCount > 0
                        ? "Activity Log, \(store.notifications.unreadAlertCount) unread warning\(store.notifications.unreadAlertCount == 1 ? "" : "s")"
                        : "Activity Log"
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    @ViewBuilder
    private var hudStatusBanners: some View {
        if let criticalBattery = woodstockCriticalBatteryMessage {
            woodstockCriticalCameraBanner(criticalBattery, systemImage: "battery.25")
                .padding(.horizontal, 16)
        }

        if let criticalStorage = woodstockCriticalStorageBanner {
            woodstockCriticalCameraBanner(
                criticalStorage.message,
                systemImage: criticalStorage.hasFull ? "internaldrive.fill" : "internaldrive"
            )
            .padding(.horizontal, 16)
        }

        if let alertSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(alertSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    if let firstExclusion = store.lastGroupExclusions.first {
                        Text("\(firstExclusion.nickname): \(firstExclusion.reason)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Text("Controls")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                Button {
                    store.dismissGroupSummary()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityLabel("Dismiss group recording warning")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.75),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        }

        ForEach(store.notifications.visiblePinnedAlerts) { alert in
            ActivityPinnedAlertBanner(
                alert: alert,
                onOpenLog: onOpenActivityLog,
                onDismiss: {
                    store.notifications.dismissPinnedAlert(id: alert.id)
                }
            )
            .padding(.horizontal, 16)
        }

        if store.notifications.hiddenPinnedAlertCount > 0 {
            ActivityHiddenAlertsChip(
                hiddenCount: store.notifications.hiddenPinnedAlertCount,
                onOpenLog: onOpenActivityLog
            )
            .padding(.horizontal, 16)
        }

        if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
            HStack(spacing: 8) {
                Image(systemName: store.lastPresetOutcomeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(store.lastPresetOutcomeSucceeded ? .green : .orange)
                Text(presetSummary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Spacer()
                Button {
                    store.dismissPresetSummary()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityLabel("Dismiss preset warning")
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.78), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.65),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        }

        if let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID) {
            HStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(.orange)
                Text(subnetWarning)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        }

        let fpsAudit = store.frameRateAudit
        if fpsAudit.isWarning {
            let tint: Color = .orange
            let suggestedFPS = fpsAudit.suggestedAlignmentFPS ?? .fps30
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    hudFPSMismatchInfo(fpsAudit, tint: tint)
                    Spacer(minLength: 4)
                    hudFPSMismatchButtons(suggestedFPS: suggestedFPS, tint: tint)
                }
                VStack(alignment: .leading, spacing: 6) {
                    hudFPSMismatchInfo(fpsAudit, tint: tint)
                    HStack(spacing: 8) {
                        hudFPSMismatchButtons(suggestedFPS: suggestedFPS, tint: tint)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        tint.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        } else if fpsAudit.isOverrideActive {
            HStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .foregroundStyle(.white.opacity(0.7))
                Text("Mixed FPS (Override)")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.72), in: Capsule())
        }
    }

    private func hudFPSMismatchInfo(_ fpsAudit: FrameRateAudit, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("FPS mismatch")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .consoleSingleLinePill()
                Text(fpsAudit.breakdownSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .consoleTailTruncatingLabel()
            }
        }
    }

    @ViewBuilder
    private func hudFPSMismatchButtons(suggestedFPS: PresetFrameRate, tint: Color) -> some View {
        Button {
            Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
            scheduleHUDAutoHide()
        } label: {
            Text("Align \(suggestedFPS.label)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint.opacity(0.85))
        .disabled(store.isGroupCommandInFlight)

        Button {
            _ = store.setGlobalMixedFrameRateOverride(true)
            scheduleHUDAutoHide()
        } label: {
            Text("Override")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.bordered)
        .tint(.white)
    }

    @ViewBuilder
    private func hudMultiLensStrip(shownDJISessions: [DJIStationSession]) -> some View {
        let zoomCapableSessions = shownDJISessions.filter { $0.featureProfile.lensAndZoom.hasSelectableStops }
        if !zoomCapableSessions.isEmpty {
            VStack(spacing: 6) {
                if let failedSession = zoomCapableSessions.first(where: { $0.lastError != nil }),
                   let error = failedSession.lastError
                {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55), lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast))
                    )
                    .padding(.horizontal, 16)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(zoomCapableSessions, id: \.cameraID) { session in
                            OpticalLensPillBar(
                                cameraName: session.presentation.rosterStatus.nickname,
                                lensAndZoom: session.featureProfile.lensAndZoom,
                                currentZoomFactor: session.currentZoomFactor,
                                hasReportedZoomFactor: session.hasReportedZoomFactor,
                                pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                                isZoomBusy: session.isZoomCommandInFlight,
                                isInteractive: session.presentation.rosterStatus.isConnected
                                    && !session.isInPlaybackMode
                                    && !session.isPlaybackExitUncertain,
                                showCameraLabel: true,
                                showRestrictionCaption: false,
                                onSelect: { stop in
                                    Task { _ = await session.selectZoomStop(stop) }
                                    scheduleHUDAutoHide()
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    @ViewBuilder
    private var hudTypedCuePad: some View {
        if recordingCount > 0 || (store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil) {
            TypedCuePadView(
                style: .woodstockHUD,
                markerCount: store.activeTake?.markers.count ?? 0,
                sloMoCameraSummary: store.sloMoCandidateCameraSummary,
                notificationLifespan: store.kit.preferences.notificationLifespan,
                onTapCue: { cueType in
                    let result = store.addCueMarkerWithOutcome(type: cueType)
                    scheduleHUDAutoHide()
                    return result
                }
            )
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func hudShotRecallStrip(shownSessions: [ManagedCameraSession]) -> some View {
        WoodstockShotRecallHUDStrip(
            store: store,
            shownSessions: shownSessions,
            soloCameraID: overlayState.interaction.soloCameraID,
            selectedCameraID: $focusedShotRecallCameraID,
            onInteraction: {
                scheduleHUDAutoHide()
            }
        )
    }

    @ViewBuilder
    private func hudBottomControlBar(shownDJISessions: [DJIStationSession]) -> some View {
        let eligibility = store.groupEligibility
        let zoomSessions = shownDJISessions.filter {
            WoodstockZoomGestureMath.isZoomSupported(supportedStops: $0.supportedZoomStops)
        }
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if store.disconnectedCount > 0 || store.isConnectingAll {
                    Button {
                        Task { await store.connectAllOffline() }
                        scheduleHUDAutoHide()
                    } label: {
                        Label(
                            store.isConnectingAll ? "Connecting…" : "Connect All (\(store.disconnectedCount))",
                            systemImage: "bolt.horizontal.fill"
                        )
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePalette.steelInteractive)
                    .disabled(store.isConnectingAll || store.commissioningStatus != nil)
                }

                Button {
                    Task { await store.startAllEligible() }
                    scheduleHUDAutoHide()
                } label: {
                    Label("Start All (\(eligibility.startCount))", systemImage: "record.circle.fill")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.crimsonTally)
                .disabled(eligibility.startCount == 0 || store.isGroupCommandInFlight)

                Button {
                    overlayState.cancelHUDAutoHide()
                    store.prepareStopAll(presenter: .woodstock)
                } label: {
                    Label("Stop All (\(eligibility.stopCount))", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(eligibility.stopCount == 0 || store.isGroupCommandInFlight)

                Menu {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            Task { _ = await store.applyPresetToAllIdle(preset) }
                            scheduleHUDAutoHide()
                        } label: {
                            Text("\(preset.name) (\(preset.summary))")
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(store.isGroupCommandInFlight)

                if zoomSessions.count == 1, let singleZoom = zoomSessions.first {
                    Button {
                        if zoomController.openQuickZoomPill(
                            for: singleZoom,
                            reduceMotion: reduceMotion,
                            isVoiceOverRunning: isVoiceOverRunning
                        ) {
                            overlayState.hideHUDIfNotVoiceOver(
                                reduceMotion: reduceMotion,
                                isVoiceOverRunning: isVoiceOverRunning
                            )
                        }
                    } label: {
                        Label("Zoom", systemImage: "plus.magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                } else if zoomSessions.count > 1 {
                    Menu {
                        ForEach(zoomSessions, id: \.cameraID) { session in
                            Button {
                                if zoomController.openQuickZoomPill(
                                    for: session,
                                    reduceMotion: reduceMotion,
                                    isVoiceOverRunning: isVoiceOverRunning
                                ) {
                                    overlayState.hideHUDIfNotVoiceOver(
                                        reduceMotion: reduceMotion,
                                        isVoiceOverRunning: isVoiceOverRunning
                                    )
                                }
                            } label: {
                                Text("\(session.presentation.rosterStatus.nickname) (\(WoodstockZoomGestureMath.formatZoom(session.currentZoomFactor)))")
                            }
                        }
                    } label: {
                        Label("Zoom", systemImage: "plus.magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}

/// Isolated 1 Hz corner REC runtime overlay observing ONLY `presentation.recordingElapsedSeconds`
/// (never invalidating `WoodstockStatusOverlay` or `WoodstockStage`).
private struct WoodstockCornerRecTimerOverlay: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let demoMode: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let elapsedSamples = sessions.compactMap { session -> Int? in
                guard session.presentation.rosterStatus.recordingPhase.isConfirmedRecording else {
                    return nil
                }
                return session.presentation.recordingElapsedSeconds
            }
            let hasConfirmedRecording = sessions.contains {
                $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording
            }
            let elapsed = WoodstockRecTimerFormatting.resolvedElapsedSeconds(
                recordingElapsedSamples: elapsedSamples,
                activeTakeStartUTC: store.currentTakeStartUTCForActiveRecording,
                now: context.date,
                hasConfirmedRecording: hasConfirmedRecording
            )
            let anchorTop = demoMode || store.virtualSwitcher.isDirectorModeActive
            VStack {
                if !anchorTop { Spacer() }
                HStack {
                    Spacer()
                    HStack(spacing: 5) {
                        if differentiateWithoutColor {
                            Image(systemName: "record.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(ConsolePalette.crimsonBadge)
                        } else {
                            Circle()
                                .fill(ConsolePalette.crimsonBadge.opacity(0.75))
                                .frame(width: 6, height: 6)
                        }
                        Text(elapsed.map { differentiateWithoutColor ? "REC \(WoodstockRecTimerFormatting.formatElapsed($0))" : WoodstockRecTimerFormatting.formatElapsed($0) } ?? "REC")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .consoleSingleLinePill()
                            .contentTransition(.numericText())
                            .foregroundStyle(.white.opacity(reduceTransparency || colorSchemeContrast == .increased ? 0.92 : 0.62))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: reduceTransparency || colorSchemeContrast == .increased ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                    .padding(.trailing, 12)
                    .padding(anchorTop ? .top : .bottom, 12)
                }
                if anchorTop { Spacer() }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Accessibility Actions Modifier

/// Isolates VoiceOver pane label & storage value observation so storage alerts and (when
/// VoiceOver is active) 1 Hz recording duration never invalidate `WoodstockStage` or live video panes.
private struct WoodstockPaneAccessibilityLabelModifier: ViewModifier {
    let presentation: CameraPresentationState
    let activeLensLabel: String?
    let isSolo: Bool
    let paneIndex: Int
    let totalPanes: Int
    let directorRole: WoodstockDirectorPaneRole
    let isSafetyLocked: Bool
    let previewStatusWarning: String?

    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    func body(content: Content) -> some View {
        let status = presentation.rosterStatus
        let recordingState: RecordingState = switch status.recordingPhase {
        case .unknown: .unknown
        case .stopped: .stopped
        case .recording:
            .recording(elapsedSeconds: isVoiceOverRunning ? presentation.recordingElapsedSeconds : nil)
        }
        let label = WoodstockAccessibilityHelper.paneAccessibilityLabel(
            nickname: status.nickname,
            role: status.role,
            activeLensLabel: activeLensLabel,
            isConnected: status.isConnected,
            recordingState: recordingState,
            isSolo: isSolo,
            paneIndex: paneIndex,
            totalPanes: totalPanes,
            directorRole: directorRole,
            isSafetyLocked: isSafetyLocked
        )
        let storage = presentation.storage
        let value = WoodstockAccessibilityHelper.paneAccessibilityValue(
            storageAlertLevel: status.isConnected ? storage.alertLevel : .normal,
            formattedStorageCompact: status.isConnected ? storage.formattedCompact : nil,
            previewStatusWarning: previewStatusWarning
        )
        content
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}

/// Attaches conditional VoiceOver rotor actions for zoom and pane reordering to a Woodstock pane.
private struct WoodstockPaneAccessibilityActionsModifier: ViewModifier {
    let canToggleSolo: Bool
    let soloActionName: String
    let canZoom: Bool
    let canPinchZoom: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let canPromoteHero: Bool
    let onToggleSolo: () -> Void
    let onAdjustZoom: () -> Void
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onMoveEarlier: () -> Void
    let onMoveLater: () -> Void
    let onPromoteHero: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(OptionalNamedAction(isEnabled: canToggleSolo, name: soloActionName, action: onToggleSolo))
            .modifier(OptionalNamedAction(isEnabled: canZoom, name: "Adjust Zoom", action: onAdjustZoom))
            .modifier(OptionalNamedAction(isEnabled: canPinchZoom, name: "Zoom In", action: onZoomIn))
            .modifier(OptionalNamedAction(isEnabled: canPinchZoom, name: "Zoom Out", action: onZoomOut))
            .modifier(OptionalNamedAction(isEnabled: canMoveEarlier, name: "Move Pane Earlier", action: onMoveEarlier))
            .modifier(OptionalNamedAction(isEnabled: canMoveLater, name: "Move Pane Later", action: onMoveLater))
            .modifier(OptionalNamedAction(isEnabled: canPromoteHero, name: "Promote to Hero Pane", action: onPromoteHero))
    }
}

private struct OptionalNamedAction: ViewModifier {
    let isEnabled: Bool
    let name: String
    let action: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: Text(name), action)
        } else {
            content
        }
    }
}

// MARK: - Isolated Pane Overlays & Video Panes

/// Isolated top-leading tally + label pill for one Woodstock pane.
private struct WoodstockPaneTallyOverlay: View {
    let presentation: CameraPresentationState
    let lensSuffix: String
    let overlayState: WoodstockOverlayState

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        let status = presentation.rosterStatus
        let showLabel = overlayState.showSubtleLabels
        let trimmedRole = status.role.trimmingCharacters(in: .whitespacesAndNewlines)
        let isUnknownState = status.isConnected && status.recordingPhase.isUnknown
        let isRecording = status.recordingPhase.isConfirmedRecording
        let isOffline = !status.isConnected
        let showPillChrome = showLabel || isUnknownState || isRecording || isOffline

        HStack(spacing: 5) {
            if isRecording {
                if differentiateWithoutColor {
                    Image(systemName: "record.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Text("REC")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.red)
                        .consoleSingleLinePill()
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                }
            } else if isUnknownState {
                Image(systemName: "questionmark.circle.fill")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.orange)
                if differentiateWithoutColor {
                    Text("UNKNOWN")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                        .consoleSingleLinePill()
                }
            } else if isOffline {
                if differentiateWithoutColor {
                    Image(systemName: "wifi.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("OFFLINE")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.65))
                        .frame(width: 6, height: 6)
                }
            }
            if showLabel || isUnknownState {
                if !trimmedRole.isEmpty {
                    Text(trimmedRole)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .consoleTailTruncatingLabel()
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                    Text("\(status.nickname)\(lensSuffix)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .consoleTailTruncatingLabel()
                } else {
                    Text("\(status.nickname)\(lensSuffix)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .consoleTailTruncatingLabel()
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, (showLabel || isUnknownState || differentiateWithoutColor) ? 8 : 6)
        .padding(.vertical, (showLabel || isUnknownState || differentiateWithoutColor) ? 4 : 5)
        .background(
            showPillChrome
                ? ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: (showLabel || isUnknownState) ? 0.72 : 0.50)
                : Color.clear,
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: (showPillChrome && (reduceTransparency || colorSchemeContrast == .increased)) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
            )
        )
        .padding(8)
    }
}

/// Isolated top-trailing battery and storage alert pill for one Woodstock pane.
/// Observes ONLY `presentation.battery`, `presentation.storage`, `presentation.rosterStatus.isConnected`,
/// and `overlayState.showSubtleLabels` (never `recordingElapsedSeconds` or preview frames).
private struct WoodstockPaneAlertOverlay: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences
    let overlayState: WoodstockOverlayState

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let status = presentation.rosterStatus
        let showLabel = overlayState.showSubtleLabels
        let battery = presentation.battery
        let storage = presentation.storage
        let batteryAlert = status.isConnected
            ? battery.alertLevel(preferences: preferences)
            : .normal
        let storageAlert = status.isConnected
            ? storage.alertLevel
            : .normal
        let shouldShowStorage = status.isConnected
            && (storageAlert >= .critical || (showLabel && storage.formattedCompact != nil) || storageAlert == .warning)

        if batteryAlert != .normal || (shouldShowStorage && storage.formattedCompact != nil) {
            HStack(spacing: 5) {
                if batteryAlert != .normal, let pct = battery.percent {
                    let battTint: Color = batteryAlert == .critical
                        ? ConsolePalette.crimsonBadge
                        : ConsolePalette.amberText
                    HStack(spacing: 3) {
                        Image(systemName: "battery.25")
                        Text("\(max(0, pct))%")
                            .consoleSingleLinePill()
                    }
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(battTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: batteryAlert == .critical ? 0.78 : 0.62),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: (reduceTransparency || colorSchemeContrast == .increased) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                    .accessibilityLabel("\(status.nickname) \(batteryAlert == .critical ? "critical" : "low") battery \(max(0, pct)) percent")
                }
                if shouldShowStorage, let summary = storage.formattedCompact {
                    let tint: Color = switch storageAlert {
                    case .full, .critical: ConsolePalette.crimsonBadge
                    case .warning: ConsolePalette.amberText
                    case .normal: .white.opacity(0.85)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: storageAlert == .full ? "internaldrive.fill" : "internaldrive")
                        Text(storageAlert == .full ? "FULL" : summary)
                            .consoleSingleLinePill()
                    }
                    .font(.caption2.monospacedDigit().weight(storageAlert >= .warning ? .bold : .medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: storageAlert >= .critical ? 0.78 : 0.55),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: (reduceTransparency || colorSchemeContrast == .increased) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                }
            }
            .padding(8)
        }
    }
}

/// One pure-video pane in the Woodstock mosaic for an iPhone Camera Node receiving low-bitrate
/// JPEG preview frames over LAN. Delegates the rendered picture strictly to `PhonePreviewSurface`.
private struct WoodstockPhoneVideoPane: View {
    let session: PhoneCameraSession
    let preferences: ControllerPreferences
    let paneIndex: Int
    let overlayState: WoodstockOverlayState
    let demoMode: Bool

    var body: some View {
        ZStack {
            Color(white: 0.05)

            if demoMode {
                DemoStageAnglePreview(
                    paneIndex: paneIndex,
                    cameraName: session.presentation.rosterStatus.nickname,
                    role: session.presentation.rosterStatus.role
                )
            } else if session.previewState == .streaming {
                PhonePreviewSurface(
                    previewPicture: session.previewPicture,
                    contentMode: .fill,
                    waitingMessage: session.presentation.rosterStatus.nickname
                )
            } else {
                placeholderOverlay
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            WoodstockPaneTallyOverlay(
                presentation: session.presentation,
                lensSuffix: session.activeLens.map { " · \($0.shortLabel)" } ?? "",
                overlayState: overlayState
            )
        }
        .overlay(alignment: .topTrailing) {
            WoodstockPaneAlertOverlay(
                presentation: session.presentation,
                preferences: preferences,
                overlayState: overlayState
            )
        }
    }

    @ViewBuilder
    private var placeholderOverlay: some View {
        let status = session.presentation.rosterStatus
        VStack(spacing: 6) {
            switch session.previewState {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text("Preview paused (thermal)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .waitingForKeyframe, .stalled:
                ProgressView()
                    .tint(.secondary)
                Text(status.nickname)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .idle, .streaming:
                Image(systemName: status.isConnected ? "iphone" : "wifi.slash")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(status.isConnected ? status.nickname : "\(status.nickname) · Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One pure-video pane in the Woodstock mosaic. No buttons or control chrome — only the live
/// hardware-decoded video layer, a subtle persistent view + camera label, a red tally dot when
/// actively recording, and critical/full storage alerts.
private struct WoodstockVideoPane: View {
    let session: DJIStationSession
    let preferences: ControllerPreferences
    let paneIndex: Int
    let overlayState: WoodstockOverlayState
    let demoMode: Bool

    var body: some View {
        ZStack {
            Color(white: 0.05)

            if demoMode {
                DemoStageAnglePreview(
                    paneIndex: paneIndex,
                    cameraName: session.presentation.rosterStatus.nickname,
                    role: session.presentation.rosterStatus.role
                )
            } else {
                LiveSampleBufferVideoView(
                    displayLayer: session.liveVideo.displayLayer,
                    videoGravity: .resizeAspectFill
                )

                if session.liveVideo.state != .streaming {
                    placeholderOverlay
                }
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            WoodstockPaneTallyOverlay(
                presentation: session.presentation,
                lensSuffix: "",
                overlayState: overlayState
            )
        }
        .overlay(alignment: .topTrailing) {
            WoodstockPaneAlertOverlay(
                presentation: session.presentation,
                preferences: preferences,
                overlayState: overlayState
            )
        }
    }

    @ViewBuilder
    private var placeholderOverlay: some View {
        let status = session.presentation.rosterStatus
        VStack(spacing: 6) {
            switch session.liveVideo.state {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text("Preview paused (thermal)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .stalled:
                Image(systemName: "video.slash")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text(status.isConnected ? "Preview stalled (camera still connected)" : "\(status.nickname) · Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                if session.canRefreshLivePreview {
                    Button {
                        _ = session.refreshLivePreviewIfSafe()
                    } label: {
                        Label("Refresh Preview", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .padding(.top, 2)
                    .accessibilityLabel("Refresh live preview for \(status.nickname)")
                }
            case .waitingForKeyframe:
                ProgressView()
                    .tint(.secondary)
                Text(status.nickname)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .idle:
                Image(systemName: status.isConnected ? "video" : "wifi.slash")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(status.isConnected ? status.nickname : "\(status.nickname) · Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .streaming:
                EmptyView()
            }
        }
    }
}

/// Subtle, cinema-framed stage-angle artwork used only in `#if DEBUG --screenshot-demo woodstock`
/// on the iPad Simulator where no physical DJI HEVC stream exists. When `scripts/screenshots.sh`
/// stages AI-generated fictional small-club demo stills into `tmp/demo-stills/`, renders those
/// images aspect-filled inside each pane (never bundled in Release builds, never shown on live
/// hardware).
private struct DemoStageAnglePreview: View {
    let paneIndex: Int
    let cameraName: String
    let role: String

    private static let stillNames = [
        "cam1-wide.jpg",
        "cam2-medium.jpg",
        "cam3-stage-right.jpg",
        "cam4-stage-left.jpg",
    ]

    private var palette: [Color] {
        switch paneIndex % 4 {
        case 0: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.05, green: 0.07, blue: 0.12)]
        case 1: [Color(red: 0.24, green: 0.14, blue: 0.10), Color(red: 0.08, green: 0.05, blue: 0.05)]
        case 2: [Color(red: 0.10, green: 0.21, blue: 0.18), Color(red: 0.04, green: 0.08, blue: 0.08)]
        default: [Color(red: 0.20, green: 0.13, blue: 0.24), Color(red: 0.07, green: 0.05, blue: 0.10)]
        }
    }

    private var stagedStillImage: UIImage? {
        #if DEBUG
        let fileName = Self.stillNames[paneIndex % Self.stillNames.count]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-stills", isDirectory: true)
            .appendingPathComponent(fileName)
        return UIImage(contentsOfFile: url.path)
        #else
        return nil
        #endif
    }

    var body: some View {
        if let image = stagedStillImage {
            GeometryReader { geo in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        } else {
            ZStack {
                LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(
                    colors: [Color.white.opacity(0.14), Color.clear],
                    center: paneIndex.isMultiple(of: 2) ? .center : .top,
                    startRadius: 10,
                    endRadius: 260
                )
                VStack(spacing: 4) {
                    Image(systemName: "video.fill")
                        .font(.title.weight(.ultraLight))
                        .foregroundStyle(.white.opacity(0.28))
                    Text(role.isEmpty ? cameraName : role)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(cameraName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.30))
                }
            }
        }
    }
}

/// Edge-to-edge asymmetric Woodstock split-screen layout filling 100% of the viewport with zero
/// scrolling:
/// - 1 camera: 100%
/// - 2 cameras: 60% / 40%
/// - 3 cameras: 60% hero + 2 stacked right panes (55% / 45%)
/// - 4 cameras (Woodstock cinema split): Row 1 = 62% / 38%, Row 2 = 38% / 62%
/// - 5+ cameras: alternating 62%/38% and 38%/62% rows filling viewport height evenly.
struct WoodstockCinemaLayout: Layout {
    var gutter: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }

        let w = bounds.width
        let h = bounds.height
        let g = gutter

        func place(_ subview: LayoutSubview, rect: CGRect) {
            let safeW = max(0, rect.width)
            let safeH = max(0, rect.height)
            subview.place(
                at: CGPoint(x: rect.minX, y: rect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: safeW, height: safeH)
            )
        }

        switch count {
        case 1:
            place(subviews[0], rect: bounds)

        case 2:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: h))
            } else {
                let topH = (h - g) * 0.58
                let botH = h - g - topH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: w, height: botH))
            }

        case 3:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                let topRightH = (h - g) * 0.55
                let botRightH = h - g - topRightH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: topRightH))
                place(subviews[2], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY + topRightH + g, width: rightW, height: botRightH))
            } else {
                let topH = (h - g) * 0.54
                let botH = h - g - topH
                let botLeftW = (w - g) * 0.42
                let botRightW = w - g - botLeftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: botLeftW, height: botH))
                place(subviews[2], rect: CGRect(x: bounds.minX + botLeftW + g, y: bounds.minY + topH + g, width: botRightW, height: botH))
            }

        default:
            // 4+ cameras: exact Woodstock alternating 62%/38% and 38%/62% rows filling 100% height.
            let rows = (count + 1) / 2
            let totalGutterH = g * CGFloat(max(0, rows - 1))
            let rowH = (h - totalGutterH) / CGFloat(rows)
            var index = 0
            for row in 0..<rows {
                let y = bounds.minY + CGFloat(row) * (rowH + g)
                let remaining = count - index
                if remaining == 1 {
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: w, height: rowH))
                    index += 1
                } else {
                    let leftRatio: CGFloat = row.isMultiple(of: 2) ? 0.62 : 0.38
                    let leftW = (w - g) * leftRatio
                    let rightW = w - g - leftW
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: leftW, height: rowH))
                    place(subviews[index + 1], rect: CGRect(x: bounds.minX + leftW + g, y: y, width: rightW, height: rowH))
                    index += 2
                }
            }
        }
    }
}
