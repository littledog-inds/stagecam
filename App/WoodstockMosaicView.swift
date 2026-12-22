import AVFoundation
import StageCamKit
import SwiftUI
import UIKit

/// Pure full-screen Woodstock cinema split-screen mosaic.
/// Shows all live camera video feeds edge-to-edge in asymmetric boxes separated only by thin
/// black gutters, with zero permanent control chrome. Tap anywhere to toggle a temporary HUD.
struct WoodstockMosaicView: View {
    let store: StageControllerStore
    var demoMode: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var hudVisible = false
    @State private var showSubtleLabels = false
    @State private var hudAutoHideTask: Task<Void, Never>?
    @State private var showingZoomSheet = false

    private var recordingCount: Int {
        store.orderedSessions.filter { $0.telemetry.recording.isConfirmedRecording }.count
    }

    private var streamingCount: Int {
        store.orderedSessions.filter {
            $0.liveVideo.state == .streaming || (demoMode && $0.linkStatus.isConnected)
        }.count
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
        ZStack {
            Color.black.ignoresSafeArea()

            if store.orderedSessions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("No Cameras Configured")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("Back to Controls") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                WoodstockCinemaLayout(gutter: 2) {
                    ForEach(Array(store.orderedSessions.enumerated()), id: \.element.cameraID) { index, session in
                        WoodstockVideoPane(
                            session: session,
                            paneIndex: index,
                            showLabel: showSubtleLabels,
                            demoMode: demoMode
                        )
                    }
                }
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleHUD()
                }
            }

