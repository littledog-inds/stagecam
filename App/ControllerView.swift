import StageCamKit
import SwiftUI

/// Dark-auditorium broadcast palette tuned for low-glare night vision (backed by Display P3 `ConsolePalette`).
private enum AuditoriumPalette {
    static let cardSurface = ConsolePalette.cardSurface
    static let crimsonTally = ConsolePalette.crimsonTally
    static let crimsonBorder = ConsolePalette.crimsonBorder
    static let crimsonFillTint = ConsolePalette.crimsonSurfaceWash
    static let crimsonBadge = ConsolePalette.crimsonBadge
    static let crimsonTransportTint = ConsolePalette.crimsonTally
    static let amberTally = ConsolePalette.amberWarning
    static let slateTally = Color(white: 0.42)
    static let offlineTally = Color(white: 0.22)
    static let timerText = Color(white: 0.96)
    static let pillSurface = Color.white.opacity(0.08)
    static let zoomPillSurface = ConsolePalette.steelInteractive.opacity(0.22)
    static let zoomPillBorder = ConsolePalette.steelHighlight.opacity(0.45)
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
    private enum PendingPreferencesSheet {
        case showNetwork
        case bringToCurrentWiFi
    }

    private enum PendingPostWoodstockDestination {
        case activityLog
        case preferences
    }

    private struct BatteryHapticEvent: Equatable {
        let id: Int
        let isCritical: Bool
    }

