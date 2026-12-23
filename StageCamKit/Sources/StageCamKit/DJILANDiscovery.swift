import Foundation
import OpenCineCore
import OpenCineDJI
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Interface Enumeration & Selection (P1-03)

/// Raw IPv4 interface attributes captured atomically from a single `getifaddrs` snapshot.
public struct DJILANInterfaceSnapshot: Equatable, Hashable, Sendable {
    public let name: String
    public let ipv4: String
    public let netmask: String
    public let isUp: Bool
    public let isRunning: Bool
    public let isLoopback: Bool
    public let carriesDefaultRoute: Bool

    public init(
        name: String,
        ipv4: String,
        netmask: String,
        isUp: Bool,
        isRunning: Bool = true,
        isLoopback: Bool = false,
        carriesDefaultRoute: Bool = false
    ) {
        self.name = name
        self.ipv4 = ipv4
        self.netmask = netmask
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.carriesDefaultRoute = carriesDefaultRoute
    }
}

/// An active private-LAN IPv4 route paired atomically with its interface name and netmask.
public struct DJILANRoute: Equatable, Hashable, Sendable {
    public let interfaceName: String
    public let ipv4: String
    public let netmask: String
    public let carriesDefaultRoute: Bool

    public init(
        interfaceName: String,
        ipv4: String,
        netmask: String,
        carriesDefaultRoute: Bool = false
    ) {
        self.interfaceName = interfaceName
        self.ipv4 = ipv4
        self.netmask = netmask
        self.carriesDefaultRoute = carriesDefaultRoute
    }

    /// Number of leading 1-bits in a valid contiguous IPv4 netmask, or `0` if invalid.
    public var prefixLength: Int {
        guard let mask = DJILANInterfacePicker.parseContiguousNetmask(netmask) else { return 0 }
        return mask.nonzeroBitCount
    }

    /// Canonical CIDR key for this route's subnet (e.g. `"192.168.8.0/24"`).
    public var subnetKey: String {
        guard let ip = DJILANInterfacePicker.parseIPv4(ipv4),
              let mask = DJILANInterfacePicker.parseContiguousNetmask(netmask)
        else {
            return "\(ipv4)/\(netmask)"
        }
        let network = ip & mask
        return "\(DJILANInterfacePicker.formatIPv4(network))/\(mask.nonzeroBitCount)"
    }

    /// Returns `true` when `host` is a valid unicast IPv4 address within this route's subnet.
    public func contains(host: String) -> Bool {
        guard StationSubnet.validAddress(host),
              let localIP = DJILANInterfacePicker.parseIPv4(ipv4),
              let mask = DJILANInterfacePicker.parseContiguousNetmask(netmask),
              let targetIP = DJILANInterfacePicker.parseIPv4(host)
        else {
            return false
        }
        return (localIP & mask) == (targetIP & mask)
    }

    /// Bounded host list for this subnet, delegating directly to OpenCine's `MulticamDiscovery.hosts`.
    /// Returns `nil` for subnets wider than `/22` (> 1,022 hosts), narrower than `/30`, or invalid masks.
    public func sweepHosts(excluding: Set<String> = []) -> [String]? {
        MulticamDiscovery.hosts(address: ipv4, mask: netmask, excluding: excluding)
    }
}

/// Selects active local-LAN IPv4 routes on iPad/macOS (`en0` Wi-Fi preferred when up, plus
/// `en*` USB-C Ethernet adapters) while strictly excluding loopback, cellular (`pdp_ip*`),
/// VPN tunnels (`utun*`, `ipsec*`), and Apple peer-to-peer/bridge links (`awdl*`, `llw*`, etc.).
public enum DJILANInterfacePicker {
    /// Interface name prefixes that never carry a show router LAN path.
    public static let excludedPrefixes: [String] = [
        "lo", "pdp_ip", "utun", "ipsec", "awdl", "llw", "bridge", "anpi", "ap", "gif", "stf", "ppp", "rmnet", "xhc"
    ]

