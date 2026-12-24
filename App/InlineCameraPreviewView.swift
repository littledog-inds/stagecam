import AVFoundation
import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Identifiable target for presenting the single-camera full-screen expanded preview cover.
struct ExpandedCameraPreviewTarget: Identifiable, Equatable {
    let id: UUID
}

/// Zero-copy `UIViewRepresentable` hosting a session's retained `AVSampleBufferDisplayLayer`.
/// Safely re-attaches when a layer moves between inline Controls cards, expanded single-camera
/// preview, and Woodstock mosaic without ever detaching a layer already adopted by another view.
struct LiveSampleBufferVideoView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill

    func makeUIView(context: Context) -> DisplayLayerContainerView {
        let view = DisplayLayerContainerView()
        view.attach(displayLayer, videoGravity: videoGravity)
        return view
    }

    func updateUIView(_ uiView: DisplayLayerContainerView, context: Context) {
        uiView.attach(displayLayer, videoGravity: videoGravity)
    }

    static func dismantleUIView(_ uiView: DisplayLayerContainerView, coordinator: ()) {
        uiView.detachIfOwned()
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

        func attach(_ layer: AVSampleBufferDisplayLayer, videoGravity: AVLayerVideoGravity) {
            if hostedLayer !== layer || layer.superlayer !== self.layer {
                if let existing = hostedLayer, existing !== layer, existing.superlayer === self.layer {
                    existing.removeFromSuperlayer()
                }
                layer.removeFromSuperlayer()
                layer.videoGravity = videoGravity
                self.layer.addSublayer(layer)
                hostedLayer = layer
            } else if layer.videoGravity != videoGravity {
                layer.videoGravity = videoGravity
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            CATransaction.commit()
        }

        func detachIfOwned() {
            if let hostedLayer, hostedLayer.superlayer === self.layer {
                hostedLayer.removeFromSuperlayer()
            }
            hostedLayer = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let hostedLayer, hostedLayer.superlayer === self.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Shared compact thermal-throttle / pause badge overlaid on inline viewports when the top
/// preview toggle bar is hidden.
private struct InlineViewportThermalBadge: View {
    let label: String
    let badge: InlinePreviewThermalBadge

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let tint: Color = badge == .pausedForThermal ? .red : .orange
        HStack(spacing: 4) {
            Image(systemName: "thermometer.high")
                .font(.caption2.weight(.bold))
            Text(label)
                .font(.caption2.weight(.bold))
                .consoleSingleLinePill()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.72),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    tint.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast, defaultWidth: 0.75)
                )
        )
        .padding(6)
        .allowsHitTesting(false)
    }
}

/// Shared >= 44 pt on-screen Preview toggle bar for connected preview-capable camera cards.
struct InlinePreviewToggleBar: View {
    let cameraNickname: String
    let isEnabled: Bool
    let accentColor: Color
    let thermalBadge: InlinePreviewThermalBadge
    let isDimmed: Bool
    let onToggle: () -> Void
    let onExpand: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: isEnabled ? "eye.slash.fill" : "video.fill")
                        .font(.caption.weight(.semibold))
                    Text(isEnabled ? "Hide Preview" : "Preview")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                }
                .foregroundStyle(isEnabled ? accentColor : Color(white: isDimmed ? 0.68 : 0.90))
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 34)
                .background(
                    isEnabled ? accentColor.opacity(isDimmed ? 0.14 : 0.20) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            isEnabled ? accentColor.opacity(0.45) : Color.white.opacity(0.14),
                            lineWidth: 0.75
                        )
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isEnabled
                    ? "Hide live preview for \(cameraNickname)"
                    : "Show live preview for \(cameraNickname)"
            )

            if isEnabled, let label = thermalBadge.shortLabel {
                inlineThermalPill(label: label, badge: thermalBadge)
            }

            Spacer(minLength: 4)

            if isEnabled {
                Button(action: onExpand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(white: isDimmed ? 0.65 : 0.88))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand live preview for \(cameraNickname)")
            }
        }
    }

    private func inlineThermalPill(label: String, badge: InlinePreviewThermalBadge) -> some View {
        let tint: Color = badge == .pausedForThermal ? .red : .orange
        return HStack(spacing: 4) {
            Image(systemName: "thermometer.high")
                .font(.caption2.weight(.bold))
            Text(label)
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.16), in: Capsule())
    }
}

