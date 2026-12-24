import SwiftUI

/// Native iOS camera-style video record shutter button: a crisp white outer ring around a
/// Display P3 crimson circle that smoothly morphs into a rounded square while recording.
///
/// Designed for both compact camera-card title bars (`.compact`, 44×44 pt hit target) and
/// Camera Node viewfinder controls (`.shutter`, 68×68 pt hit target). Stopping remains gated by
/// the caller's epoch-bound confirmation dialog so a stray tap never terminates an active take.
struct RecordShutterButton: View {
    enum Size {
        /// Compact title-bar shutter (34 pt ring inside a >= 44×44 pt hit target).
        case compact
        /// Full viewfinder shutter (64 pt ring inside a 68×68 pt hit target).
        case shutter

        var outerDiameter: CGFloat {
            switch self {
            case .compact: 34
            case .shutter: 64
            }
        }

        var ringLineWidth: CGFloat {
            switch self {
            case .compact: 2.5
            case .shutter: 3.5
            }
        }

        var innerCircleDiameter: CGFloat {
            switch self {
            case .compact: 23
            case .shutter: 48
            }
        }

        var innerSquareSide: CGFloat {
            switch self {
            case .compact: 12
            case .shutter: 24
            }
        }

        var innerSquareCornerRadius: CGFloat {
            switch self {
            case .compact: 3.2
            case .shutter: 6
            }
        }

        var hitTargetSide: CGFloat {
            switch self {
            case .compact: 44
            case .shutter: 68
            }
        }
    }

    let isRecording: Bool
    var isBusy: Bool = false
    var isDisabled: Bool = false
    var isDimmed: Bool = false
    var size: Size = .compact
    let accessibilityTitle: String
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var startFeedbackTrigger = 0
    @State private var stopFeedbackTrigger = 0

    private var ringColor: Color {
        if isDisabled && !isBusy {
            return Color.white.opacity(0.28)
        }
        if isDimmed {
            return Color.white.opacity(isRecording ? 0.56 : 0.44)
        }
        return Color.white.opacity(0.94)
    }

    private var fillColor: Color {
        if isDisabled && !isBusy {
            return ConsolePalette.crimsonTally.opacity(0.35)
        }
        if isDimmed {
            return Color(.displayP3, red: 0.56, green: 0.14, blue: 0.14)
        }
        return ConsolePalette.crimsonTally
    }

    private var morphAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.70)
    }

    var body: some View {
        Button {
            if isRecording {
                stopFeedbackTrigger &+= 1
            } else {
                startFeedbackTrigger &+= 1
            }
            action()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(
                        ringColor,
                        lineWidth: colorSchemeContrast == .increased ? size.ringLineWidth + 0.75 : size.ringLineWidth
                    )
                    .frame(width: size.outerDiameter, height: size.outerDiameter)

                RoundedRectangle(
                    cornerRadius: isRecording
                        ? size.innerSquareCornerRadius
                        : size.innerCircleDiameter / 2,
                    style: .continuous
                )
                .fill(fillColor)
                .frame(
                    width: isRecording ? size.innerSquareSide : size.innerCircleDiameter,
                    height: isRecording ? size.innerSquareSide : size.innerCircleDiameter
                )
                .opacity(isBusy ? 0.45 : 1.0)
                .animation(morphAnimation, value: isRecording)

                if isBusy {
                    ProgressView()
                        .controlSize(size == .compact ? .mini : .small)
                        .tint(.white)
                }
            }
            .frame(width: size.hitTargetSide, height: size.hitTargetSide)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShutterPressStyle(reduceMotion: reduceMotion))
        .contentShape(.hoverEffect, Circle())
        .hoverEffect(.lift)
        .disabled(isDisabled || isBusy)
        .sensoryFeedback(.impact(weight: .medium), trigger: startFeedbackTrigger)
        .sensoryFeedback(.impact(weight: .light), trigger: stopFeedbackTrigger)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isBusy ? "Working" : (isRecording ? "Recording" : "Stopped"))
        .accessibilityHint(isRecording ? "Double-tap to confirm stopping recording" : "Double-tap to start recording")
    }
}

private struct ShutterPressStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.90 : 1.0)
            .opacity(configuration.isPressed && reduceMotion ? 0.78 : 1.0)
            .animation(
                reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.72),
                value: configuration.isPressed
            )
    }
}
