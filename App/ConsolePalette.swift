import StageCamKit
import SwiftUI

/// Shared dark-auditorium broadcast console color, surface, and styling tokens used across all
/// StageCam screens so primary views, HUD overlays, and sheets speak one cohesive visual language.
///
/// Color semantics are intentionally strict:
/// - **Crimson (`crimsonTally`):** Reserved exclusively for live REC tally, active PGM, and critical alerts.
/// - **Emerald (`emeraldReady`):** Reserved for PVW, confirmed ready/verified states, and healthy links.
/// - **Amber (`amberWarning`):** Reserved for warnings, unverified/locked states, and unsent draft edits.
/// - **Steel (`steelInteractive`):** Low-glare interactive accent replacing bright system blue.
enum ConsolePalette {
    // MARK: - Surface Ladder
    static let canvas = Color.black
    static let cardSurface = Color(red: 0.078, green: 0.078, blue: 0.090)
    static let cardSurfaceDimmed = Color(red: 0.055, green: 0.055, blue: 0.063)
    static let elevatedSurface = Color(red: 0.122, green: 0.122, blue: 0.141)
    static let opaqueHUDSurface = Color(white: 0.08)
    static let smokedHUDGlass = Color(white: 0.055).opacity(0.92)
    static let hairline = Color.white.opacity(0.11)
    static let hudHairline = Color.white.opacity(0.16)

    // MARK: - Semantic Broadcast Accents (Display P3 for crisp OLED/LCD auditorium legibility)
    static let crimsonTally = Color(.displayP3, red: 0.72, green: 0.11, blue: 0.14)
    static let crimsonTallyDimmed = Color(.displayP3, red: 0.36, green: 0.10, blue: 0.10)
    static let crimsonBadge = Color(.displayP3, red: 0.86, green: 0.23, blue: 0.25)
    static let crimsonBorder = Color(.displayP3, red: 0.62, green: 0.11, blue: 0.14)
    static let crimsonSurfaceWash = Color(.displayP3, red: 0.45, green: 0.05, blue: 0.07).opacity(0.24)
    static let crimsonSurfaceWashDimmed = Color(.displayP3, red: 0.32, green: 0.04, blue: 0.05).opacity(0.18)

    static let emeraldReady = Color(.displayP3, red: 0.12, green: 0.56, blue: 0.28)
    static let emeraldText = Color(.displayP3, red: 0.23, green: 0.77, blue: 0.42)
    static let emeraldBorder = Color(.displayP3, red: 0.20, green: 0.66, blue: 0.36)

    static let amberWarning = Color(.displayP3, red: 0.86, green: 0.56, blue: 0.12)
    static let amberText = Color(.displayP3, red: 0.94, green: 0.67, blue: 0.22)

    static let steelInteractive = Color(.displayP3, red: 0.18, green: 0.49, blue: 0.65)
    static let steelInteractiveDimmed = Color(.displayP3, red: 0.14, green: 0.33, blue: 0.44)
    static let steelHighlight = Color(.displayP3, red: 0.34, green: 0.68, blue: 0.86)

    static let neutralTransportFill = Color(white: 0.24)
    static let neutralTransportFillDimmed = Color(white: 0.19)
    static let offlineNeutral = Color(white: 0.36)

    static func interactiveTint(dimmed: Bool) -> Color {
        dimmed ? steelInteractiveDimmed : steelInteractive
    }

    static func tallyTint(dimmed: Bool) -> Color {
        dimmed ? crimsonTallyDimmed : crimsonTally
    }

    static func cardFill(dimmed: Bool) -> Color {
        dimmed ? cardSurfaceDimmed : cardSurface
    }

    // MARK: - Accessibility-Adaptive Surfaces & Motion

    /// Returns a solid high-contrast dark surface when Reduce Transparency is enabled,
    /// otherwise StageCam's smoked dark-auditorium HUD glass.
    static func hudSurface(reduceTransparency: Bool) -> Color {
        reduceTransparency ? opaqueHUDSurface : smokedHUDGlass
    }

    /// Returns a solid dark surface when Reduce Transparency is enabled, otherwise a smoked
    /// translucent pill background at `opacity`.
    static func pillSurface(reduceTransparency: Bool, opacity: Double = 0.78) -> Color {
        reduceTransparency ? opaqueHUDSurface : Color.black.opacity(opacity)
    }

    /// Returns a crisp HUD hairline that boosts opacity for Reduce Transparency or Increase Contrast.
    static func hudBorder(
        reduceTransparency: Bool,
        contrast: ColorSchemeContrast = .standard,
        defaultOpacity: Double = 0.16
    ) -> Color {
        let policy = AccessibilityContrastPolicy(
            reduceTransparency: reduceTransparency,
            isHighContrast: contrast == .increased
        )
        return Color.white.opacity(policy.hudBorderOpacity(defaultOpacity: defaultOpacity))
    }

