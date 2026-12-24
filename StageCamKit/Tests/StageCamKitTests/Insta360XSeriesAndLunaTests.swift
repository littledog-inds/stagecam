import Foundation
import Insta360Apple
import Insta360Protocol
import OpenCineCore
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class MockXSeriesPeripheralTransport: Insta360BLEPeripheralTransport {
    var bluetoothState: Insta360BluetoothState = .poweredOn
    private(set) var isAdvertising = false
    var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)?

    private(set) var startAdvertisingCalls: [String] = []
    private(set) var stopAdvertisingCount = 0
    private(set) var sentNotifications: [(centralID: UUID, data: Data)] = []
    var onNotificationSent: (@MainActor (UUID, Data) -> Void)?

    func startAdvertising(remoteName: String) {
        startAdvertisingCalls.append(remoteName)
        guard bluetoothState == .poweredOn else {
            isAdvertising = false
            onEvent?(.advertisingFailed(bluetoothState.userFacingReason))
            return
        }
        isAdvertising = true
        onEvent?(.advertisingStarted)
    }

    func stopAdvertising() {
        stopAdvertisingCount += 1
        isAdvertising = false
    }

    @discardableResult
    func sendNotification(_ data: Data, to centralID: UUID) -> Bool {
        sentNotifications.append((centralID: centralID, data: data))
        onNotificationSent?(centralID, data)
        return true
    }

    func simulateSubscribe(_ centralID: UUID, identifier: String? = nil) {
        onEvent?(.centralSubscribed(centralID: centralID))
        if let identifier, let pkt = Insta360CE80Protocol.makeCameraIdentifierPacket(identifier) {
            onEvent?(.receivedCameraWrite(centralID: centralID, data: pkt))
        }
    }

    func simulateUnsubscribe(_ centralID: UUID) {
        onEvent?(.centralUnsubscribed(centralID: centralID))
    }

    func simulateCameraWrite(_ data: Data, from centralID: UUID) {
        onEvent?(.receivedCameraWrite(centralID: centralID, data: data))
    }
}

@MainActor
private final class MockLunaTransport: Insta360LunaTransport {
    var managesStationKeepAliveInternally: Bool = false
    var isControlReady: Bool = false
    var connectedModel: LunaModel?
    var connectedSerial: String?
    var cameraHost: String = "192.168.8.190"
    var onEvent: (@MainActor (Insta360LunaTransportEvent) -> Void)?

    var modelToReportOnConnect: LunaModel? = .ultra
    var rawModelStringToReportOnConnect: String?
    var serialToReportOnConnect: String? = "LUNA001"
    var firmwareToReportOnConnect: String = "1.2.7"
    var startRecordingOutcome: CameraCommandOutcome = .confirmed
    var stopRecordingOutcome: CameraCommandOutcome = .confirmed
    var keepAliveFailureRemaining = 0
    var zoomSwitchResult = true

    private(set) var connectCalls: [(cameraID: UUID, route: LunaRoute, knownHost: LunaStationHost?)] = []
    private(set) var startRecordingCalls = 0
    private(set) var stopRecordingCalls = 0
    private(set) var keepAliveRequests: [LunaRequest] = []
    private(set) var zoomRequests: [Double] = []
    private(set) var keyframeRequests = 0
    private(set) var restartLiveCalls = 0
    private(set) var returnToAPCalls: [UUID] = []
    private(set) var disconnectCalls = 0

    var onStartRecording: (@MainActor () -> Void)?
    var onStopRecording: (@MainActor () -> Void)?
    var onKeepAliveSent: (@MainActor (LunaRequest) -> Void)?
    var onSelectZoom: (@MainActor (Double) -> Void)?

    func connect(
        cameraID: UUID,
        cameraName: String,
        modelName: String,
        route: LunaRoute,
        knownHost: LunaStationHost?
    ) async throws {
        connectCalls.append((cameraID: cameraID, route: route, knownHost: knownHost))
        onEvent?(.phase(.connecting))
        onEvent?(.phase(.negotiating))
        let reportedName = rawModelStringToReportOnConnect ?? modelToReportOnConnect?.reportedName ?? modelName
        connectedModel = LunaModel.identify(reportedName)
        connectedSerial = serialToReportOnConnect
        onEvent?(.deviceInformation(
            Insta360LunaDeviceInfo(
                model: reportedName,
                firmware: firmwareToReportOnConnect,
                serial: serialToReportOnConnect
            )
        ))
        isControlReady = connectedModel != nil
        if isControlReady {
            onEvent?(.phase(.streaming))
        }
    }

    func sendStartRecording() async -> CameraCommandOutcome {
        startRecordingCalls += 1
        onStartRecording?()
        return startRecordingOutcome
    }

    func sendStopRecording() async -> CameraCommandOutcome {
        stopRecordingCalls += 1
        onStopRecording?()
        return stopRecordingOutcome
    }

    func sendStationKeepAlive(_ request: LunaRequest) async throws {
        keepAliveRequests.append(request)
        onKeepAliveSent?(request)
        if keepAliveFailureRemaining > 0 {
            keepAliveFailureRemaining -= 1
            throw CameraBackendError.unavailable("Transient keepalive timeout")
        }
    }

    func selectZoomFactor(_ factor: Double) async -> Bool {
        zoomRequests.append(factor)
        onSelectZoom?(factor)
        return zoomSwitchResult
    }

    func requestKeyframe() async {
        keyframeRequests += 1
    }

    func restartLive() async throws {
        restartLiveCalls += 1
    }

    func returnToAccessPoint(cameraID: UUID) async throws -> LunaAccessPointReturn {
        returnToAPCalls.append(cameraID)
        return .returned
    }

    func disconnect() {
        disconnectCalls += 1
        isControlReady = false
        connectedModel = nil
    }

    func emitTelemetry(_ telemetry: Insta360LunaDeviceTelemetry) {
        onEvent?(.deviceTelemetry(telemetry))
    }

