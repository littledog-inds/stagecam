import StageCamKit
import SwiftUI

enum ControllerSheetRoute: Identifiable {
    case showNetwork
    case bringToCurrentWiFi
    case preferences
    case addCamera
    case mediaOffload
    case directSoftAP
    case liveDirector
    case preShowChecklist
    case venueSoundCheck
    case stagePlot
    case editCamera(KitCamera)
    case cameraInspector(DJIStationSession)
    case wireLog(WireLogTarget)

    var id: String {
        switch self {
        case .showNetwork: "showNetwork"
        case .bringToCurrentWiFi: "bringToCurrentWiFi"
        case .preferences: "preferences"
        case .addCamera: "addCamera"
        case .mediaOffload: "mediaOffload"
        case .directSoftAP: "directSoftAP"
        case .liveDirector: "liveDirector"
        case .preShowChecklist: "preShowChecklist"
        case .venueSoundCheck: "venueSoundCheck"
        case .stagePlot: "stagePlot"
        case .editCamera(let camera): "editCamera-\(camera.id.uuidString)"
        case .cameraInspector(let session): "cameraInspector-\(session.cameraID.uuidString)"
        case .wireLog(let target): "wireLog-\(target.id.uuidString)"
        }
    }
}

/// Dark, low-brightness Woodstock-style split-screen mosaic controller for iPad mini 5.
/// Shows all camera angles simultaneously in framed boxes without scrolling.
struct ControllerView: View {
    let store: StageControllerStore
    var commandRouter: StageCamCommandRouter = StageCamCommandRouter()
    var roleOverride: DeviceRoleOverride = .auto
    var onRoleOverrideChanged: (DeviceRoleOverride) -> Void = { _ in }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum PendingPostSheetAction {
        case presentSheet(ControllerSheetRoute)
        case openWoodstock
    }

    private enum PendingPostWoodstockDestination {
        case activityLog
        case preferences
    }

    @State var activeSheet: ControllerSheetRoute?
    @State private var pendingPostSheetAction: PendingPostSheetAction?
    @State private var pendingPostWoodstockDestination: PendingPostWoodstockDestination?
    @State var showingWoodstockMosaic: Bool
    @State var showingActivityLogPage = false
    @State var confirmResetShowKit = false
    @State private var confirmResetMixedFPSOverride = false
    @State var expandedPreviewTarget: ExpandedCameraPreviewTarget?
    @State var mosaicViewportSize: CGSize = .zero
    private let demoMode: Bool

    init(
        store: StageControllerStore,
        commandRouter: StageCamCommandRouter = StageCamCommandRouter(),
        roleOverride: DeviceRoleOverride = .auto,
        onRoleOverrideChanged: @escaping (DeviceRoleOverride) -> Void = { _ in },
        initiallyPresentPreferences: Bool = false,
        initiallyPresentWoodstock: Bool = false,
        demoMode: Bool = false
    ) {
        self.store = store
        self.commandRouter = commandRouter
        self.roleOverride = roleOverride
        self.onRoleOverrideChanged = onRoleOverrideChanged
        self._activeSheet = State(initialValue: initiallyPresentPreferences ? .preferences : nil)
        self._showingWoodstockMosaic = State(initialValue: initiallyPresentWoodstock)
        self.demoMode = demoMode
    }

    var isCompactWidth: Bool {
        horizontalSizeClass != .regular
    }

    var rosterSessions: [ManagedCameraSession] {
        store.roster.controlsSessions
    }

    var isDimmed: Bool {
        store.isAuditoriumDimActive
    }

