import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private let recitalRolePresets = ["Wide", "Close-up", "Stage / Piano", "Handheld", "Overhead", "Custom…"]

/// Dark-auditorium broadcast palette tuned for low-glare night vision.
private enum AuditoriumPalette {
    static let cardSurface = Color(white: 0.085)
    static let crimsonTally = Color(red: 0.72, green: 0.11, blue: 0.14)
    static let crimsonBorder = Color(red: 0.62, green: 0.11, blue: 0.14)
    static let crimsonFillTint = Color(red: 0.56, green: 0.06, blue: 0.09).opacity(0.11)
    static let crimsonBadge = Color(red: 0.86, green: 0.22, blue: 0.24)
    static let crimsonTransportTint = Color(red: 0.54, green: 0.11, blue: 0.13)
    static let amberTally = Color(red: 0.86, green: 0.56, blue: 0.12)
    static let slateTally = Color(red: 0.36, green: 0.42, blue: 0.49)
    static let offlineTally = Color(white: 0.22)
    static let timerText = Color(white: 0.96)
    static let pillSurface = Color.white.opacity(0.08)
    static let zoomPillSurface = Color.cyan.opacity(0.14)
    static let zoomPillBorder = Color.cyan.opacity(0.32)
}

/// Dark, low-brightness Woodstock-style split-screen mosaic controller for iPad mini 5.
/// Shows all camera angles simultaneously in framed boxes without scrolling.
struct ControllerView: View {
    let store: StageControllerStore
    var roleOverride: DeviceRoleOverride = .auto
    var onRoleOverrideChanged: (DeviceRoleOverride) -> Void = { _ in }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private enum PendingPreferencesSheet {
        case showNetwork
        case bringToCurrentWiFi
    }

    @State private var showingNetworkSheet = false
    @State private var showingBringToCurrentWiFiSheet = false
    @State private var pendingPreferencesSheet: PendingPreferencesSheet?
    @State private var showingPreferencesSheet: Bool
    @State private var showingWoodstockMosaic: Bool
    @State private var showingAddCameraSheet = false
    @State private var showingMediaOffloadSheet = false
    @State private var showingDirectSoftAPSheet = false
    @State private var showingLiveDirectorSheet = false
    @State private var showingAboutSheet = false
    @State private var showingActivityLogPage = false
    @State private var confirmResetShowKit = false
    @State private var editingCamera: KitCamera?
    @State private var inspectorSession: DJIStationSession?
    @State private var wireLogTarget: WireLogTarget?
    @State private var expandedPreviewTarget: ExpandedCameraPreviewTarget?
    @State private var lastAlertedBatteryLevels: [UUID: BatteryAlertLevel] = [:]
    @State private var mosaicViewportSize: CGSize = .zero
    private let demoMode: Bool

    init(
        store: StageControllerStore,
        roleOverride: DeviceRoleOverride = .auto,
        onRoleOverrideChanged: @escaping (DeviceRoleOverride) -> Void = { _ in },
        initiallyPresentPreferences: Bool = false,
        initiallyPresentWoodstock: Bool = false,
        demoMode: Bool = false
    ) {
        self.store = store
        self.roleOverride = roleOverride
        self.onRoleOverrideChanged = onRoleOverrideChanged
        self._showingPreferencesSheet = State(initialValue: initiallyPresentPreferences)
        self._showingWoodstockMosaic = State(initialValue: initiallyPresentWoodstock)
        self.demoMode = demoMode
    }

    private var isCompactWidth: Bool {
        horizontalSizeClass == .compact
    }

