import Foundation
#if canImport(CoreBluetooth)
@preconcurrency import CoreBluetooth
#endif

/// Platform-neutral Bluetooth radio state for the Insta360 `CE80` peripheral transport.
public enum Insta360BluetoothState: String, Equatable, Hashable, Sendable {
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn

    public var userFacingReason: String {
        switch self {
        case .poweredOn:
            "Bluetooth is ready."
        case .poweredOff:
            "Bluetooth is turned off. Turn on Bluetooth in Settings to connect Insta360 cameras."
        case .unauthorized:
            "Bluetooth permission is denied. Allow Bluetooth access for StageCam in Settings."
        case .unsupported:
            "This device does not support Bluetooth Low Energy peripheral mode."
        case .resetting:
            "Bluetooth is resetting…"
        case .unknown:
            "Waiting for Bluetooth radio state…"
        }
    }
}

/// Asynchronous events emitted by an `Insta360BLEPeripheralTransport` to its owning session.
public enum Insta360PeripheralEvent: Equatable, Sendable {
    case bluetoothStateChanged(Insta360BluetoothState)
    case advertisingStarted
    case advertisingFailed(String)
    case centralSubscribed(centralID: UUID)
    case centralUnsubscribed(centralID: UUID)
    case receivedCameraWrite(centralID: UUID, data: Data)
    case readyToUpdateSubscribers
}

/// Platform-neutral peripheral transport seam separating Insta360 `CE80` session logic from
/// Apple's `CoreBluetooth` `CBPeripheralManager` so all safety rules run under `swift test`.
///
/// Implementations MUST NEVER send a shutter/stop notification inside `stopAdvertising()`.
@MainActor
public protocol Insta360BLEPeripheralTransport: AnyObject {
    var bluetoothState: Insta360BluetoothState { get }
    var isAdvertising: Bool { get }
    var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)? { get set }

    func startAdvertising(remoteName: String)
    func stopAdvertising()

    /// Queues a `CE82` notification payload to the subscribed camera central.
    /// Returns `true` when CoreBluetooth accepted the payload into its transmit queue, or `false`
    /// on backpressure / missing subscription (in which case callers must NOT advance sequence).
    @discardableResult
    func sendNotification(_ data: Data, to centralID: UUID) -> Bool
}