    private func openCameraFromAlert(_ cameraID: UUID) {
        guard !store.isRestoringCamera(cameraID) else { return }
        guard let managed = rosterSessions.first(where: { $0.cameraID == cameraID }) else { return }
        switch managed {
        case .dji(let dji):
            activeSheet = .cameraInspector(dji)
        case .phone(let phone):
            if phone.presentation.rosterStatus.isConnected && store.isInlinePreviewSupported(for: phone.cameraID) {
                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: phone.cameraID)
            } else {
                activeSheet = .editCamera(phone.camera)
            }
        }
    }

    var displayNetworkName: String {
        ControllerLayoutMetrics.displayNetworkName(rawSSID: store.kit.showNetworkSSID)
    }

    private var hasBlockingModalSheet: Bool {
        activeSheet != nil || expandedPreviewTarget != nil
    }

    private func syncCommandRouterState() {
        commandRouter.activeWorkspace = showingWoodstockMosaic ? .woodstock : .controls
        commandRouter.isModalSheetPresented = hasBlockingModalSheet
        commandRouter.isActivityLogPresented = showingActivityLogPage
    }

    private func handleCommandNavigation(_ request: StageCamNavigationRequest) {
        commandRouter.consumeNavigationRequest(id: request.id)
        switch request.command {
        case .switchToControls:
            pendingPostWoodstockDestination = nil
            showingWoodstockMosaic = false
            showingActivityLogPage = false
        case .switchToWoodstock:
            guard !rosterSessions.isEmpty else { return }
            showingActivityLogPage = false
            showingWoodstockMosaic = true
        case .openActivityLog:
            if showingWoodstockMosaic {
                pendingPostWoodstockDestination = .activityLog
                showingWoodstockMosaic = false
            } else {
                showingActivityLogPage = true
            }
        case .openPreferences:
            if showingWoodstockMosaic {
                pendingPostWoodstockDestination = .preferences
                showingWoodstockMosaic = false
            } else {
                activeSheet = .preferences
            }
        }
    }

    private func handleSheetDismissed() {
        guard let next = pendingPostSheetAction else { return }
        pendingPostSheetAction = nil
        switch next {
        case .presentSheet(let route):
            activeSheet = route
        case .openWoodstock:
            showingWoodstockMosaic = true
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 8) {
                    ControllerTopBarView(
                        store: store,
                        displayNetworkName: displayNetworkName,
                        isCompactWidth: isCompactWidth,
                        isDimmed: isDimmed,
                        onOpenCameraFromAlert: { openCameraFromAlert($0) },
                        onRequestResetMixedFPSOverride: { confirmResetMixedFPSOverride = true }
                    )
                    if isCompactWidth {
                        compactUtilityBar
                    }
                    if let showKitError = store.showKitLoadError {
                        showKitLockedBanner(showKitError)
                    }
                    if store.hasPendingTakeSaveRetries {
                        pendingTakeSaveBanner
                    }
                    directSoftAPBanner
                    CameraAlertObserver(
                        store: store,
                        mode: .criticalBanners,
                        isCompactWidth: isCompactWidth,
                        isDimmed: isDimmed,
                        onOpenCamera: { openCameraFromAlert($0) }
                    )
                    ControllerPriorityNonCriticalBanner(store: store)
                    ForEach(store.notifications.visiblePinnedAlerts) { alert in
                        ActivityPinnedAlertBanner(
                            alert: alert,
                            onOpenLog: { showingActivityLogPage = true },
                            onDismiss: { store.notifications.dismissPinnedAlert(id: alert.id) }
                        )
                    }
                    if store.notifications.hiddenPinnedAlertCount > 0 {
                        ActivityHiddenAlertsChip(
                            hiddenCount: store.notifications.hiddenPinnedAlertCount,
                            onOpenLog: { showingActivityLogPage = true }
                        )
                    }
                    if let infoToast = store.notifications.activeInfoToast {
                        ActivityToastPillView(
                            notification: infoToast,
                            isDimmed: isDimmed,
                            onOpenLog: {
                                store.notifications.dismissInfoToast()
                                showingActivityLogPage = true
                            },
                            onDismiss: {
                                store.notifications.dismissInfoToast()
                            }
                        )
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }

                    if rosterSessions.isEmpty {
                        emptyState
                        Spacer(minLength: 0)
                    } else {
                        ScrollView {
                            if useAsymmetricMosaic {
                                asymmetricWoodstockMosaic
                            } else {
                                standardControlsGrid
                            }
                        }
                        .onGeometryChange(for: CGSize.self) { proxy in
                            proxy.size
                        } action: { newSize in
                            mosaicViewportSize = newSize
                        }
                        .safeAreaInset(edge: .bottom, spacing: 8) {
                            ControllerGlobalTransportBar(store: store, isDimmed: isDimmed)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    CameraAlertHapticObserver(store: store)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: store.notifications.activeInfoToast?.id)
            .navigationTitle("StageCam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                controllerToolbar
            }
            .fullScreenCover(isPresented: $showingWoodstockMosaic, onDismiss: {
                guard let destination = pendingPostWoodstockDestination else { return }
                pendingPostWoodstockDestination = nil
                switch destination {
                case .activityLog:
                    showingActivityLogPage = true
                case .preferences:
                    activeSheet = .preferences
                }
            }) {
                WoodstockMosaicView(store: store, demoMode: demoMode)
                    .environment(\.consoleAuditoriumDimActive, isDimmed)
            }
            .onChange(of: showingWoodstockMosaic) { _, presented in
                if presented {
                    store.cancelStopAll(for: .controller)
                } else {
                    store.cancelStopAll(for: .woodstock)
                }
                syncCommandRouterState()
            }
            .fullScreenCover(item: $expandedPreviewTarget) { target in
                ExpandedCameraPreviewView(store: store, cameraID: target.id)
            }
            .sheet(item: $activeSheet, onDismiss: handleSheetDismissed) { route in
                sheetContent(for: route)
            }
            .navigationDestination(isPresented: $showingActivityLogPage) {
                ActivityLogView(store: store)
            }
            .stopAllDialog(
                store: store,
                presenter: .controller,
                isSuppressed: showingWoodstockMosaic
            )
            .confirmationDialog(
                "Reset Show Kit?",
                isPresented: $confirmResetShowKit,
                titleVisibility: .visible
            ) {
                Button("Overwrite Show Kit", role: .destructive) {
                    _ = store.resetShowKit()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Replaces the unreadable show-kit.json with a blank show kit. A .corrupt backup copy is preserved on disk.")
            }
            .confirmationDialog(
                "Reset mixed frame-rate overrides?",
                isPresented: $confirmResetMixedFPSOverride,
                titleVisibility: .visible
            ) {
                Button("Reset Overrides", role: .destructive) {
                    _ = store.resetAllMixedFrameRateOverrides()
                }
                Button("Keep Override", role: .cancel) {}
            } message: {
                Text("Re-enables pre-roll FPS mismatch warnings across all cameras. Active recordings are never interrupted.")
            }
            .onAppear {
                store.refreshLocalStationIP()
                store.applyThermalLevel(.current)
                syncCommandRouterState()
            }
            .onChange(of: hasBlockingModalSheet) { _, _ in
                syncCommandRouterState()
            }
            .onChange(of: showingActivityLogPage) { _, _ in
                syncCommandRouterState()
            }
            .onChange(of: commandRouter.pendingNavigationRequest) { _, request in
                if let request {
                    handleCommandNavigation(request)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.refreshLocalStationIP()
                    store.applyThermalLevel(.current)
                }
            }
        }
        .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
        .environment(\.consoleAuditoriumDimActive, isDimmed)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func sheetContent(for route: ControllerSheetRoute) -> some View {
        switch route {
        case .showNetwork:
            ShowNetworkSheet(store: store)
                .onDisappear { store.refreshLocalStationIP() }
        case .bringToCurrentWiFi:
            BringToCurrentWiFiSheet(store: store)
                .onDisappear { store.refreshLocalStationIP() }
        case .preferences:
            PreferencesView(
                store: store,
                roleOverride: roleOverride,
                onRoleOverrideChanged: onRoleOverrideChanged,
                onOpenShowNetwork: {
                    pendingPostSheetAction = .presentSheet(.showNetwork)
                },
                onOpenBringToCurrentWiFi: {
                    pendingPostSheetAction = .presentSheet(.bringToCurrentWiFi)
                }
            )
        case .addCamera:
            AddCameraSheet(store: store)
                .onDisappear { store.refreshLocalStationIP() }
        case .mediaOffload:
            MediaOffloadView(store: store)
        case .directSoftAP:
            DirectSoftAPSheet(
                store: store,
                onOpenMediaOffload: {
                    pendingPostSheetAction = .presentSheet(.mediaOffload)
                    activeSheet = nil
                }
            )
        case .liveDirector:
            LiveDirectorSheet(
                store: store,
                onOpenWoodstockDirector: {
                    pendingPostSheetAction = .openWoodstock
                }
            )
        case .preShowChecklist:
            NavigationStack {
                PreShowChecklistView(store: store)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { activeSheet = nil }
                        }
                    }
            }
            .preferredColorScheme(.dark)
        case .venueSoundCheck:
            VenueSoundCheckView(store: store)
        case .stagePlot:
            StagePlotView(store: store)
        case .editCamera(let camera):
            EditCameraSheet(store: store, camera: camera)
        case .cameraInspector(let session):
            CameraInspectorView(store: store, session: session)
        case .wireLog(let target):
            WireLogSheet(store: store, target: target)
        }
    }

}
