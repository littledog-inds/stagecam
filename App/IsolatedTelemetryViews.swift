import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pure leaf view observing ONLY `CameraPresentationState.recordingElapsedSeconds` so 1 Hz
/// elapsed-seconds ticks never invalidate parent badges, camera cards, or root views.
struct RecElapsedText: View {
    let presentation: CameraPresentationState
    var prefix: String = ""
    var fallbackWhenNil: String? = nil

    var body: some View {
        if let sec = presentation.recordingElapsedSeconds {
            Text(String(format: "%@%02d:%02d", prefix, sec / 60, sec % 60))
                .contentTransition(.numericText())
                .consoleSingleLinePill()
        } else if let fallbackWhenNil {
            Text(fallbackWhenNil)
                .consoleSingleLinePill()
        }
    }
}

/// Isolated recording status & 1 Hz duration leaf view used across tile headers, recording
/// banners, and expanded previews. Observes `presentation.rosterStatus.recordingPhase` and delegates
/// 1 Hz elapsed seconds strictly to `RecElapsedText`.
struct RecordingDurationLabel: View {
    enum Style {
        /// Compact `● REC 01:23` pill in a camera tile header.
        case compactHeaderPill(badgeColor: Color)
        /// Prominent `REC 01:23` / `STOPPED` / `UNKNOWN` status in a camera card banner.
        case cardBanner(isDimmed: Bool, recBadgeColor: Color, timerColor: Color, unknownColor: Color)
        /// Capsule badge in `ExpandedCameraPreviewView` top bar.
        case expandedBadge
    }

    let presentation: CameraPresentationState
    let style: Style

    var body: some View {
        let phase = presentation.rosterStatus.recordingPhase
        switch style {
        case .compactHeaderPill(let badgeColor):
            if phase.isConfirmedRecording {
                HStack(spacing: 3) {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 6, height: 6)
                    RecElapsedText(
                        presentation: presentation,
                        prefix: "REC ",
                        fallbackWhenNil: "REC"
                    )
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(badgeColor)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

        case .cardBanner(let isDimmed, let recBadgeColor, let timerColor, let unknownColor):
            HStack(spacing: 7) {
                switch phase {
                case .recording:
                    HStack(spacing: 5) {
                        Image(systemName: "record.circle.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(recBadgeColor)
                        Text("REC")
                            .font(.subheadline.weight(.heavy))
                            .tracking(0.6)
                            .foregroundStyle(recBadgeColor)
                            .consoleSingleLinePill()
                    }
                    RecElapsedText(presentation: presentation)
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(timerColor)
                case .stopped:
                    Image(systemName: "stop.circle")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color(white: isDimmed ? 0.50 : 0.72))
                    Text("STOPPED")
                        .font(.headline.weight(.bold))
                        .tracking(0.4)
                        .foregroundStyle(Color(white: isDimmed ? 0.56 : 0.78))
                        .consoleSingleLinePill()
                case .unknown:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(unknownColor)
                    Text("UNKNOWN")
                        .font(.headline.weight(.bold))
                        .tracking(0.4)
                        .foregroundStyle(unknownColor)
                        .consoleSingleLinePill()
                }
            }

        case .expandedBadge:
            switch phase {
            case .recording:
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    RecElapsedText(
                        presentation: presentation,
                        prefix: "REC ",
                        fallbackWhenNil: "REC"
                    )
                    .font(.caption.weight(.heavy).monospacedDigit())
                    .foregroundStyle(.red)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.16), in: Capsule())
            case .stopped:
                Text("STOPPED")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()
                    .layoutPriority(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.08), in: Capsule())
            case .unknown:
                Label("UNKNOWN", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.orange)
                    .consoleSingleLinePill()
                    .layoutPriority(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.16), in: Capsule())
            }
        }
    }
}

/// Isolated link-status & throughput leaf view observing ONLY `presentation.link` (and host/port)
/// so 1 Hz throughput (`KB/s`, `Mbps`, `pkt/s`) and RTT (`ms`) ticks invalidate only this row
/// without re-evaluating parent camera cards or root views.
struct CameraLinkStatusView: View {
    enum Kind {
        case dji
        case phone(defaultPort: UInt16)
    }

    let presentation: CameraPresentationState
    let kind: Kind
    let showIP: Bool
    let showPerf: Bool
    let isDimmed: Bool

