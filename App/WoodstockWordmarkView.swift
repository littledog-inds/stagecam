import SwiftUI

/// Original retro late-1960s hand-lettered "WOODSTOCK" wordmark (text only) for StageCam's
/// multi-angle split-screen mosaic mode — an homage to the 1970 *Woodstock* concert film's
/// synchronized multi-vantage-point split-screen montage.
struct WoodstockWordmarkView: View {
    var fontSize: CGFloat = 13
    var isActive: Bool = true
    var isDimmed: Bool = false

    @ScaledMetric(relativeTo: .subheadline) private var scaleReference: CGFloat = 15

    private var effectiveFontSize: CGFloat {
        let factor = min(max(scaleReference / 15.0, 1.0), 1.35)
        return fontSize * factor
    }

    private struct GlyphSpec: Identifiable {
        let id: Int
        let character: String
        let angleDegrees: Double
        let yOffsetRatio: CGFloat
        let scaleY: CGFloat
        let widthRatio: CGFloat
    }

    // Playful hand-cut uppercase woodblock cadence inspired by 1969 concert poster lettering.
    private static let glyphs: [GlyphSpec] = [
        .init(id: 0, character: "W", angleDegrees: -4.5, yOffsetRatio:  0.03, scaleY: 1.06, widthRatio: 0.98),
        .init(id: 1, character: "O", angleDegrees:  3.0, yOffsetRatio: -0.02, scaleY: 1.02, widthRatio: 0.94),
        .init(id: 2, character: "O", angleDegrees: -2.5, yOffsetRatio:  0.02, scaleY: 1.04, widthRatio: 0.94),
        .init(id: 3, character: "D", angleDegrees:  2.2, yOffsetRatio: -0.02, scaleY: 1.05, widthRatio: 0.95),
        .init(id: 4, character: "S", angleDegrees: -3.2, yOffsetRatio:  0.03, scaleY: 1.06, widthRatio: 0.92),
        .init(id: 5, character: "T", angleDegrees:  3.5, yOffsetRatio: -0.03, scaleY: 1.07, widthRatio: 0.92),
        .init(id: 6, character: "O", angleDegrees: -2.0, yOffsetRatio:  0.02, scaleY: 1.02, widthRatio: 0.94),
        .init(id: 7, character: "C", angleDegrees:  2.8, yOffsetRatio: -0.02, scaleY: 1.04, widthRatio: 0.92),
        .init(id: 8, character: "K", angleDegrees: -3.8, yOffsetRatio:  0.01, scaleY: 1.08, widthRatio: 0.96),
    ]

    /// Warm vintage poster cream/bone ink that softens cleanly in Auditorium Dim Mode.
    private var inkColor: Color {
        if !isActive {
            return Color(.displayP3, red: 0.89, green: 0.84, blue: 0.74).opacity(0.42)
        }
        if isDimmed {
            return Color(.displayP3, red: 0.78, green: 0.73, blue: 0.64).opacity(0.76)
        }
        return Color(.displayP3, red: 0.91, green: 0.86, blue: 0.76)
    }

    var body: some View {
        let size = effectiveFontSize
        HStack(spacing: max(-0.8, -size * 0.04)) {
            ForEach(Self.glyphs) { glyph in
                Text(glyph.character)
                    .font(.system(size: size, weight: .black, design: .rounded))
                    .foregroundStyle(inkColor)
                    .scaleEffect(x: glyph.widthRatio, y: glyph.scaleY)
                    .rotationEffect(.degrees(glyph.angleDegrees))
                    .offset(y: size * glyph.yOffsetRatio)
            }
        }
        .shadow(color: Color.black.opacity(0.55), radius: 1, x: 0, y: 1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Woodstock")
    }
}
