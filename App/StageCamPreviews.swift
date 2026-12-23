#if DEBUG
import StageCamKit
import SwiftUI

// Baseline SwiftUI `#Preview` canvases for StageCam's primary console views.
// Compiled exclusively in DEBUG builds using `ScreenshotDemoBootstrap` so zero demo code ships
// in Release binaries and Xcode Previews work without physical cameras or Wi-Fi hardware.

#Preview("Controller — Ready") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .ready)
    ControllerView(store: store, demoMode: true)
}

#Preview("Controller — Recording") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .recording)
    ControllerView(store: store, demoMode: true)
}

#Preview("Woodstock Mosaic") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .woodstock)
    WoodstockMosaicView(store: store, demoMode: true)
}

#Preview("Activity Log") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .recording)
    NavigationStack {
        ActivityLogView(store: store)
    }
    .preferredColorScheme(.dark)
}

#Preview("Preferences") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .preferences)
    PreferencesView(store: store, onOpenShowNetwork: {})
}

#Preview("About") {
    let (store, _) = ScreenshotDemoBootstrap.makeStore(scene: .ready)
    AboutView(info: StageCamAboutInfo.current(firmwareCatalogDate: store.firmwareCatalog.catalogDate))
}
#endif