    private var shouldRenderRow: Bool {
        guard showIP || showPerf else { return false }
        if !isDimmed { return true }
        let link = presentation.link
        guard link.linkStatus.isConnected else { return true }
        switch kind {
        case .dji:
            if link.metrics.health != .good { return true }
            if let rtt = link.metrics.lastCommandRTTMs, rtt > 500 { return true }
            return false
        case .phone:
            if let rtt = link.metrics.lastCommandRTTMs, rtt > 500 { return true }
            return false
        }
    }

    var body: some View {
        if shouldRenderRow {
            let link = presentation.link
            let metrics = link.metrics
            let (icon, tint, label) = resolvedLeading(linkStatus: link.linkStatus, metrics: metrics)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    leadingView(icon: icon, tint: tint, label: label, isConnected: link.linkStatus.isConnected)
                    Spacer(minLength: 4)
                    trailingMetricsView(metrics: metrics, isConnected: link.linkStatus.isConnected)
                }
                VStack(alignment: .leading, spacing: 2) {
                    leadingView(icon: icon, tint: tint, label: label, isConnected: link.linkStatus.isConnected)
                    trailingMetricsView(metrics: metrics, isConnected: link.linkStatus.isConnected)
                }
            }
        }
    }

    private func resolvedLeading(
        linkStatus: CameraLinkStatus,
        metrics: CameraLinkMetrics
    ) -> (icon: String, tint: Color, label: String) {
        let lastKnownHost = presentation.rosterStatus.lastKnownHost
        switch kind {
        case .dji:
            switch linkStatus {
            case .connected(let host):
                switch metrics.health {
                case .good:
                    return ("wifi", .green, Self.formatWifiLabel(host: host, perf: metrics.formattedRate, showIP: showIP, showPerf: showPerf, fallback: "Good"))
                case .fair:
                    return ("wifi", .yellow, Self.formatWifiLabel(host: host, perf: metrics.formattedRate, showIP: showIP, showPerf: showPerf, fallback: "Fair"))
                case .degraded:
                    return ("wifi.exclamationmark", .orange, Self.formatWifiLabel(host: host, perf: "Degraded", showIP: showIP, showPerf: showPerf, fallback: "Degraded"))
                case .offline:
                    return ("wifi.slash", .secondary, showIP ? host : "Offline")
                }
            case .connecting(let phase):
                return ("wifi", .blue, phase)
            case .reconnecting(let attempt, let max):
                return ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
            case .disconnected:
                return (
                    "wifi.slash",
                    .secondary,
                    showIP ? (lastKnownHost.map { "\($0) · Offline" } ?? "Offline") : "Offline"
                )
            }

        case .phone(let defaultPort):
            let port = presentation.rosterStatus.lastKnownPort ?? defaultPort
            switch linkStatus {
            case .connected(let host):
                return ("wifi", .green, showIP ? "\(host):\(port)" : "LAN Connected")
            case .connecting(let phase):
                return ("wifi", .blue, phase)
            case .reconnecting(let attempt, let max):
                return ("wifi.exclamationmark", .orange, "Reconnecting \(attempt)/\(max)…")
            case .disconnected:
                return (
                    "wifi.slash",
                    .secondary,
                    showIP ? (lastKnownHost.map { "\($0):\(port) · Offline" } ?? "Offline") : "Offline"
                )
            }
        }
    }

    private func leadingView(icon: String, tint: Color, label: String, isConnected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(isConnected ? .primary : .secondary)
                .consoleTailTruncatingLabel()
        }
    }

    @ViewBuilder
    private func trailingMetricsView(metrics: CameraLinkMetrics, isConnected: Bool) -> some View {
        if showPerf, isConnected {
            switch kind {
            case .dji:
                if let rtt = metrics.lastCommandRTTMs {
                    Text("\(rtt) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(rtt > 500 ? .orange : .secondary)
                        .consoleSingleLinePill()
                } else if metrics.datagramsPerSecond > 0 {
                    Text("\(metrics.datagramsPerSecond) pkt/s")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()
                }
            case .phone:
                if let rtt = metrics.lastCommandRTTMs {
                    Text("\(rtt) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(rtt > 500 ? .orange : .secondary)
                        .consoleSingleLinePill()
                }
            }
        }
    }

    private static func formatWifiLabel(
        host: String,
        perf: String,
        showIP: Bool,
        showPerf: Bool,
        fallback: String
    ) -> String {
        switch (showIP, showPerf) {
        case (true, true): return "\(host) · \(perf)"
        case (true, false): return host
        case (false, true): return perf
        case (false, false): return fallback
        }
    }
}

/// Pure leaf view observing ONLY `PhonePreviewPictureState` so 2–15 fps incoming JPEG preview
/// frames invalidate only the rendered picture surface without re-evaluating surrounding controls,
/// overlays, or camera cards.
///
/// Strictly isolates image sizing inside `GeometryReader` + `.clipped()` so `Image.resizable()`
/// never expands parent cards or overflows Woodstock panes, and automatically uses `.fit` when
/// image orientation mismatches the container orientation (preventing ~3.2x zoom-crop on portrait
/// iPhone frames inside 16:9 landscape viewports).
struct PhonePreviewSurface: View {
    let previewPicture: PhonePreviewPictureState
    var contentMode: ContentMode = .fill
    var waitingMessage: String = "Waiting for preview frames…"

    var body: some View {
        #if canImport(UIKit)
        if let image = previewPicture.uiImage {
            GeometryReader { geo in
                let imageIsPortrait = image.size.height > image.size.width
                let containerIsLandscape = geo.size.width > geo.size.height
                let effectiveMode: ContentMode = (contentMode == .fill && imageIsPortrait != containerIsLandscape)
                    ? .fit
                    : contentMode
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: effectiveMode)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        } else {
            VStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
                Text(waitingMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        #else
        Color.black
        #endif
    }
}

/// Isolated card-border overlay observing `presentation.rosterStatus`, `presentation.battery`, and
/// `presentation.storage` so battery/storage/charging updates redraw only the border stroke without
/// re-evaluating the entire tile body.
struct CameraCardBorderOverlay: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences
    let isDimmed: Bool

    var body: some View {
        let status = presentation.rosterStatus
        let state = CameraCardBorderState.resolve(
            isConnected: status.isConnected,
            recordingPhase: status.recordingPhase,
            battery: presentation.battery,
            storage: presentation.storage,
            preferences: preferences
        )
        RoundedRectangle(cornerRadius: 14)
            .strokeBorder(state.borderColor(isDimmed: isDimmed), lineWidth: state.borderWidth)
    }
}

/// Isolated per-card alert `!` badge observer reading ONLY `presentation.battery`, `presentation.storage`,
/// and `presentation.rosterStatus` (never `recordingElapsedSeconds` or `linkMetrics`).
struct CameraCardAlertBadgeObserver: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences
    let isDimmed: Bool
    let canRevealInfoOverlay: Bool
    let onInspect: (() -> Void)?
    let onRevealInfoOverlay: (() -> Void)?
    let onEdit: (() -> Void)?

    var body: some View {
        let status = presentation.rosterStatus
        let summary = CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: presentation.cameraID,
            nickname: status.nickname,
            role: status.role,
            isConnected: status.isConnected,
            battery: presentation.battery,
            storage: presentation.storage,
            preferences: preferences
        )
        if summary.hasAlerts {
            CameraCardAlertBadgeButton(
                summary: summary,
                isDimmed: isDimmed,
                canRevealInfoOverlay: canRevealInfoOverlay,
                onInspect: onInspect,
                onRevealInfoOverlay: onRevealInfoOverlay,
                onEdit: onEdit
            )
        }
    }
}

/// Isolated zero-layout haptic observer so `latestCameraAlertHapticEvent` updates never invalidate
/// `ControllerView.body`.
struct CameraAlertHapticObserver: View {
    let store: StageControllerStore

    private struct BatteryHapticEvent: Equatable {
        let id: Int
        let isCritical: Bool
    }

    @State private var batteryHapticEvent: BatteryHapticEvent?
    @State private var batteryHapticCounter = 0

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: store.latestCameraAlertHapticEvent) { _, _ in
                guard let event = store.consumePendingCameraAlertHapticEvent(),
                      store.kit.preferences.lowBatteryHapticEnabled
                else { return }
                batteryHapticCounter &+= 1
                batteryHapticEvent = BatteryHapticEvent(
                    id: batteryHapticCounter,
                    isCritical: event.isCritical
                )
            }
            .sensoryFeedback(trigger: batteryHapticEvent) { _, next in
                guard let next else { return nil }
                return next.isCritical ? .error : .warning
            }
    }
}
