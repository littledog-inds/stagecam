import StageCamKit
import SwiftUI

/// One-tap "Bring All Cameras to Current Wi-Fi" sheet with automatic `NEHotspotNetwork.fetchCurrent()`
/// SSID detection, per-SSID Keychain vault indicator/first-use password prompt, explicit opt-in
/// "Save as default SHOW" toggle (OFF by default), pre-flight safety/DFS/isolation banners,
/// explicit unsaved BLE target opt-in, and live per-camera progress/result list.
struct BringToCurrentWiFiSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var manualSSID = ""
    @State private var passwordInput = ""
    @State private var showPassword = false
    @State private var editingSavedPassword = false
    @State private var isOpenNetwork = false
    @State private var saveAsDefaultShowWiFi = false
    @State private var vaultStatusMessage: String?
    @State private var scannedDuringThisSheet = false
    @State private var selectedUnsavedBLEIDs: Set<UUID> = []
    @State private var ssidPendingPasswordForget: String?

    private var coordinator: BringAllToCurrentWiFiCoordinator {
        store.currentWiFiCommissioning
    }

    private var detectedSSID: String? {
        coordinator.currentNetwork?.ssid
    }

    private var effectiveSSID: String {
        if let detectedSSID, !detectedSSID.isEmpty {
            return detectedSSID
        }
        return WiFiSSIDCredentialVault.normalizeSSID(manualSSID) ?? ""
    }

    private var hasSavedVaultPassword: Bool {
        guard !effectiveSSID.isEmpty else { return false }
        return coordinator.hasSavedPassword(forSSID: effectiveSSID)
    }

    private var needsPasswordEntry: Bool {
        !hasSavedVaultPassword || editingSavedPassword
    }

    private var blockReason: CurrentWiFiCommissionBlockReason? {
        coordinator.currentBlockReason()
    }

    private var isBlocked: Bool {
        blockReason != nil
    }

    private var savedShowLabel: String {
        let trimmed = store.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "not configured" : trimmed
    }

    /// Unsaved nearby BLE cameras discovered explicitly during this sheet session.
    private var unsavedDiscoveredCameras: [DJIDiscoveredCamera] {
        guard scannedDuringThisSheet else { return [] }
        let savedBLEIDs = Set(store.kit.cameras.compactMap(\.bleIdentifier))
        return store.discoveredCameras.filter { !savedBLEIDs.contains($0.id) }
    }

    private var canStartBringAll: Bool {
        guard !coordinator.state.isBusy, !isBlocked, !effectiveSSID.isEmpty else { return false }
        if needsPasswordEntry {
            return isOpenNetwork || !passwordInput.isEmpty
        }
        return true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        networkStatusCard
                        hardBlockerBanner
                        runStateBanner
                        preFlightWarningsSection
                        credentialsAndActionCard
                        nearbyBLESection
                        cameraProgressSection
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .navigationTitle("Bring Cameras to Wi-Fi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(coordinator.state.isBusy)
                }
            }
            .interactiveDismissDisabled(coordinator.state.isBusy)
            .task {
                _ = await coordinator.refreshCurrentNetwork()
            }
            .onChange(of: effectiveSSID) { _, nextSSID in
                // Clear all credential drafts and SHOW default opt-in whenever the target SSID
                // changes so a password entered for Network A can never be saved under Network B.
                passwordInput = ""
                showPassword = false
                editingSavedPassword = false
                isOpenNetwork = false
                saveAsDefaultShowWiFi = false
                vaultStatusMessage = nil
                ssidPendingPasswordForget = nil
                _ = coordinator.evaluatePreFlightWarnings(targetSSID: nextSSID.isEmpty ? nil : nextSSID)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    showPassword = false
                } else if !coordinator.state.isBusy {
                    Task {
                        _ = await coordinator.refreshCurrentNetwork(
                            targetSSIDOverride: manualSSID.isEmpty ? nil : manualSSID
                        )
                    }
                }
            }
            .onDisappear {
                store.stopBLEScan()
                showPassword = false
                passwordInput = ""
                saveAsDefaultShowWiFi = false
                scannedDuringThisSheet = false
                selectedUnsavedBLEIDs = []
                ssidPendingPasswordForget = nil
            }
            .confirmationDialog(
                "Forget saved Wi-Fi password for \(ssidPendingPasswordForget ?? "")?",
                isPresented: Binding(
                    get: { ssidPendingPasswordForget != nil },
                    set: { if !$0 { ssidPendingPasswordForget = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Forget Password", role: .destructive) {
                    guard let targetSSID = ssidPendingPasswordForget,
                          targetSSID == effectiveSSID
                    else {
                        ssidPendingPasswordForget = nil
                        return
                    }
                    ssidPendingPasswordForget = nil
                    forgetSavedPassword(forSSID: targetSSID)
                }
                Button("Cancel", role: .cancel) {
                    ssidPendingPasswordForget = nil
                }
            } message: {
                Text("Deletes the stored Keychain password for \(ssidPendingPasswordForget ?? "this network"). Active recordings and your saved SHOW profile stay untouched.")
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Current Network Card

    @ViewBuilder
    private var networkStatusCard: some View {
        let network = coordinator.currentNetwork
        let hasWiFi = network?.hasActiveLocalWiFi ?? (store.localStationIP != nil)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: hasWiFi ? "wifi" : "wifi.slash")
                    .font(.title3)
                    .foregroundStyle(hasWiFi ? .green : .red)
                VStack(alignment: .leading, spacing: 3) {
                    Text(detectedSSID ?? (hasWiFi ? "Current Local Wi-Fi" : "No Local Wi-Fi"))
                        .font(.headline)
                    if let summary = network?.subnetSummary ?? store.localStationIP {
                        Text("Controller IP: \(summary)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect to a local Wi-Fi router in Settings > Wi-Fi.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    Task {
                        _ = await coordinator.refreshCurrentNetwork(
                            targetSSIDOverride: manualSSID.isEmpty ? nil : manualSSID
                        )
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .disabled(coordinator.state.isBusy)
                .accessibilityLabel("Refresh current Wi-Fi network")
            }

            if detectedSSID == nil && hasWiFi {
                if let auth = network?.locationAuthorization, auth.canRequestWhenInUse {
                    Button {
                        coordinator.requestLocationPermissionForSSIDIfNeeded()
                    } label: {
                        Label("Allow Location to Auto-Detect Wi-Fi Name", systemImage: "location")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                TextField("Enter current Wi-Fi SSID manually", text: $manualSSID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder((hasWiFi ? Color.green : Color.red).opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Hard Blocker & Run State Banners

    @ViewBuilder
    private var hardBlockerBanner: some View {
        if let block = blockReason {
            banner(
                title: "Pre-Roll Safety Lock",
                message: block.localizedDescription,
                icon: "hand.raised.fill",
                tint: .red
            )
        }
    }

    @ViewBuilder
    private var runStateBanner: some View {
        switch coordinator.state {
        case .running(let targetSSID, let detail):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bringing cameras onto \(targetSSID)…")
                        .font(.caption.weight(.semibold))
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    coordinator.cancelActiveRun()
                } label: {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .background(Color.blue.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.blue.opacity(0.35), lineWidth: 1)
            )

        case .completed(let report):
            banner(
                title: "Completed — \(report.targetSSID)",
                message: report.summaryText,
                icon: report.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                tint: report.failedCount == 0 ? .green : .orange
            )

        case .cancelled(let report):
            banner(
                title: report.wasCancelledForRecording
                    ? "Stopped for Recording — \(report.targetSSID)"
                    : "Cancelled — \(report.targetSSID)",
                message: report.summaryText,
                icon: report.wasCancelledForRecording ? "record.circle.fill" : "xmark.circle.fill",
                tint: report.wasCancelledForRecording ? .red : .orange
            )

        case .refused(let reason):
            if blockReason != reason {
                banner(
                    title: "Commissioning Refused",
                    message: reason.localizedDescription,
                    icon: "hand.raised.fill",
                    tint: .red
                )
            }

        case .failed(let message):
            banner(
                title: "Could Not Bring Cameras to Wi-Fi",
                message: message,
                icon: "exclamationmark.triangle.fill",
                tint: .orange
            )

        case .idle, .refreshingNetwork:
            EmptyView()
        }
    }

    // MARK: - Pre-Flight Warnings

    @ViewBuilder
    private var preFlightWarningsSection: some View {
        if !coordinator.preFlightWarnings.isEmpty {
            VStack(spacing: 8) {
                ForEach(coordinator.preFlightWarnings) { warning in
                    banner(
                        title: warning.title,
                        message: warning.message,
                        icon: warningIcon(for: warning),
                        tint: warningTint(for: warning)
                    )
                }
            }
        }
    }

    private func warningIcon(for warning: CurrentWiFiPreFlightWarning) -> String {
        switch warning {
        case .pocket4ProDFSChannel, .osmoNano5GHzBand:
            "antenna.radiowaves.left.and.right"
        case .clientIsolationSuspected:
            "network.slash"
        case .subnetDiffersFromSavedShow:
            "info.circle.fill"
        case .ssidAutoDetectionUnavailable:
            "location.slash"
        case .localNetworkPermissionDenied:
            "lock.shield"
        }
    }

    private func warningTint(for warning: CurrentWiFiPreFlightWarning) -> Color {
        switch warning {
        case .subnetDiffersFromSavedShow: .blue
        case .localNetworkPermissionDenied: .red
        case .pocket4ProDFSChannel, .osmoNano5GHzBand, .clientIsolationSuspected, .ssidAutoDetectionUnavailable:
            .orange
        }
    }

    // MARK: - Credentials & Primary Action

    @ViewBuilder
    private var credentialsAndActionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            vaultCredentialControls

            Button {
                startBringAll()
            } label: {
                Label(primaryButtonTitle, systemImage: "wifi.circle.fill")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsolePalette.steelInteractive)
            .disabled(!canStartBringAll)
            .accessibilityLabel(primaryButtonTitle)

            Divider()
                .overlay(Color.white.opacity(0.10))

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Also update saved SHOW default", isOn: $saveAsDefaultShowWiFi)
                    .font(.subheadline)
                    .disabled(coordinator.state.isBusy)

                Label(
                    saveAsDefaultShowWiFi
                        ? "Will overwrite your saved SHOW profile (\(savedShowLabel)) and default Keychain password."
                        : "Saved SHOW profile (\(savedShowLabel)) stays untouched.",
                    systemImage: saveAsDefaultShowWiFi ? "exclamationmark.triangle" : "lock.shield"
                )
                .font(.caption2)
                .foregroundStyle(saveAsDefaultShowWiFi ? ConsolePalette.amberText : .secondary)
            }
            .padding(10)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(14)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private var primaryButtonTitle: String {
        if effectiveSSID.isEmpty {
            return "Bring All Cameras to Current Wi-Fi"
        }
        if hasSavedVaultPassword && !editingSavedPassword {
            return "Bring All Cameras to \(effectiveSSID)"
        }
        return "Save Password & Bring All to \(effectiveSSID)"
    }

    @ViewBuilder
    private var vaultCredentialControls: some View {
        if !effectiveSSID.isEmpty && hasSavedVaultPassword && !editingSavedPassword {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Password saved in Keychain")
                            .font(.subheadline.weight(.semibold))
                        Text("One tap brings all idle cameras onto \(effectiveSSID).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 4)
                }
                HStack(spacing: 8) {
                    Button {
                        editingSavedPassword = true
                        passwordInput = ""
                        isOpenNetwork = false
                        vaultStatusMessage = nil
                    } label: {
                        Text("Change")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                    .disabled(coordinator.state.isBusy)

                    Button(role: .destructive) {
                        let target = effectiveSSID
                        guard !target.isEmpty else { return }
                        ssidPendingPasswordForget = target
                    } label: {
                        Text("Forget")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                    .disabled(coordinator.state.isBusy)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(effectiveSSID.isEmpty ? "Wi-Fi Password" : "First-Use Password for \(effectiveSSID)")
                    .font(.subheadline.weight(.semibold))
                Text("iOS never shares system Wi-Fi passwords. Enter once to store securely in Keychain for \(effectiveSSID.isEmpty ? "this SSID" : effectiveSSID).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if !isOpenNetwork {
                    HStack(spacing: 6) {
                        Group {
                            if showPassword {
                                TextField("Wi-Fi password", text: $passwordInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("Wi-Fi password", text: $passwordInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        .padding(10)
                        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 8))

                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                                .consoleAccessibleHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                    }
                }

                Toggle("Open Wi-Fi network (no password)", isOn: $isOpenNetwork)
                    .font(.caption)
                    .disabled(coordinator.state.isBusy)

                if editingSavedPassword {
                    Button {
                        editingSavedPassword = false
                        passwordInput = ""
                        isOpenNetwork = false
                    } label: {
                        Text("Use Existing Saved Password")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
        }

        if let vaultStatusMessage {
            Text(vaultStatusMessage)
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    // MARK: - Target Cameras & Explicit Nearby BLE Opt-In

    @ViewBuilder
    private var nearbyBLESection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Target Cameras")
                        .font(.headline)
                    Text("Checks \(store.kit.cameras.count) saved kit camera\(store.kit.cameras.count == 1 ? "" : "s") on LAN first, then commissions remaining BLE bodies.")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    if store.isScanningBLE {
                        store.stopBLEScan()
                    } else {
                        scannedDuringThisSheet = true
                        selectedUnsavedBLEIDs = []
                        store.startBLEScan()
                    }
                } label: {
                    Label(
                        store.isScanningBLE ? "Stop" : "Scan BLE",
                        systemImage: store.isScanningBLE ? "stop.circle" : "dot.radiowaves.left.and.right"
                    )
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(isBlocked || coordinator.state.isBusy)
            }

            if !unsavedDiscoveredCameras.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Unsaved Nearby BLE Cameras (opt in to include):")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(unsavedDiscoveredCameras) { cam in
                        unsavedBLERow(cam)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private func unsavedBLERow(_ cam: DJIDiscoveredCamera) -> some View {
        let isSelected = selectedUnsavedBLEIDs.contains(cam.id)
        return Button {
            if isSelected {
                selectedUnsavedBLEIDs.remove(cam.id)
            } else {
                selectedUnsavedBLEIDs.insert(cam.id)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? .blue : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(cam.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .consoleTailTruncatingLabel()
                    Text(cam.modelName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .consoleTailTruncatingLabel()
                }
                Spacer()
            }
            .padding(8)
            .frame(minHeight: 44)
            .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(coordinator.state.isBusy)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Live Per-Camera Progress & Results

    @ViewBuilder
    private var cameraProgressSection: some View {
        if !coordinator.cameraProgress.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Per-Camera Progress")
                    .font(.headline)
                ForEach(coordinator.cameraProgress) { item in
                    cameraProgressRow(item)
                }
            }
            .padding(14)
            .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )
        }
    }

    private func cameraProgressRow(_ item: CurrentWiFiCameraProgress) -> some View {
        HStack(alignment: .top, spacing: 10) {
            phaseIcon(for: item.phase)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.nickname)
                        .font(.subheadline.weight(.semibold))
                        .consoleTailTruncatingLabel()
                    Text(item.modelName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .consoleTailTruncatingLabel()
                }
                Text(phaseDescription(for: item.phase))
                    .font(.caption2)
                    .foregroundStyle(phaseTint(for: item.phase))
            }
            Spacer(minLength: 4)
        }
        .padding(10)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func phaseIcon(for phase: CurrentWiFiCameraPhase) -> some View {
        switch phase {
        case .pending:
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
        case .checkingLAN, .waitingForBluetooth, .commissioningBLE:
            ProgressView()
                .controlSize(.small)
        case .finished(let outcome):
            switch outcome {
            case .alreadyOnCurrentLAN:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .commissioned:
                Image(systemName: "wifi.circle.fill")
                    .foregroundStyle(.blue)
            case .skippedRecording:
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
            case .skippedUnsupported:
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            case .cancelled:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.orange)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func phaseDescription(for phase: CurrentWiFiCameraPhase) -> String {
        switch phase {
        case .pending: "Queued"
        case .checkingLAN: "Checking if already reachable on current Wi-Fi…"
        case .waitingForBluetooth: "Waiting for Bluetooth turn…"
        case .commissioningBLE(let detail): detail
        case .finished(let outcome):
            switch outcome {
            case .alreadyOnCurrentLAN(let host): "Already on current Wi-Fi (\(host)) — skipped BLE"
            case .commissioned(let host):
                if let host { "Joined current Wi-Fi (\(host))" } else { "Joined current Wi-Fi over BLE" }
            case .skippedRecording: "Skipped — recording active"
            case .skippedUnsupported(let reason): "Skipped — \(reason)"
            case .cancelled: "Cancelled"
            case .failed(let reason): reason
            }
        }
    }

    private func phaseTint(for phase: CurrentWiFiCameraPhase) -> Color {
        switch phase {
        case .pending, .checkingLAN, .waitingForBluetooth, .commissioningBLE: .secondary
        case .finished(let outcome):
            switch outcome {
            case .alreadyOnCurrentLAN: .green
            case .commissioned: .blue
            case .skippedRecording: .red
            case .skippedUnsupported: .secondary
            case .cancelled: .orange
            case .failed: .orange
            }
        }
    }

    // MARK: - Actions & Shared Banner

    private func startBringAll() {
        vaultStatusMessage = nil
        let target = effectiveSSID
        let explicitPassword: String?
        if needsPasswordEntry {
            explicitPassword = isOpenNetwork ? "" : passwordInput
        } else {
            explicitPassword = nil
        }
        let updateDefault = saveAsDefaultShowWiFi
        let selectedExtras = selectedUnsavedBLEIDs
        Task {
            _ = await coordinator.bringAllCameras(
                toSSID: target,
                password: explicitPassword,
                savePasswordToVault: true,
                saveAsDefaultShowWiFi: updateDefault,
                includeDiscoveredBLEIDs: selectedExtras
            )
            if coordinator.hasSavedPassword(forSSID: target) {
                editingSavedPassword = false
                passwordInput = ""
                showPassword = false
            }
        }
    }

    private func forgetSavedPassword(forSSID targetSSID: String) {
        do {
            try coordinator.deleteSavedPassword(forSSID: targetSSID)
            editingSavedPassword = false
            passwordInput = ""
            vaultStatusMessage = nil
        } catch {
            vaultStatusMessage = error.localizedDescription
        }
    }

    private func banner(title: String, message: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
        .padding(10)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
    }
}