    private var gridColumnCount: Int {
        (dynamicTypeSize.isAccessibilitySize || isCompactWidth || store.kit.preferences.controlsLayout == .list) ? 1 : 2
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: gridColumnCount)
    }

    private var useAsymmetricMosaic: Bool {
        store.kit.preferences.controlsLayout == .asymmetric
            && !dynamicTypeSize.isAccessibilitySize
            && !isCompactWidth
            && store.allOrderedSessions.count >= 3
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

    private var lowBatteryCount: Int {
        batteryAlertLevels.values.filter { $0 != .normal }.count
    }

    private var batteryAlertLevels: [UUID: BatteryAlertLevel] {
        Dictionary(uniqueKeysWithValues: store.allOrderedSessions.map { session in
            let level: BatteryAlertLevel = session.linkStatus.isConnected
                ? session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
                : .normal
            return (session.cameraID, level)
        })
    }

    private var lowStorageSessions: [ManagedCameraSession] {
        store.allOrderedSessions.filter {
            $0.linkStatus.isConnected && $0.telemetry.storageAlertLevel != .normal
        }
    }

    private var criticalStorageBannerMessage: String? {
        let urgent = lowStorageSessions.filter { $0.telemetry.storageAlertLevel >= .critical }
        guard !urgent.isEmpty else { return nil }
        let full = urgent.filter { $0.telemetry.storageAlertLevel == .full }
        if !full.isEmpty {
            let names = full.map(\.camera.nickname).joined(separator: ", ")
            return "\(names): storage full — swap SD card or free space before recording."
        }
        let details = urgent.map { session in
            if let summary = session.telemetry.formattedStorageCompact {
                return "\(session.camera.nickname) (\(summary))"
            }
            return session.camera.nickname
        }.joined(separator: ", ")
        return "Low camera storage: \(details)."
    }

    private var displayNetworkName: String {
        let trimmed = store.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Set Show Wi-Fi" : trimmed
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
                    if !store.directSoftAP.isDirectModeActive,
                       let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID)
                    {
                        statusBanner(subnetWarning, tint: .orange)
                    }
                    if let storageWarning = criticalStorageBannerMessage {
                        let hasFull = lowStorageSessions.contains { $0.telemetry.storageAlertLevel == .full }
                        statusBanner(storageWarning, tint: hasFull ? .red : .orange)
                    }
                    frameRateAuditBanner
                    if let status = store.commissioningStatus {
                        statusBanner(status, tint: .blue)
                    }
                    if let error = store.lastError,
                       error != store.showKitLoadError,
                       error != store.takeSidecarSaveError,
                       error != store.gpsCleanupError
                    {
                        dismissibleStatusBanner(error, tint: .orange, dismissLabel: "Dismiss error") {
                            store.dismissLastError()
                        }
                    }
                    if let groupSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
                        groupSummaryBanner(
                            groupSummary,
                            succeeded: false,
                            exclusions: store.lastGroupExclusions
                        )
                    }
                    if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
                        dismissibleStatusBanner(presetSummary, tint: .orange, dismissLabel: "Dismiss preset warning") {
                            store.dismissPresetSummary()
                        }
                    }
                    if let stealthSummary = store.lastStealthSummary, !stealthSummary.isFullSuccess {
                        stealthSummaryBanner(stealthSummary)
                    }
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
                        .transition(.move(edge: .top).combined(with: .opacity))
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

                        globalTransportBar
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .animation(.easeInOut(duration: 0.2), value: store.notifications.activeInfoToast?.id)
            .navigationTitle("StageCam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                controllerToolbar
            }
            .fullScreenCover(isPresented: $showingWoodstockMosaic) {
                WoodstockMosaicView(store: store, demoMode: demoMode)
            }
            .onChange(of: showingWoodstockMosaic) { _, presented in
                if presented {
                    store.cancelStopAll(for: .controller)
                } else {
                    store.cancelStopAll(for: .woodstock)
                }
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
                Button("Stop \(store.pendingStopAllPlan?.targetCameraIDs.count ?? 0) Cameras", role: .destructive) {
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
            .onAppear {
                store.refreshLocalStationIP()
                store.applyThermalLevel(.current)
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
            .onChange(of: batteryAlertLevels) { _, nextLevels in
                var worstNewAlert: BatteryAlertLevel = .normal
                for (id, level) in nextLevels {
                    let previous = lastAlertedBatteryLevels[id] ?? .normal
                    if level > previous && level > worstNewAlert {
                        worstNewAlert = level
                    }
                }
                lastAlertedBatteryLevels = nextLevels
                if worstNewAlert > .normal && store.kit.preferences.lowBatteryHapticEnabled {
                    #if canImport(UIKit)
                    let generator = UINotificationFeedbackGenerator()
                    generator.notificationOccurred(worstNewAlert == .critical ? .error : .warning)
                    #endif
                }
            }
        }
        .tint(isDimmed ? Color(white: 0.58) : nil)
        .preferredColorScheme(.dark)
    }

    private var stopAllDialogTitle: String {
        let count = store.pendingStopAllPlan?.targetCameraIDs.count ?? 0
        return "Stop recording on \(count) camera\(count == 1 ? "" : "s")?"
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
                Button("Retry Load") {
                    _ = store.retryLoadShowKit()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Reset Show Kit", role: .destructive) {
                    confirmResetShowKit = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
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
            Button(isGPSBlock ? "Retry Cleanup" : "Retry Save") {
                _ = store.retryFailedTakeSaves()
            }
            .buttonStyle(.borderedProminent)
            .tint(isGPSBlock ? .red : .orange)
            .controlSize(.small)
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

                    Divider()

                    Button {
                        showingAboutSheet = true
                    } label: {
                        Label("About StageCam", systemImage: "info.circle")
                    }
                } label: {
                    Label("Show Tools", systemImage: "slider.horizontal.3")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Show tools: presets, stealth, director, clips, and about")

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
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.16), in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Controls view, active")
            .accessibilityAddTraits(.isSelected)

            Button {
                showingWoodstockMosaic = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x2.fill")
                        .font(.caption.weight(.semibold))
                    Text("Woodstock")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(store.allOrderedSessions.isEmpty ? Color.white.opacity(0.32) : Color.white.opacity(0.86))
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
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
                Text("Woodstock")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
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
        .disabled(store.allOrderedSessions.isEmpty)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Open pure-video Woodstock mosaic")
    }

    /// Compact-width secondary bar keeping Presets, Stealth, Director, Clips, Preferences, and About
    /// cleanly separated with >= 44 pt hit targets and zero navigation-bar truncation on iPhone widths.
    private var compactUtilityBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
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
                    showingDirectSoftAPSheet = true
                } label: {
                    compactUtilityChip(title: "Direct Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Direct Camera Wi-Fi SoftAP mode")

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

                Button {
                    showingAboutSheet = true
                } label: {
                    compactUtilityChip(title: "About", systemImage: "info.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("About StageCam")
            }
        }
    }

    private var activityLogAccessibilityLabel: String {
        let unread = store.notifications.unreadAlertCount
        if unread > 0 {
            return "Activity Log, \(unread) unread warning\(unread == 1 ? "" : "s")"
        }
        return "Activity Log"
    }

    private var compactActivityLogChip: some View {
        let unread = store.notifications.unreadAlertCount
        return HStack(spacing: 4) {
            Image(systemName: "list.bullet.rectangle")
                .font(.caption2.weight(.semibold))
            Text("Log")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
            if unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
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
    }

    private func compactUtilityChip(title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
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
        return VStack(spacing: rowSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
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
        return VStack(spacing: 8) {
            if recordingCount > 0 || (store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil) {
                TypedCuePadView(
                    style: .controlsBar,
                    markerCount: store.activeTake?.markers.count ?? 0,
                    sloMoCameraSummary: store.sloMoCandidateCameraSummary,
                    notificationLifespan: store.kit.preferences.notificationLifespan,
                    onTapCue: { cueType in
                        store.addCueMarkerWithOutcome(type: cueType)
                    }
                )
            }

            HStack(spacing: 10) {
                Button {
                    Task { await store.startAllEligible() }
                } label: {
                    Label(
                        store.isGroupCommandInFlight ? "Working…" : "Start All (\(startCount))",
                        systemImage: "record.circle.fill"
                    )
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : AuditoriumPalette.crimsonTransportTint)
                .disabled(store.isGroupCommandInFlight || startCount == 0)
                .accessibilityLabel("Start recording on \(startCount) eligible cameras")

                Button {
                    _ = store.prepareStopAll(presenter: .controller)
                } label: {
                    Label("Stop All (\(stopCount))", systemImage: "stop.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(Color(white: isDimmed ? 0.20 : 0.24))
                .disabled(store.isGroupCommandInFlight || stopCount == 0)
                .accessibilityLabel("Stop recording on \(stopCount) rolling cameras")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(white: isDimmed ? 0.05 : 0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    recordingCount > 0
                        ? (isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.45) : AuditoriumPalette.crimsonBorder.opacity(0.75))
                        : Color.white.opacity(0.10),
                    lineWidth: 1
                )
        )
    }

    @ViewBuilder
    private var directSoftAPBanner: some View {
        if let direct = store.directSoftAP.activeSession {
            HStack(spacing: 8) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Direct Wi-Fi: \(direct.cameraName) (\(direct.gatewayHost))")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("SHOW kit credentials untouched")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if store.activeDirectDJISession != nil {
                    Button("Clips") {
                        showingMediaOffloadSheet = true
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .controlSize(.small)
                }
                Button("Manage") {
                    showingDirectSoftAPSheet = true
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Disconnect", role: .destructive) {
                    Task { await store.directSoftAP.disconnectDirectSoftAP() }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.directSoftAP.state.isBusy)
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
        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: store.localStationIP == nil ? "wifi.slash" : (subnetAudit.isMismatch ? "wifi.exclamationmark" : "wifi"))
                    .foregroundStyle(store.localStationIP != nil && !subnetAudit.isMismatch ? wifiGoodColor : .orange)
                Text(displayNetworkName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isDimmed ? .secondary : .primary)
                if let ip = store.localStationIP {
                    if !isDimmed || subnetAudit.isMismatch {
                        Text(ip)
                            .font(.caption2.monospaced())
                            .foregroundStyle(subnetAudit.isMismatch ? .orange : .secondary)
                    }
                    if subnetAudit.isMismatch {
                        Text("Wrong Wi-Fi?")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.orange)
                    }
                } else {
                    Text("Not joined")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                if store.disconnectedCount > 0 || store.isConnectingAll {
                    Button {
                        Task { await store.connectAllOffline() }
                    } label: {
                        if store.isConnectingAll {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Connecting…")
                                    .font(.caption2.weight(.semibold))
                            }
                        } else {
                            Label("Connect All (\(store.disconnectedCount))", systemImage: "bolt.horizontal.fill")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : .blue)
                    .controlSize(.mini)
                    .disabled(store.isConnectingAll || store.commissioningStatus != nil)
                    .accessibilityLabel("Connect all \(store.disconnectedCount) offline cameras")
                }
                if lowBatteryCount > 0 {
                    Label("\(lowBatteryCount) low batt", systemImage: "battery.25")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
                if !lowStorageSessions.isEmpty {
                    let fullCount = lowStorageSessions.filter { $0.telemetry.storageAlertLevel == .full }.count
                    let lowOnlyCount = lowStorageSessions.count - fullCount
                    if fullCount > 0 {
                        Label("\(fullCount) card full", systemImage: "internaldrive.fill")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.red)
                    }
                    if lowOnlyCount > 0 {
                        Label("\(lowOnlyCount) low card", systemImage: "internaldrive")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                }
                let audit = store.frameRateAudit
                if audit.isWarning {
                    Label("FPS Mismatch", systemImage: "film.stack")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                } else if !isDimmed && audit.isInfoNotice {
                    Label(audit.harmonicBadgeLabel, systemImage: "film.stack")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if !isDimmed && audit.isOverrideActive {
                    Button {
                        _ = store.resetAllMixedFrameRateOverrides()
                    } label: {
                        Label("Mixed FPS (Override)", systemImage: "film.stack")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mixed frame rate override active. Tap to reset override.")
                }
                if !isDimmed || connectedCount < store.allOrderedSessions.count {
                    Label("\(connectedCount)/\(store.allOrderedSessions.count) online", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if recordingCount > 0 {
                    Label("\(recordingCount) REC", systemImage: "record.circle.fill")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 10))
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
                HStack(spacing: 8) {
                    Button {
                        Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
                    } label: {
                        Label("Align All Idle (\(suggestedFPS.label))", systemImage: "slider.horizontal.3")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tint.opacity(0.85))
                    .controlSize(.mini)
                    .disabled(store.isGroupCommandInFlight)

                    Button {
                        _ = store.setGlobalMixedFrameRateOverride(true)
                    } label: {
                        Text("Allow Intentional Override")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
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

    private func statusBanner(_ text: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(tint)
            Text(text).font(.caption)
            Spacer()
        }
        .padding(10)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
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

private struct WireLogTarget: Identifiable {
    let id: UUID
    let nickname: String
    let entries: [CommandTimingEntry]
}

private struct WoodstockManagedCameraTile: View {
    let store: StageControllerStore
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

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities }
    private var batteryAlert: BatteryAlertLevel {
        session.linkStatus.isConnected
            ? session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
            : .normal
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
        switch tallyTone {
        case .recording:
            return isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.75) : AuditoriumPalette.crimsonBorder
        case .offline:
            return Color.white.opacity(0.08)
        case .unknown:
            return AuditoriumPalette.amberTally.opacity(0.65)
        case .stopped:
            if batteryAlert == .critical { return Color.orange.opacity(0.65) }
            return Color.white.opacity(isDimmed ? 0.08 : 0.14)
        }
    }

    private var frameBorderWidth: CGFloat {
        switch tallyTone {
        case .recording: 1.5
        case .unknown: 1.25
        case .stopped: batteryAlert == .critical ? 1.25 : 1
        case .offline: 1
        }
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

                phoneTelemetryBox

                if let message = session.commandStatusMessage ?? session.lastError {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(compactVertical ? 1 : 2)
                }

                Spacer(minLength: 0)

                phonePrimaryControlRow
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, compactVertical ? 8 : 14)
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
    }

    private var phoneTileHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            CameraBrandBadge(family: .iPhoneCamera, modelName: session.camera.modelName, dimmed: isDimmed)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(session.camera.nickname)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
                        .lineLimit(1)
                    if !isDimmed, let lens = session.activeLens {
                        Text(lens.shortLabel)
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.mint.opacity(0.18), in: Capsule())
                            .foregroundStyle(.mint)
                    }
                    if !isDimmed, let fpsLabel = session.telemetry.formattedFrameRate {
                        Text(session.camera.allowMixedFrameRateOverride ? "\(fpsLabel) OVR" : fpsLabel)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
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
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.22), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
                    }
                }
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.caption2)
                        .foregroundStyle(isDimmed ? Color(white: 0.42) : .secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            phoneOverflowMenu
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
    private var phoneTelemetryBox: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 10) {
            phoneRecordingBanner
            if showWifiRow {
                phoneWifiRow
            }
            phoneTelemetryRow
            if session.linkStatus.isConnected && store.isInlinePreviewSupported(for: session.cameraID) {
                InlinePhoneCameraPreviewSection(
                    store: store,
                    session: session,
                    isDimmed: isDimmed,
                    onExpand: onExpandPreview
                )
            }
            if session.linkStatus.isConnected && session.availableLenses.count > 1 && isStopped {
                phoneLensRow
            }
        }
    }

    @ViewBuilder
    private var phoneLensRow: some View {
        HStack(spacing: 6) {
            ForEach(session.availableLenses) { descriptor in
                let selected = session.activeLens == descriptor.lens
                Button(descriptor.displayLabel) {
                    Task { _ = await session.selectLens(descriptor.lens) }
                }
                .font(.caption2.weight(.bold).monospacedDigit())
                .buttonStyle(.borderedProminent)
                .tint(selected ? .mint.opacity(0.65) : Color(white: 0.18))
                .controlSize(.mini)
                .disabled(isBusy)
            }
            Spacer(minLength: 0)
            if let frag = session.movieFragmentIntervalSeconds {
                Text("\(Int(frag))s frag")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var phoneRecordingBanner: some View {
        let recColor: Color = isDimmed ? Color(red: 0.82, green: 0.24, blue: 0.24) : .red
        let (icon, label, color): (String, String, Color) = switch session.telemetry.recording {
        case .recording(let sec):
            ("record.circle.fill", sec.map { String(format: "REC  %02d:%02d", $0 / 60, $0 % 60) } ?? "REC", recColor)
        case .stopped:
            ("stop.circle", "STOPPED", Color(white: isDimmed ? 0.56 : 0.78))
        case .unknown:
            ("exclamationmark.triangle.fill", "UNKNOWN", .orange)
        }
        return HStack(spacing: 6) {
            Image(systemName: icon).font(.title3.weight(.bold))
            Text(label).font(.title3.weight(.heavy).monospacedDigit())
            Spacer()
            if let tc = session.timecode {
                Text(tc)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(color)
    }

    private var phoneWifiRow: some View {
        let port = session.camera.lastKnownPort ?? PhoneCameraProtocol.defaultPort
        let (icon, tint, label): (String, Color, String) = switch session.linkStatus {
        case .connected(let host):
            ("wifi", .green, "\(host):\(port)")
        case .connecting(let phase):
            ("wifi", .blue, phase)
        case .reconnecting(let attempt, let max):
            ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
        case .disconnected:
            ("wifi.slash", .secondary, session.camera.lastKnownHost.map { "\($0):\(port) · Offline" } ?? "Offline")
        }
        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(session.linkStatus.isConnected ? .primary : .secondary)
                .lineLimit(1)
            Spacer()
            if session.linkStatus.isConnected, let rtt = session.linkMetrics.lastCommandRTTMs {
                Text("\(rtt) ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(rtt > 500 ? .orange : .secondary)
            }
        }
    }

    private var phoneTelemetryRow: some View {
        HStack(spacing: 8) {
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
            }
            if let free = session.telemetry.storageFreeMB {
                let text = free < 1024 ? "\(free) MB" : String(format: "%.1f GB", Double(free) / 1024.0)
                Label(text, systemImage: "internaldrive")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(free < 1024 ? .red : (free < 5120 ? .orange : .secondary))
            }
            if let thermal = session.thermalState, thermal >= .serious {
                Label(thermal == .critical ? "Hot" : "Warm", systemImage: "thermometer.high")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(thermal == .critical ? .red : .orange)
            }
            Spacer(minLength: 0)
            if let os = session.telemetry.firmware {
                Text(os)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var phonePrimaryControlRow: some View {
        switch session.linkStatus {
        case .connected:
            if isRecording {
                Button {
                    stopTargetToken = (
                        token: TargetTakeToken(
                            connectionGeneration: session.connectionGeneration,
                            recordingEpoch: session.recordingEpoch
                        ),
                        takeID: session.activeTakeID
                    )
                    confirmStop = true
                } label: {
                    Label(
                        session.isCommandInFlight ? "Stopping…" : "Stop Recording",
                        systemImage: "stop.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(Color(white: isDimmed ? 0.20 : 0.24))
                .disabled(isBusy)
            } else if isStopped {
                Button {
                    Task { await session.startRecording() }
                } label: {
                    Label(
                        session.isCommandInFlight ? "Starting…" : "Start Recording",
                        systemImage: "record.circle"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : AuditoriumPalette.crimsonTransportTint)
                .disabled(isBusy)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("Waiting for iPhone status…")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

        case .connecting, .reconnecting:
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                        .font(.subheadline.weight(.medium))
                }
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 10))

                Button("Cancel") { session.disconnect() }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 46)
            }

        case .disconnected:
            Button {
                Task { await store.connectCamera(session.cameraID) }
            } label: {
                Label("Connect", systemImage: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : .blue)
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

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isRestoring: Bool { store.isRestoringCamera(session.cameraID) }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities || isRestoring }
    private var batteryAlert: BatteryAlertLevel {
        session.linkStatus.isConnected
            ? session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
            : .normal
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
        switch tallyTone {
        case .recording:
            return isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.75) : AuditoriumPalette.crimsonBorder
        case .offline:
            return Color.white.opacity(0.08)
        case .unknown:
            return AuditoriumPalette.amberTally.opacity(0.65)
        case .stopped:
            if batteryAlert == .critical { return Color.orange.opacity(0.65) }
            return Color.white.opacity(isDimmed ? 0.08 : 0.14)
        }
    }

    private var frameBorderWidth: CGFloat {
        switch tallyTone {
        case .recording: 1.5
        case .unknown: 1.25
        case .stopped: batteryAlert == .critical ? 1.25 : 1
        case .offline: 1
        }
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

                stageBox
                djiInlinePreviewRow
                opticalLensRow

                if let message = session.commandStatusMessage ?? session.lastError {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(compactVertical ? 1 : 2)
                }

                Spacer(minLength: 0)

                // Primary action row (>= 46 pt targets, bottom-aligned across uneven row partners)
                primaryControlRow
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, compactVertical ? 8 : 14)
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
        HStack(alignment: .center, spacing: 8) {
            CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(session.camera.nickname)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
                        .lineLimit(1)
                    if !session.camera.isHardwareVerified {
                        Button {
                            Task { await session.runCapabilityTest() }
                        } label: {
                            Text(session.isTestingCapabilities ? "Testing…" : "Unverified")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.22), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
                        .accessibilityLabel("Verify \(session.camera.nickname) with 3 second test")
                    }
                }
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.caption2)
                        .foregroundStyle(isDimmed ? Color(white: 0.42) : .secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            tileOverflowMenu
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

    private var stageBox: some View {
        let fwStatus = store.firmwareStatus(for: session)
        let fwChanged = store.hasFirmwareChangedSinceTest(for: session)
        let showFirmware = (!isDimmed || fwChanged) && fwStatus != .unknown

        return VStack(alignment: .leading, spacing: compactVertical ? 5 : 11) {
            recordingBanner

            if !metadataPills.isEmpty || showFirmware {
                metadataAndFirmwareRow(
                    pills: metadataPills,
                    fwStatus: showFirmware ? fwStatus : .unknown,
                    fwChanged: fwChanged
                )
            }

            // Live Wi-Fi connection health & speed row (hidden in Dim Mode while link is healthy)
            if showWifiHealthRow {
                wifiHealthRow
            }

            // Battery, ETA, and storage/remaining record time row
            telemetryStrip

            // Isolated stereo audio level meters (zero re-render cost on parent tile)
            AudioMeterBar(session: session, dimmed: isDimmed)
        }
    }

    @ViewBuilder
    private var djiInlinePreviewRow: some View {
        if session.linkStatus.isConnected && store.isInlinePreviewSupported(for: session.cameraID) {
            InlineDJICameraPreviewSection(
                store: store,
                session: session,
                isDimmed: isDimmed,
                isCoveredByModal: isPreviewLayerCovered,
                onExpand: onExpandPreview
            )
        }
    }

    @ViewBuilder
    private var opticalLensRow: some View {
        if session.availableOpticalLenses.count > 1 {
            OpticalLensPillBar(
                cameraName: session.camera.nickname,
                options: session.opticalLensOptions,
                activeLens: session.activeOpticalLens,
                pendingLensID: session.pendingOpticalLensID,
                isZoomBusy: session.isZoomCommandInFlight,
                zoomWriteBlockReason: session.opticalLensProfile.zoomWriteBlockReason(in: session.opticalCaptureContext),
                currentZoomFactor: session.currentZoomFactor,
                isInteractive: session.linkStatus.isConnected
                    && !session.isInPlaybackMode
                    && !session.isPlaybackExitUncertain,
                showCameraLabel: false,
                onSelect: { lens in
                    Task { _ = await session.selectOpticalLens(lens) }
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
        let recBadgeColor: Color = isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge
        let timerColor: Color = isDimmed ? Color(white: 0.78) : AuditoriumPalette.timerText

        return HStack(spacing: 7) {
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
                }
                if let sec {
                    Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(timerColor)
                }
            case .stopped:
                Image(systemName: "stop.circle")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Color(white: isDimmed ? 0.50 : 0.72))
                Text("STOPPED")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(Color(white: isDimmed ? 0.56 : 0.78))
            case .unknown:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(AuditoriumPalette.amberTally)
                Text("UNKNOWN")
                    .font(.headline.weight(.bold))
                    .tracking(0.4)
                    .foregroundStyle(AuditoriumPalette.amberTally)
            }
            Spacer(minLength: 4)
            TimecodeBadge(session: session)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.camera.nickname) status \(accessibilityStateLabel)")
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
                    .foregroundStyle(Color(white: 0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
                    .lineLimit(1)
            }

            if let color = pills.colorLabel {
                Text(color)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color(white: 0.78))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
                    .lineLimit(1)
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
                .font(.system(size: 9, weight: .semibold))
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
        }
        .foregroundStyle(Color.cyan.opacity(0.95))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(AuditoriumPalette.zoomPillSurface, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(AuditoriumPalette.zoomPillBorder, lineWidth: 0.75)
        )
        .lineLimit(1)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .padding(.vertical, compactVertical ? -10 : -8)
    }

    private var wifiHealthRow: some View {
        let metrics = session.linkMetrics
        let (icon, tint, label): (String, Color, String) = switch session.linkStatus {
        case .connected(let host):
            switch metrics.health {
            case .good:
                ("wifi", .green, "\(host) · \(metrics.formattedRate)")
            case .fair:
                ("wifi", .yellow, "\(host) · \(metrics.formattedRate)")
            case .degraded:
                ("wifi.exclamationmark", .orange, "\(host) · Degraded")
            case .offline:
                ("wifi.slash", .secondary, host)
            }
        case .connecting(let phase):
            ("wifi", .blue, phase)
        case .reconnecting(let attempt, let max):
            ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
        case .disconnected:
            ("wifi.slash", .secondary, session.camera.lastKnownHost.map { "\($0) · Offline" } ?? "Offline")
        }

        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(session.linkStatus.isConnected ? .primary : .secondary)
                .lineLimit(1)
            Spacer()
            if session.linkStatus.isConnected {
                if let rtt = metrics.lastCommandRTTMs {
                    Text("\(rtt) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(rtt > 500 ? .orange : .secondary)
                } else if metrics.datagramsPerSecond > 0 {
                    Text("\(metrics.datagramsPerSecond) pkt/s")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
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
                        .font(.system(size: 9, weight: .heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.24), in: Capsule())
                } else if alert == .warning {
                    Text("LOW")
                        .font(.system(size: 9, weight: .bold))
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
                        .font(.system(size: 9, weight: .heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.28), in: Capsule())
                } else if alert == .critical {
                    Text("LOW")
                        .font(.system(size: 9, weight: .heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.24), in: Capsule())
                } else if alert == .warning {
                    Text("LOW")
                        .font(.system(size: 9, weight: .bold))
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

    @ViewBuilder
    private var primaryControlRow: some View {
        switch session.linkStatus {
        case .connected:
            HStack(spacing: 10) {
                if isRecording {
                    Button {
                        stopTargetToken = TargetTakeToken(
                            connectionGeneration: session.connectionGeneration,
                            recordingEpoch: session.recordingEpoch
                        )
                        confirmStop = true
                    } label: {
                        Label(
                            session.isStopBlockedByCommandInFlight ? "Stopping…" : "Stop Recording",
                            systemImage: "stop.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 10))
                    .tint(Color(white: isDimmed ? 0.20 : 0.24))
                    .disabled(session.isStopBlockedByCommandInFlight || session.isTestingCapabilities || isRestoring)
                    .accessibilityLabel("Stop recording on \(session.camera.nickname)")
                } else if isStopped {
                    Button {
                        Task { await session.startRecording() }
                    } label: {
                        Label(
                            session.isCommandInFlight ? "Starting…" : "Start Recording",
                            systemImage: "record.circle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 10))
                    .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : AuditoriumPalette.crimsonTransportTint)
                    .disabled(isBusy)
                    .accessibilityLabel("Start recording on \(session.camera.nickname)")
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("Waiting for camera state…")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
            }

        case .connecting, .reconnecting:
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.linkStatus.isAttemptingConnection ? "Connecting…" : "")
                        .font(.subheadline.weight(.medium))
                }
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 10))

                Button("Cancel") { session.disconnect() }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 46)
            }

        case .disconnected:
            Button {
                Task { await store.connectCamera(session.cameraID) }
            } label: {
                Label(isRestoring ? "Restoring AP…" : "Connect", systemImage: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : .blue)
            .disabled(isRestoring)
            .accessibilityLabel("Connect \(session.camera.nickname)")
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
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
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

    var body: some View {
        if let levels = session.audioLevels,
            levels.leftDBFS != nil || levels.rightDBFS != nil
        {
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
            .accessibilityLabel("Audio meter active")
        }
    }

    private func meterChannel(label: String, dbfs: Double, peakDBFS: Double?) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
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
                .font(.system(size: 8.5, weight: .black, design: .rounded))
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

private struct ShowNetworkSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var ssid = ""
    @State private var password = ""
    @State private var showPassword = false
    @State private var passwordEdited = false
    @State private var keychainReadError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Wi-Fi Network Name (SSID)", text: $ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Group {
                            if showPassword {
                                TextField("Password (stored in Keychain)", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("Password (stored in Keychain)", text: $password)
                            }
                        }
                        .onChange(of: password) { _, _ in passwordEdited = true }

                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                    }
                } header: {
                    Text("Show Wi-Fi Network")
                } footer: {
                    Text("Works with any 5 GHz Wi-Fi router or travel router (channel 149–165 recommended for Osmo Nano; AP isolation and 802.11k/v off).")
                }
                if let keychainReadError {
                    Section {
                        Text("Could not read existing password from Keychain (\(keychainReadError)). Leave password untouched to keep existing secret, or type a new one to replace it.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if let error = store.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    Text("Passwords are stored only in iOS Keychain on this device and are never written to disk JSON or git.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .consoleFormStyle()
            .navigationTitle("Show Network")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let passwordToWrite: String? = (keychainReadError != nil && !passwordEdited) ? nil : password
                        if store.saveShowNetwork(ssid: ssid, password: passwordToWrite) {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                ssid = store.kit.showNetworkSSID
                do {
                    password = try store.loadShowNetworkPassword() ?? ""
                    keychainReadError = nil
                } catch {
                    password = ""
                    keychainReadError = error.localizedDescription
                }
                passwordEdited = false
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    showPassword = false
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct AddCameraSheet: View {
    enum CameraKindTab: String, CaseIterable {
        case dji = "DJI Camera"
        case iphone = "iPhone Node"
    }

    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: CameraKindTab = .dji
    @State private var nickname = ""
    @State private var selectedRole = "Wide"
    @State private var customRole = ""
    @State private var roleEdited = false
    @State private var manualIP = ""
    @State private var manualPort = String(PhoneCameraProtocol.defaultPort)
    @State private var phonePasscode = ""
    @State private var manualModel = "Osmo Pocket 4 Pro"

    private let modelOptions = ["Osmo Pocket 4 Pro", "Osmo Pocket 3", "Osmo Nano"]

    private var resolvedRole: String {
        selectedRole == "Custom…" ? customRole : selectedRole
    }

    private func submittedRole(forExistingBLE bleID: UUID) -> String {
        if !roleEdited, store.kit.cameras.contains(where: { $0.bleIdentifier == bleID }) {
            return ""
        }
        return resolvedRole
    }

    private func submittedRole(forExistingHost host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !roleEdited, store.kit.cameras.contains(where: { $0.lastKnownHost == trimmed }) {
            return ""
        }
        return resolvedRole
    }

    private var parsedManualPort: UInt16 {
        UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? PhoneCameraProtocol.defaultPort
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Camera Type", selection: $selectedKind) {
                        ForEach(CameraKindTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(store.isCommissioning)
                }

                if let status = store.commissioningStatus {
                    Section("Connecting") {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(status)
                                .font(.caption)
                        }
                    }
                }

                if let error = store.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section("Name & Role") {
                    TextField("Nickname (optional)", text: $nickname)
                    Picker("Role", selection: $selectedRole) {
                        ForEach(recitalRolePresets, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: selectedRole) { _, _ in roleEdited = true }
                    if selectedRole == "Custom…" {
                        TextField("Custom role", text: $customRole)
                            .onChange(of: customRole) { _, _ in roleEdited = true }
                    }
                }
                .disabled(store.isCommissioning)

                if selectedKind == .dji {
                    djiSections
                } else {
                    iphoneSections
                }
            }
            .consoleFormStyle()
            .navigationTitle("Add Camera")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        store.stopBLEScan()
                        store.stopPhoneBonjourBrowse()
                        dismiss()
                    }
                    .disabled(store.isCommissioning)
                }
            }
            .onChange(of: selectedKind) { _, next in
                if next == .iphone {
                    store.stopBLEScan()
                    store.startPhoneBonjourBrowse()
                } else {
                    store.stopPhoneBonjourBrowse()
                }
            }
            .onDisappear {
                store.stopBLEScan()
                store.stopPhoneBonjourBrowse()
            }
        }
        .interactiveDismissDisabled(store.isCommissioning)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var djiSections: some View {
        Section {
            if store.isScanningBLE {
                HStack {
                    ProgressView()
                    Text("Scanning nearby DJI cameras…")
                        .font(.caption)
                    Spacer()
                    Button("Stop") { store.stopBLEScan() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else {
                Button("Scan Nearby DJI Cameras") {
                    store.startBLEScan()
                }
                .disabled(store.isCommissioning)
            }

            ForEach(store.discoveredCameras) { camera in
                Button {
                    Task {
                        if let outcome = await store.addCameraByCommissioning(
                            camera,
                            nickname: nickname,
                            role: submittedRole(forExistingBLE: camera.id)
                        ), outcome.connected {
                            dismiss()
                        }
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(camera.name)
                        Text(camera.modelName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(store.isCommissioning)
            }
        } header: {
            Text("Join via Bluetooth (Recommended)")
        } footer: {
            Text("Force-close DJI Mimo and OpenPocketCine on all nearby devices. Approve any pairing prompt on the camera screen.")
        }

        Section("Manual IP Fallback (Already on Show Wi-Fi)") {
            Picker("Model", selection: $manualModel) {
                ForEach(modelOptions, id: \.self) { Text($0).tag($0) }
            }
            TextField("Camera IP (e.g. 192.168.8.203)", text: $manualIP)
                .keyboardType(.decimalPad)
            Button("Connect by IP") {
                Task {
                    if let outcome = await store.addCameraByManualIP(
                        host: manualIP,
                        nickname: nickname,
                        role: submittedRole(forExistingHost: manualIP),
                        modelName: manualModel
                    ), outcome.connected {
                        dismiss()
                    }
                }
            }
            .disabled(
                store.isCommissioning
                    || manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }

    @ViewBuilder
    private var iphoneSections: some View {
        Section {
            SecureField("LAN Passcode (if set on iPhone)", text: $phonePasscode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Optional Node Passcode")
        } footer: {
            Text("Stored only in iOS Keychain on this controller; leave blank if the iPhone node has no passcode.")
        }

        Section {
            if store.isBrowsingPhoneNodes {
                HStack {
                    ProgressView()
                    Text("Discovering StageCam iPhones (\(PhoneCameraProtocol.serviceType))…")
                        .font(.caption)
                    Spacer()
                    Button("Stop") { store.stopPhoneBonjourBrowse() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else {
                Button("Discover iPhone Camera Nodes") {
                    store.startPhoneBonjourBrowse()
                }
                .disabled(store.isCommissioning)
            }

            ForEach(store.discoveredPhoneNodes) { node in
                Button {
                    Task {
                        let token: String? = phonePasscode.isEmpty ? nil : phonePasscode
                        if let outcome = await store.addPhoneCameraFromDiscovery(
                            node,
                            nickname: nickname,
                            role: resolvedRole,
                            authToken: token
                        ), outcome.connected {
                            dismiss()
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.displayName)
                        Text([node.modelName, node.port.map { "port \($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(store.isCommissioning)
            }
        } header: {
            Text("Bonjour Discovery (Recommended)")
        } footer: {
            Text("Open StageCam on the iPhone (Camera Node mode) on the same 5 GHz show Wi-Fi network.")
        }

        Section("Manual IP:Port Fallback") {
            TextField("iPhone IP (e.g. 192.168.8.150)", text: $manualIP)
                .keyboardType(.decimalPad)
            TextField("TCP Port (default \(PhoneCameraProtocol.defaultPort))", text: $manualPort)
                .keyboardType(.numberPad)
            Button("Connect iPhone by IP") {
                Task {
                    let token: String? = phonePasscode.isEmpty ? nil : phonePasscode
                    if let outcome = await store.addPhoneCameraByManualIP(
                        host: manualIP,
                        port: parsedManualPort,
                        nickname: nickname,
                        role: submittedRole(forExistingHost: manualIP),
                        authToken: token
                    ), outcome.connected {
                        dismiss()
                    }
                }
            }
            .disabled(
                store.isCommissioning
                    || manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }
}

private struct EditCameraSheet: View {
    let store: StageControllerStore
    let camera: KitCamera
    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var selectedRole = "Wide"
    @State private var customRole = ""
    @State private var host = ""
    @State private var initialHost = ""
    @State private var portText = ""
    @State private var phonePasscode = ""
    @State private var passcodeEdited = false
    @State private var allowMixedFPSOverride = false

    private var resolvedRole: String {
        selectedRole == "Custom…" ? customRole : selectedRole
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera Identity") {
                    TextField("Nickname", text: $nickname)
                    Picker("Role", selection: $selectedRole) {
                        ForEach(recitalRolePresets, id: \.self) { Text($0).tag($0) }
                    }
                    if selectedRole == "Custom…" {
                        TextField("Custom role", text: $customRole)
                    }
                    TextField("Last Known IP (optional)", text: $host)
                        .keyboardType(.decimalPad)
                    if camera.family == .iPhoneCamera {
                        TextField("TCP Port", text: $portText)
                            .keyboardType(.numberPad)
                        SecureField("LAN Passcode (optional, Keychain)", text: $phonePasscode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: phonePasscode) { _, _ in passcodeEdited = true }
                    }
                }
                Section {
                    Toggle("Allow Different Frame Rate (Slow-Mo B-Cam)", isOn: $allowMixedFPSOverride)
                } header: {
                    Text("Frame Rate Override")
                } footer: {
                    Text("Suppresses pre-roll FPS mismatch warnings for this camera (for example, keeping a 60p slow-motion B-cam alongside 30p cameras) and records the override in show-take.json.")
                }
                if let error = store.lastError {
                    Section {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .consoleFormStyle()
            .navigationTitle("Edit \(camera.nickname)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                        let hostUpdate: String? = trimmedHost == initialHost ? nil : trimmedHost
                        let parsedPort: UInt16? = camera.family == .iPhoneCamera
                            ? UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
                            : nil
                        if camera.family == .iPhoneCamera && passcodeEdited {
                            store.savePhoneAuthToken(phonePasscode, for: camera.id)
                        }
                        if store.updateCamera(
                            camera.id,
                            nickname: nickname,
                            role: resolvedRole,
                            host: hostUpdate,
                            port: parsedPort,
                            allowMixedFrameRateOverride: allowMixedFPSOverride
                        ) {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                nickname = camera.nickname
                let currentHost = camera.lastKnownHost ?? ""
                host = currentHost
                initialHost = currentHost
                portText = String(camera.lastKnownPort ?? PhoneCameraProtocol.defaultPort)
                phonePasscode = camera.family == .iPhoneCamera ? (store.loadPhoneAuthToken(for: camera.id) ?? "") : ""
                passcodeEdited = false
                allowMixedFPSOverride = camera.allowMixedFrameRateOverride
                if recitalRolePresets.contains(camera.role) && camera.role != "Custom…" {
                    selectedRole = camera.role
                } else if camera.role.isEmpty {
                    selectedRole = "Wide"
                } else {
                    selectedRole = "Custom…"
                    customRole = camera.role
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct WireLogSheet: View {
    let target: WireLogTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if target.entries.isEmpty {
                    Text("No commands sent yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(target.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(entry.elapsedMilliseconds) ms] \(entry.command) → \(entry.stage)")
                                .font(.caption.monospaced().weight(.semibold))
                            if let detail = entry.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(target.nickname) Wire Log")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
