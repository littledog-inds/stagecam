import Foundation
#if canImport(CoreBluetooth)
import CoreBluetooth
#endif

/// Platform-neutral representation of a Zoom BTA-1 recorder discovered via BLE scan.
public struct ZoomBTA1DiscoveredRecorder: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let model: ZoomRecorderModel
    public let rssi: Int?
    public let advertisedServiceUUIDs: [String]
    /// True when advertisement hints the BTA-1 is configured for mutually-exclusive UltraSync BLUE
    /// timecode mode instead of Zoom remote app control.
    public let isUltraSyncBlueModeDetected: Bool

    public init(
        id: UUID,
        name: String,
        model: ZoomRecorderModel,
        rssi: Int? = nil,
        advertisedServiceUUIDs: [String] = [],
        isUltraSyncBlueModeDetected: Bool = false
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.rssi = rssi
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.isUltraSyncBlueModeDetected = isUltraSyncBlueModeDetected
    }
}

/// Events yielded while scanning for nearby Zoom BTA-1 recorders.
public enum ZoomBTA1ScanEvent: Equatable, Sendable {
    case discovered(ZoomBTA1DiscoveredRecorder)
    case unavailable(String)
}

/// Inbound BLE events delivered from one active Zoom BTA-1 GATT connection.
public enum ZoomBTA1LinkEvent: Equatable, Sendable {
    case characteristicNotification(characteristicUUID: String, data: Data)
    case standardBatteryPercent(Int)
    case standardFirmwareRevision(String)
    case rssiUpdated(Int)
    /// Unsolicited BLE link drop. Receiving this event MUST NEVER trigger a stop-recording command.
    case disconnected(reason: String?)
}

/// Transport-level BLE errors for Zoom BTA-1 connections.
public enum ZoomBTA1TransportError: Error, Equatable, LocalizedError, Sendable {
    case bluetoothUnavailable(String)
    case provisionalProfileBlocked(String)
    case missingPeripheralIdentifier
    case recorderNotFound
    case connectionFailed(String)
    case serviceNotFound(String)
    case characteristicNotFound(String)
    case writeFailed(String)
    case linkClosed
    case timeout

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let detail):
            "Bluetooth unavailable: \(detail)"
        case .provisionalProfileBlocked(let detail):
            detail
        case .missingPeripheralIdentifier:
            "Recorder has no saved Bluetooth peripheral identifier."
        case .recorderNotFound:
            "Zoom BTA-1 recorder not found over Bluetooth."
        case .connectionFailed(let detail):
            "Bluetooth connection failed: \(detail)"
        case .serviceNotFound(let uuid):
            "Expected Zoom BTA-1 GATT service \(uuid) was not found on recorder."
        case .characteristicNotFound(let uuid):
            "Expected Zoom BTA-1 GATT characteristic \(uuid) was not found on recorder."
        case .writeFailed(let detail):
            "BLE characteristic write failed: \(detail)"
        case .linkClosed:
            "Zoom BTA-1 Bluetooth link is closed."
        case .timeout:
            "Timed out waiting for Zoom BTA-1 Bluetooth response."
        }
    }
}

/// Active GATT link handle for one Zoom BTA-1 recorder.
///
/// Hard safety rule: implementations MUST NEVER send a Stop Recording command inside `close()`.
@MainActor
public protocol ZoomBTA1LinkHandle: AnyObject, Sendable {
    var peripheralID: UUID { get }
    var negotiatedMTU: Int { get }
    var isClosed: Bool { get }

    func writeCommand(_ data: Data, to characteristicUUID: String, withResponse: Bool) async throws
    func readCharacteristic(_ characteristicUUID: String) async throws -> Data
    func close()
}

/// Platform-neutral BLE transport seam for Zoom BTA-1 discovery and GATT link management.
@MainActor
public protocol ZoomBTA1Transport: AnyObject {
    func scanRecorders(serviceUUIDs: [String]) -> AsyncStream<ZoomBTA1ScanEvent>
    func stopScan()
    func connect(
        peripheralID: UUID,
        profile: ZoomBTA1GATTProfile,
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void
    ) async throws -> any ZoomBTA1LinkHandle
}

