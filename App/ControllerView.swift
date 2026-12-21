import MulticamKit
import SwiftUI

private let recitalRolePresets = ["Wide", "Close-up", "Stage / Piano", "Handheld", "Overhead", "Custom…"]

/// Dark, low-brightness Woodstock-style split-screen mosaic controller for iPad mini 5.
/// Shows all camera angles simultaneously in framed boxes without scrolling.
struct ControllerView: View {
    let store: StageControllerStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingNetworkSheet = false
    @State private var showingAddCameraSheet = false
    @State private var editingCamera: KitCamera?
    @State private var wireLogSession: DJIStationSession?

    private var gridColumns: [GridItem] {
        let count = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: count)
    }

    private var recordingCount: Int {
        store.orderedSessions.filter { $0.telemetry.recording.isConfirmedRecording }.count
    }

    private var connectedCount: Int {
        store.orderedSessions.filter { $0.linkStatus.isConnected }.count
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 10) {
                    compactTopBar
                    if let status = store.commissioningStatus {
                        statusBanner(status, tint: .blue)
                    }
                    if let error = store.lastError {
                        statusBanner(error, tint: .orange)
                    }

                    if store.orderedSessions.isEmpty {
                        emptyState
                        Spacer(minLength: 0)
                    } else {
                        ScrollView {
                            LazyVGrid(columns: gridColumns, spacing: 10) {
                                ForEach(store.orderedSessions, id: \.cameraID) { session in
                                    WoodstockCameraTile(
                                        store: store,
                                        session: session,
                                        onEdit: { editingCamera = session.camera },
                                        onShowWireLog: { wireLogSession = session }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .navigationTitle("StageCam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingNetworkSheet = true
                    } label: {
                        Label(store.kit.showNetworkSSID, systemImage: store.localStationIP != nil ? "wifi" : "wifi.slash")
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
            .sheet(item: $editingCamera) { camera in
                EditCameraSheet(store: store, camera: camera)
            }
            .sheet(item: $wireLogSession) { session in
                WireLogSheet(session: session)
            }
            .onAppear { store.refreshLocalStationIP() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.refreshLocalStationIP()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var compactTopBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: store.localStationIP != nil ? "wifi" : "wifi.slash")
                    .foregroundStyle(store.localStationIP != nil ? .green : .orange)
                Text(store.kit.showNetworkSSID)
                    .font(.caption.weight(.semibold))
                if let ip = store.localStationIP {
                    Text(ip)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not joined")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Label("\(connectedCount)/\(store.orderedSessions.count) online", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if recordingCount > 0 {
                    Label("\(recordingCount) REC", systemImage: "record.circle.fill")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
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
            Text("Tap + to join Pocket 4P, Pocket 3, or Osmo Nano to \(store.kit.showNetworkSSID) over Bluetooth, or add by IP.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// One framed box in the Woodstock split-screen mosaic.
/// Reserves bright red strictly for confirmed REC; keeps Disconnect/Edit/Restore/Remove in a menu.
private struct WoodstockCameraTile: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var confirmStop = false
    @State private var confirmRestoreAP = false
    @State private var confirmRemove = false

    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var isBusy: Bool { session.isCommandInFlight || session.isTestingCapabilities }

    private var frameBorderColor: Color {
        if isRecording { return .red }
        if !session.linkStatus.isConnected { return Color.white.opacity(0.10) }
        if session.telemetry.recording == .unknown { return .orange.opacity(0.7) }
        return Color.white.opacity(0.18)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: Brand badge + Name/Role + overflow menu
            HStack(alignment: .center, spacing: 8) {
                CameraBrandBadge(family: session.camera.family)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(session.camera.nickname)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !session.camera.isHardwareVerified {
                            Text("Unverified")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.20), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                    Text([session.camera.role, session.camera.modelName].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu {
                    Button { onEdit() } label: {
                        Label("Edit Name / Role / IP", systemImage: "pencil")
                    }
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
                        Button { session.disconnect() } label: {
                            Label("Disconnect (Keeps Recording)", systemImage: "bolt.slash")
                        }
                    } else {
                        Button { Task { await session.connect() } } label: {
                            Label("Connect", systemImage: "bolt.fill")
                        }
                    }

                    if session.camera.bleIdentifier != nil {
                        Button(role: .destructive) { confirmRestoreAP = true } label: {
                            Label("Restore Camera Wi-Fi AP", systemImage: "wifi.exclamationmark")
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

            // Woodstock 16:9 "stage box": large glanceable REC / STOPPED / UNKNOWN display + live Wi-Fi & telemetry
            VStack(spacing: 8) {
                recordingBanner

                // Live Wi-Fi connection health & speed row
                wifiHealthRow

                // Battery, storage, and isolated timecode row
                telemetryStrip
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 112)
            .background(
                isRecording ? Color.red.opacity(0.12) : Color.black.opacity(0.75),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.08), lineWidth: 1)
            )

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
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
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
                Task { await session.stopRecording() }
            }
            Button("Keep Recording", role: .cancel) {}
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
            Text("Disconnects from \(store.kit.showNetworkSSID) so DJI Mimo can connect directly. Active recording is never stopped.")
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
        let (icon, label, color): (String, String, Color) = switch session.telemetry.recording {
        case .recording(let sec):
            ("record.circle.fill", sec.map { String(format: "REC  %02d:%02d", $0 / 60, $0 % 60) } ?? "REC", .red)
        case .stopped:
            ("stop.circle", "STOPPED", Color(white: 0.78))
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
        HStack(spacing: 10) {
            if let batt = session.telemetry.batteryPercent {
                let battColor: Color = batt <= 10 ? .red : (batt <= 20 ? .orange : .secondary)
                HStack(spacing: 3) {
                    Image(systemName: session.telemetry.isCharging == true ? "battery.100.bolt" : "battery.75")
                    Text("\(batt)%")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(battColor)
            }

            if let free = session.telemetry.storageFreeMB {
                let storageText = free < 1024
                    ? "\(free) MB free"
                    : String(format: "%.1f GB free", Double(free) / 1024.0)
                let storageColor: Color = free < 1024 ? .red : (free < 5120 ? .orange : .secondary)
                HStack(spacing: 3) {
                    Image(systemName: "internaldrive")
                    Text(storageText)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(storageColor)
            }

            Spacer()

            if let fw = session.telemetry.firmware {
                Text("FW \(fw)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var primaryControlRow: some View {
        switch session.linkStatus {
        case .connected:
            HStack(spacing: 10) {
                if isRecording {
                    Button {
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
                    .tint(Color(white: 0.24))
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
                    .tint(Color(red: 0.55, green: 0.14, blue: 0.14))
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
                Task { await session.connect() }
            } label: {
                Label("Connect", systemImage: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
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

private struct CameraBrandBadge: View {
    let family: CameraFamily

    var body: some View {
        let (label, icon, tint): (String, String, Color) = switch family {
        case .djiStation, .djiBluetooth:
            ("DJI", "video.fill", .cyan)
        case .insta360GPSRemote, .insta360Bluetooth:
            ("360", "camera.aperture", .yellow)
        case .iPhoneCamera:
            ("iOS", "iphone", .mint)
        }
        return VStack(spacing: 1) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(label)
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .tracking(0.5)
        }
        .foregroundStyle(tint)
        .frame(width: 36, height: 36)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
        .accessibilityLabel("\(label) camera")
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
                Section("Mudi 7 Show Network") {
                    TextField("SSID", text: $ssid)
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

private struct AddDJICameraSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var selectedRole = "Wide"
    @State private var customRole = ""
    @State private var manualIP = ""
    @State private var manualModel = "Osmo Pocket 4 Pro"

    private let modelOptions = ["Osmo Pocket 4 Pro", "Osmo Pocket 3", "Osmo Nano"]

    private var resolvedRole: String {
        selectedRole == "Custom…" ? customRole : selectedRole
    }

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
                    Picker("Role", selection: $selectedRole) {
                        ForEach(recitalRolePresets, id: \.self) { Text($0).tag($0) }
                    }
                    if selectedRole == "Custom…" {
                        TextField("Custom role", text: $customRole)
                    }
                }
                .disabled(store.isCommissioning)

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
                                    role: resolvedRole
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

                Section("Manual IP Fallback (Already on \(store.kit.showNetworkSSID))") {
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
                                role: resolvedRole,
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

private struct EditCameraSheet: View {
    let store: StageControllerStore
    let camera: KitCamera
    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var selectedRole = "Wide"
    @State private var customRole = ""
    @State private var host = ""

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
                        if store.updateCamera(
                            camera.id,
                            nickname: nickname,
                            role: resolvedRole,
                            host: host
                        ) {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                nickname = camera.nickname
                host = camera.lastKnownHost ?? ""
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
    let session: DJIStationSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if session.commandLog.isEmpty {
                    Text("No commands sent yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.commandLog) { entry in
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
            .navigationTitle("\(session.camera.nickname) Wire Log")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
