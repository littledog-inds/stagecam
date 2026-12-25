import StageCamKit
import SwiftUI

let recitalRolePresets = ["Wide", "Close-up", "Stage / Piano", "Handheld", "Overhead", "Custom…"]

struct WireLogTarget: Identifiable {
    let id: UUID
    let nickname: String
    let entries: [CommandTimingEntry]
}

struct ShowNetworkSheet: View {
    private enum Field: Hashable {
        case ssid
        case passwordPlain
        case passwordSecure
    }

    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedField: Field?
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
                        .focused($focusedField, equals: .ssid)
                        .submitLabel(.next)
                        .onSubmit {
                            focusedField = showPassword ? .passwordPlain : .passwordSecure
                        }
                    HStack {
                        Group {
                            if showPassword {
                                TextField("Password (stored in Keychain)", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .focused($focusedField, equals: .passwordPlain)
                                    .submitLabel(.done)
                                    .onSubmit { focusedField = nil }
                            } else {
                                SecureField("Password (stored in Keychain)", text: $password)
                                    .focused($focusedField, equals: .passwordSecure)
                                    .submitLabel(.done)
                                    .onSubmit { focusedField = nil }
                            }
                        }
                        .onChange(of: password) { _, _ in passwordEdited = true }

                        Button {
                            let wasFocusedOnPassword = focusedField == .passwordPlain || focusedField == .passwordSecure
                            showPassword.toggle()
                            if wasFocusedOnPassword {
                                focusedField = showPassword ? .passwordPlain : .passwordSecure
                            }
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8))
                        .hoverEffect(.highlight)
                        .sensoryFeedback(.selection, trigger: showPassword)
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
                            .foregroundStyle(ConsolePalette.amberText)
                    }
                }
                if let error = store.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.amberText)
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

struct AddCameraSheet: View {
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
                            .foregroundStyle(ConsolePalette.amberText)
                    }
                }

                if selectedKind == .dji {
                    djiSections
                } else {
                    iphoneSections
                }

                Section("Name & Role (Optional)") {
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
            .onAppear {
                if selectedKind == .dji && !store.isScanningBLE && !store.isCommissioning {
                    store.startBLEScan()
                }
            }
            .onChange(of: selectedKind) { _, next in
                if next == .iphone {
                    store.stopBLEScan()
                    store.startPhoneBonjourBrowse()
                } else {
                    store.stopPhoneBonjourBrowse()
                    if !store.isScanningBLE && !store.isCommissioning {
                        store.startBLEScan()
                    }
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
                    Button {
                        store.stopBLEScan()
                    } label: {
                        Text("Stop")
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button("Scan Nearby DJI Cameras") {
                    store.startBLEScan()
                }
                .hoverEffect(.highlight)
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
                            .consoleTailTruncatingLabel()
                        Text(camera.modelName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                }
                .hoverEffect(.highlight)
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
            .hoverEffect(.highlight)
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
                    Button {
                        store.stopPhoneBonjourBrowse()
                    } label: {
                        Text("Stop")
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button("Discover iPhone Camera Nodes") {
                    store.startPhoneBonjourBrowse()
                }
                .hoverEffect(.highlight)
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
                            .consoleTailTruncatingLabel()
                        Text([node.modelName, node.port.map { "port \($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                }
                .hoverEffect(.highlight)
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
            .hoverEffect(.highlight)
            .disabled(
                store.isCommissioning
                    || manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }
}

struct EditCameraSheet: View {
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
                CameraCapabilitiesSectionView(profile: store.featureProfile(for: camera))
                if let error = store.lastError {
                    Section {
                        Text(error).font(.caption).foregroundStyle(ConsolePalette.amberText)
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

struct WireLogSheet: View {
    private enum WireLogTab: String, CaseIterable, Identifiable {
        case commands = "Commands"
        case liveWire = "Live Wire"
        var id: String { rawValue }
    }

    let store: StageControllerStore
    let target: WireLogTarget
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: WireLogTab = .commands

    private var inspectorEnabled: Bool {
        store.kit.preferences.protocolInspectorEnabled
    }

    var body: some View {
        NavigationStack {
            Group {
                if inspectorEnabled {
                    VStack(spacing: 0) {
                        Picker("Wire Log View", selection: $selectedTab) {
                            ForEach(WireLogTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)

                        if selectedTab == .commands {
                            commandEntriesList
                        } else {
                            ProtocolInspectorView(
                                inspector: store.protocolInspector,
                                cameraID: target.id,
                                cameraName: target.nickname,
                                isDimmed: store.isAuditoriumDimActive
                            )
                        }
                    }
                } else {
                    commandEntriesList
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

    @ViewBuilder
    private var commandEntriesList: some View {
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
        .consoleFormStyle()
    }
}
