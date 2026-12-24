import StageCamKit
import SwiftUI

/// Presentation style for `TypedCuePadView` across Controls and full-screen Woodstock HUD.
enum TypedCuePadStyle {
    /// Embedded above `Start All` / `Stop All` in `ControllerView`.
    case controlsBar
    /// Compact floating capsule strip in `WoodstockMosaicView` HUD.
    case woodstockHUD
}

/// Compact, dark-auditorium EVS-style Highlight & Typed Cue Pad.
/// Supports effortless one-tap `Mark`, ranged `Highlight` (`-10/+5s`), harmonic `Slo-Mo` (`-5/+5s`),
/// `Song / Segment`, and `Mistake / Bad Take` tagging without modal sheets or high-glare surfaces.
struct TypedCuePadView: View {
    private struct CueHapticEvent: Equatable {
        let id: Int
        let feedback: SensoryFeedback
    }

    let style: TypedCuePadStyle
    let markerCount: Int
    let sloMoCameraSummary: String?
    var isDimmed: Bool = false
    var notificationLifespan: NotificationLifespan = .off
    let onTapCue: (ShowCueType) -> ShowCueAddResult?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.consoleAuditoriumDimActive) private var envAuditoriumDimActive
    @State private var recentFeedback: ShowCueAddResult?
    @State private var feedbackHideTask: Task<Void, Never>?
    @State private var hapticEvent: CueHapticEvent?
    @State private var hapticCounter = 0

    private var effectiveDimmed: Bool {
        isDimmed || envAuditoriumDimActive
    }

    private var useHorizontalScroll: Bool {
        style == .woodstockHUD
            || horizontalSizeClass == .compact
            || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        Group {
            if style == .woodstockHUD && !effectiveDimmed && !reduceTransparency {
                GlassEffectContainer(spacing: 6) {
                    cuePadStack
                }
            } else {
                cuePadStack
            }
        }
        .sensoryFeedback(trigger: hapticEvent) { _, next in
            next?.feedback
        }
        .onChange(of: notificationLifespan) { _, next in
            guard let active = recentFeedback, active.persisted else { return }
            feedbackHideTask?.cancel()
            feedbackHideTask = nil
            if !next.showsInfoToastOnMainScreen {
                ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
                    recentFeedback = nil
                }
            } else if let duration = next.autoDismissDuration {
                scheduleFeedbackAutoHide(after: duration)
            }
        }
        .onDisappear {
            feedbackHideTask?.cancel()
            feedbackHideTask = nil
            recentFeedback = nil
        }
    }

    private var cuePadStack: some View {
        VStack(spacing: style == .woodstockHUD ? 6 : 5) {
            if let recentFeedback {
                feedbackPill(for: recentFeedback)
                    .transition(.opacity)
            }

            cueButtonsContainer
        }
    }

    @ViewBuilder
    private var cueButtonsContainer: some View {
        switch style {
        case .controlsBar:
            if useHorizontalScroll {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ShowCueType.allCases) { cueType in
                            controlsCueButton(for: cueType, expandWidth: false)
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ForEach(ShowCueType.allCases) { cueType in
                        controlsCueButton(for: cueType, expandWidth: true)
                    }
                }
            }

        case .woodstockHUD:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ShowCueType.allCases) { cueType in
                        hudCueButton(for: cueType)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
            .consoleHUDGlass(
                in: Capsule(),
                dimmed: isDimmed,
                strokeColor: ConsolePalette.hudBorder(
                    reduceTransparency: reduceTransparency,
                    contrast: colorSchemeContrast,
                    defaultOpacity: 0.18
                ),
                strokeWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        }
    }

    private func controlsCueButton(for cueType: ShowCueType, expandWidth: Bool) -> some View {
        let tint = Self.tintColor(for: cueType)
        return Button {
            triggerCue(cueType)
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: cueType.systemImage)
                        .font(.caption.weight(.semibold))
                    Text(buttonTitle(for: cueType))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                }
                if let subtitle = buttonSubtitle(for: cueType) {
                    Text(subtitle)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.65))
                        .consoleSingleLinePill()
                }
            }
            .foregroundStyle(Color.white.opacity(0.92))
            .padding(.horizontal, expandWidth ? 6 : 10)
            .padding(.vertical, 6)
            .frame(maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
            .background(tint.opacity(reduceTransparency ? 0.42 : 0.24), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        tint.opacity(colorSchemeContrast == .increased ? 0.90 : 0.50),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel(for: cueType))
        .accessibilityHint(accessibilityHint(for: cueType))
    }

    private func hudCueButton(for cueType: ShowCueType) -> some View {
        let tint = Self.tintColor(for: cueType)
        return Button {
            triggerCue(cueType)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: cueType.systemImage)
                    .font(.caption2.weight(.semibold))
                Text(buttonTitle(for: cueType))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .consoleSingleLinePill()
                if cueType == .sloMo, sloMoCameraSummary != nil {
                    Circle()
                        .fill(tint)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(Color.white.opacity(0.92))
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(tint.opacity(0.26), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(0.55), lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel(for: cueType))
        .accessibilityHint(accessibilityHint(for: cueType))
    }

    private func feedbackPill(for result: ShowCueAddResult) -> some View {
        let marker = result.marker
        let cueType = marker.effectiveCueType
        let tint = result.persisted ? Self.tintColor(for: cueType) : Color.orange
        return HStack(spacing: 6) {
            Image(systemName: result.persisted ? cueType.systemImage : "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            if !result.persisted {
                Text("Not saved ·")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.orange)
                    .consoleSingleLinePill()
            }
            Text(marker.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.90))
                .consoleSingleLinePill()
            Text(marker.formattedTimeSummary)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.68))
                .consoleSingleLinePill()
            if !result.persisted {
                Text("Sidecar write failed")
                    .font(.caption2)
                    .foregroundStyle(.orange.opacity(0.90))
                    .consoleTailTruncatingLabel()
            } else if cueType == .sloMo, let note = marker.note, !note.isEmpty {
                Text("· \(note)")
                    .font(.caption2)
                    .foregroundStyle(Color.white.opacity(0.62))
                    .consoleTailTruncatingLabel()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: result.persisted ? 0.76 : 0.88),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    tint.opacity(colorSchemeContrast == .increased ? 0.95 : (result.persisted ? 0.45 : 0.78)),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        )
        .allowsHitTesting(false)
    }

    private func triggerCue(_ cueType: ShowCueType) {
        guard let result = onTapCue(cueType) else { return }
        hapticCounter &+= 1
        let feedback: SensoryFeedback = if result.persisted {
            (cueType == .mark || cueType == .segment)
                ? .impact(weight: .light)
                : .impact(weight: .medium)
        } else {
            .warning
        }
        hapticEvent = CueHapticEvent(id: hapticCounter, feedback: feedback)
        feedbackHideTask?.cancel()
        feedbackHideTask = nil
        if result.persisted {
            guard notificationLifespan.showsInfoToastOnMainScreen else {
                recentFeedback = nil
                return
            }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.16)) {
                recentFeedback = result
            }
            if let duration = notificationLifespan.autoDismissDuration {
                scheduleFeedbackAutoHide(after: duration)
            }
        } else {
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.16)) {
                recentFeedback = result
            }
            scheduleFeedbackAutoHide(after: .seconds(4.2))
        }
    }

    private func scheduleFeedbackAutoHide(after duration: Duration) {
        feedbackHideTask?.cancel()
        feedbackHideTask = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeOut(duration: 0.25)) {
                recentFeedback = nil
            }
        }
    }

    private func buttonTitle(for cueType: ShowCueType) -> String {
        if cueType == .mark && markerCount > 0 {
            return "Mark (\(markerCount))"
        }
        return cueType.shortLabel
    }

    private func buttonSubtitle(for cueType: ShowCueType) -> String? {
        switch cueType {
        case .mark:
            "Quick"
        case .highlight:
            cueType.defaultWindow?.compactBadge
        case .sloMo:
            sloMoCameraSummary != nil ? "HFR · -5/+5s" : cueType.defaultWindow?.compactBadge
        case .segment:
            "Chapter"
        case .badTake:
            "Fix"
        }
    }

    private func accessibilityLabel(for cueType: ShowCueType) -> String {
        switch cueType {
        case .mark:
            markerCount > 0 ? "Drop quick cue mark, \(markerCount) cues logged" : "Drop quick cue mark"
        case .highlight:
            "Tag Highlight window"
        case .sloMo:
            if let sloMoCameraSummary {
                "Tag Slo-Mo range for \(sloMoCameraSummary)"
            } else {
                "Tag Slo-Mo range"
            }
        case .segment:
            "Tag Song or Segment chapter"
        case .badTake:
            "Tag Mistake or Bad Take"
        }
    }

    private func accessibilityHint(for cueType: ShowCueType) -> String {
        switch cueType {
        case .mark:
            "Adds a timestamped cue marker to show-take.json and Final Cut Pro XML"
        case .highlight:
            "Logs a highlight range from 10 seconds before to 5 seconds after now"
        case .sloMo:
            "Logs a slow-motion retime range from 5 seconds before to 5 seconds after now"
        case .segment:
            "Logs a song or segment chapter marker"
        case .badTake:
            "Logs a bad take marker flagged incomplete for post-production review"
        }
    }

    /// Low-glare auditorium-safe tint palette.
    private static func tintColor(for cueType: ShowCueType) -> Color {
        switch cueType {
        case .mark:
            Color(red: 0.24, green: 0.48, blue: 0.84)
        case .highlight:
            Color(red: 0.78, green: 0.56, blue: 0.16)
        case .sloMo:
            Color(red: 0.18, green: 0.60, blue: 0.68)
        case .segment:
            Color(red: 0.50, green: 0.38, blue: 0.78)
        case .badTake:
            Color(red: 0.72, green: 0.22, blue: 0.22)
        }
    }
}
