import SwiftUI

@main
struct MulticamApp: App {
    var body: some Scene {
        WindowGroup {
            SkeletonView(role: .default(isPad: UIDevice.current.userInterfaceIdiom == .pad))
        }
    }
}
