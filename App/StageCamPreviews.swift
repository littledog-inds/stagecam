#if DEBUG
import StageCamKit
import SwiftUI

// Baseline SwiftUI `#Preview` canvases for StageCam's primary console views.
// Compiled exclusively in DEBUG builds using `ScreenshotDemoBootstrap` so zero demo code ships
// in Release binaries and Xcode Previews connect deterministic demo cameras with live telemetry.

private struct DemoPreviewHost<Content: View>: View {
    @State private var store: StageControllerStore
    private let populate: @MainActor () async -> Void
    private let content: (StageControllerStore) -> Content

    init(
        scene: ScreenshotDemoScene,
        @ViewBuilder content: @escaping (StageControllerStore) -> Content
    ) {
        let (demoStore, demoPopulate) = ScreenshotDemoBootstrap.makeStore(scene: scene)
        _store = State(initialValue: demoStore)
        self.populate = demoPopulate
        self.content = content
    }

    var body: some View {
        content(store)
            .task {
                await populate()
            }
    }
}

#Preview("Controller — Ready") {
    DemoPreviewHost(scene: .ready) { store in
        ControllerView(store: store, demoMode: true)
    }
}

#Preview("Controller — Recording") {
    DemoPreviewHost(scene: .recording) { store in
        ControllerView(store: store, demoMode: true)
    }
}

#Preview("Woodstock Mosaic") {
    DemoPreviewHost(scene: .woodstock) { store in
        WoodstockMosaicView(store: store, demoMode: true)
    }
}

#Preview("Activity Log") {
    DemoPreviewHost(scene: .recording) { store in
        NavigationStack {
            ActivityLogView(store: store)
        }
        .preferredColorScheme(.dark)
    }
}

#Preview("Preferences") {
    DemoPreviewHost(scene: .preferences) { store in
        PreferencesView(store: store, onOpenShowNetwork: {})
    }
}

#Preview("About") {
    DemoPreviewHost(scene: .ready) { store in
        AboutView(info: StageCamAboutInfo.current(firmwareCatalogDate: store.firmwareCatalog.catalogDate))
    }
}
#endif
