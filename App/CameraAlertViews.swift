import StageCamKit
import SwiftUI

extension CameraCardBorderState {
    func borderColor(isDimmed: Bool) -> Color {
        switch self {
        case .recording:
            return isDimmed ? ConsolePalette.crimsonBorder.opacity(0.75) : ConsolePalette.crimsonBorder
        case .offline:
            return Color.white.opacity(0.08)
        case .storageCritical:
            return isDimmed ? ConsolePalette.crimsonBadge.opacity(0.58) : ConsolePalette.crimsonBadge.opacity(0.82)
        case .batteryCritical:
            return isDimmed ? ConsolePalette.amberWarning.opacity(0.58) : ConsolePalette.amberWarning.opacity(0.84)
        case .batteryWarning:
            return isDimmed ? ConsolePalette.amberWarning.opacity(0.42) : ConsolePalette.amberWarning.opacity(0.62)
        case .unknownRecording:
            return ConsolePalette.amberWarning.opacity(0.65)
        case .charging:
            return ConsolePalette.emeraldBorder.opacity(isDimmed ? 0.38 : 0.68)
        case .neutral:
            return Color.white.opacity(isDimmed ? 0.08 : 0.14)
        }
    }

    var borderWidth: CGFloat {
        switch self {
        case .recording:
            return 1.5
        case .storageCritical, .batteryCritical, .batteryWarning, .unknownRecording, .charging:
            return 1.25
        case .offline, .neutral:
            return 1.0
        }
    }
}

/// Interactive named top-bar alert chip for low/critical battery or low/critical/full storage.
struct TopBarAlertChipButton: View {
    let label: String
    let systemImage: String
    let severity: CameraAlertSeverity
    let isDimmed: Bool
    var maxWidth: CGFloat? = 210
    let accessibilityLabelText: String
    let accessibilityHintText: String
    let action: () -> Void

    @State private var tapTrigger = 0

    private var foregroundColor: Color {
        switch severity {
        case .critical: ConsolePalette.crimsonBadge
        case .warning: ConsolePalette.amberText
        }
    }

    private var fillColor: Color {
        switch severity {
        case .critical:
            ConsolePalette.crimsonTally.opacity(isDimmed ? 0.34 : 0.28)
        case .warning:
            ConsolePalette.amberWarning.opacity(isDimmed ? 0.24 : 0.18)
        }
    }

    private var strokeColor: Color {
        switch severity {
        case .critical:
            ConsolePalette.crimsonBadge.opacity(isDimmed ? 0.65 : 0.78)
        case .warning:
            ConsolePalette.amberWarning.opacity(isDimmed ? 0.52 : 0.65)
        }
    }

    var body: some View {
        Button {
            tapTrigger += 1
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.bold))
                Text(label)
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(fillColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(strokeColor, lineWidth: 1)
            )
            .frame(maxWidth: maxWidth)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: tapTrigger)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier(systemImage.hasPrefix("battery") ? "topbar.alert.battery" : "topbar.alert.storage")
    }
}

/// One camera row inside the top-bar multi-camera alert popover.
struct CameraAlertPopoverItem: Identifiable {
    let id: UUID
    let nickname: String
    let role: String
    let severity: CameraAlertSeverity
    let severityTitle: String
    let reading: String
    let actionTitle: String
    let actionIcon: String
    let isActionDisabled: Bool
    let onAction: () -> Void
}

/// Dark-auditorium popover anchored to a top-bar alert chip when multiple cameras are affected
/// (or when a single non-DJI camera triggers an alert).
struct CameraAlertGroupPopoverView: View {
    let title: String
    let systemImage: String
    let worstSeverity: CameraAlertSeverity
    let items: [CameraAlertPopoverItem]

    private var accentColor: Color {
        worstSeverity == .critical ? ConsolePalette.crimsonBadge : ConsolePalette.amberText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(accentColor)
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text("\(items.count)")
                    .font(.caption2.weight(.heavy).monospacedDigit())
                    .consoleSingleLinePill()
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(accentColor.opacity(0.18), in: Capsule())
            }

            Rectangle()
                .fill(ConsolePalette.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        row(for: item)
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(14)
        .frame(minWidth: 290, idealWidth: 330, maxWidth: 370)
        .background(ConsolePalette.cardSurface)
        .preferredColorScheme(.dark)
    }

    private func row(for item: CameraAlertPopoverItem) -> some View {
        let rowTint: Color = item.severity == .critical
            ? ConsolePalette.crimsonBadge
            : ConsolePalette.amberText
        let symbol = item.severity == .critical
            ? "exclamationmark.circle.fill"
            : "exclamationmark.triangle.fill"

        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(rowTint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.nickname)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .consoleTailTruncatingLabel()
                    if !item.role.isEmpty {
                        Text(item.role)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                }
                Text("\(item.severityTitle) — \(item.reading)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(rowTint)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button {
                item.onAction()
            } label: {
                Label(item.actionTitle, systemImage: item.actionIcon)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(ConsolePalette.steelInteractive)
            .disabled(item.isActionDisabled)
            .frame(minHeight: 44)
            .accessibilityLabel("\(item.actionTitle) \(item.nickname)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ConsolePalette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(rowTint.opacity(0.32), lineWidth: 1)
        )
    }
}

/// Compact, unmistakable clickable `!` alert badge placed directly in the camera card header.
/// Always visible when battery or storage alerts are active — even when `CameraCardInfoOverlay`
/// is collapsed and when Auditorium Dim Mode is active.
struct CameraCardAlertBadgeButton: View {
    let summary: CameraCardAlertSummary
    let isDimmed: Bool
    let canRevealInfoOverlay: Bool
    let onInspect: (() -> Void)?
    let onRevealInfoOverlay: (() -> Void)?
    let onEdit: (() -> Void)?

