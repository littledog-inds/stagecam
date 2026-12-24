import Foundation
import Insta360Apple
import Insta360Protocol
import OpenCineCore

/// Centralizes multi-vendor camera session construction and lifecycle callback wiring
/// (DJI station, iPhone/Android Camera Node, Insta360 GPS Remote & Luna, and Zoom BTA-1)
/// so `StageControllerStore` never duplicates transport plumbing or ownership guards.
@MainActor
public final class CameraSessionFactory {
    @MainActor
    private final class WeakSessionRef<Session: AnyObject> {
        weak var value: Session?
    }

    private let djiTransport: any DJIStationTransport
    private let phoneTransport: (any PhoneCameraTransport)?
    private let bluetoothGate: BluetoothSerialGate
    private let controllerID: UUID
    private let djiTiming: DJIStationSession.TimingPolicy
    private let phoneTiming: PhoneCameraSession.TimingPolicy
    private let stealthWireProfileProvider: (@Sendable (KitCamera) -> DJIStealthWireProfile?)?
    private let activityLog: SessionLogStore
    private let dateNow: @Sendable () -> Date

    private let isCurrentDJISession: @MainActor (UUID, DJIStationSession) -> Bool
    private let isCurrentPhoneSession: @MainActor (UUID, PhoneCameraSession) -> Bool
    private let claimedHostsProvider: @MainActor (UUID) -> Set<String>
    private let showNetworkCredentialsProvider: @MainActor () throws -> (ssid: String, password: String)?
    private let loadPhoneAuthToken: @MainActor (UUID) -> String?
    private let onDJICameraUpdated: @MainActor (KitCamera) -> Void
    private let onPhoneCameraUpdated: @MainActor (KitCamera) -> Void
    private let onFirmwareObserved: @MainActor (UUID) -> Void
    private let lastSeenInventoryFirmwareProvider: @MainActor (KitCamera) -> String?
    private let onRecordingWillStart: @MainActor () async -> Void
    private let onDJIRecordingElapsedObserved: @MainActor (UUID, Int) -> Void
    private let onDJIRecordingStateChanged: @MainActor (DJIStationSession, RecordingState) -> Void
    private let onPhoneRecordingStateChanged: @MainActor (PhoneCameraSession, RecordingState) -> Void
    private let phoneTakeContextProvider: @MainActor (KitCamera) -> PhoneNodeTakeContext?
    private let phoneReconnectTakeReconciliationProvider: @MainActor (PhoneCameraSession, UUID?) -> (PhoneNodeTakeContext, [PhoneNodeCuePayload])?
    private let onLinkDropped: @MainActor (UUID) -> Void
    private let onLinkConnected: @MainActor (UUID) -> Void
    private let onAlertTelemetryChanged: @MainActor () -> Void
    private let initialDJIPaneIndexProvider: @MainActor (UUID) -> Int
    private let initialPhonePaneIndexProvider: @MainActor (UUID) -> Int
    private let thermalLevelProvider: @MainActor () -> PreviewThermalLevel

