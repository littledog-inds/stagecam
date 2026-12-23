#if os(iOS)
import Foundation
import OpenCineCore
import OpenCineDJI
import OpenCineDJIApple
import OpenCineMedia

/// Read-only `StationHostPath` over the device's active Wi-Fi interface (`en0`).
/// Does not call `NEHotspotConfigurationManager` because the iPad is already on the `SHOW` Wi-Fi.
@MainActor
private final class LocalWiFiStationHostPath: StationHostPath {
    func address(hotspot: Bool) -> String? {
        DjiAppleSharedWiFiPath.address(hotspot: hotspot)
    }

    func netmask(hotspot: Bool) -> String? {
        DjiAppleSharedWiFiPath.netmask(hotspot: hotspot)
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
private final class DJIAppleDatalinkHandle: DJIDatalinkHandle {
    let host: String
    private let datalink: DjiAppleDatalink
    private var initialAccessUnits: [[UInt8]]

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
        datalink.onAccessUnit = nil
        datalink.onVideoDiscontinuity = nil
        datalink.onMediaFrame = nil
        datalink.close()
    }

    func startLiveView(model: CameraModel) {
        guard !datalink.isClosed else { return }
        if model.usesNanoLiveViewGate {
            _ = datalink.send(Commands.nanoLiveViewGate(start: true))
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
            _ = datalink.send(Commands.liveViewPrepare())
            _ = datalink.send(start0101)
            datalink.startLiveView(receiver: Commands.liveViewEnableReceiverNano)
            _ = datalink.send(idle0101)
            return
        }
        if model.sendsLiveViewPrepare {
            _ = datalink.send(Commands.liveViewPrepare())
        }
        datalink.startLiveView(receiver: model.liveViewEnableReceiver)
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
            _ = datalink.send(Commands.nanoLiveViewGate(start: false))
        }
    }

    func setVideoCallbacks(
        onAccessUnit: (@MainActor ([UInt8]) -> Void)?,
        onDiscontinuity: (@MainActor () -> Void)?
    ) {
        datalink.onAccessUnit = onAccessUnit
        datalink.onVideoDiscontinuity = onDiscontinuity
    }

    var mediaIngressSlot: DjiAppleMediaIngressSlot? {
        datalink.mediaIngress
    }

    func setMediaFrameHandler(_ handler: (@MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void)?) {
        datalink.onMediaFrame = handler
    }
}

