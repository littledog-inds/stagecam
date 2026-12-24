import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class CommandTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xB000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append((seq, frame))
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class CommandTestTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var reachableHosts: Set<String> = []
    var handlesByHost: [String: CommandTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoConfirmHosts: Set<String> = []

    func localStationAddress() -> String? { localIP }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { reachableHosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        let handle = CommandTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let wantRec = frame.payload == [0x01]
            if self.autoConfirmHosts.contains(host) {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                    ))
                    onFrame(makeCommandStatusFrame(recording: wantRec, elapsed: wantRec ? 1 : 0))
                }
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private final class CommandTestKitStore: ShowKitPersistence, @unchecked Sendable {
    var stored: ShowKit
    init(_ kit: ShowKit) { self.stored = kit }
    func load() throws -> ShowKit { stored }
    func save(_ kit: ShowKit) throws { stored = kit }
}

private let commandTestVerifiedCapabilities: [CameraCapability: CapabilitySupport] = [
    .joinShowNetwork: .confirmed,
    .startStopRecording: .confirmed,
    .recordingState: .confirmed,
]

private func makeCommandStatusFrame(recording: Bool, elapsed: UInt16 = 0, remainingSec: UInt32 = 3600) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[17] = UInt8(remainingSec & 0xFF)
    payload[18] = UInt8((remainingSec >> 8) & 0xFF)
    payload[19] = UInt8((remainingSec >> 16) & 0xFF)
    payload[20] = UInt8((remainingSec >> 24) & 0xFF)
    payload[29] = UInt8(elapsed & 0xFF)
    payload[30] = UInt8((elapsed >> 8) & 0xFF)
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

@MainActor
private func makeConnectedCommandTestStore(
    hosts: [String] = ["192.168.8.201", "192.168.8.202"]
) async -> (store: StageControllerStore, transport: CommandTestTransport) {
    let cameras = hosts.enumerated().map { idx, host in
        KitCamera(
            nickname: "Cam \(idx + 1)",
            role: idx == 0 ? "Wide" : "Close-up",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: host,
            capabilities: commandTestVerifiedCapabilities
        )
    }
    let kit = ShowKit(showNetworkSSID: "SHOW", cameras: cameras)
    let kitStore = CommandTestKitStore(kit)
    let transport = CommandTestTransport()
    transport.reachableHosts = Set(hosts)
    transport.autoConfirmHosts = Set(hosts)
    let store = StageControllerStore(
        transport: transport,
        persistence: kitStore,
        secrets: InMemorySecretStore(),
        takeSidecars: InMemoryShowTakeSidecarStore(),
        locationProvider: NullLocationTaggingProvider(),
        timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
    )
    for camera in cameras {
        await store.connectCamera(camera.id)
        if let host = camera.lastKnownHost, let onFrame = transport.onFrameByHost[host] {
            onFrame(makeCommandStatusFrame(recording: false, elapsed: 0))
        }
    }
    return (store, transport)
}

@Suite("iPadOS Platform Commands & Safety Routing")
struct PlatformCommandsTests {
    @Test("Stop All keyboard shortcut always opens epoch-bound confirmation and never sends stop frames")
    @MainActor
    func stopAllShortcutNeverStopsSilently() async {
        let (store, transport) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()
        router.isControllerActive = true
        router.activeWorkspace = .controls

        // Start recording via Cmd+R first.
        let startResult = await router.performStartAllEligible(store: store)
        #expect(startResult == .executed)
        #expect(store.groupEligibility.stopCount == 2)
        #expect(store.groupEligibility.startCount == 0)

        let stopFramesBefore = transport.handlesByHost.values.flatMap(\.sentFrames).filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }.count
        #expect(stopFramesBefore == 0)

        // Trigger Cmd+Shift+. (prepareStopAll) in Controls mode.
        let stopPrepResult = router.performSynchronous(.prepareStopAll, store: store)
        #expect(stopPrepResult == .executed)
        #expect(store.pendingStopAllPlan != nil)
        #expect(store.shouldPresentStopAllDialog(for: .controller))
        #expect(!store.shouldPresentStopAllDialog(for: .woodstock))

