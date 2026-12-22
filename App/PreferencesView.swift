import StageCamKit
import SwiftUI

/// Dark auditorium Preferences sheet: show Wi-Fi, battery alerts, keep-awake, mosaic layout,
/// firmware catalog info, and rolling `session.log` export.
struct PreferencesView: View {
    let store: StageControllerStore
    var roleOverride: DeviceRoleOverride = .auto
    var onRoleOverrideChanged: (DeviceRoleOverride) -> Void = { _ in }
    let onOpenShowNetwork: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showAllTakes = false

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

    private var asymmetricLayoutBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.woodstockAsymmetricLayout },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.woodstockAsymmetricLayout = newValue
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

    private var showTitleBinding: Binding<String> {
        Binding(
            get: { store.kit.preferences.showTitle },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.showTitle = newValue
                }
            }
        )
    }

    private var locationTaggingBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.locationTaggingEnabled },
            set: { newValue in
                _ = store.updatePreferences { prefs in
                    prefs.locationTaggingEnabled = newValue
                }
            }
        )
    }

    private var allowMixedFPSBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.allowMixedFrameRates },
            set: { newValue in
                _ = store.setGlobalMixedFrameRateOverride(newValue)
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

    private var logFileURL: URL {
        SessionLogStore.defaultURL()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Pre-Show & Sync") {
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
                    if let ip = store.localStationIP {
                        LabeledContent("This Device IP", value: ip)
                    }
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
                    Toggle("Haptic Alert on Low Battery", isOn: hapticBinding)
                } header: {
                    Text("Battery Alerts & Runtime")
                } footer: {
                    Text("Alerts pause automatically while a camera is charging. Estimated battery minutes appear once StageCam observes at least 2% discharge over 60 seconds.")
                }

                Section {
                    Toggle("Keep Screen Awake During Show", isOn: keepAwakeBinding)
                    Toggle("Woodstock Asymmetric Mosaic", isOn: asymmetricLayoutBinding)
                    Toggle("Woodstock Corner REC Timer", isOn: cornerRecTimerBinding)
                } header: {
                    Text("Auditorium Display")
                } footer: {
                    Text("Keep Screen Awake prevents auto-lock whenever at least one camera is connected or recording. Asymmetric Mosaic frames 3–4 cameras in editorial split-screen proportions. Corner REC Timer shows a dim elapsed runtime badge when the Woodstock HUD auto-hides.")
                }

                Section {
                    TextField("Show Title (optional)", text: showTitleBinding)
                        .autocorrectionDisabled()
                    Toggle("Tag Takes with GPS Location", isOn: locationTaggingBinding)
                    Toggle("Allow Mixed Frame Rates (Intentional Override)", isOn: allowMixedFPSBinding)
                    if store.kit.preferences.allowMixedFrameRates || perCameraOverrideCount > 0 {
                        Button("Reset All Frame-Rate Overrides", role: .destructive) {
                            _ = store.resetAllMixedFrameRateOverrides()
                        }
                    }
                } header: {
                    Text("Show Metadata & Frame Rate")
                } footer: {
                    Text("GPS tagging is off by default and stays local. Frame-rate warnings are always advisory and never block recording; intentional overrides are recorded in show-take.json.")
                }

                if !store.recentTakes.isEmpty {
                    Section("Take Sidecars (\(store.recentTakes.count))") {
                        let visibleTakes = showAllTakes ? store.recentTakes : Array(store.recentTakes.prefix(5))
                        ForEach(visibleTakes) { take in
                            let urls = store.exportURLs(for: take)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(take.displayTitle)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    if !urls.isEmpty {
                                        ShareLink(items: urls) {
                                            Label("Export", systemImage: "square.and.arrow.up")
                                                .font(.caption.weight(.semibold))
                                        }
                                    }
                                }
                                Text("\(take.startedAtUTC.formatted(date: .abbreviated, time: .shortened)) · \(take.cameras.count) cam · \(take.markers.count) cue\(take.markers.count == 1 ? "" : "s")\(take.startLocation != nil ? " · GPS" : "")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if store.recentTakes.count > 5 {
                            Button(showAllTakes ? "Show Fewer Takes" : "Show All \(store.recentTakes.count) Takes") {
                                showAllTakes.toggle()
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                Section("Diagnostics, Catalog & Inventory") {
                    NavigationLink {
                        GearInventoryView(store: store)
                    } label: {
                        HStack {
                            Label("Gear Inventory & Catalog", systemImage: "camera.on.rectangle")
                            Spacer()
                            Text("\(store.gearInventory.units.count) unit\(store.gearInventory.units.count == 1 ? "" : "s")")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Firmware Table", value: store.firmwareCatalog.catalogDate)
                    if FileManager.default.fileExists(atPath: logFileURL.path) {
                        ShareLink(item: logFileURL) {
                            Label("Export Session Log", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Label("No session log yet", systemImage: "doc.text")
                            .foregroundStyle(.secondary)
                    }
                }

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
                }

                if let error = store.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Preferences")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
