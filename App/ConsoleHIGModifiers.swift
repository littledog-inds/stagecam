import SwiftUI

/// Shared SwiftUI Human Interface Guidelines (HIG) layout and accessibility modifiers used
/// across `App/` so badges, pills, compact tap controls, and truncated camera labels behave
/// predictably across iPhone, iPad mini, Split View, and Dynamic Type sizes.

private struct ConsoleMicroBadgeFontModifier: ViewModifier {
    let weight: Font.Weight
    let design: Font.Design
    let monospacedDigits: Bool

    func body(content: Content) -> some View {
        if monospacedDigits {
            content
                .font(.caption2.weight(weight))
                .fontDesign(design)
                .monospacedDigit()
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        } else {
            content
                .font(.caption2.weight(weight))
                .fontDesign(design)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
    }
}

extension View {
    /// Prevents status pills, badges, timers, and short button labels from ever wrapping
    /// vertically or hyphenating mid-word inside tight `HStack`s.
    func consoleSingleLinePill() -> some View {
        lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    /// Truncates variable-length camera names, roles, SSIDs, and subtitles cleanly at the tail
    /// on a single line so adjacent controls never get crushed.
    func consoleTailTruncatingLabel() -> some View {
        lineLimit(1)
            .truncationMode(.tail)
    }

    /// Enforces Apple's `>= 44×44 pt` accessible tap target without visually bloating sleek
    /// pill capsules or compact icon chrome: draw the pill/icon background first, then apply
    /// this modifier to expand only the hit region and accessibility frame.
    func consoleAccessibleHitTarget(
        minWidth: CGFloat = 44,
        minHeight: CGFloat = 44,
        alignment: Alignment = .center
    ) -> some View {
        frame(minWidth: minWidth, minHeight: minHeight, alignment: alignment)
            .contentShape(Rectangle())
    }

    /// Enforces a full-width, `>= 44 pt` tall tappable row hit region for `.buttonStyle(.plain)`
    /// rows inside `Form`, `List`, and custom card stacks.
    func consoleAccessibleRowHitTarget(
        minHeight: CGFloat = 44,
        alignment: Alignment = .leading
    ) -> some View {
        frame(maxWidth: .infinity, minHeight: minHeight, alignment: alignment)
            .contentShape(Rectangle())
    }

    /// Scalable Dynamic Type replacement for fixed 8–10 pt micro-badges, bounded at
    /// `.accessibility1` so tight HUD overlays and card headers stay legible without clipping.
    func consoleMicroBadgeFont(
        _ weight: Font.Weight = .bold,
        design: Font.Design = .default,
        monospacedDigits: Bool = false
    ) -> some View {
        modifier(
            ConsoleMicroBadgeFontModifier(
                weight: weight,
                design: design,
                monospacedDigits: monospacedDigits
            )
        )
    }
}