        // Hard safety guarantee: zero stop wire frames were transmitted; both cameras remain recording.
        let stopFramesAfter = transport.handlesByHost.values.flatMap(\.sentFrames).filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }.count
        #expect(stopFramesAfter == 0)
        #expect(store.groupEligibility.stopCount == 2)

        // Switching to Woodstock binds Stop All confirmation to .woodstock presenter.
        store.cancelStopAll(for: .controller)
        router.activeWorkspace = .woodstock
        let woodstockPrepResult = router.performSynchronous(.prepareStopAll, store: store)
        #expect(woodstockPrepResult == .executed)
        #expect(store.shouldPresentStopAllDialog(for: .woodstock))
        #expect(!store.shouldPresentStopAllDialog(for: .controller))
    }

    @Test("Start All shortcut is strictly non-toggling and never stops rolling cameras")
    @MainActor
    func startAllShortcutNeverTogglesToStop() async {
        let (store, transport) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()
        router.isControllerActive = true

        #expect(router.canExecute(.startAllEligible, store: store))
        let first = await router.performStartAllEligible(store: store)
        #expect(first == .executed)
        #expect(store.groupEligibility.stopCount == 2)
        #expect(store.groupEligibility.startCount == 0)

        // Pressing Cmd+R again while all cameras are recording must block and never stop anything.
        #expect(!router.canExecute(.startAllEligible, store: store))
        let second = await router.performStartAllEligible(store: store)
        #expect(second == .blocked(.noEligibleCameras))

        let stopFrameCount = transport.handlesByHost.values.flatMap(\.sentFrames).filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }.count
        #expect(stopFrameCount == 0)
        #expect(store.groupEligibility.stopCount == 2)
    }

    @Test("Text-field focus guard suppresses all keyboard shortcuts cleanly across overlapping fields")
    @MainActor
    func textFieldFocusSuppressesAllShortcuts() async {
        let (store, _) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()
        router.isControllerActive = true

        // Overlapping begin/end across two text fields keeps shortcuts suppressed until all end.
        router.beginTextFieldEditing(id: "ssid-field")
        #expect(router.isEditingTextField)
        router.beginTextFieldEditing(id: "password-field")
        router.endTextFieldEditing(id: "ssid-field")
        #expect(router.isEditingTextField)

        for action in StageCamCommandAction.allCases {
            #expect(router.blockReason(for: action, store: store) == .editingTextField)
            #expect(!router.canExecute(action, store: store))
        }

        let blockedStart = await router.performStartAllEligible(store: store)
        #expect(blockedStart == .blocked(.editingTextField))
        let blockedDim = router.performSynchronous(.toggleAuditoriumDimMode, store: store)
        #expect(blockedDim == .blocked(.editingTextField))

        router.endTextFieldEditing(id: "password-field")
        #expect(!router.isEditingTextField)
        #expect(router.canExecute(.startAllEligible, store: store))
        #expect(router.canExecute(.toggleAuditoriumDimMode, store: store))
    }

    @Test("Workspace, Dim Mode, Cue Marker, Activity Log, and Preferences routing obey state guards")
    @MainActor
    func workspaceDimCueAndSheetRouting() async {
        let (store, _) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()

        // Inactive controller (iPhone Camera Node mode) blocks all controller shortcuts.
        #expect(router.blockReason(for: .switchToWoodstock, store: store) == .controllerInactive)
        #expect(router.blockReason(for: .toggleAuditoriumDimMode, store: store) == .controllerInactive)

        router.isControllerActive = true
        router.activeWorkspace = .controls

        // Controls -> Controls is already active; Controls -> Woodstock dispatches navigation request.
        #expect(router.blockReason(for: .switchToControls, store: store) == .alreadyInWorkspace)
        let toWoodstock = router.performSynchronous(.switchToWoodstock, store: store)
        #expect(toWoodstock == .executed)
        #expect(router.pendingNavigationRequest?.command == .switchToWoodstock)
        if let reqID = router.pendingNavigationRequest?.id {
            router.consumeNavigationRequest(id: reqID)
        }
        #expect(router.pendingNavigationRequest == nil)

        // Cmd+D toggles Auditorium Dim Mode preference cleanly (and activates once recording rolls).
        #expect(!store.kit.preferences.auditoriumDimModeEnabled)
        #expect(!store.isAuditoriumDimActive)
        let dimOn = router.performSynchronous(.toggleAuditoriumDimMode, store: store)
        #expect(dimOn == .executed)
        #expect(store.kit.preferences.auditoriumDimModeEnabled)
        #expect(!store.isAuditoriumDimActive)

        // Cmd+M is blocked while idle, then drops a quick cue mark once recording starts.
        #expect(router.blockReason(for: .dropQuickCueMarker, store: store) == .notRecording)
        _ = await router.performStartAllEligible(store: store)
        #expect(store.isAuditoriumDimActive)
        let dimOff = router.performSynchronous(.toggleAuditoriumDimMode, store: store)
        #expect(dimOff == .executed)
        #expect(!store.kit.preferences.auditoriumDimModeEnabled)
        #expect(!store.isAuditoriumDimActive)
        #expect(router.canExecute(.dropQuickCueMarker, store: store))
        let cueResult = router.performSynchronous(.dropQuickCueMarker, store: store)
        #expect(cueResult == .executed)
        #expect(store.activeTake?.markers.count == 1)
        #expect(router.lastCueAddResult?.marker.effectiveCueType == .mark)

        // Cmd+L and Cmd+, route cleanly and respect modal sheet presentation.
        let openLog = router.performSynchronous(.openActivityLog, store: store)
        #expect(openLog == .executed)
        #expect(router.pendingNavigationRequest?.command == .openActivityLog)

        router.isActivityLogPresented = true
        #expect(router.blockReason(for: .openActivityLog, store: store) == .activityLogPresented)
        #expect(router.blockReason(for: .prepareStopAll, store: store) == .activityLogPresented)
        // Cmd+1 returns to Controls from Activity Log.
        #expect(router.canExecute(.switchToControls, store: store))

        router.isActivityLogPresented = false
        router.isModalSheetPresented = true
        #expect(router.blockReason(for: .openPreferences, store: store) == .modalSheetPresented)
        #expect(router.blockReason(for: .prepareStopAll, store: store) == .modalSheetPresented)
        // Auditorium Dim Mode remains toggleable even when a non-text sheet is open.
        #expect(router.canExecute(.toggleAuditoriumDimMode, store: store))

        router.isModalSheetPresented = false
        let openPrefs = router.performSynchronous(.openPreferences, store: store)
        #expect(openPrefs == .executed)
        #expect(router.pendingNavigationRequest?.command == .openPreferences)
    }

    @Test("Repeat Stop All shortcut preserves existing pending plan across recording epoch changes")
    @MainActor
    func repeatStopAllShortcutNeverReplacesPendingEpochPlan() async {
        let (store, transport) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()
        router.isControllerActive = true
        router.activeWorkspace = .controls

        // Start both cameras and open the Stop All confirmation dialog once.
        let started = await router.performStartAllEligible(store: store)
        #expect(started == .executed)
        let firstPrep = router.performSynchronous(.prepareStopAll, store: store)
        #expect(firstPrep == .executed)
        let originalPlan = store.pendingStopAllPlan
        #expect(originalPlan != nil)

        // Simulate Cam 1 stopping and starting a brand-new recording take (epoch advances)
        // while the original confirmation dialog is still open.
        if let onFrame = transport.onFrameByHost["192.168.8.201"] {
            onFrame(makeCommandStatusFrame(recording: false, elapsed: 0))
            onFrame(makeCommandStatusFrame(recording: true, elapsed: 1))
        }

        // Repeating Cmd+Shift+. must be blocked and MUST preserve the original pending plan/epochs.
        #expect(!router.canExecute(.prepareStopAll, store: store))
        #expect(router.blockReason(for: .prepareStopAll, store: store) == .stopAllConfirmationPending)
        let repeatPrep = router.performSynchronous(.prepareStopAll, store: store)
        #expect(repeatPrep == .blocked(.stopAllConfirmationPending))
        #expect(store.pendingStopAllPlan?.targetTokens == originalPlan?.targetTokens)

        // Cmd+R is also blocked while the confirmation dialog is open.
        #expect(router.blockReason(for: .startAllEligible, store: store) == .stopAllConfirmationPending)

        // Approving the original dialog must now detect the epoch mismatch and refuse to stop the new take!
        let confirmed = await store.confirmStopAll(store.pendingStopAllPlan)
        #expect(confirmed == nil)
        let stopFramesSent = transport.handlesByHost.values.flatMap(\.sentFrames).filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }.count
        #expect(stopFramesSent == 0)
    }

    @Test("Nested modal sheets, covering Woodstock covers, and scene focus reconciliation preserve guards")
    @MainActor
    func nestedModalsCoveringProbeAndFocusReconciliation() async {
        let (store, _) = await makeConnectedCommandTestStore()
        let router = StageCamCommandRouter()
        router.isControllerActive = true
        router.activeWorkspace = .controls

        // Nested tile sheet (e.g., Phone Shot Recall) blocks recording shortcuts independently of top-level sheets.
        router.setModalPresentation(id: "phone-shot-recall-1", isPresented: true)
        #expect(router.isModalSheetPresented)
        #expect(router.blockReason(for: .startAllEligible, store: store) == .modalSheetPresented)
        router.setModalPresentation(id: "phone-shot-recall-1", isPresented: false)
        #expect(!router.isModalSheetPresented)
        #expect(router.canExecute(.startAllEligible, store: store))

        // Covering presentation probe (e.g., Woodstock's own Activity Log fullScreenCover) blocks
        // dispatch without poisoning observable menu enablement (`canExecute` uses `includeProbe: false`).
        var woodstockHasCover = true
        router.activeWorkspace = .woodstock
        router.modalPresentationProbe = { workspace in
            workspace == .woodstock && woodstockHasCover
        }
        #expect(router.canExecute(.startAllEligible, store: store))
        #expect(router.blockReason(for: .startAllEligible, store: store) == .modalSheetPresented)
        let blockedStart = await router.performStartAllEligible(store: store)
        #expect(blockedStart == .blocked(.modalSheetPresented))

        woodstockHasCover = false
        #expect(router.canExecute(.startAllEligible, store: store))
        #expect(router.blockReason(for: .startAllEligible, store: store) == nil)

        // Grammatical inflection resolves cleanly via AttributedString without leaking `^[...](inflect: true)`.
        let oneCam = String(AttributedString(localized: "Stop recording on ^[\(1) camera](inflect: true)?").characters)
        let twoCams = String(AttributedString(localized: "Stop recording on ^[\(2) camera](inflect: true)?").characters)
        #expect(oneCam == "Stop recording on 1 camera?")
        #expect(twoCams == "Stop recording on 2 cameras?")
        #expect(!twoCams.contains("inflect:"))

        // Reconciling text-field focus on return from Control Center preserves active responder focus
        // and clears stale focus when no text responder remains active.
        router.beginTextFieldEditing(id: "field-A")
        router.reconcileTextFieldEditing(activeID: "field-A")
        #expect(router.isEditingTextField)
        #expect(router.blockReason(for: .startAllEligible, store: store) == .editingTextField)

        router.reconcileTextFieldEditing(activeID: nil)
        #expect(!router.isEditingTextField)
        #expect(router.canExecute(.startAllEligible, store: store))
    }
}