/// Compact 16:9 inline live preview section embedded inside a connected DJI station camera card.
struct InlineDJICameraPreviewSection: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let isDimmed: Bool
    let isCoveredByModal: Bool
    var showToggleBar: Bool = true
    var showCodecBadge: Bool = true
    let onExpand: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapToAimArmed = false
    @State private var lastTapReticle: CGPoint?
    @State private var aimStatusNote: String?

    private var isGimbalAimEligible: Bool {
        session.featureProfile.supportsMotorizedGimbalAim
    }

    private var hasUndoAim: Bool {
        store.gimbalAutoAim.hasUndoSnapshot(for: session.cameraID)
    }

    private var isEnabled: Bool {
        store.isInlinePreviewEnabled(for: session.cameraID)
    }

    private var decision: InlinePreviewDecision {
        store.inlinePreviewDecision(for: session.cameraID)
    }

    private var isRecording: Bool {
        session.presentation.rosterStatus.recordingPhase.isConfirmedRecording
    }

    var body: some View {
        VStack(spacing: 6) {
            if showToggleBar {
                InlinePreviewToggleBar(
                    cameraNickname: session.camera.nickname,
                    isEnabled: isEnabled,
                    accentColor: .cyan,
                    thermalBadge: decision.thermalBadge,
                    isDimmed: isDimmed,
                    onToggle: {
                        _ = store.toggleInlinePreview(for: session.cameraID)
                    },
                    onExpand: onExpand
                )
            }

            if isEnabled {
                djiViewport
                if isGimbalAimEligible && session.linkStatus.isConnected {
                    inlineGimbalAutoAimBar
                }
            }
        }
    }

    private var djiViewport: some View {
        ZStack {
            Color.black

            if isCoveredByModal {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Expanded preview active")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                LiveSampleBufferVideoView(
                    displayLayer: session.liveVideo.displayLayer,
                    videoGravity: .resizeAspectFill
                )

                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            if tapToAimArmed && isGimbalAimEligible {
                                guard session.liveVideo.state == .streaming else {
                                    aimStatusNote = "Preview is not streaming; wait for live video before Tap-to-Aim."
                                    return
                                }
                                guard geo.size.width > 1 && geo.size.height > 1 else { return }
                                let u = min(max(location.x / geo.size.width, 0.0), 1.0)
                                let v = min(max(location.y / geo.size.height, 0.0), 1.0)
                                lastTapReticle = CGPoint(x: u, y: v)
                                Task {
                                    let res = await store.gimbalAutoAim.tapToAim(
                                        cameraID: session.cameraID,
                                        normalizedX: u,
                                        normalizedY: v
                                    )
                                    aimStatusNote = res.outcome.message
                                }
                            } else {
                                onExpand()
                            }
                        }
                        .overlay {
                            if tapToAimArmed, session.liveVideo.state == .streaming, let reticle = lastTapReticle {
                                Circle()
                                    .strokeBorder(ConsolePalette.steelHighlight, lineWidth: 1.5)
                                    .frame(width: 26, height: 26)
                                    .position(x: reticle.x * geo.size.width, y: reticle.y * geo.size.height)
                                    .allowsHitTesting(false)
                                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: reticle)
                            }
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(
                            tapToAimArmed
                                ? "Tap preview to aim \(session.camera.nickname) gimbal"
                                : "Expand live preview for \(session.camera.nickname)"
                        )
                }

                if session.liveVideo.state != .streaming {
                    djiPlaceholderOverlay
                        .allowsHitTesting(session.liveVideo.state == .stalled && session.canRefreshLivePreview)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.14),
                    lineWidth: isRecording ? 1.25 : 0.75
                )
        )
        .overlay(alignment: .topLeading) {
            liveStatusBadge
        }
        .overlay(alignment: .topTrailing) {
            if !showToggleBar, let thermalLabel = decision.thermalBadge.shortLabel {
                InlineViewportThermalBadge(label: thermalLabel, badge: decision.thermalBadge)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(5)
                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var inlineGimbalAutoAimBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    tapToAimArmed.toggle()
                    if !tapToAimArmed { lastTapReticle = nil }
                } label: {
                    Label(tapToAimArmed ? "Tap Video to Aim" : "Tap-to-Aim", systemImage: "scope")
                        .font(.caption2.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(tapToAimArmed ? .white : ConsolePalette.steelHighlight)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 32)
                        .background(
                            tapToAimArmed ? ConsolePalette.steelInteractive : ConsolePalette.steelInteractive.opacity(0.18),
                            in: Capsule()
                        )
                        .consoleAccessibleHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    tapToAimArmed
                        ? "Disable Tap-to-Aim on \(session.camera.nickname)"
                        : "Enable Tap-to-Aim on \(session.camera.nickname)"
                )

                if hasUndoAim {
                    Button {
                        Task {
                            let res = await store.gimbalAutoAim.undoLastAim(for: session.cameraID)
                            aimStatusNote = res.summary
                        }
                    } label: {
                        Label("Undo Aim", systemImage: "arrow.uturn.backward")
                            .font(.caption2.weight(.semibold))
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .frame(minHeight: 32)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .consoleAccessibleHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Undo last gimbal aim on \(session.camera.nickname)")
                }

                Spacer(minLength: 4)
            }
            if let note = aimStatusNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var liveStatusBadge: some View {
        let isStreaming = session.liveVideo.state == .streaming
        if isRecording || isStreaming || session.liveVideo.state == .pausedForThermal || session.liveVideo.state == .stalled {
            HStack(spacing: 4) {
                if isRecording {
                    if differentiateWithoutColor {
                        Image(systemName: "record.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                    }
                    Text("REC")
                        .font(.caption2.weight(.bold))
                }
                if isStreaming {
                    if !isRecording {
                        Circle()
                            .fill(Color.cyan)
                            .frame(width: 6, height: 6)
                    }
                    Text(isRecording ? "· LIVE" : "LIVE")
                        .font(.caption2.weight(.bold))
                    if showCodecBadge, let codec = session.liveVideo.codecLabel, !isDimmed {
                        Text("· \(codec)")
                            .font(.caption2.weight(.semibold).monospaced())
                            .foregroundStyle(.white.opacity(0.78))
                    }
                } else if session.liveVideo.state == .pausedForThermal {
                    Text(isRecording ? "· PAUSED" : "PAUSED")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                } else if session.liveVideo.state == .stalled {
                    Text(isRecording ? "· PREVIEW STALLED" : "PREVIEW STALLED")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                }
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.65), in: Capsule())
            .padding(6)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var djiPlaceholderOverlay: some View {
        VStack(spacing: 4) {
            switch session.liveVideo.state {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text(decision.statusReason ?? "Preview paused (thermal)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            case .stalled:
                Image(systemName: "video.slash")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text(session.linkStatus.isConnected ? "Preview stalled (camera still connected)" : "Camera offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                if session.canRefreshLivePreview {
                    Button {
                        _ = session.refreshLivePreviewIfSafe()
                    } label: {
                        Label("Refresh Preview", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .padding(.top, 2)
                    .accessibilityLabel("Refresh live preview for \(session.camera.nickname)")
                }
            case .waitingForKeyframe:
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
                    .accessibilityHidden(true)
                Text("Waiting for video frame…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .idle:
                Image(systemName: session.linkStatus.isConnected ? "video" : "wifi.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(session.linkStatus.isConnected ? "Starting preview…" : "Camera offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .streaming:
                EmptyView()
            }
        }
    }
}

/// Compact 16:9 inline live preview section embedded inside a connected iPhone/Android Camera Node card.
struct InlinePhoneCameraPreviewSection: View {
    let store: StageControllerStore
    let session: PhoneCameraSession
    let isDimmed: Bool
    var showToggleBar: Bool = true
    let onExpand: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapToAimArmed = false
    @State private var lastTapReticle: CGPoint?
    @State private var aimStatusNote: String?

    private var isGimbalAimEligible: Bool {
        session.featureProfile.supportsMotorizedGimbalAim
    }

    private var hasUndoAim: Bool {
        store.gimbalAutoAim.hasUndoSnapshot(for: session.cameraID)
    }

    private var isEnabled: Bool {
        store.isInlinePreviewEnabled(for: session.cameraID)
    }

    private var decision: InlinePreviewDecision {
        store.inlinePreviewDecision(for: session.cameraID)
    }

    private var isRecording: Bool {
        session.presentation.rosterStatus.recordingPhase.isConfirmedRecording
    }

    var body: some View {
        VStack(spacing: 6) {
            if showToggleBar {
                InlinePreviewToggleBar(
                    cameraNickname: session.camera.nickname,
                    isEnabled: isEnabled,
                    accentColor: .mint,
                    thermalBadge: decision.thermalBadge,
                    isDimmed: isDimmed,
                    onToggle: {
                        _ = store.toggleInlinePreview(for: session.cameraID)
                    },
                    onExpand: onExpand
                )
            }

            if isEnabled {
                phoneViewport
            }
        }
    }

    private var phoneViewport: some View {
        ZStack {
            Color.black
            if session.previewState == .pausedForThermal {
                VStack(spacing: 4) {
                    Image(systemName: "thermometer.high")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    Text(decision.statusReason ?? "Preview paused (thermal)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
            } else if session.previewState == .streaming {
                PhonePreviewSurface(
                    previewPicture: session.previewPicture,
                    contentMode: .fill,
                    waitingMessage: session.linkStatus.isConnected ? "Waiting for preview frames…" : "Camera offline"
                )
            } else {
                VStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.secondary)
                    Text(session.linkStatus.isConnected ? "Waiting for preview frames…" : "Camera offline")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isRecording ? Color.red.opacity(0.65) : Color.white.opacity(0.14),
                    lineWidth: isRecording ? 1.25 : 0.75
                )
        )
        .overlay(alignment: .topLeading) {
            phoneLiveBadge
        }
        .overlay(alignment: .topTrailing) {
            if !showToggleBar, let thermalLabel = decision.thermalBadge.shortLabel {
                InlineViewportThermalBadge(label: thermalLabel, badge: decision.thermalBadge)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(5)
                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onExpand)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Expand live preview for \(session.camera.nickname)")
    }

    @ViewBuilder
    private var phoneLiveBadge: some View {
        let isStreaming = session.previewState == .streaming
        if isRecording || isStreaming || session.previewState == .pausedForThermal {
            HStack(spacing: 4) {
                if isRecording {
                    if differentiateWithoutColor {
                        Image(systemName: "record.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                    }
                    Text("REC")
                        .font(.caption2.weight(.bold))
                }
                if isStreaming {
                    if !isRecording {
                        Circle()
                            .fill(Color.mint)
                            .frame(width: 6, height: 6)
                    }
                    Text(isRecording ? "· LIVE" : "LIVE")
                        .font(.caption2.weight(.bold))
                } else if session.previewState == .pausedForThermal {
                    Text(isRecording ? "· PAUSED" : "PAUSED")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                }
                if let lens = session.activeLens {
                    Text("· \(lens.shortLabel)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.65), in: Capsule())
            .padding(6)
            .allowsHitTesting(false)
        }
    }
}

/// Full-screen single-camera preview modal launched by tapping an inline preview or selecting
/// "Open Large Preview". Closing never stops or interrupts an active recording.
struct ExpandedCameraPreviewView: View {
    let store: StageControllerStore
    let cameraID: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var didActivateExpandedPreview = false
    @State private var tapToAimEnabled = false
    @State private var lastTapReticle: CGPoint?
    @State private var aimFeedbackMessage: String?

    private var managedSession: ManagedCameraSession? {
        store.previewSession(for: cameraID)
    }

    private var decision: InlinePreviewDecision {
        store.inlinePreviewDecision(for: cameraID)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let managed = managedSession {
                VStack(spacing: 12) {
                    topBar(for: managed)
                    videoStage(for: managed)
                    bottomControls(for: managed)
                }
                .padding(14)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Camera unavailable")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("Close") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            store.setExpandedInlinePreviewCamera(cameraID)
            didActivateExpandedPreview = true
        }
        .onChange(of: store.expandedInlinePreviewCameraID) { _, activeID in
            if didActivateExpandedPreview && activeID != cameraID {
                dismiss()
            }
        }
        .onDisappear {
            didActivateExpandedPreview = false
            if store.expandedInlinePreviewCameraID == cameraID {
                store.setExpandedInlinePreviewCamera(nil)
            }
        }
    }

    private func topBar(for managed: ManagedCameraSession) -> some View {
        let trimmedRole = managed.camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(managed.camera.nickname)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .consoleTailTruncatingLabel()
                if !trimmedRole.isEmpty {
                    Text("\(trimmedRole) · \(managed.camera.modelName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .consoleTailTruncatingLabel()
                } else {
                    Text(managed.camera.modelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .consoleTailTruncatingLabel()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            recordingTallyBadge(for: managed)

            if case .dji(let session) = managed, session.canRefreshLivePreview {
                Button {
                    _ = session.refreshLivePreviewIfSafe()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Color.white.opacity(0.14), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Refresh live preview for \(session.camera.nickname)")
            }

            Button {
                dismiss()
            } label: {
                Label("Close", systemImage: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .consoleSingleLinePill()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.white.opacity(0.14), in: Capsule())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .accessibilityLabel("Close expanded preview")
        }
    }

    private func recordingTallyBadge(for managed: ManagedCameraSession) -> some View {
        RecordingDurationLabel(
            presentation: managed.presentation,
            style: .expandedBadge
        )
    }

    @ViewBuilder
    private func videoStage(for managed: ManagedCameraSession) -> some View {
        let isRecording = managed.presentation.rosterStatus.recordingPhase.isConfirmedRecording
        ZStack {
            Color(white: 0.05)

            switch managed {
            case .dji(let session):
                LiveSampleBufferVideoView(
                    displayLayer: session.liveVideo.displayLayer,
                    videoGravity: .resizeAspect
                )
                if session.featureProfile.supportsMotorizedGimbalAim && tapToAimEnabled {
                    GeometryReader { geo in
                        let videoRect = Self.aspectFitRect(
                            aspectRatio: 16.0 / 9.0,
                            inside: geo.size
                        )
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                guard session.liveVideo.state == .streaming else {
                                    aimFeedbackMessage = "Preview is not streaming; wait for live video before Tap-to-Aim."
                                    return
                                }
                                guard videoRect.width > 1, videoRect.height > 1, videoRect.contains(location) else {
                                    return
                                }
                                let u = min(max((location.x - videoRect.minX) / videoRect.width, 0.0), 1.0)
                                let v = min(max((location.y - videoRect.minY) / videoRect.height, 0.0), 1.0)
                                lastTapReticle = CGPoint(x: u, y: v)
                                Task {
                                    let res = await store.gimbalAutoAim.tapToAim(
                                        cameraID: session.cameraID,
                                        normalizedX: u,
                                        normalizedY: v
                                    )
                                    aimFeedbackMessage = res.outcome.message
                                }
                            }
                            .overlay {
                                if session.liveVideo.state == .streaming, let reticle = lastTapReticle {
                                    Circle()
                                        .strokeBorder(ConsolePalette.steelHighlight, lineWidth: 2)
                                        .frame(width: 36, height: 36)
                                        .position(
                                            x: videoRect.minX + reticle.x * videoRect.width,
                                            y: videoRect.minY + reticle.y * videoRect.height
                                        )
                                        .allowsHitTesting(false)
                                        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: reticle)
                                }
                            }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel("Tap video to aim \(session.camera.nickname) gimbal")
                    }
                }
                if session.liveVideo.state != .streaming {
                    expandedDJIPlaceholder(for: session)
                }
            case .phone(let session):
                expandedPhoneVideo(for: session)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    isRecording ? Color.red : Color.white.opacity(0.15),
                    lineWidth: isRecording ? 2.5 : 1
                )
        )
        .overlay(alignment: .topTrailing) {
            if let badgeText = decision.thermalBadge.shortLabel {
                HStack(spacing: 5) {
                    Image(systemName: "thermometer.high")
                    Text(badgeText)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(decision.thermalBadge == .pausedForThermal ? .red : .orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.78), in: Capsule())
                .padding(10)
            }
        }
    }

    @ViewBuilder
    private func expandedDJIPlaceholder(for session: DJIStationSession) -> some View {
        VStack(spacing: 8) {
            switch session.liveVideo.state {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(decision.statusReason ?? "Preview paused due to thermal state")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            case .stalled:
                Image(systemName: "video.slash")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(session.linkStatus.isConnected ? "Preview stalled (camera still connected)" : "Camera offline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if session.canRefreshLivePreview {
                    Button {
                        _ = session.refreshLivePreviewIfSafe()
                    } label: {
                        Label("Refresh Preview", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .padding(.top, 4)
                    .accessibilityLabel("Refresh live preview for \(session.camera.nickname)")
                }
            case .waitingForKeyframe:
                ProgressView().tint(.secondary)
                Text("Waiting for live video keyframe…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .idle:
                Image(systemName: session.linkStatus.isConnected ? "video" : "wifi.slash")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(session.linkStatus.isConnected ? "Starting preview…" : "Camera offline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .streaming:
                EmptyView()
            }
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func expandedPhoneVideo(for session: PhoneCameraSession) -> some View {
        if session.previewState == .pausedForThermal {
            VStack(spacing: 8) {
                Image(systemName: "thermometer.high")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(decision.statusReason ?? "Preview paused due to thermal state")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 16)
        } else if session.previewState == .streaming {
            PhonePreviewSurface(
                previewPicture: session.previewPicture,
                contentMode: .fit,
                waitingMessage: session.linkStatus.isConnected ? "Waiting for camera preview…" : "Camera offline"
            )
        } else {
            VStack(spacing: 8) {
                ProgressView().tint(.secondary)
                Text(session.linkStatus.isConnected ? "Waiting for camera preview…" : "Camera offline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func bottomControls(for managed: ManagedCameraSession) -> some View {
        VStack(spacing: 8) {
            switch managed {
            case .dji(let session):
                if session.featureProfile.supportsMotorizedGimbalAim && session.linkStatus.isConnected {
                    expandedGimbalAutoAimStrip(for: session)
                }
                let lensAndZoom = session.featureProfile.lensAndZoom
                if lensAndZoom.hasSelectableStops {
                    OpticalLensPillBar(
                        cameraName: session.camera.nickname,
                        lensAndZoom: lensAndZoom,
                        currentZoomFactor: session.currentZoomFactor,
                        hasReportedZoomFactor: session.hasReportedZoomFactor,
                        pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                        isZoomBusy: session.isZoomCommandInFlight,
                        isInteractive: session.linkStatus.isConnected
                            && !session.isInPlaybackMode
                            && !session.isPlaybackExitUncertain,
                        showCameraLabel: false,
                        showRestrictionCaption: true,
                        onSelect: { stop in
                            Task { _ = await session.selectZoomStop(stop) }
                        }
                    )
                }
            case .phone(let session):
                let lensAndZoom = session.featureProfile.lensAndZoom
                if lensAndZoom.hasSelectableStops {
                    OpticalLensPillBar(
                        cameraName: session.camera.nickname,
                        lensAndZoom: lensAndZoom,
                        currentZoomFactor: session.currentZoomFactor,
                        hasReportedZoomFactor: session.hasReportedZoomFactor,
                        pendingStopID: session.pendingZoomStopID,
                        isZoomBusy: session.isCommandInFlight || session.isTestingCapabilities,
                        isInteractive: session.linkStatus.isConnected,
                        showCameraLabel: false,
                        showRestrictionCaption: true,
                        onSelect: { stop in
                            Task { _ = await session.selectZoomStop(stop) }
                        }
                    )
                }
            }

            HStack(spacing: 12) {
                if let aimFeedbackMessage {
                    Text(aimFeedbackMessage)
                        .font(.caption2)
                        .foregroundStyle(ConsolePalette.steelHighlight)
                        .lineLimit(2)
                } else if let reason = decision.statusReason {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else {
                    Text("Closing preview never interrupts active recording.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                ExpandedPreviewTimecodeLabel(managed: managed)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func expandedGimbalAutoAimStrip(for session: DJIStationSession) -> some View {
        let hasUndo = store.gimbalAutoAim.hasUndoSnapshot(for: session.cameraID)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    tapToAimEnabled.toggle()
                    if !tapToAimEnabled { lastTapReticle = nil }
                } label: {
                    Label(tapToAimEnabled ? "Tap-to-Aim Active" : "Tap-to-Aim", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(
                            tapToAimEnabled ? ConsolePalette.steelInteractive : Color.white.opacity(0.12),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tapToAimEnabled ? "Disable Tap-to-Aim" : "Enable Tap-to-Aim")

                Button {
                    Task {
                        let res = await store.gimbalAutoAim.aimCameraWithVision(cameraID: session.cameraID)
                        aimFeedbackMessage = res.outcome.message
                    }
                } label: {
                    Label("Vision Auto-Aim", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(ConsolePalette.steelInteractive.opacity(0.32), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(store.gimbalAutoAim.isAiming)
                .accessibilityLabel("Run Vision Auto-Aim on \(session.camera.nickname)")

                Button {
                    Task {
                        let res = await store.gimbalAutoAim.undoLastAim(for: session.cameraID)
                        aimFeedbackMessage = res.summary
                    }
                } label: {
                    Label("Undo Aim", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(hasUndo ? .white : .secondary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Color.white.opacity(hasUndo ? 0.14 : 0.05), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!hasUndo || store.gimbalAutoAim.isAiming)
                .accessibilityLabel("Undo last gimbal aim on \(session.camera.nickname)")
            }
        }
    }

    /// Computes the displayed `.resizeAspect` video rectangle centered inside `containerSize`
    /// so Tap-to-Aim ignores black letterbox/pillarbox bars and maps taps strictly to active video.
    private static func aspectFitRect(aspectRatio: CGFloat, inside containerSize: CGSize) -> CGRect {
        guard containerSize.width > 0, containerSize.height > 0, aspectRatio > 0 else {
            return .zero
        }
        let containerAspect = containerSize.width / containerSize.height
        if containerAspect > aspectRatio {
            let width = containerSize.height * aspectRatio
            let originX = (containerSize.width - width) * 0.5
            return CGRect(x: originX, y: 0, width: width, height: containerSize.height)
        } else {
            let height = containerSize.width / aspectRatio
            let originY = (containerSize.height - height) * 0.5
            return CGRect(x: 0, y: originY, width: containerSize.width, height: height)
        }
    }
}

/// Isolates 30 fps timecode observation so `ExpandedCameraPreviewView` chrome and lens controls
/// never re-evaluate on every frame.
private struct ExpandedPreviewTimecodeLabel: View {
    let managed: ManagedCameraSession

    var body: some View {
        if let tc = managed.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}