    /// Returns `true` for standard Apple Wi-Fi / Ethernet interface names (`en0`, `en1`, `en2`, ...).
    public static func isStationInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        for prefix in excludedPrefixes where lower.hasPrefix(prefix) {
            return false
        }
        guard lower.hasPrefix("en"), lower.count > 2 else { return false }
        let suffix = lower.dropFirst(2)
        return suffix.allSatisfy(\.isASCII) && suffix.allSatisfy(\.isNumber)
    }

    /// Filters and prioritizes active local-LAN station routes from one atomic snapshot.
    /// Ordering: `en0` (Wi-Fi) first when up, then default-route `en*`, then ascending `en` index.
    ///
    /// - Parameter requirePrivateRFC1918: Pass `true` (default) for automatic subnet discovery so
    ///   StageCam never sweeps public IP ranges. Pass `false` for direct/manual IP routing so an
    ///   iPad on a non-RFC 1918 studio VLAN or CGNAT (`100.64/10`) can still reach an explicit
    ///   camera IP while still excluding loopback, link-local (`169.254/16`), cellular, VPN, and
    ///   peer-to-peer links.
    public static func selectStationRoutes(
        from snapshots: [DJILANInterfaceSnapshot],
        requirePrivateRFC1918: Bool = true
    ) -> [DJILANRoute] {
        var seen: Set<DJILANRoute> = []
        var candidates: [DJILANRoute] = []

        for item in snapshots {
            guard item.isUp, item.isRunning, !item.isLoopback else { continue }
            guard isStationInterfaceName(item.name) else { continue }
            guard StationSubnet.validAddress(item.ipv4),
                  let ip = parseIPv4(item.ipv4),
                  !isLinkLocal(ip),
                  (!requirePrivateRFC1918 || isPrivateRFC1918(ip)),
                  let mask = parseContiguousNetmask(item.netmask),
                  mask != 0,
                  mask != UInt32.max
            else {
                continue
            }

            let route = DJILANRoute(
                interfaceName: item.name,
                ipv4: item.ipv4,
                netmask: item.netmask,
                carriesDefaultRoute: item.carriesDefaultRoute
            )
            if seen.insert(route).inserted {
                candidates.append(route)
            }
        }

        return candidates.sorted { lhs, rhs in
            let lhsIsEn0 = lhs.interfaceName == "en0"
            let rhsIsEn0 = rhs.interfaceName == "en0"
            if lhsIsEn0 != rhsIsEn0 { return lhsIsEn0 }
            if lhs.carriesDefaultRoute != rhs.carriesDefaultRoute {
                return lhs.carriesDefaultRoute
            }
            let lhsIndex = ethernetIndex(lhs.interfaceName)
            let rhsIndex = ethernetIndex(rhs.interfaceName)
            if lhsIndex != rhsIndex { return lhsIndex < rhsIndex }
            if lhs.interfaceName != rhs.interfaceName { return lhs.interfaceName < rhs.interfaceName }
            return lhs.ipv4 < rhs.ipv4
        }
    }

    /// Primary active station route (`en0` when up, otherwise first active USB-C Ethernet `en*`).
    public static func primaryRoute(from snapshots: [DJILANInterfaceSnapshot]) -> DJILANRoute? {
        selectStationRoutes(from: snapshots).first
    }

    /// Returns the most specific active route whose subnet holds `host`, breaking ties by route priority.
    public static func route(reaching host: String, in routes: [DJILANRoute]) -> DJILANRoute? {
        var best: DJILANRoute?
        for route in routes where route.contains(host: host) {
            if let current = best {
                if route.prefixLength > current.prefixLength {
                    best = route
                }
            } else {
                best = route
            }
        }
        return best
    }

    /// Deduplicates routes sharing the same subnet CIDR key while preserving priority order so
    /// dual-homed `en0` + USB-C Ethernet on the same router never double-sweeps the same hosts.
    public static func deduplicatedSweepRoutes(from routes: [DJILANRoute]) -> [DJILANRoute] {
        var seenSubnets: Set<String> = []
        var unique: [DJILANRoute] = []
        for route in routes {
            if seenSubnets.insert(route.subnetKey).inserted {
                unique.append(route)
            }
        }
        return unique
    }

    /// RFC 1918 private IPv4 check (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`).
    public static func isPrivateRFC1918(_ ipv4: UInt32) -> Bool {
        (ipv4 >> 24) == 10
            || (ipv4 >> 20) == 0xAC1
            || (ipv4 >> 16) == 0xC0A8
    }

    /// RFC 3927 IPv4 link-local check (`169.254.0.0/16`).
    public static func isLinkLocal(_ ipv4: UInt32) -> Bool {
        (ipv4 >> 16) == 0xA9FE
    }

    /// Strict dotted-quad IPv4 parser (rejects leading zeros, non-ASCII digits, or out-of-range octets).
    public static func parseIPv4(_ raw: String) -> UInt32? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber)
            else { return nil }
            if part.count > 1 && part.first == "0" { return nil }
            guard let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    /// Parses a dotted-quad IPv4 netmask and verifies all 1-bits are contiguous from the MSB.
    public static func parseContiguousNetmask(_ raw: String) -> UInt32? {
        guard let mask = parseIPv4(raw) else { return nil }
        let hostBits = ~mask
        guard (hostBits & (hostBits &+ 1)) == 0 else { return nil }
        return mask
    }

    public static func formatIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    private static func ethernetIndex(_ name: String) -> Int {
        guard name.count > 2, let value = Int(name.dropFirst(2)) else { return Int.max }
        return value
    }

    #if canImport(Darwin)
    /// Reads all IPv4 interfaces atomically from a single `getifaddrs` snapshot so each
    /// `(interfaceName, ipv4, netmask)` tuple always comes from the same interface record.
    public static func currentInterfaceSnapshots() -> [DJILANInterfaceSnapshot] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        let defaultIP = defaultRouteIPv4()
        var result: [DJILANInterfaceSnapshot] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let addrPtr = item.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  let maskPtr = item.pointee.ifa_netmask
            else {
                continue
            }
            guard let ipv4 = extractIPv4(from: addrPtr),
                  let netmask = extractNetmaskIPv4(from: maskPtr)
            else {
                continue
            }
            let flags = Int32(item.pointee.ifa_flags)
            let name = String(cString: item.pointee.ifa_name)
            result.append(
                DJILANInterfaceSnapshot(
                    name: name,
                    ipv4: ipv4,
                    netmask: netmask,
                    isUp: (flags & IFF_UP) != 0,
                    isRunning: (flags & IFF_RUNNING) != 0,
                    isLoopback: (flags & IFF_LOOPBACK) != 0,
                    carriesDefaultRoute: ipv4 == defaultIP
                )
            )
        }
        return result
    }

    /// Convenience helper returning prioritized active private-LAN station routes for automatic
    /// discovery from one atomic `getifaddrs` snapshot.
    public static func currentStationRoutes() -> [DJILANRoute] {
        selectStationRoutes(from: currentInterfaceSnapshots(), requirePrivateRFC1918: true)
    }

    /// Active `en*` routes eligible for direct/manual IP connections (prefers RFC 1918 private
    /// routes first, then allows non-RFC 1918 unicast studio VLANs while still excluding loopback,
    /// link-local, cellular, VPN, and peer-to-peer links).
    public static func currentDirectRoutes() -> [DJILANRoute] {
        let snapshots = currentInterfaceSnapshots()
        let privateRoutes = selectStationRoutes(from: snapshots, requirePrivateRFC1918: true)
        let allRoutes = selectStationRoutes(from: snapshots, requirePrivateRFC1918: false)
        var seen = Set(privateRoutes)
        var combined = privateRoutes
        for route in allRoutes where seen.insert(route).inserted {
            combined.append(route)
        }
        return combined
    }

    private static func extractIPv4(from sockaddrPtr: UnsafeMutablePointer<sockaddr>) -> String? {
        let length = Int(sockaddrPtr.pointee.sa_len)
        guard length >= MemoryLayout<sockaddr_in>.size else { return nil }
        var sin = sockaddr_in()
        memcpy(&sin, sockaddrPtr, MemoryLayout<sockaddr_in>.size)
        return formatIPv4(UInt32(bigEndian: sin.sin_addr.s_addr))
    }

    /// Safely copies Darwin's potentially truncated `ifa_netmask` `sockaddr` into a zero-padded
    /// `sockaddr_in` so short netmasks (omitting trailing zero octets) never read out of bounds.
    private static func extractNetmaskIPv4(from sockaddrPtr: UnsafeMutablePointer<sockaddr>) -> String? {
        let family = sockaddrPtr.pointee.sa_family
        guard family == UInt8(AF_INET) || family == UInt8(AF_UNSPEC) else { return nil }
        let rawLen = Int(sockaddrPtr.pointee.sa_len)
        guard rawLen > 0 else { return nil }
        var sin = sockaddr_in()
        let copyLen = min(rawLen, MemoryLayout<sockaddr_in>.size)
        memcpy(&sin, sockaddrPtr, copyLen)
        return formatIPv4(UInt32(bigEndian: sin.sin_addr.s_addr))
    }

    private static func defaultRouteIPv4() -> String? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(53).bigEndian
        guard inet_pton(AF_INET, "192.0.2.1", &remote.sin_addr) == 1 else { return nil }
        let connected = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else { return nil }
        return formatIPv4(UInt32(bigEndian: local.sin_addr.s_addr))
    }
    #endif
}

