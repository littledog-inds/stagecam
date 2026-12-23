import StageCamKit
import SwiftUI

/// Compact, dark-auditorium optical lens selector strip rendered ONLY for multi-lens cameras
/// (`options.count > 1`). Brand-neutral: reads capability-derived `OpticalLensOption` values
/// without inspecting camera model names.
struct OpticalLensPillBar: View {
    let cameraName: String
    let options: [OpticalLensOption]
    let activeLens: OpticalLens?
    let pendingLensID: String?
    var isZoomBusy: Bool = false
    var zoomWriteBlockReason: String? = nil
    let currentZoomFactor: Double
    let isInteractive: Bool
    var showCameraLabel: Bool = false
    let onSelect: (OpticalLens) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var hasDigitalZoomOffset: Bool {
        guard isInteractive, let activeLens else { return false }
        return abs(currentZoomFactor - activeLens.zoomFactor) >= 0.15
    }

    var body: some View {
        if options.count > 1 {
            HStack(spacing: 6) {
                if showCameraLabel {
                    Text(cameraName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                } else {
                    Image(systemName: "camera.aperture")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                if dynamicTypeSize.isAccessibilitySize {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(options) { option in
                                lensPill(for: option)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 5) {
                        ForEach(options) { option in
                            lensPill(for: option)
                        }
                    }
                }

                if !showCameraLabel {
                    Spacer(minLength: 4)
                }

                if hasDigitalZoomOffset {
                    Text(OpticalLens.formatZoomLabel(currentZoomFactor))
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .accessibilityLabel("Current zoom \(OpticalLens.formatZoomLabel(currentZoomFactor))")
                }
            }
            .padding(.horizontal, showCameraLabel ? 10 : 8)
            .padding(.vertical, showCameraLabel ? 6 : 5)
            .background(
                ConsolePalette.pillSurface(
                    reduceTransparency: reduceTransparency,
                    opacity: showCameraLabel ? 0.76 : 0.55
                ),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        ConsolePalette.hudBorder(
                            reduceTransparency: reduceTransparency,
                            contrast: colorSchemeContrast,
                            defaultOpacity: showCameraLabel ? 0.16 : 0.08
                        ),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
        }
    }

    @ViewBuilder
    private func lensPill(for option: OpticalLensOption) -> some View {
        let isSelected = isInteractive && option.isAvailable && activeLens?.id == option.id
        let isPending = pendingLensID == option.id
        let isEnabled = isInteractive
            && option.isAvailable
            && zoomWriteBlockReason == nil
            && pendingLensID == nil
            && !isZoomBusy

        Button {
            onSelect(option.lens)
        } label: {
            HStack(spacing: 3) {
                if isPending {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
                Text(option.lens.displayLabel)
                    .font(.caption.weight(isSelected ? .bold : .semibold).monospacedDigit())
            }
            .foregroundStyle(foregroundColor(option: option, isSelected: isSelected))
            .padding(.horizontal, 11)
            .frame(minWidth: 44, minHeight: 36)
            .background(backgroundColor(option: option, isSelected: isSelected), in: Capsule())
            .overlay(pillBorder(option: option, isSelected: isSelected))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel(for: option, isSelected: isSelected))
        .accessibilityHint(
            option.unavailableReason
                ?? zoomWriteBlockReason
                ?? (isSelected ? "Active optical lens" : "Switch optical lens")
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func foregroundColor(option: OpticalLensOption, isSelected: Bool) -> Color {
        if !option.isAvailable {
            return Color.white.opacity(0.30)
        }
        if !isInteractive {
            return Color.white.opacity(0.45)
        }
        return isSelected ? .white : Color.white.opacity(0.82)
    }

    private func backgroundColor(option: OpticalLensOption, isSelected: Bool) -> Color {
        if !option.isAvailable {
            return Color.white.opacity(0.03)
        }
        if isSelected {
            return ConsolePalette.steelInteractive
        }
        return Color.white.opacity(isInteractive ? 0.11 : 0.06)
    }

    @ViewBuilder
    private func pillBorder(option: OpticalLensOption, isSelected: Bool) -> some View {
        if !option.isAvailable {
            Capsule()
                .strokeBorder(
                    Color.white.opacity(0.18),
                    style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])
                )
        } else if isSelected {
            Capsule()
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        } else {
            Capsule()
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
        }
    }

    private func accessibilityLabel(for option: OpticalLensOption, isSelected: Bool) -> String {
        var parts = ["\(cameraName) \(option.lens.displayLabel) optical lens"]
        if let mm = option.lens.focalLengthEquivalentMm {
            parts.append("\(mm) millimeter")
        }
        if !option.isAvailable {
            parts.append("unavailable")
        } else if isSelected {
            parts.append("active")
        }
        return parts.joined(separator: ", ")
    }
}
