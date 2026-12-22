import Insta360Apple
import Insta360Protocol
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
#if os(iOS)
import OpenCineDJIApple
#endif

/// One OpenCine module this build links, with evidence that its code is reachable at run time.
public struct LinkedModule: Sendable, Hashable, Identifiable {
    public var name: String
    /// A value computed by calling into the module. Empty means the probe failed.
    public var evidence: String
    public var ok: Bool

    public var id: String { name }
}

/// OpenCineDJIApple is guarded by `os(iOS)`, matching its `.when(platforms: [.iOS])` condition in
/// Package.swift, so the macOS test host never references a module it does not link.
///
/// Smoke probes for the linked OpenCine products. Each probe touches a real public symbol, so a
/// product that is missing, renamed at a new pin or not linked fails to compile here rather than
/// later in a driver. This is skeleton scaffolding; it is replaced once real drivers exist.
public enum LinkedModules {
    public static func probe() -> [LinkedModule] {
        var modules: [LinkedModule] = []

        let instant = MonotonicInstant.now()
        modules.append(LinkedModule(
            name: "OpenCineCore",
            evidence: "monotonic clock running (\(instant >= .zero ? "≥ 0" : "< 0"))",
            ok: instant >= .zero
        ))

        let group = MulticamGroup()
        modules.append(LinkedModule(
            name: "OpenCineMulticam",
            evidence: "empty group: \(group.entries.count) entries",
            ok: group.entries.isEmpty && group.stage == nil
        ))

        let service = BleConstants.serviceFFF0
        modules.append(LinkedModule(
            name: "OpenCineDJI",
            evidence: "DJI BLE service \(service.prefix(8))",
            ok: service.count == 36 && BleConstants.isDjiCompanyId(0x08AA)
        ))

        let lunaService = LunaProtocol.bluetoothServiceUUID
        let lunaPort = LunaProtocol.defaultPort
        let keepAliveSeconds = LunaProtocol.stationKeepAliveInterval.components.seconds
        modules.append(LinkedModule(
            name: "Insta360Protocol",
            evidence: "Luna BLE \(lunaService.prefix(8)) TCP \(lunaPort) keepalive \(keepAliveSeconds)s",
            ok: lunaService.contains("BE80")
                && lunaPort == 6666
                && LunaProtocol.stationKeepAliveInterval == .seconds(30)
                && LunaModel.supported.contains(.ultra)
                && LunaModel.supported.contains(.pro)
        ))

        let lunaBackendType = String(describing: LunaCameraBackend.self)
        modules.append(LinkedModule(
            name: "Insta360Apple",
            evidence: "\(lunaBackendType) available",
            ok: lunaBackendType == "LunaCameraBackend"
        ))

        #if os(iOS)
        let hostType = String(describing: DjiAppleTransportHost.self)
        modules.append(LinkedModule(
            name: "OpenCineDJIApple",
            evidence: "\(hostType) available",
            ok: hostType == "DjiAppleTransportHost"
        ))
        #endif

        return modules
    }

    /// Modules that must be linked on the current platform. On iOS that includes the DJI
    /// transport; on macOS it is excluded by `Package.swift`, so it is not required there.
    public static var requiredNames: [String] {
        var names = [
            "OpenCineCore",
            "OpenCineMulticam",
            "OpenCineDJI",
            "Insta360Protocol",
            "Insta360Apple",
        ]
        #if os(iOS)
        names.append("OpenCineDJIApple")
        #endif
        return names
    }
}