    public init(
        djiTransport: any DJIStationTransport,
        phoneTransport: (any PhoneCameraTransport)?,
        bluetoothGate: BluetoothSerialGate,
        controllerID: UUID,
        djiTiming: DJIStationSession.TimingPolicy = .init(),
        phoneTiming: PhoneCameraSession.TimingPolicy = .init(),
        stealthWireProfileProvider: (@Sendable (KitCamera) -> DJIStealthWireProfile?)? = nil,
        activityLog: SessionLogStore,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        isCurrentDJISession: @escaping @MainActor (UUID, DJIStationSession) -> Bool,
        isCurrentPhoneSession: @escaping @MainActor (UUID, PhoneCameraSession) -> Bool,
        claimedHostsProvider: @escaping @MainActor (UUID) -> Set<String>,
        showNetworkCredentialsProvider: @escaping @MainActor () throws -> (ssid: String, password: String)?,
        loadPhoneAuthToken: @escaping @MainActor (UUID) -> String?,
        onDJICameraUpdated: @escaping @MainActor (KitCamera) -> Void,
        onPhoneCameraUpdated: @escaping @MainActor (KitCamera) -> Void,
        onFirmwareObserved: @escaping @MainActor (UUID) -> Void,
        lastSeenInventoryFirmwareProvider: @escaping @MainActor (KitCamera) -> String?,
        onRecordingWillStart: @escaping @MainActor () async -> Void,
        onDJIRecordingElapsedObserved: @escaping @MainActor (UUID, Int) -> Void,
        onDJIRecordingStateChanged: @escaping @MainActor (DJIStationSession, RecordingState) -> Void,
        onPhoneRecordingStateChanged: @escaping @MainActor (PhoneCameraSession, RecordingState) -> Void,
        phoneTakeContextProvider: @escaping @MainActor (KitCamera) -> PhoneNodeTakeContext?,
        phoneReconnectTakeReconciliationProvider: @escaping @MainActor (PhoneCameraSession, UUID?) -> (PhoneNodeTakeContext, [PhoneNodeCuePayload])?,
        onLinkDropped: @escaping @MainActor (UUID) -> Void,
        onLinkConnected: @escaping @MainActor (UUID) -> Void,
        onAlertTelemetryChanged: @escaping @MainActor () -> Void,
        initialDJIPaneIndexProvider: @escaping @MainActor (UUID) -> Int,
        initialPhonePaneIndexProvider: @escaping @MainActor (UUID) -> Int,
        thermalLevelProvider: @escaping @MainActor () -> PreviewThermalLevel
    ) {
        self.djiTransport = djiTransport
        self.phoneTransport = phoneTransport
        self.bluetoothGate = bluetoothGate
        self.controllerID = controllerID
        self.djiTiming = djiTiming
        self.phoneTiming = phoneTiming
        self.stealthWireProfileProvider = stealthWireProfileProvider
        self.activityLog = activityLog
        self.dateNow = dateNow
        self.isCurrentDJISession = isCurrentDJISession
        self.isCurrentPhoneSession = isCurrentPhoneSession
        self.claimedHostsProvider = claimedHostsProvider
        self.showNetworkCredentialsProvider = showNetworkCredentialsProvider
        self.loadPhoneAuthToken = loadPhoneAuthToken
        self.onDJICameraUpdated = onDJICameraUpdated
        self.onPhoneCameraUpdated = onPhoneCameraUpdated
        self.onFirmwareObserved = onFirmwareObserved
        self.lastSeenInventoryFirmwareProvider = lastSeenInventoryFirmwareProvider
        self.onRecordingWillStart = onRecordingWillStart
        self.onDJIRecordingElapsedObserved = onDJIRecordingElapsedObserved
        self.onDJIRecordingStateChanged = onDJIRecordingStateChanged
        self.onPhoneRecordingStateChanged = onPhoneRecordingStateChanged
        self.phoneTakeContextProvider = phoneTakeContextProvider
        self.phoneReconnectTakeReconciliationProvider = phoneReconnectTakeReconciliationProvider
        self.onLinkDropped = onLinkDropped
        self.onLinkConnected = onLinkConnected
        self.onAlertTelemetryChanged = onAlertTelemetryChanged
        self.initialDJIPaneIndexProvider = initialDJIPaneIndexProvider
        self.initialPhonePaneIndexProvider = initialPhonePaneIndexProvider
        self.thermalLevelProvider = thermalLevelProvider
    }

    // MARK: - DJI Station Session