    func emitCapture(_ state: Insta360LunaCaptureState) {
        onEvent?(.captureState(state))
    }

    func emitUnexpectedDisconnect(_ reason: String = "TCP 6666 reset") {
        isControlReady = false
        connectedModel = nil
        onEvent?(.disconnected(reason: reason))
    }
}

private final class ManualTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .seconds(500)

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(current) }
    }

    func advance(by delta: Duration) {
        lock.withLock { current += delta }
    }
}

/// Deterministic manual sleep barrier allowing tests to inspect requested sleep durations and
/// step a 30-second keepalive loop one tick at a time without real wall-clock waits or spin loops.
private final class ManualSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedDurations: [Duration] = []
    private var sleepWaiters: [CheckedContinuation<Void, any Error>] = []
    private var countWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var durations: [Duration] {
        lock.withLock { recordedDurations }
    }

    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                let readyCountWaiters: [CheckedContinuation<Void, Never>]
                lock.lock()
                recordedDurations.append(duration)
                sleepWaiters.append(cont)
                let currentCount = recordedDurations.count
                readyCountWaiters = countWaiters.filter { currentCount >= $0.target }.map(\.continuation)
                countWaiters.removeAll { currentCount >= $0.target }
                lock.unlock()
                for waiter in readyCountWaiters {
                    waiter.resume()
                }
            }
        } onCancel: {
            cancelAll()
        }
    }

    func waitForWaiterCount(_ count: Int) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if recordedDurations.count >= count {
                lock.unlock()
                cont.resume()
            } else {
                countWaiters.append((target: count, continuation: cont))
                lock.unlock()
            }
        }
    }

    func releaseNext() {
        let cont: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard !sleepWaiters.isEmpty else { return nil }
            return sleepWaiters.removeFirst()
        }
        cont?.resume()
    }

    func cancelAll() {
        let (allSleep, allCount): ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Void, Never>]) = lock.withLock {
            let s = sleepWaiters
            let c = countWaiters.map(\.continuation)
            sleepWaiters.removeAll()
            countWaiters.removeAll()
            return (s, c)
        }
        for cont in allSleep {
            cont.resume(throwing: CancellationError())
        }
        for cont in allCount {
            cont.resume()
        }
    }
}

private func makeCE80Camera(
    nickname: String,
    modelName: String,
    advertisedName: String? = nil,
    verified: Bool = false
) -> KitCamera {
    var caps: [CameraCapability: CapabilitySupport] = [:]
    if verified {
        caps[.pair] = .confirmed
        caps[.startStopRecording] = .confirmed
        caps[.recordingState] = .confirmed
    }
    return KitCamera(
        nickname: nickname,
        role: "360 Angle",
        family: .insta360GPSRemote,
        modelName: modelName,
        bleAdvertisedName: advertisedName,
        capabilities: caps
    )
}

private func makeLunaCamera(
    nickname: String = "Luna Main",
    modelName: String = "Insta360 Luna Ultra",
    serial: String? = nil,
    verified: Bool = false
) -> KitCamera {
    var caps: [CameraCapability: CapabilitySupport] = [:]
    if verified {
        caps[.pair] = .confirmed
        caps[.joinShowNetwork] = .confirmed
        caps[.startStopRecording] = .confirmed
        caps[.recordingState] = .confirmed
    }
    return KitCamera(
        nickname: nickname,
        role: "Gimbal B-Cam",
        family: .insta360Luna,
        modelName: modelName,
        stationIdentity: serial.map { Data($0.utf8) },
        capabilities: caps
    )
}

@Suite("Insta360 X3/X4/X5/X6 CE80 and OpenCine Luna Adapter (#33)")
struct Insta360XSeriesAndLunaTests {

    // MARK: - X3/X4/X5/X6 Model Qualification & CE80 Wire Parsing

