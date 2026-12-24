import Observation
import StageCamKit
import SwiftUI
import UIKit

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
        .stopAllDialog(store: store, presenter: .woodstock) {
            overlayState.scheduleHUDAutoHide(
                store: store,
                reduceMotion: reduceMotion,
                isVoiceOverRunning: isVoiceOverRunning
            )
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
