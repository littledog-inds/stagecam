import StageCamKit
import SwiftUI

/// Dark-auditorium broadcast palette tuned for low-glare night vision (backed by Display P3 `ConsolePalette`).
enum AuditoriumPalette {
    static let cardSurface = ConsolePalette.cardSurface
    static let crimsonTally = ConsolePalette.crimsonTally
    static let crimsonBorder = ConsolePalette.crimsonBorder
    static let crimsonFillTint = ConsolePalette.crimsonSurfaceWash
    static let crimsonBadge = ConsolePalette.crimsonBadge
    static let crimsonTransportTint = ConsolePalette.crimsonTally
    static let amberTally = ConsolePalette.amberWarning
    static let slateTally = Color(white: 0.42)
    static let offlineTally = Color(white: 0.22)
    static let timerText = Color(white: 0.96)
    static let pillSurface = Color.white.opacity(0.08)
    static let zoomPillSurface = ConsolePalette.steelInteractive.opacity(0.22)
    static let zoomPillBorder = ConsolePalette.steelHighlight.opacity(0.45)
}

/// Plain-value single-line safe capsule pill used for status badges, format tags, and micro-alerts.
struct ConsolePill: View {
    let text: String
    var systemImage: String? = nil
    var font: Font = .caption2.weight(.semibold)
    var useMicroBadgeFont: Bool = false
    var microWeight: Font.Weight = .bold
    var microMonospacedDigits: Bool = false
    var foreground: Color = .secondary
    var fill: Color = Color.white.opacity(0.10)
    var borderColor: Color? = nil
    var borderWidth: CGFloat = 0.75
    var horizontalPadding: CGFloat = 6
    var verticalPadding: CGFloat = 2

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
                .consoleSingleLinePill()
        }
        .modifier(PillFontModifier(
            useMicroBadgeFont: useMicroBadgeFont,
            microWeight: microWeight,
            microMonospacedDigits: microMonospacedDigits,
            font: font
        ))
        .foregroundStyle(foreground)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(fill, in: Capsule())
        .overlay {
            if let borderColor {
                Capsule()
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private struct PillFontModifier: ViewModifier {
        let useMicroBadgeFont: Bool
        let microWeight: Font.Weight
        let microMonospacedDigits: Bool
        let font: Font

        func body(content: Content) -> some View {
            if useMicroBadgeFont {
                content.consoleMicroBadgeFont(microWeight, monospacedDigits: microMonospacedDigits)
            } else {
                content.font(font)
            }
        }
    }
}

/// Plain-value status / warning / critical banner shared across Controls, Woodstock HUD, and
/// Media Offload sheets.
struct ConsoleBanner<Trailing: View, Bottom: View>: View {
    enum SurfaceStyle {
        case tinted(Color, fillOpacity: Double = 0.16, borderOpacity: Double? = nil)
        case neutral
        case hud(
            reduceTransparency: Bool,
            contrast: ColorSchemeContrast,
            borderTint: Color,
            fillOpacity: Double = 0.84,
            borderOpacity: Double = 0.75,
            cornerRadius: CGFloat = 10
        )
    }

    let systemImage: String
    let iconTint: Color
    var title: String? = nil
    var titleTint: Color? = nil
    let message: String
    var messageFont: Font = .caption
    var messageColor: Color = .primary
    var messageLineLimit: Int? = nil
    var detail: String? = nil
    var detailLineLimit: Int = 2
    var surfaceStyle: SurfaceStyle
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 9
    var trailingPadding: CGFloat? = nil
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let bottom: () -> Bottom

    init(
        systemImage: String,
        iconTint: Color,
        title: String? = nil,
        titleTint: Color? = nil,
        message: String,
        messageFont: Font = .caption,
        messageColor: Color = .primary,
        messageLineLimit: Int? = nil,
        detail: String? = nil,
        detailLineLimit: Int = 2,
        surfaceStyle: SurfaceStyle,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 9,
        trailingPadding: CGFloat? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder bottom: @escaping () -> Bottom
    ) {
        self.systemImage = systemImage
        self.iconTint = iconTint
        self.title = title
        self.titleTint = titleTint
        self.message = message
        self.messageFont = messageFont
        self.messageColor = messageColor
        self.messageLineLimit = messageLineLimit
        self.detail = detail
        self.detailLineLimit = detailLineLimit
        self.surfaceStyle = surfaceStyle
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.trailingPadding = trailingPadding
        self.trailing = trailing
        self.bottom = bottom
    }

    private var cornerRadius: CGFloat {
        switch surfaceStyle {
        case .tinted, .neutral:
            10
        case .hud(_, _, _, _, _, let radius):
            radius
        }
    }

    private var fillColor: Color {
        switch surfaceStyle {
        case .tinted(let tint, let fillOpacity, _):
            tint.opacity(fillOpacity)
        case .neutral:
            Color(white: 0.11)
        case .hud(let reduceTransparency, _, _, let fillOpacity, _, _):
            ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: fillOpacity)
        }
    }

    private var borderSpec: (color: Color, width: CGFloat)? {
        switch surfaceStyle {
        case .tinted(let tint, _, let borderOpacity):
            guard let borderOpacity else { return nil }
            return (tint.opacity(borderOpacity), 1)
        case .neutral:
            return nil
        case .hud(_, let contrast, let borderTint, _, let borderOpacity, _):
            let effectiveOpacity = contrast == .increased ? 0.95 : borderOpacity
            return (borderTint.opacity(effectiveOpacity), ConsolePalette.borderWidth(contrast: contrast))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(iconTint)
                VStack(alignment: .leading, spacing: 2) {
                    if let title {
                        Text(title)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(titleTint ?? iconTint)
                    }
                    Text(message)
                        .font(messageFont)
                        .foregroundStyle(messageColor)
                        .lineLimit(messageLineLimit)
                    if let detail {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(detailLineLimit)
                    }
                }
                Spacer(minLength: 4)
                trailing()
            }
            bottom()
        }
        .padding(.leading, horizontalPadding)
        .padding(.trailing, trailingPadding ?? horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(fillColor, in: RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            if let borderSpec {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(borderSpec.color, lineWidth: borderSpec.width)
            }
        }
    }
}

