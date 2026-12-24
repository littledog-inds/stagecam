import StageCamKit
import SwiftUI

private enum PresetEditorMode: Identifiable {
    case create
    case edit(CameraPreset)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let preset): preset.id.uuidString
        }
    }
}

/// Dark auditorium Preferences sheet: show Wi-Fi, auditorium display & dim mode, custom camera
/// presets, battery alerts, show metadata, firmware catalog info, and rolling `session.log` export.
struct PreferencesView: View {
    let store: StageControllerStore
    var roleOverride: DeviceRoleOverride = .auto
    var onRoleOverrideChanged: (DeviceRoleOverride) -> Void = { _ in }
    let onOpenShowNetwork: () -> Void
    var onOpenBringToCurrentWiFi: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var showAllTakes = false
    @State private var presetEditorMode: PresetEditorMode?
    @State private var presetPendingDelete: CameraPreset?
    @State private var confirmEraseAllData = false
    @State private var eraseResultMessage: String?
    @State private var hasSessionLogFileOnDisk = false

    private var roleOverrideBinding: Binding<DeviceRoleOverride> {
        Binding(
            get: { roleOverride },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.deviceRoleOverride = newValue
                }
                onRoleOverrideChanged(newValue)
            }
        )
    }

    private var warningBinding: Binding<Int> {
        Binding(
            get: { store.kit.preferences.lowBatteryWarningPercent },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.lowBatteryWarningPercent = newValue
                }
            }
        )
    }

    private var criticalBinding: Binding<Int> {
        Binding(
            get: { store.kit.preferences.lowBatteryCriticalPercent },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.lowBatteryCriticalPercent = newValue
                }
            }
        )
    }

    private var hapticBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.lowBatteryHapticEnabled },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.lowBatteryHapticEnabled = newValue
                }
            }
        )
    }

    private var keepAwakeBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.keepScreenAwake },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.keepScreenAwake = newValue
                }
            }
        )
    }

    private var controlsLayoutBinding: Binding<ControlsLayoutStyle> {
        Binding(
            get: { store.kit.preferences.controlsLayout },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.controlsLayout = newValue
                }
            }
        )
    }

    private var auditoriumDimModeBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.auditoriumDimModeEnabled },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.auditoriumDimModeEnabled = newValue
                }
            }
        )
    }

    private var cornerRecTimerBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.woodstockCornerRecTimerEnabled },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.woodstockCornerRecTimerEnabled = newValue
                }
            }
        )
    }

    private var autoShowInlinePreviewBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.autoShowInlinePreviewOnConnect },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.autoShowInlinePreviewOnConnect = newValue
                }
            }
        )
    }

    private var rememberInlinePreviewBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.rememberInlinePreviewPerCamera },
            set: { newValue in
                _ = store.setRememberInlinePreviewPerCamera(newValue)
            }
        )
    }

    private var notificationLifespanBinding: Binding<NotificationLifespan> {
        Binding(
            get: { store.kit.preferences.notificationLifespan },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.notificationLifespan = newValue
                }
            }
        )
    }

    private var visibleTelemetryCountSummary: String {
        let v = store.kit.preferences.cardTelemetryVisibility
        let flags = [
            v.showRecordingBanner,
            v.showFormatAndZoom,
            v.showFirmwareBadge,
            v.showWiFiPerformance,
            v.showIPAddress,
            v.showAudioLevels,
            v.showBatteryAndStorage,
        ]
        let enabledCount = flags.filter { $0 }.count
        if enabledCount == flags.count { return "All" }
        if enabledCount == 0 { return "None" }
        return "\(enabledCount) of \(flags.count)"
    }

    private func updateTelemetryVisibility(_ mutate: (inout CameraCardTelemetryVisibility) -> Void) {
        _ = store.updatePreferences { prefs in
            mutate(&prefs.cardTelemetryVisibility)
        }
    }

    private var metadataProfileSummary: String {
        let prefs = store.kit.preferences.videoMetadata
        let mode = prefs.output.offloadMode.shortLabel
        let gpsSuffix = store.kit.preferences.locationTaggingEnabled ? " · GPS" : ""
        return "\(prefs.resolvedProfile.displayName) · \(mode)\(gpsSuffix)"
    }

    private var allowMixedFPSBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.allowMixedFrameRates },
            set: { newValue in
                _ = store.setGlobalMixedFrameRateOverride(newValue)
            }
        )
    }

    private var isDeletePresetDialogPresented: Binding<Bool> {
        Binding(
            get: { presetPendingDelete != nil },
            set: { presented in
                if !presented { presetPendingDelete = nil }
            }
        )
    }

    private var perCameraOverrideCount: Int {
        store.kit.cameras.filter(\.allowMixedFrameRateOverride).count
    }

    private var displayNetworkName: String {
        let trimmed = store.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Not configured" : trimmed
    }

    private var hasSessionLogToExport: Bool {
        hasSessionLogFileOnDisk || !store.activityLog.entries.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Pre-Show & Sync") {
                    PreShowChecklistBadgeRow(store: store)
                }

                Section {
                    Picker("Device Role", selection: roleOverrideBinding) {
                        ForEach(DeviceRoleOverride.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                } header: {
                    Text("Device Role")
                } footer: {
                    Text("Auto defaults to Controller on iPad and Camera Node on iPhone. Switch to Camera Node to record locally in fragmented QuickTime format and be controlled over the show LAN.")
                }

                Section("Show Wi-Fi Network") {
                    Button {
                        dismiss()
                        onOpenShowNetwork()
                    } label: {
                        HStack {
                            Label("Wi-Fi Credentials", systemImage: "wifi")
                            Spacer()
                            Text(displayNetworkName)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        dismiss()
                        onOpenBringToCurrentWiFi()
                    } label: {
                        Label("Bring All Cameras to Current Wi-Fi…", systemImage: "wifi.circle.fill")
                    }
                    if let ip = store.localStationIP {
                        LabeledContent("This Device IP", value: ip)
                    }
                }

                Section {
                    LabeledContent("Controls Layout") {
                        Picker("Controls Layout", selection: controlsLayoutBinding) {
                            ForEach(ControlsLayoutStyle.allCases, id: \.self) { style in
                                Text(style.label).tag(style)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 220)
                    }
                    Toggle("Auditorium Dim Mode", isOn: auditoriumDimModeBinding)
                    Toggle("Keep Screen Awake During Show", isOn: keepAwakeBinding)
                    Toggle("Woodstock Corner REC Timer", isOn: cornerRecTimerBinding)
                    Toggle("Auto-Show Preview on Connect", isOn: autoShowInlinePreviewBinding)
                    Toggle("Remember Inline Previews per Camera", isOn: rememberInlinePreviewBinding)
                    NavigationLink {
                        CameraCardInfoPreferencesView(store: store)
                    } label: {
                        LabeledContent("Camera Card Visible Info") {
                            Text(visibleTelemetryCountSummary)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Auditorium Display")
                } footer: {
                    Text("Controls Layout switches camera tiles on the Controls screen between Asymmetric proportions and a single-column List (independent of the full-screen Woodstock video view). Auditorium Dim Mode lowers bright accents and hides non-essential badges while rolling, preserving REC tally, battery alerts, and Stop safety. Auto-Show Preview on Connect enables inline live video as soon as a preview-capable camera connects under healthy thermal headroom, and Camera Card Visible Info lets you choose which telemetry rows appear in the slide-out info overlay.")
                }

                Section {
                    Picker("Main-Screen Notification Lifespan", selection: notificationLifespanBinding) {
                        ForEach(NotificationLifespan.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }

                    NavigationLink {
                        ActivityLogView(store: store)
                    } label: {
                        HStack {
                            Label("Activity Log", systemImage: "list.bullet.rectangle")
                            Spacer()
                            if store.notifications.unreadAlertCount > 0 {
                                Text("\(store.notifications.unreadAlertCount) alert\(store.notifications.unreadAlertCount == 1 ? "" : "s")")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.20), in: Capsule())
                                    .foregroundStyle(.orange)
                            } else {
                                Text("\(store.activityLog.entries.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Notifications & Activity Log")
                } footer: {
                    Text("Defaults to Off (Log Only) so routine info and warning logs stay on the Activity Log page. Only critical alerts stay pinned at the top of Controls and Woodstock until acknowledged or resolved.")
                }

                Section {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            presetEditorMode = .edit(preset)
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(preset.summary)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .consoleAccessibleRowHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit preset \(preset.name), \(preset.summary)")
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if store.kit.presets.count > 1 {
                                Button(role: .destructive) {
                                    presetPendingDelete = preset
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        presetEditorMode = .create
                    } label: {
                        Label("Add Preset", systemImage: "plus.circle")
                    }
                } header: {
                    Text("Camera Presets")
                } footer: {
                    Text("Pre-roll presets apply resolution, frame rate, and color profile to connected, stopped cameras from the Presets menu. Keep at least one preset saved.")
                }

                Section {
                    Stepper(
                        "Warning at \(store.kit.preferences.lowBatteryWarningPercent)%",
                        value: warningBinding,
                        in: 10...50,
                        step: 5
                    )
                    Stepper(
                        "Critical at \(store.kit.preferences.lowBatteryCriticalPercent)%",
                        value: criticalBinding,
                        in: 5...max(5, store.kit.preferences.lowBatteryWarningPercent - 5),
                        step: 5
                    )
                    Toggle("Haptic Alert on Low Battery & Critical Storage", isOn: hapticBinding)
                } header: {
                    Text("Battery Alerts & Runtime")
                } footer: {
                    Text("Alerts pause automatically while a camera is charging. Estimated battery minutes appear once StageCam observes at least 2% discharge over 60 seconds.")
                }

                Section {
                    ShowTitleFieldRow(store: store)
                    NavigationLink {
                        VideoMetadataPreferencesView(store: store)
                    } label: {
                        HStack(spacing: 8) {
                            Label("Video & Show Metadata", systemImage: "film.stack")
                            Spacer()
                            Text(metadataProfileSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } header: {
                    Text("Show & Video Metadata")
                } footer: {
                    Text("Configure metadata profiles, offload tagging mode, sidecar exports, per-camera capability review, and strictly opt-in location settings (off by default).")
                }

                Section {
                    Toggle("Allow Mixed Frame Rates (Intentional Override)", isOn: allowMixedFPSBinding)
                    if store.kit.preferences.allowMixedFrameRates || perCameraOverrideCount > 0 {
                        Button("Reset All Frame-Rate Overrides", role: .destructive) {
                            _ = store.resetAllMixedFrameRateOverrides()
                        }
                    }
                } header: {
                    Text("Frame Rate Safety")
                } footer: {
                    Text("Frame-rate warnings are always advisory and never block recording; intentional overrides are recorded in show-take.json.")
                }

                if store.hasPendingTakeSaveRetries {
                    Section("Pending Take Sidecar Saves") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(store.gpsCleanupError ?? store.takeSidecarSaveError ?? "One or more take sidecars failed to save.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button("Retry Saving Sidecars") {
                                _ = store.retryFailedTakeSaves()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !store.recentTakes.isEmpty {
                    Section("Take Sidecars (\(store.recentTakes.count))") {
                        let visibleTakes = showAllTakes ? store.recentTakes : Array(store.recentTakes.prefix(5))
                        ForEach(visibleTakes) { take in
                            TakeSidecarExportRow(
                                store: store,
                                take: take,
                                summaryLine: takeSummaryLine(for: take)
                            )
                        }
                        if store.recentTakes.count > 5 {
                            Button(showAllTakes ? "Show Fewer Takes" : "Show All \(store.recentTakes.count) Takes") {
                                showAllTakes.toggle()
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                diagnosticsSection
                aboutSection
                privacyAndLocalDataSection

                if let error = store.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
            .navigationTitle("Preferences")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $presetEditorMode) { mode in
                switch mode {
                case .create:
                    PresetEditorSheet(store: store, existingPreset: nil)
                case .edit(let preset):
                    PresetEditorSheet(store: store, existingPreset: preset)
                }
            }
            .confirmationDialog(
                "Delete preset \"\(presetPendingDelete?.name ?? "")\"?",
                isPresented: isDeletePresetDialogPresented,
                titleVisibility: .visible
            ) {
                Button("Delete Preset", role: .destructive) {
                    if let target = presetPendingDelete {
                        _ = store.deletePreset(target.id)
                    }
                    presetPendingDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    presetPendingDelete = nil
                }
            } message: {
                Text("This removes the preset from your show kit. Cameras already configured are not changed.")
            }
            .confirmationDialog(
                "Erase all StageCam local data and Keychain credentials?",
                isPresented: $confirmEraseAllData,
                titleVisibility: .visible
            ) {
                Button("Erase All Data", role: .destructive) {
                    Task {
                        await performFullLocalDataErasure()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes your show kit, gear inventory, take sidecars, session logs, and stored Wi-Fi/Camera Node Keychain credentials. Camera memory cards and exported Photos/Files clips are untouched.")
            }
            .alert(
                "Local Data Erasure",
                isPresented: Binding(
                    get: { eraseResultMessage != nil },
                    set: { if !$0 { eraseResultMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { eraseResultMessage = nil }
            } message: {
                Text(eraseResultMessage ?? "")
            }
        }
        .preferredColorScheme(.dark)
        .task {
            hasSessionLogFileOnDisk = await store.activityLog.hasPersistedLogFileAsync()
        }
    }

    private var isEraseBlocked: Bool {
        if store.activeTake != nil {
            return true
        }
        return store.allOrderedSessions.contains { session in
            if session.telemetry.recording.isConfirmedRecording {
                return true
            }
            if session.telemetry.recording == .unknown && session.linkStatus.isConnected {
                return true
            }
            return false
        }
    }

    private func performFullLocalDataErasure() async {
        guard !isEraseBlocked else {
            eraseResultMessage = "Cannot erase local data while a recording or active take is in progress (or a connected camera's recording state is unknown)."
            return
        }
        let cameraIDs = store.kit.cameras.map(\.id)
        for id in cameraIDs {
            _ = await store.removeCamera(id, restoreAccessPoint: false)
        }
        for take in store.recentTakes {
            store.deleteTake(take)
        }
        for unit in store.gearInventory.units {
            _ = store.removeOwnedUnit(unit.id)
        }
        _ = store.updatePreferences { prefs in
            prefs = ControllerPreferences()
        }
        onRoleOverrideChanged(.auto)
        // Cancel and drain all active offload work (including local metadata remuxing) and pending
        // async log writes BEFORE removing files on disk so nothing recreates erased metadata.
        await store.mediaOffload.cancelAndDrainAllForDataErasure()
        store.activityLog.flush()
        let report = StageCamDataEraser.eraseAllLocalData()
        store.mediaOffload.resetAfterDataErasure()
        store.activityLog.clearInMemoryEntries()
        hasSessionLogFileOnDisk = false
        if report.succeeded {
            eraseResultMessage = "All local StageCam files, in-memory state, and Keychain credentials have been erased."
        } else {
            eraseResultMessage = "Erase completed with warnings:\n" + report.errors.joined(separator: "\n")
        }
    }

    @ViewBuilder
    private var diagnosticsSection: some View {
        Section("Diagnostics, Catalog & Inventory") {
            let unitCount = store.gearInventory.units.count
            NavigationLink {
                GearInventoryView(store: store)
            } label: {
                HStack {
                    Label("Gear Inventory & Catalog", systemImage: "camera.on.rectangle")
                    Spacer()
                    Text("\(unitCount) \(unitCount == 1 ? "unit" : "units")")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("Firmware Table", value: store.firmwareCatalog.catalogDate)
            if hasSessionLogToExport {
                ShareLink(
                    item: SanitizedActivityLogExport(logStore: store.activityLog),
                    preview: SharePreview("StageCam Activity Log")
                ) {
                    Label("Export Session Log", systemImage: "square.and.arrow.up")
                }
            } else {
                Label("No session log yet", systemImage: "doc.text")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func takeSummaryLine(for take: ShowTakeSidecar) -> String {
        let timestamp = take.startedAtUTC.formatted(date: .abbreviated, time: .shortened)
        let cueWord = take.markers.count == 1 ? "cue" : "cues"
        let takePrefix = take.takeNumber.map { "Take #\($0) · " } ?? ""
        let scenePart = take.scene.map { "\($0) · " } ?? ""
        let gpsSuffix = take.startLocation != nil ? " · GPS" : ""
        return "\(takePrefix)\(scenePart)\(timestamp) · \(take.cameras.count) cam · \(take.markers.count) \(cueWord)\(gpsSuffix)"
    }

    @ViewBuilder
    private var aboutSection: some View {
        Section("About") {
            let aboutInfo = StageCamAboutInfo.current(
                firmwareCatalogDate: store.firmwareCatalog.catalogDate
            )
            NavigationLink {
                AboutView(info: aboutInfo)
            } label: {
                HStack {
                    Label("About StageCam", systemImage: "info.circle")
                    Spacer()
                    Text(aboutInfo.versionDisplay)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            NavigationLink {
                LicensesView(info: aboutInfo)
            } label: {
                Label("Licenses & Third-Party Notices", systemImage: "doc.text.magnifyingglass")
            }
            Link(destination: aboutInfo.privacyPolicyURL) {
                HStack {
                    Label("Privacy Policy", systemImage: "hand.raised")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var privacyAndLocalDataSection: some View {
        Section {
            Button("Erase All StageCam Data", role: .destructive) {
                confirmEraseAllData = true
            }
            .disabled(isEraseBlocked)
        } header: {
            Text("Privacy & Local Data")
        } footer: {
            Text(isEraseBlocked
                ? "Stop active recordings and confirm connected camera states before erasing local data."
                : "Removes saved show kit, gear inventory, take sidecars, activity logs, offload cache, and iOS Keychain credentials (Wi-Fi passwords and Camera Node passcodes). Run this before deleting StageCam if you want Keychain items removed.")
        }
    }
}

/// Isolated Show Title editor owning its own debounced draft state so typing keystrokes never
/// re-evaluates `PreferencesView.body` or triggers synchronous full ShowKit saves per character.
private struct ShowTitleFieldRow: View {
    let store: StageControllerStore
    @State private var draft = ""
    @State private var hydrated = false
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        TextField("Show Title (optional)", text: $draft)
            .autocorrectionDisabled()
            .onSubmit {
                flushPendingSave()
            }
            .onAppear {
                draft = store.kit.preferences.showTitle
                hydrated = true
            }
            .onChange(of: draft) { _, nextValue in
                scheduleDebouncedSave(nextValue)
            }
            .onChange(of: store.kit.preferences.showTitle) { _, persisted in
                if saveTask == nil && persisted != draft {
                    draft = persisted
                }
            }
            .onDisappear {
                flushPendingSave()
            }
    }

    private func scheduleDebouncedSave(_ nextValue: String) {
        guard hydrated else { return }
        saveTask?.cancel()
        if nextValue == store.kit.preferences.showTitle {
            saveTask = nil
            return
        }
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            _ = await store.updateShowTitleAsync(nextValue)
            saveTask = nil
        }
    }

    private func flushPendingSave() {
        saveTask?.cancel()
        saveTask = nil
        guard hydrated, draft != store.kit.preferences.showTitle else { return }
        let value = draft
        Task { @MainActor in
            _ = await store.updateShowTitleAsync(value)
        }
    }
}

/// Isolated checklist readiness row so `PreShowChecklistEvaluator.evaluate` does not run on
/// unrelated `PreferencesView` UI state changes.
private struct PreShowChecklistBadgeRow: View {
    let store: StageControllerStore

    var body: some View {
        let cameraIDs = Set(store.orderedSessions.map(\.cameraID))
        let readiness = PreShowChecklistEvaluator.evaluate(
            store: store,
            confirmedManualChecks: PreShowChecklistSession.shared.activeConfirmations(for: cameraIDs)
        )
        NavigationLink {
            PreShowChecklistView(store: store)
        } label: {
            HStack {
                Label("Pre-Show Checklist & LTC Chirp", systemImage: "checklist.checked")
                Spacer()
                Text(readiness.overallStatus.badgeLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (readiness.overallStatus == .ready
                            ? Color.green
                            : readiness.overallStatus == .warning
                                ? Color.orange
                                : Color.red
                        ).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(
                        readiness.overallStatus == .ready
                            ? .green
                            : readiness.overallStatus == .warning
                                ? .orange
                                : .red
                    )
            }
        }
    }
}

/// Isolated take sidecar row caching `store.exportURLs(for:)` outside SwiftUI `body` evaluation so
/// Preferences rendering avoids repeated filesystem checks and lazy FCPXML/GPX rebuilds per render.
private struct TakeSidecarExportRow: View {
    let store: StageControllerStore
    let take: ShowTakeSidecar
    let summaryLine: String

    @State private var cachedExportURLs: [URL] = []

    private struct ExportCacheKey: Equatable {
        let takeID: UUID
        let stoppedAtUTC: Date?
        let locationTaggingEnabled: Bool
        let markerCount: Int
        let directorCueCount: Int
        let outputPrefs: VideoMetadataOutputPreferences
        let globalLocationEnabled: Bool
        let isGPSBlocked: Bool
        let isShowKitLockedGPS: Bool
    }

    var body: some View {
        let isGPSBlocked = store.isTakeExportBlockedForGPSCleanup(take.id)
        let isShowKitLockedGPS = (store.showKitLoadError != nil || store.gpsCleanupStateUnreadable || store.gpsCleanupStateSaveFailed)
            && (take.locationTaggingEnabled || take.startLocation != nil || !take.locationTrack.isEmpty)
        let cacheKey = ExportCacheKey(
            takeID: take.id,
            stoppedAtUTC: take.stoppedAtUTC,
            locationTaggingEnabled: take.locationTaggingEnabled,
            markerCount: take.markers.count,
            directorCueCount: take.directorCues?.count ?? 0,
            outputPrefs: store.kit.preferences.videoMetadata.output,
            globalLocationEnabled: store.kit.preferences.locationTaggingEnabled,
            isGPSBlocked: isGPSBlocked,
            isShowKitLockedGPS: isShowKitLockedGPS
        )

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(take.displayTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if isGPSBlocked {
                    Button("Retry Cleanup") {
                        _ = store.retryGPSCleanup(for: take.id)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.mini)
                } else if !isShowKitLockedGPS && !cachedExportURLs.isEmpty {
                    ShareLink(items: cachedExportURLs) {
                        Label("Export", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
            if isGPSBlocked {
                Text("Export blocked — stale GPS sidecar cleanup failed. Retry cleanup before sharing.")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if isShowKitLockedGPS {
                Text("GPS export paused while show-kit.json is locked. Reload or reset Show Kit first.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Text(summaryLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .task(id: cacheKey) {
            cachedExportURLs = store.exportURLs(for: take)
        }
    }
}

/// Dark-auditorium form for creating, editing, or deleting a saved pre-roll camera preset.
private struct PresetEditorSheet: View {
    let store: StageControllerStore
    let existingPreset: CameraPreset?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var resolution: PresetResolution
    @State private var frameRate: PresetFrameRate
    @State private var colorMode: PresetColorMode
    @State private var validationError: String?
    @State private var confirmDelete = false

    init(store: StageControllerStore, existingPreset: CameraPreset?) {
        self.store = store
        self.existingPreset = existingPreset
        _name = State(initialValue: existingPreset?.name ?? "")
        _resolution = State(initialValue: existingPreset?.resolution ?? .p4K)
        _frameRate = State(initialValue: existingPreset?.frameRate ?? .fps30)
        _colorMode = State(initialValue: existingPreset?.colorMode ?? .normal)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var previewSummary: String {
        "\(resolution.label) · \(frameRate.label) · \(colorMode.label)"
    }

    private var canDelete: Bool {
        existingPreset != nil && store.kit.presets.count > 1
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Preset Identity") {
                    TextField("Preset Name (e.g. Recital 4K30)", text: $name)
                        .autocorrectionDisabled()
                        .onChange(of: name) { _, _ in
                            validationError = nil
                        }
                    LabeledContent("Summary", value: previewSummary)
                        .font(.subheadline.monospacedDigit())
                }

                Section {
                    Picker("Resolution", selection: $resolution) {
                        ForEach(PresetResolution.allCases, id: \.self) { res in
                            Text(res.label).tag(res)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Frame Rate", selection: $frameRate) {
                        ForEach(PresetFrameRate.allCases, id: \.self) { fps in
                            Text(fps.label).tag(fps)
                        }
                    }

                    Picker("Color Profile", selection: $colorMode) {
                        ForEach(PresetColorMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                } header: {
                    Text("Capture Settings")
                } footer: {
                    Text("Color profile support varies by camera model (for example, D-Log M on Pocket 3, Osmo Nano, and Action 6; HDR on Pocket 3 and Pocket 4 Pro; Normal 10-bit on Osmo Nano and Action 6). Unsupported profiles are skipped safely.")
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if existingPreset != nil {
                    Section {
                        Button("Delete Preset", role: .destructive) {
                            confirmDelete = true
                        }
                        .disabled(!canDelete)
                    } footer: {
                        if !canDelete {
                            Text("Keep at least one camera preset in your show kit.")
                        }
                    }
                }
            }
            .consoleFormStyle()
            .navigationTitle(existingPreset == nil ? "New Preset" : "Edit Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let candidate = CameraPreset(
                            id: existingPreset?.id ?? UUID(),
                            name: name,
                            resolution: resolution,
                            frameRate: frameRate,
                            colorMode: colorMode
                        )
                        if let error = store.validatePreset(candidate) {
                            validationError = error
                            return
                        }
                        if store.savePreset(candidate) {
                            dismiss()
                        } else {
                            validationError = store.lastError ?? "Could not save preset."
                        }
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
            .confirmationDialog(
                "Delete preset \"\(existingPreset?.name ?? "")\"?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Preset", role: .destructive) {
                    if let existingPreset {
                        if store.deletePreset(existingPreset.id) {
                            dismiss()
                        } else {
                            validationError = store.lastError ?? "Could not delete preset."
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the preset from your show kit. Cameras already configured are not changed.")
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Sub-screen in Preferences letting the operator pick which telemetry items appear inside camera
/// cards and the slide-out camera info overlay, plus whether the overlay starts expanded.
private struct CameraCardInfoPreferencesView: View {
    let store: StageControllerStore

    private var visibility: CameraCardTelemetryVisibility {
        store.kit.preferences.cardTelemetryVisibility
    }

    private func binding(for keyPath: WritableKeyPath<CameraCardTelemetryVisibility, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.kit.preferences.cardTelemetryVisibility[keyPath: keyPath] },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.cardTelemetryVisibility[keyPath: keyPath] = newValue
                }
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Expand Info Overlay by Default", isOn: binding(for: \.defaultInfoExpanded))
            } header: {
                Text("Overlay Behavior")
            } footer: {
                Text("Leave off for a minimal live-preview monitor. Tap the info icon in a camera's title bar or swipe from the right edge of its preview to slide the info overlay in or out at any time.")
            }

            Section {
                Toggle("Recording Status & Timecode", isOn: binding(for: \.showRecordingBanner))
                Toggle("Format, Codec & Zoom", isOn: binding(for: \.showFormatAndZoom))
                Toggle("Firmware Status", isOn: binding(for: \.showFirmwareBadge))
                Toggle("Wi-Fi Performance & Signal", isOn: binding(for: \.showWiFiPerformance))
                Toggle("IP Address", isOn: binding(for: \.showIPAddress))
                Toggle("Audio Level Meters", isOn: binding(for: \.showAudioLevels))
                Toggle("Battery & Storage", isOn: binding(for: \.showBatteryAndStorage))
            } header: {
                Text("Visible Telemetry")
            } footer: {
                Text("Hidden items are omitted from both the slide-out preview overlay and collapsed camera cards. Critical recording and storage alerts always remain protected.")
            }

            Section("Quick Presets") {
                Button("Minimal (Recording + Battery/Storage)") {
                    _ = store.updatePreferences { prefs in
                        prefs.cardTelemetryVisibility = .minimal
                    }
                }
                Button("Show All Telemetry") {
                    _ = store.updatePreferences { prefs in
                        prefs.cardTelemetryVisibility = .all
                    }
                }
            }
        }
        .consoleFormStyle()
        .navigationTitle("Camera Card Info")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}
