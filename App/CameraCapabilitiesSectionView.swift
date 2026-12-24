import StageCamKit
import SwiftUI

/// Compact, read-only Capabilities summary backed strictly by `CameraFeatureProfile`
/// (zero model-name branching). Designed for dark-auditorium inspection inside
/// `CameraInspectorView`, `OwnedUnitDetailView`, and `EditCameraSheet`.
struct CameraCapabilitiesSectionView: View {
    let profile: CameraFeatureProfile
    @State private var expandedSectionIDs: Set<String> = ["lens-zoom"]

    private var sourcesSummary: String {
        CameraFeatureProfileSource.allCases
            .filter { profile.sources.contains($0) }
            .map(\.displayName)
            .joined(separator: " · ")
    }

    private var firmwareSummary: String {
        if let fw = profile.effectiveFirmware {
            return "\(fw) (\(profile.firmwareSource.displayName))"
        }
        return "Unknown"
    }

    var body: some View {
        Section {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Resolved Firmware")
                        .font(.caption.weight(.semibold))
                    Text(firmwareSummary)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !sourcesSummary.isEmpty {
                    Text(sourcesSummary)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(ConsolePalette.steelHighlight)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ConsolePalette.steelInteractive.opacity(0.18), in: Capsule())
                }
            }

            if let note = profile.lensAndZoom.activeRestrictionSummary {
                HStack(spacing: 6) {
                    Image(systemName: profile.lensAndZoom.writeBlockReason != nil ? "lock.fill" : "info.circle")
                        .font(.caption2)
                        .foregroundStyle(ConsolePalette.amberText)
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(profile.capabilitySections) { section in
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { expandedSectionIDs.contains(section.id) },
                        set: { isExpanded in
                            if isExpanded {
                                expandedSectionIDs.insert(section.id)
                            } else {
                                expandedSectionIDs.remove(section.id)
                            }
                        }
                    )
                ) {
                    ForEach(section.rows) { row in
                        capabilityRow(row)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: section.systemImage)
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.steelHighlight)
                            .frame(width: 18)
                        Text(section.title)
                            .font(.subheadline.weight(.medium))
                            .consoleTailTruncatingLabel()
                        Spacer(minLength: 6)
                        let activeCount = section.rows.filter(\.state.isInteractive).count
                        Text("\(activeCount)/\(section.rows.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .consoleSingleLinePill()
                    }
                }
            }
        } header: {
            Text("Capabilities")
        } footer: {
            Text("Derived from catalog defaults, driver capability profiles, and live runtime probes.")
        }
    }

    private func capabilityRow(_ row: CameraCapabilityRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .consoleTailTruncatingLabel()
                Spacer(minLength: 6)
                stateBadge(row.state)
            }
            if let value = row.value, !value.isEmpty {
                Text(value)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let detail = row.state.detailText, !detail.isEmpty, detail != row.value {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func stateBadge(_ state: CameraFeatureState) -> some View {
        let tint: Color = switch state {
        case .supported:
            ConsolePalette.emeraldText
        case .readOnly:
            ConsolePalette.steelHighlight
        case .unverified, .modeLimited, .firmwareRequired:
            ConsolePalette.amberText
        case .unsupported:
            .secondary
        }
        return Text(state.badgeLabel)
            .consoleMicroBadgeFont(.bold)
            .consoleSingleLinePill()
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
    }
}