// MARK: - Structured Probe Diagnostics & Failure Histogram (P1-01)

/// Structured outcome for a single TCP `7001` LAN probe — never silently collapsed to `Bool`.
public enum DJILANProbeOutcome: String, CaseIterable, Equatable, Hashable, Sendable {
    case ready
    case refused
    case timeout
    case waitingLocalNetworkDenied
    case waitingOther
    case failedOther
    case cancelled

    public var isReady: Bool { self == .ready }
    public var isLocalNetworkDenied: Bool { self == .waitingLocalNetworkDenied }
}

/// Platform-neutral error/path facts extracted from `NWConnection` state callbacks so
/// classification logic is 100% unit-testable on macOS without requiring iOS `Network` stubs.
public struct DJILANProbeErrorFacts: Equatable, Hashable, Sendable {
    public let posixCode: Int32?
    public let dnsCode: Int32?
    public let pathLocalNetworkDenied: Bool

    public init(
        posixCode: Int32? = nil,
        dnsCode: Int32? = nil,
        pathLocalNetworkDenied: Bool = false
    ) {
        self.posixCode = posixCode
        self.dnsCode = dnsCode
        self.pathLocalNetworkDenied = pathLocalNetworkDenied
    }
}

/// Classifies TCP `7001` probe failures, `.waiting` transitions, and timeouts using OpenCine's
/// `CameraNetworkPermissionPolicy` plus POSIX error codes.
public enum DJILANProbeClassifier {
    public static let localNetworkDeniedDNSCode: Int32 = -65570

    /// Classifies a terminal `.failed(error)` transition.
    public static func classifyFailure(_ facts: DJILANProbeErrorFacts) -> DJILANProbeOutcome {
        if CameraNetworkPermissionPolicy.isLocalNetworkDenied(
            dnsErrorCode: facts.dnsCode,
            pathDenied: facts.pathLocalNetworkDenied
        ) {
            return .waitingLocalNetworkDenied
        }
        if let posix = facts.posixCode {
            if posix == POSIXErrorCode.ECONNREFUSED.rawValue {
                return .refused
            }
            if posix == POSIXErrorCode.ETIMEDOUT.rawValue {
                return .timeout
            }
            if posix == POSIXErrorCode.ECANCELED.rawValue {
                return .cancelled
            }
        }
        return .failedOther
    }

    /// Classifies a `.waiting(error)` transition.
    public static func classifyWaiting(_ facts: DJILANProbeErrorFacts) -> DJILANProbeOutcome {
        if CameraNetworkPermissionPolicy.isLocalNetworkDenied(
            dnsErrorCode: facts.dnsCode,
            pathDenied: facts.pathLocalNetworkDenied
        ) {
            return .waitingLocalNetworkDenied
        }
        return .waitingOther
    }

    /// Resolves final outcome when a probe's deadline expires before `.ready`/`.failed`/`.cancelled`.
    public static func classifyTimeout(
        observedWaiting: DJILANProbeOutcome?,
        pathLocalNetworkDenied: Bool
    ) -> DJILANProbeOutcome {
        if pathLocalNetworkDenied || observedWaiting == .waitingLocalNetworkDenied {
            return .waitingLocalNetworkDenied
        }
        if observedWaiting == .waitingOther {
            return .waitingOther
        }
        return .timeout
    }
}

/// Failure/success breakdown recorded per discovery pass.
public struct DJILANProbeHistogram: Equatable, Hashable, Sendable {
    public var ready: Int = 0
    public var refused: Int = 0
    public var timeout: Int = 0
    public var waitingLocalNetworkDenied: Int = 0
    public var waitingOther: Int = 0
    public var failedOther: Int = 0
    public var cancelled: Int = 0

    public init(
        ready: Int = 0,
        refused: Int = 0,
        timeout: Int = 0,
        waitingLocalNetworkDenied: Int = 0,
        waitingOther: Int = 0,
        failedOther: Int = 0,
        cancelled: Int = 0
    ) {
        self.ready = ready
        self.refused = refused
        self.timeout = timeout
        self.waitingLocalNetworkDenied = waitingLocalNetworkDenied
        self.waitingOther = waitingOther
        self.failedOther = failedOther
        self.cancelled = cancelled
    }