#if canImport(CoreBluetooth)

/// Dedicated CoreBluetooth Central transport for Zoom BTA-1 recorders.
///
/// Runs on its own `CBCentralManager(queue: .main)` delivering strictly ordered callbacks onto the
/// main actor so Zoom BTA-1 BLE links operate concurrently alongside active DJI 5 GHz Wi-Fi
/// station sessions without socket contention or packet reordering.
@MainActor
public final class ZoomBTA1CoreBluetoothTransport: ZoomBTA1Transport {
    private let delegateProxy: CentralDelegateProxy
    private var centralManager: CBCentralManager?
    private var scanContinuation: AsyncStream<ZoomBTA1ScanEvent>.Continuation?
    private var activeScanToken: UUID?
    private var activeScanServiceUUIDs: [CBUUID]?
    private var seenPeripherals: [UUID: CBPeripheral] = [:]
    private var pendingPowerWaiters: [UUID: CheckedContinuation<CBManagerState, any Error>] = [:]
    private var pendingConnections: [UUID: PendingConnection] = [:]
    private var activeHandles: [UUID: ZoomBTA1CoreBluetoothHandle] = [:]

    @MainActor
    private final class PendingConnection {
        let token = UUID()
        let profile: ZoomBTA1GATTProfile
        let onEvent: @MainActor (ZoomBTA1LinkEvent) -> Void
        var continuation: CheckedContinuation<any ZoomBTA1LinkHandle, any Error>?
        var peripheralDelegate: PeripheralDelegateProxy?

        init(
            profile: ZoomBTA1GATTProfile,
            onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void,
            continuation: CheckedContinuation<any ZoomBTA1LinkHandle, any Error>
        ) {
            self.profile = profile
            self.onEvent = onEvent
            self.continuation = continuation
        }

        func succeed(_ handle: any ZoomBTA1LinkHandle) {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(returning: handle)
        }

        func fail(_ error: any Error) {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(throwing: error)
        }
    }

    public init() {
        self.delegateProxy = CentralDelegateProxy()
        self.delegateProxy.owner = self
    }

    private func ensureCentralManager() -> CBCentralManager {
        if let centralManager { return centralManager }
        let manager = CBCentralManager(delegate: delegateProxy, queue: .main)
        centralManager = manager
        return manager
    }

