import MulticamKit
import SwiftUI
import UIKit

@main
struct MulticamApp: App {
    private let role: DeviceRole
    @State private var controllerStore: StageControllerStore?

    init() {
        let resolved = DeviceRole.default(isPad: UIDevice.current.userInterfaceIdiom == .pad)
        self.role = resolved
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
                    ControllerView(store: controllerStore)
                }
            case .camera:
                SkeletonView(role: .camera)
            }
        }
    }
}
