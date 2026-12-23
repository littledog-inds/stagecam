import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

private final class SynchronizedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.withLock { items.append(element) }
    }

    var snapshot: [Element] {
        lock.withLock { items }
    }
}

private final class DiscoveryManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64 = 10_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(ms)) }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { ms += delta }
    }
}

@MainActor
private final class DiagnosticsFakeTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var probeOutcomes: [String: DJILANProbeOutcome] = [:]
    var discoveredHosts: [String] = []
    var discoverError: Error?
    var openErrors: [String: Error] = [:]
    var recordedDiscoverBudgets: [DJILANDiscoveryBudget?] = []
    var recordedOpenAttempts: [(host: String, budget: DJILANDiscoveryBudget?)] = []
    var onOpenAttempt: (@MainActor (String) -> Void)?
    var commissionCount = 0
    var commissionResult = DJICommissionResult(verifiedHost: nil, stationIdentity: Data([0xAA, 0xBB]))

    func localStationAddress() -> String? { localIP }

    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        try await discoverCandidateHosts(excluding: excluding, budget: nil)
    }

    func discoverCandidateHosts(
        excluding: Set<String>,
        budget: DJILANDiscoveryBudget?
    ) async throws -> [String] {
        recordedDiscoverBudgets.append(budget)
        if let discoverError { throw discoverError }
        return discoveredHosts.filter { !excluding.contains($0) }
    }

    func probeHost(_ host: String) async -> Bool {
        await probeHostOutcome(host) == .ready
    }

    func probeHostOutcome(_ host: String) async -> DJILANProbeOutcome {
        probeOutcomes[host] ?? .timeout
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        try await openDatalink(
            host: host,
            model: model,
            expectedIdentity: expectedIdentity,
            budget: nil,
            onFrame: onFrame
        )
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        budget: DJILANDiscoveryBudget?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        recordedOpenAttempts.append((host: host, budget: budget))
        onOpenAttempt?(host)
        if let err = openErrors[host] {
            throw err
        }
        throw DJIStationError.cameraNotFoundOnNetwork
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        commissionCount += 1
        return commissionResult
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        true
    }
}

@Suite("DJI LAN Discovery Diagnostics & Reliability")
struct DJILANDiscoveryTests {

    // MARK: - Probe classification & histogram (P1-01)