/// Real iOS DJI station transport built strictly on OpenCine's public `OpenCineDJIApple` APIs.
@MainActor
public final class DJIAppleStationTransport: DJIStationTransport {
    private let host: DjiAppleTransportHost
    private let hostPath: LocalWiFiStationHostPath
    private let commissioner: DJIStationCommissioner
    private var bleScanner: DjiAppleBluetoothLink?
    private var scanGeneration = 0
    private var activeScanTask: Task<Void, Never>?
    private var activeScanContinuation: AsyncStream<DJIBLEScanEvent>.Continuation?
    private let discovery = DjiAppleNetworkDiscovery()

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
        self.host = transportHost
        self.hostPath = LocalWiFiStationHostPath()
        self.commissioner = DJIStationCommissioner(host: transportHost, hostPath: hostPath)
    }

    public func localStationAddress() -> String? {
        DjiAppleSharedWiFiPath.address(hotspot: false)
    }

    public func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        try await discovery.candidates(excluding: excluding, hotspot: false)
    }

    public func probeHost(_ host: String) async -> Bool {
        guard DjiAppleSharedWiFiPath.validAddress(host),
            let local = localStationAddress()
        else { return false }
        return await discovery.probe(host, localAddress: local)
    }

    public func openDatalink(
        host remoteHost: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard DjiAppleSharedWiFiPath.validAddress(remoteHost) else {
            throw DJIStationError.invalidHost(remoteHost)
        }
        guard localStationAddress() != nil else {
            throw DJIStationError.noLocalStationNetwork
        }

        let datalink = DjiAppleDatalink(
            port: UInt16(model.datalinkPort),
            tcpPoke: model.tcpPoke,
            pairingToken: model.pairingToken,
            stationHost: remoteHost,
            stationHotspot: false,
            subscriptionKeys: Commands.subscriptionKeys(for: model),
            host: host,
            stationLocalAddress: { [weak hostPath] hotspot in hostPath?.address(hotspot: hotspot) }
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
                    expectedIdentity: [UInt8](expectedIdentity)
                )
                guard matched else {
                    datalink.onAccessUnit = nil
                    datalink.close()
                    throw DJIStationError.identityMismatch(remoteHost)
                }
                // Only forward status frames to the session AFTER 07/07 identity matches.
                datalink.onStatusFrame = onFrame
                datalink.completeRegistration()
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                throw error
            }
        } else {
            datalink.onStatusFrame = onFrame
            do {
                try await datalink.open(identityOnly: false)
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                throw error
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
            let first = try await commissioner.connect(sighting, progress: progress)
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
                let retry = try await commissioner.connect(sighting, progress: progress)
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
        let outcome = try await commission.join(
            network,
            identity: identity,
            experimental: false,
            progress: progress,
            verifyOnNetwork: { [weak self] in
                guard let self else { return false }
                // Bound the pre-join LAN verification probe so non-DJI hosts answering TCP 7001
                // cannot hold BluetoothSerialGate for minutes before Wi-Fi setup starts.
                let probeDeadline = ContinuousClock.now.advanced(by: .seconds(12))
                if let host = try await self.probeForIdentity(
                    identity,
                    model: model,
                    excludingHosts: excludingHosts,
                    deadline: probeDeadline
                ) {
                    verifiedHost = host
                    return true
                }
                return false
            }
        )

        // Match OpenCine's MultiviewCoordinator: close the BLE commissioning link BEFORE LAN
        // discovery so the camera's combo BT/Wi-Fi radio is free to finish DHCP and open TCP 7001.
        commission.close()
        commissionOpen = false
        host.journal("multiview: BLE closed after join outcome=\(outcome) for \(camera.name); probing LAN")

        // OpenCine's `StationJoin` returns `.joined` directly on a normal `[0, 0]` reply without
        // invoking `verifyOnNetwork`; wait for router DHCP and verify the camera's `07/07` LAN
        // identity so we capture the exact IP for this body without failing a completed join on
        // transient Wi-Fi bounces.
        if outcome == .joined, verifiedHost == nil {
            progress("Waiting for \(camera.name) on \(ssid)…")
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            var pass = 0
            while ContinuousClock.now < deadline {
                pass += 1
                try Task.checkCancellation()
                do {
                    if let host = try await probeForIdentity(
                        identity,
                        model: model,
                        excludingHosts: excludingHosts,
                        deadline: deadline
                    ) {
                        verifiedHost = host
                        break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    host.journal("multiview: LAN probe pass=\(pass) error=\(error.localizedDescription)")
                }
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                try await Task.sleep(for: min(.seconds(2), remaining))
            }
        }

        return DJICommissionResult(verifiedHost: verifiedHost, stationIdentity: Data(identity))
    }

    public func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        let record = StationCameraRecord(id: bleIdentifier, name: name, modelId: modelId)
        let result = await commissioner.restoreAccessPoint(record)
        return result == .restored
    }

    // MARK: - Private helpers

    @MainActor
    private final class IdentityWaiter {
        private var continuation: CheckedContinuation<[UInt8]?, Never>?
        private var settled = false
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

        func wait(onStart: @MainActor () -> Void) async -> [UInt8]? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if settled {
                        cont.resume(returning: buffered)
                    } else {
                        continuation = cont
                        onStart()
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish(nil) }
            }
        }
    }

    /// Opens an `identityOnly` datalink, sends `07/07`, and checks whether the answering camera's
    /// identity matches `expectedIdentity`. Does NOT forward non-`07/07` status frames and does
    /// NOT call `completeRegistration()`.
    private func verifyIdentity(
        datalink: DjiAppleDatalink,
        expectedIdentity: [UInt8],
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Bool {
        if let deadline, ContinuousClock.now >= deadline {
            return false
        }
        let waiter = IdentityWaiter()

        datalink.onStatusFrame = { frame in
            if frame.cmdSet == 0x07, frame.cmdId == 0x07 {
                waiter.finish(frame.payload)
            }
        }

        var timedOutByBudget = false
        var openBudgetTask: Task<Void, Never>?
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            openBudgetTask = Task { @MainActor [weak datalink] in
                try? await Task.sleep(for: remaining)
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
        }
        openBudgetTask?.cancel()
        openBudgetTask = nil

        let waitDuration: Duration
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            waitDuration = min(.seconds(8), remaining)
        } else {
            waitDuration = .seconds(8)
        }

        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(for: waitDuration)
            waiter.finish(nil)
        }
        defer { timeoutTask.cancel() }

        let payload = await waiter.wait {
            _ = datalink.send(Commands.getWifiSsid(id: 0))
        }
        try Task.checkCancellation()
        if payload != expectedIdentity {
            let gotDesc = payload.map { Duml.hex($0) } ?? "timeout"
            host.journal("station: 07/07 verify mismatch/timeout got=\(gotDesc) expected=\(Duml.hex(expectedIdentity))")
        }
        return payload == expectedIdentity
    }

    /// Probes subnet candidates for a camera whose LAN `07/07` identity matches `expectedIdentity`
    /// without completing full session registration on the throwaway probe socket.
    private func probeForIdentity(
        _ expectedIdentity: [UInt8],
        model: CameraModel,
        excludingHosts: Set<String>,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> String? {
        if let deadline, ContinuousClock.now >= deadline {
            return nil
        }
        let candidates = try await discoverCandidateHosts(excluding: excludingHosts)
        host.journal("station: LAN discovery found \(candidates.count) candidate(s): \(candidates.joined(separator: ", ")) (excluded \(excludingHosts.count))")
        for candidateHost in candidates {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline {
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
                stationLocalAddress: { [weak hostPath] hotspot in hostPath?.address(hotspot: hotspot) }
            )
            defer { probeLink.close() }
            do {
                if try await verifyIdentity(
                    datalink: probeLink,
                    expectedIdentity: expectedIdentity,
                    deadline: deadline
                ) {
                    host.journal("station: verified \(model.name) at \(candidateHost)")
                    return candidateHost
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                host.journal("station: probe \(candidateHost) failed: \(error.localizedDescription)")
                continue
            }
        }
        return nil
    }
}
#endif
