/// What this device does at a show. One universal app: the iPad is the controller (hub) and an
/// iPhone runs in camera mode (design doc, "App type" decision).
public enum DeviceRole: String, Sendable, CaseIterable {
    case controller
    case camera

    /// The default role for a device. `isPad` comes from the app shell (UIKit idiom), so this
    /// package stays free of UIKit. A later chunk may let the user override it.
    public static func `default`(isPad: Bool) -> DeviceRole {
        isPad ? .controller : .camera
    }

    public var title: String {
        switch self {
        case .controller: "Controller"
        case .camera: "Camera"
        }
    }

    public var summary: String {
        switch self {
        case .controller: "Runs the show: start and stop every camera, status and the sync chirp."
        case .camera: "Records as one camera in the group, found by the controller on the show network."
        }
    }
}
