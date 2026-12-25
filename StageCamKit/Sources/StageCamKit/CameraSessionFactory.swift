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
    private let wireTapProvider: @MainActor () -> ProtocolWireTap?
    private var trackedInsta360CE80Sessions: [WeakSessionRef<Insta360GPSRemoteSession>] = []
    private var trackedInsta360LunaSessions: [WeakSessionRef<Insta360LunaSession>] = []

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
        thermalLevelProvider: @escaping @MainActor () -> PreviewThermalLevel,
        wireTapProvider: @escaping @MainActor () -> ProtocolWireTap? = { nil }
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
        self.wireTapProvider = wireTapProvider
    }

    // MARK: - DJI Station Session

    public func makeDJISession(for saved: KitCamera) -> DJIStationSession {
        let ownerRef = WeakSessionRef<DJIStationSession>()
        let isCurrentDJISession = self.isCurrentDJISession
        let claimedHostsProvider = self.claimedHostsProvider
        let showNetworkCredentialsProvider = self.showNetworkCredentialsProvider
        let onDJICameraUpdated = self.onDJICameraUpdated
        let onFirmwareObserved = self.onFirmwareObserved
        let lastSeenInventoryFirmwareProvider = self.lastSeenInventoryFirmwareProvider
        let onRecordingWillStart = self.onRecordingWillStart
        let onDJIRecordingElapsedObserved = self.onDJIRecordingElapsedObserved
        let onDJIRecordingStateChanged = self.onDJIRecordingStateChanged
        let onLinkDropped = self.onLinkDropped
        let onLinkConnected = self.onLinkConnected
        let onAlertTelemetryChanged = self.onAlertTelemetryChanged

        let session = DJIStationSession(
            camera: saved,
            transport: djiTransport,
            bluetoothGate: bluetoothGate,
            claimedHosts: {
                claimedHostsProvider(saved.id)
            },
            showNetworkCredentials: {
                try showNetworkCredentialsProvider()
            },
            onCameraUpdated: { updated in
                guard let owner = ownerRef.value, isCurrentDJISession(updated.id, owner) else {
                    return
                }
                onDJICameraUpdated(updated)
            },
            onFirmwareObserved: { cameraID, _ in
                guard let owner = ownerRef.value, isCurrentDJISession(cameraID, owner) else {
                    return
                }
                onFirmwareObserved(cameraID)
            },
            timing: djiTiming,
            logStore: activityLog,
            stealthWireProfileOverride: stealthWireProfileProvider?(saved)
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = {
            lastSeenInventoryFirmwareProvider(saved)
        }
        session.onRecordingWillStart = {
            await onRecordingWillStart()
        }
        session.onRecordingElapsedObserved = { [weak session] elapsedSec in
            guard let session, isCurrentDJISession(saved.id, session) else { return }
            onDJIRecordingElapsedObserved(saved.id, elapsedSec)
        }
        session.onRecordingStateChanged = { [weak session] nextState in
            guard let session, isCurrentDJISession(saved.id, session) else { return }
            onDJIRecordingStateChanged(session, nextState)
        }
        session.onLinkDropped = { [weak session] in
            guard let session, isCurrentDJISession(saved.id, session) else { return }
            onLinkDropped(saved.id)
        }
        session.onLinkConnected = { [weak session] in
            guard let session, isCurrentDJISession(saved.id, session) else { return }
            onLinkConnected(saved.id)
        }
        session.onAlertTelemetryChanged = { [weak session] in
            guard let session, isCurrentDJISession(saved.id, session) else { return }
            onAlertTelemetryChanged()
        }
        session.wireTap = wireTapProvider()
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
        let isCurrentPhoneSession = self.isCurrentPhoneSession
        let loadPhoneAuthToken = self.loadPhoneAuthToken
        let onPhoneCameraUpdated = self.onPhoneCameraUpdated
        let lastSeenInventoryFirmwareProvider = self.lastSeenInventoryFirmwareProvider
        let phoneTakeContextProvider = self.phoneTakeContextProvider
        let phoneReconnectTakeReconciliationProvider = self.phoneReconnectTakeReconciliationProvider
        let onRecordingWillStart = self.onRecordingWillStart
        let onPhoneRecordingStateChanged = self.onPhoneRecordingStateChanged
        let onLinkDropped = self.onLinkDropped
        let onLinkConnected = self.onLinkConnected
        let onAlertTelemetryChanged = self.onAlertTelemetryChanged

        let session = PhoneCameraSession(
            camera: saved,
            transport: phoneTransport,
            controllerID: controllerID,
            controllerName: "StageCam Controller",
            authTokenProvider: {
                guard let owner = ownerRef.value, isCurrentPhoneSession(saved.id, owner) else {
                    return nil
                }
                return loadPhoneAuthToken(saved.id)
            },
            onCameraUpdated: { updated in
                guard let owner = ownerRef.value, isCurrentPhoneSession(updated.id, owner) else {
                    return
                }
                onPhoneCameraUpdated(updated)
            },
            timing: phoneTiming,
            logStore: activityLog
        )
        ownerRef.value = session
        session.lastSeenInventoryFirmwareProvider = {
            lastSeenInventoryFirmwareProvider(saved)
        }
        session.takeContextProvider = { [weak session] in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return nil }
            return phoneTakeContextProvider(session.camera)
        }
        session.reconnectTakeReconciliationProvider = { [weak session] liveTakeID in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return nil }
            return phoneReconnectTakeReconciliationProvider(session, liveTakeID)
        }
        session.onRecordingWillStart = {
            await onRecordingWillStart()
        }
        session.onRecordingStateChanged = { [weak session] nextState in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return }
            onPhoneRecordingStateChanged(session, nextState)
        }
        session.onLinkDropped = { [weak session] in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return }
            onLinkDropped(saved.id)
        }
        session.onLinkConnected = { [weak session] in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return }
            onLinkConnected(saved.id)
        }
        session.onAlertTelemetryChanged = { [weak session] in
            guard let session, isCurrentPhoneSession(saved.id, session) else { return }
            onAlertTelemetryChanged()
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
        session.wireTap = wireTapProvider()
        trackedInsta360CE80Sessions.removeAll { $0.value == nil }
        trackedInsta360CE80Sessions.append(ownerRef)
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
        session.wireTap = wireTapProvider()
        trackedInsta360LunaSessions.removeAll { $0.value == nil }
        trackedInsta360LunaSessions.append(ownerRef)
        return session
    }

    /// Propagates updated read-only protocol inspector tap state to all live factory-created
    /// Insta360 CE80 and Luna sessions (and prunes released weak references).
    public func syncInsta360WireTaps(_ tap: ProtocolWireTap?) {
        trackedInsta360CE80Sessions.removeAll { $0.value == nil }
        for ref in trackedInsta360CE80Sessions {
            ref.value?.wireTap = tap
        }
        trackedInsta360LunaSessions.removeAll { $0.value == nil }
        for ref in trackedInsta360LunaSessions {
            ref.value?.wireTap = tap
        }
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