    @Test("Classifier distinguishes refused, timeout, cancelled, waiting, local-network denied, and other failures")
    func probeClassifierOutcomes() {
        #expect(
            DJILANProbeClassifier.classifyFailure(
                DJILANProbeErrorFacts(posixCode: POSIXErrorCode.ECONNREFUSED.rawValue)
            ) == .refused
        )
        #expect(
            DJILANProbeClassifier.classifyFailure(
                DJILANProbeErrorFacts(posixCode: POSIXErrorCode.ETIMEDOUT.rawValue)
            ) == .timeout
        )
        #expect(
            DJILANProbeClassifier.classifyFailure(
                DJILANProbeErrorFacts(posixCode: POSIXErrorCode.ECANCELED.rawValue)
            ) == .cancelled
        )
        #expect(
            DJILANProbeClassifier.classifyFailure(
                DJILANProbeErrorFacts(posixCode: POSIXErrorCode.EHOSTUNREACH.rawValue)
            ) == .failedOther
        )
        #expect(
            DJILANProbeClassifier.classifyFailure(
                DJILANProbeErrorFacts(dnsCode: DJILANProbeClassifier.localNetworkDeniedDNSCode)
            ) == .waitingLocalNetworkDenied
        )
        #expect(
            DJILANProbeClassifier.classifyWaiting(
                DJILANProbeErrorFacts(dnsCode: DJILANProbeClassifier.localNetworkDeniedDNSCode)
            ) == .waitingLocalNetworkDenied
        )
        #expect(
            DJILANProbeClassifier.classifyWaiting(
                DJILANProbeErrorFacts(pathLocalNetworkDenied: true)
            ) == .waitingLocalNetworkDenied
        )
        #expect(
            DJILANProbeClassifier.classifyWaiting(
                DJILANProbeErrorFacts(posixCode: POSIXErrorCode.ENETUNREACH.rawValue)
            ) == .waitingOther
        )
        #expect(
            DJILANProbeClassifier.classifyTimeout(
                observedWaiting: .waitingOther,
                pathLocalNetworkDenied: false
            ) == .waitingOther
        )
        #expect(
            DJILANProbeClassifier.classifyTimeout(
                observedWaiting: .waitingOther,
                pathLocalNetworkDenied: true
            ) == .waitingLocalNetworkDenied
        )
        #expect(
            DJILANProbeClassifier.classifyTimeout(
                observedWaiting: nil,
                pathLocalNetworkDenied: false
            ) == .timeout
        )
    }

    @Test("Failure histogram and structured pass report format every required field without secrets")
    func histogramAndPassReportFormatting() {
        var histogram = DJILANProbeHistogram()
        histogram.record(.ready)
        histogram.record(.refused)
        histogram.record(.refused)
        histogram.record(.timeout)
        histogram.record(.waitingLocalNetworkDenied)
        histogram.record(.waitingOther)
        histogram.record(.failedOther)
        histogram.record(.cancelled)

        #expect(histogram.total == 8)
        #expect(histogram.hasLocalNetworkDenial)
        #expect(
            histogram.summary
                == "ready=1 refused=2 timeout=1 waitingLocalNetworkDenied=1 waitingOther=1 failedOther=1 cancelled=1"
        )

        let report = DJILANDiscoveryPassReport(
            passID: 7,
            kind: .lowConcurrencyRetry,
            interfaceName: "en2",
            localAddress: "192.168.8.175",
            netmask: "255.255.255.0",
            attemptedHosts: 254,
            elapsedMs: 1840,
            histogram: histogram,
            candidateHosts: ["192.168.8.203"],
            localNetworkDenied: true
        )
        let line = report.logLine
        #expect(line.contains("pass=7"))
        #expect(line.contains("kind=lowConcurrencyRetry"))
        #expect(line.contains("iface=en2"))
        #expect(line.contains("local=192.168.8.175"))
        #expect(line.contains("mask=255.255.255.0"))
        #expect(line.contains("attempted=254"))
        #expect(line.contains("elapsedMs=1840"))
        #expect(line.contains("localNetworkDenied=true"))
        #expect(line.contains("hits=1"))
        #expect(line.contains("waitingLocalNetworkDenied=1"))
    }

    // MARK: - Non-en0 iPad route selection (P1-03)

    @Test("Interface picker prefers en0 when up, supports USB-C Ethernet en*, and excludes cellular/VPN/loopback/peer links")
    func interfacePickerPrioritiesAndExclusions() {
        let snapshots: [DJILANInterfaceSnapshot] = [
            .init(name: "lo0", ipv4: "127.0.0.1", netmask: "255.0.0.0", isUp: true, isLoopback: true),
            .init(name: "pdp_ip0", ipv4: "10.22.44.55", netmask: "255.255.255.0", isUp: true, carriesDefaultRoute: true),
            .init(name: "utun3", ipv4: "10.8.0.2", netmask: "255.255.255.0", isUp: true),
            .init(name: "awdl0", ipv4: "192.168.99.2", netmask: "255.255.255.0", isUp: true),
            .init(name: "llw0", ipv4: "192.168.98.2", netmask: "255.255.255.0", isUp: true),
            .init(name: "bridge100", ipv4: "192.168.2.1", netmask: "255.255.255.0", isUp: true),
            .init(name: "en3", ipv4: "169.254.10.2", netmask: "255.255.0.0", isUp: true),
            .init(name: "en4", ipv4: "192.168.50.10", netmask: "255.255.255.0", isUp: false),
            .init(name: "en2", ipv4: "192.168.50.2", netmask: "255.255.255.0", isUp: true, carriesDefaultRoute: true),
            .init(name: "en0", ipv4: "192.168.8.175", netmask: "255.255.255.0", isUp: true, carriesDefaultRoute: false),
        ]

        let selected = DJILANInterfacePicker.selectStationRoutes(from: snapshots)
        #expect(selected.map(\.interfaceName) == ["en0", "en2"])
        #expect(selected[0].ipv4 == "192.168.8.175")
        #expect(selected[0].netmask == "255.255.255.0")
        #expect(selected[1].ipv4 == "192.168.50.2")

        // Route selection toward a camera on USB-C Ethernet picks en2 even when en0 is primary.
        let towardsEthernet = DJILANInterfacePicker.route(reaching: "192.168.50.203", in: selected)
        #expect(towardsEthernet?.interfaceName == "en2")
        #expect(towardsEthernet?.ipv4 == "192.168.50.2")

        // When Wi-Fi en0 is down, USB-C Ethernet en2 becomes the primary route.
        let usbOnly = snapshots.filter { $0.name != "en0" }
        let primaryUSB = DJILANInterfacePicker.primaryRoute(from: usbOnly)
        #expect(primaryUSB?.interfaceName == "en2")
        #expect(primaryUSB?.ipv4 == "192.168.50.2")
        #expect(primaryUSB?.netmask == "255.255.255.0")
    }

    @Test("Deduplicated sweep routes drop duplicate same-subnet interfaces while keeping distinct subnets")
    func deduplicatedSweepRoutes() {
        let routes = [
            DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.175", netmask: "255.255.255.0"),
            DJILANRoute(interfaceName: "en2", ipv4: "192.168.8.176", netmask: "255.255.255.0"),
            DJILANRoute(interfaceName: "en3", ipv4: "10.10.20.5", netmask: "255.255.255.0"),
        ]
        let deduped = DJILANInterfacePicker.deduplicatedSweepRoutes(from: routes)
        #expect(deduped.map(\.interfaceName) == ["en0", "en3"])
    }

    // MARK: - Shared sweep coalescing, retry, overflow, denial & cancellation (P1-02)

    @Test("Concurrent camera connects coalesce into one shared subnet sweep without ever probing excluded connected cameras")
    @MainActor
    func concurrentCallersCoalesceIntoSingleSweep() async throws {
        // /29 subnet has 6 usable host addresses (.1 through .6); local is .1 -> 5 hosts (.2..6).
        // .6 is an already-connected sibling camera excluded by all callers -> MUST NEVER be probed.
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let probedHosts = SynchronizedArray<String>()
        var reports: [DJILANDiscoveryPassReport] = []

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, _ in
                probedHosts.append(host)
                try? await Task.sleep(for: .milliseconds(30))
                return (host == "192.168.8.2" || host == "192.168.8.5") ? .ready : .refused
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 64,
                fastProbeTimeout: .milliseconds(500),
                retryBatchSize: 2,
                retryProbeTimeout: .milliseconds(800),
                enableLowConcurrencyRetry: true
            ),
            onReport: { reports.append($0) }
        )

        // Start Caller 1 with the shared claimed-camera exclusion {.6} first, yield once so its
        // in-flight sweep is registered, then launch 3 concurrent callers (same exclusion plus
        // superset exclusions for triedPreferred hosts). All 4 coalesce into ONE sweep.
        let cam1 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6"]) }
        await Task.yield()
        let cam2 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6", "192.168.8.2"]) }
        let cam3 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6", "192.168.8.5"]) }
        let cam4 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6", "192.168.8.3"]) }

        let r1 = try await cam1.value
        let r2 = try await cam2.value
        let r3 = try await cam3.value
        let r4 = try await cam4.value
        #expect(r1 == ["192.168.8.2", "192.168.8.5"])
        #expect(r2 == ["192.168.8.5"])
        #expect(r3 == ["192.168.8.2"])
        #expect(r4 == ["192.168.8.2", "192.168.8.5"])

        let allProbed = probedHosts.snapshot
        // Exactly 4 host probes (.2, .3, .4, .5) across all 4 callers; .6 was NEVER probed.
        #expect(allProbed.count == 4)
        #expect(!allProbed.contains("192.168.8.6"))
        #expect(reports.count == 1)
        #expect(reports[0].kind == .fast)
        #expect(reports[0].histogram.ready == 2)
        #expect(reports[0].histogram.refused == 2)
    }

    @Test("Excluded connected sibling camera never suppresses zero-hit lower-concurrency retry")
    @MainActor
    func excludedConnectedCameraDoesNotSuppressRetry() async throws {
        // /29 subnet: .1 is local, .2 is connected sibling (excluded), .5 answers only on retry.
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let probedHosts = SynchronizedArray<String>()
        var reports: [DJILANDiscoveryPassReport] = []

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, timeout in
                probedHosts.append(host)
                if host == "192.168.8.2" {
                    return .ready
                }
                if timeout >= .milliseconds(1500), host == "192.168.8.5" {
                    return .ready
                }
                return .timeout
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 64,
                fastProbeTimeout: .milliseconds(800),
                retryBatchSize: 2,
                retryProbeTimeout: .milliseconds(1500),
                enableLowConcurrencyRetry: true
            ),
            onReport: { reports.append($0) }
        )

        let hits = try await sweeper.discover(excluding: ["192.168.8.2"])
        #expect(hits == ["192.168.8.5"])
        #expect(!probedHosts.snapshot.contains("192.168.8.2"))
        #expect(reports.count == 2)
        #expect(reports[0].kind == .fast)
        #expect(reports[1].kind == .lowConcurrencyRetry)
    }

    @Test("Budget expiry during slow retry preserves already-discovered candidates and discoverySubBudget reserves identity time")
    @MainActor
    func budgetExpiryPreservesPartialHitsAndSubBudgetReservesIdentityHeadroom() async throws {
        let clock = DiscoveryManualClock()
        let total30 = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(30))
        let sub30 = DJILANDiscoveryBudget.discoverySubBudget(
            from: total30,
            reserveForIdentity: .seconds(6),
            maxDiscoveryDuration: .seconds(16),
            at: clock.now()
        )
        #expect(sub30.remaining(at: clock.now()) == .seconds(16))

        let total12 = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(12))
        let sub12 = DJILANDiscoveryBudget.discoverySubBudget(
            from: total12,
            reserveForIdentity: .seconds(6),
            maxDiscoveryDuration: .seconds(16),
            at: clock.now()
        )
        #expect(sub12.remaining(at: clock.now()) == .seconds(6))

        let total4 = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(4))
        let sub4 = DJILANDiscoveryBudget.discoverySubBudget(
            from: total4,
            reserveForIdentity: .seconds(6),
            maxDiscoveryDuration: .seconds(16),
            at: clock.now()
        )
        #expect(sub4.remaining(at: clock.now()) == .seconds(2))

        // Use a deterministic gate so we know Batch 1 has completed and Batch 2 is actively
        // in flight before the caller's budget timer fires (zero wall-clock timing flakiness).
        let batch2Started = AsyncStream<Void>.makeStream()
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, _ in
                if host == "192.168.8.2" {
                    return .ready
                }
                if host == "192.168.8.4" {
                    batch2Started.continuation.yield(())
                    try? await Task.sleep(for: .seconds(5))
                    return Task.isCancelled ? .cancelled : .timeout
                }
                if host == "192.168.8.5" {
                    try? await Task.sleep(for: .seconds(5))
                    return Task.isCancelled ? .cancelled : .timeout
                }
                return .timeout
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 2,
                fastProbeTimeout: .milliseconds(500),
                enableLowConcurrencyRetry: false
            ),
            now: { clock.now() },
            sleep: { _ in
                for await _ in batch2Started.stream { break }
                clock.advance(milliseconds: 5_000)
            }
        )

        let tightBudget = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(1))
        let partialHits = try await sweeper.discover(excluding: [], budget: tightBudget)
        batch2Started.continuation.finish()
        #expect(partialHits == ["192.168.8.2"])
    }

    @Test("DJIStationError distinguishes permanent permission/subnet errors from transient interface loss")
    func permanentErrorClassification() {
        #expect(DJIStationError.localNetworkDenied.isPermanentPermissionOrSubnetError)
        #expect(
            DJIStationError.unsupportedSubnet(interface: "en0", address: "10.0.1.5", netmask: "255.255.0.0")
                .isPermanentPermissionOrSubnetError
        )
        #expect(!DJIStationError.noLocalStationNetwork.isPermanentPermissionOrSubnetError)
        #expect(DJIStationError.noLocalStationNetwork.isPermanentLANFailure)
        #expect(!DJIStationError.cameraNotFoundOnNetwork.isPermanentLANFailure)
    }

    @Test("Cancelling one concurrent caller does not cancel the shared sweep for another caller")
    @MainActor
    func cancellingOneWaiterKeepsSharedSweepAlive() async throws {
        let probeStarted = AsyncStream<Void>.makeStream()
        let releaseProbes = AsyncStream<Void>.makeStream()
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let probeCounter = AtomicCounter()

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, _ in
                if probeCounter.increment() == 1 {
                    probeStarted.continuation.yield(())
                }
                if host == "192.168.8.4" {
                    for await _ in releaseProbes.stream { break }
                    return .ready
                }
                return .timeout
            },
            policy: DJILANSweepPolicy(enableLowConcurrencyRetry: false)
        )

        let taskA = Task { @MainActor in
            try await sweeper.discover(excluding: [])
        }
        let taskB = Task { @MainActor in
            try await sweeper.discover(excluding: [])
        }

        for await _ in probeStarted.stream { break }
        // Yield once so both waiters are definitely attached to the shared sweep.
        await Task.yield()
        taskA.cancel()

        var aCancelled = false
        do {
            _ = try await taskA.value
        } catch is CancellationError {
            aCancelled = true
        }
        releaseProbes.continuation.finish()
        probeStarted.continuation.finish()
        let bResult = try await taskB.value

        #expect(aCancelled)
        #expect(bResult == ["192.168.8.4"])
        #expect(probeCounter.value == 5)
    }

    @Test("Zero-hit fast sweep triggers bounded lower-concurrency retry with longer timeout")
    @MainActor
    func zeroHitFastSweepRunsLowerConcurrencyRetry() async throws {
        // /29 subnet: 5 hosts (.2..6)
        let route = DJILANRoute(interfaceName: "en2", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let observedTimeouts = SynchronizedArray<Duration>()
        var reports: [DJILANDiscoveryPassReport] = []

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, timeout in
                observedTimeouts.append(timeout)
                // Fast pass (800 ms) times out; retry pass (1600 ms) finds the camera at .5.
                if timeout >= .milliseconds(1500), host == "192.168.8.5" {
                    return .ready
                }
                return .timeout
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 64,
                fastProbeTimeout: .milliseconds(800),
                retryBatchSize: 2,
                retryProbeTimeout: .milliseconds(1600),
                enableLowConcurrencyRetry: true
            ),
            onReport: { reports.append($0) }
        )

        let hits = try await sweeper.discover(excluding: [])
        #expect(hits == ["192.168.8.5"])
        #expect(reports.count == 2)
        #expect(reports[0].kind == .fast)
        #expect(reports[0].candidateHosts.isEmpty)
        #expect(reports[0].histogram.timeout == 5)
        #expect(reports[1].kind == .lowConcurrencyRetry)
        #expect(reports[1].candidateHosts == ["192.168.8.5"])
        #expect(reports[1].histogram.ready == 1)
        #expect(reports[1].histogram.timeout == 4)

        let recorded = observedTimeouts.snapshot
        let sawFastTimeout = recorded.contains(.milliseconds(800))
        let sawRetryTimeout = recorded.contains(.milliseconds(1600))
        #expect(sawFastTimeout)
        #expect(sawRetryTimeout)
    }

    @Test("Local Network denial aborts sweep immediately, skips retry, and throws localNetworkDenied")
    @MainActor
    func localNetworkDenialAbortsImmediately() async {
        // /24 subnet: 254 hosts; batch size 16 -> abort after first batch when denied.
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.175", netmask: "255.255.255.0")
        let probeCounter = AtomicCounter()
        var reports: [DJILANDiscoveryPassReport] = []

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { _, _, _ in
                probeCounter.increment()
                return .waitingLocalNetworkDenied
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 16,
                fastProbeTimeout: .milliseconds(800),
                retryBatchSize: 8,
                retryProbeTimeout: .milliseconds(1500),
                enableLowConcurrencyRetry: true
            ),
            onReport: { reports.append($0) }
        )

        var caughtError: DJIStationError?
        do {
            _ = try await sweeper.discover(excluding: [])
        } catch let err as DJIStationError {
            caughtError = err
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(caughtError == .localNetworkDenied)
        // Stopped after batch 1 (16 probes), never swept remaining 238 hosts or ran retry pass.
        #expect(probeCounter.value == 16)
        #expect(reports.count == 1)
        #expect(reports[0].localNetworkDenied)
        #expect(reports[0].histogram.waitingLocalNetworkDenied == 16)
    }

    @Test("Unsupported wide subnet and missing routes throw explicit DJIStationError cases")
    @MainActor
    func unsupportedSubnetAndNoRouteErrors() async {
        let wideRoute = DJILANRoute(interfaceName: "en0", ipv4: "10.0.1.5", netmask: "255.255.0.0")
        let wideSweeper = DJILANSharedSweeper(
            routeProvider: { [wideRoute] },
            probe: { _, _, _ in .timeout }
        )

        var wideError: DJIStationError?
        do {
            _ = try await wideSweeper.discover(excluding: [])
        } catch let err as DJIStationError {
            wideError = err
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(
            wideError
                == .unsupportedSubnet(interface: "en0", address: "10.0.1.5", netmask: "255.255.0.0")
        )

        let emptySweeper = DJILANSharedSweeper(
            routeProvider: { [] },
            probe: { _, _, _ in .timeout }
        )
        var emptyError: DJIStationError?
        do {
            _ = try await emptySweeper.discover(excluding: [])
        } catch let err as DJIStationError {
            emptyError = err
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(emptyError == .noLocalStationNetwork)
    }

    @Test("Candidates are not truncated at 8 so DJI cameras past non-DJI port-7001 responders remain reachable")
    @MainActor
    func candidateOverflowPastEightResponders() async throws {
        // /28 subnet has 14 usable hosts (.1..14); local is .1 -> 13 hosts (.2..14).
        // Simulate 12 responding hosts on port 7001 (10 non-DJI + 2 DJI at .12 and .13).
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.240")
        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, _ in
                host == "192.168.8.14" ? .refused : .ready
            },
            policy: DJILANSweepPolicy(fastBatchSize: 4, enableLowConcurrencyRetry: false)
        )

        let candidates = try await sweeper.discover(excluding: [])
        #expect(candidates.count == 12)
        #expect(candidates.first == "192.168.8.2")
        #expect(candidates.last == "192.168.8.13")
        #expect(candidates.contains("192.168.8.12"))
        #expect(candidates.contains("192.168.8.13"))
    }

    @Test("Discovery budget clamps durations and returns immediately when expired")
    @MainActor
    func discoveryBudgetClampingAndExpiry() async throws {
        let clock = DiscoveryManualClock()
        let budget = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(5))
        #expect(budget.clampedDuration(.seconds(8), at: clock.now()) == .seconds(5))
        clock.advance(milliseconds: 3_500)
        #expect(budget.clampedDuration(.seconds(8), at: clock.now()) == .milliseconds(1_500))
        clock.advance(milliseconds: 2_000)
        #expect(budget.isExpired(at: clock.now()))
        #expect(budget.clampedDuration(.seconds(1), at: clock.now()) == nil)

        let probeCounter = AtomicCounter()
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { _, _, _ in
                probeCounter.increment()
                return .ready
            },
            now: { clock.now() }
        )
        let expiredHits = try await sweeper.discover(excluding: [], budget: budget)
        #expect(expiredHits.isEmpty)
        #expect(probeCounter.value == 0)
    }

    // MARK: - Correlated 07/07 identity verification & redacted logging (P1-10, P2-01..P2-03)

    @Test("Identity reply matcher requires armed state, command reply flags (0xC0/0x80), 07/07 opcode, and matching seq")
    func identityReplyMatcherRules() {
        var matcher = DJIIdentityReplyMatcher()
        let expectedPayload: [UInt8] = [0x00, 0x05, 0x4F, 0x73, 0x6D, 0x6F, 0x36]

        // Stray frame before arming is rejected.
        let stray = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 42,
            flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: expectedPayload
        )
        #expect(matcher.match(stray) == nil)

        matcher.arm(expectedSeq: 42)

        // Wrong seq rejected.
        let wrongSeq = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 43,
            flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: expectedPayload
        )
        #expect(matcher.match(wrongSeq) == nil)

        // Wrong flags (request 0x40 and notify 0x00) rejected.
        let requestFlags = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 42,
            flags: Duml.flagRequest, cmdSet: 0x07, cmdId: 0x07, payload: expectedPayload
        )
        let notifyFlags = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 42,
            flags: Duml.flagNotify, cmdSet: 0x07, cmdId: 0x07, payload: expectedPayload
        )
        #expect(matcher.match(requestFlags) == nil)
        #expect(matcher.match(notifyFlags) == nil)

        // Wrong opcode rejected.
        let wrongOpcode = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 42,
            flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x08, payload: expectedPayload
        )
        #expect(matcher.match(wrongOpcode) == nil)

        // Valid 0xC0 and 0x80 replies with matching seq accepted.
        #expect(matcher.match(stray) == expectedPayload)
        let ack80 = Duml.Frame(
            sender: 0x07, receiver: Duml.senderApp, seq: 42,
            flags: Duml.flagAck80, cmdSet: 0x07, cmdId: 0x07, payload: expectedPayload
        )
        #expect(matcher.match(ack80) == expectedPayload)
    }

    @Test("Identity verifier fails fast on skipped send without sleeping and ignores stray pre-send frames")
    @MainActor
    func identityVerifierFailFastAndCorrelation() async throws {
        let expected: [UInt8] = [0x00, 0x04, 0xDE, 0xAD, 0xBE, 0xEF]
        let sleepCalls = AtomicCounter()

        // 1. Skipped send must return .sendSkipped immediately without sleeping.
        var installedHandler: (@MainActor (Duml.Frame) -> Void)?
        let skippedResult = try await DJIIdentityVerifier.verify(
            expectedIdentity: expected,
            timeout: .seconds(8),
            sleep: { _ in
                sleepCalls.increment()
            },
            installFrameHandler: { handler in
                installedHandler = handler
                // Deliver a stray 07/07 frame before sendQuery runs.
                handler(
                    Duml.Frame(
                        sender: 0x07, receiver: Duml.senderApp, seq: 99,
                        flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: expected
                    )
                )
            },
            clearFrameHandler: { installedHandler = nil },
            sendQuery: { nil }
        )
        #expect(skippedResult == .sendSkipped)
        #expect(sleepCalls.value == 0)
        #expect(installedHandler == nil)

        // 2. Wrong-seq and non-reply frames are ignored until the matching 0xC0 reply arrives.
        var activeHandler: (@MainActor (Duml.Frame) -> Void)?
        let matchResult = try await DJIIdentityVerifier.verify(
            expectedIdentity: expected,
            timeout: .seconds(5),
            installFrameHandler: { handler in
                activeHandler = handler
            },
            clearFrameHandler: { activeHandler = nil },
            sendQuery: {
                let seq: UInt16 = 0x1234
                Task { @MainActor in
                    // Wrong flags
                    activeHandler?(
                        Duml.Frame(
                            sender: 0x07, receiver: Duml.senderApp, seq: seq,
                            flags: Duml.flagNotify, cmdSet: 0x07, cmdId: 0x07, payload: [0x01]
                        )
                    )
                    // Wrong seq
                    activeHandler?(
                        Duml.Frame(
                            sender: 0x07, receiver: Duml.senderApp, seq: seq &+ 1,
                            flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: [0x02]
                        )
                    )
                    // Correlated matching reply
                    activeHandler?(
                        Duml.Frame(
                            sender: 0x07, receiver: Duml.senderApp, seq: seq,
                            flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: expected
                        )
                    )
                }
                return seq
            }
        )
        #expect(matchResult == .matched)

        // 3. Correlated reply with different payload returns .mismatched with redacted fingerprint.
        let otherPayload: [UInt8] = [0x00, 0x04, 0x11, 0x22, 0x33, 0x44]
        let mismatchResult = try await DJIIdentityVerifier.verify(
            expectedIdentity: expected,
            timeout: .seconds(5),
            installFrameHandler: { handler in activeHandler = handler },
            clearFrameHandler: { activeHandler = nil },
            sendQuery: {
                let seq: UInt16 = 0x5678
                // Synchronous delivery during sendQuery is also correlated by returned seq.
                activeHandler?(
                    Duml.Frame(
                        sender: 0x07, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x07, payload: otherPayload
                    )
                )
                return seq
            }
        )
        #expect(
            mismatchResult
                == .mismatched(
                    actualLength: otherPayload.count,
                    actualFingerprint: DJIIdentityLogRedactor.shortHash(otherPayload)
                )
        )
    }

    @Test("Redacted identity logging never leaks raw hex bytes or ASCII identity content")
    func redactedIdentityLogging() {
        let secretIdentity = Array("OsmoNano-SECRET-123456".utf8)
        let otherIdentity = Array("Action6-OTHER-987654".utf8)
        let rawHex = Duml.hex(secretIdentity)
        let otherHex = Duml.hex(otherIdentity)

        let mismatchLine = DJIIdentityLogRedactor.formatVerifyOutcome(
            host: "192.168.8.203",
            result: .mismatched(
                actualLength: otherIdentity.count,
                actualFingerprint: DJIIdentityLogRedactor.shortHash(otherIdentity)
            ),
            expected: secretIdentity
        )
        #expect(mismatchLine.contains("host=192.168.8.203"))
        #expect(mismatchLine.contains("result=mismatch"))
        #expect(mismatchLine.contains("len=\(secretIdentity.count)"))
        #expect(mismatchLine.contains("len=\(otherIdentity.count)"))
        #expect(!mismatchLine.contains("SECRET"))
        #expect(!mismatchLine.contains("OTHER"))
        #expect(!mismatchLine.contains(rawHex))
        #expect(!mismatchLine.contains(otherHex))

        let skippedLine = DJIIdentityLogRedactor.formatVerifyOutcome(
            host: "192.168.8.203",
            result: .sendSkipped,
            expected: secretIdentity
        )
        #expect(skippedLine.contains("result=sendSkipped"))
        #expect(!skippedLine.contains("SECRET"))
        #expect(!skippedLine.contains(rawHex))
    }

    // MARK: - Permanent error propagation in DJIStationSession (P1-01, P2-01..P2-03)

    @Test("Local Network denial on preferred probe propagates explicitly and skips BLE fallback")
    @MainActor
    func localNetworkDenialPropagatesWithoutBLEFallback() async {
        let transport = DiagnosticsFakeTransport()
        transport.probeOutcomes["192.168.8.203"] = .waitingLocalNetworkDenied

        let camera = KitCamera(
            nickname: "Osmo Nano",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            bleIdentifier: UUID(),
            stationIdentity: Data([0x00, 0x04, 0xAA, 0xBB, 0xCC, 0xDD]),
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            showNetworkCredentials: { ("SHOW", "pass1234") },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: nil, allowBLEFallback: true)
        #expect(session.linkStatus == .disconnected)
        #expect(session.lastError == DJIStationError.localNetworkDenied.localizedDescription)
        #expect(transport.commissionCount == 0)
    }

    @Test("Unsupported subnet error from discovery propagates explicitly instead of collapsing to cameraNotFound")
    @MainActor
    func unsupportedSubnetErrorPropagatesWithoutBLEFallback() async {
        let transport = DiagnosticsFakeTransport()
        let expectedError = DJIStationError.unsupportedSubnet(
            interface: "en0",
            address: "10.0.1.5",
            netmask: "255.255.0.0"
        )
        transport.discoverError = expectedError

        let camera = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            bleIdentifier: UUID(),
            stationIdentity: Data([0x00, 0x04, 0x11, 0x22, 0x33, 0x44]),
            lastKnownHost: nil
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            showNetworkCredentials: { ("SHOW", "pass1234") },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: nil, allowBLEFallback: true)
        #expect(session.linkStatus == .disconnected)
        #expect(session.lastError == expectedError.localizedDescription)
        #expect(transport.commissionCount == 0)
    }

    @Test("Preferred-host identityMismatch is preserved when subnet discovery finds zero alternate hosts")
    @MainActor
    func preferredHostErrorPreservedWhenSubnetEmpty() async {
        let transport = DiagnosticsFakeTransport()
        transport.probeOutcomes["192.168.8.203"] = .ready
        transport.openErrors["192.168.8.203"] = DJIStationError.identityMismatch("192.168.8.203")
        transport.discoveredHosts = []

        let camera = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            stationIdentity: Data([0x00, 0x04, 0x55, 0x66, 0x77, 0x88]),
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: nil, allowBLEFallback: false)
        #expect(session.linkStatus == .disconnected)
        #expect(session.lastError == DJIStationError.identityMismatch("192.168.8.203").localizedDescription)
    }

    @Test("Post-join permanent LAN error preserves commissioned camera identity in kit and surfaces error")
    @MainActor
    func postJoinPermanentLANErrorPreservesCommissionedIdentity() async {
        let transport = DiagnosticsFakeTransport()
        let savedIdentity = Data([0x00, 0x04, 0xCA, 0xFE, 0xBA, 0xBE])
        transport.commissionResult = DJICommissionResult(
            verifiedHost: nil,
            stationIdentity: savedIdentity,
            postJoinLANError: .localNetworkDenied
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.saveShowNetwork(ssid: "SHOW", password: "pw"))

        let discovered = DJIDiscoveredCamera(
            id: UUID(),
            name: "OsmoNano-01",
            modelName: "Osmo Nano",
            modelId: 0x0019
        )
        let outcome = await store.addCameraByCommissioning(discovered, nickname: "Nano", role: "Overhead")
        #expect(outcome != nil)
        #expect(outcome?.connected == false)
        #expect(outcome?.camera.stationIdentity == savedIdentity)
        #expect(store.kit.cameras.count == 1)
        #expect(store.kit.cameras.first?.stationIdentity == savedIdentity)
        #expect(store.lastError == DJIStationError.localNetworkDenied.localizedDescription)
    }

    @Test("Normal connect applies one monotonic budget across subnet discovery and candidate opens")
    @MainActor
    func normalConnectBoundsDiscoveryAndCandidateVerification() async {
        let clock = DiscoveryManualClock()
        let transport = DiagnosticsFakeTransport()
        transport.discoveredHosts = ["192.168.8.201", "192.168.8.202", "192.168.8.203"]
        transport.openErrors["192.168.8.201"] = DJIStationError.identityMismatch("192.168.8.201")
        transport.openErrors["192.168.8.202"] = DJIStationError.identityMismatch("192.168.8.202")
        // Advance clock past the 24 s connect budget during the first candidate check.
        transport.onOpenAttempt = { host in
            if host == "192.168.8.201" {
                clock.advance(milliseconds: 25_000)
            }
        }

        let camera = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            stationIdentity: Data([0x00, 0x04, 0x11, 0x22, 0x33, 0x44]),
            lastKnownHost: nil
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() }
        )

        await session.connect(explicitHost: nil, allowBLEFallback: false)
        #expect(transport.recordedDiscoverBudgets.count == 1)
        #expect(transport.recordedDiscoverBudgets[0] != nil)
        // Stopped after candidate 1 exhausted the unified 24 s budget (never tried .202 or .203).
        #expect(transport.recordedOpenAttempts.map(\.host) == ["192.168.8.201"])
        #expect(transport.recordedOpenAttempts[0].budget != nil)
    }

    @Test("Shared sweep triggers retry when a concurrent caller excludes the only fast-pass hit")
    @MainActor
    func sharedSweepEvaluatesRetryPerCallerExclusions() async throws {
        // /29 subnet: .1 local, .6 claimed, .2 answers on fast pass (excluded by cam2),
        // .5 answers only on retry.
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        var reports: [DJILANDiscoveryPassReport] = []

        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, timeout in
                try? await Task.sleep(for: .milliseconds(25))
                if host == "192.168.8.2" {
                    return .ready
                }
                if timeout >= .milliseconds(1500), host == "192.168.8.5" {
                    return .ready
                }
                return .timeout
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 64,
                fastProbeTimeout: .milliseconds(800),
                retryBatchSize: 2,
                retryProbeTimeout: .milliseconds(1500),
                enableLowConcurrencyRetry: true
            ),
            onReport: { reports.append($0) }
        )

        let cam1 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6"]) }
        await Task.yield()
        let cam2 = Task { @MainActor in try await sweeper.discover(excluding: ["192.168.8.6", "192.168.8.2"]) }

        let r1 = try await cam1.value
        let r2 = try await cam2.value
        #expect(r1 == ["192.168.8.2", "192.168.8.5"])
        #expect(r2 == ["192.168.8.5"])
        #expect(reports.count == 2)
        #expect(reports[0].kind == .fast)
        #expect(reports[1].kind == .lowConcurrencyRetry)
    }

    @Test("Mid-batch ready hit and Local Network denial are recorded immediately before slow batch siblings finish")
    @MainActor
    func midBatchHitRecordedBeforeSlowSiblingsFinish() async throws {
        let clock = DiscoveryManualClock()
        let hitYielded = AsyncStream<Void>.makeStream()
        // Single batch of 4 hosts (.2..5): .2 answers immediately while .3/.4/.5 hang until cancelled.
        let route = DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.1", netmask: "255.255.255.248")
        let sweeper = DJILANSharedSweeper(
            routeProvider: { [route] },
            probe: { host, _, _ in
                if host == "192.168.8.2" {
                    return .ready
                }
                if host == "192.168.8.3" {
                    // Let .2 finish and record before triggering budget expiry while .3 is still waiting.
                    try? await Task.sleep(for: .milliseconds(25))
                    hitYielded.continuation.yield(())
                }
                try? await Task.sleep(for: .seconds(5))
                return Task.isCancelled ? .cancelled : .timeout
            },
            policy: DJILANSweepPolicy(
                fastBatchSize: 64,
                fastProbeTimeout: .milliseconds(500),
                enableLowConcurrencyRetry: false
            ),
            now: { clock.now() },
            sleep: { _ in
                for await _ in hitYielded.stream { break }
                clock.advance(milliseconds: 5_000)
            }
        )

        let budget = DJILANDiscoveryBudget(startingAt: clock.now(), duration: .seconds(1))
        let partial = try await sweeper.discover(excluding: [], budget: budget)
        hitYielded.continuation.finish()
        #expect(partial == ["192.168.8.2"])
    }

    @Test("Direct routes allow non-RFC 1918 studio VLANs while automatic discovery stays strictly RFC 1918 and excludes link-local")
    func directRoutesOutsideRFC1918StillExcludeLinkLocal() {
        let snapshots: [DJILANInterfaceSnapshot] = [
            .init(name: "en0", ipv4: "100.64.10.5", netmask: "255.255.255.0", isUp: true),
            .init(name: "en1", ipv4: "169.254.12.34", netmask: "255.255.0.0", isUp: true),
            .init(name: "pdp_ip0", ipv4: "100.64.20.5", netmask: "255.255.255.0", isUp: true),
        ]
        // Automatic discovery requires RFC 1918 -> none eligible.
        #expect(DJILANInterfacePicker.selectStationRoutes(from: snapshots, requirePrivateRFC1918: true).isEmpty)
        // Direct/manual IP connections allow non-RFC 1918 en0 while still rejecting link-local and cellular.
        let direct = DJILANInterfacePicker.selectStationRoutes(from: snapshots, requirePrivateRFC1918: false)
        #expect(direct.map(\.interfaceName) == ["en0"])
        #expect(direct[0].ipv4 == "100.64.10.5")
    }
}