    @State private var showingNetworkSheet = false
    @State private var showingBringToCurrentWiFiSheet = false
    @State private var pendingPreferencesSheet: PendingPreferencesSheet?
    @State private var pendingPostWoodstockDestination: PendingPostWoodstockDestination?
    @State private var showingPreferencesSheet: Bool
    @State private var showingWoodstockMosaic: Bool
    @State private var showingAddCameraSheet = false
    @State private var showingMediaOffloadSheet = false
    @State private var showingDirectSoftAPSheet = false
    @State private var showingLiveDirectorSheet = false
    @State private var showingPreShowChecklistSheet = false
    @State private var showingVenueSoundCheckSheet = false
    @State private var showingAboutSheet = false
    @State private var showingActivityLogPage = false
    @State private var confirmResetShowKit = false
    @State private var confirmResetMixedFPSOverride = false
    @State private var editingCamera: KitCamera?
    @State private var inspectorSession: DJIStationSession?
    @State private var wireLogTarget: WireLogTarget?
    @State private var expandedPreviewTarget: ExpandedCameraPreviewTarget?
    @State private var batteryHapticEvent: BatteryHapticEvent?
    @State private var batteryHapticCounter = 0
    @State private var showingBatteryAlertPopover = false
    @State private var showingStorageAlertPopover = false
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
        self._showingPreferencesSheet = State(initialValue: initiallyPresentPreferences)
        self._showingWoodstockMosaic = State(initialValue: initiallyPresentWoodstock)
        self.demoMode = demoMode
    }

    private var isCompactWidth: Bool {
        horizontalSizeClass != .regular
    }

    private var gridColumnCount: Int {
        ControllerLayoutMetrics.gridColumnCount(
            viewportWidth: mosaicViewportSize.width,
            isCompactWidth: isCompactWidth,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            layoutPreference: store.kit.preferences.controlsLayout,
            sessionCount: store.allOrderedSessions.count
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
            sessionCount: store.allOrderedSessions.count
        )
    }

    private var isDimmed: Bool {
        store.isAuditoriumDimActive
    }

    private var recordingCount: Int {
        store.allOrderedSessions.filter { $0.telemetry.recording.isConfirmedRecording }.count
    }

    private var connectedCount: Int {
        store.allOrderedSessions.filter { $0.linkStatus.isConnected }.count
    }

    private var cameraAlertSnapshots: [CameraAlertSnapshot] {
        store.cameraAlertSnapshots
    }

    private var batteryAlertItems: [CameraBatteryAlertItem] {
        CameraAlertSummaryFormatter.batteryAlertItems(from: cameraAlertSnapshots)
    }

    private var storageAlertItems: [CameraStorageAlertItem] {
        CameraAlertSummaryFormatter.storageAlertItems(from: cameraAlertSnapshots)
    }

    private var batteryChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatBatteryChip(batteryAlertItems)
    }

    private var storageChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatStorageChip(storageAlertItems)
    }

    private var criticalBatteryBannerMessage: String? {
        CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: batteryAlertItems)
    }

    private var criticalStorageBannerMessage: String? {
        CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: storageAlertItems)
    }

    private func djiSession(for cameraID: UUID) -> DJIStationSession? {
        for session in store.allOrderedSessions {
            if case .dji(let dji) = session, dji.cameraID == cameraID {
                return dji
            }
        }
        return nil
    }

    private func managedSession(for cameraID: UUID) -> ManagedCameraSession? {
        store.allOrderedSessions.first { $0.cameraID == cameraID }
    }

    private func canDirectlyInspectCamera(_ cameraID: UUID) -> Bool {
        djiSession(for: cameraID) != nil && !store.isRestoringCamera(cameraID)
    }

    private func handleTopBarBatteryChipTap() {
        if batteryAlertItems.count == 1,
           let only = batteryAlertItems.first,
           canDirectlyInspectCamera(only.cameraID),
           let dji = djiSession(for: only.cameraID)
        {
            inspectorSession = dji
        } else {
            showingBatteryAlertPopover = true
        }
    }

    private func handleTopBarStorageChipTap() {
        if storageAlertItems.count == 1,
           let only = storageAlertItems.first,
           canDirectlyInspectCamera(only.cameraID),
           let dji = djiSession(for: only.cameraID)
        {
            inspectorSession = dji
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

    private func openCameraFromAlertPopover(_ cameraID: UUID) {
        guard !store.isRestoringCamera(cameraID) else { return }
        showingBatteryAlertPopover = false
        showingStorageAlertPopover = false
        guard let managed = managedSession(for: cameraID) else { return }
        switch managed {
        case .dji(let dji):
            inspectorSession = dji
        case .phone(let phone):
            if phone.linkStatus.isConnected && store.isInlinePreviewSupported(for: phone.cameraID) {
                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: phone.cameraID)
            } else {
                editingCamera = phone.camera
            }
        }
    }

    private func alertPopoverActionMeta(for cameraID: UUID) -> (title: String, icon: String, disabled: Bool) {
        if store.isRestoringCamera(cameraID) {
            return ("Restoring…", "wifi.exclamationmark", true)
        }
        if djiSession(for: cameraID) != nil {
            return ("Inspect", "slider.horizontal.3", false)
        }
        if let managed = managedSession(for: cameraID),
           managed.linkStatus.isConnected,
           store.isInlinePreviewSupported(for: cameraID)
        {
            return ("Preview", "video.fill", false)
        }
        return ("Edit", "pencil", false)
    }

    private var batteryPopoverItems: [CameraAlertPopoverItem] {
        batteryAlertItems.map { item in
            let meta = alertPopoverActionMeta(for: item.cameraID)
            return CameraAlertPopoverItem(
                id: item.cameraID,
                nickname: item.nickname,
                role: item.role,
                severity: item.severity,
                severityTitle: item.severityTitle,
                reading: item.detailReadingLabel,
                actionTitle: meta.title,
                actionIcon: meta.icon,
                isActionDisabled: meta.disabled,
                onAction: { openCameraFromAlertPopover(item.cameraID) }
            )
        }
    }

    private var storagePopoverItems: [CameraAlertPopoverItem] {
        storageAlertItems.map { item in
            let meta = alertPopoverActionMeta(for: item.cameraID)
            return CameraAlertPopoverItem(
                id: item.cameraID,
                nickname: item.nickname,
                role: item.role,
                severity: item.severity,
                severityTitle: item.severityTitle,
                reading: item.detailReadingLabel,
                actionTitle: meta.title,
                actionIcon: meta.icon,
                isActionDisabled: meta.disabled,
                onAction: { openCameraFromAlertPopover(item.cameraID) }
            )
        }
    }

    private var displayNetworkName: String {
        ControllerLayoutMetrics.displayNetworkName(rawSSID: store.kit.showNetworkSSID)
    }

    private var hasBlockingModalSheet: Bool {
        showingNetworkSheet
            || showingBringToCurrentWiFiSheet
            || showingPreferencesSheet
            || showingAddCameraSheet
            || showingMediaOffloadSheet
            || showingDirectSoftAPSheet
            || showingLiveDirectorSheet
            || showingPreShowChecklistSheet
            || showingVenueSoundCheckSheet
            || showingAboutSheet
            || editingCamera != nil
            || inspectorSession != nil
            || wireLogTarget != nil
            || expandedPreviewTarget != nil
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
            guard !store.allOrderedSessions.isEmpty else { return }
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
                showingPreferencesSheet = true
            }
        }
    }

    private var isStopAllDialogPresented: Binding<Bool> {
        Binding(
            get: { !showingWoodstockMosaic && store.shouldPresentStopAllDialog(for: .controller) },
            set: { presented in
                if !presented && !showingWoodstockMosaic && store.shouldPresentStopAllDialog(for: .controller) {
                    store.cancelStopAll(for: .controller)
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 8) {
                    compactTopBar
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
                    if let batteryWarning = criticalBatteryBannerMessage {
                        criticalAlertBanner(
                            batteryWarning,
                            systemImage: "battery.25",
                            tint: ConsolePalette.crimsonBadge
                        )
                    }
                    if let storageWarning = criticalStorageBannerMessage {
                        let hasFull = storageAlertItems.contains { $0.level == .full }
                        criticalAlertBanner(
                            storageWarning,
                            systemImage: hasFull ? "internaldrive.fill" : "internaldrive",
                            tint: ConsolePalette.crimsonBadge
                        )
                    }
                    priorityNonCriticalBanner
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

                    if store.allOrderedSessions.isEmpty {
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
                            globalTransportBar
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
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
                    showingPreferencesSheet = true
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
            .sheet(isPresented: $showingNetworkSheet, onDismiss: { store.refreshLocalStationIP() }) {
                ShowNetworkSheet(store: store)
            }
            .sheet(isPresented: $showingBringToCurrentWiFiSheet, onDismiss: { store.refreshLocalStationIP() }) {
                BringToCurrentWiFiSheet(store: store)
            }
            .sheet(isPresented: $showingPreferencesSheet, onDismiss: {
                guard let destination = pendingPreferencesSheet else { return }
                pendingPreferencesSheet = nil
                switch destination {
                case .showNetwork:
                    showingNetworkSheet = true
                case .bringToCurrentWiFi:
                    showingBringToCurrentWiFiSheet = true
                }
            }) {
                PreferencesView(
                    store: store,
                    roleOverride: roleOverride,
                    onRoleOverrideChanged: onRoleOverrideChanged,
                    onOpenShowNetwork: {
                        pendingPreferencesSheet = .showNetwork
                    },
                    onOpenBringToCurrentWiFi: {
                        pendingPreferencesSheet = .bringToCurrentWiFi
                    }
                )
            }
            .sheet(isPresented: $showingMediaOffloadSheet) {
                MediaOffloadView(store: store)
            }
            .sheet(isPresented: $showingDirectSoftAPSheet) {
                DirectSoftAPSheet(
                    store: store,
                    onOpenMediaOffload: {
                        showingDirectSoftAPSheet = false
                        showingMediaOffloadSheet = true
                    }
                )
            }
            .sheet(isPresented: $showingLiveDirectorSheet) {
                LiveDirectorSheet(
                    store: store,
                    onOpenWoodstockDirector: {
                        showingWoodstockMosaic = true
                    }
                )
            }
            .sheet(isPresented: $showingPreShowChecklistSheet) {
                NavigationStack {
                    PreShowChecklistView(store: store)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showingPreShowChecklistSheet = false }
                            }
                        }
                }
                .preferredColorScheme(.dark)
            }
            .sheet(isPresented: $showingVenueSoundCheckSheet) {
                VenueSoundCheckView(store: store)
            }
            .sheet(isPresented: $showingAddCameraSheet, onDismiss: { store.refreshLocalStationIP() }) {
                AddCameraSheet(store: store)
            }
            .sheet(isPresented: $showingAboutSheet) {
                AboutSheetView(
                    info: StageCamAboutInfo.current(
                        firmwareCatalogDate: store.firmwareCatalog.catalogDate
                    )
                )
            }
            .navigationDestination(isPresented: $showingActivityLogPage) {
                ActivityLogView(store: store)
            }
            .sheet(item: $editingCamera) { camera in
                EditCameraSheet(store: store, camera: camera)
            }
            .sheet(item: $inspectorSession) { session in
                CameraInspectorView(store: store, session: session)
            }
            .sheet(item: $wireLogTarget) { target in
                WireLogSheet(target: target)
            }
            .confirmationDialog(
                stopAllDialogTitle,
                isPresented: isStopAllDialogPresented,
                titleVisibility: .visible
            ) {
                Button(stopAllConfirmButtonTitle, role: .destructive) {
                    // Capture synchronously before SwiftUI dismisses the dialog and clears `pendingStopAllPlan`.
                    let approvedPlan = store.pendingStopAllPlan
                    Task { await store.confirmStopAll(approvedPlan) }
                }
                Button("Keep Recording", role: .cancel) {
                    store.cancelStopAll(for: .controller)
                }
            } message: {
                Text(stopAllDialogMessage)
            }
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
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                store.applyThermalLevel(.current)
            }
            .onChange(of: store.latestCameraAlertHapticEvent) { _, _ in
                guard let event = store.consumePendingCameraAlertHapticEvent(),
                      store.kit.preferences.lowBatteryHapticEnabled
                else { return }
                batteryHapticCounter &+= 1
                batteryHapticEvent = BatteryHapticEvent(
                    id: batteryHapticCounter,
                    isCritical: event.isCritical
                )
            }
            .onChange(of: batteryAlertItems.isEmpty) { _, isEmpty in
                if isEmpty { showingBatteryAlertPopover = false }
            }
            .onChange(of: storageAlertItems.isEmpty) { _, isEmpty in
                if isEmpty { showingStorageAlertPopover = false }
            }
            .sensoryFeedback(trigger: batteryHapticEvent) { _, next in
                guard let next else { return nil }
                return next.isCritical ? .error : .warning
            }
        }
        .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
        .environment(\.consoleAuditoriumDimActive, isDimmed)
        .preferredColorScheme(.dark)
    }

    private var stopAllDialogTitle: String {
        let count = store.pendingStopAllPlan?.targetCameraIDs.count ?? 0
        return String(AttributedString(localized: "Stop recording on ^[\(count) camera](inflect: true)?").characters)
    }

    private var stopAllConfirmButtonTitle: String {
        let count = store.pendingStopAllPlan?.targetCameraIDs.count ?? 0
        return String(AttributedString(localized: "Stop ^[\(count) Camera](inflect: true)").characters)
    }

    private var stopAllDialogMessage: String {
        guard let plan = store.pendingStopAllPlan else { return "" }
        var lines: [String] = ["Will stop: \(plan.targetNames.joined(separator: ", "))."]
        if !plan.exclusions.isEmpty {
            let skipped = plan.exclusions.map { "\($0.nickname) (\($0.reason))" }.joined(separator: "; ")
            lines.append("Skipped: \(skipped).")
        }
        return lines.joined(separator: " ")
    }

    @ViewBuilder
    private func showKitLockedBanner(_ errorText: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Saved Show Kit Locked")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
            }
            Text(errorText)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(3)
            Text("Saving is paused to protect show-kit.json. Retry loading or explicitly reset to a blank kit.")
                .font(.caption2)
                .foregroundStyle(.secondary)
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
        .padding(10)
        .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var pendingTakeSaveBanner: some View {
        let isGPSBlock = !store.gpsCleanupBlockedTakeIDs.isEmpty
        let title = isGPSBlock
            ? "Take GPS Cleanup Required (Export Blocked)"
            : "Take Sidecar Save Failed"
        let detail = store.gpsCleanupError
            ?? store.takeSidecarSaveError
            ?? "One or more take sidecar files could not be written to disk."
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: isGPSBlock ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isGPSBlock ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isGPSBlock ? .red : .orange)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
            }
            Spacer(minLength: 4)
            Button {
                _ = store.retryFailedTakeSaves()
            } label: {
                Text(isGPSBlock ? "Retry Cleanup" : "Retry Save")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(isGPSBlock ? .red : .orange)
        }
        .padding(10)
        .background((isGPSBlock ? Color.red : Color.orange).opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder((isGPSBlock ? Color.red : Color.orange).opacity(0.55), lineWidth: 1)
        )
    }

    @ToolbarContentBuilder
    private var controllerToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Button {
                    showingNetworkSheet = true
                } label: {
                    Label("Show Wi-Fi (\(displayNetworkName))", systemImage: "wifi")
                }

                Button {
                    showingBringToCurrentWiFiSheet = true
                } label: {
                    Label("Bring All Cameras to Current Wi-Fi", systemImage: "wifi.circle.fill")
                }

                Button {
                    showingDirectSoftAPSheet = true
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
                    showingAddCameraSheet = true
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
                        showingPreShowChecklistSheet = true
                    } label: {
                        Label("Pre-Show Checklist & LTC", systemImage: "checklist")
                    }

                    Button {
                        showingVenueSoundCheckSheet = true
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
                        showingLiveDirectorSheet = true
                    } label: {
                        Label("Timecode Jam & Director", systemImage: "clock.arrow.2.circlepath")
                    }
                    .disabled(store.orderedSessions.isEmpty)

                    Button {
                        showingMediaOffloadSheet = true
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
                    showingPreferencesSheet = true
                } label: {
                    Label("Preferences", systemImage: "gearshape")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Preferences")
            }

            ToolbarSpacer(.fixed, placement: .topBarTrailing)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddCameraSheet = true
                } label: {
                    Label("Add Camera", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add Camera")
            }
        }
    }

    private var standardControlsGrid: some View {
        let sessions = store.allOrderedSessions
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
                WoodstockManagedCameraTile(
                    store: store,
                    commandRouter: commandRouter,
                    managed: managed,
                    compactVertical: compactVertical,
                    onInspectDJI: { inspectorSession = $0 },
                    isDimmed: isDimmed,
                    isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == managed.cameraID,
                    onExpandPreview: {
                        expandedPreviewTarget = ExpandedCameraPreviewTarget(id: managed.cameraID)
                    },
                    onEdit: { editingCamera = managed.camera },
                    onShowWireLog: {
                        wireLogTarget = WireLogTarget(
                            id: managed.cameraID,
                            nickname: managed.camera.nickname,
                            entries: managed.commandLog
                        )
                    }
                )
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
            .frame(minHeight: 44)
            .contentShape(Rectangle())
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
                    showingLiveDirectorSheet = true
                } label: {
                    compactUtilityChip(title: "Director", systemImage: "clock.arrow.2.circlepath")
                }
                .buttonStyle(.plain)
                .disabled(store.orderedSessions.isEmpty)
                .opacity(store.orderedSessions.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Open Pre-Roll Timecode Jam and Live Director")

                Button {
                    showingMediaOffloadSheet = true
                } label: {
                    compactUtilityChip(title: "Clips", systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(.plain)
                .disabled(store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads)
                .opacity((store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads) ? 0.45 : 1)
                .accessibilityLabel("Wireless clip and proxy offload")

                Button {
                    showingPreShowChecklistSheet = true
                } label: {
                    compactUtilityChip(title: "Pre-Show", systemImage: "checklist")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Pre-Show Checklist and LTC sync")

                Button {
                    showingVenueSoundCheckSheet = true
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
                    showingPreferencesSheet = true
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
        let sessions = store.allOrderedSessions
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
                        WoodstockManagedCameraTile(
                            store: store,
                            commandRouter: commandRouter,
                            managed: row[0],
                            compactVertical: compactVertical,
                            onInspectDJI: { inspectorSession = $0 },
                            isDimmed: isDimmed,
                            isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == row[0].cameraID,
                            onExpandPreview: {
                                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: row[0].cameraID)
                            },
                            onEdit: { editingCamera = row[0].camera },
                            onShowWireLog: {
                                wireLogTarget = WireLogTarget(
                                    id: row[0].cameraID,
                                    nickname: row[0].camera.nickname,
                                    entries: row[0].commandLog
                                )
                            }
                        )
                        WoodstockManagedCameraTile(
                            store: store,
                            commandRouter: commandRouter,
                            managed: row[1],
                            compactVertical: compactVertical,
                            onInspectDJI: { inspectorSession = $0 },
                            isDimmed: isDimmed,
                            isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == row[1].cameraID,
                            onExpandPreview: {
                                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: row[1].cameraID)
                            },
                            onEdit: { editingCamera = row[1].camera },
                            onShowWireLog: {
                                wireLogTarget = WireLogTarget(
                                    id: row[1].cameraID,
                                    nickname: row[1].camera.nickname,
                                    entries: row[1].commandLog
                                )
                            }
                        )
                    }
                } else if let solo = row.first {
                    WoodstockManagedCameraTile(
                        store: store,
                        commandRouter: commandRouter,
                        managed: solo,
                        compactVertical: compactVertical,
                        onInspectDJI: { inspectorSession = $0 },
                        isDimmed: isDimmed,
                        isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == solo.cameraID,
                        onExpandPreview: {
                            expandedPreviewTarget = ExpandedCameraPreviewTarget(id: solo.cameraID)
                        },
                        onEdit: { editingCamera = solo.camera },
                        onShowWireLog: {
                            wireLogTarget = WireLogTarget(
                                id: solo.cameraID,
                                nickname: solo.camera.nickname,
                                entries: solo.commandLog
                            )
                        }
                    )
                    .frame(minHeight: minRowHeight > 0 ? minRowHeight : nil)
                }
            }
        }
    }

    private var globalTransportBar: some View {
        let eligibility = store.groupEligibility
        let startCount = eligibility.startCount
        let stopCount = eligibility.stopCount
        let transportBorder = recordingCount > 0
            ? (isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.45) : AuditoriumPalette.crimsonBorder.opacity(0.75))
            : Color.white.opacity(0.10)
        return VStack(spacing: 8) {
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
                    globalTransportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: true)
                }

                VStack(spacing: 8) {
                    globalTransportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: false)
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
    private func globalTransportButtons(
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

    /// Consolidates non-critical banners into a single prioritized status slot above the camera
    /// wall so tiles never get crushed by stacked warnings while critical alerts stay permanent.
    @ViewBuilder
    private var priorityNonCriticalBanner: some View {
        if let status = store.commissioningStatus {
            statusBanner(status, tint: ConsolePalette.steelInteractive)
        } else if let groupSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            groupSummaryBanner(
                groupSummary,
                succeeded: false,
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
                showingMediaOffloadSheet = true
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
            showingDirectSoftAPSheet = true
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

    private func groupSummaryBanner(_ text: String, succeeded: Bool, exclusions: [GroupExclusion]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(succeeded ? .green : .orange)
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
                Image(systemName: summary.isFullSuccess ? "moon.stars.fill" : "moon.fill")
                    .foregroundStyle(summary.isFullSuccess ? .green : .orange)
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

    private var compactTopBar: some View {
        let subnetAudit = store.showSubnetAudit
        let wifiGoodColor: Color = isDimmed ? Color(red: 0.28, green: 0.52, blue: 0.32) : .green
        let hasAlertChips = batteryChipSummary != nil || storageChipSummary != nil
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    compactTopBarNetworkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                    Spacer(minLength: 6)
                    HStack(spacing: 8) {
                        compactTopBarStatusItems
                        compactTopBarRecordingBadge
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        compactTopBarNetworkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                        Spacer(minLength: 4)
                        compactTopBarRecordingBadge
                            .layoutPriority(1)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            compactTopBarStatusItems
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if isCompactWidth && hasAlertChips {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        topBarAlertChips
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private func compactTopBarNetworkCluster(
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
    private var compactTopBarStatusItems: some View {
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
            topBarAlertChips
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
            Button {
                confirmResetMixedFPSOverride = true
            } label: {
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
        if !isDimmed || connectedCount < store.allOrderedSessions.count {
            Label("\(connectedCount)/\(store.allOrderedSessions.count) online", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    @ViewBuilder
    private var compactTopBarRecordingBadge: some View {
        if recordingCount > 0 {
            Label("\(recordingCount) REC", systemImage: "record.circle.fill")
                .font(.caption.weight(.bold).monospacedDigit())
                .contentTransition(.numericText(value: Double(recordingCount)))
                .foregroundStyle(isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge)
                .consoleSingleLinePill()
        }
    }

    @ViewBuilder
    private var topBarAlertChips: some View {
        let chipMaxWidth: CGFloat = isCompactWidth ? 260 : 195
        if let batterySummary = batteryChipSummary {
            TopBarAlertChipButton(
                label: batterySummary.chipLabel,
                systemImage: "battery.25",
                severity: batterySummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: batterySummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: batteryAlertItems.count,
                    singleCameraID: batteryAlertItems.first?.cameraID,
                    singleNickname: batteryAlertItems.first?.nickname,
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
                    items: batteryPopoverItems
                )
            }
        }

        if let storageSummary = storageChipSummary {
            TopBarAlertChipButton(
                label: storageSummary.chipLabel,
                systemImage: storageSummary.hasFullStorage ? "internaldrive.fill" : "internaldrive",
                severity: storageSummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: storageSummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: storageAlertItems.count,
                    singleCameraID: storageAlertItems.first?.cameraID,
                    singleNickname: storageAlertItems.first?.nickname,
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
                    items: storagePopoverItems
                )
            }
        }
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
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(tint)
            Text(text).font(.caption)
            Spacer()
        }
        .padding(10)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
    }

    private func criticalAlertBanner(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
            Text(text)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private func dismissibleStatusBanner(
        _ text: String,
        tint: Color,
        dismissLabel: String,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(tint)
            Text(text).font(.caption)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dismissLabel)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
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

    @State private var confirmStop = false
    @State private var stopTargetToken: (token: TargetTakeToken, takeID: UUID?)?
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

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities }
    private var isChargingConnected: Bool {
        session.linkStatus.isConnected && session.telemetry.isCharging == true
    }

    private var cardAlertSummary: CameraCardAlertSummary {
        CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: session.cameraID,
            nickname: session.camera.nickname,
            role: session.camera.role,
            isConnected: session.linkStatus.isConnected,
            telemetry: session.telemetry,
            preferences: store.kit.preferences,
            storageMedium: .internalStorage
        )
    }

    private var cardBorderState: CameraCardBorderState {
        CameraCardBorderState.resolve(
            linkStatus: session.linkStatus,
            telemetry: session.telemetry,
            preferences: store.kit.preferences
        )
    }

    private var tallyTone: ControlsTallyTone {
        ControlsTallyTone.resolve(
            linkStatus: session.linkStatus,
            recording: session.telemetry.recording
        )
    }

    private var tallyAccentColor: Color {
        let base: Color = switch tallyTone {
        case .recording: AuditoriumPalette.crimsonTally
        case .unknown: AuditoriumPalette.amberTally
        case .stopped: AuditoriumPalette.slateTally
        case .offline: AuditoriumPalette.offlineTally
        }
        return isDimmed ? base.opacity(0.65) : base
    }

    private var showWifiRow: Bool {
        if !isDimmed { return true }
        guard session.linkStatus.isConnected else { return true }
        if let rtt = session.linkMetrics.lastCommandRTTMs, rtt > 500 { return true }
        return false
    }

    private var subtitleText: String {
        if isDimmed {
            return session.camera.role
        }
        return [session.camera.role, session.camera.modelName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var frameBorderColor: Color {
        cardBorderState.borderColor(isDimmed: isDimmed)
    }

    private var frameBorderWidth: CGFloat {
        cardBorderState.borderWidth
    }

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(tallyAccentColor)
                .frame(width: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: compactVertical ? 6 : 12) {
                phoneTileHeader

                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .frame(height: 1)

                phoneCardBody

                if let message = session.commandStatusMessage ?? session.lastError {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(compactVertical ? 1 : 2)
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, compactVertical ? 8 : 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                isDimmed ? Color(white: 0.05) : AuditoriumPalette.cardSurface
                if isRecording {
                    AuditoriumPalette.crimsonFillTint
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(frameBorderColor, lineWidth: frameBorderWidth)
        )
        .confirmationDialog(
            "Stop recording on \(session.camera.nickname)?",
            isPresented: $confirmStop,
            titleVisibility: .visible
        ) {
            Button("Stop Recording", role: .destructive) {
                guard let approved = stopTargetToken,
                      approved.token.connectionGeneration == session.connectionGeneration,
                      approved.token.recordingEpoch == session.recordingEpoch,
                      approved.takeID == session.activeTakeID,
                      isRecording
                else {
                    stopTargetToken = nil
                    return
                }
                stopTargetToken = nil
                Task {
                    await session.stopRecording(
                        expectedToken: approved.token,
                        expectedTakeID: approved.takeID
                    )
                }
            }
            Button("Keep Recording", role: .cancel) {
                stopTargetToken = nil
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
        .onChange(of: session.telemetry.recording) { _, newValue in
            if !newValue.isConfirmedRecording {
                confirmStop = false
                stopTargetToken = nil
            }
        }
        .onChange(of: session.connectionGeneration) { _, _ in
            confirmStop = false
            stopTargetToken = nil
        }
        .onChange(of: session.recordingEpoch) { _, _ in
            confirmStop = false
            stopTargetToken = nil
        }
        .onChange(of: session.activeTakeID) { _, _ in
            confirmStop = false
            stopTargetToken = nil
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
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 4) {
                CameraBrandBadge(family: .iPhoneCamera, modelName: session.camera.modelName, dimmed: isDimmed)
                VStack(alignment: .leading, spacing: 2) {
                    phoneIdentityTitleRow
                    phoneIdentityStatusRow
                }
                .frame(minWidth: 112, maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    phoneAlertBadgeControl
                    phoneTitlePrimaryAction
                    phoneInfoToggleControl
                    phoneOverflowMenu
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 4) {
                    CameraBrandBadge(family: .iPhoneCamera, modelName: session.camera.modelName, dimmed: isDimmed)
                    phoneNicknameLabel
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        phoneAlertBadgeControl
                        phoneTitlePrimaryAction
                        phoneOverflowMenu
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
                if case .recording = session.telemetry.recording {
                    phoneSecondaryHeaderRow
                } else if !subtitleText.isEmpty || isInlinePreviewVisible || phoneHasHeaderBadges {
                    phoneSecondaryHeaderRow
                }
            }
        }
    }

    private var phoneHasHeaderBadges: Bool {
        (!isDimmed && session.activeLens != nil)
            || (visibility.showFormatAndZoom && !isDimmed && session.telemetry.formattedFrameRate != nil)
            || !session.camera.isHardwareVerified
    }

    private var phoneNicknameLabel: some View {
        Text(session.camera.nickname)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityLabel(
                isChargingConnected
                    ? "\(session.camera.nickname), charging"
                    : session.camera.nickname
            )
    }

    @ViewBuilder
    private var phoneHeaderMicroBadges: some View {
        if !isDimmed, let lens = session.activeLens {
            Text(lens.shortLabel)
                .consoleMicroBadgeFont(.bold, monospacedDigits: true)
                .consoleSingleLinePill()
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.mint.opacity(0.18), in: Capsule())
                .foregroundStyle(.mint)
        }
        if visibility.showFormatAndZoom, !isDimmed, let fpsLabel = session.telemetry.formattedFrameRate {
            Text(session.camera.allowMixedFrameRateOverride ? "\(fpsLabel) OVR" : fpsLabel)
                .consoleMicroBadgeFont(.semibold, monospacedDigits: true)
                .consoleSingleLinePill()
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.10), in: Capsule())
                .foregroundStyle(.secondary)
        }
        if !session.camera.isHardwareVerified {
            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                Text(session.isTestingCapabilities ? "Testing…" : "Unverified")
                    .consoleMicroBadgeFont(.semibold)
                    .consoleSingleLinePill()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.22), in: Capsule())
                    .foregroundStyle(.orange)
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
            .accessibilityLabel("Verify \(session.camera.nickname) with 3 second test")
        }
    }

    private var phoneIdentityTitleRow: some View {
        HStack(spacing: 5) {
            phoneNicknameLabel
            phoneHeaderMicroBadges
        }
    }

    private var phoneIdentityStatusRow: some View {
        HStack(spacing: 6) {
            if case .recording(let sec) = session.telemetry.recording {
                HStack(spacing: 3) {
                    Circle()
                        .fill(AuditoriumPalette.crimsonBadge)
                        .frame(width: 6, height: 6)
                    Text(sec.map { String(format: "REC %02d:%02d", $0 / 60, $0 % 60) } ?? "REC")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(AuditoriumPalette.crimsonBadge)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.caption2)
                    .foregroundStyle(isDimmed ? Color(white: 0.42) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)
            }
        }
    }

    private var phoneSecondaryHeaderRow: some View {
        HStack(alignment: .center, spacing: 5) {
            phoneIdentityStatusRow
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            phoneHeaderMicroBadges
            phoneInfoToggleControl
        }
    }

    @ViewBuilder
    private var phoneAlertBadgeControl: some View {
        if cardAlertSummary.hasAlerts {
            CameraCardAlertBadgeButton(
                summary: cardAlertSummary,
                isDimmed: isDimmed,
                canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && phoneHasVisibleTelemetry,
                onInspect: nil,
                onRevealInfoOverlay: {
                    infoOverlayOverride = true
                },
                onEdit: onEdit
            )
        }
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

    @ViewBuilder
    private var phoneTitlePrimaryAction: some View {
        switch session.linkStatus {
        case .connected:
            if isRecording || isStopped {
                RecordShutterButton(
                    isRecording: isRecording,
                    isBusy: isRecording
                        ? session.isStopBlockedByCommandInFlight
                        : session.isCommandInFlight,
                    isDisabled: session.isTestingCapabilities,
                    isDimmed: isDimmed,
                    size: .compact,
                    accessibilityTitle: isRecording
                        ? "Stop recording on \(session.camera.nickname)"
                        : "Start recording on \(session.camera.nickname)"
                ) {
                    if isRecording {
                        stopTargetToken = (
                            token: TargetTakeToken(
                                connectionGeneration: session.connectionGeneration,
                                recordingEpoch: session.recordingEpoch
                            ),
                            takeID: session.activeTakeID
                        )
                        confirmStop = true
                    } else {
                        Task { await session.startRecording() }
                    }
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("Sync…")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.16), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

        case .connecting, .reconnecting:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Button {
                    session.disconnect()
                } label: {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

        case .disconnected:
            Button {
                Task { await store.connectCamera(session.cameraID) }
            } label: {
                Label("Connect", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : ConsolePalette.steelInteractive)
            .frame(minHeight: 44)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .hoverEffect(.highlight)
            .accessibilityLabel("Connect \(session.camera.nickname)")
        }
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
            || (showWifiRow && (visibility.showIPAddress || visibility.showWiFiPerformance))
    }

    @ViewBuilder
    private var phoneTelemetryRows: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
            if visibility.showRecordingBanner {
                phoneRecordingBanner
            }
            if showWifiRow && (visibility.showIPAddress || visibility.showWiFiPerformance) {
                phoneWifiRow
            }
            if visibility.showBatteryAndStorage || visibility.showFirmwareBadge || phoneHasThermalWarning {
                phoneTelemetryRow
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                phoneRecordingStatusLabel
                Spacer(minLength: 4)
                phoneTimecodeLabel
            }
            VStack(alignment: .leading, spacing: 3) {
                phoneRecordingStatusLabel
                phoneTimecodeLabel
            }
        }
    }

    @ViewBuilder
    private var phoneRecordingStatusLabel: some View {
        let recBadgeColor: Color = isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge
        let timerColor: Color = isDimmed ? Color(white: 0.78) : AuditoriumPalette.timerText
        HStack(spacing: 7) {
            switch session.telemetry.recording {
            case .recording(let sec):
                HStack(spacing: 5) {
                    Image(systemName: "record.circle.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(recBadgeColor)
                    Text("REC")
                        .font(.subheadline.weight(.heavy))
                        .tracking(0.6)
                        .foregroundStyle(recBadgeColor)
                        .consoleSingleLinePill()
                }
                if let sec {
                    Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                        .font(.title3.weight(.bold).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(timerColor)
                        .consoleSingleLinePill()
                }
            case .stopped:
                Image(systemName: "stop.circle")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Color(white: isDimmed ? 0.50 : 0.72))
                Text("STOPPED")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(Color(white: isDimmed ? 0.56 : 0.78))
                    .consoleSingleLinePill()
            case .unknown:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(ConsolePalette.amberText)
                Text("UNKNOWN")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(ConsolePalette.amberText)
                    .consoleSingleLinePill()
            }
        }
    }

    @ViewBuilder
    private var phoneTimecodeLabel: some View {
        if let tc = session.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    private var phoneWifiRow: some View {
        let port = session.camera.lastKnownPort ?? PhoneCameraProtocol.defaultPort
        let showIP = visibility.showIPAddress
        let showPerf = visibility.showWiFiPerformance
        let (icon, tint, label): (String, Color, String) = switch session.linkStatus {
        case .connected(let host):
            ("wifi", .green, showIP ? "\(host):\(port)" : "LAN Connected")
        case .connecting(let phase):
            ("wifi", .blue, phase)
        case .reconnecting(let attempt, let max):
            ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
        case .disconnected:
            (
                "wifi.slash",
                .secondary,
                showIP ? (session.camera.lastKnownHost.map { "\($0):\(port) · Offline" } ?? "Offline") : "Offline"
            )
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                phoneWifiLeading(icon: icon, tint: tint, label: label)
                Spacer(minLength: 4)
                phoneWifiRTT(showPerf: showPerf)
            }
            VStack(alignment: .leading, spacing: 2) {
                phoneWifiLeading(icon: icon, tint: tint, label: label)
                phoneWifiRTT(showPerf: showPerf)
            }
        }
    }

    private func phoneWifiLeading(icon: String, tint: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(session.linkStatus.isConnected ? .primary : .secondary)
                .consoleTailTruncatingLabel()
        }
    }

    @ViewBuilder
    private func phoneWifiRTT(showPerf: Bool) -> some View {
        if showPerf, session.linkStatus.isConnected, let rtt = session.linkMetrics.lastCommandRTTMs {
            Text("\(rtt) ms")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(rtt > 500 ? .orange : .secondary)
                .consoleSingleLinePill()
        }
    }

    private var phoneTelemetryRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                phoneTelemetryMetrics
                Spacer(minLength: 4)
                phoneTelemetryOS
            }
            VStack(alignment: .leading, spacing: 3) {
                phoneTelemetryMetrics
                phoneTelemetryOS
            }
        }
    }

    @ViewBuilder
    private var phoneTelemetryMetrics: some View {
        HStack(spacing: 8) {
            if visibility.showBatteryAndStorage {
                if let batt = session.telemetry.batteryPercent {
                    let alert = session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
                    let color: Color = switch alert {
                    case .critical: .red
                    case .warning: .orange
                    case .normal: session.telemetry.isCharging == true ? .green : .secondary
                    }
                    Label(
                        "\(batt)%",
                        systemImage: session.telemetry.isCharging == true ? "battery.100.bolt" : (batt <= 20 ? "battery.25" : "battery.75")
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(color)
                    .consoleSingleLinePill()
                }
                if let free = session.telemetry.storageFreeMB {
                    let text = free < 1024 ? "\(free) MB" : String(format: "%.1f GB", Double(free) / 1024.0)
                    Label(text, systemImage: "internaldrive")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(free < 1024 ? .red : (free < 5120 ? .orange : .secondary))
                        .consoleSingleLinePill()
                }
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
    private var phoneTelemetryOS: some View {
        if visibility.showFirmwareBadge, let os = session.telemetry.firmware {
            Text(os)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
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

    @State private var confirmStop = false
    @State private var stopTargetToken: TargetTakeToken?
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

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isRestoring: Bool { store.isRestoringCamera(session.cameraID) }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities || isRestoring }
    private var isChargingConnected: Bool {
        session.linkStatus.isConnected && session.telemetry.isCharging == true
    }

    private var cardAlertSummary: CameraCardAlertSummary {
        CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: session.cameraID,
            nickname: session.camera.nickname,
            role: session.camera.role,
            isConnected: session.linkStatus.isConnected,
            telemetry: session.telemetry,
            preferences: store.kit.preferences,
            storageMedium: session.activeStorageMedium
        )
    }

    private var cardBorderState: CameraCardBorderState {
        CameraCardBorderState.resolve(
            linkStatus: session.linkStatus,
            telemetry: session.telemetry,
            preferences: store.kit.preferences
        )
    }

    private var tallyTone: ControlsTallyTone {
        ControlsTallyTone.resolve(
            linkStatus: session.linkStatus,
            recording: session.telemetry.recording
        )
    }

    private var tallyAccentColor: Color {
        let base: Color = switch tallyTone {
        case .recording: AuditoriumPalette.crimsonTally
        case .unknown: AuditoriumPalette.amberTally
        case .stopped: AuditoriumPalette.slateTally
        case .offline: AuditoriumPalette.offlineTally
        }
        return isDimmed ? base.opacity(0.65) : base
    }

    private var showWifiHealthRow: Bool {
        if !isDimmed { return true }
        guard session.linkStatus.isConnected else { return true }
        if session.linkMetrics.health != .good { return true }
        if let rtt = session.linkMetrics.lastCommandRTTMs, rtt > 500 { return true }
        return false
    }

    private var subtitleText: String {
        if isDimmed {
            return session.camera.role
        }
        return [session.camera.role, session.camera.modelName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var frameBorderColor: Color {
        cardBorderState.borderColor(isDimmed: isDimmed)
    }

    private var frameBorderWidth: CGFloat {
        cardBorderState.borderWidth
    }

    private var metadataPills: CameraMetadataPillModel {
        CameraMetadataPillModel.make(
            telemetry: session.telemetry,
            linkStatus: session.linkStatus,
            reportedZoomFactor: session.reportedZoomFactor,
            supportedZoomStops: session.supportedZoomStops,
            allowMixedFrameRateOverride: session.camera.allowMixedFrameRateOverride
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            // Full-height left-edge broadcast tally accent bar
            Rectangle()
                .fill(tallyAccentColor)
                .frame(width: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: compactVertical ? 6 : 12) {
                tileHeader

                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .frame(height: 1)

                djiCardBody
                opticalLensRow

                if let message = session.commandStatusMessage ?? session.lastError {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(compactVertical ? 1 : 2)
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, compactVertical ? 8 : 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                isDimmed ? Color(white: 0.05) : AuditoriumPalette.cardSurface
                if isRecording {
                    AuditoriumPalette.crimsonFillTint
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(frameBorderColor, lineWidth: frameBorderWidth)
        )
        .confirmationDialog(
            "Stop recording on \(session.camera.nickname)?",
            isPresented: $confirmStop,
            titleVisibility: .visible
        ) {
            Button("Stop Recording", role: .destructive) {
                guard let approvedToken = stopTargetToken,
                    approvedToken.connectionGeneration == session.connectionGeneration,
                    approvedToken.recordingEpoch == session.recordingEpoch,
                    isRecording
                else {
                    stopTargetToken = nil
                    return
                }
                stopTargetToken = nil
                Task { await session.stopRecording(expectedToken: approvedToken) }
            }
            Button("Keep Recording", role: .cancel) {
                stopTargetToken = nil
            }
        }
        .onChange(of: session.telemetry.recording) { _, newValue in
            if !newValue.isConfirmedRecording {
                confirmStop = false
                stopTargetToken = nil
            }
        }
        .onChange(of: session.connectionGeneration) { _, _ in
            confirmStop = false
            stopTargetToken = nil
        }
        .onChange(of: session.recordingEpoch) { _, _ in
            confirmStop = false
            stopTargetToken = nil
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
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 4) {
                CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
                VStack(alignment: .leading, spacing: 2) {
                    djiIdentityTitleRow
                    djiIdentityStatusRow
                }
                .frame(minWidth: 112, maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    djiAlertBadgeControl
                    djiTitlePrimaryAction
                    djiInfoToggleControl
                    djiInspectorControl
                    tileOverflowMenu
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 4) {
                    CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
                    djiIdentityTitleRow
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        djiAlertBadgeControl
                        djiTitlePrimaryAction
                        tileOverflowMenu
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
                if case .recording = session.telemetry.recording {
                    djiSecondaryHeaderRow
                } else if !subtitleText.isEmpty || isInlinePreviewVisible || (session.linkStatus.isConnected && !isRestoring) {
                    djiSecondaryHeaderRow
                }
            }
        }
    }

    private var djiIdentityTitleRow: some View {
        HStack(spacing: 5) {
            Text(session.camera.nickname)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(
                    isChargingConnected
                        ? "\(session.camera.nickname), charging"
                        : session.camera.nickname
                )
            if !session.camera.isHardwareVerified {
                Button {
                    Task { await session.runCapabilityTest() }
                } label: {
                    Text(session.isTestingCapabilities ? "Testing…" : "Unverified")
                        .consoleMicroBadgeFont(.semibold)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.22), in: Capsule())
                        .foregroundStyle(.orange)
                        .consoleAccessibleHitTarget()
                }
                .buttonStyle(.plain)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
                .accessibilityLabel("Verify \(session.camera.nickname) with 3 second test")
            }
        }
    }

    private var djiIdentityStatusRow: some View {
        HStack(spacing: 6) {
            if case .recording(let sec) = session.telemetry.recording {
                HStack(spacing: 3) {
                    Circle()
                        .fill(AuditoriumPalette.crimsonBadge)
                        .frame(width: 6, height: 6)
                    Text(sec.map { String(format: "REC %02d:%02d", $0 / 60, $0 % 60) } ?? "REC")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(AuditoriumPalette.crimsonBadge)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.caption2)
                    .foregroundStyle(isDimmed ? Color(white: 0.42) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)
            }
        }
    }

    private var djiSecondaryHeaderRow: some View {
        HStack(alignment: .center, spacing: 4) {
            djiIdentityStatusRow
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            djiInfoToggleControl
            djiInspectorControl
        }
    }

    @ViewBuilder
    private var djiAlertBadgeControl: some View {
        if cardAlertSummary.hasAlerts {
            CameraCardAlertBadgeButton(
                summary: cardAlertSummary,
                isDimmed: isDimmed,
                canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && visibility.hasAnyTelemetryEnabled,
                onInspect: (session.linkStatus.isConnected && !isRestoring) ? onInspect : nil,
                onRevealInfoOverlay: {
                    infoOverlayOverride = true
                },
                onEdit: nil
            )
        }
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

    @ViewBuilder
    private var djiTitlePrimaryAction: some View {
        switch session.linkStatus {
        case .connected:
            if isRecording || isStopped {
                RecordShutterButton(
                    isRecording: isRecording,
                    isBusy: isRecording
                        ? session.isStopBlockedByCommandInFlight
                        : session.isCommandInFlight,
                    isDisabled: isRecording
                        ? (session.isTestingCapabilities || isRestoring)
                        : (session.isTestingCapabilities || isRestoring),
                    isDimmed: isDimmed,
                    size: .compact,
                    accessibilityTitle: isRecording
                        ? "Stop recording on \(session.camera.nickname)"
                        : "Start recording on \(session.camera.nickname)"
                ) {
                    if isRecording {
                        stopTargetToken = TargetTakeToken(
                            connectionGeneration: session.connectionGeneration,
                            recordingEpoch: session.recordingEpoch
                        )
                        confirmStop = true
                    } else {
                        Task { await session.startRecording() }
                    }
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("Sync…")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.16), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

        case .connecting, .reconnecting:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Button {
                    session.disconnect()
                } label: {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

        case .disconnected:
            Button {
                Task { await store.connectCamera(session.cameraID) }
            } label: {
                Label(isRestoring ? "Restoring…" : "Connect", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : ConsolePalette.steelInteractive)
            .disabled(isRestoring)
            .frame(minHeight: 44)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .hoverEffect(.highlight)
            .accessibilityLabel("Connect \(session.camera.nickname)")
        }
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
        let showWifi = showWifiHealthRow && (visibility.showIPAddress || visibility.showWiFiPerformance)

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

            // Live Wi-Fi connection health & speed row (hidden in Dim Mode while link is healthy)
            if showWifi {
                wifiHealthRow
            }

            // Battery, ETA, and storage/remaining record time row
            if visibility.showBatteryAndStorage {
                telemetryStrip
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
        let accessibilityStateLabel: String = switch session.telemetry.recording {
        case .recording(let sec):
            sec.map { String(format: "REC %02d:%02d", $0 / 60, $0 % 60) } ?? "REC"
        case .stopped:
            "STOPPED"
        case .unknown:
            "UNKNOWN"
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                recordingBannerStatusLabel
                Spacer(minLength: 4)
                TimecodeBadge(session: session)
            }
            VStack(alignment: .leading, spacing: 3) {
                recordingBannerStatusLabel
                TimecodeBadge(session: session)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.camera.nickname) status \(accessibilityStateLabel)")
    }

    @ViewBuilder
    private var recordingBannerStatusLabel: some View {
        let recBadgeColor: Color = isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge
        let timerColor: Color = isDimmed ? Color(white: 0.78) : AuditoriumPalette.timerText
        HStack(spacing: 7) {
            switch session.telemetry.recording {
            case .recording(let sec):
                HStack(spacing: 5) {
                    Image(systemName: "record.circle.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(recBadgeColor)
                    Text("REC")
                        .font(.subheadline.weight(.heavy))
                        .tracking(0.6)
                        .foregroundStyle(recBadgeColor)
                        .consoleSingleLinePill()
                }
                if let sec {
                    Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                        .font(.title3.weight(.bold).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(timerColor)
                        .consoleSingleLinePill()
                }
            case .stopped:
                Image(systemName: "stop.circle")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Color(white: isDimmed ? 0.50 : 0.72))
                Text("STOPPED")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(Color(white: isDimmed ? 0.56 : 0.78))
                    .consoleSingleLinePill()
            case .unknown:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(AuditoriumPalette.amberTally)
                Text("UNKNOWN")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(AuditoriumPalette.amberTally)
                    .consoleSingleLinePill()
            }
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

    private var wifiHealthRow: some View {
        let metrics = session.linkMetrics
        let showIP = visibility.showIPAddress
        let showPerf = visibility.showWiFiPerformance
        let (icon, tint, label): (String, Color, String) = switch session.linkStatus {
        case .connected(let host):
            switch metrics.health {
            case .good:
                ("wifi", .green, Self.formatWifiLabel(host: host, perf: metrics.formattedRate, showIP: showIP, showPerf: showPerf, fallback: "Good"))
            case .fair:
                ("wifi", .yellow, Self.formatWifiLabel(host: host, perf: metrics.formattedRate, showIP: showIP, showPerf: showPerf, fallback: "Fair"))
            case .degraded:
                ("wifi.exclamationmark", .orange, Self.formatWifiLabel(host: host, perf: "Degraded", showIP: showIP, showPerf: showPerf, fallback: "Degraded"))
            case .offline:
                ("wifi.slash", .secondary, showIP ? host : "Offline")
            }
        case .connecting(let phase):
            ("wifi", .blue, phase)
        case .reconnecting(let attempt, let max):
            ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
        case .disconnected:
            (
                "wifi.slash",
                .secondary,
                showIP ? (session.camera.lastKnownHost.map { "\($0) · Offline" } ?? "Offline") : "Offline"
            )
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                wifiHealthLeading(icon: icon, tint: tint, label: label)
                Spacer(minLength: 4)
                wifiHealthMetrics(metrics: metrics, showPerf: showPerf)
            }
            VStack(alignment: .leading, spacing: 2) {
                wifiHealthLeading(icon: icon, tint: tint, label: label)
                wifiHealthMetrics(metrics: metrics, showPerf: showPerf)
            }
        }
    }

    private func wifiHealthLeading(icon: String, tint: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(session.linkStatus.isConnected ? .primary : .secondary)
                .consoleTailTruncatingLabel()
        }
    }

    @ViewBuilder
    private func wifiHealthMetrics(metrics: CameraLinkMetrics, showPerf: Bool) -> some View {
        if showPerf, session.linkStatus.isConnected {
            if let rtt = metrics.lastCommandRTTMs {
                Text("\(rtt) ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(rtt > 500 ? .orange : .secondary)
                    .consoleSingleLinePill()
            } else if metrics.datagramsPerSecond > 0 {
                Text("\(metrics.datagramsPerSecond) pkt/s")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()
            }
        }
    }

    private static func formatWifiLabel(
        host: String,
        perf: String,
        showIP: Bool,
        showPerf: Bool,
        fallback: String
    ) -> String {
        switch (showIP, showPerf) {
        case (true, true): return "\(host) · \(perf)"
        case (true, false): return host
        case (false, true): return perf
        case (false, false): return fallback
        }
    }

    private var telemetryStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                batteryTelemetryView
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 6)
                storageTelemetryView
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 3) {
                batteryTelemetryView
                storageTelemetryView
            }
        }
    }

    @ViewBuilder
    private var batteryTelemetryView: some View {
        if let batt = session.telemetry.batteryPercent {
            let alert = session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
            let battColor: Color = switch alert {
            case .critical: .red
            case .warning: .orange
            case .normal: session.telemetry.isCharging == true ? .green : .secondary
            }
            let iconName: String = if session.telemetry.isCharging == true {
                "battery.100.bolt"
            } else if batt <= 15 {
                "battery.25"
            } else if batt <= 50 {
                "battery.50"
            } else {
                "battery.75"
            }
            HStack(spacing: 3) {
                Image(systemName: iconName)
                Text(Self.formatBatterySummary(
                    percent: batt,
                    milliVolts: session.telemetry.batteryMilliVolts,
                    estimatedMinutes: session.telemetry.batteryEstimatedMinutesRemaining
                ))
                if alert == .critical {
                    Text("LOW")
                        .consoleMicroBadgeFont(.heavy)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.24), in: Capsule())
                } else if alert == .warning {
                    Text("LOW")
                        .consoleMicroBadgeFont(.bold)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.22), in: Capsule())
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(battColor)
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private var storageTelemetryView: some View {
        if let summary = session.telemetry.formattedStorageCompact {
            let alert = session.telemetry.storageAlertLevel
            let storageColor: Color = switch alert {
            case .full, .critical: .red
            case .warning: .orange
            case .normal: .secondary
            }
            HStack(spacing: 4) {
                Image(systemName: alert == .full ? "internaldrive.fill" : "internaldrive")
                Text(summary)
                if let usedFraction = session.telemetry.storageUsedFraction {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(storageColor == .secondary ? Color.white.opacity(0.55) : storageColor)
                                .frame(width: max(2, proxy.size.width * CGFloat(usedFraction)))
                        }
                    }
                    .frame(width: 24, height: 4)
                }
                if alert == .full {
                    Text("FULL")
                        .consoleMicroBadgeFont(.heavy)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.28), in: Capsule())
                } else if alert == .critical {
                    Text("LOW")
                        .consoleMicroBadgeFont(.heavy)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.24), in: Capsule())
                } else if alert == .warning {
                    Text("LOW")
                        .consoleMicroBadgeFont(.bold)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.22), in: Capsule())
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(storageColor)
            .lineLimit(1)
        }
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

    private static func formatBatterySummary(
        percent: Int,
        milliVolts: Int?,
        estimatedMinutes: Int?
    ) -> String {
        var parts = ["\(percent)%"]
        if let mv = milliVolts, mv > 0 {
            parts.append(String(format: "%.2fV", Double(mv) / 1000.0))
        }
        if let eta = estimatedMinutes {
            parts.append("~\(formatMinutes(eta))")
        }
        return parts.joined(separator: " · ")
    }

    private static func formatMinutes(_ minutes: Int) -> String {
        if minutes >= 60 {
            let h = minutes / 60
            let m = minutes % 60
            return m == 0 ? "\(h)h" : "\(h)h\(m)m"
        }
        return "\(minutes)m"
    }

    private static func formatRemainingSeconds(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(max(1, seconds))s"
        }
        return formatMinutes(seconds / 60)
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