extension ConsoleBanner where Trailing == EmptyView, Bottom == EmptyView {
    init(
        systemImage: String,
        iconTint: Color,
        title: String? = nil,
        titleTint: Color? = nil,
        message: String,
        messageFont: Font = .caption,
        messageColor: Color = .primary,
        messageLineLimit: Int? = nil,
        detail: String? = nil,
        detailLineLimit: Int = 2,
        surfaceStyle: SurfaceStyle,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 9,
        trailingPadding: CGFloat? = nil
    ) {
        self.init(
            systemImage: systemImage,
            iconTint: iconTint,
            title: title,
            titleTint: titleTint,
            message: message,
            messageFont: messageFont,
            messageColor: messageColor,
            messageLineLimit: messageLineLimit,
            detail: detail,
            detailLineLimit: detailLineLimit,
            surfaceStyle: surfaceStyle,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            trailingPadding: trailingPadding,
            trailing: { EmptyView() },
            bottom: { EmptyView() }
        )
    }
}

extension ConsoleBanner where Bottom == EmptyView {
    init(
        systemImage: String,
        iconTint: Color,
        title: String? = nil,
        titleTint: Color? = nil,
        message: String,
        messageFont: Font = .caption,
        messageColor: Color = .primary,
        messageLineLimit: Int? = nil,
        detail: String? = nil,
        detailLineLimit: Int = 2,
        surfaceStyle: SurfaceStyle,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 9,
        trailingPadding: CGFloat? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(
            systemImage: systemImage,
            iconTint: iconTint,
            title: title,
            titleTint: titleTint,
            message: message,
            messageFont: messageFont,
            messageColor: messageColor,
            messageLineLimit: messageLineLimit,
            detail: detail,
            detailLineLimit: detailLineLimit,
            surfaceStyle: surfaceStyle,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            trailingPadding: trailingPadding,
            trailing: trailing,
            bottom: { EmptyView() }
        )
    }
}

/// Pure, unit-testable presentation model for `StoragePill` so DJI and Phone camera cards honor
/// `CameraStoragePresentation.alertLevel` identically (including `FULL` and `LOW` badges — `S5`).
struct StoragePillPresentation: Equatable {
    let summaryText: String
    let iconName: String
    let alertLevel: StorageAlertLevel
    let badgeText: String?
    let badgeIsHeavy: Bool
    let usedFraction: Double?

    static func resolve(from storage: CameraStoragePresentation) -> StoragePillPresentation? {
        guard let summary = storage.formattedCompact else { return nil }
        let alert = storage.alertLevel
        let badgeText: String? = switch alert {
        case .full: "FULL"
        case .critical, .warning: "LOW"
        case .normal: nil
        }
        return StoragePillPresentation(
            summaryText: summary,
            iconName: alert == .full ? "internaldrive.fill" : "internaldrive",
            alertLevel: alert,
            badgeText: badgeText,
            badgeIsHeavy: alert == .full || alert == .critical,
            usedFraction: storage.usedFraction
        )
    }
}

/// Unified storage indicator shared by DJI and Phone camera cards (`S5`).
/// Observes only plain `CameraStoragePresentation` values so callers retain full #173 isolation.
struct StoragePill: View {
    let storage: CameraStoragePresentation
    var font: Font = .caption2.monospacedDigit()
    var showUsedBar: Bool = true

