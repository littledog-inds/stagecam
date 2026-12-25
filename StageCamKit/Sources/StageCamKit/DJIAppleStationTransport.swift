#if os(iOS)
import Foundation
import Network
import OpenCineCore
import OpenCineDJI
import OpenCineDJIApple
import OpenCineMedia
import os

/// Read-only `StationHostPath` over active private-LAN IPv4 interfaces (`en0` Wi-Fi preferred
/// when up, plus `en*` USB-C Ethernet adapters on iPad). Never calls `NEHotspotConfigurationManager`
/// because the iPad is already connected to the show router.
@MainActor
private final class LocalWiFiStationHostPath: StationHostPath {
    /// Private RFC 1918 `en*` routes used for automatic subnet discovery.
    func stationRoutes() -> [DJILANRoute] {
        DJILANInterfacePicker.currentStationRoutes()
    }

    /// Active `en*` routes eligible for direct/manual IP connections (prefers RFC 1918 private
    /// routes first, then permits non-RFC 1918 unicast studio VLANs).
    func directRoutes() -> [DJILANRoute] {
        DJILANInterfacePicker.currentDirectRoutes()
    }

    func route(toward host: String?) -> DJILANRoute? {
        let routes = directRoutes()
        if let host, let matching = DJILANInterfacePicker.route(reaching: host, in: routes) {
            return matching
        }
        return routes.first
    }

    func address(hotspot: Bool) -> String? {
        if hotspot {
            return DjiAppleSharedWiFiPath.address(hotspot: true)
        }
        return directRoutes().first?.ipv4
    }

    func address(hotspot: Bool, toward host: String?) -> String? {
        if hotspot {
            return DjiAppleSharedWiFiPath.address(hotspot: true)
        }
        return route(toward: host)?.ipv4
    }

    func netmask(hotspot: Bool) -> String? {
        if hotspot {
            return DjiAppleSharedWiFiPath.netmask(hotspot: true)
        }
        return directRoutes().first?.netmask
    }

    func join(_ network: StationNetwork) async throws -> String? {
        guard let ip = address(hotspot: network.hotspot) else {
            throw DJIStationError.noLocalStationNetwork
        }
        return ip
    }
}

/// Real `DJIDatalinkHandle` over OpenCine's `DjiAppleDatalink`.
@MainActor
final class DJIAppleDatalinkHandle: DJIDatalinkHandle {
    let host: String
    private let datalink: DjiAppleDatalink
    private var initialAccessUnits: [[UInt8]]
    private var outboundPreviewFrameTap: (@MainActor (Duml.Frame, UInt16?) -> Void)?

    init(host: String, datalink: DjiAppleDatalink, initialAccessUnits: [[UInt8]] = []) {
        self.host = host
        self.datalink = datalink
        self.initialAccessUnits = initialAccessUnits
    }

    func consumeInitialAccessUnits() -> [[UInt8]] {
        let captured = initialAccessUnits
        initialAccessUnits = []
        return captured
    }

    var commandOwner: DJICommandOwner { datalink.commandOwner }
    var isFlowHealthy: Bool { datalink.isFlowHealthy }
    var isClosed: Bool { datalink.isClosed }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        let seq = datalink.send(frame)
        return datalink.lastWriteLanded == false ? nil : seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        if case .queued(let seq) = datalink.send(frame, admission: admission) {
            return seq
        }
        return nil
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        let ingress = datalink.incidentIngress
        return DJIDatalinkMetrics(
            receivedDatagrams: ingress.receivedDatagrams,
            receiveErrors: ingress.receiveErrors,
            lastDatagramAge: ingress.lastDatagramAge
        )
    }

    func keepalive() {
        datalink.keepalive()
    }

    func close() {
        // Hard rule: never send stop-record on disconnect/close.
        outboundPreviewFrameTap = nil
        datalink.setMediaBrowsing(false)
        datalink.onAccessUnit = nil
        datalink.onVideoDiscontinuity = nil
        datalink.onMediaFrame = nil
        datalink.close()
    }

    func setOutboundPreviewFrameTap(_ tap: (@MainActor (Duml.Frame, UInt16?) -> Void)?) {
        outboundPreviewFrameTap = tap
    }

    private func sendPreviewFrame(_ frame: Duml.Frame) {
        let seq = datalink.send(frame)
        if datalink.lastWriteLanded != false, let tap = outboundPreviewFrameTap {
            tap(frame, seq)
        }
    }

    func startLiveView(model: CameraModel) {
        guard !datalink.isClosed else { return }
        if model.usesNanoLiveViewGate {
            sendPreviewFrame(Commands.nanoLiveViewGate(start: true))
        }
        if model.isPocket3 {
            // Hardware-verified against Kaze `POCKET3_DUML_PROTOCOL.md` §12:
            // Pocket 3 H.264/AVC live view uses `09/A8` receiver `0x41` (type 0x01, id 2), paired
            // with `01/01 START` and `01/01 IDLE`. Only invoked when confirmed stopped / idle;
            // warm VideoToolbox decoding keeps Woodstock live during recording with zero commands.
            let start0101 = Duml.Frame(
                sender: Duml.senderApp,
                receiver: Duml.rxCamera,
                seq: 0,
                flags: Duml.flagNotify,
                cmdSet: 0x01,
                cmdId: 0x01,
                payload: [0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x05, 0x01]
            )
            let idle0101 = Duml.Frame(
                sender: Duml.senderApp,
                receiver: Duml.rxCamera,
                seq: 0,
                flags: Duml.flagNotify,
                cmdSet: 0x01,
                cmdId: 0x01,
                payload: [0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04, 0x01]
            )
            sendPreviewFrame(Commands.liveViewPrepare())
            sendPreviewFrame(start0101)
            datalink.startLiveView(receiver: Commands.liveViewEnableReceiverNano)
            if let tap = outboundPreviewFrameTap {
                // `DjiAppleDatalink.startLiveView` allocates its own internal sequence number;
                // report `nil` instead of fabricating `0`.
                tap(Commands.liveViewEnable(seq: 0, receiver: Commands.liveViewEnableReceiverNano), nil)
            }
            sendPreviewFrame(idle0101)
            return
        }
        if model.sendsLiveViewPrepare {
            sendPreviewFrame(Commands.liveViewPrepare())
        }
        datalink.startLiveView(receiver: model.liveViewEnableReceiver)
        if let tap = outboundPreviewFrameTap {
            tap(Commands.liveViewEnable(seq: 0, receiver: model.liveViewEnableReceiver), nil)
        }
    }

    func recoverStalledLiveView(model: CameraModel) {
        guard !datalink.isClosed else { return }
        // Pocket 4 Pro can stop video after ~10 s while telemetry continues until registration renews.
        // Never call reRegister() on Pocket 3 — repeated 00/81 + 00/88 re-registrations wedge
        // Pocket 3's DUML command channel and cause 02/02 Stop Recording timeouts.
        if !model.isPocket3 {
            datalink.reRegister()
        }
        startLiveView(model: model)
    }

    func stopLiveView(model: CameraModel) {
        guard !datalink.isClosed else { return }
        if model.usesNanoLiveViewGate {
            sendPreviewFrame(Commands.nanoLiveViewGate(start: false))
        }
    }

    func setVideoCallbacks(
        onAccessUnit: (@MainActor ([UInt8]) -> Void)?,
        onDiscontinuity: (@MainActor () -> Void)?
    ) {
        datalink.onAccessUnit = onAccessUnit
        datalink.onVideoDiscontinuity = onDiscontinuity
    }

    func setMediaBrowsing(_ browsing: Bool) {
        datalink.setMediaBrowsing(browsing)
    }

    var mediaIngressSlot: DjiAppleMediaIngressSlot? {
        datalink.mediaIngress
    }

    func setMediaFrameHandler(_ handler: (@MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void)?) {
        datalink.onMediaFrame = handler
    }
}