    public mutating func record(_ outcome: DJILANProbeOutcome) {
        switch outcome {
        case .ready: ready += 1
        case .refused: refused += 1
        case .timeout: timeout += 1
        case .waitingLocalNetworkDenied: waitingLocalNetworkDenied += 1
        case .waitingOther: waitingOther += 1
        case .failedOther: failedOther += 1
        case .cancelled: cancelled += 1
        }
    }

    public var total: Int {
        ready + refused + timeout + waitingLocalNetworkDenied + waitingOther + failedOther + cancelled
    }

    public var hasLocalNetworkDenial: Bool {
        waitingLocalNetworkDenied > 0
    }

    public var summary: String {
        "ready=\(ready) refused=\(refused) timeout=\(timeout) waitingLocalNetworkDenied=\(waitingLocalNetworkDenied) waitingOther=\(waitingOther) failedOther=\(failedOther) cancelled=\(cancelled)"
    }
}

/// Which sweep stage produced a discovery pass report.
public enum DJILANDiscoveryPassKind: String, Equatable, Hashable, Sendable {
    case fast
    case lowConcurrencyRetry
}

/// Structured per-pass diagnostic record emitted to `SessionLogStore` / `host.journal`.
public struct DJILANDiscoveryPassReport: Equatable, Hashable, Sendable {
    public let passID: UInt64
    public let kind: DJILANDiscoveryPassKind
    public let interfaceName: String
    public let localAddress: String
    public let netmask: String
    public let attemptedHosts: Int
    public let elapsedMs: Int
    public let histogram: DJILANProbeHistogram
    public let candidateHosts: [String]
    public let localNetworkDenied: Bool

    public init(
        passID: UInt64,
        kind: DJILANDiscoveryPassKind,
        interfaceName: String,
        localAddress: String,
        netmask: String,
        attemptedHosts: Int,
        elapsedMs: Int,
        histogram: DJILANProbeHistogram,
        candidateHosts: [String],
        localNetworkDenied: Bool
    ) {
        self.passID = passID
        self.kind = kind
        self.interfaceName = interfaceName
        self.localAddress = localAddress
        self.netmask = netmask
        self.attemptedHosts = attemptedHosts
        self.elapsedMs = elapsedMs
        self.histogram = histogram
        self.candidateHosts = candidateHosts
        self.localNetworkDenied = localNetworkDenied
    }

    /// Single-line structured diagnostic entry (contains zero Wi-Fi passwords or identity hex).
    public var logLine: String {
        "lan-discovery: pass=\(passID) kind=\(kind.rawValue) iface=\(interfaceName) local=\(localAddress) mask=\(netmask) attempted=\(attemptedHosts) elapsedMs=\(elapsedMs) localNetworkDenied=\(localNetworkDenied) hits=\(candidateHosts.count) histogram={\(histogram.summary)}"
    }
}

// MARK: - Monotonic Discovery Budget (P1-10)

/// One monotonic deadline propagated across LAN discovery sweeps, datalink open, `07/07`
/// identity wait, and inter-pass retry sleep.
public struct DJILANDiscoveryBudget: Equatable, Hashable, Sendable {
    public let deadline: MonotonicInstant

    public init(deadline: MonotonicInstant) {
        self.deadline = deadline
    }

    public init(startingAt start: MonotonicInstant = MonotonicInstant.now(), duration: Duration) {
        self.deadline = start + duration
    }

    public func remaining(at now: MonotonicInstant = MonotonicInstant.now()) -> Duration {
        let delta = deadline - now
        return delta > .zero ? delta : .zero
    }

    public func isExpired(at now: MonotonicInstant = MonotonicInstant.now()) -> Bool {
        now >= deadline
    }

    public func clampedDuration(
        _ desired: Duration,
        at now: MonotonicInstant = MonotonicInstant.now()
    ) -> Duration? {
        let rem = remaining(at: now)
        guard rem > .zero else { return nil }
        return min(desired, rem)
    }

    /// Derives a bounded discovery sub-budget from an overall connect/commissioning deadline,
    /// reserving `reserveForIdentity` for subsequent datalink open + `07/07` verification so a
    /// slow retry pass on a `/23` or `/22` can never consume the entire window before identity
    /// verification runs. When remaining time is already <= `reserveForIdentity`, splits the
    /// remaining window in half so both discovery and identity verification retain time.
    public static func discoverySubBudget(
        from totalBudget: DJILANDiscoveryBudget?,
        reserveForIdentity: Duration = .seconds(6),
        maxDiscoveryDuration: Duration = .seconds(16),
        at now: MonotonicInstant = MonotonicInstant.now()
    ) -> DJILANDiscoveryBudget {
        guard let totalBudget else {
            return DJILANDiscoveryBudget(startingAt: now, duration: maxDiscoveryDuration)
        }
        let rem = totalBudget.remaining(at: now)
        guard rem > .zero else {
            return DJILANDiscoveryBudget(deadline: now)
        }
        let allowed: Duration
        if rem > reserveForIdentity {
            allowed = min(maxDiscoveryDuration, rem - reserveForIdentity)
        } else {
            allowed = min(maxDiscoveryDuration, rem / 2)
        }
        return DJILANDiscoveryBudget(startingAt: now, duration: max(.zero, allowed))
    }
}

// MARK: - Shared Subnet Sweep Coalescer & Lower-Concurrency Retry (P1-02)

/// Concurrency and timeout knobs for the fast sweep and 0-hit lower-concurrency retry pass.
public struct DJILANSweepPolicy: Equatable, Hashable, Sendable {
    public var fastBatchSize: Int
    public var fastProbeTimeout: Duration
    public var retryBatchSize: Int
    public var retryProbeTimeout: Duration
    public var enableLowConcurrencyRetry: Bool
    /// Overall cap applied when a caller invokes `discover(excluding:budget: nil)` so a silent
    /// `/23` or `/22` never stalls normal connects or reconnects for minutes.
    public var defaultDiscoveryBudget: Duration?