    /// Returns a card hairline that boosts opacity when Increase Contrast is enabled.
    static func cardBorder(
        contrast: ColorSchemeContrast = .standard,
        defaultOpacity: Double = 0.11
    ) -> Color {
        let policy = AccessibilityContrastPolicy(isHighContrast: contrast == .increased)
        return Color.white.opacity(policy.cardBorderOpacity(defaultOpacity: defaultOpacity))
    }

    /// Returns border stroke width boosted for Increase Contrast.
    static func borderWidth(
        contrast: ColorSchemeContrast = .standard,
        defaultWidth: CGFloat = 1
    ) -> CGFloat {
        let policy = AccessibilityContrastPolicy(isHighContrast: contrast == .increased)
        return CGFloat(policy.borderLineWidth(defaultWidth: Double(defaultWidth)))
    }

    /// Runs `body` with `animation` unless Reduce Motion is enabled, in which case `fallback`
    /// (default `nil` for instant state updates) is used instead.
    @discardableResult
    static func withAccessibleAnimation<Result>(
        reduceMotion: Bool,
        _ animation: Animation,
        fallback: Animation? = nil,
        _ body: () throws -> Result
    ) rethrows -> Result {
        if reduceMotion {
            if let fallback {
                return try withAnimation(fallback, body)
            }
            return try body()
        }
        return try withAnimation(animation, body)
    }
}

/// Posts one-shot VoiceOver announcements for critical safety and recording transitions.
@MainActor
enum AccessibilityAnnouncer {
    static func announce(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        AccessibilityNotification.Announcement(message).post()
    }
}

/// Applies StageCam's dark-auditorium console backdrop and low-glare interactive tint to SwiftUI
/// `Form` / `List` sheets so modal views match the main broadcast console instead of system gray.
private struct ConsoleFormStyleModifier: ViewModifier {
    let isDimmed: Bool

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(ConsolePalette.canvas.ignoresSafeArea())
            .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
            .preferredColorScheme(.dark)
    }
}

extension EnvironmentValues {
    /// Propagates live Auditorium Dim Mode state (`store.isAuditoriumDimActive`) down through
    /// Controls and full-screen Woodstock presentations so floating iOS 26 HUD chrome always
    /// degrades to solid low-glare dark surfaces during dimmed shows.
    @Entry var consoleAuditoriumDimActive: Bool = false
}

/// Applies iOS 26 Liquid Glass to floating dark-auditorium HUD chrome while automatically
/// falling back to a solid low-glare surface when Auditorium Dim Mode or Reduce Transparency
/// is active so live shows never gain distracting bright glass glare.
private struct ConsoleHUDGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let dimmed: Bool
    let strokeColor: Color
    let strokeWidth: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.consoleAuditoriumDimActive) private var envAuditoriumDimActive

    private var effectiveDimmed: Bool {
        dimmed || envAuditoriumDimActive
    }

    private var effectiveStrokeWidth: CGFloat {
        ConsolePalette.borderWidth(contrast: colorSchemeContrast, defaultWidth: strokeWidth)
    }

    func body(content: Content) -> some View {
        if effectiveDimmed || reduceTransparency {
            content
                .background(
                    effectiveDimmed ? ConsolePalette.cardSurfaceDimmed : ConsolePalette.opaqueHUDSurface,
                    in: shape
                )
                .overlay(
                    shape
                        .strokeBorder(strokeColor, lineWidth: effectiveStrokeWidth)
                )
        } else {
            content
                .glassEffect(.regular.tint(ConsolePalette.smokedHUDGlass), in: shape)
                .overlay(
                    shape
                        .strokeBorder(strokeColor, lineWidth: effectiveStrokeWidth)
                )
        }
    }
}

extension View {
    func consoleFormStyle(dimmed: Bool = false) -> some View {
        modifier(ConsoleFormStyleModifier(isDimmed: dimmed))
    }

    func consoleFormRow() -> some View {
        listRowBackground(ConsolePalette.cardSurface)
    }

    func consoleHUDGlass<S: InsettableShape>(
        in shape: S,
        dimmed: Bool = false,
        strokeColor: Color = ConsolePalette.hudHairline,
        strokeWidth: CGFloat = 1
    ) -> some View {
        modifier(
            ConsoleHUDGlassModifier(
                shape: shape,
                dimmed: dimmed,
                strokeColor: strokeColor,
                strokeWidth: strokeWidth
            )
        )
    }
}