    @State private var showingPopover = false

    private var isCritical: Bool {
        summary.worstSeverity == .critical
    }

    private var iconColor: Color {
        isCritical ? ConsolePalette.crimsonBadge : ConsolePalette.amberText
    }

    private var fillColor: Color {
        isCritical
            ? ConsolePalette.crimsonTally.opacity(isDimmed ? 0.44 : 0.34)
            : ConsolePalette.amberWarning.opacity(isDimmed ? 0.30 : 0.24)
    }

    private var strokeColor: Color {
        isCritical
            ? ConsolePalette.crimsonBadge.opacity(isDimmed ? 0.80 : 0.90)
            : ConsolePalette.amberText.opacity(isDimmed ? 0.72 : 0.85)
    }

    var body: some View {
        Button {
            showingPopover = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: summary.badgeSymbolName)
                    .font(.subheadline.weight(.bold))
                if summary.entries.count > 1 {
                    Text("\(summary.entries.count)")
                        .font(.caption2.weight(.heavy).monospacedDigit())
                }
            }
            .foregroundStyle(iconColor)
            .padding(.horizontal, summary.entries.count > 1 ? 7 : 6)
            .padding(.vertical, 5)
            .background(fillColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(strokeColor, lineWidth: 1)
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: showingPopover)
        .accessibilityLabel(summary.accessibilityLabel)
        .accessibilityHint(summary.accessibilityHint)
        .accessibilityIdentifier("camera-alert-badge.\(summary.nickname)")
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            CameraCardAlertPopoverView(
                summary: summary,
                canRevealInfoOverlay: canRevealInfoOverlay,
                onInspect: onInspect.map { action in
                    {
                        showingPopover = false
                        action()
                    }
                },
                onRevealInfoOverlay: onRevealInfoOverlay.map { action in
                    {
                        showingPopover = false
                        action()
                    }
                },
                onEdit: onEdit.map { action in
                    {
                        showingPopover = false
                        action()
                    }
                }
            )
        }
    }
}

/// Crisp dark-auditorium popover anchored to a camera card's `!` badge, showing every active
/// battery/storage alert with exact readings and 1-tap actions.
private struct CameraCardAlertPopoverView: View {
    let summary: CameraCardAlertSummary
    let canRevealInfoOverlay: Bool
    let onInspect: (() -> Void)?
    let onRevealInfoOverlay: (() -> Void)?
    let onEdit: (() -> Void)?

    private var isCritical: Bool {
        summary.worstSeverity == .critical
    }

    private var headerAccent: Color {
        isCritical ? ConsolePalette.crimsonBadge : ConsolePalette.amberText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.nickname)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                        .consoleTailTruncatingLabel()
                    if !summary.role.isEmpty {
                        Text(summary.role)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                }
                Spacer(minLength: 8)
                Text(isCritical ? "CRITICAL" : "WARNING")
                    .font(.caption2.weight(.heavy))
                    .tracking(0.6)
                    .consoleSingleLinePill()
                    .foregroundStyle(headerAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(headerAccent.opacity(0.18), in: Capsule())
            }

            Rectangle()
                .fill(ConsolePalette.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(summary.entries) { entry in
                    alertRow(for: entry)
                }
            }

            if onInspect != nil || (canRevealInfoOverlay && onRevealInfoOverlay != nil) || (onInspect == nil && onEdit != nil) {
                Rectangle()
                    .fill(ConsolePalette.hairline)
                    .frame(height: 1)

                VStack(spacing: 8) {
                    if let onInspect {
                        Button {
                            onInspect()
                        } label: {
                            Label("Inspect Camera", systemImage: "slider.horizontal.3")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ConsolePalette.steelInteractive)
                        .accessibilityIdentifier("camera-alert-popover.inspect")
                    }

                    if canRevealInfoOverlay, let onRevealInfoOverlay {
                        Button {
                            onRevealInfoOverlay()
                        } label: {
                            Label("Reveal Info Overlay", systemImage: "info.circle")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(ConsolePalette.steelHighlight)
                    }

                    if onInspect == nil, let onEdit {
                        Button {
                            onEdit()
                        } label: {
                            Label("Edit Camera", systemImage: "pencil")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(ConsolePalette.steelHighlight)
                    }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 260, idealWidth: 300, maxWidth: 340)
        .background(ConsolePalette.cardSurface)
        .preferredColorScheme(.dark)
    }

    private func alertRow(for entry: CameraCardAlertEntry) -> some View {
        let tint: Color = entry.severity == .critical
            ? ConsolePalette.crimsonBadge
            : ConsolePalette.amberText

        return HStack(spacing: 10) {
            Image(systemName: entry.systemImage)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(tint)
                .frame(width: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(tint)
                Text(entry.reading)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ConsolePalette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}