    public init(
        fastBatchSize: Int = 64,
        fastProbeTimeout: Duration = .milliseconds(800),
        retryBatchSize: Int = 16,
        retryProbeTimeout: Duration = .milliseconds(1500),
        enableLowConcurrencyRetry: Bool = true,
        defaultDiscoveryBudget: Duration? = .seconds(16)
    ) {
        self.fastBatchSize = max(1, fastBatchSize)
        self.fastProbeTimeout = fastProbeTimeout
        self.retryBatchSize = max(1, retryBatchSize)
        self.retryProbeTimeout = retryProbeTimeout
        self.enableLowConcurrencyRetry = enableLowConcurrencyRetry
        self.defaultDiscoveryBudget = defaultDiscoveryBudget
    }
}

/// Coalesces concurrent subnet sweeps (e.g., `Connect All` across 4+ cameras) into ONE in-flight
/// sweep per route set, runs a bounded lower-concurrency retry when the fast sweep finds 0
/// candidates without Local Network denial, preserves all port-7001 candidates without truncating
/// at 8, and emits structured pass reports.
@MainActor
public final class DJILANSharedSweeper {
    public typealias RouteProvider = @MainActor () -> [DJILANRoute]
    public typealias ProbeOperation = @Sendable (String, DJILANRoute, Duration) async -> DJILANProbeOutcome
    public typealias ReportHandler = @MainActor (DJILANDiscoveryPassReport) -> Void

    public struct SweepResult: Equatable, Sendable {
        public let candidates: [String]
        public let reports: [DJILANDiscoveryPassReport]

        public init(candidates: [String], reports: [DJILANDiscoveryPassReport]) {
            self.candidates = candidates
            self.reports = reports
        }
    }

    private struct PlannedRoute: Sendable {
        let route: DJILANRoute
        let hosts: [String]
    }

    @MainActor
    private final class InFlightSweep {
        let routeKey: String
        let excluded: Set<String>
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<SweepResult, Error>] = [:]
        var waiterBudgets: [UUID: DJILANDiscoveryBudget?] = [:]
        var waiterExclusions: [UUID: Set<String>] = [:]
        private var discoveredOrdered: [(orderKey: Int, host: String)] = []
        private var discoveredSet: Set<String> = []
        var completedReports: [DJILANDiscoveryPassReport] = []
        var localNetworkDenied = false
        var finished = false
        var finalResult: Result<SweepResult, Error>?

        init(routeKey: String, excluded: Set<String>) {
            self.routeKey = routeKey
            self.excluded = excluded
        }

        func recordCandidate(_ host: String, orderKey: Int) {
            guard discoveredSet.insert(host).inserted else { return }
            discoveredOrdered.append((orderKey: orderKey, host: host))
            discoveredOrdered.sort { $0.orderKey < $1.orderKey }
        }

        var discoveredCandidates: [String] {
            discoveredOrdered.map(\.host)
        }

        func partialSnapshot() -> SweepResult {
            SweepResult(candidates: discoveredCandidates, reports: completedReports)
        }

        /// Returns `true` when any active waiter (or the sweep as a whole if no waiter exclusions
        /// are recorded yet) has zero usable candidates after applying that waiter's exclusions.
        func needsRetryForAnyWaiter() -> Bool {
            if discoveredCandidates.isEmpty { return true }
            for (_, excl) in waiterExclusions {
                let hasUsable = discoveredCandidates.contains { !excl.contains($0) }
                if !hasUsable {
                    return true
                }
            }
            return false
        }

