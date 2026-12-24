import StageCamKit
import SwiftUI

/// Compact, dark-auditorium optical & digital zoom stop strip driven strictly by
/// `CameraFeatureProfile.lensAndZoom` (zero model-name branching).
///
/// - Renders ONLY when `lensAndZoom.hasSelectableStops` (`stops.count > 1`). Single-stop bodies
///   (Action 6, Osmo Nano, GO 3S, X-series, Zoom BTA-1) omit the bar cleanly.
/// - Visually and semantically separates physical **optical native** stops (solid filled capsules)
///   from **digital / hybrid** zoom stops (vertical divider + `DIG` label + outlined chips), while
///   dimming mode-, resolution-, color-, or firmware-locked stops with explicit reasons.
struct OpticalLensPillBar: View {
    let cameraName: String
    let lensAndZoom: LensAndZoomCapabilities
    let currentZoomFactor: Double
    let hasReportedZoomFactor: Bool
    let pendingStopID: String?
    var isZoomBusy: Bool = false
    let isInteractive: Bool
    var showCameraLabel: Bool = false
    var showRestrictionCaption: Bool = true
    var isDimmed: Bool = false
    let onSelect: (CameraZoomStopOption) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectionFeedbackTrigger = 0

    private var activeDiscreteStop: CameraZoomStopOption? {
        guard hasReportedZoomFactor else { return nil }
        return lensAndZoom.matchingStop(forZoomFactor: currentZoomFactor)
    }

    private var activeOpticalFallback: CameraZoomStopOption? {
        guard hasReportedZoomFactor, activeDiscreteStop == nil else { return nil }
        return lensAndZoom.activeOpticalStop(forZoomFactor: currentZoomFactor)
    }

    private var hasIntermediateZoomReadout: Bool {
        guard isInteractive, hasReportedZoomFactor, activeDiscreteStop == nil else { return false }
        if let optical = activeOpticalFallback {
            return abs(currentZoomFactor - optical.zoomFactor) >= 0.15
        }
        return true
    }

    private var canWriteAnyStop: Bool {
        isInteractive
            && lensAndZoom.zoomWriteSupport.isInteractive
            && lensAndZoom.writeBlockReason == nil
            && pendingStopID == nil
            && !isZoomBusy
    }

    private var selectedAnimationKey: String {
        activeDiscreteStop?.id ?? activeOpticalFallback?.id ?? "none"
    }