            if demoMode {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text("DEMO · AI-GENERATED STILLS")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.62), in: Capsule())
                            .padding(10)
                    }
                }
                .allowsHitTesting(false)
            }

            if hudVisible {
                floatingHUD
                    .transition(.opacity)
            } else if let alertBanner = persistentWarningBanner {
                // Always surface partial Start/Stop All or preset failures even while HUD is hidden.
                VStack {
                    alertBanner
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    Spacer()
                }
            }
        }
        .statusBarHidden(!hudVisible)
        .persistentSystemOverlays(hudVisible ? .automatic : .hidden)
        .onAppear {
            if !demoMode {
                store.setWoodstockPreviewActive(true)
            }
        }
        .onDisappear {
            hudAutoHideTask?.cancel()
            hudAutoHideTask = nil
            if !demoMode {
                store.setWoodstockPreviewActive(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            store.applyThermalLevel(.current)
        }
        .sheet(isPresented: $showingZoomSheet, onDismiss: { scheduleHUDAutoHide() }) {
            WoodstockQuickZoomSheet(store: store)
                .presentationDetents([.medium])
        }
        .confirmationDialog(
            "Stop \(store.pendingStopAllPlan?.targetCameraIDs.count ?? 0) Recording Camera\(store.pendingStopAllPlan?.targetCameraIDs.count == 1 ? "" : "s")?",
            isPresented: isStopAllDialogPresented,
            titleVisibility: .visible
        ) {
            Button("Stop \(store.pendingStopAllPlan?.targetCameraIDs.count ?? 0) Cameras", role: .destructive) {
                let approvedPlan = store.pendingStopAllPlan
                Task { await store.confirmStopAll(approvedPlan) }
                scheduleHUDAutoHide()
            }
            Button("Keep Recording", role: .cancel) {
                store.cancelStopAll()
                scheduleHUDAutoHide()
            }
        } message: {
            Text(stopDialogMessage)
        }
    }

    private var stopDialogMessage: String {
        guard let plan = store.pendingStopAllPlan else { return "" }
        let names = plan.targetNames.joined(separator: ", ")
        return "Stops recording on: \(names)."
    }

    private var persistentWarningBanner: AnyView? {
        if let alertSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            return AnyView(
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(alertSummary)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        if let firstExclusion = store.lastGroupExclusions.first {
                            Text("\(firstExclusion.nickname): \(firstExclusion.reason)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    Spacer()
                    Button("Controls") { dismiss() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(.orange)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.orange.opacity(0.75), lineWidth: 1)
                )
            )
        }
        if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
            return AnyView(
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(presetSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        store.dismissPresetSummary()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .accessibilityLabel("Dismiss preset warning")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.orange.opacity(0.75), lineWidth: 1)
                )
            )
        }
        return nil
    }

    private var floatingHUD: some View {
        VStack {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Label("Controls", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.white)

                Spacer()

                HStack(spacing: 10) {
                    Text("\(streamingCount)/\(store.orderedSessions.count) live")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                    if recordingCount > 0 {
                        HStack(spacing: 4) {
                            Circle().fill(.red).frame(width: 7, height: 7)
                            Text("\(recordingCount) REC")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.red)
                        }
                    }
                    if store.thermalLevel >= .serious {
                        Label(
                            store.thermalLevel == .critical ? "Thermal pause" : "Thermal throttle",
                            systemImage: "thermometer.high"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                    }
                }

                Spacer()

                Button {
                    showSubtleLabels.toggle()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: showSubtleLabels ? "tag.fill" : "tag")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .tint(showSubtleLabels ? .blue : .white)
                .accessibilityLabel(showSubtleLabels ? "Hide camera labels" : "Show camera labels")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
            .padding(.horizontal, 16)
            .padding(.top, 12)

            if let presetSummary = store.lastPresetSummary {
                HStack(spacing: 8) {
                    Image(systemName: store.lastPresetOutcomeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(store.lastPresetOutcomeSucceeded ? .green : .orange)
                    Text(presetSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        store.dismissPresetSummary()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.75))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
            }

            if let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID) {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(subnetWarning)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
                )
                .padding(.horizontal, 16)
            }

            let fpsAudit = store.frameRateAudit
            if fpsAudit.isWarning {
                let tint: Color = .orange
                let suggestedFPS = fpsAudit.suggestedAlignmentFPS ?? .fps30
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("FPS mismatch")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                        Text(fpsAudit.breakdownSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("Align \(suggestedFPS.label)") {
                        Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
                        scheduleHUDAutoHide()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tint.opacity(0.85))
                    .controlSize(.mini)
                    .disabled(store.isGroupCommandInFlight)

                    Button("Override") {
                        _ = store.setGlobalMixedFrameRateOverride(true)
                        scheduleHUDAutoHide()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(tint.opacity(0.55), lineWidth: 1)
                )
                .padding(.horizontal, 16)
            } else if fpsAudit.isOverrideActive {
                HStack(spacing: 6) {
                    Image(systemName: "film.stack")
                        .foregroundStyle(.white.opacity(0.7))
                    Text("Mixed FPS (Override)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.72), in: Capsule())
            }

            Spacer()

            let multiLensSessions = store.orderedSessions.filter { $0.availableOpticalLenses.count > 1 }
            if !multiLensSessions.isEmpty {
                VStack(spacing: 6) {
                    if let failedSession = multiLensSessions.first(where: { $0.lastError != nil }),
                       let error = failedSession.lastError
                    {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.84), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
                        )
                        .padding(.horizontal, 16)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(multiLensSessions, id: \.cameraID) { session in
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
                                    showCameraLabel: true,
                                    onSelect: { lens in
                                        Task { _ = await session.selectOpticalLens(lens) }
                                        scheduleHUDAutoHide()
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }

            let eligibility = store.groupEligibility
            HStack(spacing: 10) {
                if store.disconnectedCount > 0 || store.isConnectingAll {
                    Button {
                        Task { await store.connectAllOffline() }
                        scheduleHUDAutoHide()
                    } label: {
                        Label(
                            store.isConnectingAll ? "Connecting…" : "Connect All (\(store.disconnectedCount))",
                            systemImage: "bolt.horizontal.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(store.isConnectingAll || store.commissioningStatus != nil)
                }

                Button {
                    Task { await store.startAllEligible() }
                    scheduleHUDAutoHide()
                } label: {
                    Label("Start All (\(eligibility.startCount))", systemImage: "record.circle.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(eligibility.startCount == 0 || store.isGroupCommandInFlight)

                Button {
                    hudAutoHideTask?.cancel()
                    store.prepareStopAll()
                } label: {
                    Label("Stop All (\(eligibility.stopCount))", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(eligibility.stopCount == 0 || store.isGroupCommandInFlight)

                if recordingCount > 0 || store.activeTake != nil {
                    Button {
                        _ = store.addCueMarker()
                        scheduleHUDAutoHide()
                    } label: {
                        let count = store.activeTake?.markers.count ?? 0
                        Label(count > 0 ? "Mark (\(count))" : "Mark", systemImage: "bookmark.fill")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .buttonStyle(.bordered)
                    .tint(.blue)
                    .accessibilityLabel("Drop live cue marker")
                }

                Menu {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            Task { _ = await store.applyPresetToAllIdle(preset) }
                            scheduleHUDAutoHide()
                        } label: {
                            Text("\(preset.name) (\(preset.summary))")
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(store.isGroupCommandInFlight)

                if store.orderedSessions.contains(where: { !$0.supportedZoomStops.isEmpty }) {
                    Button {
                        hudAutoHideTask?.cancel()
                        showingZoomSheet = true
                    } label: {
                        Label("Zoom", systemImage: "plus.magnifyingglass")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private func toggleHUD() {
        withAnimation(.easeInOut(duration: 0.2)) {
            hudVisible.toggle()
        }
        if hudVisible {
            scheduleHUDAutoHide()
        } else {
            hudAutoHideTask?.cancel()
            hudAutoHideTask = nil
        }
    }

    private func scheduleHUDAutoHide() {
        hudAutoHideTask?.cancel()
        hudAutoHideTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            guard store.pendingStopAllPlan == nil, !showingZoomSheet else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) {
                    hudVisible = false
                }
            }
        }
    }
}

/// One pure-video pane in the Woodstock mosaic. No buttons or control chrome — only the live
/// hardware-decoded video layer, a subtle persistent view + camera label, a red tally dot when
/// actively recording, and critical/full storage alerts.
private struct WoodstockVideoPane: View {
    let session: DJIStationSession
    let paneIndex: Int
    let showLabel: Bool
    let demoMode: Bool

    private var trimmedRole: String {
        session.camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack {
            Color(white: 0.05)

            if demoMode {
                DemoStageAnglePreview(
                    paneIndex: paneIndex,
                    cameraName: session.camera.nickname,
                    role: session.camera.role
                )
            } else {
                SampleBufferVideoView(displayLayer: session.liveVideo.displayLayer)

                if session.liveVideo.state != .streaming {
                    placeholderOverlay
                }
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            let isUnknownState = session.linkStatus.isConnected && session.telemetry.recording == .unknown
            HStack(spacing: 5) {
                if session.telemetry.recording.isConfirmedRecording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                } else if isUnknownState {
                    Text("?")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.orange)
                } else if !session.linkStatus.isConnected {
                    Circle()
                        .fill(Color.secondary.opacity(0.65))
                        .frame(width: 6, height: 6)
                }
                if !trimmedRole.isEmpty {
                    Text(trimmedRole)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                    Text(session.camera.nickname)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                } else {
                    Text(session.camera.nickname)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(showLabel || isUnknownState ? 0.72 : 0.52), in: Capsule())
            .padding(8)
        }
        .overlay(alignment: .topTrailing) {
            let storageAlert = session.telemetry.storageAlertLevel
            let shouldShowStorage = session.linkStatus.isConnected
                && (storageAlert >= .critical || (showLabel && session.telemetry.formattedStorageCompact != nil) || storageAlert == .warning)
            if shouldShowStorage, let summary = session.telemetry.formattedStorageCompact {
                let tint: Color = switch storageAlert {
                case .full, .critical: .red
                case .warning: .orange
                case .normal: .white.opacity(0.85)
                }
                HStack(spacing: 4) {
                    Image(systemName: storageAlert == .full ? "internaldrive.fill" : "internaldrive")
                    Text(storageAlert == .full ? "FULL" : summary)
                }
                .font(.caption2.monospacedDigit().weight(storageAlert >= .warning ? .bold : .medium))
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.black.opacity(storageAlert >= .critical ? 0.78 : 0.55), in: Capsule())
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private var placeholderOverlay: some View {
        VStack(spacing: 6) {
            switch session.liveVideo.state {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text("Preview paused (thermal)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .stalled:
                ProgressView()
                    .tint(.secondary)
                Text("Reconnecting video…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .waitingForKeyframe:
                ProgressView()
                    .tint(.secondary)
                Text(session.camera.nickname)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .idle:
                Image(systemName: session.linkStatus.isConnected ? "video" : "wifi.slash")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(session.linkStatus.isConnected ? session.camera.nickname : "\(session.camera.nickname) · Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .streaming:
                EmptyView()
            }
        }
    }
}

/// Subtle, cinema-framed stage-angle artwork used only in `#if DEBUG --screenshot-demo woodstock`
/// on the iPad Simulator where no physical DJI HEVC stream exists. When `scripts/screenshots.sh`
/// stages AI-generated fictional small-club demo stills into `tmp/demo-stills/`, renders those
/// images aspect-filled inside each pane (never bundled in Release builds, never shown on live
/// hardware).
private struct DemoStageAnglePreview: View {
    let paneIndex: Int
    let cameraName: String
    let role: String

    private static let stillNames = [
        "cam1-wide.jpg",
        "cam2-medium.jpg",
        "cam3-stage-right.jpg",
        "cam4-stage-left.jpg",
    ]

    private var palette: [Color] {
        switch paneIndex % 4 {
        case 0: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.05, green: 0.07, blue: 0.12)]
        case 1: [Color(red: 0.24, green: 0.14, blue: 0.10), Color(red: 0.08, green: 0.05, blue: 0.05)]
        case 2: [Color(red: 0.10, green: 0.21, blue: 0.18), Color(red: 0.04, green: 0.08, blue: 0.08)]
        default: [Color(red: 0.20, green: 0.13, blue: 0.24), Color(red: 0.07, green: 0.05, blue: 0.10)]
        }
    }

    private var stagedStillImage: UIImage? {
        #if DEBUG
        let fileName = Self.stillNames[paneIndex % Self.stillNames.count]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-stills", isDirectory: true)
            .appendingPathComponent(fileName)
        return UIImage(contentsOfFile: url.path)
        #else
        return nil
        #endif
    }

    var body: some View {
        if let image = stagedStillImage {
            GeometryReader { geo in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        } else {
            ZStack {
                LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(
                    colors: [Color.white.opacity(0.14), Color.clear],
                    center: paneIndex.isMultiple(of: 2) ? .center : .top,
                    startRadius: 10,
                    endRadius: 260
                )
                VStack(spacing: 4) {
                    Image(systemName: "video.fill")
                        .font(.system(size: 26, weight: .ultraLight))
                        .foregroundStyle(.white.opacity(0.28))
                    Text(role.isEmpty ? cameraName : role)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(cameraName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.30))
                }
            }
        }
    }
}

/// Zero-copy `UIViewRepresentable` hosting a session's retained `AVSampleBufferDisplayLayer`.
private struct SampleBufferVideoView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> DisplayLayerContainerView {
        let view = DisplayLayerContainerView()
        view.attach(displayLayer)
        return view
    }

    func updateUIView(_ uiView: DisplayLayerContainerView, context: Context) {
        uiView.attach(displayLayer)
    }

    final class DisplayLayerContainerView: UIView {
        private weak var hostedLayer: AVSampleBufferDisplayLayer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func attach(_ layer: AVSampleBufferDisplayLayer) {
            if hostedLayer !== layer {
                hostedLayer?.removeFromSuperlayer()
                layer.removeFromSuperlayer()
                layer.videoGravity = .resizeAspectFill
                self.layer.addSublayer(layer)
                hostedLayer = layer
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let hostedLayer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Edge-to-edge asymmetric Woodstock split-screen layout filling 100% of the viewport with zero
/// scrolling:
/// - 1 camera: 100%
/// - 2 cameras: 60% / 40%
/// - 3 cameras: 60% hero + 2 stacked right panes (55% / 45%)
/// - 4 cameras (Woodstock cinema split): Row 1 = 62% / 38%, Row 2 = 38% / 62%
/// - 5+ cameras: alternating 62%/38% and 38%/62% rows filling viewport height evenly.
struct WoodstockCinemaLayout: Layout {
    var gutter: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }

        let w = bounds.width
        let h = bounds.height
        let g = gutter

        func place(_ subview: LayoutSubview, rect: CGRect) {
            let safeW = max(0, rect.width)
            let safeH = max(0, rect.height)
            subview.place(
                at: CGPoint(x: rect.minX, y: rect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: safeW, height: safeH)
            )
        }

        switch count {
        case 1:
            place(subviews[0], rect: bounds)

        case 2:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: h))
            } else {
                let topH = (h - g) * 0.58
                let botH = h - g - topH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: w, height: botH))
            }

        case 3:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                let topRightH = (h - g) * 0.55
                let botRightH = h - g - topRightH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: topRightH))
                place(subviews[2], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY + topRightH + g, width: rightW, height: botRightH))
            } else {
                let topH = (h - g) * 0.54
                let botH = h - g - topH
                let botLeftW = (w - g) * 0.42
                let botRightW = w - g - botLeftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: botLeftW, height: botH))
                place(subviews[2], rect: CGRect(x: bounds.minX + botLeftW + g, y: bounds.minY + topH + g, width: botRightW, height: botH))
            }

        default:
            // 4+ cameras: exact Woodstock alternating 62%/38% and 38%/62% rows filling 100% height.
            let rows = (count + 1) / 2
            let totalGutterH = g * CGFloat(max(0, rows - 1))
            let rowH = (h - totalGutterH) / CGFloat(rows)
            var index = 0
            for row in 0..<rows {
                let y = bounds.minY + CGFloat(row) * (rowH + g)
                let remaining = count - index
                if remaining == 1 {
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: w, height: rowH))
                    index += 1
                } else {
                    let leftRatio: CGFloat = row.isMultiple(of: 2) ? 0.62 : 0.38
                    let leftW = (w - g) * leftRatio
                    let rightW = w - g - leftW
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: leftW, height: rowH))
                    place(subviews[index + 1], rect: CGRect(x: bounds.minX + leftW + g, y: y, width: rightW, height: rowH))
                    index += 2
                }
            }
        }
    }
}

/// Compact live zoom sheet accessible from the Woodstock HUD (safe while recording; shows only
/// cameras whose hardware profile supports remote zoom).
private struct WoodstockQuickZoomSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let zoomSessions = store.orderedSessions.filter { !$0.supportedZoomStops.isEmpty }
                ForEach(zoomSessions, id: \.cameraID) { session in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(session.camera.nickname)
                                .font(.headline)
                            Spacer()
                            Text(String(format: "%.1fx", session.currentZoomFactor))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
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
                        HStack(spacing: 8) {
                            ForEach(session.supportedZoomStops, id: \.self) { stop in
                                Button {
                                    Task { _ = await session.setZoom(factor: stop) }
                                } label: {
                                    Text(stop == floor(stop) ? "\(Int(stop))x" : String(format: "%.1fx", stop))
                                        .font(.subheadline.weight(.semibold).monospacedDigit())
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint(abs(session.currentZoomFactor - stop) < 0.05 ? .blue : .secondary)
                                .disabled(
                                    !session.linkStatus.isConnected
                                        || session.isZoomCommandInFlight
                                        || session.isInPlaybackMode
                                        || session.isPlaybackExitUncertain
                                )
                            }
                        }
                        if let error = session.lastError {
                            Text(error)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Live Zoom")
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