        /// Effective deadline for the shared sweep: `nil` if any active waiter is unbounded,
        /// otherwise the latest deadline across all active waiters so a shorter-budget caller
        /// never truncates a longer-budget concurrent caller.
        func effectiveBudget() -> DJILANDiscoveryBudget? {
            guard !waiterBudgets.isEmpty else { return nil }
            var latest: MonotonicInstant?
            for (_, waiterBudget) in waiterBudgets {
                guard let waiterBudget else { return nil }
                if let current = latest {
                    if waiterBudget.deadline > current {
                        latest = waiterBudget.deadline
                    }
                } else {
                    latest = waiterBudget.deadline
                }
            }
            return latest.map { DJILANDiscoveryBudget(deadline: $0) }
        }
    }

    private let routeProvider: RouteProvider
    private let probe: ProbeOperation
    private let policy: DJILANSweepPolicy
    private let now: @Sendable () -> MonotonicInstant
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onReport: ReportHandler
    private var nextPassID: UInt64 = 0
    private var inFlight: [InFlightSweep] = []

    /// Uses OpenCineCore's named `MonotonicInstant.now` and `hostSleep(for:)` defaults to avoid
    /// Swift 6.2 cross-module closure-literal async default allocation bugs (`swiftlang/swift#92017`).
    public init(
        routeProvider: @escaping RouteProvider,
        probe: @escaping ProbeOperation,
        policy: DJILANSweepPolicy = DJILANSweepPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        onReport: @escaping ReportHandler = { _ in }
    ) {
        self.routeProvider = routeProvider
        self.probe = probe
        self.policy = policy
        self.now = now
        self.sleep = sleep
        self.onReport = onReport
    }

    /// Discovers all responding TCP `7001` candidates across active station routes, coalescing
    /// concurrent callers on the same route set while strictly excluding `excluding` BEFORE
    /// opening any TCP probe (so already-connected sibling cameras are never poked on TCP 7001
    /// and never suppress the 0-hit retry pass).
    /// Does NOT truncate at 8 candidates before DJI identity verification.
    public func discover(
        excluding: Set<String> = [],
        budget: DJILANDiscoveryBudget? = nil
    ) async throws -> [String] {
        try Task.checkCancellation()
        let currentNow = now()
        let callerBudget: DJILANDiscoveryBudget?
        if let budget {
            if budget.isExpired(at: currentNow) {
                return []
            }
            callerBudget = budget
        } else if let defaultDuration = policy.defaultDiscoveryBudget {
            callerBudget = DJILANDiscoveryBudget(startingAt: currentNow, duration: defaultDuration)
        } else {
            callerBudget = nil
        }

        let rawRoutes = routeProvider()
        guard !rawRoutes.isEmpty else {
            throw DJIStationError.noLocalStationNetwork
        }

        let uniqueRoutes = DJILANInterfacePicker.deduplicatedSweepRoutes(from: rawRoutes)
        var planned: [PlannedRoute] = []
        planned.reserveCapacity(uniqueRoutes.count)
        for route in uniqueRoutes {
            // Apply `excluding` BEFORE opening probes so connected sibling cameras never receive
            // a disruptive second TCP 7001 connection and never suppress the 0-hit retry pass.
            if let hosts = route.sweepHosts(excluding: excluding) {
                planned.append(PlannedRoute(route: route, hosts: hosts))
            }
        }
        guard !planned.isEmpty else {
            let first = uniqueRoutes[0]
            throw DJIStationError.unsupportedSubnet(
                interface: first.interfaceName,
                address: first.ipv4,
                netmask: first.netmask
            )
        }

        let routeKey = planned
            .map { "\($0.route.interfaceName):\($0.route.ipv4)/\($0.route.netmask)" }
            .joined(separator: "|")

        let waiterID = UUID()
        let entry: InFlightSweep
        let shouldStartTask: Bool
        // Coalesce onto an active sweep for the same routes when its exclusion set is a subset of
        // ours (e.g. identical `claimedHosts()`, or ours only adds an extra `triedPreferred` host):
        // zero extra TCP probes are opened and any already-excluded connected camera stays untouched.
        if let existing = inFlight.first(where: {
            !$0.finished && $0.routeKey == routeKey && $0.excluded.isSubset(of: excluding)
        }) {
            entry = existing
            shouldStartTask = false
        } else {
            let created = InFlightSweep(routeKey: routeKey, excluded: excluding)
            inFlight.append(created)
            entry = created
            shouldStartTask = true
        }
        entry.waiterBudgets[waiterID] = callerBudget
        entry.waiterExclusions[waiterID] = excluding

        if shouldStartTask {
            entry.task = Task { @MainActor [weak self, weak entry] in
                guard let self, let entry else { return }
                let outcome: Result<SweepResult, Error>
                do {
                    let result = try await self.executeSweep(
                        planned: planned,
                        entry: entry,
                        effectiveBudget: { [weak entry] in entry?.effectiveBudget() }
                    )
                    outcome = .success(result)
                } catch {
                    outcome = .failure(error)
                }
                self.completeSweep(entry, with: outcome)
            }
        }

        var budgetTask: Task<Void, Never>?
        if let callerBudget,
           let remaining = callerBudget.clampedDuration(callerBudget.remaining(at: now()), at: now())
        {
            let sleepFn = self.sleep
            budgetTask = Task { @MainActor [weak self, weak entry] in
                do {
                    try await sleepFn(remaining)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, let entry else { return }
                // Preserve Local Network denial or any candidates already yielded before budget expiry.
                let detachResult: Result<SweepResult, Error> = entry.localNetworkDenied
                    ? .failure(DJIStationError.localNetworkDenied)
                    : .success(entry.partialSnapshot())
                self.detachWaiter(waiterID, from: entry, result: detachResult)
            }
        }
        defer { budgetTask?.cancel() }

        let result: SweepResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if entry.finished, let finalResult = entry.finalResult {
                    entry.waiterBudgets.removeValue(forKey: waiterID)
                    entry.waiterExclusions.removeValue(forKey: waiterID)
                    continuation.resume(with: finalResult)
                    return
                }
                if Task.isCancelled {
                    entry.waiterBudgets.removeValue(forKey: waiterID)
                    entry.waiterExclusions.removeValue(forKey: waiterID)
                    continuation.resume(throwing: CancellationError())
                    if entry.waiters.isEmpty && entry.waiterBudgets.isEmpty && !entry.finished {
                        entry.finished = true
                        entry.finalResult = .failure(CancellationError())
                        inFlight.removeAll { $0 === entry }
                        entry.task?.cancel()
                        entry.task = nil
                    }
                    return
                }
                entry.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self, weak entry] in
                guard let self, let entry else { return }
                self.detachWaiter(waiterID, from: entry, result: .failure(CancellationError()))
            }
        }

        if excluding.isEmpty {
            return result.candidates
        }
        return result.candidates.filter { !excluding.contains($0) }
    }

    private func completeSweep(_ entry: InFlightSweep, with result: Result<SweepResult, Error>) {
        guard !entry.finished else { return }
        entry.finished = true
        entry.finalResult = result
        inFlight.removeAll { $0 === entry }
        let waiters = entry.waiters
        entry.waiters.removeAll()
        entry.waiterBudgets.removeAll()
        entry.waiterExclusions.removeAll()
        for (_, cont) in waiters {
            cont.resume(with: result)
        }
    }

    private func detachWaiter(
        _ waiterID: UUID,
        from entry: InFlightSweep,
        result: Result<SweepResult, Error>
    ) {
        entry.waiterBudgets.removeValue(forKey: waiterID)
        entry.waiterExclusions.removeValue(forKey: waiterID)
        guard let cont = entry.waiters.removeValue(forKey: waiterID) else { return }
        cont.resume(with: result)
        if entry.waiters.isEmpty && !entry.finished {
            entry.finished = true
            entry.finalResult = result
            inFlight.removeAll { $0 === entry }
            entry.task?.cancel()
            entry.task = nil
        }
    }

    private func executeSweep(
        planned: [PlannedRoute],
        entry: InFlightSweep,
        effectiveBudget: @MainActor () -> DJILANDiscoveryBudget?
    ) async throws -> SweepResult {
        // Stage 1: Fast pass across every active station route.
        for (routeIndex, target) in planned.enumerated() {
            try Task.checkCancellation()
            if let budget = effectiveBudget(), budget.isExpired(at: now()) {
                return entry.partialSnapshot()
            }
            let passResult = try await runPass(
                target: target,
                routeOrderBase: routeIndex * 2_048,
                entry: entry,
                kind: .fast,
                batchSize: policy.fastBatchSize,
                probeTimeout: policy.fastProbeTimeout,
                effectiveBudget: effectiveBudget
            )
            entry.completedReports.append(passResult.report)
            if passResult.report.localNetworkDenied {
                throw DJIStationError.localNetworkDenied
            }
        }

        // Stage 2: Bounded lower-concurrency retry when ANY active waiter still has zero usable
        // candidates (accounting for each caller's exclusions) without Local Network denial.
        if entry.needsRetryForAnyWaiter() && policy.enableLowConcurrencyRetry {
            for (routeIndex, target) in planned.enumerated() {
                try Task.checkCancellation()
                if let budget = effectiveBudget(), budget.isExpired(at: now()) {
                    break
                }
                let passResult = try await runPass(
                    target: target,
                    routeOrderBase: routeIndex * 2_048,
                    entry: entry,
                    kind: .lowConcurrencyRetry,
                    batchSize: policy.retryBatchSize,
                    probeTimeout: policy.retryProbeTimeout,
                    effectiveBudget: effectiveBudget
                )
                entry.completedReports.append(passResult.report)
                if passResult.report.localNetworkDenied {
                    throw DJIStationError.localNetworkDenied
                }
            }
        }

        return entry.partialSnapshot()
    }

    private struct PassOutcome {
        let report: DJILANDiscoveryPassReport
    }

    private func runPass(
        target: PlannedRoute,
        routeOrderBase: Int,
        entry: InFlightSweep,
        kind: DJILANDiscoveryPassKind,
        batchSize: Int,
        probeTimeout: Duration,
        effectiveBudget: @MainActor () -> DJILANDiscoveryBudget?
    ) async throws -> PassOutcome {
        nextPassID &+= 1
        let passID = nextPassID
        let startedAt = now()
        var histogram = DJILANProbeHistogram()
        var orderedHits: [(orderKey: Int, host: String)] = []
        var localNetworkDenied = false
        var attempted = 0
        let probeOp = self.probe
        let route = target.route
        let hosts = target.hosts
        let step = max(1, batchSize)

        var startIndex = 0
        while startIndex < hosts.count {
            if Task.isCancelled {
                break
            }
            let effectiveTimeout: Duration
            if let budget = effectiveBudget() {
                guard let clamped = budget.clampedDuration(probeTimeout, at: now()) else {
                    break
                }
                effectiveTimeout = clamped
            } else {
                effectiveTimeout = probeTimeout
            }

            let endIndex = min(startIndex + step, hosts.count)
            let batch = Array(hosts[startIndex..<endIndex])
            let batchBase = startIndex
            attempted += batch.count

            // Record every probe result incrementally as each task finishes so early hits or
            // Local Network denials are never lost if a caller's deadline fires mid-batch.
            await withTaskGroup(of: (Int, String, DJILANProbeOutcome).self) { group in
                for (offset, host) in batch.enumerated() {
                    group.addTask {
                        let outcome = await probeOp(host, route, effectiveTimeout)
                        return (offset, host, outcome)
                    }
                }
                for await (offset, host, outcome) in group {
                    histogram.record(outcome)
                    let orderKey = routeOrderBase + batchBase + offset
                    if outcome == .ready {
                        orderedHits.append((orderKey: orderKey, host: host))
                        entry.recordCandidate(host, orderKey: orderKey)
                    } else if outcome == .waitingLocalNetworkDenied {
                        localNetworkDenied = true
                        entry.localNetworkDenied = true
                        group.cancelAll()
                    }
                }
            }

            if localNetworkDenied {
                break
            }
            startIndex = endIndex
        }

        orderedHits.sort { $0.orderKey < $1.orderKey }
        let hits = orderedHits.map(\.host)

        let elapsed = max(.zero, now() - startedAt)
        let elapsedMs = Int(elapsed.components.seconds * 1_000)
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let report = DJILANDiscoveryPassReport(
            passID: passID,
            kind: kind,
            interfaceName: route.interfaceName,
            localAddress: route.ipv4,
            netmask: route.netmask,
            attemptedHosts: attempted,
            elapsedMs: max(0, elapsedMs),
            histogram: histogram,
            candidateHosts: hits,
            localNetworkDenied: localNetworkDenied
        )
        onReport(report)

        if Task.isCancelled && !localNetworkDenied {
            throw CancellationError()
        }
        return PassOutcome(report: report)
    }
}

