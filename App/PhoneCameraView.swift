import AVFoundation
import StageCamKit
import SwiftUI
import UIKit

/// Dark, auditorium-safe iPhone Camera Node view.
/// Exposes live local preview, fragmented QuickTime recording (`movieFragmentInterval`), physical
/// lens switching, battery/storage/thermal telemetry, Bonjour/IP LAN status, blackout dim mode,
/// local manual start/confirmed stop, and Device Role switching.
struct PhoneCameraView: View {
    let recorder: PhoneCameraRecorder
    let server: PhoneCameraServer
    let roleOverride: DeviceRoleOverride
    let onRoleOverrideChanged: (DeviceRoleOverride) -> Void

    @State private var isScreenDimmed = false
    @State private var showingSettings = false
    @State private var confirmLocalStop = false
    @State private var stopTargetTakeID: UUID?
    @State private var isLocalCommandBusy = false

    private var formattedElapsed: String {
        let total = recorder.recordingElapsedSeconds
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%02d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    private var connectionAddressLabel: String {
        if let ip = recorder.localWiFiIP {
            return "\(ip):\(server.listeningPort)"
        }
        return "Port \(server.listeningPort) · No Wi-Fi"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isScreenDimmed {
                dimmedBlackoutOverlay
            } else {
                activeCameraNodeUI
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(isScreenDimmed)
        .confirmationDialog(
            "Stop local recording?",
            isPresented: $confirmLocalStop,
            titleVisibility: .visible
        ) {
            Button("Stop Recording", role: .destructive) {
                guard let approvedTake = stopTargetTakeID,
                      recorder.activeTakeID == approvedTake,
                      recorder.isRecording
                else {
                    stopTargetTakeID = nil
                    return
                }
                stopTargetTakeID = nil
                Task {
                    isLocalCommandBusy = true
                    _ = await recorder.stopRecording()
                    isLocalCommandBusy = false
                }
            }
            Button("Keep Recording", role: .cancel) {
                stopTargetTakeID = nil
            }
        } message: {
            Text("Finalizes the current fragmented QuickTime movie on this iPhone.")
        }
        .onChange(of: recorder.activeTakeID) { _, _ in
            confirmLocalStop = false
            stopTargetTakeID = nil
        }
        .onChange(of: recorder.isRecording) { _, isRec in
            if !isRec {
                confirmLocalStop = false
                stopTargetTakeID = nil
            }
        }
        .sheet(isPresented: $showingSettings) {
            PhoneCameraNodeSettingsSheet(
                recorder: recorder,
                server: server,
                roleOverride: roleOverride,
                onRoleOverrideChanged: onRoleOverrideChanged
            )
        }
    }

    private var dimmedBlackoutOverlay: some View {
        VStack(spacing: 14) {
            Spacer()
            HStack(spacing: 10) {
                Circle()
                    .fill(recorder.isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.22))
                    .frame(width: 10, height: 10)
                Text(recorder.isRecording ? "REC \(formattedElapsed)" : "STANDBY")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(recorder.isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.28))
            }
            Text("Tap anywhere to wake viewfinder · Screen stays awake")
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.20))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .contentShape(Rectangle())
        .onTapGesture {
            isScreenDimmed = false
        }
    }

    private var activeCameraNodeUI: some View {
        VStack(spacing: 10) {
            tallyHeader

            if let permissionError = recorder.permissionError {
                warningBanner(permissionError, tint: .red)
            }
            if let interruption = recorder.interruptionBanner {
                warningBanner(interruption, tint: .orange)
            }
            if let error = recorder.lastError ?? server.lastError {
                warningBanner(error, tint: .orange)
            }

            // Live local camera viewfinder
            ZStack(alignment: .bottomLeading) {
                if recorder.isConfigured {
                    CameraPreviewLayerView(session: recorder.captureSession)
                } else {
                    ZStack {
                        Color(white: 0.06)
                        VStack(spacing: 8) {
                            Image(systemName: "video.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text(recorder.permissionError == nil ? "Starting camera preview…" : "Camera unavailable")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Bottom-left technical pill on viewfinder
                HStack(spacing: 8) {
                    Text("\(recorder.resolution.label) · \(recorder.frameRate)p")
                    Text("·")
                    Text("\(Int(recorder.movieFragmentIntervalSeconds))s frag MOV")
                    if recorder.isPreviewStreaming {
                        Text("· LAN Preview")
                            .foregroundStyle(.cyan)
                    }
                }
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        recorder.isRecording ? Color.red : Color.white.opacity(0.14),
                        lineWidth: recorder.isRecording ? 3 : 1
                    )
            )

            // Physical lens selector pills
            if !recorder.availableLenses.isEmpty {
                lensSelectorRow
            }

            // Telemetry & LAN network strip
            telemetryCard

            // Bottom local manual control bar
            bottomControls
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var tallyHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(recorder.isRecording ? Color.red : Color(white: 0.35))
                    .frame(width: 11, height: 11)
                Text(recorder.isRecording ? "REC  \(formattedElapsed)" : "STANDBY")
                    .font(.title3.weight(.heavy).monospacedDigit())
                    .foregroundStyle(recorder.isRecording ? .red : .white)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: server.connectedClientCount > 0 ? "antenna.radiowaves.left.and.right" : "wifi")
                        .foregroundStyle(server.connectedClientCount > 0 ? .green : .secondary)
                    Text(server.connectedClientCount > 0
                        ? "\(server.connectedClientCount) Controller\(server.connectedClientCount == 1 ? "" : "s")"
                        : server.bonjourServiceName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                Text(connectionAddressLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            recorder.isRecording ? Color.red.opacity(0.16) : Color(white: 0.09),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(recorder.isRecording ? Color.red.opacity(0.75) : Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private var lensSelectorRow: some View {
        HStack(spacing: 8) {
            ForEach(recorder.availableLenses) { descriptor in
                let selected = recorder.activeLens == descriptor.lens
                Button {
                    Task {
                        _ = await recorder.selectLens(descriptor.lens)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(descriptor.displayLabel)
                            .font(.subheadline.weight(.bold).monospacedDigit())
                        if recorder.isRecording && selected {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(selected ? Color.blue : Color(white: 0.16))
                .disabled(recorder.isRecordingOrTransitioning || !recorder.isConfigured)
            }
        }
    }

    private var telemetryCard: some View {
        HStack(spacing: 12) {
            if let pct = recorder.batteryPercent {
                let charging = recorder.isCharging == true
                Label(
                    "\(pct)%",
                    systemImage: charging ? "battery.100.bolt" : (pct <= 20 ? "battery.25" : "battery.75")
                )
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(charging ? .green : (pct <= 15 ? .red : (pct <= 25 ? .orange : .primary)))
            }

            if let freeMB = recorder.storageFreeMB {
                let text = freeMB < 1024
                    ? "\(freeMB) MB"
                    : String(format: "%.1f GB", Double(freeMB) / 1024.0)
                Label(text, systemImage: "internaldrive")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(freeMB < 1024 ? .red : (freeMB < 5120 ? .orange : .secondary))
            }

            if recorder.thermalState >= .serious {
                Label(
                    recorder.thermalState == .critical ? "Critical Heat" : "Warm",
                    systemImage: "thermometer.high"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(recorder.thermalState == .critical ? .red : .orange)
            }

            Spacer()

            if let tc = recorder.timecode {
                Text(tc)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private var bottomControls: some View {
        HStack(spacing: 10) {
            Button {
                isScreenDimmed = true
            } label: {
                Label("Dim", systemImage: "moon.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 48)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .accessibilityLabel("Black out screen for dark auditorium")

            if recorder.isRecording {
                Button {
                    stopTargetTakeID = recorder.activeTakeID
                    confirmLocalStop = true
                } label: {
                    Label("Stop Recording", systemImage: "stop.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.26))
                .disabled(isLocalCommandBusy || recorder.isRecordingTransitionInFlight)
            } else {
                Button {
                    Task {
                        isLocalCommandBusy = true
                        _ = await recorder.startRecording()
                        isLocalCommandBusy = false
                    }
                } label: {
                    Label(recorder.isRecordingTransitionInFlight ? "Starting…" : "Start Recording", systemImage: "record.circle.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.65, green: 0.12, blue: 0.12))
                .disabled(isLocalCommandBusy || recorder.isRecordingTransitionInFlight || !recorder.isConfigured)
            }

            Button {
                showingSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.title3)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .accessibilityLabel("Camera Node Settings")
        }
    }

    private func warningBanner(_ text: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .lineLimit(3)
            Spacer()
        }
        .padding(9)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Hosts `AVCaptureVideoPreviewLayer` cleanly for live local iPhone viewfinder preview.
private struct CameraPreviewLayerView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }

    final class PreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

/// Settings sheet for iPhone Camera Node mode: Role Override, Node Name, Passcode, Format,
/// Fragment Interval, and recorded fragmented `.mov` clip export.
private struct PhoneCameraNodeSettingsSheet: View {
    let recorder: PhoneCameraRecorder
    let server: PhoneCameraServer
    let roleOverride: DeviceRoleOverride
    let onRoleOverrideChanged: (DeviceRoleOverride) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedRole: DeviceRoleOverride = .auto
    @State private var displayName = ""
    @State private var passcode = ""
    @State private var selectedResolution: PresetResolution = .p4K
    @State private var selectedFPS: Int = 30
    @State private var selectedFragmentSeconds: Double = 2.0
    @State private var showAllClips = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Device Role", selection: $selectedRole) {
                        ForEach(DeviceRoleOverride.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .disabled(recorder.isRecordingOrTransitioning)
                    .onChange(of: selectedRole) { _, newValue in
                        guard !recorder.isRecordingOrTransitioning else { return }
                        onRoleOverrideChanged(newValue)
                        if newValue == .controller {
                            dismiss()
                        }
                    }
                } header: {
                    Text("Device Role")
                } footer: {
                    Text(recorder.isRecordingOrTransitioning
                        ? "Stop recording before changing device role."
                        : "Auto runs Controller on iPad and Camera Node on iPhone. Switch to Controller to control other cameras from this device.")
                }

                Section {
                    TextField("Camera Node Name", text: $displayName)
                        .autocorrectionDisabled()
                    SecureField("LAN Passcode (optional, Keychain)", text: $passcode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    LabeledContent("Bonjour Service", value: PhoneCameraProtocol.serviceType)
                    LabeledContent("Local Address", value: recorder.localWiFiIP.map { "\($0):\(server.listeningPort)" } ?? "Port \(server.listeningPort)")
                    LabeledContent("Node ID", value: String(recorder.nodeID.uuidString.prefix(8)))
                } header: {
                    Text("LAN Control & Discovery")
                } footer: {
                    Text("Controller iPads find this iPhone automatically via Bonjour or by manual IP:port. Setting a passcode requires matching entry on the controller.")
                }

                Section {
                    Picker("Resolution", selection: $selectedResolution) {
                        ForEach(PresetResolution.allCases, id: \.self) { res in
                            Text(res.label).tag(res)
                        }
                    }
                    Picker("Frame Rate", selection: $selectedFPS) {
                        ForEach([24, 25, 30, 60], id: \.self) { fps in
                            Text("\(fps) fps").tag(fps)
                        }
                    }
                    Picker("Fragment Interval", selection: $selectedFragmentSeconds) {
                        Text("2 seconds (Safest)").tag(2.0)
                        Text("5 seconds").tag(5.0)
                        Text("10 seconds").tag(10.0)
                    }
                } header: {
                    Text("Local Fragmented Recording")
                } footer: {
                    Text("Writes QuickTime movie fragments every \(Int(selectedFragmentSeconds)) s (`movieFragmentInterval`) so a dead battery or crash preserves recorded footage up to the last fragment.")
                }
                .disabled(recorder.isRecordingOrTransitioning)

                if !recorder.recentClipURLs.isEmpty {
                    Section("Recorded Clips (\(recorder.recentClipURLs.count))") {
                        let visibleClips = showAllClips
                            ? recorder.recentClipURLs
                            : Array(recorder.recentClipURLs.prefix(10))
                        ForEach(visibleClips, id: \.self) { url in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                    if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }
                        }
                        if recorder.recentClipURLs.count > 10 {
                            Button(showAllClips ? "Show Fewer Clips" : "Show All \(recorder.recentClipURLs.count) Clips") {
                                showAllClips.toggle()
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }
            }
            .navigationTitle("Camera Node")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveChanges()
                        dismiss()
                    }
                }
            }
            .onAppear {
                selectedRole = roleOverride
                displayName = recorder.nodeDisplayName
                passcode = recorder.loadPasscode() ?? ""
                selectedResolution = recorder.resolution
                selectedFPS = recorder.frameRate
                selectedFragmentSeconds = recorder.movieFragmentIntervalSeconds
            }
        }
        .preferredColorScheme(.dark)
    }

    private func saveChanges() {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = !trimmedName.isEmpty && trimmedName != recorder.nodeDisplayName
        if nameChanged {
            recorder.nodeDisplayName = trimmedName
        }
        recorder.savePasscode(passcode)
        if !recorder.isRecordingOrTransitioning {
            recorder.setMovieFragmentInterval(seconds: selectedFragmentSeconds)
            if selectedResolution != recorder.resolution || selectedFPS != recorder.frameRate {
                Task {
                    _ = await recorder.setFormat(resolution: selectedResolution, frameRate: selectedFPS)
                }
            }
        }
        if nameChanged && !recorder.isRecordingOrTransitioning {
            _ = server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: recorder.nodeDisplayName)
        }
    }
}