    var body: some View {
        if lensAndZoom.hasSelectableStops {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    leadingLabel

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(lensAndZoom.opticalStops) { stop in
                                stopButton(for: stop)
                            }

                            if !lensAndZoom.opticalStops.isEmpty && !lensAndZoom.digitalStops.isEmpty {
                                digitalClusterDivider
                            }

                            ForEach(lensAndZoom.digitalStops) { stop in
                                stopButton(for: stop)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    if !lensAndZoom.zoomWriteSupport.isInteractive {
                        Text(lensAndZoom.zoomWriteSupport.badgeLabel)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(ConsolePalette.amberText)
                            .consoleSingleLinePill()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(ConsolePalette.amberWarning.opacity(0.16), in: Capsule())
                    } else if hasIntermediateZoomReadout {
                        Text(OpticalLens.formatZoomLabel(currentZoomFactor))
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .contentTransition(.numericText(value: currentZoomFactor))
                            .foregroundStyle(.secondary)
                            .consoleSingleLinePill()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .accessibilityLabel("Current zoom \(OpticalLens.formatZoomLabel(currentZoomFactor))")
                    }
                }
                .padding(.horizontal, showCameraLabel ? 10 : 8)
                .padding(.vertical, showCameraLabel ? 4 : 3)
                .modifier(
                    OpticalLensBarBackdropModifier(
                        isFloatingHUD: showCameraLabel,
                        isDimmed: isDimmed
                    )
                )
                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selectedAnimationKey)
                .sensoryFeedback(.selection, trigger: selectionFeedbackTrigger)

                if showRestrictionCaption, let caption = restrictionCaption {
                    HStack(spacing: 4) {
                        Image(systemName: caption.icon)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(caption.tint)
                            .accessibilityHidden(true)
                        Text(caption.text)
                            .font(.caption2)
                            .foregroundStyle(caption.tint)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
    }

    @ViewBuilder
    private var leadingLabel: some View {
        if showCameraLabel {
            Text(cameraName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.86))
                .consoleTailTruncatingLabel()
        } else {
            Image(systemName: "camera.aperture")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private var digitalClusterDivider: some View {
        HStack(spacing: 4) {
            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(width: 1, height: 18)
            Text("DIG")
                .font(.caption2.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(Color.white.opacity(0.52))
                .consoleSingleLinePill()
        }
        .padding(.horizontal, 2)
        .accessibilityHidden(true)
    }

    private struct RestrictionCaption {
        let text: String
        let icon: String
        let tint: Color
    }

    private var restrictionCaption: RestrictionCaption? {
        if let block = lensAndZoom.writeBlockReason {
            return RestrictionCaption(text: block, icon: "lock.fill", tint: ConsolePalette.amberText)
        }
        if let firstUnavailable = lensAndZoom.stops.first(where: { !$0.isAvailable }),
           let reason = firstUnavailable.unavailableReason
        {
            return RestrictionCaption(text: reason, icon: "info.circle", tint: ConsolePalette.amberText)
        }
        if let fwNote = lensAndZoom.firmwareClampNote {
            return RestrictionCaption(text: fwNote, icon: "info.circle", tint: .secondary)
        }
        return nil
    }

    @ViewBuilder
    private func stopButton(for stop: CameraZoomStopOption) -> some View {
        let isDirectlySelected = isInteractive
            && stop.isAvailable
            && activeDiscreteStop?.id == stop.id
        let isBackingOpticalSelected = isInteractive
            && stop.isAvailable
            && activeOpticalFallback?.id == stop.id
        let isSelected = isDirectlySelected || isBackingOpticalSelected
        let isPending = pendingStopID == stop.id
        let isEnabled = canWriteAnyStop && stop.isAvailable

        Button {
            selectionFeedbackTrigger &+= 1
            onSelect(stop)
        } label: {
            stopChipContent(
                for: stop,
                isSelected: isSelected,
                isDirectlySelected: isDirectlySelected,
                isPending: isPending
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(
            .hoverEffect,
            stop.isOpticalNative
                ? AnyShape(Capsule())
                : AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        )
        .hoverEffect(.highlight)
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel(for: stop, isSelected: isSelected))
        .accessibilityHint(accessibilityHint(for: stop, isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("zoom-stop.\(cameraName).\(stop.id)")
    }

    @ViewBuilder
    private func stopChipContent(
        for stop: CameraZoomStopOption,
        isSelected: Bool,
        isDirectlySelected: Bool,
        isPending: Bool
    ) -> some View {
        let labelStack = HStack(spacing: 3) {
            if isPending {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
            }
            Text(stop.displayLabel)
                .font(.caption.weight(isSelected ? .bold : .semibold).monospacedDigit())
                .consoleSingleLinePill()
        }
        .foregroundStyle(foregroundColor(for: stop, isSelected: isSelected))
        .padding(.horizontal, stop.isOpticalNative ? 11 : 9)
        .frame(minWidth: 44, minHeight: 34)

        if stop.isOpticalNative {
            // Optical native lenses: solid tactile capsule
            labelStack
                .background(opticalBackgroundColor(for: stop, isSelected: isSelected), in: Capsule())
                .overlay(opticalBorder(for: stop, isSelected: isSelected, isDirectlySelected: isDirectlySelected))
        } else {
            // Digital / hybrid stops: outlined rounded-rect chip (unmistakably distinct from optical capsules)
            let chipShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            labelStack
                .background(digitalBackgroundColor(for: stop, isSelected: isSelected), in: chipShape)
                .overlay(digitalBorder(for: stop, isSelected: isSelected, shape: chipShape))
        }
    }

    private func foregroundColor(for stop: CameraZoomStopOption, isSelected: Bool) -> Color {
        if !stop.isAvailable {
            return Color.white.opacity(0.28)
        }
        if !isInteractive || !lensAndZoom.zoomWriteSupport.isInteractive {
            return Color.white.opacity(0.46)
        }
        if isSelected {
            return .white
        }
        return stop.isOpticalNative ? Color.white.opacity(0.88) : Color.white.opacity(0.76)
    }

    private func opticalBackgroundColor(for stop: CameraZoomStopOption, isSelected: Bool) -> Color {
        if !stop.isAvailable {
            return Color.white.opacity(0.025)
        }
        if isSelected {
            return ConsolePalette.steelInteractive
        }
        return Color.white.opacity(isInteractive ? 0.14 : 0.06)
    }

    @ViewBuilder
    private func opticalBorder(
        for stop: CameraZoomStopOption,
        isSelected: Bool,
        isDirectlySelected: Bool
    ) -> some View {
        if !stop.isAvailable {
            Capsule()
                .strokeBorder(
                    Color.white.opacity(0.18),
                    style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])
                )
        } else if isSelected {
            Capsule()
                .strokeBorder(
                    isDirectlySelected ? ConsolePalette.steelHighlight.opacity(0.70) : Color.white.opacity(0.32),
                    lineWidth: 1.1
                )
        } else {
            Capsule()
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
        }
    }

    private func digitalBackgroundColor(for stop: CameraZoomStopOption, isSelected: Bool) -> Color {
        if !stop.isAvailable {
            return Color.white.opacity(0.02)
        }
        if isSelected {
            return ConsolePalette.steelInteractive.opacity(0.32)
        }
        return Color.white.opacity(0.03)
    }

    @ViewBuilder
    private func digitalBorder(
        for stop: CameraZoomStopOption,
        isSelected: Bool,
        shape: RoundedRectangle
    ) -> some View {
        if !stop.isAvailable {
            shape.strokeBorder(
                Color.white.opacity(0.16),
                style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])
            )
        } else if isSelected {
            shape.strokeBorder(ConsolePalette.steelHighlight, lineWidth: 1.25)
        } else {
            shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        }
    }

    private func accessibilityLabel(for stop: CameraZoomStopOption, isSelected: Bool) -> String {
        let stopKind = stop.isOpticalNative ? "optical lens" : "digital zoom"
        var parts = ["\(cameraName) \(stop.displayLabel) \(stopKind)"]
        if let mm = stop.focalLengthEquivalentMm {
            parts.append("\(mm) millimeter")
        }
        if !stop.isAvailable {
            parts.append("unavailable")
        } else if isSelected {
            parts.append("active")
        }
        return parts.joined(separator: ", ")
    }

    private func accessibilityHint(for stop: CameraZoomStopOption, isSelected: Bool) -> String {
        if let reason = stop.unavailableReason {
            return reason
        }
        if let block = lensAndZoom.writeBlockReason {
            return block
        }
        if let advisory = stop.advisoryNote {
            return advisory
        }
        let kind = stop.isOpticalNative ? "optical lens" : "digital zoom"
        return isSelected ? "Active \(kind)" : "Switch to \(stop.displayLabel) \(kind)"
    }
}

private struct OpticalLensBarBackdropModifier: ViewModifier {
    let isFloatingHUD: Bool
    let isDimmed: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if isFloatingHUD {
            content
                .consoleHUDGlass(
                    in: shape,
                    dimmed: isDimmed,
                    strokeColor: ConsolePalette.hudBorder(
                        reduceTransparency: reduceTransparency,
                        contrast: colorSchemeContrast,
                        defaultOpacity: 0.16
                    ),
                    strokeWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        } else {
            content
                .background(
                    ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55),
                    in: shape
                )
                .overlay(
                    shape
                        .strokeBorder(
                            ConsolePalette.hudBorder(
                                reduceTransparency: reduceTransparency,
                                contrast: colorSchemeContrast,
                                defaultOpacity: 0.09
                            ),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
        }
    }
}