/// Pocket 4 Pro (`0x0022`) BLE commissioning link built on OpenCine's public
/// `DjiAppleBluetoothLink`.
///
/// Why this exists alongside `DJIStationCommissioner`:
/// 1. Pinned OpenCine's `DJIStationCommissioner` hides its internal provisioner and answers only
///    `0x07/0x46` (leaving a sleeping folded Pocket 4 Pro parked on `0x00/0x2B` `04 00`).
/// 2. OpenCine's `DjiAppleMultiviewProvisioner.connect(_:)` subscribes to `ble.frames` only *after*
///    `ble.connect(_:)` returns, which drops any early `0x00/0x2B` notifications emitted between
///    CCCD notify enable and pairing-arm write completion.
///
/// Subscribing to `ble.frames` *before* `ble.connect(_:)` buffers early notifications inside the
/// `AsyncStream`, and starting the frame router immediately after `ble.connect(_:)` completes drains
/// every buffered and subsequent `0x00/0x2B` request through `DJIPocket4ProWakeResponder` without
/// colliding with the in-flight `fff4` pairing-arm `.withResponse` write.
///
/// Strictly instantiated ONLY when `DJIPocket4ProWake.isEligible` passes for explicit `0x0022`.
/// All non-`0x0022` models (Action 6, Pocket 3, Osmo Nano, Pocket 4) continue through
/// `DJIStationCommissioner` unchanged and never emit `0x00/0x2B` wake replies.
@MainActor
private final class Pocket4ProWakeStationCommission: StationCommission {
    private let camera: DjiAppleSighting
    private let ble: DjiAppleBluetoothLink
    private let host: DjiAppleTransportHost
    private let hostPath: any StationHostPath
    private var wakeResponder: DJIPocket4ProWakeResponder
    private var router: Task<Void, Never>?
    private var keepalive: Task<Void, Never>?
    private var replies: [UInt16: Duml.Frame] = [:]
    private var pendingPairSeqs: Set<UInt16> = []
    private var pairingStarted = false
    private var sequence: UInt16 = 1200
    private var approved = false
    private var closed = false
    private var connectingBLE = false
    private var connectCancellation: Task<Void, Never>?

    init(
        camera: DjiAppleSighting,
        wakeResponder: DJIPocket4ProWakeResponder,
        host: DjiAppleTransportHost,
        hostPath: any StationHostPath
    ) {
        self.camera = camera
        self.ble = DjiAppleBluetoothLink(allowsConcurrentCameras: true, host: host)
        self.host = host
        self.hostPath = hostPath
        self.wakeResponder = wakeResponder
    }

    private func nextSequence() -> UInt16 {
        sequence &+= 1
        return sequence
    }

    private func send(_ frame: Duml.Frame) {
        guard !closed else { return }
        ble.send(frame)
    }