    public func makeDJISession(for saved: KitCamera) -> DJIStationSession {
        let ownerRef = WeakSessionRef<DJIStationSession>()
        let session = DJIStationSession(
            camera: saved,
            transport: djiTransport,
            bluetoothGate: bluetoothGate,
            claimedHosts: { [weak self] in
                self?.claimedHostsProvider(saved.id) ?? []
            },
            showNetworkCredentials: { [weak self] in
                try self?.showNetworkCredentialsProvider()
            },
            onCameraUpdated: { [weak self] updated in
                guard let self, let owner = ownerRef.value, self.isCurrentDJISession(updated.id, owner) else {
                    return
                }
                self.onDJICameraUpdated(updated)
            },
            onFirmwareObserved: { [weak self] cameraID, _ in
                guard let self, let owner = ownerRef.value, self.isCurrentDJISession(cameraID, owner) else {
                    return
                }
                self.onFirmwareObserved(cameraID)
            },
            timing: djiTiming,
            logStore: activityLog,
            stealthWireProfileOverride: stealthWireProfileProvider?(saved)
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = { [weak self] in
            self?.lastSeenInventoryFirmwareProvider(saved)
        }
        session.onRecordingWillStart = { [weak self] in
            await self?.onRecordingWillStart()
        }
        session.onRecordingElapsedObserved = { [weak self, weak session] elapsedSec in
            guard let self, let session, self.isCurrentDJISession(saved.id, session) else { return }
            self.onDJIRecordingElapsedObserved(saved.id, elapsedSec)
        }
        session.onRecordingStateChanged = { [weak self, weak session] nextState in
            guard let self, let session, self.isCurrentDJISession(saved.id, session) else { return }
            self.onDJIRecordingStateChanged(session, nextState)
        }
        session.onLinkDropped = { [weak self, weak session] in
            guard let self, let session, self.isCurrentDJISession(saved.id, session) else { return }
            self.onLinkDropped(saved.id)
        }
        session.onLinkConnected = { [weak self, weak session] in
            guard let self, let session, self.isCurrentDJISession(saved.id, session) else { return }
            self.onLinkConnected(saved.id)
        }
        session.onAlertTelemetryChanged = { [weak self, weak session] in
            guard let self, let session, self.isCurrentDJISession(saved.id, session) else { return }
            self.onAlertTelemetryChanged()
        }
        let paneIndex = initialDJIPaneIndexProvider(saved.id)
        session.applyPreviewPolicy(
            PreviewThermalPolicy.policy(
                for: thermalLevelProvider(),
                paneIndex: paneIndex,
                continuousDecode: session.usesContinuousWarmPreview
            )
        )
        return session
    }

    // MARK: - iPhone / Android Camera Node Session

    public func makePhoneSession(for saved: KitCamera) -> PhoneCameraSession? {
        guard let phoneTransport else { return nil }
        let ownerRef = WeakSessionRef<PhoneCameraSession>()
        let session = PhoneCameraSession(
            camera: saved,
            transport: phoneTransport,
            controllerID: controllerID,
            controllerName: "StageCam Controller",
            authTokenProvider: { [weak self] in
                guard let self, let owner = ownerRef.value, self.isCurrentPhoneSession(saved.id, owner) else {
                    return nil
                }
                return self.loadPhoneAuthToken(saved.id)
            },
            onCameraUpdated: { [weak self] updated in
                guard let self, let owner = ownerRef.value, self.isCurrentPhoneSession(updated.id, owner) else {
                    return
                }
                self.onPhoneCameraUpdated(updated)
            },
            timing: phoneTiming,
            logStore: activityLog
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = { [weak self] in
            self?.lastSeenInventoryFirmwareProvider(saved)
        }
        session.takeContextProvider = { [weak self, weak session] in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return nil }
            return self.phoneTakeContextProvider(session.camera)
        }
        session.reconnectTakeReconciliationProvider = { [weak self, weak session] liveTakeID in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return nil }
            return self.phoneReconnectTakeReconciliationProvider(session, liveTakeID)
        }
        session.onRecordingWillStart = { [weak self] in
            await self?.onRecordingWillStart()
        }
        session.onRecordingStateChanged = { [weak self, weak session] nextState in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return }
            self.onPhoneRecordingStateChanged(session, nextState)
        }
        session.onLinkDropped = { [weak self, weak session] in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return }
            self.onLinkDropped(saved.id)
        }
        session.onLinkConnected = { [weak self, weak session] in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return }
            self.onLinkConnected(saved.id)
        }
        session.onAlertTelemetryChanged = { [weak self, weak session] in
            guard let self, let session, self.isCurrentPhoneSession(saved.id, session) else { return }
            self.onAlertTelemetryChanged()
        }
        let paneIndex = initialPhonePaneIndexProvider(saved.id)
        session.applyPreviewPolicy(
            PreviewThermalPolicy.policy(
                for: thermalLevelProvider(),
                paneIndex: paneIndex
            )
        )
        return session
    }

    // MARK: - Insta360 Sessions (GPS Remote CE80 & OpenCine Luna)

    public func makeInsta360GPSRemoteSession(
        for saved: KitCamera,
        transport: any Insta360BLEPeripheralTransport,
        isCurrentSession: @escaping @MainActor (UUID, Insta360GPSRemoteSession) -> Bool,
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void,
        timing: Insta360GPSRemoteSession.TimingPolicy = .init()
    ) -> Insta360GPSRemoteSession {
        let ownerRef = WeakSessionRef<Insta360GPSRemoteSession>()
        let session = Insta360GPSRemoteSession(
            camera: saved,
            transport: transport,
            onCameraUpdated: { updated in
                guard let owner = ownerRef.value, isCurrentSession(updated.id, owner) else {
                    return
                }
                onCameraUpdated(updated)
            },
            timing: timing,
            dateNow: dateNow,
            logStore: activityLog
        )
        ownerRef.value = session
        return session
    }

    public func makeInsta360LunaSession(
        for saved: KitCamera,
        transport: any Insta360LunaTransport,
        stationNetwork: LunaStationNetwork? = nil,
        isCurrentSession: @escaping @MainActor (UUID, Insta360LunaSession) -> Bool,
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void,
        timing: Insta360LunaSession.TimingPolicy = .init()
    ) -> Insta360LunaSession {
        let ownerRef = WeakSessionRef<Insta360LunaSession>()
        let session = Insta360LunaSession(
            camera: saved,
            transport: transport,
            stationNetwork: stationNetwork,
            onCameraUpdated: { updated in
                guard let owner = ownerRef.value, isCurrentSession(updated.id, owner) else {
                    return
                }
                onCameraUpdated(updated)
            },
            timing: timing,
            dateNow: dateNow,
            logStore: activityLog
        )
        ownerRef.value = session
        return session
    }

    // MARK: - Zoom BTA-1 Audio Recorder Session

    public func makeZoomBTA1Session(
        for saved: KitCamera,
        transport: any ZoomBTA1Transport,
        profile: ZoomBTA1GATTProfile? = nil,
        codec: any ZoomBTA1FrameCodec = ZoomBTA1StandardCodec(),
        isCurrentSession: @escaping @MainActor (UUID, ZoomBTA1Session) -> Bool,
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void,
        timing: ZoomBTA1Session.TimingPolicy = .init()
    ) -> ZoomBTA1Session {
        let ownerRef = WeakSessionRef<ZoomBTA1Session>()
        let session = ZoomBTA1Session(
            camera: saved,
            transport: transport,
            profile: profile,
            codec: codec,
            bluetoothGate: bluetoothGate,
            onCameraUpdated: { updated in
                guard let owner = ownerRef.value, isCurrentSession(updated.id, owner) else {
                    return
                }
                onCameraUpdated(updated)
            },
            timing: timing,
            dateNow: dateNow,
            logStore: activityLog
        )
        ownerRef.value = session
        return session
    }
}
