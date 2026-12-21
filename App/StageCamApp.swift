import StageCamKit
import SwiftUI
import UIKit

@main
struct StageCamApp: App {
    private let role: DeviceRole
    @State private var controllerStore: StageControllerStore?
    #if DEBUG
    private let demoScene: ScreenshotDemoScene?
    private let demoPopulate: (@MainActor () async -> Void)?
    #endif

    init() {
        let resolved = DeviceRole.default(isPad: UIDevice.current.userInterfaceIdiom == .pad)
        self.role = resolved
        #if DEBUG
        if resolved == .controller, let scene = ScreenshotDemoScene.fromProcessArguments() {
            let (demoStore, populate) = ScreenshotDemoBootstrap.makeStore(scene: scene)
            self.demoScene = scene
            self.demoPopulate = populate
            _controllerStore = State(initialValue: demoStore)
            return
        }
        self.demoScene = nil
        self.demoPopulate = nil
        #endif
        if resolved == .controller {
            _controllerStore = State(
                initialValue: StageControllerStore(transport: DJIAppleStationTransport())
            )
        } else {
            _controllerStore = State(initialValue: nil)
        }
    }

    var body: some Scene {
        WindowGroup {
            switch role {
            case .controller:
                if let controllerStore {
                    #if DEBUG
                    ControllerView(
                        store: controllerStore,
                        initiallyPresentPreferences: demoScene == .preferences
                    )
                    .task {
                        await demoPopulate?()
                    }
                    #else
                    ControllerView(store: controllerStore)
                    #endif
                }
            case .camera:
                SkeletonView(role: .camera)
            }
        }
    }
}