    private func exchange(_ frame: Duml.Frame, timeout: TimeInterval = 12) async throws -> Duml.Frame {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        replies.removeValue(forKey: frame.seq)
        send(frame)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            if let reply = replies.removeValue(forKey: frame.seq),
               reply.cmdSet == frame.cmdSet,
               reply.cmdId == frame.cmdId
            {
                return reply
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw MultiviewFailure.timeout
    }

    func connect(pairingTimeout: TimeInterval = 90) async throws {
        let powerDeadline = Date().addingTimeInterval(8)
        while !ble.isPoweredOn && Date() < powerDeadline {
            guard !closed else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard ble.isPoweredOn else { throw MultiviewFailure.unavailable }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }

        // Subscribe to inbound DUML notifications and start the router BEFORE GATT connect so any
        // early `0x00/0x2B` sleeping wake request arriving right after CCCD enable is buffered
        // without transmitting while the `fff4` pairing-arm write is in flight.
        wakeResponder.beginPreHandshakeBuffering()
        let frames = ble.frames
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            router = Task { [weak self] in
                started.resume()
                for await frame in frames {
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    self.routeInboundFrame(frame)
                }
            }
        }

        connectingBLE = true
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await ble.connect(camera)
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.connectingBLE else { return }
                    self.connectCancellation = Task { await self.ble.disconnectAndWait() }
                }
            }
            connectingBLE = false
        } catch {
            connectingBLE = false
            await connectCancellation?.value
            connectCancellation = nil
            throw error
        }
        await connectCancellation?.value
        connectCancellation = nil
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }

        // Flush one MainQueue turn so any notification yielded right before `didWriteValueFor fff4`
        // finishes entering `wakeResponder`'s pre-handshake buffer, then synchronously emit all
        // buffered `0xC0` wake replies *before* queueing `sessionWake` and `SetPairingPIN`.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { cont.resume() }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }

        let earlyReplies = wakeResponder.completeHandshakeAndDrain { self.send($0) }
        for reply in earlyReplies {
            host.journal(
                "multiview: Pocket 4 Pro (0x0022) sleeping BLE wake reply 00/2B seq=\(reply.seq) sent (pre-pairing)"
            )
        }

        send(Commands.sessionWake(id: nextSequence()))
        let pair = Commands.setPairingPin(pin: camera.model.pairingToken, id: nextSequence())
        pendingPairSeqs.insert(pair.seq)
        pairingStarted = true
        send(pair)
        let deadline = Date().addingTimeInterval(pairingTimeout)
        while !approved && Date() < deadline {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            for seq in pendingPairSeqs {
                if let response = replies.removeValue(forKey: seq) {
                    if try MultiviewPairing.acceptsReply(response, sequence: seq) {
                        approved = true
                        break
                    }
                }
            }
            if !approved {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard approved else { throw MultiviewFailure.timeout }

        keepalive = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.closed else { return }
                self.send(Commands.sessionKeepalive(id: self.nextSequence()))
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func routeInboundFrame(_ frame: Duml.Frame) {
        if let reply = wakeResponder.handleIncomingFrame(frame, send: { self.send($0) }) {
            host.journal(
                "multiview: Pocket 4 Pro (0x0022) sleeping BLE wake reply 00/2B seq=\(reply.seq) sent"
            )
            // If the initial SetPairingPIN was queued before the sleeping camera emitted its
            // 00/2B wake request, re-send SetPairingPIN right after the wake reply.
            if pairingStarted, !approved {
                let retryPair = Commands.setPairingPin(
                    pin: camera.model.pairingToken,
                    id: nextSequence()
                )
                pendingPairSeqs.insert(retryPair.seq)
                send(retryPair)
            }
        }
        guard wakeResponder.isHandshakeReady else { return }
        if frame.cmdSet == 7, frame.cmdId == 0x46, frame.flags & 128 == 0 {
            send(Commands.pairApprovalAck(seq: frame.seq))
            approved = true
        } else if frame.flags & 128 != 0 {
            if replies.count > 128 { replies.removeAll() }
            replies[frame.seq] = frame
        }
    }

    func identity() async throws -> [UInt8] {
        try await exchange(Commands.getWifiSsid(id: nextSequence())).payload
    }

    func join(
        _ network: StationNetwork,
        identity: [UInt8],
        experimental: Bool,
        progress: @escaping @MainActor (String) -> Void,
        verifyOnNetwork: @escaping @MainActor () async throws -> Bool
    ) async throws -> StationCommissionOutcome {
        var join = StationJoin(
            model: camera.model,
            ssid: network.ssid,
            password: network.password,
            hotspot: network.hotspot
        )
        join.experimental = experimental
        let outcome = try await join.run(
            identity: identity,
            exchange: { [weak self] frame, timeout in
                guard let self else { throw CancellationError() }
                return try await self.exchange(frame, timeout: timeout)
            },
            send: { [weak self] frame in
                self?.send(frame)
            },
            next: { [weak self] in
                self?.nextSequence() ?? 0
            },
            status: progress,
            hotspotReady: { [hostPath] in
                hostPath.address(hotspot: true) != nil
            },
            verifyOnNetwork: verifyOnNetwork,
            log: { [host] line in
                host.journal("multiview: \(line)")
            }
        )
        return outcome == .verified ? .verified : .joined
    }

    func close() {
        closed = true
        pairingStarted = false
        pendingPairSeqs.removeAll()
        keepalive?.cancel()
        keepalive = nil
        router?.cancel()
        router = nil
        ble.disconnect()
        replies.removeAll()
    }
}

/// Real iOS DJI station transport built strictly on OpenCine's public `OpenCineDJIApple` APIs.
@MainActor
public final class DJIAppleStationTransport: DJIStationTransport {
    nonisolated private static let probeQueue = DispatchQueue(
        label: "com.littledoginds.stagecam.lanprobe",
        qos: .utility,
        attributes: .concurrent
    )

    private let host: DjiAppleTransportHost
    private let hostPath: LocalWiFiStationHostPath
    private let commissioner: DJIStationCommissioner
    private var bleScanner: DjiAppleBluetoothLink?
    private var scanGeneration = 0
    private var activeScanTask: Task<Void, Never>?
    private var activeScanContinuation: AsyncStream<DJIBLEScanEvent>.Continuation?
    private let sharedSweeper: DJILANSharedSweeper

    public init(logSubsystem: String = "com.littledoginds.stagecam") {
        let transportHost = DjiAppleTransportHost(
            logSubsystem: logSubsystem,
            journal: { line in
                // Drop 1 Hz heartbeat/delivery noise so connection, BLE, preset, and live-view
                // diagnostics are never rotated out of the 256 KB rolling session.log.
                if line.hasPrefix("flip: ") || line.hasPrefix("feed: delivery ") {
                    return
                }
                SessionLogStore.shared.append("dji", line)
            }
        )
        let localHostPath = LocalWiFiStationHostPath()
        self.host = transportHost
        self.hostPath = localHostPath
        self.commissioner = DJIStationCommissioner(host: transportHost, hostPath: localHostPath)
        self.sharedSweeper = DJILANSharedSweeper(
            routeProvider: { [weak localHostPath] in
                localHostPath?.stationRoutes() ?? []
            },
            probe: { remoteHost, route, timeout in
                await Self.probeTCP7001(
                    host: remoteHost,
                    localAddress: route.ipv4,
                    timeout: timeout
                )
            },
            onReport: { report in
                transportHost.journal(report.logLine)
                if report.localNetworkDenied {
                    transportHost.localNetworkEvidence(.denied, "lan-discovery")
                } else if !report.candidateHosts.isEmpty {
                    transportHost.localNetworkEvidence(.allowed, "lan-discovery")
                }
            }
        )
    }

    public func localStationAddress() -> String? {
        hostPath.address(hotspot: false)
    }

    public func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        try await discoverCandidateHosts(excluding: excluding, budget: nil)
    }

    public func discoverCandidateHosts(
        excluding: Set<String>,
        budget: DJILANDiscoveryBudget?
    ) async throws -> [String] {
        try await sharedSweeper.discover(excluding: excluding, budget: budget)
    }

    public func probeHost(_ host: String) async -> Bool {
        await probeHostOutcome(host) == .ready
    }

    public func probeHostOutcome(_ remoteHost: String) async -> DJILANProbeOutcome {
        guard StationSubnet.validAddress(remoteHost) else {
            return .failedOther
        }
        guard let route = hostPath.route(toward: remoteHost) else {
            return .failedOther
        }
        let outcome = await Self.probeTCP7001(
            host: remoteHost,
            localAddress: route.ipv4,
            timeout: .milliseconds(800)
        )
        if outcome == .waitingLocalNetworkDenied {
            host.localNetworkEvidence(.denied, "lan-probe")
            host.journal(
                "lan-probe: host=\(remoteHost) iface=\(route.interfaceName) local=\(route.ipv4) outcome=\(outcome.rawValue)"
            )
        } else if outcome == .ready {
            host.localNetworkEvidence(.allowed, "lan-probe")
        } else {
            host.journal(
                "lan-probe: host=\(remoteHost) iface=\(route.interfaceName) local=\(route.ipv4) outcome=\(outcome.rawValue)"
            )
        }
        return outcome
    }

    public func openDatalink(
        host remoteHost: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        try await openDatalink(
            host: remoteHost,
            model: model,
            expectedIdentity: expectedIdentity,
            budget: nil,
            onFrame: onFrame
        )
    }

    public func openDatalink(
        host remoteHost: String,
        model: CameraModel,
        expectedIdentity: Data?,
        budget: DJILANDiscoveryBudget?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard StationSubnet.validAddress(remoteHost) else {
            throw DJIStationError.invalidHost(remoteHost)
        }
        guard hostPath.route(toward: remoteHost) != nil else {
            throw DJIStationError.noLocalStationNetwork
        }
        if let budget, budget.isExpired() {
            throw DJIStationError.cameraNotFoundOnNetwork
        }

        let datalink = DjiAppleDatalink(
            port: UInt16(model.datalinkPort),
            tcpPoke: model.tcpPoke,
            pairingToken: model.pairingToken,
            stationHost: remoteHost,
            stationHotspot: false,
            subscriptionKeys: Commands.subscriptionKeys(for: model),
            host: host,
            stationLocalAddress: { [weak hostPath] hotspot in
                hostPath?.address(hotspot: hotspot, toward: remoteHost)
            }
        )

        // Preserve a bounded sequence of initial access units (parameter sets + initial IDR +
        // immediate reference frames) captured during handshake / verifyIdentity() so no-periodic-GOP
        // cameras like Osmo Pocket 3 never lose their opening IDR before adoptDatalink starts.
        // If the 60-AU / 4 MB cap overflows during a slow handshake, retain the latest complete
        // parameter sets separately and resume capture at the next random-access keyframe.
        // Discarded on identity mismatch.
        var latestParameterSets: [UInt8]?
        var handshakeCodec: LiveVideoFrameParser.Codec?
        var handshakeAUs: [[UInt8]] = []
        var handshakeBytes = 0
        var awaitingFreshKeyframeAfterOverflow = false
        let maxHandshakeAUs = 60
        let maxHandshakeBytes = 4 * 1024 * 1024
        datalink.onAccessUnit = { annexB in
            if let detectedCodec = LiveVideoFrameParser.detectCodec(in: annexB) {
                handshakeCodec = detectedCodec
            }
            if let params = LiveVideo.parameterSetAnnexB(annexB) {
                latestParameterSets = params
            }
            let hasKeyframe = LiveVideoFrameParser.containsRandomAccessKeyframe(
                annexB,
                knownCodec: handshakeCodec
            )
            if awaitingFreshKeyframeAfterOverflow {
                guard hasKeyframe else { return }
                awaitingFreshKeyframeAfterOverflow = false
                handshakeAUs.removeAll()
                handshakeBytes = 0
            }
            if handshakeAUs.isEmpty {
                guard latestParameterSets != nil || hasKeyframe else { return }
            }
            if handshakeAUs.count < maxHandshakeAUs && (handshakeBytes + annexB.count) <= maxHandshakeBytes {
                handshakeAUs.append(annexB)
                handshakeBytes += annexB.count
            } else if hasKeyframe && annexB.count <= maxHandshakeBytes {
                handshakeAUs = [annexB]
                handshakeBytes = annexB.count
                awaitingFreshKeyframeAfterOverflow = false
            } else {
                handshakeAUs.removeAll()
                handshakeBytes = 0
                awaitingFreshKeyframeAfterOverflow = true
            }
        }

        if let expectedIdentity, !expectedIdentity.isEmpty {
            do {
                let matched = try await verifyIdentity(
                    datalink: datalink,
                    remoteHost: remoteHost,
                    expectedIdentity: [UInt8](expectedIdentity),
                    budget: budget
                )
                guard matched else {
                    datalink.onAccessUnit = nil
                    datalink.close()
                    if let budget, budget.isExpired() {
                        throw DJIStationError.cameraNotFoundOnNetwork
                    }
                    throw DJIStationError.identityMismatch(remoteHost)
                }
                // Only forward status frames to the session AFTER 07/07 identity matches.
                datalink.onStatusFrame = onFrame
                datalink.completeRegistration()
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                throw Self.mapDatalinkError(error)
            }
        } else {
            datalink.onStatusFrame = onFrame
            var timedOutByBudget = false
            var openBudgetTask: Task<Void, Never>?
            if let budget {
                guard let remaining = budget.clampedDuration(budget.remaining()) else {
                    datalink.onAccessUnit = nil
                    datalink.close()
                    throw DJIStationError.cameraNotFoundOnNetwork
                }
                openBudgetTask = Task { @MainActor [weak datalink] in
                    do {
                        try await hostSleep(for: remaining)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    timedOutByBudget = true
                    datalink?.close()
                }
            }
            defer { openBudgetTask?.cancel() }
            do {
                try await datalink.open(identityOnly: false)
            } catch is CancellationError {
                datalink.onAccessUnit = nil
                datalink.close()
                try Task.checkCancellation()
                if timedOutByBudget {
                    throw DJIStationError.cameraNotFoundOnNetwork
                }
                throw CancellationError()
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                if timedOutByBudget {
                    throw DJIStationError.cameraNotFoundOnNetwork
                }
                throw Self.mapDatalinkError(error)
            }
        }
        var initialAUs: [[UInt8]] = []
        if let params = latestParameterSets {
            initialAUs.append(params)
        }
        initialAUs.append(contentsOf: handshakeAUs)
        return DJIAppleDatalinkHandle(
            host: remoteHost,
            datalink: datalink,
            initialAccessUnits: initialAUs
        )
    }

    public func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        stopBLEScan()
        let link = bleScanner ?? DjiAppleBluetoothLink(allowsConcurrentCameras: true, host: host)
        bleScanner = link
        scanGeneration += 1
        let myGen = scanGeneration

        return AsyncStream { continuation in
            self.activeScanContinuation = continuation
            let task = Task { @MainActor [weak self, weak link] in
                guard let self, let link, self.scanGeneration == myGen else {
                    continuation.finish()
                    return
                }
                let poweredOn = await link.waitUntilPoweredOn(timeout: .seconds(10))
                guard !Task.isCancelled, self.scanGeneration == myGen else {
                    continuation.finish()
                    return
                }
                guard poweredOn else {
                    continuation.yield(.unavailable(link.unavailableReason))
                    continuation.finish()
                    return
                }
                let source = link.scan()
                for await sighting in source {
                    guard !Task.isCancelled, self.scanGeneration == myGen else { break }
                    continuation.yield(
                        .discovered(
                            DJIDiscoveredCamera(
                                id: sighting.id,
                                name: sighting.name,
                                modelName: sighting.model.name,
                                modelId: sighting.modelId
                            )
                        )
                    )
                }
                continuation.finish()
            }
            self.activeScanTask = task
            continuation.onTermination = { [weak self, weak link] _ in
                task.cancel()
                Task { @MainActor in
                    guard let self, self.scanGeneration == myGen else { return }
                    self.activeScanTask = nil
                    self.activeScanContinuation = nil
                    link?.stopScan()
                }
            }
        }
    }

    public func stopBLEScan() {
        scanGeneration += 1
        activeScanTask?.cancel()
        activeScanTask = nil
        activeScanContinuation?.finish()
        activeScanContinuation = nil
        bleScanner?.stopScan()
    }

    public func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        stopBLEScan()
        let model = CameraModel.resolve(modelId: camera.modelId, name: camera.name)
        let sighting = DjiAppleSighting(
            id: camera.id,
            name: camera.name,
            model: model,
            modelId: camera.modelId
        )
        let commission: any StationCommission
        let identity: [UInt8]
        do {
            let first = try await connectStationCommission(
                sighting,
                discovered: camera,
                progress: progress
            )
            do {
                identity = try await first.identity()
                commission = first
            } catch {
                first.close()
                guard let failure = error as? MultiviewFailure, failure == .timeout else {
                    throw error
                }
                // A camera stuck in a stale station-mode session (observed on Pocket 3) ignores
                // 07/07 over BLE until 07/48 00 resets its Wi-Fi chip back to AP mode.
                // `first.close()` begins BLE teardown asynchronously; if iOS takes >1 s to finish
                // disconnecting, the first restore attempt can fail (CBError 7), so retry once.
                try Task.checkCancellation()
                progress("Resetting camera Wi-Fi mode over Bluetooth…")
                host.journal("multiview: 07/07 timed out on \(camera.name); sending 07/48 00 AP reset before retry")
                try await Task.sleep(for: .seconds(1.5))
                try Task.checkCancellation()
                let record = StationCameraRecord(id: camera.id, name: camera.name, modelId: camera.modelId)
                var resetResult = await commissioner.restoreAccessPoint(record)
                if resetResult != .restored {
                    try Task.checkCancellation()
                    host.journal("multiview: first 07/48 00 reset did not succeed on \(camera.name); waiting for BLE teardown and retrying once")
                    try await Task.sleep(for: .seconds(2))
                    try Task.checkCancellation()
                    resetResult = await commissioner.restoreAccessPoint(record)
                }
                guard resetResult == .restored else { throw error }
                try await Task.sleep(for: .seconds(3))
                try Task.checkCancellation()
                progress("Retrying Bluetooth Wi-Fi join…")
                let retry = try await connectStationCommission(
                    sighting,
                    discovered: camera,
                    progress: progress
                )
                do {
                    identity = try await retry.identity()
                    commission = retry
                } catch {
                    retry.close()
                    throw error
                }
            }
        }
        var commissionOpen = true
        defer {
            if commissionOpen {
                commission.close()
            }
        }
        let network = StationNetwork(ssid: ssid, password: password, hotspot: false)

        var verifiedHost: String?
        let outcome: StationCommissionOutcome
        do {
            outcome = try await commission.join(
                network,
                identity: identity,
                experimental: false,
                progress: progress,
                verifyOnNetwork: { [weak self] in
                    guard let self else { return false }
                    // Bound the pre-join LAN verification probe with one monotonic deadline so
                    // non-DJI hosts answering TCP 7001 cannot hold BluetoothSerialGate for minutes.
                    let probeBudget = DJILANDiscoveryBudget(duration: .seconds(12))
                    do {
                        if let host = try await self.probeForIdentity(
                            identity,
                            model: model,
                            excludingHosts: excludingHosts,
                            budget: probeBudget
                        ) {
                            verifiedHost = host
                            return true
                        }
                        return false
                    } catch let error as DJIStationError where error.isPermanentPermissionOrSubnetError {
                        // Wrap permanent Local Network / subnet errors in `StationVerifyFinal` so
                        // OpenCine's `StationJoin` BLE timeout fallback propagates instead of swallowing.
                        throw StationVerifyFinal(error)
                    }
                }
            )
        } catch let final as StationVerifyFinal {
            throw final.reason
        }

        // Match OpenCine's MultiviewCoordinator: close the BLE commissioning link BEFORE LAN
        // discovery so the camera's combo BT/Wi-Fi radio is free to finish DHCP and open TCP 7001.
        commission.close()
        commissionOpen = false
        host.journal("multiview: BLE closed after join outcome=\(outcome) for \(camera.name); probing LAN")

        // OpenCine's `StationJoin` returns `.joined` directly on a normal `[0, 0]` reply without
        // invoking `verifyOnNetwork`; wait for router DHCP and verify the camera's `07/07` LAN
        // identity so we capture the exact IP for this body without failing a completed join on
        // transient Wi-Fi bounces. If a permanent permission/subnet error occurs AFTER BLE join
        // already succeeded, break immediately and preserve `stationIdentity` alongside
        // `postJoinLANError` so the caller still saves the commissioned camera.
        var postJoinLANError: DJIStationError?
        if outcome == .joined, verifiedHost == nil {
            progress("Waiting for \(camera.name) on \(ssid)…")
            let postJoinBudget = DJILANDiscoveryBudget(duration: .seconds(30))
            var pass = 0
            while !postJoinBudget.isExpired() {
                pass += 1
                try Task.checkCancellation()
                do {
                    if let host = try await probeForIdentity(
                        identity,
                        model: model,
                        excludingHosts: excludingHosts,
                        budget: postJoinBudget
                    ) {
                        verifiedHost = host
                        break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as DJIStationError where error.isPermanentPermissionOrSubnetError {
                    host.journal("multiview: LAN probe pass=\(pass) permanent error=\(error.localizedDescription)")
                    postJoinLANError = error
                    break
                } catch {
                    // Temporary interface loss (`noLocalStationNetwork`) or transient probe errors
                    // stay retryable during the 30 s post-join window so a completed BLE join never
                    // loses the camera's captured identity.
                    host.journal("multiview: LAN probe pass=\(pass) error=\(error.localizedDescription)")
                }
                guard let sleepDuration = postJoinBudget.clampedDuration(.seconds(2)) else { break }
                try await hostSleep(for: sleepDuration)
            }
        }

        return DJICommissionResult(
            verifiedHost: verifiedHost,
            stationIdentity: Data(identity),
            postJoinLANError: postJoinLANError
        )
    }

    public func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        let record = StationCameraRecord(id: bleIdentifier, name: name, modelId: modelId)
        let result = await commissioner.restoreAccessPoint(record)
        return result == .restored
    }

    // MARK: - Private helpers

    /// Connects BLE commissioning for `sighting`. Strictly for verified Osmo Pocket 4 Pro (`0x0022`),
    /// opens `Pocket4ProWakeStationCommission`, which subscribes to `DjiAppleBluetoothLink.frames`
    /// before GATT connect and replies to sleeping `0x00/0x2B` (`flags=0x40`, `04 00`) requests via
    /// `DJIPocket4ProWakeResponder`. All non-`0x0022` models delegate directly to `DJIStationCommissioner`.
    private func connectStationCommission(
        _ sighting: DjiAppleSighting,
        discovered: DJIDiscoveredCamera,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> any StationCommission {
        guard DJIPocket4ProWake.isEligible(camera: discovered),
              DJIPocket4ProWake.isEligible(model: sighting.model, modelId: sighting.modelId)
        else {
            return try await commissioner.connect(sighting, progress: progress)
        }
        let wakeResponder = DJIPocket4ProWakeResponder(
            model: sighting.model,
            modelId: sighting.modelId
        )
        let commission = Pocket4ProWakeStationCommission(
            camera: sighting,
            wakeResponder: wakeResponder,
            host: host,
            hostPath: hostPath
        )
        do {
            try await commission.connect()
        } catch {
            commission.close()
            throw error
        }
        return commission
    }

    private static func mapDatalinkError(_ error: Error) -> Error {
        if case DjiAppleDatalink.DatalinkError.localNetworkDenied = error {
            return DJIStationError.localNetworkDenied
        }
        return error
    }

    private struct ProbeStateBox: Sendable {
        struct State: Sendable {
            var settled = false
            var continuation: CheckedContinuation<DJILANProbeOutcome, Never>?
            var bufferedOutcome: DJILANProbeOutcome?
            var observedWaiting: DJILANProbeOutcome?
            var timeoutTask: Task<Void, Never>?
        }
        let lock = OSAllocatedUnfairLock(initialState: State())
    }

    nonisolated private static func errorFacts(from error: NWError?, path: NWPath?) -> DJILANProbeErrorFacts {
        var posixCode: Int32?
        var dnsCode: Int32?
        if let error {
            switch error {
            case .posix(let code):
                posixCode = code.rawValue
            case .dns(let code):
                dnsCode = code
            default:
                break
            }
        }
        let pathDenied = DjiAppleLocalNetwork.isDenied(error, path: path)
        return DJILANProbeErrorFacts(
            posixCode: posixCode,
            dnsCode: dnsCode,
            pathLocalNetworkDenied: pathDenied
        )
    }

    /// Event-driven TCP `7001` probe using `NWConnection.stateUpdateHandler` (zero 50 ms polling).
    /// Classifies `.ready`, `.refused`, `.timeout`, `.waitingLocalNetworkDenied`, `.waitingOther`,
    /// `.failedOther`, and `.cancelled`, settling immediately on Local Network denial or cancellation.
    nonisolated private static func probeTCP7001(
        host remoteHost: String,
        localAddress: String,
        timeout: Duration
    ) async -> DJILANProbeOutcome {
        if Task.isCancelled { return .cancelled }
        guard timeout > .zero else { return .timeout }

        let params = NWParameters.tcp
        params.prohibitedInterfaceTypes = [.cellular]
        params.requiredLocalEndpoint = .hostPort(host: .init(localAddress), port: .any)
        let connection = NWConnection(host: .init(remoteHost), port: 7001, using: params)
        let box = ProbeStateBox()
        let queue = probeQueue

        @Sendable func finish(_ outcome: DJILANProbeOutcome) {
            let (cont, timer): (CheckedContinuation<DJILANProbeOutcome, Never>?, Task<Void, Never>?) =
                box.lock.withLock { state in
                    guard !state.settled else { return (nil, nil) }
                    state.settled = true
                    let c = state.continuation
                    state.continuation = nil
                    if c == nil {
                        state.bufferedOutcome = outcome
                    }
                    let t = state.timeoutTask
                    state.timeoutTask = nil
                    return (c, t)
                }
            timer?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            cont?.resume(returning: outcome)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let immediate: DJILANProbeOutcome? = box.lock.withLock { state in
                    if state.settled {
                        return state.bufferedOutcome ?? .cancelled
                    }
                    state.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                    return
                }
                if Task.isCancelled {
                    finish(.cancelled)
                    return
                }

                let timeoutTask = Task { [weak connection] in
                    do {
                        try await hostSleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let observed = box.lock.withLock { $0.observedWaiting }
                    let pathDenied = DjiAppleLocalNetwork.isDenied(nil, path: connection?.currentPath)
                    finish(
                        DJILANProbeClassifier.classifyTimeout(
                            observedWaiting: observed,
                            pathLocalNetworkDenied: pathDenied
                        )
                    )
                }
                let installed: Bool = box.lock.withLock { state in
                    guard !state.settled else { return false }
                    state.timeoutTask = timeoutTask
                    return true
                }
                guard installed else {
                    timeoutTask.cancel()
                    return
                }

                connection.stateUpdateHandler = { [weak connection] state in
                    switch state {
                    case .ready:
                        finish(.ready)
                    case .cancelled:
                        finish(.cancelled)
                    case .failed(let error):
                        let facts = Self.errorFacts(from: error, path: connection?.currentPath)
                        finish(DJILANProbeClassifier.classifyFailure(facts))
                    case .waiting(let error):
                        let facts = Self.errorFacts(from: error, path: connection?.currentPath)
                        let waitingOutcome = DJILANProbeClassifier.classifyWaiting(facts)
                        if waitingOutcome == .waitingLocalNetworkDenied {
                            finish(.waitingLocalNetworkDenied)
                        } else {
                            box.lock.withLock { s in
                                if s.observedWaiting != .waitingLocalNetworkDenied {
                                    s.observedWaiting = waitingOutcome
                                }
                            }
                        }
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
            }
        } onCancel: {
            finish(.cancelled)
        }
    }

    /// Opens an `identityOnly` datalink, sends `07/07` with explicit dispatch admission, and
    /// correlates reply flags (`0xC0`/`0x80`), opcode (`0x07/0x07`), and wire sequence number
    /// within the shared monotonic `budget`. Never logs raw identity hex.
    private func verifyIdentity(
        datalink: DjiAppleDatalink,
        remoteHost: String,
        expectedIdentity: [UInt8],
        budget: DJILANDiscoveryBudget? = nil
    ) async throws -> Bool {
        if let budget, budget.isExpired() {
            return false
        }

        // Ignore any stray `07/07` frames delivered during datalink open before the query is sent.
        datalink.onStatusFrame = nil

        var timedOutByBudget = false
        var openBudgetTask: Task<Void, Never>?
        if let budget {
            guard let remaining = budget.clampedDuration(budget.remaining()) else { return false }
            openBudgetTask = Task { @MainActor [weak datalink] in
                do {
                    try await hostSleep(for: remaining)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                timedOutByBudget = true
                datalink?.close()
            }
        }
        defer { openBudgetTask?.cancel() }

        do {
            try await datalink.open(identityOnly: true)
        } catch is CancellationError {
            try Task.checkCancellation()
            if timedOutByBudget {
                return false
            }
            throw CancellationError()
        } catch {
            if timedOutByBudget {
                return false
            }
            throw Self.mapDatalinkError(error)
        }
        openBudgetTask?.cancel()
        openBudgetTask = nil

        let result = try await DJIIdentityVerifier.verify(
            expectedIdentity: expectedIdentity,
            timeout: .seconds(8),
            budget: budget,
            installFrameHandler: { handler in
                datalink.onStatusFrame = handler
            },
            clearFrameHandler: {
                datalink.onStatusFrame = nil
            },
            sendQuery: {
                let admission = DJICommandAdmission(owner: datalink.commandOwner, isCurrent: { true })
                if case .queued(let seq) = datalink.send(Commands.getWifiSsid(id: 0), admission: admission) {
                    return seq
                }
                return nil
            }
        )
        if !result.isMatched {
            host.journal(
                DJIIdentityLogRedactor.formatVerifyOutcome(
                    host: remoteHost,
                    result: result,
                    expected: expectedIdentity
                )
            )
        }
        return result.isMatched
    }

    /// Probes subnet candidates for a camera whose LAN `07/07` identity matches `expectedIdentity`
    /// without completing full session registration on the throwaway probe socket, honoring one
    /// unified monotonic `budget` across discovery, datalink open, and `07/07` verification.
    private func probeForIdentity(
        _ expectedIdentity: [UInt8],
        model: CameraModel,
        excludingHosts: Set<String>,
        budget: DJILANDiscoveryBudget? = nil
    ) async throws -> String? {
        if let budget, budget.isExpired() {
            return nil
        }
        // Reserve headroom within the shared monotonic budget for datalink open + 07/07 identity
        // verification so a slow retry pass on a /23 or /22 never starves verification of early hits.
        let discoveryBudget = DJILANDiscoveryBudget.discoverySubBudget(
            from: budget,
            reserveForIdentity: .seconds(6),
            maxDiscoveryDuration: .seconds(16)
        )
        let candidates = try await discoverCandidateHosts(
            excluding: excludingHosts,
            budget: discoveryBudget
        )
        host.journal("station: LAN discovery found \(candidates.count) candidate(s): \(candidates.joined(separator: ", ")) (excluded \(excludingHosts.count))")
        for candidateHost in candidates {
            try Task.checkCancellation()
            if let budget, budget.isExpired() {
                host.journal("station: probe budget exhausted before trying \(candidateHost)")
                break
            }
            let probeLink = DjiAppleDatalink(
                port: UInt16(model.datalinkPort),
                tcpPoke: model.tcpPoke,
                pairingToken: model.pairingToken,
                stationHost: candidateHost,
                stationHotspot: false,
                subscriptionKeys: [],
                host: self.host,
                stationLocalAddress: { [weak hostPath] hotspot in
                    hostPath?.address(hotspot: hotspot, toward: candidateHost)
                }
            )
            defer { probeLink.close() }
            do {
                if try await verifyIdentity(
                    datalink: probeLink,
                    remoteHost: candidateHost,
                    expectedIdentity: expectedIdentity,
                    budget: budget
                ) {
                    host.journal("station: verified \(model.name) at \(candidateHost)")
                    return candidateHost
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DJIStationError where error.isPermanentPermissionOrSubnetError {
                throw error
            } catch {
                host.journal("station: probe \(candidateHost) failed: \(error.localizedDescription)")
                continue
            }
        }
        return nil
    }
}
#endif
