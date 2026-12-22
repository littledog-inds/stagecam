import Foundation

/// Input snapshot for evaluating whether the iPad's active Wi-Fi subnet matches the show kit.
public struct SubnetCameraHost: Equatable, Hashable, Sendable {
    public let lastKnownHost: String?
    public let isConnected: Bool

    public init(lastKnownHost: String?, isConnected: Bool) {
        self.lastKnownHost = lastKnownHost
        self.isConnected = isConnected
    }
}

/// Advisory diagnosis comparing the controller's local IPv4 `/24` subnet with saved show cameras.
/// Always advisory — never blocks intentional migration to a different router or subnet.
public enum ShowSubnetAudit: Equatable, Hashable, Sendable {
    /// Controller has no active IPv4 Wi-Fi address.
    case noLocalWiFi
    /// Local IP matches at least one saved camera's `/24` subnet, a camera is already connected,
    /// or no saved camera hosts exist yet.
    case ok
    /// Controller is on a different IPv4 `/24` subnet than all saved cameras (for example, iPadOS
    /// fell back to home Wi-Fi after a portable show router powered off).
    case subnetMismatch(localIP: String, localPrefix: String, expectedPrefix: String)

    public static func evaluate(
        localStationIP: String?,
        cameras: [SubnetCameraHost]
    ) -> ShowSubnetAudit {
        guard let rawIP = localStationIP?.trimmingCharacters(in: .whitespacesAndNewlines),
              let localPrefix = ipv4Slash24Prefix(rawIP)
        else {
            return .noLocalWiFi
        }

        if cameras.contains(where: \.isConnected) {
            return .ok
        }

        var prefixCounts: [String: Int] = [:]
        for cam in cameras {
            if let host = cam.lastKnownHost, let prefix = ipv4Slash24Prefix(host) {
                prefixCounts[prefix, default: 0] += 1
            }
        }
        guard !prefixCounts.isEmpty else {
            return .ok
        }
        if prefixCounts[localPrefix] != nil {
            return .ok
        }

        let expectedPrefix = prefixCounts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }?.key ?? ""
        return .subnetMismatch(localIP: rawIP, localPrefix: localPrefix, expectedPrefix: expectedPrefix)
    }

    public var isMismatch: Bool {
        if case .subnetMismatch = self { return true }
        return false
    }

    /// Actionable operator message naming the current iPad IP, expected show subnet, and SSID.
    public func warningMessage(showSSID: String) -> String? {
        guard case .subnetMismatch(let localIP, _, let expectedPrefix) = self else { return nil }
        let trimmedSSID = showSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = trimmedSSID.isEmpty ? "your show Wi-Fi" : trimmedSSID
        return "iPad is on \(localIP), while cameras last connected on \(expectedPrefix).x. Check iPad Settings > Wi-Fi and join \(targetName)."
    }

    /// Returns the `a.b.c` `/24` prefix for a strict dotted-quad IPv4 address, or `nil` if invalid.
    public static func ipv4Slash24Prefix(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else { return nil }
            if part.count > 1 && part.first == "0" { return nil }
            guard let value = Int(part), (0...255).contains(value) else { return nil }
            octets.append(value)
        }
        return "\(octets[0]).\(octets[1]).\(octets[2])"
    }
}
