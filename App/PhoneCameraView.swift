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

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
                    // Re-validate immediately before dispatch so a remote restart between
                    // confirmation tap and Task execution can never halt a newer take.
                    guard recorder.activeTakeID == approvedTake,
                          recorder.isRecording,
                          !recorder.isRecordingTransitionInFlight,
                          !isLocalCommandBusy
                    else {
                        return
                    }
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
        .onChange(of: recorder.isRecording) { wasRec, isRec in
            if !isRec {
                confirmLocalStop = false
                stopTargetTakeID = nil
            }
            AccessibilityAnnouncer.announce(
                AccessibilityAnnouncementFormatter.phoneNodeRecordingTransition(
                    wasRecording: wasRec,
                    isRecording: isRec
                )
            )
        }
        .onChange(of: recorder.unexpectedRecordingAlert) { _, nextAlert in
            if let nextAlert {
                AccessibilityAnnouncer.announce(
                    AccessibilityAnnouncementFormatter.criticalAlert(message: nextAlert)
                )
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
                if differentiateWithoutColor {
                    Image(systemName: recorder.isRecording ? "record.circle.fill" : "pause.circle")
                        .font(.subheadline)
                        .foregroundStyle(recorder.isRecording ? Color.red.opacity(0.75) : Color.white.opacity(0.35))
                } else {
                    Circle()
                        .fill(recorder.isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.22))
                        .frame(width: 10, height: 10)
                }
                Text(recorder.isRecording ? "REC \(formattedElapsed)" : "STANDBY")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(recorder.isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.28))
                    .consoleSingleLinePill()
                if !recorder.isAudioAvailable {
                    Text("NO AUDIO")
                        .font(.caption2.weight(.bold))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ConsolePalette.amberWarning.opacity(0.25), in: Capsule())
                        .foregroundStyle(ConsolePalette.amberText)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                recorder.isRecording
                    ? "Screen blacked out, recording \(formattedElapsed)\(recorder.isAudioAvailable ? "" : ", no audio")"
                    : "Screen blacked out, standby\(recorder.isAudioAvailable ? "" : ", no audio")"
            )

            if let alert = recorder.unexpectedRecordingAlert {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ConsolePalette.crimsonBadge)
                    Text(alert)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .background(
                    reduceTransparency ? ConsolePalette.opaqueHUDSurface : ConsolePalette.crimsonTally.opacity(0.32),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            ConsolePalette.crimsonBadge.opacity(colorSchemeContrast == .increased ? 1.0 : 0.75),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
                .padding(.horizontal, 20)
            }

            Button {
                isScreenDimmed = false
            } label: {
                Text("Wake Screen from Blackout")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.white.opacity(colorSchemeContrast == .increased ? 0.55 : 0.28))
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Wake Screen from Blackout")
            .accessibilityHint("Restores the camera viewfinder and controls.")

            Text("Double-tap anywhere to wake viewfinder · Screen stays awake")
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.24))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .accessibilityHidden(true)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            isScreenDimmed = false
        }
        .accessibilityAction(named: Text("Wake Screen from Blackout")) {
            isScreenDimmed = false
        }
        .accessibilityAction(.escape) {
            isScreenDimmed = false
        }
    }

    private var activeCameraNodeUI: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height
            let outerLayout = isLandscape
                ? AnyLayout(HStackLayout(spacing: 10))
                : AnyLayout(VStackLayout(spacing: 10))

            outerLayout {
                VStack(spacing: isLandscape ? 8 : 10) {
                    tallyHeader
                    cameraNodeBanners
                    viewfinderCard
                    if !isLandscape, !recorder.availableLenses.isEmpty {
                        lensSelectorRow
                    }
                    telemetryCard
                    if !isLandscape {
                        bottomControls
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isLandscape {
                    landscapeControlRail
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    /// Broadcast cinema-camera side rail for landscape tripod orientation while keeping
    /// `viewfinderCard` at a single stable SwiftUI identity across rotations.
    /// Falls back cleanly to vertical scrolling on compact heights or larger Dynamic Type sizes
    /// so settings, lens stops, record shutter, and blackout controls never clip.
    private var landscapeControlRail: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 10) {
                landscapeRailTopControls
                Spacer(minLength: 4)
                landscapeRecordButton
                Spacer(minLength: 4)
                landscapeRailDimButton
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 6)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    landscapeRailTopControls
                    landscapeRecordButton
                    landscapeRailDimButton
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
            }
        }
        .background(ConsolePalette.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ConsolePalette.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var landscapeRailTopControls: some View {
        Button {
            showingSettings = true
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.title3)
                .frame(width: 52, height: 48)
        }
        .buttonStyle(.bordered)
        .tint(.white)
        .accessibilityLabel("Camera Node Settings")

        if !recorder.availableLenses.isEmpty {
            VStack(spacing: 6) {
                ForEach(recorder.availableLenses) { descriptor in
                    let selected = recorder.activeLens == descriptor.lens
                    Button {
                        Task { _ = await recorder.selectLens(descriptor.lens) }
                    } label: {
                        Text(descriptor.displayLabel)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .consoleSingleLinePill()
                            .frame(minWidth: 56, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(selected ? ConsolePalette.steelInteractive : ConsolePalette.elevatedSurface)
                    .disabled(recorder.isRecordingOrTransitioning || !recorder.isConfigured)
                    .accessibilityLabel("\(descriptor.displayLabel) lens\(selected ? ", active" : "")")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var landscapeRailDimButton: some View {
        Button {
            isScreenDimmed = true
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "moon.fill")
                    .font(.subheadline)
                Text("Dim")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .frame(minWidth: 56, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(.white)
        .accessibilityLabel("Black out screen for dark auditorium")
    }

    private var landscapeRecordButton: some View {
        RecordShutterButton(
            isRecording: recorder.isRecording,
            isBusy: isLocalCommandBusy || recorder.isRecordingTransitionInFlight,
            isDisabled: !recorder.isRecording && !recorder.isConfigured,
            size: .shutter,
            accessibilityTitle: recorder.isRecording ? "Stop Recording" : "Start Recording"
        ) {
            if recorder.isRecording {
                stopTargetTakeID = recorder.activeTakeID
                confirmLocalStop = true
            } else {
                Task {
                    isLocalCommandBusy = true
                    _ = await recorder.startRecording()
                    isLocalCommandBusy = false
                }
            }
        }
    }

    @ViewBuilder
    private var cameraNodeBanners: some View {
        if let alert = recorder.unexpectedRecordingAlert {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(ConsolePalette.crimsonBadge)
                Text(alert)
                    .font(.caption.weight(.semibold))
                    .lineLimit(3)
                Spacer()
                Button {
                    recorder.dismissRecordingAlert()
                } label: {
                    Text("Dismiss")
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(9)
            .background(ConsolePalette.crimsonTally.opacity(0.26), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ConsolePalette.crimsonBadge.opacity(0.75), lineWidth: 1)
            )
        }
        if !recorder.isAudioAvailable {
            warningBanner("NO AUDIO — Microphone unavailable or denied. Recording video only.", tint: ConsolePalette.amberWarning)
        }
        if let permissionError = recorder.permissionError {
            warningBanner(permissionError, tint: ConsolePalette.crimsonBadge)
        }
        if let pressure = recorder.systemPressureBanner {
            warningBanner(pressure, tint: ConsolePalette.amberWarning)
        }
        if let interruption = recorder.interruptionBanner {
            warningBanner(interruption, tint: ConsolePalette.amberWarning)
        }
        if let error = recorder.lastError ?? server.lastError,
           error != recorder.unexpectedRecordingAlert
        {
            warningBanner(error, tint: ConsolePalette.amberWarning)
        }
    }

    private var viewfinderCard: some View {
        ZStack(alignment: .bottomLeading) {
            if recorder.isConfigured {
                CameraPreviewLayerView(
                    session: recorder.captureSession,
                    onPreviewLayerReady: { layer in
                        recorder.attachPreviewLayer(layer)
                    }
                )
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

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text("\(recorder.resolution.label) · \(recorder.frameRate)p")
                        .consoleSingleLinePill()
                    Text("·")
                    Text("\(Int(recorder.movieFragmentIntervalSeconds))s frag MOV")
                        .consoleSingleLinePill()
                    if recorder.isPreviewStreaming {
                        Text("· LAN Preview")
                            .foregroundStyle(ConsolePalette.steelHighlight)
                            .consoleSingleLinePill()
                    }
                }
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.68), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                        lineWidth: (reduceTransparency || colorSchemeContrast == .increased) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                    )
                )
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    recorder.isRecording ? ConsolePalette.crimsonBadge : ConsolePalette.hairline,
                    lineWidth: recorder.isRecording ? 3 : 1
                )
        )
    }

    private var tallyHeader: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 8) {
                if differentiateWithoutColor {
                    Image(systemName: recorder.isRecording ? "record.circle.fill" : "pause.circle")
                        .font(.subheadline)
                        .foregroundStyle(recorder.isRecording ? Color.red : Color(white: 0.55))
                } else {
                    Circle()
                        .fill(recorder.isRecording ? Color.red : Color(white: 0.35))
                        .frame(width: 11, height: 11)
                }
                Text(recorder.isRecording ? "REC  \(formattedElapsed)" : "STANDBY")
                    .font(.title3.weight(.heavy).monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(recorder.isRecording ? ConsolePalette.crimsonBadge : .white)
                    .consoleSingleLinePill()
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 6)
            }

            VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: server.connectedClientCount > 0 ? "antenna.radiowaves.left.and.right" : "wifi")
                        .foregroundStyle(server.connectedClientCount > 0 ? .green : .secondary)
                    Text(server.connectedClientCount > 0
                        ? "\(server.connectedClientCount) Controller\(server.connectedClientCount == 1 ? "" : "s")"
                        : server.bonjourServiceName)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .consoleTailTruncatingLabel()
                }
                Text(connectionAddressLabel)
                    .font(.caption2.monospaced().monospacedDigit())
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            recorder.isRecording
                ? (reduceTransparency ? ConsolePalette.opaqueHUDSurface : Color.red.opacity(0.16))
                : ConsolePalette.cardSurface,
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    recorder.isRecording
                        ? Color.red.opacity(colorSchemeContrast == .increased ? 1.0 : 0.75)
                        : ConsolePalette.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        )
    }

    private var lensSelectorRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(recorder.availableLenses) { descriptor in
                    portraitLensButton(descriptor, expandWidth: true)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(recorder.availableLenses) { descriptor in
                        portraitLensButton(descriptor, expandWidth: false)
                    }
                }
            }
        }
    }

    private func portraitLensButton(_ descriptor: PhoneLensDescriptor, expandWidth: Bool) -> some View {
        let selected = recorder.activeLens == descriptor.lens
        return Button {
            Task {
                _ = await recorder.selectLens(descriptor.lens)
            }
        } label: {
            HStack(spacing: 4) {
                Text(descriptor.displayLabel)
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .consoleSingleLinePill()
                if recorder.isRecording && selected {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                }
            }
            .frame(minWidth: 44, maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? ConsolePalette.steelInteractive : ConsolePalette.elevatedSurface)
        .disabled(recorder.isRecordingOrTransitioning || !recorder.isConfigured)
        .accessibilityLabel("\(descriptor.displayLabel) lens\(selected ? ", active" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var telemetryCard: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                telemetryLeadingItems
                Spacer(minLength: 6)
                telemetryTimecodeItem
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    telemetryLeadingItems
                    telemetryTimecodeItem
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var telemetryLeadingItems: some View {
        if let pct = recorder.batteryPercent {
            let charging = recorder.isCharging == true
            Label(
                "\(pct)%",
                systemImage: charging ? "battery.100.bolt" : (pct <= 20 ? "battery.25" : "battery.75")
            )
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(charging ? .green : (pct <= 15 ? .red : (pct <= 25 ? .orange : .primary)))
            .consoleSingleLinePill()
        }

        if let freeMB = recorder.storageFreeMB {
            let text = freeMB < 1024
                ? "\(freeMB) MB"
                : String(format: "%.1f GB", Double(freeMB) / 1024.0)
            Label(text, systemImage: "internaldrive")
                .font(.caption.monospacedDigit())
                .foregroundStyle(freeMB < 1024 ? .red : (freeMB < 5120 ? .orange : .secondary))
                .consoleSingleLinePill()
        }

        if recorder.thermalState >= .serious {
            Label(
                recorder.thermalState == .critical ? "Critical Heat" : "Warm",
                systemImage: "thermometer.high"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(recorder.thermalState == .critical ? .red : .orange)
            .consoleSingleLinePill()
        }
    }

    @ViewBuilder
    private var telemetryTimecodeItem: some View {
        if let tc = recorder.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    private var bottomControls: some View {
        HStack(spacing: 12) {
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

            Spacer(minLength: 8)

            RecordShutterButton(
                isRecording: recorder.isRecording,
                isBusy: isLocalCommandBusy || recorder.isRecordingTransitionInFlight,
                isDisabled: !recorder.isRecording && !recorder.isConfigured,
                size: .shutter,
                accessibilityTitle: recorder.isRecording ? "Stop Recording" : "Start Recording"
            ) {
                if recorder.isRecording {
                    stopTargetTakeID = recorder.activeTakeID
                    confirmLocalStop = true
                } else {
                    Task {
                        isLocalCommandBusy = true
                        _ = await recorder.startRecording()
                        isLocalCommandBusy = false
                    }
                }
            }

            Spacer(minLength: 8)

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
    let onPreviewLayerReady: (AVCaptureVideoPreviewLayer) -> Void

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        onPreviewLayerReady(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
            onPreviewLayerReady(uiView.previewLayer)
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
    @State private var originalPasscode: String?
    @State private var passcodeLoadError: String?
    @State private var passcodeSaveError: String?
    @State private var selectedResolution: PresetResolution = .p4K
    @State private var selectedFPS: Int = 30
    @State private var selectedFragmentSeconds: Double = 2.0
    @State private var shareStorageWithController = false
    @State private var localMetadataConsent: PhoneNodeLocalMetadataConsent = .default
    @State private var showAllClips = false
    @State private var confirmEraseNodeData = false
    @State private var eraseFeedbackMessage: String?
    @State private var clipPendingDelete: URL?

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
                    if let loadError = passcodeLoadError {
                        Text("Keychain read failed (\(loadError)). Passcode editing disabled until Keychain is accessible.")
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.amberText)
                    } else {
                        SecureField("LAN Passcode (optional, Keychain)", text: $passcode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if let saveError = passcodeSaveError {
                        Text(saveError)
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.crimsonBadge)
                    }
                    LabeledContent("Bonjour Service", value: PhoneCameraProtocol.serviceType)
                    LabeledContent("Local Address", value: recorder.localWiFiIP.map { "\($0):\(server.listeningPort)" } ?? "Port \(server.listeningPort)")
                    LabeledContent("Node ID", value: String(recorder.nodeID.uuidString.prefix(8)))
                } header: {
                    Text("LAN Control & Discovery")
                } footer: {
                    Text("Controller iPads find this iPhone automatically via Bonjour or by manual IP:port. Setting a passcode requires matching entry on the controller.")
                }

                Section {
                    Toggle("Share Storage Space with Controller", isOn: $shareStorageWithController)
                    Toggle("Embed Take Identity Metadata", isOn: $localMetadataConsent.allowControllerIdentityMetadata)
                    Toggle("Stamp Cue Chapters (.mov)", isOn: $localMetadataConsent.allowCueChapters)
                    Toggle("Stamp Clock-Synced Timecode", isOn: $localMetadataConsent.allowClockSyncedTimecode)
                    Toggle("Record Optics & Audio Route", isOn: $localMetadataConsent.allowOpticsAndColorMetadata)
                    Toggle("Allow Controller Venue Label", isOn: $localMetadataConsent.allowManualVenueLabel)
                    Link(destination: StageCamAboutInfo.defaultPrivacyPolicyURL) {
                        HStack {
                            Label("Privacy Policy", systemImage: "hand.raised")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Erase Local Camera Node Data", role: .destructive) {
                        confirmEraseNodeData = true
                    }
                    .disabled(recorder.isRecordingOrTransitioning)
                    if let feedback = eraseFeedbackMessage {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Privacy & Local Data")
                } footer: {
                    Text("Storage capacity stays on this device unless you enable sharing with your connected StageCam controller. Erasing local data clears the saved Keychain passcode and Camera Node preferences without deleting recorded clips.")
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
                    Section {
                        let visibleClips = showAllClips
                            ? recorder.recentClipURLs
                            : Array(recorder.recentClipURLs.prefix(10))
                        ForEach(visibleClips, id: \.self) { url in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.caption.monospaced())
                                        .consoleTailTruncatingLabel()
                                    if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                ShareLink(item: url) {
                                    Label("Share \(url.lastPathComponent)", systemImage: "square.and.arrow.up")
                                        .labelStyle(.iconOnly)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                Button(role: .destructive) {
                                    clipPendingDelete = url
                                } label: {
                                    Image(systemName: "trash")
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(recorder.isRecordingOrTransitioning)
                                .accessibilityLabel("Delete \(url.lastPathComponent)")
                            }
                        }
                        if recorder.recentClipURLs.count > 10 {
                            Button(showAllClips ? "Show Fewer Clips" : "Show All \(recorder.recentClipURLs.count) Clips") {
                                showAllClips.toggle()
                            }
                            .font(.caption.weight(.semibold).monospacedDigit())
                        }
                    } header: {
                        Text("Recorded Clips (\(recorder.recentClipURLs.count))")
                            .monospacedDigit()
                    }
                }
            }
            .consoleFormStyle()
            .navigationTitle("Camera Node")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if saveChanges() {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                selectedRole = roleOverride
                displayName = recorder.nodeDisplayName
                switch recorder.loadPasscodeResult() {
                case .success(let stored):
                    originalPasscode = stored ?? ""
                    passcode = stored ?? ""
                    passcodeLoadError = nil
                case .failure(let error):
                    originalPasscode = nil
                    passcode = ""
                    passcodeLoadError = error.localizedDescription
                }
                passcodeSaveError = nil
                selectedResolution = recorder.resolution
                selectedFPS = recorder.frameRate
                selectedFragmentSeconds = recorder.movieFragmentIntervalSeconds
                shareStorageWithController = recorder.shareStorageWithController
                localMetadataConsent = recorder.localMetadataConsent
            }
            .confirmationDialog(
                "Delete recorded clip?",
                isPresented: Binding(
                    get: { clipPendingDelete != nil },
                    set: { if !$0 { clipPendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Clip", role: .destructive) {
                    if let target = clipPendingDelete, !recorder.isRecordingOrTransitioning {
                        recorder.deleteClip(target)
                    }
                    clipPendingDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    clipPendingDelete = nil
                }
            } message: {
                Text("Permanently deletes \(clipPendingDelete?.lastPathComponent ?? "this clip") from this device.")
            }
            .confirmationDialog(
                "Erase local Camera Node credentials and settings?",
                isPresented: $confirmEraseNodeData,
                titleVisibility: .visible
            ) {
                Button("Erase Local Data", role: .destructive) {
                    do {
                        try recorder.eraseLocalNodeData()
                        originalPasscode = ""
                        passcode = ""
                        passcodeLoadError = nil
                        passcodeSaveError = nil
                        displayName = recorder.nodeDisplayName
                        selectedResolution = recorder.resolution
                        selectedFPS = recorder.frameRate
                        selectedFragmentSeconds = recorder.movieFragmentIntervalSeconds
                        shareStorageWithController = false
                        localMetadataConsent = recorder.localMetadataConsent
                        server.revokeAuthenticatedClients(reason: "Local Camera Node credentials were erased.")
                        _ = server.start(
                            preferredPort: PhoneCameraProtocol.defaultPort,
                            serviceName: recorder.nodeDisplayName
                        )
                        eraseFeedbackMessage = "Keychain passcode and Camera Node settings erased."
                    } catch {
                        eraseFeedbackMessage = "Could not erase Keychain passcode: \(error.localizedDescription)"
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the Camera Node Keychain passcode and preferences. Recorded .mov clips remain untouched.")
            }
        }
        .preferredColorScheme(.dark)
    }

    @discardableResult
    private func saveChanges() -> Bool {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = !trimmedName.isEmpty && trimmedName != recorder.nodeDisplayName
        if nameChanged {
            recorder.nodeDisplayName = trimmedName
        }

        // Only write passcode when initial Keychain load succeeded and the value actually changed,
        // so a Keychain read failure can never overwrite an existing stored credential with empty text.
        if passcodeLoadError == nil {
            let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedPasscode != (originalPasscode ?? "") {
                do {
                    try recorder.savePasscode(trimmedPasscode)
                    originalPasscode = trimmedPasscode
                    passcodeSaveError = nil
                    server.revokeAuthenticatedClients(reason: "Passcode changed on Camera Node.")
                } catch {
                    passcodeSaveError = "Could not save passcode to Keychain: \(error.localizedDescription)"
                    return false
                }
            }
        }

        recorder.shareStorageWithController = shareStorageWithController
        recorder.localMetadataConsent = localMetadataConsent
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
        return true
    }
}