    var body: some View {
        if let model = StoragePillPresentation.resolve(from: storage) {
            let storageColor: Color = switch model.alertLevel {
            case .full, .critical: .red
            case .warning: .orange
            case .normal: .secondary
            }
            HStack(spacing: 4) {
                Image(systemName: model.iconName)
                Text(model.summaryText)
                    .consoleSingleLinePill()
                if showUsedBar, let usedFraction = model.usedFraction {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(storageColor == .secondary ? Color.white.opacity(0.55) : storageColor)
                                .frame(width: max(2, proxy.size.width * CGFloat(usedFraction)))
                        }
                    }
                    .frame(width: 24, height: 4)
                }
                if let badgeText = model.badgeText {
                    ConsolePill(
                        text: badgeText,
                        useMicroBadgeFont: true,
                        microWeight: model.badgeIsHeavy ? .heavy : .bold,
                        foreground: storageColor,
                        fill: model.alertLevel == .full
                            ? Color.red.opacity(0.28)
                            : (model.alertLevel == .critical ? Color.red.opacity(0.24) : Color.orange.opacity(0.22)),
                        horizontalPadding: 4,
                        verticalPadding: 1
                    )
                }
            }
            .font(font)
            .foregroundStyle(storageColor)
            .lineLimit(1)
        }
    }
}

/// Unified battery readout pill shared by DJI and Phone camera cards.
/// Observes only plain `CameraBatteryPresentation` and `ControllerPreferences` values.
struct BatteryPill: View {
    let battery: CameraBatteryPresentation
    let preferences: ControllerPreferences
    var includeVoltageAndETA: Bool = true
    var showLowBadge: Bool = true
    var font: Font = .caption2.monospacedDigit()

    var body: some View {
        if let percent = battery.percent {
            let alert = battery.alertLevel(preferences: preferences)
            let battColor: Color = switch alert {
            case .critical: .red
            case .warning: .orange
            case .normal: battery.isCharging == true ? .green : .secondary
            }
            let iconName = Self.iconName(percent: percent, isCharging: battery.isCharging == true)
            let summary = Self.formatSummary(
                percent: percent,
                milliVolts: includeVoltageAndETA ? battery.milliVolts : nil,
                estimatedMinutes: includeVoltageAndETA ? battery.estimatedMinutesRemaining : nil
            )
            HStack(spacing: 3) {
                Image(systemName: iconName)
                Text(summary)
                    .consoleSingleLinePill()
                if showLowBadge && (alert == .critical || alert == .warning) {
                    ConsolePill(
                        text: "LOW",
                        useMicroBadgeFont: true,
                        microWeight: alert == .critical ? .heavy : .bold,
                        foreground: battColor,
                        fill: alert == .critical ? Color.red.opacity(0.24) : Color.orange.opacity(0.22),
                        horizontalPadding: 4,
                        verticalPadding: 1
                    )
                }
            }
            .font(font)
            .foregroundStyle(battColor)
            .lineLimit(1)
        }
    }

    static func iconName(percent: Int, isCharging: Bool) -> String {
        if isCharging { return "battery.100.bolt" }
        if percent <= 15 { return "battery.25" }
        if percent <= 50 { return "battery.50" }
        return "battery.75"
    }

    static func formatSummary(
        percent: Int,
        milliVolts: Int?,
        estimatedMinutes: Int?
    ) -> String {
        var parts = ["\(percent)%"]
        if let mv = milliVolts, mv > 0 {
            parts.append(String(format: "%.2fV", Double(mv) / 1000.0))
        }
        if let eta = estimatedMinutes {
            parts.append("~\(formatMinutes(eta))")
        }
        return parts.joined(separator: " · ")
    }

    private static func formatMinutes(_ minutes: Int) -> String {
        if minutes >= 60 {
            let h = minutes / 60
            let m = minutes % 60
            return m == 0 ? "\(h)h" : "\(h)h\(m)m"
        }
        return "\(minutes)m"
    }
}

/// Shared video-pane placeholder overlay for Woodstock DJI and Phone panes.
struct PaneStatusOverlay: View {
    let state: LivePreviewState
    let nickname: String
    let isConnected: Bool
    let idleIcon: String
    var stalledShowsSpinner: Bool = false
    var canRefresh: Bool = false
    var onRefresh: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 6) {
            switch state {
            case .pausedForThermal:
                Image(systemName: "thermometer.high")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text("Preview paused (thermal)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .stalled:
                if stalledShowsSpinner {
                    ProgressView()
                        .tint(.secondary)
                    Text(nickname)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "video.slash")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    Text(isConnected ? "Preview stalled (camera still connected)" : "\(nickname) · Offline")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                    if canRefresh, let onRefresh {
                        Button(action: onRefresh) {
                            Label("Refresh Preview", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .padding(.top, 2)
                        .accessibilityLabel("Refresh live preview for \(nickname)")
                    }
                }
            case .waitingForKeyframe:
                ProgressView()
                    .tint(.secondary)
                Text(nickname)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .idle:
                Image(systemName: isConnected ? idleIcon : "wifi.slash")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(isConnected ? nickname : "\(nickname) · Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .streaming:
                EmptyView()
            }
        }
    }
}
