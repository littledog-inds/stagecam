import MulticamKit
import SwiftUI

/// Dark, low-brightness controller UI for managing DJI cameras on the Mudi 7 `SHOW` network.
struct ControllerView: View {
    let store: StageControllerStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingNetworkSheet = false
    @State private var showingAddCameraSheet = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        networkBanner
                        if let status = store.commissioningStatus {
                            statusBanner(status, tint: .blue)
                        }
                        if let error = store.lastError {
                            statusBanner(error, tint: .orange)
                        }
                        if store.orderedSessions.isEmpty {
                            emptyState
                        } else {
                            ForEach(store.orderedSessions, id: \.cameraID) { session in
                                CameraSessionCard(store: store, session: session)
                            }
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("StageCam")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingNetworkSheet = true
                    } label: {
                        Label(store.kit.showNetworkSSID, systemImage: "wifi")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAddCameraSheet = true
                    } label: {
                        Label("Add Camera", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingNetworkSheet, onDismiss: { store.refreshLocalStationIP() }) {
                ShowNetworkSheet(store: store)
            }
            .sheet(isPresented: $showingAddCameraSheet, onDismiss: { store.refreshLocalStationIP() }) {
                AddDJICameraSheet(store: store)
            }
            .onAppear {
                store.refreshLocalStationIP()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.refreshLocalStationIP()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var networkBanner: some View {
        HStack {
            Image(systemName: store.localStationIP != nil ? "wifi" : "wifi.slash")
                .foregroundStyle(store.localStationIP != nil ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Show network: \(store.kit.showNetworkSSID)")
                    .font(.subheadline.weight(.semibold))
                Text(store.localStationIP.map { "iPad IP: \($0)" } ?? "Join \(store.kit.showNetworkSSID) in iPad Wi-Fi settings")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Edit") { showingNetworkSheet = true }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(12)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 12))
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
            Image(systemName: "video.badge.plus")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No cameras in show kit")
                .font(.headline)
            Text("Tap + to join a DJI Pocket or Osmo Nano to \(store.kit.showNetworkSSID) over Bluetooth, or add one by IP.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CameraSessionCard: View {
    let store: StageControllerStore
    let session: DJIStationSession
    @State private var showDiagnostics = false
    @State private var confirmRestoreAP = false
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(session.camera.nickname)
                            .font(.headline)
                        if !session.camera.isHardwareVerified {
                            Text("Experimental")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.22), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                    Text([session.camera.modelName, session.camera.role].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                recordingPill
            }

            telemetryRow

            if let error = session.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await session.startRecording() }
                } label: {
                    Label("Start", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!session.linkStatus.isConnected || session.isCommandInFlight || session.isTestingCapabilities)

                Button {
                    Task { await session.stopRecording() }
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!session.linkStatus.isConnected || session.isCommandInFlight || session.isTestingCapabilities)

                if session.linkStatus.isConnected {
                    Button("Disconnect") { session.disconnect() }
                        .buttonStyle(.bordered)
                } else {
                    Button("Connect") { Task { await session.connect() } }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                }
            }
            .controlSize(.small)

            HStack(spacing: 12) {
                Button("Test 3 s") {
                    Task { await session.runCapabilityTest() }
                }
                .disabled(
                    !session.linkStatus.isConnected
                        || session.telemetry.recording != .stopped
                        || session.isCommandInFlight
                        || session.isTestingCapabilities
                )

                if session.camera.bleIdentifier != nil {
                    Button("Restore AP") {
                        confirmRestoreAP = true
                    }
                }

                Button("Remove", role: .destructive) {
                    confirmRemove = true
                }

                Spacer()

                Button(showDiagnostics ? "Hide Log" : "Wire Log (\(session.commandLog.count))") {
                    showDiagnostics.toggle()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if showDiagnostics {
                VStack(alignment: .leading, spacing: 4) {
                    if session.commandLog.isEmpty {
                        Text("No commands sent yet.")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(session.commandLog.prefix(8)) { entry in
                            Text("[\(entry.elapsedMilliseconds) ms] \(entry.command) → \(entry.stage) \(entry.detail ?? "")")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    session.telemetry.recording.isConfirmedRecording ? Color.red.opacity(0.75) : Color.white.opacity(0.08),
                    lineWidth: 1.5
                )
        )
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
            Text("This disconnects the camera from \(store.kit.showNetworkSSID) so DJI Mimo can connect directly. Active recording is never stopped.")
        }
        .confirmationDialog(
            "Remove \(session.camera.nickname) from show kit?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            if session.camera.bleIdentifier != nil {
                Button("Remove & Restore Camera AP", role: .destructive) {
                    Task { await store.removeCamera(session.cameraID, restoreAccessPoint: true) }
                }
            }
            Button("Remove from Kit", role: .destructive) {
                Task { await store.removeCamera(session.cameraID, restoreAccessPoint: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing disconnects the controller without stopping any active recording.")
        }
    }

    private var recordingPill: some View {
        let (label, color): (String, Color) = switch session.telemetry.recording {
        case .recording(let sec):
            (sec.map { String(format: "REC %02d:%02d", $0 / 60, $0 % 60) } ?? "REC", .red)
        case .stopped:
            ("STOPPED", .green)
        case .unknown:
            ("UNKNOWN", .orange)
        }
        return Text(label)
            .font(.caption.weight(.bold).monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.22), in: Capsule())
            .foregroundStyle(color)
    }

    private var telemetryRow: some View {
        HStack(spacing: 12) {
            Text(linkLabel)
                .font(.caption2.monospaced())
                .foregroundStyle(session.linkStatus.isConnected ? .green : .secondary)
            if let batt = session.telemetry.batteryPercent {
                Text("\(batt)%")
                    .font(.caption2.monospacedDigit())
            }
            if let free = session.telemetry.storageFreeMB {
                Text(String(format: "%.1f GB free", Double(free) / 1024.0))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(free == 0 ? .red : .primary)
            }
            if let tc = session.telemetry.timecode {
                Text(tc)
                    .font(.caption2.monospaced())
            }
            if let fw = session.telemetry.firmware {
                Text("FW \(fw)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var linkLabel: String {
        switch session.linkStatus {
        case .disconnected: "Disconnected"
        case .connecting(let phase): phase
        case .connected(let host): host
        case .reconnecting(let attempt, let max): "Reconnecting \(attempt)/\(max)"
        }
    }
}

private struct ShowNetworkSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @State private var ssid = ""
    @State private var password = ""
    @State private var passwordEdited = false
    @State private var keychainReadError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Mudi 7 Show Network") {
                    TextField("SSID", text: $ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (stored in Keychain)", text: $password)
                        .onChange(of: password) { _, _ in passwordEdited = true }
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
        }
        .preferredColorScheme(.dark)
    }
}

private struct AddDJICameraSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var role = ""
    @State private var manualIP = ""
    @State private var manualModel = "Osmo Pocket 4 Pro"

    private let modelOptions = ["Osmo Pocket 4 Pro", "Osmo Pocket 3", "Osmo Nano"]

    var body: some View {
        NavigationStack {
            Form {
                if let status = store.commissioningStatus {
                    Section("Joining \(store.kit.showNetworkSSID)") {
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
                    TextField("Role (e.g. Close-up, Wide)", text: $role)
                }
                .disabled(store.isCommissioning)

                Section("Join via Bluetooth (Recommended)") {
                    if store.isScanningBLE {
                        HStack {
                            ProgressView()
                            Text("Scanning for nearby DJI cameras…")
                                .font(.caption)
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
                                let saved = await store.addCameraByCommissioning(
                                    camera,
                                    nickname: nickname,
                                    role: role
                                )
                                if saved != nil { dismiss() }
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
                }

                Section("Manual IP Fallback (Already on \(store.kit.showNetworkSSID))") {
                    Picker("Model", selection: $manualModel) {
                        ForEach(modelOptions, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Camera IP (e.g. 192.168.8.203)", text: $manualIP)
                        .keyboardType(.decimalPad)
                    Button("Connect by IP") {
                        Task {
                            let saved = await store.addCameraByManualIP(
                                host: manualIP,
                                nickname: nickname,
                                role: role,
                                modelName: manualModel
                            )
                            if saved != nil { dismiss() }
                        }
                    }
                    .disabled(
                        store.isCommissioning
                            || manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
            .navigationTitle("Add DJI Camera")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        store.stopBLEScan()
                        dismiss()
                    }
                    .disabled(store.isCommissioning)
                }
            }
            .onDisappear { store.stopBLEScan() }
        }
        .interactiveDismissDisabled(store.isCommissioning)
        .preferredColorScheme(.dark)
    }
}
