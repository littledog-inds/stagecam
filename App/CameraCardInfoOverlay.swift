import SwiftUI

/// Smoked-glass slide-out side info overlay hosted over a connected camera's live preview.
/// Starts tucked away in minimal preview-first mode and slides in from the trailing edge via
/// header toggle button, edge handle tap, or horizontal swipe gesture.
struct CameraCardPreviewWithInfoOverlay<Preview: View, InfoContent: View>: View {
    let cameraNickname: String
    @Binding var isInfoExpanded: Bool
    let hasAnyTelemetryEnabled: Bool
    let isDimmed: Bool
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let infoContent: () -> InfoContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffsetX: CGFloat = 0

    private var slideAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            preview()

            if isInfoExpanded {
                GeometryReader { proxy in
                    let panelWidth = min(max(proxy.size.width * 0.62, 195), 340)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        overlayPanel(width: panelWidth)
                    }
                }
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .trailing).combined(with: .opacity)
                )
            } else if hasAnyTelemetryEnabled {
                trailingGrabTab
            }
        }
        .clipped()
        .animation(slideAnimation, value: isInfoExpanded)
    }

    private func overlayPanel(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Camera Info")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.3)
                Spacer(minLength: 4)
                Button {
                    withAnimation(slideAnimation) {
                        isInfoExpanded = false
                    }
                } label: {
                    Image(systemName: "chevron.right.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(isDimmed ? 0.45 : 0.78))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Slide camera info away for \(cameraNickname)")
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 0.75)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 7) {
                    if hasAnyTelemetryEnabled {
                        infoContent()
                    } else {
                        Text("All telemetry hidden in Preferences.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.black.opacity(isDimmed ? 0.88 : 0.80))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.white.opacity(isDimmed ? 0.10 : 0.18))
                .frame(width: 1)
        }
        .offset(x: max(0, dragOffsetX))
        .gesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    if value.translation.width > 0 {
                        dragOffsetX = value.translation.width
                    }
                }
                .onEnded { value in
                    let shouldDismiss = value.translation.width > 40 || value.predictedEndTranslation.width > 90
                    withAnimation(slideAnimation) {
                        dragOffsetX = 0
                        if shouldDismiss {
                            isInfoExpanded = false
                        }
                    }
                }
        )
    }

    private var trailingGrabTab: some View {
        Button {
            withAnimation(slideAnimation) {
                isInfoExpanded = true
            }
        } label: {
            VStack(spacing: 3) {
                Capsule()
                    .fill(Color.white.opacity(isDimmed ? 0.32 : 0.60))
                    .frame(width: 3, height: 18)
                Image(systemName: "chevron.left")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.white.opacity(isDimmed ? 0.42 : 0.82))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(
                Color.black.opacity(isDimmed ? 0.50 : 0.62),
                in: UnevenRoundedRectangle(
                    topLeadingRadius: 8,
                    bottomLeadingRadius: 8,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0,
                    style: .continuous
                )
            )
            .overlay(
                UnevenRoundedRectangle(
                    topLeadingRadius: 8,
                    bottomLeadingRadius: 8,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0,
                    style: .continuous
                )
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
            )
            .frame(minWidth: 36, minHeight: 56, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .gesture(
            DragGesture(minimumDistance: 14)
                .onEnded { value in
                    if value.translation.width < -24 || value.predictedEndTranslation.width < -60 {
                        withAnimation(slideAnimation) {
                            isInfoExpanded = true
                        }
                    }
                }
        )
        .accessibilityLabel("Show camera info overlay for \(cameraNickname)")
    }
}