// MARK: - Correlated 07/07 Identity Verification & Redacted Logging (P1-01, P1-10, P2-01..P2-03)

/// Structured outcome of a correlated LAN `0x07/0x07` identity verification check.
public enum DJIIdentityVerifyResult: Equatable, Hashable, Sendable {
    case matched
    case mismatched(actualLength: Int, actualFingerprint: String)
    case timedOut
    case sendSkipped
    case cancelled

    public var isMatched: Bool { self == .matched }
}

/// Redacts station identity bytes for `session.log` / `host.journal` so raw identity hex or
/// Wi-Fi credential material is never written to logs.
public enum DJIIdentityLogRedactor {
    /// Deterministic non-reversible short FNV-1a fingerprint + byte length (e.g. `len=12 fp=a1b2c3d4`).
    public static func fingerprint(_ bytes: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let folded = UInt32(truncatingIfNeeded: hash ^ (hash >> 32))
        return String(format: "len=%d fp=%08x", bytes.count, folded)
    }

    /// Formats a redacted single-line verification log message.
    public static func formatVerifyOutcome(
        host: String?,
        result: DJIIdentityVerifyResult,
        expected: [UInt8]
    ) -> String {
        let hostField = host.map { " host=\($0)" } ?? ""
        let expectedFP = fingerprint(expected)
        switch result {
        case .matched:
            return "station: 07/07 verify\(hostField) result=match expected(\(expectedFP))"
        case .mismatched(let actualLength, let actualFingerprint):
            return "station: 07/07 verify\(hostField) result=mismatch got(len=\(actualLength) fp=\(actualFingerprint)) expected(\(expectedFP))"
        case .timedOut:
            return "station: 07/07 verify\(hostField) result=timeout expected(\(expectedFP))"
        case .sendSkipped:
            return "station: 07/07 verify\(hostField) result=sendSkipped expected(\(expectedFP))"
        case .cancelled:
            return "station: 07/07 verify\(hostField) result=cancelled expected(\(expectedFP))"
        }
    }

