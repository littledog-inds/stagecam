import Foundation

/// What this device does at a show. One universal app: the iPad is the controller (hub) and an
/// iPhone runs in camera mode (design doc, "App type" decision).
public enum DeviceRole: String, Codable, Hashable, Sendable, CaseIterable {
    case controller
    case camera

    /// The default role for a device. `isPad` comes from the app shell (UIKit idiom), so this
    /// package stays free of UIKit.
    public static func `default`(isPad: Bool) -> DeviceRole {
        isPad ? .controller : .camera
    }

    public var title: String {
        switch self {
        case .controller: "Controller"
        case .camera: "Camera Node"
        }
    }

    public var summary: String {
        switch self {
        case .controller: "Runs the show: start and stop every camera, status and the sync chirp."
        case .camera: "Records locally in fragmented QuickTime format and joins the show LAN as a controllable angle."
        }
    }
}

/// Operator role override stored in Preferences (`Auto`, `Controller`, `Camera Node`).
public enum DeviceRoleOverride: String, Codable, Hashable, Sendable, CaseIterable {
    case auto
    case controller
    case camera

    public func resolve(isPad: Bool) -> DeviceRole {
        switch self {
        case .auto: DeviceRole.default(isPad: isPad)
        case .controller: .controller
        case .camera: .camera
        }
    }

    public var title: String {
        switch self {
        case .auto: "Auto"
        case .controller: "Controller"
        case .camera: "Camera Node"
        }
    }

    public var subtitle: String {
        switch self {
        case .auto: "Controller on iPad, Camera Node on iPhone"
        case .controller: "Always run as show controller"
        case .camera: "Always run as a LAN-controlled camera node"
        }
    }
}

/// Lightweight persistence seam for the local device role override so both Controller mode and
/// Camera Node mode read and update the same setting immediately on launch.
public enum DeviceRoleOverrideStore {
    public static let defaultsKey = "com.littledoginds.stagecam.deviceRoleOverride"

    public static func load(defaults: UserDefaults = .standard) -> DeviceRoleOverride {
        guard let raw = defaults.string(forKey: defaultsKey),
              let parsed = DeviceRoleOverride(rawValue: raw)
        else {
            return .auto
        }
        return parsed
    }

    public static func save(_ override: DeviceRoleOverride, defaults: UserDefaults = .standard) {
        defaults.set(override.rawValue, forKey: defaultsKey)
    }
}
