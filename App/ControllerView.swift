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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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

    @State private var activeSheet: ControllerSheetRoute?
    @State private var pendingPostSheetAction: PendingPostSheetAction?
    @State private var pendingPostWoodstockDestination: PendingPostWoodstockDestination?
    @State private var showingWoodstockMosaic: Bool
    @State private var showingActivityLogPage = false
    @State private var confirmResetShowKit = false
    @State private var confirmResetMixedFPSOverride = false
    @State private var expandedPreviewTarget: ExpandedCameraPreviewTarget?
    @State private var mosaicViewportSize: CGSize = .zero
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

    private var isCompactWidth: Bool {
        horizontalSizeClass != .regular
    }

    private var rosterSessions: [ManagedCameraSession] {
        store.roster.controlsSessions
    }

    private var gridColumnCount: Int {
        ControllerLayoutMetrics.gridColumnCount(
            viewportWidth: mosaicViewportSize.width,
            isCompactWidth: isCompactWidth,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            layoutPreference: store.kit.preferences.controlsLayout,
            sessionCount: rosterSessions.count
        )
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: gridColumnCount)
    }

    private var useAsymmetricMosaic: Bool {
        ControllerLayoutMetrics.shouldUseAsymmetricMosaic(
            layoutPreference: store.kit.preferences.controlsLayout,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            isCompactWidth: isCompactWidth,
            sessionCount: rosterSessions.count
        )
    }

    private var isDimmed: Bool {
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

    private var displayNetworkName: String {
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
        case .editCamera(let camera):
            EditCameraSheet(store: store, camera: camera)
        case .cameraInspector(let session):
            CameraInspectorView(store: store, session: session)
        case .wireLog(let target):
            WireLogSheet(target: target)
        }
    }

    @ViewBuilder
    private func showKitLockedBanner(_ errorText: String) -> some View {
        ConsoleBanner(
            systemImage: "exclamationmark.triangle.fill",
            iconTint: .orange,
            title: "Saved Show Kit Locked",
            titleTint: .orange,
            message: errorText,
            messageFont: .caption2,
            messageLineLimit: 3,
            detail: "Saving is paused to protect show-kit.json. Retry loading or explicitly reset to a blank kit.",
            surfaceStyle: .tinted(.orange, fillOpacity: 0.16, borderOpacity: 0.55),
            verticalPadding: 10
        ) {
            EmptyView()
        } bottom: {
            HStack(spacing: 8) {
                Button {
                    _ = store.retryLoadShowKit()
                } label: {
                    Text("Retry Load")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                Button(role: .destructive) {
                    confirmResetShowKit = true
                } label: {
                    Text("Reset Show Kit")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var pendingTakeSaveBanner: some View {
        let isGPSBlock = !store.gpsCleanupBlockedTakeIDs.isEmpty
        let tint: Color = isGPSBlock ? .red : .orange
        let title = isGPSBlock
            ? "Take GPS Cleanup Required (Export Blocked)"
            : "Take Sidecar Save Failed"
        let detail = store.gpsCleanupError
            ?? store.takeSidecarSaveError
            ?? "One or more take sidecar files could not be written to disk."
        ConsoleBanner(
            systemImage: isGPSBlock ? "hand.raised.fill" : "exclamationmark.triangle.fill",
            iconTint: tint,
            title: title,
            titleTint: tint,
            message: detail,
            messageFont: .caption2,
            messageLineLimit: 3,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16, borderOpacity: 0.55),
            verticalPadding: 10
        ) {
            Button {
                _ = store.retryFailedTakeSaves()
            } label: {
                Text(isGPSBlock ? "Retry Cleanup" : "Retry Save")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
        }
    }

    @ToolbarContentBuilder
    private var controllerToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Button {
                    activeSheet = .showNetwork
                } label: {
                    Label("Show Wi-Fi (\(displayNetworkName))", systemImage: "wifi")
                }

                Button {
                    activeSheet = .bringToCurrentWiFi
                } label: {
                    Label("Bring All Cameras to Current Wi-Fi", systemImage: "wifi.circle.fill")
                }

                Button {
                    activeSheet = .directSoftAP
                } label: {
                    Label(
                        store.directSoftAP.isDirectModeActive
                            ? "Direct Camera Wi-Fi (Active)"
                            : "Direct Camera Wi-Fi (SoftAP)",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                }

                if store.directSoftAP.isDirectModeActive {
                    Divider()
                    Button(role: .destructive) {
                        Task { await store.directSoftAP.disconnectDirectSoftAP() }
                    } label: {
                        Label("Disconnect Direct Wi-Fi", systemImage: "wifi.slash")
                    }
                }
            } label: {
                Label(
                    store.directSoftAP.activeSession?.cameraName ?? displayNetworkName,
                    systemImage: store.directSoftAP.isDirectModeActive
                        ? "antenna.radiowaves.left.and.right"
                        : (store.localStationIP != nil ? "wifi" : "wifi.slash")
                )
                .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Wi-Fi and Direct Camera SoftAP options")
        }

        if isCompactWidth {
            ToolbarItem(placement: .principal) {
                woodstockModePillButton
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    activeSheet = .addCamera
                } label: {
                    Label("Add Camera", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add Camera")
            }
        } else {
            ToolbarSpacer(.fixed, placement: .topBarLeading)

            ToolbarItem(placement: .topBarLeading) {
                controlsWoodstockSegmentedSwitcher
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        activeSheet = .preShowChecklist
                    } label: {
                        Label("Pre-Show Checklist & LTC", systemImage: "checklist")
                    }

                    Button {
                        activeSheet = .venueSoundCheck
                    } label: {
                        Label("Sound Check & Audio Presets", systemImage: "waveform.and.mic")
                    }

                    Divider()

                    Menu {
                        ForEach(store.kit.presets) { preset in
                            Button {
                                Task { _ = await store.applyPresetToAllIdle(preset) }
                            } label: {
                                Text("\(preset.name) (\(preset.summary))")
                            }
                        }
                    } label: {
                        Label("Pre-Roll Presets", systemImage: "slider.horizontal.3")
                    }
                    .disabled(store.allOrderedSessions.isEmpty || store.isGroupCommandInFlight)

                    Button {
                        Task { _ = await store.applyAuditoriumStealthMode() }
                    } label: {
                        Label("Auditorium Stealth Mode", systemImage: "moon.fill")
                    }
                    .disabled(store.orderedSessions.isEmpty || store.isApplyingStealthMode || store.isGroupCommandInFlight)

                    Button {
                        activeSheet = .liveDirector
                    } label: {
                        Label("Timecode Jam & Director", systemImage: "clock.arrow.2.circlepath")
                    }
                    .disabled(store.orderedSessions.isEmpty)

                    Button {
                        activeSheet = .mediaOffload
                    } label: {
                        Label("Wireless Clips & Offload", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads)
                } label: {
                    Label("Show Tools", systemImage: "slider.horizontal.3")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Show tools: pre-show checklist, presets, stealth, director, and clips")

                Button {
                    showingActivityLogPage = true
                } label: {
                    ActivityLogBadgeIcon(unreadCount: store.notifications.unreadAlertCount)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(activityLogAccessibilityLabel)

                Button {
                    activeSheet = .preferences
                } label: {
                    Label("Preferences", systemImage: "gearshape")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Preferences")
            }

            ToolbarSpacer(.fixed, placement: .topBarTrailing)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    activeSheet = .addCamera
                } label: {
                    Label("Add Camera", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add Camera")
            }
        }
    }

    private func cameraTile(
        for managed: ManagedCameraSession,
        compactVertical: Bool
    ) -> some View {
        WoodstockManagedCameraTile(
            store: store,
            commandRouter: commandRouter,
            managed: managed,
            compactVertical: compactVertical,
            onInspectDJI: { activeSheet = .cameraInspector($0) },
            isDimmed: isDimmed,
            isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == managed.cameraID,
            onExpandPreview: {
                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: managed.cameraID)
            },
            onEdit: { activeSheet = .editCamera(managed.camera) },
            onShowWireLog: {
                activeSheet = .wireLog(
                    WireLogTarget(
                        id: managed.cameraID,
                        nickname: managed.camera.nickname,
                        entries: managed.commandLog
                    )
                )
            }
        )
    }

    private var standardControlsGrid: some View {
        let sessions = rosterSessions
        let rowCount = (sessions.count + gridColumnCount - 1) / gridColumnCount
        let compactVertical = ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(
            viewportHeight: Double(mosaicViewportSize.height),
            rowCount: rowCount,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let minRowHeight = CGFloat(
            ControlsAsymmetricLayoutPolicy.targetRowMinHeight(
                viewportHeight: Double(mosaicViewportSize.height),
                rowCount: rowCount,
                rowSpacing: 8,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        return LazyVGrid(columns: gridColumns, spacing: 8) {
            ForEach(sessions, id: \.cameraID) { managed in
                cameraTile(for: managed, compactVertical: compactVertical)
                    .frame(minHeight: minRowHeight > 0 ? minRowHeight : nil)
            }
        }
    }

    /// Unmistakable segmented Controls | Woodstock mode switcher for regular-width iPad bars.
    private var controlsWoodstockSegmentedSwitcher: some View {
        HStack(spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.below.rectangle")
                    .font(.caption.weight(.semibold))
                Text("Controls")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.16), in: Capsule())
            .consoleAccessibleHitTarget()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Controls view, active")
            .accessibilityAddTraits(.isSelected)

            Button {
                showingWoodstockMosaic = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x2.fill")
                        .font(.caption.weight(.semibold))
                    WoodstockWordmarkView(
                        fontSize: 11.5,
                        isActive: !store.allOrderedSessions.isEmpty,
                        isDimmed: isDimmed
                    )
                }
                .foregroundStyle(store.allOrderedSessions.isEmpty ? Color.white.opacity(0.32) : Color.white.opacity(0.86))
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(store.allOrderedSessions.isEmpty)
            .accessibilityLabel("Open pure-video Woodstock mosaic")
        }
        .padding(3)
        .frame(minHeight: 44)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Compact labeled Woodstock pill button for iPhone widths so the mode action never truncates.
    private var woodstockModePillButton: some View {
        Button {
            showingWoodstockMosaic = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.split.2x2.fill")
                    .font(.caption.weight(.semibold))
                WoodstockWordmarkView(
                    fontSize: 11.5,
                    isActive: !store.allOrderedSessions.isEmpty,
                    isDimmed: isDimmed
                )
            }
            .foregroundStyle(store.allOrderedSessions.isEmpty ? Color.white.opacity(0.35) : .white)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.12), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
            )
            .consoleAccessibleHitTarget()
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        .disabled(store.allOrderedSessions.isEmpty)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Open pure-video Woodstock mosaic")
    }

    /// Compact-width secondary bar keeping Presets, Stealth, Director, Clips, Preferences, and About
    /// cleanly separated with >= 44 pt hit targets and zero navigation-bar truncation on iPhone widths.
    private var compactUtilityBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                Menu {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            Task { _ = await store.applyPresetToAllIdle(preset) }
                        } label: {
                            Text("\(preset.name) (\(preset.summary))")
                        }
                    }
                } label: {
                    compactUtilityChip(title: "Presets", systemImage: "slider.horizontal.3")
                }
                .disabled(store.allOrderedSessions.isEmpty || store.isGroupCommandInFlight)
                .accessibilityLabel("Apply pre-roll camera preset")

                Button {
                    Task { _ = await store.applyAuditoriumStealthMode() }
                } label: {
                    compactUtilityChip(title: "Stealth", systemImage: "moon.fill")
                }
                .buttonStyle(.plain)
                .disabled(store.orderedSessions.isEmpty || store.isApplyingStealthMode || store.isGroupCommandInFlight)
                .opacity(store.orderedSessions.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Apply Auditorium Stealth Mode to all idle DJI cameras")

                Button {
                    activeSheet = .liveDirector
                } label: {
                    compactUtilityChip(title: "Director", systemImage: "clock.arrow.2.circlepath")
                }
                .buttonStyle(.plain)
                .disabled(store.orderedSessions.isEmpty)
                .opacity(store.orderedSessions.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Open Pre-Roll Timecode Jam and Live Director")

                Button {
                    activeSheet = .mediaOffload
                } label: {
                    compactUtilityChip(title: "Clips", systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(.plain)
                .disabled(store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads)
                .opacity((store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads) ? 0.45 : 1)
                .accessibilityLabel("Wireless clip and proxy offload")

                Button {
                    activeSheet = .preShowChecklist
                } label: {
                    compactUtilityChip(title: "Pre-Show", systemImage: "checklist")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Pre-Show Checklist and LTC sync")

                Button {
                    activeSheet = .venueSoundCheck
                } label: {
                    compactUtilityChip(title: "Audio", systemImage: "waveform.and.mic")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Sound Check and Venue Audio Presets")

                Button {
                    showingActivityLogPage = true
                } label: {
                    compactActivityLogChip
                }
                .buttonStyle(.plain)
                .accessibilityLabel(activityLogAccessibilityLabel)

                Button {
                    activeSheet = .preferences
                } label: {
                    compactUtilityChip(title: "Prefs", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preferences")
            }
        }
        .scrollIndicators(.hidden)
    }

    private var activityLogAccessibilityLabel: String {
        let unread = store.notifications.unreadAlertCount
        if unread > 0 {
            return String(AttributedString(localized: "Activity Log, ^[\(unread) unread warning](inflect: true)").characters)
        }
        return String(localized: "Activity Log")
    }

    private var compactActivityLogChip: some View {
        let unread = store.notifications.unreadAlertCount
        return HStack(spacing: 4) {
            Image(systemName: "list.bullet.rectangle")
                .font(.caption2.weight(.semibold))
            Text("Log")
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
            if unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)")
                    .consoleMicroBadgeFont(.bold, monospacedDigits: true)
                    .consoleSingleLinePill()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange, in: Capsule())
            }
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(unread > 0 ? Color.orange.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
    }

    private func compactUtilityChip(title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
    }

    /// Balanced 55/45 split-screen rows for Controls mode (vs 62/38 in pure-video Woodstock),
    /// matching row heights and filling portrait iPad viewports without wasted vertical void.
    private var asymmetricWoodstockMosaic: some View {
        let sessions = rosterSessions
        let rows: [[ManagedCameraSession]] = stride(from: 0, to: sessions.count, by: 2).map { start in
            Array(sessions[start..<min(start + 2, sessions.count)])
        }
        let rowSpacing: CGFloat = 8
        let containerWidth = Double(mosaicViewportSize.width > 0 ? mosaicViewportSize.width : 740)
        let compactVertical = ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(
            viewportHeight: Double(mosaicViewportSize.height),
            rowCount: rows.count,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let minRowHeight = CGFloat(
            ControlsAsymmetricLayoutPolicy.targetRowMinHeight(
                viewportHeight: Double(mosaicViewportSize.height),
                rowCount: rows.count,
                rowSpacing: Double(rowSpacing),
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        struct StableMosaicRow: Identifiable {
            let index: Int
            let sessions: [ManagedCameraSession]
            var id: [UUID] { sessions.map(\.cameraID) }
        }
        let stableRows = rows.enumerated().map { StableMosaicRow(index: $0.offset, sessions: $0.element) }
        return VStack(spacing: rowSpacing) {
            ForEach(stableRows) { stableRow in
                let rowIndex = stableRow.index
                let row = stableRow.sessions
                if row.count == 2 {
                    let leftFraction = CGFloat(
                        ControlsAsymmetricLayoutPolicy.leftColumnFraction(
                            rowIndex: rowIndex,
                            availableWidth: containerWidth,
                            asymmetricEnabled: store.kit.preferences.controlsLayout == .asymmetric
                        )
                    )
                    AsymmetricWoodstockRowLayout(
                        leftFraction: leftFraction,
                        spacing: rowSpacing,
                        minRowHeight: minRowHeight
                    ) {
                        cameraTile(for: row[0], compactVertical: compactVertical)
                        cameraTile(for: row[1], compactVertical: compactVertical)
                    }
                } else if let solo = row.first {
                    cameraTile(for: solo, compactVertical: compactVertical)
                        .frame(minHeight: minRowHeight > 0 ? minRowHeight : nil)
                }
            }
        }
    }

    @ViewBuilder
    private var directSoftAPBanner: some View {
        if let direct = store.directSoftAP.activeSession {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    directSoftAPBannerHeader(direct)
                    Spacer(minLength: 4)
                    directSoftAPBannerButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    directSoftAPBannerHeader(direct)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            directSoftAPBannerButtons
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private func directSoftAPBannerHeader(_ direct: DirectSoftAPSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Direct Wi-Fi: \(direct.cameraName) (\(direct.gatewayHost))")
                    .font(.caption.weight(.semibold))
                    .consoleTailTruncatingLabel()
                Text("SHOW kit credentials untouched")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
            }
        }
    }

    @ViewBuilder
    private var directSoftAPBannerButtons: some View {
        if store.activeDirectDJISession != nil {
            Button {
                activeSheet = .mediaOffload
            } label: {
                Text("Clips")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
        }
        Button {
            activeSheet = .directSoftAP
        } label: {
            Text("Manage")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        Button(role: .destructive) {
            Task { await store.directSoftAP.disconnectDirectSoftAP() }
        } label: {
            Text("Disconnect")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(store.directSoftAP.state.isBusy)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.grid.2x2")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No cameras in show kit")
                .font(.headline)
            Text("Tap + to join DJI cameras over Bluetooth, discover iPhone Camera Nodes over Bonjour, or add by IP.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Isolated alert observer for Controller top-bar battery/storage chips and critical banners so
/// battery % / storage MB ticks invalidate only alert chrome instead of `ControllerView.body`.
private struct CameraAlertObserver: View {
    enum Mode {
        case topBarChips
        case compactTopBarChipsRow
        case criticalBanners
    }

    let store: StageControllerStore
    let mode: Mode
    let isCompactWidth: Bool
    let isDimmed: Bool
    let onOpenCamera: (UUID) -> Void

    @State private var showingBatteryAlertPopover = false
    @State private var showingStorageAlertPopover = false

    private var snapshots: [CameraAlertSnapshot] { store.cameraAlertSnapshots }
    private var batteryAlertItems: [CameraBatteryAlertItem] {
        CameraAlertSummaryFormatter.batteryAlertItems(from: snapshots)
    }
    private var storageAlertItems: [CameraStorageAlertItem] {
        CameraAlertSummaryFormatter.storageAlertItems(from: snapshots)
    }
    private var batteryChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatBatteryChip(batteryAlertItems)
    }
    private var storageChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatStorageChip(storageAlertItems)
    }

    private func canDirectlyInspectCamera(_ cameraID: UUID) -> Bool {
        store.sessions[cameraID] != nil && !store.isRestoringCamera(cameraID)
    }

    private func handleTopBarBatteryChipTap() {
        if batteryAlertItems.count == 1,
           let only = batteryAlertItems.first,
           canDirectlyInspectCamera(only.cameraID)
        {
            onOpenCamera(only.cameraID)
        } else {
            showingBatteryAlertPopover = true
        }
    }

    private func handleTopBarStorageChipTap() {
        if storageAlertItems.count == 1,
           let only = storageAlertItems.first,
           canDirectlyInspectCamera(only.cameraID)
        {
            onOpenCamera(only.cameraID)
        } else {
            showingStorageAlertPopover = true
        }
    }

    private func topBarAlertChipAccessibilityHint(
        count: Int,
        singleCameraID: UUID?,
        singleNickname: String?,
        alertKindPlural: String
    ) -> String {
        if count == 1, let id = singleCameraID, let nickname = singleNickname {
            if canDirectlyInspectCamera(id) {
                return "Opens camera inspector for \(nickname)"
            }
            return "Shows alert details for \(nickname)"
        }
        return "Shows all \(count) cameras with \(alertKindPlural) alerts"
    }

    private func alertPopoverActionMeta(for cameraID: UUID) -> (title: String, icon: String, disabled: Bool) {
        if store.isRestoringCamera(cameraID) {
            return ("Restoring…", "wifi.exclamationmark", true)
        }
        if store.sessions[cameraID] != nil {
            return ("Inspect", "slider.horizontal.3", false)
        }
        if let managed = store.roster.controlsSessions.first(where: { $0.cameraID == cameraID }),
           managed.presentation.rosterStatus.isConnected,
           store.isInlinePreviewSupported(for: cameraID)
        {
            return ("Preview", "video.fill", false)
        }
        return ("Edit", "pencil", false)
    }

    private func makePopoverItems(
        from items: [(cameraID: UUID, nickname: String, role: String, severity: CameraAlertSeverity, severityTitle: String, reading: String)]
    ) -> [CameraAlertPopoverItem] {
        items.map { item in
            let meta = alertPopoverActionMeta(for: item.cameraID)
            return CameraAlertPopoverItem(
                id: item.cameraID,
                nickname: item.nickname,
                role: item.role,
                severity: item.severity,
                severityTitle: item.severityTitle,
                reading: item.reading,
                actionTitle: meta.title,
                actionIcon: meta.icon,
                isActionDisabled: meta.disabled,
                onAction: {
                    showingBatteryAlertPopover = false
                    showingStorageAlertPopover = false
                    onOpenCamera(item.cameraID)
                }
            )
        }
    }

    var body: some View {
        switch mode {
        case .topBarChips:
            chipsContent
                .onChange(of: batteryAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingBatteryAlertPopover = false }
                }
                .onChange(of: storageAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingStorageAlertPopover = false }
                }

        case .compactTopBarChipsRow:
            if batteryChipSummary != nil || storageChipSummary != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chipsContent
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: batteryAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingBatteryAlertPopover = false }
                }
                .onChange(of: storageAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingStorageAlertPopover = false }
                }
            }

        case .criticalBanners:
            Group {
                if let batteryWarning = CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: batteryAlertItems) {
                    criticalAlertBanner(
                        batteryWarning,
                        systemImage: "battery.25",
                        tint: ConsolePalette.crimsonBadge
                    )
                }
                if let storageWarning = CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: storageAlertItems) {
                    let hasFull = storageAlertItems.contains { $0.level == .full }
                    criticalAlertBanner(
                        storageWarning,
                        systemImage: hasFull ? "internaldrive.fill" : "internaldrive",
                        tint: ConsolePalette.crimsonBadge
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var chipsContent: some View {
        let chipMaxWidth: CGFloat = isCompactWidth ? 260 : 195
        if let batterySummary = batteryChipSummary {
            let items = batteryAlertItems
            TopBarAlertChipButton(
                label: batterySummary.chipLabel,
                systemImage: "battery.25",
                severity: batterySummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: batterySummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: items.count,
                    singleCameraID: items.first?.cameraID,
                    singleNickname: items.first?.nickname,
                    alertKindPlural: "battery"
                )
            ) {
                handleTopBarBatteryChipTap()
            }
            .popover(isPresented: $showingBatteryAlertPopover, arrowEdge: .top) {
                CameraAlertGroupPopoverView(
                    title: "Battery Alerts",
                    systemImage: "battery.25",
                    worstSeverity: batterySummary.severity,
                    items: makePopoverItems(
                        from: items.map { ($0.cameraID, $0.nickname, $0.role, $0.severity, $0.severityTitle, $0.detailReadingLabel) }
                    )
                )
            }
        }

        if let storageSummary = storageChipSummary {
            let items = storageAlertItems
            TopBarAlertChipButton(
                label: storageSummary.chipLabel,
                systemImage: storageSummary.hasFullStorage ? "internaldrive.fill" : "internaldrive",
                severity: storageSummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: storageSummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: items.count,
                    singleCameraID: items.first?.cameraID,
                    singleNickname: items.first?.nickname,
                    alertKindPlural: "storage"
                )
            ) {
                handleTopBarStorageChipTap()
            }
            .popover(isPresented: $showingStorageAlertPopover, arrowEdge: .top) {
                CameraAlertGroupPopoverView(
                    title: "Storage Alerts",
                    systemImage: storageSummary.hasFullStorage ? "internaldrive.fill" : "internaldrive",
                    worstSeverity: storageSummary.severity,
                    items: makePopoverItems(
                        from: items.map { ($0.cameraID, $0.nickname, $0.role, $0.severity, $0.severityTitle, $0.detailReadingLabel) }
                    )
                )
            }
        }
    }

    private func criticalAlertBanner(_ text: String, systemImage: String, tint: Color) -> some View {
        ConsoleBanner(
            systemImage: systemImage,
            iconTint: tint,
            message: text,
            messageFont: .caption.weight(.semibold).monospacedDigit(),
            surfaceStyle: .tinted(tint, fillOpacity: 0.18, borderOpacity: 0.45),
            horizontalPadding: 10,
            verticalPadding: 9
        )
        .accessibilityElement(children: .combine)
    }
}

/// Isolated top status bar observing network, coarse recording/online counts, and FPS audit
/// without invalidating `ControllerView.body` or the camera grid.
private struct ControllerTopBarView: View {
    let store: StageControllerStore
    let displayNetworkName: String
    let isCompactWidth: Bool
    let isDimmed: Bool
    let onOpenCameraFromAlert: (UUID) -> Void
    let onRequestResetMixedFPSOverride: () -> Void

    private var recordingCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    private var connectedCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.isConnected }.count
    }

    var body: some View {
        let subnetAudit = store.showSubnetAudit
        let wifiGoodColor: Color = isDimmed ? Color(red: 0.28, green: 0.52, blue: 0.32) : .green
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    networkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                    Spacer(minLength: 6)
                    HStack(spacing: 8) {
                        statusItems
                        recordingBadge
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        networkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                        Spacer(minLength: 4)
                        recordingBadge
                            .layoutPriority(1)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            statusItems
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if isCompactWidth {
                CameraAlertObserver(
                    store: store,
                    mode: .compactTopBarChipsRow,
                    isCompactWidth: true,
                    isDimmed: isDimmed,
                    onOpenCamera: onOpenCameraFromAlert
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private func networkCluster(
        subnetAudit: ShowSubnetAudit,
        wifiGoodColor: Color
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: store.localStationIP == nil ? "wifi.slash" : (subnetAudit.isMismatch ? "wifi.exclamationmark" : "wifi"))
                .foregroundStyle(store.localStationIP != nil && !subnetAudit.isMismatch ? wifiGoodColor : .orange)
            Text(displayNetworkName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isDimmed ? .secondary : .primary)
                .consoleTailTruncatingLabel()
            if let ip = store.localStationIP {
                if !isDimmed || subnetAudit.isMismatch {
                    Text(ip)
                        .font(.caption2.monospaced().monospacedDigit())
                        .foregroundStyle(subnetAudit.isMismatch ? .orange : .secondary)
                        .consoleTailTruncatingLabel()
                }
                if subnetAudit.isMismatch {
                    Text("Wrong Wi-Fi?")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                        .consoleSingleLinePill()
                }
            } else {
                Text("Not joined")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .consoleSingleLinePill()
            }
        }
    }

    @ViewBuilder
    private var statusItems: some View {
        if store.disconnectedCount > 0 || store.isConnectingAll {
            Button {
                Task { await store.connectAllOffline() }
            } label: {
                Group {
                    if store.isConnectingAll {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                            Text("Connecting…")
                                .font(.caption2.weight(.semibold))
                                .consoleSingleLinePill()
                        }
                    } else {
                        Label("Connect All (\(store.disconnectedCount))", systemImage: "bolt.horizontal.fill")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .consoleSingleLinePill()
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : ConsolePalette.steelInteractive,
                    in: Capsule()
                )
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(store.isConnectingAll || store.commissioningStatus != nil)
            .accessibilityLabel("Connect all \(store.disconnectedCount) offline cameras")
        }
        if !isCompactWidth {
            CameraAlertObserver(
                store: store,
                mode: .topBarChips,
                isCompactWidth: false,
                isDimmed: isDimmed,
                onOpenCamera: onOpenCameraFromAlert
            )
        }
        let audit = store.frameRateAudit
        if audit.isWarning {
            Label("FPS Mismatch", systemImage: "film.stack")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
                .consoleSingleLinePill()
        } else if !isDimmed && audit.isInfoNotice {
            Label(audit.harmonicBadgeLabel, systemImage: "film.stack")
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        } else if !isDimmed && audit.isOverrideActive {
            Button(action: onRequestResetMixedFPSOverride) {
                Label("Mixed FPS (Override)", systemImage: "film.stack")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .accessibilityLabel("Mixed frame rate override active. Tap to reset override.")
        }
        let totalCount = store.roster.controlsSessions.count
        if !isDimmed || connectedCount < totalCount {
            Label("\(connectedCount)/\(totalCount) online", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    @ViewBuilder
    private var recordingBadge: some View {
        if recordingCount > 0 {
            Label("\(recordingCount) REC", systemImage: "record.circle.fill")
                .font(.caption.weight(.bold).monospacedDigit())
                .contentTransition(.numericText(value: Double(recordingCount)))
                .foregroundStyle(isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge)
                .consoleSingleLinePill()
        }
    }
}

/// Isolated global Start All / Stop All + Cue Pad bar computing `groupEligibility` once per
/// structural change without invalidating `ControllerView.body`.
private struct ControllerGlobalTransportBar: View {
    let store: StageControllerStore
    let isDimmed: Bool

    private var recordingCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    var body: some View {
        let eligibility = store.groupEligibility
        let startCount = eligibility.startCount
        let stopCount = eligibility.stopCount
        let transportBorder = recordingCount > 0
            ? (isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.45) : AuditoriumPalette.crimsonBorder.opacity(0.75))
            : Color.white.opacity(0.10)
        VStack(spacing: 8) {
            if recordingCount > 0 || (store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil) {
                TypedCuePadView(
                    style: .controlsBar,
                    markerCount: store.activeTake?.markers.count ?? 0,
                    sloMoCameraSummary: store.sloMoCandidateCameraSummary,
                    isDimmed: isDimmed,
                    notificationLifespan: store.kit.preferences.notificationLifespan,
                    onTapCue: { cueType in
                        store.addCueMarkerWithOutcome(type: cueType)
                    }
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    transportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: true)
                }

                VStack(spacing: 8) {
                    transportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: false)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .consoleHUDGlass(
            in: RoundedRectangle(cornerRadius: 12, style: .continuous),
            dimmed: isDimmed,
            strokeColor: transportBorder,
            strokeWidth: 1
        )
    }

    @ViewBuilder
    private func transportButtons(
        startCount: Int,
        stopCount: Int,
        singleLineLabels: Bool
    ) -> some View {
        Button {
            Task { await store.startAllEligible() }
        } label: {
            Label(
                store.isGroupCommandInFlight ? "Working…" : "Start All (\(startCount))",
                systemImage: "record.circle.fill"
            )
            .font(.subheadline.weight(.bold).monospacedDigit())
            .lineLimit(singleLineLabels ? 1 : 2)
            .fixedSize(horizontal: singleLineLabels, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : AuditoriumPalette.crimsonTransportTint)
        .hoverEffect(.highlight)
        .disabled(store.isGroupCommandInFlight || startCount == 0)
        .accessibilityLabel(
            String(AttributedString(localized: "Start recording on ^[\(startCount) eligible camera](inflect: true)").characters)
        )

        Button {
            _ = store.prepareStopAll(presenter: .controller)
        } label: {
            Label("Stop All (\(stopCount))", systemImage: "stop.fill")
                .font(.subheadline.weight(.bold).monospacedDigit())
                .lineLimit(singleLineLabels ? 1 : 2)
                .fixedSize(horizontal: singleLineLabels, vertical: false)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(Color(white: isDimmed ? 0.20 : 0.24))
        .hoverEffect(.highlight)
        .disabled(store.isGroupCommandInFlight || stopCount == 0)
        .accessibilityLabel(
            String(AttributedString(localized: "Stop recording on ^[\(stopCount) rolling camera](inflect: true)").characters)
        )
    }
}

/// Isolated non-critical status banner slot so transient errors, FPS audits, and preset summaries
/// do not invalidate the camera wall.
private struct ControllerPriorityNonCriticalBanner: View {
    let store: StageControllerStore

    var body: some View {
        if let status = store.commissioningStatus {
            statusBanner(status, tint: ConsolePalette.steelInteractive)
        } else if let groupSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            groupSummaryBanner(
                groupSummary,
                exclusions: store.lastGroupExclusions
            )
        } else if let error = store.lastError,
                  error != store.showKitLoadError,
                  error != store.takeSidecarSaveError,
                  error != store.gpsCleanupError
        {
            dismissibleStatusBanner(error, tint: ConsolePalette.amberWarning, dismissLabel: "Dismiss error") {
                store.dismissLastError()
            }
        } else if !store.directSoftAP.isDirectModeActive,
                  let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID)
        {
            statusBanner(subnetWarning, tint: ConsolePalette.amberWarning)
        } else if store.frameRateAudit.isWarning {
            frameRateAuditBanner
        } else if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
            dismissibleStatusBanner(presetSummary, tint: ConsolePalette.amberWarning, dismissLabel: "Dismiss preset warning") {
                store.dismissPresetSummary()
            }
        } else if let stealthSummary = store.lastStealthSummary, !stealthSummary.isFullSuccess {
            stealthSummaryBanner(stealthSummary)
        }
    }

    private func groupSummaryBanner(_ text: String, exclusions: [GroupExclusion]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    store.dismissGroupSummary()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss group recording warning")
            }
            if !exclusions.isEmpty {
                Text(exclusions.map { "\($0.nickname): \($0.reason)" }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(9)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func stealthSummaryBanner(_ summary: AuditoriumStealthSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "moon.fill")
                    .foregroundStyle(.orange)
                Text(summary.summaryText)
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    store.dismissStealthSummary()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Auditorium Stealth summary")
            }
            if let detail = summary.detailText {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(9)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var frameRateAuditBanner: some View {
        let audit = store.frameRateAudit
        if audit.isWarning {
            let tint: Color = .orange
            let headline = "Frame rate mismatch across connected cameras"
            let suggestedFPS = audit.suggestedAlignmentFPS ?? .fps30
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline)
                            .font(.caption.weight(.semibold))
                        Text(audit.breakdownSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 6)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        frameRateAuditButtons(suggestedFPS: suggestedFPS, tint: tint, expandWidth: false)
                    }
                    VStack(spacing: 8) {
                        frameRateAuditButtons(suggestedFPS: suggestedFPS, tint: tint, expandWidth: true)
                    }
                }
            }
            .padding(9)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(tint.opacity(0.35), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func frameRateAuditButtons(
        suggestedFPS: PresetFrameRate,
        tint: Color,
        expandWidth: Bool
    ) -> some View {
        Button {
            Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
        } label: {
            Label("Align All Idle (\(suggestedFPS.label))", systemImage: "slider.horizontal.3")
                .font(.caption.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint.opacity(0.85))
        .disabled(store.isGroupCommandInFlight)

        Button {
            _ = store.setGlobalMixedFrameRateOverride(true)
        } label: {
            Text("Allow Intentional Override")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }

    private func statusBanner(_ text: String, tint: Color) -> some View {
        ConsoleBanner(
            systemImage: "info.circle.fill",
            iconTint: tint,
            message: text,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16),
            verticalPadding: 10
        )
    }

    private func dismissibleStatusBanner(
        _ text: String,
        tint: Color,
        dismissLabel: String,
        onDismiss: @escaping () -> Void
    ) -> some View {
        ConsoleBanner(
            systemImage: "exclamationmark.triangle.fill",
            iconTint: tint,
            message: text,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16),
            horizontalPadding: 10,
            verticalPadding: 4,
            trailingPadding: 4
        ) {
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dismissLabel)
        }
    }
}

/// Proportional two-column SwiftUI `Layout` for balanced Controls rows. Measures each tile at
/// its assigned width and gives the row the taller natural height (or `minRowHeight`) so tiles
/// never clip, overlap, or leave ragged bottom edges.
private struct AsymmetricWoodstockRowLayout: Layout {
    let leftFraction: CGFloat
    let spacing: CGFloat
    var minRowHeight: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            let solo = subviews.first?.sizeThatFits(proposal) ?? .zero
            return CGSize(width: solo.width, height: max(minRowHeight, solo.height))
        }
        let totalWidth = proposal.width ?? 600
        let usable = max(0, totalWidth - spacing)
        let leftWidth = (usable * leftFraction).rounded(.down)
        let rightWidth = max(0, usable - leftWidth)
        let leftSize = subviews[0].sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        let rightSize = subviews[1].sizeThatFits(ProposedViewSize(width: rightWidth, height: nil))
        return CGSize(width: totalWidth, height: max(minRowHeight, max(leftSize.height, rightSize.height)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
            return
        }
        let usable = max(0, bounds.width - spacing)
        let leftWidth = (usable * leftFraction).rounded(.down)
        let rightWidth = max(0, usable - leftWidth)
        let rowHeight = bounds.height
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(width: leftWidth, height: rowHeight)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX + leftWidth + spacing, y: bounds.minY),
            proposal: ProposedViewSize(width: rightWidth, height: rowHeight)
        )
    }
}



private struct WoodstockManagedCameraTile: View {
    let store: StageControllerStore
    let commandRouter: StageCamCommandRouter
    let managed: ManagedCameraSession
    var compactVertical: Bool = false
    let onInspectDJI: (DJIStationSession) -> Void
    let isDimmed: Bool
    let isPreviewLayerCovered: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    var body: some View {
        switch managed {
        case .dji(let session):
            WoodstockCameraTile(
                store: store,
                session: session,
                compactVertical: compactVertical,
                onInspect: { onInspectDJI(session) },
                isDimmed: isDimmed,
                isPreviewLayerCovered: isPreviewLayerCovered,
                onExpandPreview: onExpandPreview,
                onEdit: onEdit,
                onShowWireLog: onShowWireLog
            )
        case .phone(let session):
            WoodstockPhoneCameraTile(
                store: store,
                commandRouter: commandRouter,
                session: session,
                compactVertical: compactVertical,
                isDimmed: isDimmed,
                onExpandPreview: onExpandPreview,
                onEdit: onEdit,
                onShowWireLog: onShowWireLog
            )
        }
    }
}

/// One framed box in the Woodstock split-screen mosaic for an iPhone Camera Node.
/// Surfaces recording tally, lens switcher, battery/storage/thermal telemetry, LAN link status,
/// and separate Start / confirmed Stop controls.
private struct WoodstockPhoneCameraTile: View {
    let store: StageControllerStore
    let commandRouter: StageCamCommandRouter
    let session: PhoneCameraSession
    var compactVertical: Bool = false
    let isDimmed: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var stopGuard = StopRecordingApprovalGuard()
    @State private var confirmRemove = false
    @State private var showingPhoneShotRecallSheet = false
    @State private var infoOverlayOverride: Bool?

    private var visibility: CameraCardTelemetryVisibility {
        store.kit.preferences.cardTelemetryVisibility
    }

    private var isInfoOverlayExpanded: Bool {
        infoOverlayOverride ?? visibility.defaultInfoExpanded
    }

    private var infoOverlayBinding: Binding<Bool> {
        Binding(
            get: { infoOverlayOverride ?? visibility.defaultInfoExpanded },
            set: { infoOverlayOverride = $0 }
        )
    }

    private var isInlinePreviewVisible: Bool {
        session.linkStatus.isConnected
            && store.isInlinePreviewSupported(for: session.cameraID)
            && store.isInlinePreviewEnabled(for: session.cameraID)
    }

    private var rosterStatus: CameraRosterStatus { session.presentation.rosterStatus }
    private var isRecording: Bool { rosterStatus.recordingPhase.isConfirmedRecording }
    private var isStopped: Bool { rosterStatus.recordingPhase.isConfirmedStopped }
    private var isBusy: Bool { rosterStatus.isCommandInFlight || rosterStatus.isTestingCapabilities }

    private var currentStopSnapshot: StopRecordingGuardSnapshot {
        StopRecordingGuardSnapshot(
            isConfirmedRecording: isRecording,
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch,
            activeTakeID: session.activeTakeID
        )
    }

    var body: some View {
        CameraCardShell(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            compactVertical: compactVertical,
            isDimmed: isDimmed,
            statusMessage: session.commandStatusMessage ?? session.lastError
        ) {
            phoneTileHeader
        } content: {
            phoneCardBody
        }
        .stopRecordingDialog(
            cameraName: session.camera.nickname,
            approvalGuard: $stopGuard,
            currentSnapshot: currentStopSnapshot,
            liveSnapshot: {
                StopRecordingGuardSnapshot(
                    isConfirmedRecording: session.presentation.rosterStatus.recordingPhase.isConfirmedRecording,
                    connectionGeneration: session.connectionGeneration,
                    recordingEpoch: session.recordingEpoch,
                    activeTakeID: session.activeTakeID
                )
            }
        ) { approved in
            Task {
                await session.stopRecording(
                    expectedToken: approved.token,
                    expectedTakeID: approved.takeID
                )
            }
        }
        .confirmationDialog(
            "Remove \(session.camera.nickname) from show kit?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            Button("Remove from Kit", role: .destructive) {
                Task { await store.removeCamera(session.cameraID, restoreAccessPoint: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnects locally; any active recording on the iPhone keeps running.")
        }
        .sheet(isPresented: $showingPhoneShotRecallSheet) {
            PhoneShotRecallSheet(store: store, session: session)
        }
        .onChange(of: showingPhoneShotRecallSheet) { _, presented in
            commandRouter.setModalPresentation(
                id: "phone-shot-recall-\(session.cameraID.uuidString)",
                isPresented: presented
            )
        }
        .onDisappear {
            commandRouter.setModalPresentation(
                id: "phone-shot-recall-\(session.cameraID.uuidString)",
                isPresented: false
            )
        }
    }

    private var phoneTileHeader: some View {
        CameraCardHeader(
            presentation: session.presentation,
            isDimmed: isDimmed,
            showSecondaryRowWhenIdle: isInlinePreviewVisible || phoneHasHeaderBadges
        ) {
            CameraBrandBadge(family: .iPhoneCamera, modelName: session.camera.modelName, dimmed: isDimmed)
        } nicknameLabel: {
            CameraNicknameLabel(presentation: session.presentation, isDimmed: isDimmed)
        } wideTitleBadges: {
            phoneHeaderMicroBadges
        } narrowTitleBadges: {
            EmptyView()
        } secondaryBadges: {
            phoneHeaderMicroBadges
        } alertBadge: {
            phoneAlertBadgeControl
        } primaryAction: {
            phoneTitlePrimaryAction
        } secondaryControls: {
            phoneInfoToggleControl
        } overflowMenu: {
            phoneOverflowMenu
        }
    }

    private var phoneHasHeaderBadges: Bool {
        (!isDimmed && session.activeLens != nil)
            || (visibility.showFormatAndZoom && !isDimmed && rosterStatus.formattedFrameRate != nil)
            || !rosterStatus.isHardwareVerified
    }

    @ViewBuilder
    private var phoneHeaderMicroBadges: some View {
        if !isDimmed, let lens = session.activeLens {
            ConsolePill(
                text: lens.shortLabel,
                useMicroBadgeFont: true,
                microWeight: .bold,
                microMonospacedDigits: true,
                foreground: .mint,
                fill: Color.mint.opacity(0.18),
                horizontalPadding: 5,
                verticalPadding: 2
            )
        }
        if visibility.showFormatAndZoom, !isDimmed, let fpsLabel = rosterStatus.formattedFrameRate {
            ConsolePill(
                text: rosterStatus.allowMixedFrameRateOverride ? "\(fpsLabel) OVR" : fpsLabel,
                useMicroBadgeFont: true,
                microWeight: .semibold,
                microMonospacedDigits: true,
                foreground: .secondary,
                fill: Color.white.opacity(0.10),
                horizontalPadding: 5,
                verticalPadding: 2
            )
        }
        if !rosterStatus.isHardwareVerified {
            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                ConsolePill(
                    text: session.isTestingCapabilities ? "Testing…" : "Unverified",
                    useMicroBadgeFont: true,
                    microWeight: .semibold,
                    foreground: .orange,
                    fill: Color.orange.opacity(0.22),
                    horizontalPadding: 6,
                    verticalPadding: 2
                )
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(!rosterStatus.isConnected || !isStopped || isBusy)
            .accessibilityLabel("Verify \(rosterStatus.nickname) with 3 second test")
        }
    }

    @ViewBuilder
    private var phoneAlertBadgeControl: some View {
        CameraCardAlertBadgeObserver(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            isDimmed: isDimmed,
            canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && phoneHasVisibleTelemetry,
            onInspect: nil,
            onRevealInfoOverlay: {
                infoOverlayOverride = true
            },
            onEdit: onEdit
        )
    }

    @ViewBuilder
    private var phoneInfoToggleControl: some View {
        if isInlinePreviewVisible {
            Button {
                infoOverlayOverride = !isInfoOverlayExpanded
            } label: {
                Image(systemName: isInfoOverlayExpanded ? "info.circle.fill" : "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        isInfoOverlayExpanded
                            ? ConsolePalette.steelHighlight
                            : Color.white.opacity(isDimmed ? 0.45 : 0.72)
                    )
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel(
                isInfoOverlayExpanded
                    ? "Hide camera info overlay for \(session.camera.nickname)"
                    : "Show camera info overlay for \(session.camera.nickname)"
            )
        }
    }

    private var phoneTitlePrimaryAction: some View {
        CardPrimaryAction(
            cameraNickname: session.camera.nickname,
            linkStatus: session.linkStatus,
            recordingPhase: rosterStatus.recordingPhase,
            isCommandInFlight: session.isCommandInFlight,
            isStopBlockedByCommandInFlight: session.isStopBlockedByCommandInFlight,
            isShutterDisabled: session.isTestingCapabilities,
            isDimmed: isDimmed,
            onStartRecording: {
                Task { await session.startRecording() }
            },
            onRequestStopRecording: {
                stopGuard.arm(snapshot: currentStopSnapshot)
            },
            onCancelConnect: {
                session.disconnect()
            },
            onConnect: {
                Task { await store.connectCamera(session.cameraID) }
            }
        )
    }

    private var phoneOverflowMenu: some View {
        Menu {
            Button { onEdit() } label: {
                Label("Edit Name / Role / IP", systemImage: "pencil")
            }
            if store.isInlinePreviewSupported(for: session.cameraID) {
                let isInlineOn = store.isInlinePreviewEnabled(for: session.cameraID)
                Button {
                    _ = store.toggleInlinePreview(for: session.cameraID)
                } label: {
                    Label(
                        isInlineOn ? "Hide Live Preview" : "Show Live Preview",
                        systemImage: isInlineOn ? "video.slash" : "video.fill"
                    )
                }
                .disabled(!session.linkStatus.isConnected)
                Button {
                    onExpandPreview()
                } label: {
                    Label("Open Large Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(!session.linkStatus.isConnected)
                if isInlineOn {
                    Button {
                        infoOverlayOverride = !isInfoOverlayExpanded
                    } label: {
                        Label(
                            isInfoOverlayExpanded ? "Hide Camera Info" : "Show Camera Info",
                            systemImage: isInfoOverlayExpanded ? "sidebar.right" : "info.circle"
                        )
                    }
                }
            }
            if session.availableLenses.count > 1 {
                Menu {
                    ForEach(session.availableLenses) { descriptor in
                        Button {
                            Task { _ = await session.selectLens(descriptor.lens) }
                        } label: {
                            if session.activeLens == descriptor.lens {
                                Label("\(descriptor.displayLabel) \(descriptor.lens.displayName)", systemImage: "checkmark")
                            } else {
                                Text("\(descriptor.displayLabel) \(descriptor.lens.displayName)")
                            }
                        }
                    }
                } label: {
                    Label("Select Lens", systemImage: "camera.aperture")
                }
                .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
            }
            if session.shotRecallCapability.isSupported {
                Button {
                    showingPhoneShotRecallSheet = true
                } label: {
                    Label("Shot Recall Presets", systemImage: "scope")
                }
            }
            Menu {
                ForEach(store.kit.presets) { preset in
                    Button {
                        Task { _ = await session.applyPreset(preset) }
                    } label: {
                        Text("\(preset.name) (\(preset.resolution.label) · \(preset.frameRate.label))")
                    }
                }
            } label: {
                Label("Format Preset", systemImage: "slider.horizontal.3")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                Label("Run 3 s Capability Test", systemImage: "checkmark.seal")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button { onShowWireLog() } label: {
                Label("Wire Log (\(session.commandLog.count))", systemImage: "list.bullet.rectangle")
            }

            Divider()

            if session.linkStatus.isConnected || session.linkStatus.isAttemptingConnection {
                Button { store.disconnectCamera(session.cameraID) } label: {
                    Label("Disconnect (Keeps Recording)", systemImage: "bolt.slash")
                }
            } else {
                Button { Task { await store.connectCamera(session.cameraID) } } label: {
                    Label("Connect", systemImage: "bolt.fill")
                }
            }

            Button(role: .destructive) { confirmRemove = true } label: {
                Label("Remove from Kit", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(session.camera.nickname)")
    }

    @ViewBuilder
    private var phoneCardBody: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
            if isInlinePreviewVisible {
                CameraCardPreviewWithInfoOverlay(
                    cameraNickname: session.camera.nickname,
                    isInfoExpanded: infoOverlayBinding,
                    hasAnyTelemetryEnabled: phoneHasVisibleTelemetry,
                    isDimmed: isDimmed
                ) {
                    InlinePhoneCameraPreviewSection(
                        store: store,
                        session: session,
                        isDimmed: isDimmed,
                        showToggleBar: false,
                        onExpand: onExpandPreview
                    )
                } infoContent: {
                    phoneTelemetryRows
                }
            } else {
                phoneTelemetryRows
                if session.linkStatus.isConnected && store.isInlinePreviewSupported(for: session.cameraID) {
                    Button {
                        _ = store.setInlinePreviewEnabled(true, for: session.cameraID)
                    } label: {
                        Label("Show Live Preview", systemImage: "video.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(.mint)
                    .frame(minHeight: 44)
                }
            }
            if session.linkStatus.isConnected && session.featureProfile.lensAndZoom.hasSelectableStops {
                phoneLensRow
            }
        }
    }

    private var phoneHasThermalWarning: Bool {
        if let thermal = session.thermalState, thermal >= .serious { return true }
        return false
    }

    private var phoneHasVisibleTelemetry: Bool {
        visibility.showRecordingBanner
            || visibility.showBatteryAndStorage
            || visibility.showFirmwareBadge
            || phoneHasThermalWarning
            || visibility.showIPAddress
            || visibility.showWiFiPerformance
    }

    @ViewBuilder
    private var phoneTelemetryRows: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
            if visibility.showRecordingBanner {
                phoneRecordingBanner
            }
            if visibility.showIPAddress || visibility.showWiFiPerformance {
                CameraLinkStatusView(
                    presentation: session.presentation,
                    kind: .phone(defaultPort: PhoneCameraProtocol.defaultPort),
                    showIP: visibility.showIPAddress,
                    showPerf: visibility.showWiFiPerformance,
                    isDimmed: isDimmed
                )
            }
            if visibility.showBatteryAndStorage || visibility.showFirmwareBadge || phoneHasThermalWarning {
                PhoneBatteryStorageStripView(
                    session: session,
                    preferences: store.kit.preferences,
                    showBatteryAndStorage: visibility.showBatteryAndStorage,
                    showFirmwareBadge: visibility.showFirmwareBadge
                )
            }
        }
    }

    @ViewBuilder
    private var phoneLensRow: some View {
        let lensAndZoom = session.featureProfile.lensAndZoom
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                phoneOpticalLensBar(lensAndZoom)
                phoneFragmentBadge
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    phoneOpticalLensBar(lensAndZoom)
                    phoneFragmentBadge
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func phoneOpticalLensBar(_ lensAndZoom: LensAndZoomCapabilities) -> some View {
        OpticalLensPillBar(
            cameraName: session.camera.nickname,
            lensAndZoom: lensAndZoom,
            currentZoomFactor: session.currentZoomFactor,
            hasReportedZoomFactor: session.hasReportedZoomFactor,
            pendingStopID: session.pendingZoomStopID,
            isZoomBusy: isBusy,
            isInteractive: session.linkStatus.isConnected,
            showCameraLabel: false,
            showRestrictionCaption: true,
            isDimmed: isDimmed,
            onSelect: { stop in
                Task { _ = await session.selectZoomStop(stop) }
            }
        )
    }

    @ViewBuilder
    private var phoneFragmentBadge: some View {
        if let frag = session.movieFragmentIntervalSeconds {
            Text("\(Int(frag))s frag")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    private var phoneRecordingBanner: some View {
        RecStateBanner(
            presentation: session.presentation,
            isDimmed: isDimmed,
            unknownColor: ConsolePalette.amberText,
            combineAccessibility: false
        ) {
            PhoneTimecodeBadge(session: session)
        }
    }
}

/// Flattened single-surface camera tally card for dark-auditorium legibility.
/// Uses a clean left-edge tally accent bar, broadcast crimson for confirmed REC,
/// a live metadata pill row (format, color, interactive zoom), optical lens switcher,
/// and bottom-aligned controls.
private struct WoodstockCameraTile: View {
    let store: StageControllerStore
    let session: DJIStationSession
    var compactVertical: Bool = false
    let onInspect: () -> Void
    let isDimmed: Bool
    let isPreviewLayerCovered: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var stopGuard = StopRecordingApprovalGuard()
    @State private var confirmRestoreAP = false
    @State private var confirmRemove = false
    @State private var infoOverlayOverride: Bool?

    private var visibility: CameraCardTelemetryVisibility {
        store.kit.preferences.cardTelemetryVisibility
    }

    private var isInfoOverlayExpanded: Bool {
        infoOverlayOverride ?? visibility.defaultInfoExpanded
    }

    private var infoOverlayBinding: Binding<Bool> {
        Binding(
            get: { infoOverlayOverride ?? visibility.defaultInfoExpanded },
            set: { infoOverlayOverride = $0 }
        )
    }

    private var isInlinePreviewVisible: Bool {
        session.linkStatus.isConnected
            && store.isInlinePreviewSupported(for: session.cameraID)
            && store.isInlinePreviewEnabled(for: session.cameraID)
    }

    private var rosterStatus: CameraRosterStatus { session.presentation.rosterStatus }
    private var isRecording: Bool { rosterStatus.recordingPhase.isConfirmedRecording }
    private var isStopped: Bool { rosterStatus.recordingPhase.isConfirmedStopped }
    private var isRestoring: Bool { store.isRestoringCamera(session.cameraID) }
    private var isBusy: Bool { rosterStatus.isCommandInFlight || rosterStatus.isTestingCapabilities || isRestoring }

    private var currentStopSnapshot: StopRecordingGuardSnapshot {
        StopRecordingGuardSnapshot(
            isConfirmedRecording: isRecording,
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch,
            activeTakeID: nil
        )
    }

    private var metadataPills: CameraMetadataPillModel {
        CameraMetadataPillModel.make(
            rosterStatus: rosterStatus,
            reportedZoomFactor: session.reportedZoomFactor,
            supportedZoomStops: session.supportedZoomStops
        )
    }

    var body: some View {
        CameraCardShell(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            compactVertical: compactVertical,
            isDimmed: isDimmed,
            statusMessage: session.commandStatusMessage ?? session.lastError
        ) {
            tileHeader
        } content: {
            djiCardBody
            opticalLensRow
        }
        .stopRecordingDialog(
            cameraName: session.camera.nickname,
            approvalGuard: $stopGuard,
            currentSnapshot: currentStopSnapshot,
            liveSnapshot: {
                StopRecordingGuardSnapshot(
                    isConfirmedRecording: session.presentation.rosterStatus.recordingPhase.isConfirmedRecording,
                    connectionGeneration: session.connectionGeneration,
                    recordingEpoch: session.recordingEpoch,
                    activeTakeID: nil
                )
            }
        ) { approved in
            Task { await session.stopRecording(expectedToken: approved.token) }
        }
        .confirmationDialog(
            "Return \(session.camera.nickname) to its own Wi-Fi AP?",
            isPresented: $confirmRestoreAP,
            titleVisibility: .visible
        ) {
            Button("Restore Camera AP", role: .destructive) {
                Task { await store.restoreAccessPoint(for: session.cameraID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnects from your show Wi-Fi so DJI Mimo can connect directly. Active recording is never stopped.")
        }
        .confirmationDialog(
            "Remove \(session.camera.nickname) from show kit?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            if session.camera.bleIdentifier != nil {
                Button("Restore Camera AP & Remove", role: .destructive) {
                    Task { await store.removeCamera(session.cameraID, restoreAccessPoint: true) }
                }
            }
            Button("Remove Without AP Restore", role: .destructive) {
                Task { await store.removeCamera(session.cameraID, restoreAccessPoint: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active recording is never stopped. If Restore AP fails, the camera stays in your kit so you can retry.")
        }
    }

    private var tileHeader: some View {
        CameraCardHeader(
            presentation: session.presentation,
            isDimmed: isDimmed,
            showSecondaryRowWhenIdle: isInlinePreviewVisible || (rosterStatus.isConnected && !isRestoring)
        ) {
            CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
        } nicknameLabel: {
            CameraNicknameLabel(presentation: session.presentation, isDimmed: isDimmed)
        } wideTitleBadges: {
            djiUnverifiedBadge
        } narrowTitleBadges: {
            djiUnverifiedBadge
        } secondaryBadges: {
            EmptyView()
        } alertBadge: {
            djiAlertBadgeControl
        } primaryAction: {
            djiTitlePrimaryAction
        } secondaryControls: {
            djiInfoToggleControl
            djiInspectorControl
        } overflowMenu: {
            tileOverflowMenu
        }
    }

    @ViewBuilder
    private var djiUnverifiedBadge: some View {
        if !rosterStatus.isHardwareVerified {
            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                ConsolePill(
                    text: session.isTestingCapabilities ? "Testing…" : "Unverified",
                    useMicroBadgeFont: true,
                    microWeight: .semibold,
                    foreground: .orange,
                    fill: Color.orange.opacity(0.22),
                    horizontalPadding: 6,
                    verticalPadding: 2
                )
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(!rosterStatus.isConnected || !isStopped || isBusy)
            .accessibilityLabel("Verify \(rosterStatus.nickname) with 3 second test")
        }
    }

    @ViewBuilder
    private var djiAlertBadgeControl: some View {
        CameraCardAlertBadgeObserver(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            isDimmed: isDimmed,
            canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && visibility.hasAnyTelemetryEnabled,
            onInspect: (rosterStatus.isConnected && !isRestoring) ? onInspect : nil,
            onRevealInfoOverlay: {
                infoOverlayOverride = true
            },
            onEdit: nil
        )
    }

    @ViewBuilder
    private var djiInfoToggleControl: some View {
        if isInlinePreviewVisible {
            Button {
                infoOverlayOverride = !isInfoOverlayExpanded
            } label: {
                Image(systemName: isInfoOverlayExpanded ? "info.circle.fill" : "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        isInfoOverlayExpanded
                            ? ConsolePalette.steelHighlight
                            : Color.white.opacity(isDimmed ? 0.45 : 0.72)
                    )
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel(
                isInfoOverlayExpanded
                    ? "Hide camera info overlay for \(session.camera.nickname)"
                    : "Show camera info overlay for \(session.camera.nickname)"
            )
        }
    }

    @ViewBuilder
    private var djiInspectorControl: some View {
        if session.linkStatus.isConnected && !isRestoring {
            Button {
                onInspect()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isDimmed ? .secondary : ConsolePalette.steelHighlight)
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel("Open camera controls for \(session.camera.nickname)")
        }
    }

    private var djiTitlePrimaryAction: some View {
        CardPrimaryAction(
            cameraNickname: session.camera.nickname,
            linkStatus: session.linkStatus,
            recordingPhase: rosterStatus.recordingPhase,
            isCommandInFlight: session.isCommandInFlight,
            isStopBlockedByCommandInFlight: session.isStopBlockedByCommandInFlight,
            isShutterDisabled: session.isTestingCapabilities || isRestoring,
            connectButtonTitle: isRestoring ? "Restoring…" : "Connect",
            isConnectDisabled: isRestoring,
            isDimmed: isDimmed,
            onStartRecording: {
                Task { await session.startRecording() }
            },
            onRequestStopRecording: {
                stopGuard.arm(snapshot: currentStopSnapshot)
            },
            onCancelConnect: {
                session.disconnect()
            },
            onConnect: {
                Task { await store.connectCamera(session.cameraID) }
            }
        )
    }

    private var tileOverflowMenu: some View {
        Menu {
            Button { onInspect() } label: {
                Label("Camera Controls…", systemImage: "dial.medium")
            }
            .disabled(isRestoring)
            Button { onEdit() } label: {
                Label("Edit Name / Role / IP", systemImage: "pencil")
            }
            .disabled(isRestoring)
            if store.isInlinePreviewSupported(for: session.cameraID) {
                let isInlineOn = store.isInlinePreviewEnabled(for: session.cameraID)
                Button {
                    _ = store.toggleInlinePreview(for: session.cameraID)
                } label: {
                    Label(
                        isInlineOn ? "Hide Live Preview" : "Show Live Preview",
                        systemImage: isInlineOn ? "video.slash" : "video.fill"
                    )
                }
                .disabled(!session.linkStatus.isConnected || isRestoring)
                Button {
                    onExpandPreview()
                } label: {
                    Label("Open Large Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(!session.linkStatus.isConnected || isRestoring)
                if isInlineOn {
                    Button {
                        infoOverlayOverride = !isInfoOverlayExpanded
                    } label: {
                        Label(
                            isInfoOverlayExpanded ? "Hide Camera Info" : "Show Camera Info",
                            systemImage: isInfoOverlayExpanded ? "sidebar.right" : "info.circle"
                        )
                    }
                }
            }
            if !session.supportedZoomStops.isEmpty {
                Menu {
                    ForEach(session.supportedZoomStops, id: \.self) { factor in
                        Button {
                            Task { _ = await session.setZoom(factor: factor) }
                        } label: {
                            let label = CameraMetadataPillModel.formatZoomFactor(factor)
                            if let reported = session.reportedZoomFactor, abs(reported - factor) < 0.05 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    let zoomSummary = session.reportedZoomFactor
                        .map(CameraMetadataPillModel.formatZoomFactor) ?? "Select"
                    Label(
                        "Live Zoom (\(zoomSummary))",
                        systemImage: "plus.magnifyingglass"
                    )
                }
                .disabled(
                    !session.linkStatus.isConnected
                        || session.isZoomCommandInFlight
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
            }

            Menu {
                ForEach(store.kit.presets) { preset in
                    Button {
                        Task { _ = await session.applyPreset(preset) }
                    } label: {
                        Text("\(preset.name) (\(preset.summary))")
                    }
                }
            } label: {
                Label("Pre-Roll Preset", systemImage: "slider.horizontal.3")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                Label("Run 3 s Capability Test", systemImage: "checkmark.seal")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button { onShowWireLog() } label: {
                Label("Wire Log (\(session.commandLog.count))", systemImage: "list.bullet.rectangle")
            }

            Divider()

            if session.linkStatus.isConnected || session.linkStatus.isAttemptingConnection {
                Button { store.disconnectCamera(session.cameraID) } label: {
                    Label("Disconnect (Keeps Recording)", systemImage: "bolt.slash")
                }
            } else {
                Button { Task { await store.connectCamera(session.cameraID) } } label: {
                    Label("Connect", systemImage: "bolt.fill")
                }
                .disabled(isRestoring)
            }

            if session.camera.bleIdentifier != nil {
                Button(role: .destructive) { confirmRestoreAP = true } label: {
                    Label("Restore Camera Wi-Fi AP", systemImage: "wifi.exclamationmark")
                }
                .disabled(isRestoring)
            }
            Button(role: .destructive) { confirmRemove = true } label: {
                Label("Remove from Kit", systemImage: "trash")
            }
            .disabled(isRestoring)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(session.camera.nickname)")
    }

    @ViewBuilder
    private var djiCardBody: some View {
        if isInlinePreviewVisible {
            CameraCardPreviewWithInfoOverlay(
                cameraNickname: session.camera.nickname,
                isInfoExpanded: infoOverlayBinding,
                hasAnyTelemetryEnabled: visibility.hasAnyTelemetryEnabled,
                isDimmed: isDimmed
            ) {
                InlineDJICameraPreviewSection(
                    store: store,
                    session: session,
                    isDimmed: isDimmed,
                    isCoveredByModal: isPreviewLayerCovered,
                    showToggleBar: false,
                    showCodecBadge: visibility.showFormatAndZoom,
                    onExpand: onExpandPreview
                )
            } infoContent: {
                stageBox
            }
        } else {
            VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
                stageBox
                if session.linkStatus.isConnected && store.isInlinePreviewSupported(for: session.cameraID) {
                    Button {
                        _ = store.setInlinePreviewEnabled(true, for: session.cameraID)
                    } label: {
                        Label("Show Live Preview", systemImage: "video.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private var stageBox: some View {
        let fwStatus = store.firmwareStatus(for: session)
        let fwChanged = store.hasFirmwareChangedSinceTest(for: session)
        let showFirmware = visibility.showFirmwareBadge && (!isDimmed || fwChanged) && fwStatus != .unknown
        let showFormatPills = visibility.showFormatAndZoom && !metadataPills.isEmpty
        let showWifi = visibility.showIPAddress || visibility.showWiFiPerformance

        return VStack(alignment: .leading, spacing: compactVertical ? 5 : 9) {
            if visibility.showRecordingBanner {
                recordingBanner
            }

            if showFormatPills || showFirmware {
                metadataAndFirmwareRow(
                    pills: showFormatPills ? metadataPills : CameraMetadataPillModel(
                        formatLabel: nil,
                        colorLabel: nil,
                        zoomLabel: nil,
                        zoomStops: []
                    ),
                    fwStatus: showFirmware ? fwStatus : .unknown,
                    fwChanged: fwChanged
                )
            }

            // Live Wi-Fi connection health & speed row (isolated leaf; handles Dim Mode internally)
            if showWifi {
                CameraLinkStatusView(
                    presentation: session.presentation,
                    kind: .dji,
                    showIP: visibility.showIPAddress,
                    showPerf: visibility.showWiFiPerformance,
                    isDimmed: isDimmed
                )
            }

            // Isolated battery, ETA, and storage/remaining record time row
            if visibility.showBatteryAndStorage {
                DJIBatteryStorageStripView(
                    presentation: session.presentation,
                    preferences: store.kit.preferences
                )
            }

            // Isolated stereo audio level meters (zero re-render cost on parent tile)
            if visibility.showAudioLevels {
                AudioMeterBar(session: session, dimmed: isDimmed)
            }
        }
    }

    @ViewBuilder
    private var opticalLensRow: some View {
        let lensAndZoom = session.featureProfile.lensAndZoom
        if lensAndZoom.hasSelectableStops {
            OpticalLensPillBar(
                cameraName: session.camera.nickname,
                lensAndZoom: lensAndZoom,
                currentZoomFactor: session.currentZoomFactor,
                hasReportedZoomFactor: session.hasReportedZoomFactor,
                pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                isZoomBusy: session.isZoomCommandInFlight,
                isInteractive: session.linkStatus.isConnected
                    && !session.isInPlaybackMode
                    && !session.isPlaybackExitUncertain,
                showCameraLabel: false,
                showRestrictionCaption: true,
                isDimmed: isDimmed,
                onSelect: { stop in
                    Task { _ = await session.selectZoomStop(stop) }
                }
            )
        }
    }

    private var recordingBanner: some View {
        RecStateBanner(
            presentation: session.presentation,
            isDimmed: isDimmed,
            unknownColor: AuditoriumPalette.amberTally,
            combineAccessibility: true
        ) {
            TimecodeBadge(session: session)
        }
    }

    /// Scannable live metadata pill row (e.g., `4K30 · D-Log M · 1.0x`) paired with the
    /// right-aligned firmware badge so narrow 45% columns keep firmware on a single crisp line.
    /// Zoom pill is strictly gated by `DJICaptureCapabilityProfile` (`session.supportedZoomStops`):
    /// tapping cycles to the next supported zoom stop and long-pressing opens the full stop picker,
    /// without disrupting active recording.
    private func metadataAndFirmwareRow(
        pills: CameraMetadataPillModel,
        fwStatus: FirmwareStatus,
        fwChanged: Bool
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                metadataPillCluster(pills: pills)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 4) {
                if !pills.isEmpty {
                    metadataPillCluster(pills: pills)
                }
                firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
            }
        }
    }

    private func metadataPillCluster(pills: CameraMetadataPillModel) -> some View {
        HStack(spacing: 5) {
            if let format = pills.formatLabel {
                Text(format)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .consoleSingleLinePill()
                    .foregroundStyle(Color(white: 0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
            }

            if let color = pills.colorLabel {
                Text(color)
                    .font(.caption2.weight(.medium))
                    .consoleSingleLinePill()
                    .foregroundStyle(Color(white: 0.78))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
            }

            if pills.canCycleZoom, let zoom = pills.zoomLabel {
                Menu {
                    ForEach(pills.zoomStops, id: \.self) { stop in
                        Button {
                            Task { _ = await session.setZoom(factor: stop) }
                        } label: {
                            let label = CameraMetadataPillModel.formatZoomFactor(stop)
                            if let reported = session.reportedZoomFactor, abs(reported - stop) < 0.05 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    zoomPillLabel(text: zoom)
                } primaryAction: {
                    guard let reported = session.reportedZoomFactor,
                          let nextStop = CameraMetadataPillModel.nextZoomStop(
                              current: reported,
                              supportedStops: pills.zoomStops,
                              lastAcceptedRequest: session.lastAcceptedZoomRequest
                          )
                    else { return }
                    Task { _ = await session.setZoom(factor: nextStop) }
                }
                .disabled(
                    session.isZoomCommandInFlight
                        || !session.linkStatus.isConnected
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
                .accessibilityLabel(
                    "Zoom \(zoom) on \(session.camera.nickname). Tap to cycle supported zoom stops or press and hold to choose."
                )
            } else if pills.isZoomInteractive {
                // Zoom-capable camera connected without fresh zoom feedback yet: open stop picker
                // directly rather than cycling blindly from an unreported or stale factor.
                Menu {
                    ForEach(pills.zoomStops, id: \.self) { stop in
                        Button {
                            Task { _ = await session.setZoom(factor: stop) }
                        } label: {
                            Text(CameraMetadataPillModel.formatZoomFactor(stop))
                        }
                    }
                } label: {
                    zoomPillLabel(text: "Zoom")
                }
                .disabled(
                    session.isZoomCommandInFlight
                        || !session.linkStatus.isConnected
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
                .accessibilityLabel(
                    "Choose zoom stop on \(session.camera.nickname). Live zoom factor not yet reported."
                )
            }
        }
    }

    private func zoomPillLabel(text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "plus.magnifyingglass")
                .consoleMicroBadgeFont(.semibold)
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
        }
        .foregroundStyle(ConsolePalette.steelHighlight)
        .padding(.horizontal, 10)
        .frame(minWidth: 44, minHeight: 32)
        .background(AuditoriumPalette.zoomPillSurface, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(AuditoriumPalette.zoomPillBorder, lineWidth: 0.75)
        )
        .consoleAccessibleHitTarget()
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
    }

    @ViewBuilder
    private func firmwareBadge(status: FirmwareStatus, changedSinceTest: Bool) -> some View {
        let driftSuffix = changedSinceTest ? " · Re-test" : ""
        switch status {
        case .unknown:
            EmptyView()
        case .unlisted(let reported):
            Text("FW \(reported)\(driftSuffix)")
                .font(.caption2.monospaced().weight(changedSinceTest ? .semibold : .regular))
                .foregroundStyle(changedSinceTest ? .orange : .secondary)
                .lineLimit(1)
        case .current(let reported):
            Text("FW \(reported)\(changedSinceTest ? driftSuffix : " ✓")")
                .font(.caption2.monospaced().weight(changedSinceTest ? .semibold : .regular))
                .foregroundStyle(changedSinceTest ? .orange : .secondary)
                .lineLimit(1)
        case .downlevel(let reported, let latest):
            Text("FW \(reported) ↓\(driftSuffix)")
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .accessibilityLabel(
                    changedSinceTest
                        ? "Firmware \(reported), update available \(latest), changed since last test"
                        : "Firmware \(reported), update available \(latest)"
                )
        }
    }
}

/// Isolated camera nickname leaf observing `rosterStatus.nickname` and `battery.isCharging` for
/// VoiceOver charging announcement without invalidating parent tiles on power-plug changes.
private struct CameraNicknameLabel: View {
    let presentation: CameraPresentationState
    let isDimmed: Bool

    var body: some View {
        let status = presentation.rosterStatus
        let isChargingConnected = status.isConnected && presentation.battery.isCharging == true
        Text(status.nickname)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityLabel(
                isChargingConnected
                    ? "\(status.nickname), charging"
                    : status.nickname
            )
    }
}

/// Isolated Phone Camera Node battery, storage, thermal, and OS readout leaf.
private struct PhoneBatteryStorageStripView: View {
    let session: PhoneCameraSession
    let preferences: ControllerPreferences
    let showBatteryAndStorage: Bool
    let showFirmwareBadge: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                metrics
                Spacer(minLength: 4)
                osVersion
            }
            VStack(alignment: .leading, spacing: 3) {
                metrics
                osVersion
            }
        }
    }

    @ViewBuilder
    private var metrics: some View {
        let battery = session.presentation.battery
        let storage = session.presentation.storage
        HStack(spacing: 8) {
            if showBatteryAndStorage {
                BatteryPill(
                    battery: battery,
                    preferences: preferences,
                    includeVoltageAndETA: false,
                    showLowBadge: true,
                    font: .caption.monospacedDigit()
                )
                StoragePill(
                    storage: storage,
                    font: .caption.monospacedDigit(),
                    showUsedBar: true
                )
            }
            if let thermal = session.thermalState, thermal >= .serious {
                Label(thermal == .critical ? "Hot" : "Warm", systemImage: "thermometer.high")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(thermal == .critical ? .red : .orange)
                    .consoleSingleLinePill()
            }
        }
    }

    @ViewBuilder
    private var osVersion: some View {
        if showFirmwareBadge, let os = session.presentation.rosterStatus.firmware {
            Text(os)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolated DJI battery, ETA, and storage strip observing ONLY `presentation.battery` and
/// `presentation.storage` so power/storage updates never invalidate the parent camera tile.
private struct DJIBatteryStorageStripView: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                BatteryPill(
                    battery: presentation.battery,
                    preferences: preferences,
                    includeVoltageAndETA: true,
                    showLowBadge: true,
                    font: .caption2.monospacedDigit()
                )
                .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 6)
                StoragePill(
                    storage: presentation.storage,
                    font: .caption2.monospacedDigit(),
                    showUsedBar: true
                )
                .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 3) {
                BatteryPill(
                    battery: presentation.battery,
                    preferences: preferences,
                    includeVoltageAndETA: true,
                    showLowBadge: true,
                    font: .caption2.monospacedDigit()
                )
                StoragePill(
                    storage: presentation.storage,
                    font: .caption2.monospacedDigit(),
                    showUsedBar: true
                )
            }
        }
    }
}

/// Isolates high-frequency phone timecode observation so 30 fps timecode updates never re-evaluate
/// `WoodstockPhoneCameraTile` on A12 iPads.
private struct PhoneTimecodeBadge: View {
    let session: PhoneCameraSession

    var body: some View {
        if let tc = session.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolates high-frequency timecode observation to this tiny view so 30 fps timecode changes
/// never re-evaluate the rest of `WoodstockCameraTile` on the A12 iPad mini 5.
private struct TimecodeBadge: View {
    let session: DJIStationSession

    var body: some View {
        if let tc = session.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolates 10–30 Hz stereo audio level observation so meter updates never invalidate parent tiles.
private struct AudioMeterBar: View {
    let session: DJIStationSession
    var dimmed: Bool = false

    private func normalizedLevel(_ dbfs: Double) -> CGFloat {
        guard dbfs.isFinite else { return 0 }
        // Map -60 dBFS...0 dBFS into 0.0...1.0
        let clamped = min(max(dbfs, -60.0), 0.0)
        return CGFloat((clamped + 60.0) / 60.0)
    }

    private func barColor(_ dbfs: Double) -> Color {
        if dbfs >= -3.0 { return .red }
        if dbfs >= -12.0 { return .orange }
        return .green.opacity(0.85)
    }

    @State private var throttledA11yLabel = "Audio meter silent"
    @State private var lastA11yUpdate: Date?
    @State private var lastA11yClipping = false
    @State private var trailingA11yTask: Task<Void, Never>?

    private func peakSummary(from levels: AudioChannelLevel) -> (peak: Double?, isClipping: Bool) {
        let candidates = [levels.leftPeakDBFS, levels.rightPeakDBFS, levels.leftDBFS, levels.rightDBFS]
            .compactMap { $0 }
            .filter(\.isFinite)
        let peak = candidates.max()
        let isClipping = (peak ?? -.infinity) >= -1.0
        return (peak, isClipping)
    }

    var body: some View {
        if let levels = session.audioLevels,
            levels.leftDBFS != nil || levels.rightDBFS != nil
        {
            let summary = peakSummary(from: levels)
            VStack(spacing: 2) {
                if let left = levels.leftDBFS {
                    meterChannel(label: "L", dbfs: left, peakDBFS: levels.leftPeakDBFS)
                }
                if let right = levels.rightDBFS {
                    meterChannel(label: "R", dbfs: right, peakDBFS: levels.rightPeakDBFS)
                }
            }
            .opacity(dimmed ? 0.45 : 1.0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio meter")
            .accessibilityValue(throttledA11yLabel)
            .onAppear {
                trailingA11yTask?.cancel()
                trailingA11yTask = nil
                throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                    peakDBFS: summary.peak,
                    isClipping: summary.isClipping
                )
                lastA11yUpdate = Date()
                lastA11yClipping = summary.isClipping
            }
            .onChange(of: levels) { _, nextLevels in
                let next = peakSummary(from: nextLevels)
                let now = Date()
                let minInterval: TimeInterval = 0.75
                if AudioMeterAccessibilityFormatter.shouldAnnounceUpdate(
                    previousTimestamp: lastA11yUpdate,
                    now: now,
                    wasClipping: lastA11yClipping,
                    isClipping: next.isClipping,
                    minInterval: minInterval
                ) {
                    trailingA11yTask?.cancel()
                    trailingA11yTask = nil
                    throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                        peakDBFS: next.peak,
                        isClipping: next.isClipping
                    )
                    lastA11yUpdate = now
                    lastA11yClipping = next.isClipping
                } else {
                    let elapsed = lastA11yUpdate.map { now.timeIntervalSince($0) } ?? 0
                    let remaining = max(0.05, minInterval - elapsed)
                    trailingA11yTask?.cancel()
                    trailingA11yTask = Task {
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                                peakDBFS: next.peak,
                                isClipping: next.isClipping
                            )
                            lastA11yUpdate = Date()
                            lastA11yClipping = next.isClipping
                            trailingA11yTask = nil
                        }
                    }
                }
            }
            .onDisappear {
                trailingA11yTask?.cancel()
                trailingA11yTask = nil
            }
        }
    }

    private func meterChannel(label: String, dbfs: Double, peakDBFS: Double?) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .consoleMicroBadgeFont(.bold, design: .monospaced)
                .foregroundStyle(.secondary)
                .frame(width: 10, alignment: .leading)
            GeometryReader { geo in
                let width = geo.size.width
                let levelWidth = max(2, width * normalizedLevel(dbfs))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(barColor(dbfs))
                        .frame(width: levelWidth)
                    if let peakDBFS, peakDBFS.isFinite, peakDBFS > -59.5 {
                        let peakX = min(max(0, width * normalizedLevel(peakDBFS) - 2), max(0, width - 2))
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(barColor(peakDBFS))
                            .frame(width: 2, height: 5)
                            .offset(x: peakX)
                    }
                }
            }
            .frame(height: 5)
        }
    }
}

private struct CameraBrandBadge: View {
    let family: CameraFamily
    let modelName: String
    var dimmed: Bool = false

    private enum FormFactor {
        case pocketGimbal
        case actionBox
        case nanoPill
        case spherical360
        case phone
        case audioRecorder
    }

    private var formFactor: FormFactor {
        let lower = modelName.lowercased()
        switch family {
        case .djiStation, .djiBluetooth:
            if lower.contains("action") { return .actionBox }
            if lower.contains("nano") { return .nanoPill }
            return .pocketGimbal
        case .insta360GPSRemote, .insta360Bluetooth:
            return .spherical360
        case .insta360Luna:
            return .pocketGimbal
        case .iPhoneCamera:
            return .phone
        case .zoomBTA1:
            return .audioRecorder
        }
    }

    var body: some View {
        let (label, tint): (String, Color) = switch family {
        case .djiStation, .djiBluetooth:
            ("DJI", .cyan)
        case .insta360GPSRemote, .insta360Bluetooth, .insta360Luna:
            ("360", .yellow)
        case .iPhoneCamera:
            ("iOS", .mint)
        case .zoomBTA1:
            ("ZOOM", .orange)
        }
        return VStack(spacing: 2) {
            CameraFormFactorGlyph(formFactor: formFactor)
                .frame(width: 16, height: 14)
            Text(label)
                .consoleMicroBadgeFont(.black, design: .rounded)
                .consoleSingleLinePill()
                .tracking(0.6)
        }
        .foregroundStyle(tint)
        .frame(width: 38, height: 38)
        .background(tint.opacity(dimmed ? 0.08 : 0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tint.opacity(dimmed ? 0.22 : 0.38), lineWidth: 1)
        )
        .opacity(dimmed ? 0.42 : 1.0)
        .accessibilityLabel("\(label) \(modelName)")
    }

    private struct CameraFormFactorGlyph: View {
        let formFactor: FormFactor

        var body: some View {
            switch formFactor {
            case .pocketGimbal:
                // Original miniature handheld gimbal camera silhouette (head + neck + grip).
                VStack(spacing: 1) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 2.5)
                            .strokeBorder(lineWidth: 1.4)
                            .frame(width: 10, height: 6)
                        Circle()
                            .frame(width: 3, height: 3)
                    }
                    RoundedRectangle(cornerRadius: 1.5)
                        .frame(width: 5, height: 6.5)
                }
            case .actionBox:
                // Original compact action-cam body silhouette with offset lens ring.
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 15, height: 11)
                    HStack(spacing: 2) {
                        Circle()
                            .strokeBorder(lineWidth: 1.4)
                            .frame(width: 6, height: 6)
                        RoundedRectangle(cornerRadius: 1)
                            .frame(width: 3.5, height: 4.5)
                    }
                }
            case .nanoPill:
                // Original compact thumb-camera pill silhouette with center lens.
                ZStack {
                    Capsule()
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 15, height: 9)
                    Circle()
                        .frame(width: 4, height: 4)
                }
            case .spherical360:
                // Original vertical dual-lens 360 camera silhouette.
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 9, height: 14)
                    Circle()
                        .frame(width: 4, height: 4)
                        .offset(y: -2.5)
                }
            case .phone:
                Image(systemName: "iphone")
                    .font(.caption.weight(.semibold))
            case .audioRecorder:
                Image(systemName: "mic.fill")
                    .font(.caption.weight(.semibold))
            }
        }
    }
}