    @Test("Model qualification accepts GO 3S and X3/X4/X5/X6 and rejects unqualified or contradictory models")
    func ce80ModelQualificationGating() {
        #expect(Insta360CE80Model.identify(modelName: "Insta360 GO 3S") == .go3S)
        #expect(Insta360CE80Model.identify(modelName: "GO 3S", advertisedName: "GO 3S AB12CD") == .go3S)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X3") == .x3)
        #expect(Insta360CE80Model.identify(modelName: "ONE X3", advertisedName: "X3 11AA22") == .x3)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X4", advertisedName: "X4 98ZY76") == .x4)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X5", advertisedName: "X5 Q1W2E3") == .x5)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X6", advertisedName: "X6 77BB88") == .x6)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X5", advertisedName: "Q1W2E3") == .x5)
        #expect(Insta360CE80Model.identify(modelName: "Insta360", advertisedName: "X6 77BB88") == .x6)

        // X-series metadata flags.
        #expect(Insta360CE80Model.go3S.isXSeries == false)
        for xModel: Insta360CE80Model in [.x3, .x4, .x5, .x6] {
            #expect(xModel.isXSeries == true)
            #expect(xModel.supports360CaptureModes == true)
        }

        // Unqualified / unlisted models MUST be rejected.
        #expect(Insta360CE80Model.identify(modelName: "Insta360 Ace Pro") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 ONE RS") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X2") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X7") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 Luna Ultra") == nil)
        #expect(Insta360CE80Model.identify(modelName: "") == nil)

        // Contradictions between configured modelName and advertisedName MUST be rejected,
        // including 6-letter non-serial model names like "AcePro".
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X5", advertisedName: "X4 Q1W2E3") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X6", advertisedName: "Ace Pro Q1W2E3") == nil)
        #expect(Insta360CE80Model.identify(modelName: "Insta360 X5", advertisedName: "AcePro") == nil)

        // Serial extraction requires a word/separator boundary and never misreads bare model names.
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "X3 A1B2C3") == "A1B2C3")
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "X4-98ZY76") == "98ZY76")
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "X5_Q1W2E3") == "Q1W2E3")
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "Q1W2E3") == "Q1W2E3")
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "Insta360X5") == nil)
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "Insta360 X5") == nil)
    }

    @Test("X-series CE81 display parser decodes 8K/5.7K+/360/Single-Lens/PureVideo/InstaFrame and rejects ambiguous text")
    func xSeriesDisplayParsingAndAmbiguityRejection() throws {
        let validVideoDisplays = [
            "8K|30",
            "5.7K+|30",
            "360 8K|30",
            "360 VIDEO",
            "SINGLE LENS 4K|60",
            "SINGLE LENS",
            "SINGLE-LENS 4K|30",
            "ACTIVE HDR 5.7K+|30",
            "PUREVIDEO 4K|30",
            "PURE VIDEO 4K|30",
            "INSTAFRAME 5.7K|30",
            "BULLET TIME 4K|120",
            "ME MODE 4K|30",
            "ROAD MODE 4K|30",
            "FLAT 4K|60",
        ]
        for text in validVideoDisplays {
            let pkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: text))
            let update = try #require(Insta360CE80Protocol.parseStatusUpdate(pkt))
            #expect(update.isRecording == false, "Expected idle video for '\(text)'")
            #expect(update.cameraMode == .video, "Expected .video mode for '\(text)'")
            #expect(update.hasAmbiguousRecordingEvidence == false)
        }

        let timelapsePkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "TIMESHIFT 8K|30"))
        let timelapseUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(timelapsePkt))
        #expect(timelapseUpdate.isRecording == false)
        #expect(timelapseUpdate.cameraMode == .timelapse)

        let photoPkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "360 72MP"))
        let photoUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(photoPkt))
        #expect(photoUpdate.isRecording == false)
        #expect(photoUpdate.cameraMode == .photo)

        // Lone qualifiers, malformed dot-only formats, and conflicting frames MUST stay unknown (`isRecording == nil`).
        for unknownText in ["360", "ACTIVE", "SINGLE", "LENS", "TIME", "MODE", "FLAT", "FLAT PHOTO", "ERROR 8K|30", ".MP", "..K|30", "0K|30"] {
            let pkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: unknownText))
            let update = try #require(Insta360CE80Protocol.parseStatusUpdate(pkt))
            #expect(update.isRecording == nil, "Expected unknown recording state for '\(unknownText)'")
        }

        // Ambiguous recording marker MUST flag `hasAmbiguousRecordingEvidence` and stay unknown.
        let ambiguousPkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "SINGLE LENS REC 00:00:65"))
        let ambiguousUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(ambiguousPkt))
        #expect(ambiguousUpdate.isRecording == nil)
        #expect(ambiguousUpdate.hasAmbiguousRecordingEvidence == true)
    }

    @Test("Bundled camera catalog includes X3/X4/X5/X6 and Luna Ultra/Pro with matching compiledFallback")
    func catalogIncludesXSeriesAndLunaModels() throws {
        let bundled = try CameraCatalog.loadFromBundle()
        for id in [
            "insta360-x3",
            "insta360-x4",
            "insta360-x5",
            "insta360-x6",
            "insta360-luna-ultra",
            "insta360-luna-pro",
        ] {
            let entry = try #require(bundled.model(id: id), "Missing catalog model \(id)")
            let fallback = try #require(CameraCatalog.compiledFallback.model(id: id), "Missing fallback model \(id)")
            #expect(entry.family == fallback.family)
            #expect(entry.controlTransport == fallback.controlTransport)
            #expect(entry.capabilities == fallback.capabilities)
        }

        let x5 = try #require(bundled.match(modelName: "Insta360 X5"))
        #expect(x5.family == .insta360GPSRemote)
        #expect(x5.controlTransport == .bleGPSRemote)

        let lunaUltra = try #require(bundled.match(modelName: "Luna Ultra"))
        #expect(lunaUltra.family == .insta360Luna)
        #expect(lunaUltra.controlTransport == .wifiStation)
        #expect(lunaUltra.capabilities.multiLens == true)
        #expect(lunaUltra.capabilities.opticalStops == [1.0, 3.0])

        let lunaPro = try #require(bundled.match(modelName: "Luna Pro"))
        #expect(lunaPro.family == .insta360Luna)
        #expect(lunaPro.capabilities.multiLens == false)
        #expect(lunaPro.capabilities.opticalStops == [1.0])
    }

    @Test("Unqualified CE80 model is refused cleanly before advertising or transmitting any BLE packet")
    @MainActor
    func unqualifiedCE80ModelRefusedCleanly() async {
        let transport = MockXSeriesPeripheralTransport()
        let cam = makeCE80Camera(nickname: "Ace Pro", modelName: "Insta360 Ace Pro", verified: true)
        let session = Insta360GPSRemoteSession(
            camera: cam,
            transport: transport,
            timing: .init(heartbeatInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )

        #expect(session.qualifiedModel == nil)
        #expect(session.isModelQualified == false)

        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(transport.startAdvertisingCalls.isEmpty)
        #expect(session.lastError?.contains("not qualified") == true)

        if case .notSent = await session.startRecording() {} else {
            Issue.record("Expected unqualified model startRecording() to return .notSent")
        }
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Expected unqualified model stopRecording() to return .notSent")
        }
        if case .notSent = await session.toggleScreen() {} else {
            Issue.record("Expected unqualified model toggleScreen() to return .notSent")
        }
        #expect(await session.runCapabilityTest() == false)
        #expect(transport.sentNotifications.isEmpty)

        let snap = session.multicamSnapshot(at: .now())
        #expect(snap.capabilities.unsupported.contains(.recording))
    }

    @Test("Independent per-unit 3-second hardware verification works across X3/X4/X5/X6 without cross-unit leakage")
    @MainActor
    func independentPerUnitVerificationForXSeries() async throws {
        let xModels: [(modelName: String, expected: Insta360CE80Model, serial: String, idleText: String)] = [
            ("Insta360 X3", .x3, "X30001", "5.7K|30"),
            ("Insta360 X4", .x4, "X40002", "8K|30"),
            ("Insta360 X5", .x5, "X50003", "PUREVIDEO 4K|30"),
            ("Insta360 X6", .x6, "X60004", "SINGLE LENS 4K|60"),
        ]

        for entry in xModels {
            let clock = ManualTestClock()
            let transport = MockXSeriesPeripheralTransport()
            let centralID = UUID()
            var isRec = false
            transport.onNotificationSent = { cid, data in
                guard data == Insta360CE80Protocol.shutterTogglePacket(sequence: data[4]) else { return }
                isRec.toggle()
                let replyText = isRec ? ".00:00:01" : entry.idleText
                if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: replyText) {
                    transport.simulateCameraWrite(pkt, from: cid)
                }
            }

            let session = Insta360GPSRemoteSession(
                camera: makeCE80Camera(nickname: entry.modelName, modelName: entry.modelName, verified: false),
                transport: transport,
                timing: .init(heartbeatInterval: .zero, capabilityTestHold: .seconds(3)),
                now: clock.now,
                sleep: { _ in },
                logStore: nil
            )

            #expect(session.qualifiedModel == entry.expected)
            #expect(session.camera.isHardwareVerified == false)

            await session.connect()
            transport.simulateSubscribe(centralID, identifier: entry.serial)
            let idlePkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: entry.idleText))
            transport.simulateCameraWrite(idlePkt, from: centralID)
            #expect(session.telemetry.recording == .stopped)

            let verified = await session.runCapabilityTest()
            #expect(verified == true)
            #expect(session.camera.isHardwareVerified == true)
            #expect(session.camera.bleIdentifier == centralID)
            #expect(session.camera.bleAdvertisedName == "\(entry.expected.shortAdvertisedPrefix) \(entry.serial)")
            #expect(transport.sentNotifications.count == 2)
        }

        // Verify a SECOND physical X5 unit cannot inherit Unit 1's hardware verification.
        let transportA = MockXSeriesPeripheralTransport()
        let transportB = MockXSeriesPeripheralTransport()
        let unitA = Insta360GPSRemoteSession(
            camera: makeCE80Camera(nickname: "X5 Stage Left", modelName: "Insta360 X5", advertisedName: "X5 AAA111", verified: true),
            transport: transportA,
            timing: .init(heartbeatInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )
        let unitB = Insta360GPSRemoteSession(
            camera: makeCE80Camera(nickname: "X5 Stage Right", modelName: "Insta360 X5", advertisedName: "X5 BBB222", verified: false),
            transport: transportB,
            timing: .init(heartbeatInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )

        let cidA = UUID()
        let cidB = UUID()
        await unitA.connect()
        await unitB.connect()
        transportA.simulateSubscribe(cidA, identifier: "AAA111")
        transportB.simulateSubscribe(cidB, identifier: "BBB222")
        let idle = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "8K|30"))
        transportA.simulateCameraWrite(idle, from: cidA)
        transportB.simulateCameraWrite(idle, from: cidB)

        transportA.onNotificationSent = { cid, _ in
            if let rec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                transportA.simulateCameraWrite(rec, from: cid)
            }
        }

        let result = await GroupRecordCoordinator.startAll(sessions: [unitA, unitB])
        #expect(result.confirmedCameraIDs == [unitA.cameraID])
        #expect(result.exclusions.contains(where: { $0.id == unitB.cameraID }))
        #expect(transportB.sentNotifications.isEmpty)
    }

    @Test("X-series CE80 enforces unknown-state refusal, disconnect-never-stops, and safe screen toggle")
    @MainActor
    func xSeriesRecordingSafetyAndScreenToggle() async throws {
        let clock = ManualTestClock()
        let transport = MockXSeriesPeripheralTransport()
        let centralID = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeCE80Camera(nickname: "X6 Overhead", modelName: "Insta360 X6", advertisedName: "X6 Z9Y8X7", verified: true),
            transport: transport,
            timing: .init(telemetryStaleTimeout: .seconds(6), heartbeatInterval: .zero),
            now: clock.now,
            sleep: { _ in },
            logStore: nil
        )

        await session.connect()
        transport.simulateSubscribe(centralID, identifier: "Z9Y8X7")
        #expect(session.telemetry.recording == .unknown)

        // Unknown state MUST refuse Start and Stop with zero toggles sent.
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Start must refuse when unknown")
        }
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Stop must refuse when unknown")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Confirm recording, then test screen toggle (must NOT alter recording state).
        let recPkt = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:12"))
        transport.simulateCameraWrite(recPkt, from: centralID)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 12))

        let screenOutcome = await session.toggleScreen()
        #expect(screenOutcome == .acceptedUnconfirmed)
        #expect(transport.sentNotifications.count == 1)
        #expect(transport.sentNotifications[0].data == Insta360CE80Protocol.screenTogglePacket(sequence: 0))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 12))

        // Staleness -> unknown, NEVER sends stop.
        clock.advance(by: .seconds(7))
        session.evaluateStaleness()
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.count == 1)

        // Confirm recording again, then disconnect -> unknown, NEVER sends stop.
        let recPkt2 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:20"))
        transport.simulateCameraWrite(recPkt2, from: centralID)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 20))
        session.disconnect()
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.count == 1)
    }

    // MARK: - OpenCine Insta360Apple Luna Adapter

    @Test("OpenCine Luna constants, module wiring, and model gate match pinned BE80 / TCP 6666 / 30 s contract")
    @MainActor
    func lunaConstantsAndModelGate() {
        #expect(Insta360LunaConstants.bleServiceUUID == "0000BE80-0000-1000-8000-00805F9B34FB")
        #expect(Insta360LunaConstants.controlTCPPort == 6666)
        #expect(Insta360LunaConstants.stationKeepAliveInterval == .seconds(30))
        #expect(Insta360LunaConstants.defaultConfiguration.keychainService == "com.littledoginds.stagecam.insta360.luna")
        #expect(Insta360LunaConstants.defaultConfiguration.appName == "StageCam")

        // Real OpenCineLunaTransport instantiates cleanly with StageCam's own keychain service.
        let realTransport = OpenCineLunaTransport(logStore: nil)
        #expect(realTransport.managesStationKeepAliveInternally == true)
        #expect(realTransport.backend.configuration.keychainService == "com.littledoginds.stagecam.insta360.luna")

        // Model gate accepts Luna Ultra / Pro and rejects non-Luna and unknown Luna variants.
        #expect(Insta360LunaModelGate.identify(reportedModel: "Insta360 Luna Ultra") == .ultra)
        #expect(Insta360LunaModelGate.identify(reportedModel: "Luna Pro") == .pro)
        #expect(Insta360LunaModelGate.identify(reportedModel: "Insta360 X5") == nil)
        #expect(Insta360LunaModelGate.identify(reportedModel: "Insta360 ONE RS") == nil)
        #expect(Insta360LunaModelGate.identify(reportedModel: "Insta360 Luna Air") == nil)

        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Insta360 Luna") == true)
        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Luna") == true)
        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Insta360 Luna Ultra") == true)
        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Insta360 Luna Pro") == true)
        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Insta360 X5") == false)
        #expect(Insta360LunaModelGate.isAllowedBeforeIdentification("Insta360 Luna Air") == false)
        #expect(Insta360LunaModelGate.unsupportedMessage(for: "Insta360 Luna Air").contains("StageCam"))
    }

    @Test("Luna session rejects unsupported bodies before and after option 48 without sending stop-recording")
    @MainActor
    func lunaModelGateRefusesUnsupportedCameras() async {
        // 1. Pre-connect refusal for non-Luna modelName.
        let preTransport = MockLunaTransport()
        let nonLuna = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Wrong Cam", modelName: "Insta360 ONE RS"),
            transport: preTransport,
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )
        await nonLuna.connect(route: .station(LunaStationNetwork(ssid: "StageShow", password: "showpassword", hotspot: false)))
        #expect(nonLuna.linkStatus == .disconnected)
        #expect(preTransport.connectCalls.isEmpty)
        #expect(preTransport.stopRecordingCalls == 0)
        #expect(nonLuna.lastError?.contains("ONE RS") == true)

        // 2. Post-option-48 refusal when generic "Insta360 Luna" sighting reports an unknown Luna variant.
        let postTransport = MockLunaTransport()
        postTransport.modelToReportOnConnect = nil
        postTransport.rawModelStringToReportOnConnect = "Insta360 Luna Air"
        let unknownVariant = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Unknown", modelName: "Insta360 Luna"),
            transport: postTransport,
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )
        await unknownVariant.connect(route: .station(LunaStationNetwork(ssid: "StageShow", password: "showpassword", hotspot: false)))
        #expect(unknownVariant.linkStatus == .disconnected)
        #expect(unknownVariant.connectedModel == nil)
        #expect(postTransport.stopRecordingCalls == 0)
        #expect(postTransport.disconnectCalls >= 1)
        #expect(unknownVariant.lastError?.contains("Luna Air") == true)

        // 3. Invalid WPA2 password (< 8 chars non-empty) refused before connect.
        let badWifiTransport = MockLunaTransport()
        let badWifiSession = Insta360LunaSession(
            camera: makeLunaCamera(),
            transport: badWifiTransport,
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )
        await badWifiSession.connect(route: .station(LunaStationNetwork(ssid: "StageShow", password: "short", hotspot: false)))
        #expect(badWifiSession.linkStatus == .disconnected)
        #expect(badWifiTransport.connectCalls.isEmpty)
    }

    @Test("Luna station mode schedules 30-second SetWifiConnectionInfo keepalive, tolerates misses, redacts passwords, and cancels on disconnect")
    @MainActor
    func lunaStationKeepAliveScheduling() async {
        let clock = ManualTestClock()
        let sleepGate = ManualSleepGate()
        let transport = MockLunaTransport()
        transport.managesStationKeepAliveInternally = false
        transport.keepAliveFailureRemaining = 0

        let secretPassword = "SuperSecretShowPassword99!"
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luna-keepalive-test-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let logStore = SessionLogStore(fileURL: logURL)

        let network = LunaStationNetwork(ssid: "StageShow5G", password: secretPassword, hotspot: false)
        let session = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Ultra A", modelName: "Insta360 Luna Ultra"),
            transport: transport,
            stationNetwork: network,
            timing: .init(
                stationKeepAliveInterval: .seconds(30),
                monitorInterval: .zero
            ),
            now: clock.now,
            sleep: sleepGate.sleep,
            logStore: logStore
        )

        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.isStationRouteActive == true)

        // Wait for immediate first keepalive + first 30 s sleep registration.
        await sleepGate.waitForWaiterCount(1)
        #expect(transport.keepAliveRequests.count == 1)
        #expect(session.stationKeepAliveSentCount == 1)
        #expect(transport.keepAliveRequests[0].command == .setWifiConnectionInfo)
        #expect(transport.keepAliveRequests[0].wireCode == 112)
        #expect(transport.keepAliveRequests[0].requiresEncryption == false)
        #expect(sleepGate.durations == [.seconds(30)])

        // Start recording, inject a transient keepalive miss on tick 2 -> MUST NOT stop recording or disconnect.
        transport.emitCapture(.recording(elapsedSeconds: 5))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 5))
        transport.keepAliveFailureRemaining = 1

        clock.advance(by: .seconds(30))
        sleepGate.releaseNext()
        await sleepGate.waitForWaiterCount(2)
        #expect(transport.keepAliveRequests.count == 2)
        #expect(session.stationKeepAliveFailureCount == 1)
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 5))
        #expect(transport.stopRecordingCalls == 0)
        #expect(sleepGate.durations == [.seconds(30), .seconds(30)])

        // Tick 3 recovers cleanly after another 30 s interval.
        clock.advance(by: .seconds(30))
        sleepGate.releaseNext()
        await sleepGate.waitForWaiterCount(3)
        #expect(transport.keepAliveRequests.count == 3)
        #expect(session.stationKeepAliveSentCount == 2)
        #expect(sleepGate.durations == [.seconds(30), .seconds(30), .seconds(30)])

        // Disconnect cancels keepalive loop immediately and NEVER sends stop-recording.
        session.disconnect()
        sleepGate.cancelAll()
        for _ in 0..<20 { await Task.yield() }
        #expect(transport.keepAliveRequests.count == 3)
        #expect(transport.stopRecordingCalls == 0)
        #expect(session.telemetry.recording == .unknown)

        // Wi-Fi password MUST NEVER appear in session logs.
        logStore.flush()
        let logContents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        #expect(!logContents.contains(secretPassword))
    }

    @Test("Luna enforces unknown-state safety, disconnect-never-stops, and blocks live-view recovery while recording")
    @MainActor
    func lunaRecordingSafetyInvariants() async {
        let clock = ManualTestClock()
        let transport = MockLunaTransport()
        transport.managesStationKeepAliveInternally = true

        let session = Insta360LunaSession(
            camera: makeLunaCamera(verified: true),
            transport: transport,
            stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
            timing: .init(telemetryStaleTimeout: .seconds(10), monitorInterval: .zero),
            now: clock.now,
            sleep: { _ in },
            logStore: nil
        )

        await session.connect()
        #expect(session.telemetry.recording == .unknown)

        // 1. Unknown state refuses Start, Stop, live-view stall recovery, and returnToAccessPoint().
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Start must refuse when unknown")
        }
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Stop must refuse when unknown")
        }
        #expect(await session.recoverLivePreviewIfIdle(restartStream: true) == false)
        await #expect(throws: CameraBackendError.self) {
            _ = try await session.returnToAccessPoint()
        }
        #expect(transport.startRecordingCalls == 0)
        #expect(transport.stopRecordingCalls == 0)
        #expect(transport.restartLiveCalls == 0)
        #expect(transport.keyframeRequests == 0)
        #expect(transport.returnToAPCalls.isEmpty)

        // 1b. Idle capture state with `shootingMode == nil` stays `.notReady` and refuses Start.
        transport.emitCapture(.idle)
        #expect(session.multicamSnapshot(at: clock.now()).capabilities.descriptors[.recording]?.availability == .unavailable(.notReady))
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Start must refuse before shootingMode is reported")
        }
        #expect(transport.startRecordingCalls == 0)

        // 2. Confirmed idle with video shooting mode allows live-view recovery.
        transport.emitTelemetry(Insta360LunaDeviceTelemetry(shootingMode: .video, batteryPercent: 84, frameRate: 30.0))
        transport.emitCapture(.idle)
        #expect(session.telemetry.recording == .stopped)
        #expect(session.telemetry.frameRate == 30.0)
        #expect(await session.recoverLivePreviewIfIdle(restartStream: false) == true)
        #expect(transport.keyframeRequests == 1)

        // 3. Confirmed recording blocks live-view stall recovery and returnToAccessPoint().
        #expect(await session.startRecording() == .confirmed)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(await session.recoverLivePreviewIfIdle(restartStream: false) == false)
        #expect(await session.recoverLivePreviewIfIdle(restartStream: true) == false)
        #expect(transport.keyframeRequests == 1)
        #expect(transport.restartLiveCalls == 0)

        await #expect(throws: CameraBackendError.self) {
            _ = try await session.returnToAccessPoint()
        }
        #expect(transport.returnToAPCalls.isEmpty)
        #expect(transport.stopRecordingCalls == 0)

        // 4. Transitional `.stopping` capture state stays `.unknown` and blocks returnToAccessPoint().
        transport.emitCapture(.stopping)
        #expect(session.telemetry.recording == .unknown)
        await #expect(throws: CameraBackendError.self) {
            _ = try await session.returnToAccessPoint()
        }
        #expect(transport.returnToAPCalls.isEmpty)

        // 5. Staleness while recording -> `.unknown` without sending stop, and blocks returnToAccessPoint().
        transport.emitCapture(.recording(elapsedSeconds: 42))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 42))
        clock.advance(by: .seconds(11))
        session.evaluateStaleness()
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.stopRecordingCalls == 0)
        await #expect(throws: CameraBackendError.self) {
            _ = try await session.returnToAccessPoint()
        }
        #expect(transport.returnToAPCalls.isEmpty)

        // 6. Unsolicited 8208 notification (`captureSeconds == 0`) while rolling preserves timer and epoch.
        transport.emitCapture(.recording(elapsedSeconds: 50))
        let epochBefore8208 = session.recordingEpoch
        let revBefore8208 = session.admissionRevision
        transport.emitCapture(.recording(elapsedSeconds: 0))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 50))
        #expect(session.recordingEpoch == epochBefore8208)
        #expect(session.admissionRevision == revBefore8208)

        // 7. Unexpected disconnect while recording -> `.unknown` without sending stop.
        transport.emitUnexpectedDisconnect("Wi-Fi dropped")
        #expect(session.linkStatus == .disconnected)
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.stopRecordingCalls == 0)
    }

    @Test("Luna 3-second hardware verification binds serial, gates optical lenses, and enforces mid-test disconnect safety")
    @MainActor
    func lunaHardwareVerificationAndOpticalLenses() async {
        // 1. Luna Ultra passes 3 s test, binds serial, and exposes 1x/3x optical lenses.
        let ultraTransport = MockLunaTransport()
        ultraTransport.managesStationKeepAliveInternally = true
        ultraTransport.modelToReportOnConnect = .ultra
        ultraTransport.serialToReportOnConnect = "LUNA-ULTRA-01"

        let ultra = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Ultra", modelName: "Insta360 Luna", verified: false),
            transport: ultraTransport,
            stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
            timing: .init(monitorInterval: .zero, capabilityTestHold: .seconds(3)),
            sleep: { _ in },
            logStore: nil
        )

        await ultra.connect()
        ultraTransport.emitTelemetry(Insta360LunaDeviceTelemetry(shootingMode: .video, batteryPercent: 90, storageFreeMB: 32_000, storageTotalMB: 64_000))
        ultraTransport.emitCapture(.idle)

        #expect(ultra.hasMultipleOpticalLenses == true)
        #expect(ultra.availableOpticalLenses.map(\.displayLabel) == ["1x", "3x"])
        let tele = try! #require(ultra.availableOpticalLenses.first(where: { $0.zoomFactor == 3.0 }))

        // Run 3 s hardware test BEFORE any optical lens switch or video frame:
        // capabilities MUST reflect observed evidence only (never fabricate gimbal/lens/preview!).
        #expect(ultra.camera.isHardwareVerified == false)
        let passed = await ultra.runCapabilityTest()
        #expect(passed == true)
        #expect(ultra.camera.isHardwareVerified == true)
        #expect(ultra.camera.modelName == "Insta360 Luna Ultra")
        #expect(ultra.camera.stationIdentity == Data("LUNA-ULTRA-01".utf8))
        #expect(ultra.camera.capabilities[.livePreview] == nil)
        #expect(ultra.camera.capabilities[.gimbalMoves] == nil)
        #expect(ultra.camera.capabilities[.switchLensOrZoom] == nil)
        #expect(ultra.camera.capabilities[.battery] == .confirmed)
        #expect(ultra.camera.capabilities[.storage] == .confirmed)
        #expect(ultraTransport.startRecordingCalls == 1)
        #expect(ultraTransport.stopRecordingCalls == 1)

        // Now ACK-confirmed optical lens switch confirms `.switchLensOrZoom` from real evidence.
        #expect(await ultra.selectOpticalLens(tele) == true)
        #expect(ultraTransport.zoomRequests == [3.0])
        #expect(ultra.camera.capabilities[.switchLensOrZoom] == .confirmed)

        // Receiving a live preview video frame before re-testing confirms `.livePreview` from real evidence.
        ultraTransport.onEvent?(.videoFrameReceived(timestampMilliseconds: 1000, byteCount: 4096))
        #expect(await ultra.runCapabilityTest() == true)
        #expect(ultra.camera.capabilities[.livePreview] == .confirmed)

        // Optical lens switch racing with disconnect MUST NOT mutate zoom state on the disconnected session.
        ultraTransport.onSelectZoom = { _ in
            ultra.disconnect()
        }
        let wide = try! #require(ultra.availableOpticalLenses.first(where: { $0.zoomFactor == 1.0 }))
        #expect(await ultra.selectOpticalLens(wide) == false)
        #expect(ultra.hasReportedZoomFactor == false)
        #expect(ultra.pendingOpticalLensID == nil)

        // 1b. A different, nil, or empty Luna serial attempting to inherit Unit 1's verified camera MUST be rejected.
        for badSerial in [Optional<String>.some("LUNA-IMPOSTOR-99"), Optional<String>.some(""), nil] {
            let impostorTransport = MockLunaTransport()
            impostorTransport.managesStationKeepAliveInternally = true
            impostorTransport.modelToReportOnConnect = .ultra
            impostorTransport.serialToReportOnConnect = badSerial
            let impostorSession = Insta360LunaSession(
                camera: ultra.camera,
                transport: impostorTransport,
                stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
                timing: .init(monitorInterval: .zero),
                sleep: { _ in },
                logStore: nil
            )
            await impostorSession.connect()
            #expect(impostorSession.linkStatus == .disconnected)
            #expect(impostorSession.lastError?.contains("does not match verified camera") == true)
            #expect(impostorTransport.stopRecordingCalls == 0)
        }

        // 2. Luna Pro exposes single 1x lens only and rejects 3x telephoto stop.
        let proTransport = MockLunaTransport()
        proTransport.managesStationKeepAliveInternally = true
        proTransport.modelToReportOnConnect = .pro
        proTransport.serialToReportOnConnect = "LUNA-PRO-01"
        let pro = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Pro", modelName: "Insta360 Luna Pro", verified: false),
            transport: proTransport,
            stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )
        await pro.connect()
        #expect(pro.hasMultipleOpticalLenses == false)
        #expect(pro.availableOpticalLenses.map(\.displayLabel) == ["1x"])
        #expect(await pro.selectOpticalLens(tele) == false)
        #expect(proTransport.zoomRequests.isEmpty)

        // 3. Mid-test disconnect during 3 s hold MUST abort without sending late Stop.
        let dropTransport = MockLunaTransport()
        dropTransport.managesStationKeepAliveInternally = true
        let dropSession = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Drop", modelName: "Insta360 Luna Ultra", verified: false),
            transport: dropTransport,
            stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
            timing: .init(monitorInterval: .zero, capabilityTestHold: .seconds(3)),
            sleep: { _ in
                await MainActor.run {
                    dropTransport.emitUnexpectedDisconnect("Dropped mid 3 s hold")
                }
            },
            logStore: nil
        )
        await dropSession.connect()
        dropTransport.emitTelemetry(Insta360LunaDeviceTelemetry(shootingMode: .video))
        dropTransport.emitCapture(.idle)

        let dropPassed = await dropSession.runCapabilityTest()
        #expect(dropPassed == false)
        #expect(dropSession.camera.isHardwareVerified == false)
        #expect(dropTransport.startRecordingCalls == 1)
        #expect(dropTransport.stopRecordingCalls == 0)
    }

    @Test("Multi-vendor GroupRecordCoordinator coordinates verified X5, X6, and station Luna Ultra while isolating AP-only Luna and unverified units")
    @MainActor
    func multiVendorGroupControlWithXSeriesAndLuna() async throws {
        let x5Transport = MockXSeriesPeripheralTransport()
        let x5CID = UUID()
        var x5Rec = false
        x5Transport.onNotificationSent = { cid, _ in
            x5Rec.toggle()
            let text = x5Rec ? ".00:00:01" : "8K|30"
            if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: text) {
                x5Transport.simulateCameraWrite(pkt, from: cid)
            }
        }
        let x5Session = Insta360GPSRemoteSession(
            camera: makeCE80Camera(nickname: "X5 Wide", modelName: "Insta360 X5", advertisedName: "X5 111AAA", verified: true),
            transport: x5Transport,
            timing: .init(heartbeatInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )

        let lunaStationTransport = MockLunaTransport()
        lunaStationTransport.managesStationKeepAliveInternally = true
        lunaStationTransport.serialToReportOnConnect = "LUNA-ST-1"
        let lunaStationSession = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna Station", modelName: "Insta360 Luna Ultra", serial: "LUNA-ST-1", verified: true),
            transport: lunaStationTransport,
            stationNetwork: LunaStationNetwork(ssid: "StageShow5G", password: "showpassword", hotspot: false),
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )

        let lunaAPTransport = MockLunaTransport()
        lunaAPTransport.managesStationKeepAliveInternally = true
        lunaAPTransport.serialToReportOnConnect = "LUNA-AP-1"
        let lunaAPSession = Insta360LunaSession(
            camera: makeLunaCamera(nickname: "Luna AP Only", modelName: "Insta360 Luna Ultra", serial: "LUNA-AP-1", verified: true),
            transport: lunaAPTransport,
            stationNetwork: nil,
            timing: .init(monitorInterval: .zero),
            sleep: { _ in },
            logStore: nil
        )

        await x5Session.connect()
        x5Transport.simulateSubscribe(x5CID, identifier: "111AAA")
        let idleX5 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "8K|30"))
        x5Transport.simulateCameraWrite(idleX5, from: x5CID)

        await lunaStationSession.connect()
        lunaStationTransport.emitTelemetry(Insta360LunaDeviceTelemetry(shootingMode: .video))
        lunaStationTransport.emitCapture(.idle)

        await lunaAPSession.connect() // camera AP route -> ineligible for multicam per LunaMulticamPolicy
        lunaAPTransport.emitTelemetry(Insta360LunaDeviceTelemetry(shootingMode: .video))
        lunaAPTransport.emitCapture(.idle)

        let sessions: [any GroupRecordableSession] = [x5Session, lunaStationSession, lunaAPSession]

        // Start All rolls X5 and Station Luna Ultra, and excludes AP-only Luna.
        let startResult = await GroupRecordCoordinator.startAll(sessions: sessions)
        #expect(Set(startResult.confirmedCameraIDs) == Set([x5Session.cameraID, lunaStationSession.cameraID]))
        #expect(startResult.exclusions.contains(where: { $0.id == lunaAPSession.cameraID }))
        #expect(lunaAPTransport.startRecordingCalls == 0)

        // Confirmed Stop All stops both active takes cleanly (even after an unsolicited Luna 8208
        // notification carrying `captureSeconds == 0` arrives mid-take).
        lunaStationTransport.emitCapture(.recording(elapsedSeconds: 4))
        lunaStationTransport.emitCapture(.recording(elapsedSeconds: 0))
        let stopPlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: sessions))
        #expect(Set(stopPlan.targetCameraIDs) == Set([x5Session.cameraID, lunaStationSession.cameraID]))
        let stopResult = try #require(await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: sessions))
        #expect(Set(stopResult.confirmedCameraIDs) == Set([x5Session.cameraID, lunaStationSession.cameraID]))
        #expect(x5Session.telemetry.recording == .stopped)
        #expect(lunaStationSession.telemetry.recording == .stopped)
    }

    @Test("OpenCineLunaTransport integrates with real LunaCameraBackend/LunaCameraSession and maps protocol refusals honestly")
    @MainActor
    func openCineLunaTransportStageMappingAndReviewBackend() async {
        // Verify CommandStage mapping (especially cameraRefused -> .refused vs other rejections -> .notSent).
        #expect(OpenCineLunaTransport.mapStage(.confirmed) == .confirmed)
        #expect(OpenCineLunaTransport.mapStage(.timedOut) == .timedOut)
        #expect(OpenCineLunaTransport.mapStage(.outcomeUnknown) == .outcomeUnknown)
        if case .refused = OpenCineLunaTransport.mapStage(.rejected(.cameraRefused)) {} else {
            Issue.record("Expected .cameraRefused to map to .refused")
        }
        if case .notSent = OpenCineLunaTransport.mapStage(.rejected(.notConnected)) {} else {
            Issue.record("Expected .notConnected to map to .notSent")
        }
        if case .refused = OpenCineLunaTransport.mapStage(.failed(.notApplied)) {} else {
            Issue.record("Expected .notApplied to map to .refused")
        }
        #expect(OpenCineLunaTransport.mapStage(.failed(.superseded)) == .outcomeUnknown)

        #if DEBUG
        // Drive the real OpenCineLunaTransport against OpenCine's in-process LunaReviewCamera
        // (zero network I/O) to verify real LunaCameraBackend + LunaCameraSession wiring.
        let transport = OpenCineLunaTransport(logStore: nil)
        let reviewCam = LunaReviewCamera(clips: [])
        transport.backend.connect(review: reviewCam)
        let coreSession = transport.backend.openSession()
        #expect(transport.isControlReady == true)
        #expect(coreSession.current.connection == .ready)

        // Without shootingMode reported yet, real LunaCameraSession rejects startRecording cleanly.
        let outcome = await transport.sendStartRecording()
        if case .notSent = outcome {} else {
            Issue.record("Expected real LunaCameraSession without shootingMode to reject with .notSent, got \(outcome)")
        }

        // Disconnect closes cleanly without ever sending stopCapture (cmd 5).
        transport.disconnect()
        #expect(transport.isControlReady == false)
        #expect(reviewCam.received.allSatisfy { $0.command != .stopCapture })
        #endif
    }
}
