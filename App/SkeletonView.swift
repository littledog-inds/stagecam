import MulticamKit
import SwiftUI

/// Chunk 1 placeholder: shows the device role, the OpenCine pin and the linked-module probes.
/// Replaced by the real controller and camera screens in later chunks.
struct SkeletonView: View {
    let role: DeviceRole
    @State private var modules: [LinkedModule] = []

    init(role: DeviceRole) {
        self.role = role
    }

    var body: some View {
        NavigationStack {
            List {
                Section("This device") {
                    LabeledContent("Role", value: role.title)
                    Text(role.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Section("OpenCine") {
                    LabeledContent("Pinned commit") {
                        Text(OpenCinePin.shortRevision).monospaced()
                    }
                    ForEach(modules) { module in
                        Label {
                            VStack(alignment: .leading) {
                                Text(module.name)
                                Text(module.evidence)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: module.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(module.ok ? .green : .red)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(module.name), \(module.ok ? "OK" : "failed")")
                    }
                }
            }
            .navigationTitle("Multicam")
        }
        .task { modules = LinkedModules.probe() }
    }
}

#Preview("iPad") { SkeletonView(role: .controller) }
#Preview("iPhone") { SkeletonView(role: .camera) }