    /// Extracts only the 8-hex-char fingerprint token (used in `.mismatched`).
    public static func shortHash(_ bytes: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let folded = UInt32(truncatingIfNeeded: hash ^ (hash >> 32))
        return String(format: "%08x", folded)
    }
}

/// Correlates an inbound `0x07/0x07` DUML command reply to the exact outbound query sequence.
/// Rejects:
/// - Any frame received before the query was sent (`isArmed == false`)
/// - Non-reply flags (`!Duml.isCommandReply(frame.flags)`, i.e. anything other than `0xC0`/`0x80`)
/// - Any opcode other than `cmdSet == 0x07 && cmdId == 0x07`
/// - Any reply whose `seq` does not match the stamped outbound query sequence
public struct DJIIdentityReplyMatcher: Equatable, Sendable {
    public private(set) var expectedSeq: UInt16?
    public private(set) var isArmed = false

    public init() {}

    public mutating func arm(expectedSeq: UInt16) {
        self.expectedSeq = expectedSeq
        self.isArmed = true
    }

    public func match(_ frame: Duml.Frame) -> [UInt8]? {
        guard isArmed,
              let expectedSeq,
              Duml.isCommandReply(frame.flags),
              frame.cmdSet == 0x07,
              frame.cmdId == 0x07,
              frame.seq == expectedSeq
        else {
            return nil
        }
        return frame.payload
    }
}

/// Platform-neutral correlated `0x07/0x07` verifier shared between production iOS datalinks
/// and macOS Swift Testing suites.
@MainActor
public enum DJIIdentityVerifier {
    @MainActor
    private final class ReplyWaiter {
        private var continuation: CheckedContinuation<[UInt8]?, Never>?
        private(set) var settled = false
        private var buffered: [UInt8]?

        func finish(_ payload: [UInt8]?) {
            guard !settled else { return }
            settled = true
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: payload)
            } else {
                buffered = payload
            }
        }

        func wait() async -> [UInt8]? {
            if settled {
                return buffered
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if settled {
                        cont.resume(returning: buffered)
                    } else {
                        continuation = cont
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish(nil) }
            }
        }
    }

    @MainActor
    private final class CaptureState {
        var matcher = DJIIdentityReplyMatcher()
        var capturingDuringSend = false
        var syncFramesDuringSend: [Duml.Frame] = []
    }

    /// Sends one `0x07/0x07` query via `sendQuery`, fails immediately if `sendQuery()` returns
    /// `nil` (write skipped), ignores stray frames received before the query is sent, and awaits
    /// the exact `(Duml.isCommandReply(flags), cmdSet=0x07, cmdId=0x07, seq)` reply within
    /// `min(timeout, budget.remaining)`.
    public static func verify(
        expectedIdentity: [UInt8],
        timeout: Duration = .seconds(8),
        budget: DJILANDiscoveryBudget? = nil,
        now: @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        installFrameHandler: @MainActor (@escaping @MainActor (Duml.Frame) -> Void) -> Void,
        clearFrameHandler: @MainActor () -> Void = {},
        sendQuery: @MainActor () -> UInt16?
    ) async throws -> DJIIdentityVerifyResult {
        try Task.checkCancellation()
        let waitDuration: Duration
        if let budget {
            guard let clamped = budget.clampedDuration(timeout, at: now()) else {
                return .timedOut
            }
            waitDuration = clamped
        } else {
            guard timeout > .zero else { return .timedOut }
            waitDuration = timeout
        }

        let state = CaptureState()
        let waiter = ReplyWaiter()

        installFrameHandler { frame in
            if state.matcher.isArmed {
                if let payload = state.matcher.match(frame) {
                    waiter.finish(payload)
                }
            } else if state.capturingDuringSend {
                // Only buffer replies that arrive synchronously inside `sendQuery()`;
                // stray frames delivered before `sendQuery()` are ignored.
                if Duml.isCommandReply(frame.flags), frame.cmdSet == 0x07, frame.cmdId == 0x07 {
                    state.syncFramesDuringSend.append(frame)
                }
            }
        }
        defer { clearFrameHandler() }

        state.capturingDuringSend = true
        let sentSeq = sendQuery()
        state.capturingDuringSend = false

        // Fail fast whenever the transport skipped or rejected the outbound query.
        guard let seq = sentSeq else {
            return .sendSkipped
        }

        state.matcher.arm(expectedSeq: seq)
        for frame in state.syncFramesDuringSend {
            if let payload = state.matcher.match(frame) {
                waiter.finish(payload)
                break
            }
        }
        state.syncFramesDuringSend.removeAll()

        var timeoutTask: Task<Void, Never>?
        if !waiter.settled {
            timeoutTask = Task { @MainActor in
                do {
                    try await sleep(waitDuration)
                } catch {
                    return
                }
                waiter.finish(nil)
            }
        }
        defer { timeoutTask?.cancel() }

        let received = await waiter.wait()
        if Task.isCancelled {
            throw CancellationError()
        }
        guard let payload = received else {
            return .timedOut
        }
        if payload == expectedIdentity {
            return .matched
        }
        return .mismatched(
            actualLength: payload.count,
            actualFingerprint: DJIIdentityLogRedactor.shortHash(payload)
        )
    }
}