    public func scanRecorders(serviceUUIDs: [String] = []) -> AsyncStream<ZoomBTA1ScanEvent> {
        stopScan()
        let cbuuids = serviceUUIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { ZoomBTA1GATTProfile.isValidBluetoothUUID($0) }
            .map { CBUUID(string: $0) }
        activeScanServiceUUIDs = cbuuids.isEmpty ? nil : cbuuids
        let scanToken = UUID()
        activeScanToken = scanToken

        return AsyncStream { continuation in
            self.scanContinuation = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.activeScanToken == scanToken else { return }
                    self.stopScan()
                }
            }
            let manager = self.ensureCentralManager()
            self.handleCentralStateForScan(manager.state, manager: manager)
        }
    }

    public func stopScan() {
        activeScanToken = nil
        if let centralManager, centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        activeScanServiceUUIDs = nil
        scanContinuation?.finish()
        scanContinuation = nil
    }

    public func connect(
        peripheralID: UUID,
        profile: ZoomBTA1GATTProfile,
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void
    ) async throws -> any ZoomBTA1LinkHandle {
        guard profile.isCommandTransmissionPermitted,
              let serviceUUID = profile.serviceUUID,
              let writeUUID = profile.commandWriteCharacteristicUUID,
              let notifyUUID = profile.telemetryNotifyCharacteristicUUID,
              ZoomBTA1GATTProfile.isValidBluetoothUUID(serviceUUID),
              ZoomBTA1GATTProfile.isValidBluetoothUUID(writeUUID),
              ZoomBTA1GATTProfile.isValidBluetoothUUID(notifyUUID)
        else {
            throw ZoomBTA1TransportError.provisionalProfileBlocked(
                "Refusing to open Zoom BTA-1 command link for \(profile.model.displayName): profile is \(profile.evidence.rawValue)."
            )
        }

        let manager = ensureCentralManager()
        let state = try await waitForResolvedBluetoothState(manager)
        guard state == .poweredOn else {
            throw ZoomBTA1TransportError.bluetoothUnavailable(Self.describeBluetoothState(state))
        }

        if seenPeripherals[peripheralID] == nil {
            guard let retrieved = manager.retrievePeripherals(withIdentifiers: [peripheralID]).first else {
                throw ZoomBTA1TransportError.recorderNotFound
            }
            seenPeripherals[peripheralID] = retrieved
        }

        // Cancel any previous in-flight connect attempt to this peripheral.
        if let prior = pendingConnections.removeValue(forKey: peripheralID) {
            prior.fail(CancellationError())
        }

        let attemptToken = UUID()
        return try await withTaskCancellationHandler {
            try await self.awaitPeripheralConnect(
                peripheralID: peripheralID,
                attemptToken: attemptToken,
                serviceUUID: serviceUUID,
                writeUUID: writeUUID,
                notifyUUID: notifyUUID,
                profile: profile,
                onEvent: onEvent
            )
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingConnect(peripheralID: peripheralID, expectedToken: attemptToken)
            }
        }
    }

    private func awaitPeripheralConnect(
        peripheralID: UUID,
        attemptToken: UUID,
        serviceUUID: String,
        writeUUID: String,
        notifyUUID: String,
        profile: ZoomBTA1GATTProfile,
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void
    ) async throws -> any ZoomBTA1LinkHandle {
        guard let peripheral = seenPeripherals[peripheralID],
              let manager = centralManager
        else {
            throw ZoomBTA1TransportError.recorderNotFound
        }
        return try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            let pending = PendingConnection(
                profile: profile,
                onEvent: onEvent,
                continuation: continuation
            )
            let pDelegate = PeripheralDelegateProxy(
                attemptToken: attemptToken,
                requiredServiceUUID: CBUUID(string: serviceUUID),
                requiredWriteUUID: CBUUID(string: writeUUID),
                requiredNotifyUUID: CBUUID(string: notifyUUID)
            )
            pDelegate.owner = self
            pending.peripheralDelegate = pDelegate
            peripheral.delegate = pDelegate
            pendingConnections[peripheralID] = pending
            manager.connect(peripheral, options: nil)
        }
    }

    private func cancelPendingConnect(peripheralID: UUID, expectedToken: UUID) {
        guard let existing = pendingConnections[peripheralID],
              existing.peripheralDelegate?.attemptToken == expectedToken
        else { return }
        pendingConnections.removeValue(forKey: peripheralID)
        existing.fail(CancellationError())
        if let peripheral = seenPeripherals[peripheralID] {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
    }

    // MARK: - Central delegate callbacks (MainActor)

    fileprivate func didUpdateCentralState(_ state: CBManagerState) {
        if state != .unknown && state != .resetting {
            let waiters = pendingPowerWaiters
            pendingPowerWaiters.removeAll()
            for (_, waiter) in waiters {
                waiter.resume(returning: state)
            }
        }
        if let manager = centralManager {
            handleCentralStateForScan(state, manager: manager)
        }
        if state != .poweredOn {
            let err = ZoomBTA1TransportError.bluetoothUnavailable(Self.describeBluetoothState(state))
            let pending = pendingConnections
            pendingConnections.removeAll()
            for (_, item) in pending {
                item.fail(err)
            }
            let handles = activeHandles
            activeHandles.removeAll()
            for (_, handle) in handles {
                handle.handleUnexpectedDisconnect(reason: err.localizedDescription)
            }
        }
    }

    fileprivate func didDiscover(
        peripheral: CBPeripheral,
        localName: String?,
        advertisedServiceUUIDs: [String],
        rssi: Int
    ) {
        let name = localName ?? peripheral.name ?? ""
        let lower = name.lowercased()
        let isZoomNamed = lower.contains("zoom")
            || lower.contains("h4essential")
            || lower.contains("h4e")
            || lower.contains("q8n")
            || lower.contains("bta-1")
            || lower.contains("bta1")
        let isUltraSync = lower.contains("ultrasync") || lower.contains("airglu")
        guard isZoomNamed || isUltraSync || activeScanServiceUUIDs != nil else { return }

        seenPeripherals[peripheral.identifier] = peripheral
        let model = ZoomRecorderModel.resolve(advertisedName: name)
        let discovered = ZoomBTA1DiscoveredRecorder(
            id: peripheral.identifier,
            name: name.isEmpty ? model.displayName : name,
            model: model,
            rssi: rssi == 127 ? nil : rssi,
            advertisedServiceUUIDs: advertisedServiceUUIDs,
            isUltraSyncBlueModeDetected: isUltraSync
        )
        scanContinuation?.yield(.discovered(discovered))
    }

    fileprivate func didConnect(peripheral: CBPeripheral) {
        guard let pending = pendingConnections[peripheral.identifier],
              let serviceUUID = pending.profile.serviceUUID
        else {
            // No pending connect (cancelled before callback arrived); disconnect locally without writes.
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }
        let services: [CBUUID] = [
            CBUUID(string: serviceUUID),
            CBUUID(string: ZoomBTA1StandardGATT.deviceInformationServiceUUID),
            CBUUID(string: ZoomBTA1StandardGATT.batteryServiceUUID),
        ]
        peripheral.discoverServices(services)
    }

    fileprivate func didFailToConnect(peripheral: CBPeripheral, error: (any Error)?) {
        if let pending = pendingConnections.removeValue(forKey: peripheral.identifier) {
            pending.fail(ZoomBTA1TransportError.connectionFailed(error?.localizedDescription ?? "Failed to connect."))
        }
    }

    fileprivate func didDisconnect(peripheral: CBPeripheral, error: (any Error)?) {
        let id = peripheral.identifier
        if let pending = pendingConnections.removeValue(forKey: id) {
            pending.fail(ZoomBTA1TransportError.linkClosed)
        }
        if let handle = activeHandles.removeValue(forKey: id) {
            // Hard rule: never write Stop Recording on disconnect; just propagate drop upward.
            handle.handleUnexpectedDisconnect(reason: error?.localizedDescription)
        }
    }

    fileprivate func peripheralReady(
        peripheral: CBPeripheral,
        attemptToken: UUID,
        characteristicsByUUID: [String: CBCharacteristic]
    ) {
        let id = peripheral.identifier
        guard let existing = pendingConnections[id],
              existing.peripheralDelegate?.attemptToken == attemptToken,
              let delegate = existing.peripheralDelegate
        else {
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }
        pendingConnections.removeValue(forKey: id)
        let handleToken = UUID()
        let handle = ZoomBTA1CoreBluetoothHandle(
            handleToken: handleToken,
            peripheral: peripheral,
            delegateProxy: delegate,
            characteristicsByUUID: characteristicsByUUID,
            onEvent: existing.onEvent,
            onClose: { [weak self] in
                guard let self else { return }
                guard self.activeHandles[id]?.handleToken == handleToken else { return }
                self.activeHandles.removeValue(forKey: id)
                if let p = self.seenPeripherals[id] {
                    // Hard rule: cancel connection locally with ZERO Stop Recording writes.
                    self.centralManager?.cancelPeripheralConnection(p)
                }
            }
        )
        delegate.activeHandle = handle
        activeHandles[id] = handle
        // Trigger one-shot read of standard Bluetooth SIG firmware & battery characteristics if present.
        if let fwChar = characteristicsByUUID[ZoomBTA1StandardGATT.firmwareRevisionCharacteristicUUID] {
            peripheral.readValue(for: fwChar)
        }
        if let batChar = characteristicsByUUID[ZoomBTA1StandardGATT.batteryLevelCharacteristicUUID] {
            peripheral.readValue(for: batChar)
        }
        existing.succeed(handle)
    }

    fileprivate func peripheralDiscoveryFailed(
        peripheral: CBPeripheral,
        attemptToken: UUID,
        error: ZoomBTA1TransportError
    ) {
        let id = peripheral.identifier
        if let existing = pendingConnections[id],
           existing.peripheralDelegate?.attemptToken == attemptToken
        {
            pendingConnections.removeValue(forKey: id)
            existing.fail(error)
        }
        centralManager?.cancelPeripheralConnection(peripheral)
    }

    // MARK: - Helpers

    private func handleCentralStateForScan(_ state: CBManagerState, manager: CBCentralManager) {
        guard let scanContinuation else { return }
        switch state {
        case .poweredOn:
            manager.scanForPeripherals(
                withServices: activeScanServiceUUIDs,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        case .unknown, .resetting:
            break
        default:
            scanContinuation.yield(.unavailable(Self.describeBluetoothState(state)))
            scanContinuation.finish()
            self.scanContinuation = nil
            self.activeScanToken = nil
        }
    }

    private func waitForResolvedBluetoothState(_ manager: CBCentralManager) async throws -> CBManagerState {
        try Task.checkCancellation()
        if manager.state != .unknown && manager.state != .resetting {
            return manager.state
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await self.awaitResolvedBluetoothState(waiterID: waiterID)
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.pendingPowerWaiters.removeValue(forKey: waiterID) else { return }
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    private func awaitResolvedBluetoothState(waiterID: UUID) async throws -> CBManagerState {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CBManagerState, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            let state = centralManager?.state ?? .unknown
            if state != .unknown && state != .resetting {
                continuation.resume(returning: state)
            } else {
                pendingPowerWaiters[waiterID] = continuation
            }
        }
    }

    private static func describeBluetoothState(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff: "Bluetooth is turned off."
        case .unauthorized: "Bluetooth permission is denied in Settings."
        case .unsupported: "Bluetooth Low Energy is unsupported on this device."
        case .resetting: "Bluetooth stack is resetting."
        case .unknown: "Bluetooth state is unknown."
        case .poweredOn: "Bluetooth is powered on."
        @unknown default: "Bluetooth is unavailable."
        }
    }

    // MARK: - Delegate Proxies (invoked synchronously on DispatchQueue.main)

    /// Transfers non-Sendable CoreBluetooth references across the synchronous
    /// `DispatchQueue.main` -> `MainActor.assumeIsolated` boundary (never crosses threads).
    private struct MainQueueRef<Value>: @unchecked Sendable {
        let value: Value
    }

    @MainActor
    private final class CentralDelegateProxy: NSObject, CBCentralManagerDelegate {
        weak var owner: ZoomBTA1CoreBluetoothTransport?

        nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let state = central.state
            MainActor.assumeIsolated {
                owner?.didUpdateCentralState(state)
            }
        }

        nonisolated func centralManager(
            _ central: CBCentralManager,
            didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any],
            rssi RSSI: NSNumber
        ) {
            let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
                .map { $0.uuidString.uppercased() }
            let rssiVal = RSSI.intValue
            let peripheralBox = MainQueueRef(value: peripheral)
            MainActor.assumeIsolated {
                owner?.didDiscover(
                    peripheral: peripheralBox.value,
                    localName: localName,
                    advertisedServiceUUIDs: serviceUUIDs,
                    rssi: rssiVal
                )
            }
        }

        nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            let peripheralBox = MainQueueRef(value: peripheral)
            MainActor.assumeIsolated {
                owner?.didConnect(peripheral: peripheralBox.value)
            }
        }

        nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
            let peripheralBox = MainQueueRef(value: peripheral)
            MainActor.assumeIsolated {
                owner?.didFailToConnect(peripheral: peripheralBox.value, error: error)
            }
        }

        nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
            let peripheralBox = MainQueueRef(value: peripheral)
            MainActor.assumeIsolated {
                owner?.didDisconnect(peripheral: peripheralBox.value, error: error)
            }
        }
    }

    @MainActor
    private final class PeripheralDelegateProxy: NSObject, CBPeripheralDelegate {
        weak var owner: ZoomBTA1CoreBluetoothTransport?
        weak var activeHandle: ZoomBTA1CoreBluetoothHandle?
        let attemptToken: UUID
        let requiredServiceUUID: CBUUID
        let requiredWriteUUID: CBUUID
        let requiredNotifyUUID: CBUUID
        private var pendingServiceDiscoveries = 0
        private var requiredServiceCharacteristics: [String: CBCharacteristic] = [:]
        private var standardCharacteristics: [String: CBCharacteristic] = [:]
        private var awaitingNotifyConfirmation = false
        private var finishedHandshake = false

        init(attemptToken: UUID, requiredServiceUUID: CBUUID, requiredWriteUUID: CBUUID, requiredNotifyUUID: CBUUID) {
            self.attemptToken = attemptToken
            self.requiredServiceUUID = requiredServiceUUID
            self.requiredWriteUUID = requiredWriteUUID
            self.requiredNotifyUUID = requiredNotifyUUID
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
            let peripheralBox = MainQueueRef(value: peripheral)
            MainActor.assumeIsolated {
                guard !finishedHandshake else { return }
                let p = peripheralBox.value
                let services = p.services ?? []
                if error != nil || !services.contains(where: { $0.uuid == requiredServiceUUID }) {
                    finishedHandshake = true
                    owner?.peripheralDiscoveryFailed(
                        peripheral: p,
                        attemptToken: attemptToken,
                        error: .serviceNotFound(requiredServiceUUID.uuidString)
                    )
                    return
                }
                pendingServiceDiscoveries = services.count
                for service in services {
                    p.discoverCharacteristics(nil, for: service)
                }
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
            let peripheralBox = MainQueueRef(value: peripheral)
            let serviceBox = MainQueueRef(value: service)
            MainActor.assumeIsolated {
                guard !finishedHandshake else { return }
                let p = peripheralBox.value
                let svc = serviceBox.value
                if svc.uuid == requiredServiceUUID {
                    if let error {
                        finishedHandshake = true
                        owner?.peripheralDiscoveryFailed(
                            peripheral: p,
                            attemptToken: attemptToken,
                            error: .connectionFailed(error.localizedDescription)
                        )
                        return
                    }
                    for char in svc.characteristics ?? [] {
                        requiredServiceCharacteristics[char.uuid.uuidString.uppercased()] = char
                    }
                } else if error == nil {
                    for char in svc.characteristics ?? [] {
                        standardCharacteristics[char.uuid.uuidString.uppercased()] = char
                    }
                }

                pendingServiceDiscoveries = max(0, pendingServiceDiscoveries - 1)
                guard pendingServiceDiscoveries == 0 else { return }

                let writeKey = requiredWriteUUID.uuidString.uppercased()
                let notifyKey = requiredNotifyUUID.uuidString.uppercased()
                guard requiredServiceCharacteristics[writeKey] != nil else {
                    finishedHandshake = true
                    owner?.peripheralDiscoveryFailed(
                        peripheral: p,
                        attemptToken: attemptToken,
                        error: .characteristicNotFound(writeKey)
                    )
                    return
                }
                guard let notifyChar = requiredServiceCharacteristics[notifyKey] else {
                    finishedHandshake = true
                    owner?.peripheralDiscoveryFailed(
                        peripheral: p,
                        attemptToken: attemptToken,
                        error: .characteristicNotFound(notifyKey)
                    )
                    return
                }
                // Wait for CCCD (0x2902) notification enable confirmation before exposing the handle.
                awaitingNotifyConfirmation = true
                p.setNotifyValue(true, for: notifyChar)
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
            let peripheralBox = MainQueueRef(value: peripheral)
            let charUUIDString = characteristic.uuid.uuidString.uppercased()
            let isNotifying = characteristic.isNotifying
            MainActor.assumeIsolated {
                guard awaitingNotifyConfirmation,
                      !finishedHandshake,
                      charUUIDString == requiredNotifyUUID.uuidString.uppercased()
                else {
                    return
                }
                awaitingNotifyConfirmation = false
                finishedHandshake = true
                let p = peripheralBox.value
                if let error {
                    owner?.peripheralDiscoveryFailed(
                        peripheral: p,
                        attemptToken: attemptToken,
                        error: .connectionFailed("Failed to enable telemetry notifications: \(error.localizedDescription)")
                    )
                    return
                }
                guard isNotifying else {
                    owner?.peripheralDiscoveryFailed(
                        peripheral: p,
                        attemptToken: attemptToken,
                        error: .connectionFailed("Recorder declined telemetry notification subscription.")
                    )
                    return
                }
                var merged = standardCharacteristics
                for (k, v) in requiredServiceCharacteristics {
                    merged[k] = v
                }
                owner?.peripheralReady(
                    peripheral: p,
                    attemptToken: attemptToken,
                    characteristicsByUUID: merged
                )
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
            let uuid = characteristic.uuid.uuidString.uppercased()
            MainActor.assumeIsolated {
                activeHandle?.didFinishWrite(uuid: uuid, error: error)
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
            let uuid = characteristic.uuid.uuidString.uppercased()
            let data = characteristic.value ?? Data()
            MainActor.assumeIsolated {
                activeHandle?.didReceiveValue(
                    uuid: uuid,
                    data: data,
                    error: error
                )
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: (any Error)?) {
            guard error == nil else { return }
            let rssiVal = RSSI.intValue
            MainActor.assumeIsolated {
                activeHandle?.didReceiveRSSI(rssiVal)
            }
        }
    }
}

@MainActor
private final class ZoomBTA1CoreBluetoothHandle: ZoomBTA1LinkHandle {
    private struct PendingWrite {
        let token: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct PendingRead {
        let token: UUID
        let continuation: CheckedContinuation<Data, any Error>
    }

    let handleToken: UUID
    let peripheralID: UUID
    private let peripheral: CBPeripheral
    private let delegateProxy: NSObject
    private let characteristicsByUUID: [String: CBCharacteristic]
    private var onEvent: (@MainActor (ZoomBTA1LinkEvent) -> Void)?
    private var onClose: (@MainActor () -> Void)?
    private var pendingWrites: [String: [PendingWrite]] = [:]
    private var pendingReads: [String: [PendingRead]] = [:]
    private(set) var isClosed = false

    init(
        handleToken: UUID,
        peripheral: CBPeripheral,
        delegateProxy: NSObject,
        characteristicsByUUID: [String: CBCharacteristic],
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.handleToken = handleToken
        self.peripheralID = peripheral.identifier
        self.peripheral = peripheral
        self.delegateProxy = delegateProxy
        self.characteristicsByUUID = characteristicsByUUID
        self.onEvent = onEvent
        self.onClose = onClose
    }

    var negotiatedMTU: Int {
        peripheral.maximumWriteValueLength(for: .withoutResponse)
    }

    func writeCommand(_ data: Data, to characteristicUUID: String, withResponse: Bool) async throws {
        try Task.checkCancellation()
        guard !isClosed else { throw ZoomBTA1TransportError.linkClosed }
        let key = characteristicUUID.uppercased()
        guard let characteristic = characteristicsByUUID[key] else {
            throw ZoomBTA1TransportError.characteristicNotFound(key)
        }
        let supportsWithResponse = characteristic.properties.contains(.write)
        let supportsWithoutResponse = characteristic.properties.contains(.writeWithoutResponse)
        guard supportsWithResponse || supportsWithoutResponse else {
            throw ZoomBTA1TransportError.writeFailed("Characteristic \(key) does not permit BLE writes.")
        }

        let useResponse = withResponse ? supportsWithResponse : !supportsWithoutResponse
        if !useResponse {
            peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
            return
        }

        let token = UUID()
        try await withTaskCancellationHandler {
            try await self.awaitWriteWithResponse(data: data, key: key, token: token)
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingWrite(key: key, token: token)
            }
        }
    }

    private func awaitWriteWithResponse(data: Data, key: String, token: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            guard !isClosed, let characteristic = characteristicsByUUID[key] else {
                continuation.resume(throwing: ZoomBTA1TransportError.linkClosed)
                return
            }
            pendingWrites[key, default: []].append(PendingWrite(token: token, continuation: continuation))
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    func readCharacteristic(_ characteristicUUID: String) async throws -> Data {
        try Task.checkCancellation()
        guard !isClosed else { throw ZoomBTA1TransportError.linkClosed }
        let key = characteristicUUID.uppercased()
        guard characteristicsByUUID[key] != nil else {
            throw ZoomBTA1TransportError.characteristicNotFound(key)
        }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await self.awaitRead(key: key, token: token)
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingRead(key: key, token: token)
            }
        }
    }

    private func awaitRead(key: String, token: UUID) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            guard !isClosed, let characteristic = characteristicsByUUID[key] else {
                continuation.resume(throwing: ZoomBTA1TransportError.linkClosed)
                return
            }
            pendingReads[key, default: []].append(PendingRead(token: token, continuation: continuation))
            peripheral.readValue(for: characteristic)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onEvent = nil
        failAllPending(with: ZoomBTA1TransportError.linkClosed)
        let closeAction = onClose
        onClose = nil
        // Hard rule: never write Stop Recording in close(); cancel BLE connection locally.
        closeAction?()
    }

    func handleUnexpectedDisconnect(reason: String?) {
        guard !isClosed else { return }
        isClosed = true
        failAllPending(with: ZoomBTA1TransportError.linkClosed)
        let eventSink = onEvent
        onEvent = nil
        onClose = nil
        eventSink?(.disconnected(reason: reason))
    }

    func didFinishWrite(uuid: String, error: (any Error)?) {
        guard var queue = pendingWrites[uuid], !queue.isEmpty else { return }
        let entry = queue.removeFirst()
        pendingWrites[uuid] = queue.isEmpty ? nil : queue
        if let error {
            entry.continuation.resume(throwing: ZoomBTA1TransportError.writeFailed(error.localizedDescription))
        } else {
            entry.continuation.resume(returning: ())
        }
    }

    func didReceiveValue(uuid: String, data: Data, error: (any Error)?) {
        if var queue = pendingReads[uuid], !queue.isEmpty {
            let entry = queue.removeFirst()
            pendingReads[uuid] = queue.isEmpty ? nil : queue
            if let error {
                entry.continuation.resume(throwing: ZoomBTA1TransportError.writeFailed(error.localizedDescription))
            } else {
                entry.continuation.resume(returning: data)
            }
            if error == nil {
                emitStandardCharacteristicIfApplicable(uuid: uuid, data: data)
            }
            return
        }
        guard error == nil, !isClosed else { return }
        if emitStandardCharacteristicIfApplicable(uuid: uuid, data: data) {
            return
        }
        onEvent?(.characteristicNotification(characteristicUUID: uuid, data: data))
    }

    func didReceiveRSSI(_ rssi: Int) {
        guard !isClosed else { return }
        onEvent?(.rssiUpdated(rssi))
    }

    private func cancelPendingWrite(key: String, token: UUID) {
        guard var queue = pendingWrites[key],
              let idx = queue.firstIndex(where: { $0.token == token })
        else { return }
        let removed = queue.remove(at: idx)
        pendingWrites[key] = queue.isEmpty ? nil : queue
        removed.continuation.resume(throwing: CancellationError())
    }

    private func cancelPendingRead(key: String, token: UUID) {
        guard var queue = pendingReads[key],
              let idx = queue.firstIndex(where: { $0.token == token })
        else { return }
        let removed = queue.remove(at: idx)
        pendingReads[key] = queue.isEmpty ? nil : queue
        removed.continuation.resume(throwing: CancellationError())
    }

    @discardableResult
    private func emitStandardCharacteristicIfApplicable(uuid: String, data: Data) -> Bool {
        if uuid == ZoomBTA1StandardGATT.batteryLevelCharacteristicUUID, let pct = data.first, pct <= 100 {
            onEvent?(.standardBatteryPercent(Int(pct)))
            return true
        }
        if uuid == ZoomBTA1StandardGATT.firmwareRevisionCharacteristicUUID,
           let fw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fw.isEmpty
        {
            onEvent?(.standardFirmwareRevision(fw))
            return true
        }
        return false
    }

    private func failAllPending(with error: any Error) {
        let writes = pendingWrites
        pendingWrites.removeAll()
        for (_, list) in writes {
            for entry in list { entry.continuation.resume(throwing: error) }
        }
        let reads = pendingReads
        pendingReads.removeAll()
        for (_, list) in reads {
            for entry in list { entry.continuation.resume(throwing: error) }
        }
    }
}

#endif
