import MulticamKit
import SwiftUI

/// Dark auditorium Preferences sheet: show Wi-Fi, battery alerts, keep-awake, mosaic layout,
/// firmware catalog info, and rolling `session.log` export.
struct PreferencesView: View {
    let store: StageControllerStore
    let onOpenShowNetwork: () -> Void
    @Environment(\.dismiss) private var dismiss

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
                } header: {
                    Text("Auditorium Display")
                } footer: {
                    Text("Keep Screen Awake prevents auto-lock whenever at least one camera is connected or recording. Asymmetric Mosaic frames 3–4 cameras in editorial split-screen proportions.")
                }

                Section("Diagnostics & Firmware") {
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