#if canImport(CoreBluetooth)
/// Real Apple `CoreBluetooth` `CBPeripheralManager` implementation of the Insta360 `CE80` GPS
/// Remote peripheral profile.
///
/// Coexistence with DJI:
/// - Runs strictly in BLE peripheral role (`CBPeripheralManager`), independent of OpenCine's
///   DJI `CBCentralManager` scanner/commissioner so active DJI BLE or Wi-Fi station sessions are
///   never interrupted.
/// - Lazily instantiates `CBPeripheralManager` only when `startAdvertising(remoteName:)` is first
///   invoked, avoiding unnecessary radio work on DJI-only rigs.
/// - Never injects `CBPeripheralManagerOptionRestoreIdentifierKey` unless explicitly opted in,
///   avoiding iOS runtime exceptions when foreground-only operation is configured.
@MainActor
public final class Insta360CoreBluetoothPeripheralTransport: Insta360BLEPeripheralTransport {
    public private(set) var bluetoothState: Insta360BluetoothState = .unknown
    public private(set) var isAdvertising = false
    public var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)?

    private static let serviceUUID = CBUUID(string: Insta360CE80Protocol.serviceUUIDString)
    private static let writeCharUUID = CBUUID(string: Insta360CE80Protocol.writeCharacteristicUUIDString)
    private static let notifyCharUUID = CBUUID(string: Insta360CE80Protocol.notifyCharacteristicUUIDString)
    private static let infoCharUUID = CBUUID(string: Insta360CE80Protocol.infoCharacteristicUUIDString)

    private let restoreIdentifier: String?
    private let logStore: SessionLogStore?
    private var peripheralManager: CBPeripheralManager?
    private var delegateProxy: DelegateProxy?

    private var writeCharacteristic: CBMutableCharacteristic?
    private var notifyCharacteristic: CBMutableCharacteristic?
    private var infoCharacteristic: CBMutableCharacteristic?
    private var lastNotifyPayloadByCentral: [UUID: Data] = [:]

    private var wantsAdvertising = false
    private var requestedRemoteName = Insta360CE80Protocol.advertisedRemoteName
    private var isServicePublished = false
    private var isPublishingService = false
    private var subscribedCentrals: [UUID: CBCentral] = [:]

    public init(
        restoreIdentifier: String? = nil,
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.restoreIdentifier = restoreIdentifier
        self.logStore = logStore
    }

    public func startAdvertising(remoteName: String = Insta360CE80Protocol.advertisedRemoteName) {
        wantsAdvertising = true
        requestedRemoteName = remoteName
        let manager = ensurePeripheralManager()
        bluetoothState = Self.mapState(manager.state)

        guard manager.state == .poweredOn else {
            if bluetoothState == .poweredOff || bluetoothState == .unauthorized || bluetoothState == .unsupported {
                onEvent?(.advertisingFailed(bluetoothState.userFacingReason))
            }
            return
        }

        publishServiceAndAdvertiseIfReady(manager)
    }

    public func stopAdvertising() {
        wantsAdvertising = false
        lastNotifyPayloadByCentral.removeAll()
        guard let manager = peripheralManager else {
            isAdvertising = false
            isServicePublished = false
            isPublishingService = false
            subscribedCentrals.removeAll()
            return
        }
        if manager.isAdvertising {
            manager.stopAdvertising()
        }
        // Tear down the published GATT service on local disconnect so a subsequent reconnect
        // cleanly re-publishes CE80 and triggers a fresh subscription + identity handshake
        // instead of stranding an already-subscribed central without a new callback.
        if isServicePublished || isPublishingService {
            manager.removeAllServices()
        }
        isServicePublished = false
        isPublishingService = false
        isAdvertising = false
        subscribedCentrals.removeAll()
        // Hard safety rule: never send a shutter toggle or stop command on teardown.
        log("stopped CE80 peripheral advertising and cleared local GATT service (no stop sent)")
    }

    @discardableResult
    public func sendNotification(_ data: Data, to centralID: UUID) -> Bool {
        guard let manager = peripheralManager,
              manager.state == .poweredOn,
              let notifyChar = notifyCharacteristic,
              let central = subscribedCentrals[centralID]
        else { return false }

        // CoreBluetooth truncates notifications exceeding `central.maximumUpdateValueLength`.
        // Reject oversized frames (such as GPRMC payloads on a 20-byte MTU link) cleanly before
        // transmission so callers never advance sequence numbers on a corrupted wire write.
        guard data.count <= central.maximumUpdateValueLength else {
            log("rejected CE82 notification exceeding central MTU (\(data.count) > \(central.maximumUpdateValueLength) bytes)")
            return false
        }

        let accepted = manager.updateValue(data, for: notifyChar, onSubscribedCentrals: [central])
        // Privacy & isolation guard: cache non-GPS payloads strictly per central so opted-out
        // GPS coordinates and sibling-camera commands can never leak on CE82 reads.
        if accepted && !Insta360CE80Protocol.isGPSPayloadPacket(data) {
            lastNotifyPayloadByCentral[centralID] = data
        }
        return accepted
    }

    // MARK: - Private CoreBluetooth lifecycle

    private func ensurePeripheralManager() -> CBPeripheralManager {
        if let existing = peripheralManager {
            return existing
        }
        let proxy = DelegateProxy(owner: self)
        self.delegateProxy = proxy
        var options: [String: Any] = [CBPeripheralManagerOptionShowPowerAlertKey: false]
        if let restoreIdentifier, !restoreIdentifier.isEmpty {
            options[CBPeripheralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        // Dispatch callbacks on `.main` so ATT read/write responses are synchronous on MainActor
        // without blocking locks or cross-queue contention with DJI's CBCentralManager.
        let manager = CBPeripheralManager(delegate: proxy, queue: .main, options: options)
        self.peripheralManager = manager
        self.bluetoothState = Self.mapState(manager.state)
        return manager
    }

    private func publishServiceAndAdvertiseIfReady(_ manager: CBPeripheralManager) {
        guard wantsAdvertising, manager.state == .poweredOn else { return }

        if !isServicePublished {
            guard !isPublishingService else { return }
            isPublishingService = true
            let writeChar = CBMutableCharacteristic(
                type: Self.writeCharUUID,
                properties: [.write, .writeWithoutResponse],
                value: nil,
                permissions: [.writeable]
            )
            let notifyChar = CBMutableCharacteristic(
                type: Self.notifyCharUUID,
                properties: [.notify, .read],
                value: nil,
                permissions: [.readable]
            )
            let infoChar = CBMutableCharacteristic(
                type: Self.infoCharUUID,
                properties: [.read],
                value: nil,
                permissions: [.readable]
            )
            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            service.characteristics = [writeChar, notifyChar, infoChar]

            self.writeCharacteristic = writeChar
            self.notifyCharacteristic = notifyChar
            self.infoCharacteristic = infoChar

            manager.removeAllServices()
            manager.add(service)
            log("publishing CE80 GATT service (CE81 write, CE82 notify, CE83 info)")
            return
        }

        beginAdvertising(manager)
    }

    private func beginAdvertising(_ manager: CBPeripheralManager) {
        guard wantsAdvertising, isServicePublished, manager.state == .poweredOn else { return }
        if manager.isAdvertising {
            isAdvertising = true
            return
        }
        let payload: [String: Any] = [
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: requestedRemoteName,
        ]
        manager.startAdvertising(payload)
    }

    // MARK: - Delegate handlers (invoked synchronously on MainActor via queue: .main)

    fileprivate func handleStateUpdate(_ manager: CBPeripheralManager) {
        let mapped = Self.mapState(manager.state)
        bluetoothState = mapped
        log("CBPeripheralManager state=\(mapped.rawValue)")

        if mapped != .poweredOn {
            isServicePublished = false
            isPublishingService = false
            isAdvertising = false
            lastNotifyPayloadByCentral.removeAll()
            let previousCentrals = Array(subscribedCentrals.keys)
            subscribedCentrals.removeAll()
            for centralID in previousCentrals {
                onEvent?(.centralUnsubscribed(centralID: centralID))
            }
            onEvent?(.bluetoothStateChanged(mapped))
            if wantsAdvertising && (mapped == .poweredOff || mapped == .unauthorized || mapped == .unsupported) {
                onEvent?(.advertisingFailed(mapped.userFacingReason))
            }
            return
        }

        onEvent?(.bluetoothStateChanged(mapped))
        if wantsAdvertising {
            publishServiceAndAdvertiseIfReady(manager)
        }
    }

    fileprivate func handleDidAddService(_ manager: CBPeripheralManager, service: CBService, error: (any Error)?) {
        guard service.uuid == Self.serviceUUID else { return }
        isPublishingService = false
        if let error {
            isServicePublished = false
            log("failed to publish CE80 service: \(error.localizedDescription)")
            onEvent?(.advertisingFailed("Could not publish Insta360 CE80 service: \(error.localizedDescription)"))
            return
        }
        isServicePublished = true
        log("CE80 GATT service published")
        if wantsAdvertising {
            beginAdvertising(manager)
        }
    }

    fileprivate func handleDidStartAdvertising(_ manager: CBPeripheralManager, error: (any Error)?) {
        if let error {
            isAdvertising = false
            log("CE80 advertising failed: \(error.localizedDescription)")
            onEvent?(.advertisingFailed("Bluetooth advertising failed: \(error.localizedDescription)"))
            return
        }
        guard wantsAdvertising else {
            // Local disconnect arrived while `startAdvertising` was still in flight; halt immediately.
            manager.stopAdvertising()
            isAdvertising = false
            log("stopped late CE80 advertising callback after local disconnect")
            return
        }
        isAdvertising = true
        log("CE80 advertising started name=\(requestedRemoteName)")
        onEvent?(.advertisingStarted)
    }

    fileprivate func handleDidSubscribe(_ central: CBCentral, characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.notifyCharUUID else { return }
        subscribedCentrals[central.identifier] = central
        log("central subscribed CE82 peer=\(central.identifier.uuidString.prefix(8))")
        onEvent?(.centralSubscribed(centralID: central.identifier))
    }

    fileprivate func handleDidUnsubscribe(_ central: CBCentral, characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.notifyCharUUID else { return }
        subscribedCentrals.removeValue(forKey: central.identifier)
        lastNotifyPayloadByCentral.removeValue(forKey: central.identifier)
        log("central unsubscribed CE82 peer=\(central.identifier.uuidString.prefix(8))")
        onEvent?(.centralUnsubscribed(centralID: central.identifier))
    }

    fileprivate func handleDidReceiveRead(_ manager: CBPeripheralManager, request: CBATTRequest) {
        let sourceData: Data?
        switch request.characteristic.uuid {
        case Self.infoCharUUID:
            sourceData = Insta360CE80Protocol.remoteInfoPacket()
        case Self.notifyCharUUID:
            // Restrict CE82 reads to the subscribed central's own cached non-GPS payload.
            guard subscribedCentrals[request.central.identifier] != nil else {
                manager.respond(to: request, withResult: .readNotPermitted)
                return
            }
            let cached = lastNotifyPayloadByCentral[request.central.identifier] ?? Data()
            guard !Insta360CE80Protocol.isGPSPayloadPacket(cached) else {
                manager.respond(to: request, withResult: .readNotPermitted)
                return
            }
            sourceData = cached
        default:
            sourceData = nil
        }

        guard let sourceData else {
            manager.respond(to: request, withResult: .readNotPermitted)
            return
        }
        guard request.offset >= 0, request.offset <= sourceData.count else {
            manager.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = sourceData.subdata(in: request.offset..<sourceData.count)
        manager.respond(to: request, withResult: .success)
    }

    fileprivate func handleDidReceiveWrite(_ manager: CBPeripheralManager, requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        // Validate the entire ATT write transaction before mutating state or acknowledging.
        for request in requests {
            guard request.characteristic.uuid == Self.writeCharUUID else {
                manager.respond(to: first, withResult: .writeNotPermitted)
                return
            }
        }
        manager.respond(to: first, withResult: .success)

        for request in requests {
            guard let payload = request.value, !payload.isEmpty else { continue }
            onEvent?(.receivedCameraWrite(centralID: request.central.identifier, data: payload))
        }
    }

    fileprivate func handleReadyToUpdateSubscribers() {
        onEvent?(.readyToUpdateSubscribers)
    }

    private static func mapState(_ state: CBManagerState) -> Insta360BluetoothState {
        switch state {
        case .poweredOn: .poweredOn
        case .poweredOff: .poweredOff
        case .unauthorized: .unauthorized
        case .unsupported: .unsupported
        case .resetting: .resetting
        case .unknown: .unknown
        @unknown default: .unknown
        }
    }

    private func log(_ message: String) {
        logStore?.append("insta360-ble", message)
    }

    /// Bridges `CBPeripheralManagerDelegate` callbacks (dispatched on `DispatchQueue.main`) into
    /// `@MainActor` synchronously.
    @MainActor
    private final class DelegateProxy: NSObject, CBPeripheralManagerDelegate {
        private weak var owner: Insta360CoreBluetoothPeripheralTransport?

        init(owner: Insta360CoreBluetoothPeripheralTransport) {
            self.owner = owner
            super.init()
        }

        nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
            nonisolated(unsafe) let mgr = peripheral
            MainActor.assumeIsolated {
                self.owner?.handleStateUpdate(mgr)
            }
        }

        nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
            nonisolated(unsafe) let mgr = peripheral
            nonisolated(unsafe) let svc = service
            MainActor.assumeIsolated {
                self.owner?.handleDidAddService(mgr, service: svc, error: error)
            }
        }

        nonisolated func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
            nonisolated(unsafe) let mgr = peripheral
            MainActor.assumeIsolated {
                self.owner?.handleDidStartAdvertising(mgr, error: error)
            }
        }

        nonisolated func peripheralManager(
            _ peripheral: CBPeripheralManager,
            central: CBCentral,
            didSubscribeTo characteristic: CBCharacteristic
        ) {
            nonisolated(unsafe) let peer = central
            nonisolated(unsafe) let char = characteristic
            MainActor.assumeIsolated {
                self.owner?.handleDidSubscribe(peer, characteristic: char)
            }
        }

        nonisolated func peripheralManager(
            _ peripheral: CBPeripheralManager,
            central: CBCentral,
            didUnsubscribeFrom characteristic: CBCharacteristic
        ) {
            nonisolated(unsafe) let peer = central
            nonisolated(unsafe) let char = characteristic
            MainActor.assumeIsolated {
                self.owner?.handleDidUnsubscribe(peer, characteristic: char)
            }
        }

        nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
            nonisolated(unsafe) let mgr = peripheral
            nonisolated(unsafe) let req = request
            MainActor.assumeIsolated {
                self.owner?.handleDidReceiveRead(mgr, request: req)
            }
        }

        nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
            nonisolated(unsafe) let mgr = peripheral
            nonisolated(unsafe) let reqs = requests
            MainActor.assumeIsolated {
                self.owner?.handleDidReceiveWrite(mgr, requests: reqs)
            }
        }

        nonisolated func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
            MainActor.assumeIsolated {
                self.owner?.handleReadyToUpdateSubscribers()
            }
        }
    }
}
#endif
