import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private let recitalRolePresets = ["Wide", "Close-up", "Stage / Piano", "Handheld", "Overhead", "Custom…"]

/// Dark, low-brightness Woodstock-style split-screen mosaic controller for iPad mini 5.
/// Shows all camera angles simultaneously in framed boxes without scrolling.
struct ControllerView: View {
    let store: StageControllerStore
    var roleOverride: DeviceRoleOverride = .auto
    var onRoleOverrideChanged: (DeviceRoleOverride) -> Void = { _ in }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showingNetworkSheet = false
    @State private var showingPreferencesSheet: Bool
    @State private var showingWoodstockMosaic: Bool
    @State private var showingAddCameraSheet = false
    @State private var showingMediaOffloadSheet = false
    @State private var showingAboutSheet = false
    @State private var editingCamera: KitCamera?
    @State private var inspectorSession: DJIStationSession?
    @State private var wireLogTarget: WireLogTarget?
    @State private var lastAlertedBatteryLevels: [UUID: BatteryAlertLevel] = [:]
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

    private var gridColumns: [GridItem] {
        let count = (dynamicTypeSize.isAccessibilitySize || store.kit.preferences.controlsLayout == .list) ? 1 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 6), count: count)
    }

    private var useAsymmetricMosaic: Bool {
        store.kit.preferences.controlsLayout == .asymmetric
            && !dynamicTypeSize.isAccessibilitySize
            && horizontalSizeClass != .compact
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
            get: { store.pendingStopAllPlan != nil },
            set: { presented in
                if !presented { store.cancelStopAll() }
            }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 8) {
                    compactTopBar
                    if let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID) {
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
                    if let error = store.lastError {
                        statusBanner(error, tint: .orange)
                    }
                    if let groupSummary = store.lastGroupSummary {
                        groupSummaryBanner(
                            groupSummary,
                            succeeded: store.lastGroupOutcomeSucceeded,
                            exclusions: store.lastGroupExclusions
                        )
                    }
                    if let presetSummary = store.lastPresetSummary {
                        statusBanner(presetSummary, tint: .blue)
                    }
                    if let stealthSummary = store.lastStealthSummary {
                        stealthSummaryBanner(stealthSummary)
                    }

                    if store.allOrderedSessions.isEmpty {
                        emptyState
                        Spacer(minLength: 0)
                    } else {
                        ScrollView {
                            if useAsymmetricMosaic {
                                asymmetricWoodstockMosaic
                            } else {
                                LazyVGrid(columns: gridColumns, spacing: 6) {
                                    ForEach(store.allOrderedSessions, id: \.cameraID) { managed in
                                        WoodstockManagedCameraTile(
                                            store: store,
                                            managed: managed,
                                            onInspectDJI: { inspectorSession = $0 },
                                            isDimmed: isDimmed,
                                            onEdit: { editingCamera = managed.camera },
                                            onShowWireLog: {
                                                wireLogTarget = WireLogTarget(
                                                    id: managed.cameraID,
                                                    nickname: managed.camera.nickname,
                                                    entries: managed.commandLog
                                                )
                                            }
                                        )
                                    }
                                }
                            }
                        }

                        globalTransportBar
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .navigationTitle("StageCam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingNetworkSheet = true
                    } label: {
                        Label(displayNetworkName, systemImage: store.localStationIP != nil ? "wifi" : "wifi.slash")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingWoodstockMosaic = true
                    } label: {
                        Label("Woodstock", systemImage: "rectangle.split.2x2.fill")
                    }
                    .disabled(store.allOrderedSessions.isEmpty)
                    .accessibilityLabel("Open pure-video Woodstock mosaic")

                    Menu {
                        ForEach(store.kit.presets) { preset in
                            Button {
                                Task { _ = await store.applyPresetToAllIdle(preset) }
                            } label: {
                                Text("\(preset.name) (\(preset.summary))")
                            }
                        }
                    } label: {
                        Label("Presets", systemImage: "slider.horizontal.3")
                    }
                    .disabled(store.allOrderedSessions.isEmpty || store.isGroupCommandInFlight)
                    .accessibilityLabel("Apply pre-roll camera preset")

                    Button {
                        Task { _ = await store.applyAuditoriumStealthMode() }
                    } label: {
                        Label("Stealth", systemImage: "moon.fill")
                    }
                    .disabled(store.orderedSessions.isEmpty || store.isApplyingStealthMode || store.isGroupCommandInFlight)
                    .accessibilityLabel("Apply Auditorium Stealth Mode to all idle DJI cameras")

                    Button {
                        showingMediaOffloadSheet = true
                    } label: {
                        Label("Clips", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(store.orderedSessions.isEmpty)
                    .accessibilityLabel("Wireless clip and proxy offload")

                    Button {
                        showingPreferencesSheet = true
                    } label: {
                        Label("Preferences", systemImage: "gearshape")
                    }
                    Button {
                        showingAboutSheet = true
                    } label: {
                        Label("About StageCam", systemImage: "info.circle")
                    }
                    .accessibilityLabel("About StageCam")
                    Button {
                        showingAddCameraSheet = true
                    } label: {
                        Label("Add Camera", systemImage: "plus")
                    }
                }
            }
            .fullScreenCover(isPresented: $showingWoodstockMosaic) {
                WoodstockMosaicView(store: store, demoMode: demoMode)
            }
            .sheet(isPresented: $showingNetworkSheet, onDismiss: { store.refreshLocalStationIP() }) {
                ShowNetworkSheet(store: store)
            }
            .sheet(isPresented: $showingPreferencesSheet) {
                PreferencesView(
                    store: store,
                    roleOverride: roleOverride,
                    onRoleOverrideChanged: onRoleOverrideChanged,
                    onOpenShowNetwork: {
                        showingNetworkSheet = true
                    }
                )
            }
            .sheet(isPresented: $showingMediaOffloadSheet) {
                MediaOffloadView(store: store)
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
            .sheet(item: $editingCamera) { camera in
                EditCameraSheet(store: store, camera: camera)
            }
            .sheet(item: $inspectorSession) { session in
                CameraInspectorView(session: session)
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
                    store.cancelStopAll()
                }
            } message: {
                Text(stopAllDialogMessage)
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

    /// Woodstock-style asymmetric split-screen rows: wide hero + narrow B-cam alternating per row
    /// with razor-thin black hairline dividers on pure black. Uses a custom SwiftUI `Layout` so each
    /// row measures both tiles at their assigned widths and adopts the taller natural height.
    private var asymmetricWoodstockMosaic: some View {
        let sessions = store.allOrderedSessions
        let rows: [[ManagedCameraSession]] = stride(from: 0, to: sessions.count, by: 2).map { start in
            Array(sessions[start..<min(start + 2, sessions.count)])
        }
        return VStack(spacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                if row.count == 2 {
                    let leftFraction: CGFloat = rowIndex.isMultiple(of: 2) ? 0.58 : 0.42
                    AsymmetricWoodstockRowLayout(leftFraction: leftFraction, spacing: 4) {
                        WoodstockManagedCameraTile(
                            store: store,
                            managed: row[0],
                            onInspectDJI: { inspectorSession = $0 },
                            isDimmed: isDimmed,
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
                            onInspectDJI: { inspectorSession = $0 },
                            isDimmed: isDimmed,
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
                        onInspectDJI: { inspectorSession = $0 },
                        isDimmed: isDimmed,
                        onEdit: { editingCamera = solo.camera },
                        onShowWireLog: {
                            wireLogTarget = WireLogTarget(
                                id: solo.cameraID,
                                nickname: solo.camera.nickname,
                                entries: solo.commandLog
                            )
                        }
                    )
                }
            }
        }
    }

    private var globalTransportBar: some View {
        let eligibility = store.groupEligibility
        let startCount = eligibility.startCount
        let stopCount = eligibility.stopCount
        return VStack(spacing: 8) {
            if recordingCount > 0 || store.activeTake != nil {
                TypedCuePadView(
                    style: .controlsBar,
                    markerCount: store.activeTake?.markers.count ?? 0,
                    sloMoCameraSummary: store.sloMoCandidateCameraSummary,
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
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : Color(red: 0.62, green: 0.12, blue: 0.12))
                .disabled(store.isGroupCommandInFlight || startCount == 0)
                .accessibilityLabel("Start recording on \(startCount) eligible cameras")

                Button {
                    _ = store.prepareStopAll()
                } label: {
                    Label("Stop All (\(stopCount))", systemImage: "stop.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: isDimmed ? 0.20 : 0.24))
                .disabled(store.isGroupCommandInFlight || stopCount == 0)
                .accessibilityLabel("Stop recording on \(stopCount) rolling cameras")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(white: isDimmed ? 0.05 : 0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    recordingCount > 0
                        ? (isDimmed ? Color(red: 0.65, green: 0.16, blue: 0.16).opacity(0.45) : Color.red.opacity(0.45))
                        : Color.white.opacity(0.10),
                    lineWidth: 1
                )
        )
    }

    private func groupSummaryBanner(_ text: String, succeeded: Bool, exclusions: [GroupExclusion]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(succeeded ? .green : .orange)
                Text(text)
                    .font(.caption.weight(.semibold))
                Spacer()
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
                        .foregroundStyle(isDimmed ? Color(red: 0.82, green: 0.24, blue: 0.24) : .red)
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

/// Proportional two-column SwiftUI `Layout` for asymmetric Woodstock rows. Measures each tile at
/// its assigned width and gives the row the taller natural height so tiles never clip or overlap.
private struct AsymmetricWoodstockRowLayout: Layout {
    let leftFraction: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let totalWidth = proposal.width ?? 600
        let usable = max(0, totalWidth - spacing)
        let leftWidth = (usable * leftFraction).rounded(.down)
        let rightWidth = max(0, usable - leftWidth)
        let leftSize = subviews[0].sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        let rightSize = subviews[1].sizeThatFits(ProposedViewSize(width: rightWidth, height: nil))
        return CGSize(width: totalWidth, height: max(leftSize.height, rightSize.height))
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
    let onInspectDJI: (DJIStationSession) -> Void
    let isDimmed: Bool
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    var body: some View {
        switch managed {
        case .dji(let session):
            WoodstockCameraTile(
                store: store,
                session: session,
                onInspect: { onInspectDJI(session) },
                isDimmed: isDimmed,
                onEdit: onEdit,
                onShowWireLog: onShowWireLog
            )
        case .phone(let session):
            WoodstockPhoneCameraTile(
                store: store,
                session: session,
                isDimmed: isDimmed,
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
    let isDimmed: Bool
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var confirmStop = false
    @State private var stopTargetToken: (connection: UInt64, recording: UInt64, takeID: UUID?)?
    @State private var confirmRemove = false
    @State private var showingSinglePreviewSheet = false

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities }
    private var batteryAlert: BatteryAlertLevel {
        session.linkStatus.isConnected
            ? session.telemetry.batteryAlertLevel(preferences: store.kit.preferences)
            : .normal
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
        if isRecording {
            return isDimmed ? Color(red: 0.72, green: 0.18, blue: 0.18) : .red
        }
        if !session.linkStatus.isConnected { return Color.white.opacity(0.10) }
        if batteryAlert == .critical { return .orange }
        if session.telemetry.recording == .unknown { return .orange.opacity(0.7) }
        return Color.white.opacity(isDimmed ? 0.08 : 0.18)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                Menu {
                    Button { onEdit() } label: {
                        Label("Edit Name / Role / IP", systemImage: "pencil")
                    }
                    Button {
                        session.setInlinePreviewEnabled(!session.isInlinePreviewEnabled)
                    } label: {
                        Label(
                            session.isInlinePreviewEnabled ? "Hide Live Preview" : "Show Live Preview",
                            systemImage: session.isInlinePreviewEnabled ? "video.slash" : "video.fill"
                        )
                    }
                    .disabled(!session.linkStatus.isConnected)
                    Button {
                        if !session.isInlinePreviewEnabled {
                            session.setInlinePreviewEnabled(true)
                        }
                        showingSinglePreviewSheet = true
                    } label: {
                        Label("Open Large Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .disabled(!session.linkStatus.isConnected)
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
            }

            phoneTelemetryBox

            if let message = session.commandStatusMessage ?? session.lastError {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            phonePrimaryControlRow
        }
        .padding(12)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(frameBorderColor, lineWidth: isRecording ? 2.5 : 1)
        )
        .confirmationDialog(
            "Stop recording on \(session.camera.nickname)?",
            isPresented: $confirmStop,
            titleVisibility: .visible
        ) {
            Button("Stop Recording", role: .destructive) {
                guard let token = stopTargetToken,
                      token.connection == session.connectionGeneration,
                      token.recording == session.recordingEpoch,
                      token.takeID == session.activeTakeID,
                      isRecording
                else {
                    stopTargetToken = nil
                    return
                }
                let approvedTakeID = token.takeID
                stopTargetToken = nil
                Task { await session.stopRecording(expectedTakeID: approvedTakeID) }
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
        .sheet(isPresented: $showingSinglePreviewSheet) {
            PhoneSinglePreviewSheet(session: session)
        }
    }

    @ViewBuilder
    private var phoneTelemetryBox: some View {
        VStack(spacing: 7) {
            phoneRecordingBanner
            if showWifiRow {
                phoneWifiRow
            }
            phoneTelemetryRow
            if session.linkStatus.isConnected {
                phoneInlinePreviewSection
            }
            if session.linkStatus.isConnected && session.availableLenses.count > 1 && isStopped {
                phoneLensRow
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 112)
        .background(
            isRecording
                ? (isDimmed ? Color(red: 0.55, green: 0.10, blue: 0.10).opacity(0.12) : Color.red.opacity(0.12))
                : Color.black.opacity(isDimmed ? 0.85 : 0.75),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isRecording
                        ? (isDimmed ? Color(red: 0.72, green: 0.18, blue: 0.18).opacity(0.55) : Color.red.opacity(0.65))
                        : Color.white.opacity(0.08),
                    lineWidth: 1
                )
        )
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

    @ViewBuilder
    private var phoneInlinePreviewSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    session.setInlinePreviewEnabled(!session.isInlinePreviewEnabled)
                } label: {
                    Label(
                        session.isInlinePreviewEnabled ? "Hide Preview" : "Show Live Preview",
                        systemImage: session.isInlinePreviewEnabled ? "eye.slash" : "video.fill"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(session.isInlinePreviewEnabled ? .mint : .blue)
                .controlSize(.mini)
                .accessibilityLabel(session.isInlinePreviewEnabled ? "Hide live preview for \(session.camera.nickname)" : "Show live preview for \(session.camera.nickname)")

                Spacer()

                if session.isInlinePreviewEnabled {
                    Button {
                        showingSinglePreviewSheet = true
                    } label: {
                        Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.secondary)
                    .controlSize(.mini)
                    .accessibilityLabel("Expand live preview for \(session.camera.nickname)")
                }
            }

            if session.isInlinePreviewEnabled {
                ZStack {
                    Color.black
                    if session.previewState == .pausedForThermal {
                        VStack(spacing: 4) {
                            Image(systemName: "thermometer.high")
                                .foregroundStyle(.orange)
                            Text("Preview paused (thermal)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else if session.previewState == .streaming,
                              let jpeg = session.latestPreviewJPEG,
                              let image = UIImage(data: jpeg)
                    {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        VStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.secondary)
                            Text("Waiting for preview frames…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isRecording ? Color.red : Color.mint)
                            .frame(width: 6, height: 6)
                        Text(isRecording ? "REC" : "LIVE")
                            .font(.system(size: 9, weight: .bold))
                        if let lens = session.activeLens {
                            Text("· \(lens.shortLabel)")
                                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .padding(6)
                }
                .onTapGesture {
                    showingSinglePreviewSheet = true
                }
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
                        connection: session.connectionGeneration,
                        recording: session.recordingEpoch,
                        takeID: session.activeTakeID
                    )
                    confirmStop = true
                } label: {
                    Label(
                        session.isCommandInFlight ? "Stopping…" : "Stop Recording",
                        systemImage: "stop.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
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
                    .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : Color(red: 0.55, green: 0.14, blue: 0.14))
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

/// One framed box in the Woodstock split-screen mosaic.
/// Reserves bright red strictly for confirmed REC; keeps Disconnect/Edit/Restore/Remove in a menu.
private struct WoodstockCameraTile: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let onInspect: () -> Void
    let isDimmed: Bool
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var confirmStop = false
    @State private var stopTargetToken: (connection: UInt64, recording: UInt64)?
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
        if isRecording {
            return isDimmed ? Color(red: 0.72, green: 0.18, blue: 0.18) : .red
        }
        if !session.linkStatus.isConnected { return Color.white.opacity(0.10) }
        if batteryAlert == .critical { return .orange }
        if session.telemetry.recording == .unknown { return .orange.opacity(0.7) }
        return Color.white.opacity(isDimmed ? 0.08 : 0.18)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: Brand badge + Name/Role + overflow menu
            HStack(alignment: .center, spacing: 8) {
                CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(session.camera.nickname)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
                            .lineLimit(1)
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
                Menu {
                    Button { onInspect() } label: {
                        Label("Camera Controls…", systemImage: "dial.medium")
                    }
                    .disabled(isRestoring)
                    Button { onEdit() } label: {
                        Label("Edit Name / Role / IP", systemImage: "pencil")
                    }
                    .disabled(isRestoring)
                    if !session.supportedZoomStops.isEmpty {
                        Menu {
                            ForEach(session.supportedZoomStops, id: \.self) { factor in
                                Button {
                                    Task { _ = await session.setZoom(factor: factor) }
                                } label: {
                                    let label = factor == floor(factor)
                                        ? "\(Int(factor))x"
                                        : String(format: "%.1fx", factor)
                                    if abs(session.currentZoomFactor - factor) < 0.05 {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            Label(
                                String(format: "Live Zoom (%.1fx)", session.currentZoomFactor),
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

            // Woodstock 16:9 "stage box": large glanceable REC / STOPPED / UNKNOWN display + live Wi-Fi & telemetry
            VStack(spacing: 7) {
                recordingBanner

                // Live Wi-Fi connection health & speed row (hidden in Dim Mode while link is healthy)
                if showWifiHealthRow {
                    wifiHealthRow
                }

                // Battery, ETA, storage/remaining record time, and firmware row
                telemetryStrip

                // Isolated stereo audio level meters (zero re-render cost on parent tile)
                AudioMeterBar(session: session, dimmed: isDimmed)
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 112)
            .background(
                isRecording
                    ? (isDimmed ? Color(red: 0.55, green: 0.10, blue: 0.10).opacity(0.12) : Color.red.opacity(0.12))
                    : Color.black.opacity(isDimmed ? 0.85 : 0.75),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        isRecording
                            ? (isDimmed ? Color(red: 0.72, green: 0.18, blue: 0.18).opacity(0.55) : Color.red.opacity(0.65))
                            : Color.white.opacity(0.08),
                        lineWidth: 1
                    )
            )

            // Multi-lens optical selector pills (hidden on single-lens cameras)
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

            if let message = session.commandStatusMessage ?? session.lastError {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            // Primary action row (>= 48 pt targets, safe separation, never restarts active recovery)
            primaryControlRow
        }
        .padding(12)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(frameBorderColor, lineWidth: isRecording ? 2.5 : 1)
        )
        .confirmationDialog(
            "Stop recording on \(session.camera.nickname)?",
            isPresented: $confirmStop,
            titleVisibility: .visible
        ) {
            Button("Stop Recording", role: .destructive) {
                guard let token = stopTargetToken,
                    token.connection == session.connectionGeneration,
                    token.recording == session.recordingEpoch,
                    isRecording
                else {
                    stopTargetToken = nil
                    return
                }
                stopTargetToken = nil
                Task { await session.stopRecording() }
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

    private var recordingBanner: some View {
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
            Image(systemName: icon)
                .font(.title3.weight(.bold))
            Text(label)
                .font(.title3.weight(.heavy).monospacedDigit())
            Spacer()
            TimecodeBadge(session: session)
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.camera.nickname) status \(label)")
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
        let fwStatus = store.firmwareStatus(for: session)
        let fwChanged = store.hasFirmwareChangedSinceTest(for: session)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                batteryTelemetryView
                    .fixedSize(horizontal: true, vertical: false)
                storageTelemetryView
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                if !isDimmed || fwChanged {
                    firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    batteryTelemetryView
                    storageTelemetryView
                    Spacer(minLength: 0)
                }
                if !isDimmed || fwChanged {
                    firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
                }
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
            .font(.caption.monospacedDigit())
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
            .font(.caption.monospacedDigit())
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
                        stopTargetToken = (
                            connection: session.connectionGeneration,
                            recording: session.recordingEpoch
                        )
                        confirmStop = true
                    } label: {
                        Label(
                            session.isCommandInFlight ? "Stopping…" : "Stop Recording",
                            systemImage: "stop.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(white: isDimmed ? 0.20 : 0.24))
                    .disabled(isBusy)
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
                        .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : Color(red: 0.55, green: 0.14, blue: 0.14))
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
                    meterChannel(label: "L", dbfs: left)
                }
                if let right = levels.rightDBFS {
                    meterChannel(label: "R", dbfs: right)
                }
            }
            .opacity(dimmed ? 0.45 : 1.0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio meter active")
        }
    }

    private func meterChannel(label: String, dbfs: Double) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 10, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(barColor(dbfs))
                        .frame(width: max(2, geo.size.width * normalizedLevel(dbfs)))
                }
            }
            .frame(height: 4)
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

private struct PhoneSinglePreviewSheet: View {
    let session: PhoneCameraSession
    @Environment(\.dismiss) private var dismiss

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 12) {
                    ZStack {
                        Color(white: 0.06)
                        if session.previewState == .pausedForThermal {
                            VStack(spacing: 8) {
                                Image(systemName: "thermometer.high")
                                    .font(.title2)
                                    .foregroundStyle(.orange)
                                Text("Preview paused due to thermal state")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if session.previewState == .streaming,
                                  let jpeg = session.latestPreviewJPEG,
                                  let image = UIImage(data: jpeg)
                        {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        } else {
                            VStack(spacing: 8) {
                                ProgressView().tint(.secondary)
                                Text(session.linkStatus.isConnected ? "Waiting for iPhone preview…" : "Camera offline")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(isRecording ? Color.red : Color.white.opacity(0.15), lineWidth: isRecording ? 2.5 : 1)
                    )

                    if session.availableLenses.count > 1 {
                        HStack(spacing: 8) {
                            ForEach(session.availableLenses) { descriptor in
                                Button(descriptor.displayLabel) {
                                    Task { _ = await session.selectLens(descriptor.lens) }
                                }
                                .font(.subheadline.weight(.bold).monospacedDigit())
                                .buttonStyle(.borderedProminent)
                                .tint(session.activeLens == descriptor.lens ? .mint.opacity(0.7) : Color(white: 0.18))
                                .disabled(!session.linkStatus.isConnected || !isStopped || session.isCommandInFlight)
                            }
                        }
                    }

                    HStack(spacing: 12) {
                        if case .recording(let sec) = session.telemetry.recording {
                            Label(
                                sec.map { String(format: "REC %02d:%02d", $0 / 60, $0 % 60) } ?? "REC",
                                systemImage: "record.circle.fill"
                            )
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(.red)
                        } else if isStopped {
                            Label("STOPPED", systemImage: "stop.circle")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        } else {
                            Label("UNKNOWN", systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        if let tc = session.timecode {
                            Text(tc)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(12)
            }
            .navigationTitle("\(session.camera.nickname) Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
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
