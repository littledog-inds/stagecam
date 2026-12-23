import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
import Testing
@testable import StageCamKit

// MARK: - Helpers & Test Doubles

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private func bytesFromHex(_ hex: String) -> [UInt8] {
    let clean = hex.replacingOccurrences(of: " ", with: "")
    var out: [UInt8] = []
    out.reserveCapacity(clean.count / 2)
    var index = clean.startIndex
    while index < clean.endIndex {
        let next = clean.index(index, offsetBy: 2)
        let byte = UInt8(clean[index..<next], radix: 16)!
        out.append(byte)
        index = next
    }
    return out
}

@MainActor
private final class SpyClockSyncEndpoint: DJIClockSyncEndpoint {
    let cameraID: UUID
    var nickname: String
    var resolvedModel: CameraModel
    var modelId: Int?
    var linkStatus: CameraLinkStatus
    var recordingState: StageCamKit.RecordingState
    var connectionGeneration: UInt64
    var isBusy: Bool

    private(set) var sentFrames: [Duml.Frame] = []
    var responder: (@MainActor (Duml.Frame) async throws -> Duml.Frame)?

    init(
        cameraID: UUID = UUID(),
        nickname: String,
        model: CameraModel,
        modelId: Int? = nil,
        linkStatus: CameraLinkStatus = .connected(host: "192.168.8.210"),
        recordingState: StageCamKit.RecordingState = .stopped,
        connectionGeneration: UInt64 = 1,
        isBusy: Bool = false
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.resolvedModel = model
        self.modelId = modelId
        self.linkStatus = linkStatus
        self.recordingState = recordingState
        self.connectionGeneration = connectionGeneration
        self.isBusy = isBusy
    }

    func sendClockFrame(_ frame: Duml.Frame, timeout: Duration) async throws -> Duml.Frame {
        try Task.checkCancellation()
        sentFrames.append(frame)
        if let responder {
            return try await responder(frame)
        }
        throw MediaServiceError.unavailable
    }
}

@MainActor
private final class ClockTestDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xB100
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed, isFlowHealthy else { return nil }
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
private final class ClockTestTransport: DJIStationTransport {
    var handlesByHost: [String: ClockTestDatalinkHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var responder: (@MainActor (String, UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = ClockTestDatalinkHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            self.responder?(host, seq, frame, onFrame)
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

private func makeClockRecordingStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

private final class MutableDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    var date: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

// MARK: - Test Suite

@Suite("DJI Dual-Protocol Pre-Roll Wall-Clock Sync (00/6A, Pocket 3 00/4A, 00/4B)")
struct DJIClockSyncTests {
    private let madrid = TimeZone(identifier: "Europe/Madrid")!
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let kolkata = TimeZone(identifier: "Asia/Kolkata")!
    private let stJohns = TimeZone(identifier: "America/St_Johns")!

    // MARK: - Model Routing

    @Test("Model routing restricts 00/6A to Action 5 Pro / Action 6 / Nano / Pocket 4 / 4 Pro, 00/4A to Pocket 3, and refuses Action 4 / Osmo 360 / drones")
    func modelProtocolSelection() {
        let unixModels: [(Int, String)] = [
            (0x0015, "Osmo Action 5 Pro"),
            (0x0018, "Osmo Action 6"),
            (0x0019, "Osmo Nano"),
            (0x0021, "Osmo Pocket 4"),
            (0x0022, "Osmo Pocket 4 Pro"),
        ]
        for (modelId, name) in unixModels {
            let resolved = CameraModel.resolve(modelId: modelId, name: name)
            #expect(DJIClockSyncCodec.syncProtocol(for: resolved, modelId: modelId) == .unixTimeZone6A)
            #expect(DJIClockSyncCodec.syncProtocol(for: resolved, modelId: nil) == .unixTimeZone6A)
        }

        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        #expect(DJIClockSyncCodec.syncProtocol(for: pocket3, modelId: 0x0020) == .pocket3DateTime4A)
        #expect(DJIClockSyncCodec.syncProtocol(for: pocket3, modelId: nil) == .pocket3DateTime4A)

        let xtraMuse = CameraModel.resolve(modelId: 0x0020, name: "Xtra Muse", brand: .xtra)
        #expect(DJIClockSyncCodec.syncProtocol(for: xtraMuse, modelId: 0x0020) == .pocket3DateTime4A)
        #expect(DJIClockSyncCodec.syncProtocol(for: xtraMuse, modelId: nil) == .pocket3DateTime4A)

        // Models outside the verified Issue #91 allowlist MUST fail closed with nil.
        let action4 = CameraModel.resolve(modelId: 0x0014, name: "Osmo Action 4")
        let osmo360 = CameraModel.resolve(modelId: 0x0017, name: "Osmo 360")
        let mavic = CameraModel.resolve(modelId: 0x0070, name: "Mavic 3")
        let neo2 = CameraModel.resolve(modelId: 0x007E, name: "DJI Neo 2")
        let unknown = CameraModel(name: "Generic Camera")

        #expect(DJIClockSyncCodec.syncProtocol(for: action4, modelId: 0x0014) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: action4, modelId: nil) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: osmo360, modelId: 0x0017) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: osmo360, modelId: nil) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: mavic, modelId: 0x0070) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: neo2, modelId: 0x007E) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: unknown, modelId: nil) == nil)
        #expect(DJIClockSyncCodec.syncProtocol(for: unknown, modelId: 0x0099) == nil)
    }

    // MARK: - 0x00/0x6A Exact Hex Vectors

    @Test("0x00/0x6A payload matches worked hex vector byte-for-byte (2026-07-26 15:42:06 UTC, Europe/Madrid +120)")
    func encode6AWorkedExample() {
        let date = Date(timeIntervalSince1970: 1_785_080_526)
        let payload = DJIClockSyncCodec.encodeUnixClockPayload(date: date, timeZone: madrid)
        #expect(payload != nil)
        guard let payload else { return }
        #expect(hexString(payload) == "0100ce2a666a0000000078000d4575726f70652f4d6164726964")

        let frame = DJIClockSyncCodec.encodeUnixClockFrame(date: date, timeZone: madrid, seq: 0xF728)
        #expect(frame != nil)
        guard let frame else { return }
        #expect(frame.sender == 0x02)
        #expect(frame.receiver == 0x28)
        #expect(frame.flags == 0x40)
        #expect(frame.cmdSet == 0x00)
        #expect(frame.cmdId == 0x6A)
        let wire = DJIClockSyncCodec.encodeWireBytes(frame)
        #expect(hexString(wire) == "55270415022828f740006a0100ce2a666a0000000078000d4575726f70652f4d61647269640c0e")
    }

    @Test("0x00/0x6A full BLE capture wire vector matches byte-for-byte (2026-11-21 16:12:18 UTC, Europe/Madrid +60)")
    func encode6AFullBLECaptureVector() {
        // 0x6b01c2e2 = 1795277538 = 2026-11-21 16:12:18 UTC = 17:12:18 CET (+60 min)
        let date = Date(timeIntervalSince1970: 1_795_277_538)
        let frame = DJIClockSyncCodec.encodeUnixClockFrame(date: date, timeZone: madrid, seq: 0x816A)
        #expect(frame != nil)
        guard let frame else { return }
        let wire = DJIClockSyncCodec.encodeWireBytes(frame)
        #expect(hexString(wire) == "5527041502286a8140006a0100e2c2016b000000003c000d4575726f70652f4d61647269646364")
    }

    @Test("0x00/0x6A encodes negative and half-hour UTC offsets as i16-LE")
    func encode6ANegativeAndFractionalOffsets() {
        let summerDate = Date(timeIntervalSince1970: 1_785_080_526) // July: EDT (-240 min)
        let nySummer = DJIClockSyncCodec.encodeUnixClockPayload(date: summerDate, timeZone: newYork)
        #expect(nySummer != nil)
        if let nySummer {
            #expect(Array(nySummer[10...11]) == [0x10, 0xFF]) // -240 as i16-LE
        }

        let winterDate = Date(timeIntervalSince1970: 1_768_519_805) // Jan: EST (-300 min)
        let nyWinter = DJIClockSyncCodec.encodeUnixClockPayload(date: winterDate, timeZone: newYork)
        #expect(nyWinter != nil)
        if let nyWinter {
            #expect(Array(nyWinter[10...11]) == [0xD4, 0xFE]) // -300 as i16-LE
        }

        let india = DJIClockSyncCodec.encodeUnixClockPayload(date: winterDate, timeZone: kolkata)
        #expect(india != nil)
        if let india {
            #expect(Array(india[10...11]) == [0x4A, 0x01]) // +330 as i16-LE
        }

        let newfoundland = DJIClockSyncCodec.encodeUnixClockPayload(date: winterDate, timeZone: stJohns)
        #expect(newfoundland != nil)
        if let newfoundland {
            #expect(Array(newfoundland[10...11]) == [0x2E, 0xFF]) // -210 as i16-LE
        }
    }

    @Test("0x00/0x6A rejects invalid IANA identifiers, pre-1970 dates, and the unrepresentable Double(UInt64.max) boundary")
    func encode6ARejectsInvalidInputs() {
        let validDate = Date(timeIntervalSince1970: 1_785_080_526)
        #expect(DJIClockSyncCodec.encodeUnixClockPayload(date: validDate, timeZone: madrid, ianaIdentifier: "") == nil)
        #expect(DJIClockSyncCodec.encodeUnixClockPayload(date: validDate, timeZone: madrid, ianaIdentifier: "Europe/Madríd") == nil)
        let tooLong = String(repeating: "A", count: 256)
        #expect(DJIClockSyncCodec.encodeUnixClockPayload(date: validDate, timeZone: madrid, ianaIdentifier: tooLong) == nil)
        #expect(DJIClockSyncCodec.encodeUnixClockPayload(date: Date(timeIntervalSince1970: -1), timeZone: madrid) == nil)
        // Double(UInt64.max) rounds up to 2^64; must return nil cleanly without trapping.
        let unrepresentableBoundary = Date(timeIntervalSince1970: Double(UInt64.max))
        #expect(DJIClockSyncCodec.encodeUnixClockPayload(date: unrepresentableBoundary, timeZone: madrid) == nil)
    }

    // MARK: - 0x00/0x4A Pocket 3 Exact Hex Vectors, Midnight Rollover & Locale Safety

    @Test("Pocket 3 0x00/0x4A matches exact Mimo capture wire frames (0x04 first, then 0x28)")
    func encodePocket3WorkedExamples() {
        // 2026-08-17 10:54:13 UTC = 12:54:13 in Europe/Madrid (+120 min)
        let firstDate = Date(timeIntervalSince1970: 1_786_964_053)
        let secondDate = Date(timeIntervalSince1970: 1_786_964_054)

        let p1 = DJIClockSyncCodec.encodePocket3DateTimePayload(date: firstDate, timeZone: madrid)
        let p2 = DJIClockSyncCodec.encodePocket3DateTimePayload(date: secondDate, timeZone: madrid)
        #expect(p1 != nil)
        #expect(p2 != nil)
        if let p1 { #expect(hexString(p1) == "ea0708110c360d7800") }
        if let p2 { #expect(hexString(p2) == "ea0708110c360e7800") }

        let gimbalFrame = DJIClockSyncCodec.encodePocket3DateTimeFrame(
            receiver: DJIClockSyncWire.receiverGimbal,
            date: firstDate,
            timeZone: madrid,
            seq: 0x97DF
        )
        let systemFrame = DJIClockSyncCodec.encodePocket3DateTimeFrame(
            receiver: DJIClockSyncWire.receiverSystemRTC,
            date: secondDate,
            timeZone: madrid,
            seq: 0x9813
        )
        #expect(gimbalFrame != nil)
        #expect(systemFrame != nil)
        if let gimbalFrame {
            #expect(hexString(DJIClockSyncCodec.encodeWireBytes(gimbalFrame)) == "551604fc0204df9740004aea0708110c360d78000c9e")
        }
        if let systemFrame {
            #expect(hexString(DJIClockSyncCodec.encodeWireBytes(systemFrame)) == "551604fc0228139840004aea0708110c360e78003aa9")
        }

        // Reject invalid receiver addresses such as camera 0x01.
        #expect(DJIClockSyncCodec.encodePocket3DateTimeFrame(receiver: 0x01, date: firstDate, timeZone: madrid) == nil)

        // Ordered helper emits 0x04 first, then 0x28, and never 0x6A.
        let ordered = DJIClockSyncCodec.encodePocket3DateTimeFrames(date: firstDate, timeZone: madrid, firstSeq: 10, secondSeq: 11)
        #expect(ordered?.count == 2)
        if let ordered, ordered.count == 2 {
            #expect(ordered[0].receiver == 0x04)
            #expect(ordered[1].receiver == 0x28)
            #expect(ordered[0].cmdId == 0x4A)
            #expect(ordered[1].cmdId == 0x4A)
        }
    }

    @Test("Pocket 3 0x00/0x4A handles midnight rollovers, year-end rollovers, and negative UTC offsets")
    func encodePocket3MidnightAndNegativeOffsets() {
        // 2026-01-15 23:30:05 UTC -> 2026-01-16 00:30:05 in Madrid (+60), 2026-01-15 18:30:05 in NY (-300)
        let janMidnight = Date(timeIntervalSince1970: 1_768_519_805)
        let madridBytes = DJIClockSyncCodec.encodePocket3DateTimePayload(date: janMidnight, timeZone: madrid)
        let nyBytes = DJIClockSyncCodec.encodePocket3DateTimePayload(date: janMidnight, timeZone: newYork)
        #expect(madridBytes != nil)
        #expect(nyBytes != nil)
        if let madridBytes {
            #expect(hexString(madridBytes) == "ea070110001e053c00")
        }
        if let nyBytes {
            #expect(hexString(nyBytes) == "ea07010f121e05d4fe")
        }

        // Year rollover: 2026-12-31 23:45:00 UTC (1798760700) -> 2027-01-01 08:45:00 in Asia/Tokyo (+540 = 0x021C)
        let yearEnd = Date(timeIntervalSince1970: 1_798_760_700)
        let tokyoBytes = DJIClockSyncCodec.encodePocket3DateTimePayload(date: yearEnd, timeZone: tokyo)
        #expect(tokyoBytes != nil)
        if let tokyoBytes {
            #expect(hexString(tokyoBytes) == "eb070101082d001c02")
        }
    }

    @Test("Pocket 3 0x00/0x4A explicitly uses Gregorian en_US_POSIX calendar (year 2026, never Buddhist 2569)")
    func encodePocket3GregorianSafetyUnderBuddhistLocale() {
        let date = Date(timeIntervalSince1970: 1_786_964_053)

        // Confirm Buddhist calendar for th-TH-u-ca-buddhist yields year 2569 (0x0A09) for this instant.
        let thaiLocale = Locale(identifier: "th-TH-u-ca-buddhist")
        var thaiCal = thaiLocale.calendar
        thaiCal.timeZone = madrid
        #expect(thaiCal.identifier == .buddhist)
        #expect(thaiCal.component(.year, from: date) == 2569)

        // Verify the codec's own calendar helper pins .gregorian + en_US_POSIX explicitly.
        let codecCal = DJIClockSyncCodec.gregorianCalendar(in: madrid)
        #expect(codecCal.identifier == .gregorian)
        #expect(codecCal.locale?.identifier == "en_US_POSIX")
        #expect(codecCal.component(.year, from: date) == 2026)

        // Encoder emits Gregorian 2026 (ea 07).
        let payload = DJIClockSyncCodec.encodePocket3DateTimePayload(date: date, timeZone: madrid)
        #expect(payload != nil)
        if let payload {
            let encodedYear = UInt16(payload[0]) | (UInt16(payload[1]) << 8)
            #expect(encodedYear == 2026)
            #expect(hexString(payload) == "ea0708110c360d7800")
        }
    }

    // MARK: - ACK & 0x00/0x4B Readback Verification

    @Test("0x00/0x6A and 0x00/0x4A ACK verification enforces exact sender, destination (0x02), flags, and payload rules")
    func decodeSetAckVerification() {
        let ack6AC0 = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0x00, 0x01, 0x00])
        let ack6A80 = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 7, flags: 0x80, cmdSet: 0x00, cmdId: 0x6A, payload: [0x00])
        let wrongSender6A = Duml.Frame(sender: 0x01, receiver: 0x02, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0x00])
        let wrongDest6A = Duml.Frame(sender: 0x28, receiver: 0x08, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0x00])
        let empty6A = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [])
        let unsupported6A = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0xE0])
        let rejected6A = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 7, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0xD9])

        #expect(DJIClockSyncCodec.decodeSet6AAck(ack6AC0, expectedSeq: 7) == .accepted)
        #expect(DJIClockSyncCodec.decodeSet6AAck(ack6A80, expectedSeq: 7) == .accepted)
        #expect(DJIClockSyncCodec.decodeSet6AAck(ack6AC0, expectedSeq: 99) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet6AAck(wrongSender6A, expectedSeq: 7) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet6AAck(wrongDest6A, expectedSeq: 7) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet6AAck(unsupported6A, expectedSeq: 7) == .unsupportedByFirmware)
        let empty6AResult = DJIClockSyncCodec.decodeSet6AAck(empty6A, expectedSeq: 7)
        let isEmpty6AMalformed: Bool = {
            if case .malformed = empty6AResult { return true }
            return false
        }()
        #expect(isEmpty6AMalformed)
        let rejected6AResult = DJIClockSyncCodec.decodeSet6AAck(rejected6A, expectedSeq: 7)
        let isRejected6AD9: Bool = {
            if case .rejected(let code, _) = rejected6AResult { return code == 0xD9 }
            return false
        }()
        #expect(isRejected6AD9)

        // Pocket 3 00/4A: 0x04 answers flags 0x80 payload [0x00]; 0x28 answers flags 0xC0 payload [0x00].
        let ack04Valid = Duml.Frame(sender: 0x04, receiver: 0x02, seq: 10, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack04WrongFlags = Duml.Frame(sender: 0x04, receiver: 0x02, seq: 10, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack04WrongDest = Duml.Frame(sender: 0x04, receiver: 0x08, seq: 10, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack28Valid = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 11, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack28WrongFlags = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 11, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack28WrongDest = Duml.Frame(sender: 0x28, receiver: 0x01, seq: 11, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        let ack28ExtraBytes = Duml.Frame(sender: 0x28, receiver: 0x02, seq: 11, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00, 0x01])

        #expect(DJIClockSyncCodec.decodeSet4AAck(ack04Valid, expectedReceiver: 0x04, expectedSeq: 10) == .accepted)
        #expect(DJIClockSyncCodec.decodeSet4AAck(ack04WrongFlags, expectedReceiver: 0x04, expectedSeq: 10) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet4AAck(ack04WrongDest, expectedReceiver: 0x04, expectedSeq: 10) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet4AAck(ack28Valid, expectedReceiver: 0x28, expectedSeq: 11) == .accepted)
        #expect(DJIClockSyncCodec.decodeSet4AAck(ack28WrongFlags, expectedReceiver: 0x28, expectedSeq: 11) == .unmatched)
        #expect(DJIClockSyncCodec.decodeSet4AAck(ack28WrongDest, expectedReceiver: 0x28, expectedSeq: 11) == .unmatched)
        let extra4AResult = DJIClockSyncCodec.decodeSet4AAck(ack28ExtraBytes, expectedReceiver: 0x28, expectedSeq: 11)
        let isExtra4AMalformed: Bool = {
            if case .malformed = extra4AResult { return true }
            return false
        }()
        #expect(isExtra4AMalformed)
    }

    @Test("0x00/0x4B request framing, 10-byte readback decode, wrong-destination rejection, and fall-back DST resolution")
    func readClock4BRequestDecodeAndDST() {
        let req = DJIClockSyncCodec.encodeReadClockFrame(seq: 0x002A)
        #expect(req.sender == 0x02)
        #expect(req.receiver == 0x28)
        #expect(req.flags == 0x40)
        #expect(req.cmdSet == 0x00)
        #expect(req.cmdId == 0x4B)
        #expect(req.payload.isEmpty)

        // Osmosis MEDIA_PROTOCOL §17 example: 2026-11-21 17:11:49 with trailing 00 00.
        let replyPayload = bytesFromHex("00 ea 07 0b 15 11 0b 31 00 00")
        let replyFrame = Duml.Frame(
            sender: 0x28,
            receiver: 0x02,
            seq: 0x002A,
            flags: 0xC0,
            cmdSet: 0x00,
            cmdId: 0x4B,
            payload: replyPayload
        )
        let decoded = DJIClockSyncCodec.decodeReadClockReply(replyFrame, expectedSeq: 0x002A)
        let expectedReading = DJICameraWallClockReading(
            year: 2026,
            month: 11,
            day: 21,
            hour: 17,
            minute: 11,
            second: 49,
            trailingByte0: 0x00,
            trailingByte1: 0x00
        )
        #expect(decoded == .reading(expectedReading))
        #expect(expectedReading.formattedLocalTimestamp == "2026-11-21T17:11:49")

        // Verify offset calculation against Europe/Madrid (+60 min in Nov): 17:11:49 CET == 16:11:49 UTC (1795277509).
        let hostDate = Date(timeIntervalSince1970: 1_795_277_510) // 1 s ahead of camera clock
        #expect(expectedReading.offsetSeconds(relativeTo: hostDate, in: madrid) == -1.0)

        // Repeated DST fall-back hour: 2026-11-01 01:30:00 in America/New_York occurs at both
        // 05:30:00 UTC (EDT, 1793511000) and 06:30:00 UTC (EST, 1793514600).
        let dstReading = DJICameraWallClockReading(year: 2026, month: 11, day: 1, hour: 1, minute: 30, second: 0)
        let firstOccurrenceUTC = Date(timeIntervalSince1970: 1_793_511_000)  // 2026-11-01T05:30:00Z (EDT)
        let secondOccurrenceUTC = Date(timeIntervalSince1970: 1_793_514_600) // 2026-11-01T06:30:00Z (EST)
        #expect(dstReading.offsetSeconds(relativeTo: firstOccurrenceUTC, in: newYork) == 0.0)
        #expect(dstReading.offsetSeconds(relativeTo: secondOccurrenceUTC, in: newYork) == 0.0)

        // Reject invalid Gregorian dates (Feb 30), truncated replies, unsupported 0xE0, wrong sender, wrong receiver.
        let feb30 = bytesFromHex("00 ea 07 02 1e 0c 00 00 00 00")
        let feb30Result = DJIClockSyncCodec.decodeReadClockPayload(feb30)
        let isFeb30Malformed: Bool = {
            if case .malformed = feb30Result { return true }
            return false
        }()
        #expect(isFeb30Malformed)

        let truncated = bytesFromHex("00 ea 07 0b 15 11 0b 31")
        let truncResult = DJIClockSyncCodec.decodeReadClockPayload(truncated)
        let isTruncMalformed: Bool = {
            if case .malformed = truncResult { return true }
            return false
        }()
        #expect(isTruncMalformed)

        #expect(DJIClockSyncCodec.decodeReadClockPayload([0xE0]) == .unsupportedByFirmware)
        let wrongSender = Duml.Frame(sender: 0x01, receiver: 0x02, seq: 0x002A, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4B, payload: replyPayload)
        let wrongDest = Duml.Frame(sender: 0x28, receiver: 0x08, seq: 0x002A, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4B, payload: replyPayload)
        #expect(DJIClockSyncCodec.decodeReadClockReply(wrongSender, expectedSeq: 0x002A) == .unmatched)
        #expect(DJIClockSyncCodec.decodeReadClockReply(wrongDest, expectedSeq: 0x002A) == .unmatched)
    }

    // MARK: - Pre-Roll Safety Gate, Readback Mismatch, Concurrency & Cancellation

    @Test("Wall-clock sync strictly refuses recording, unknown, disconnected, busy, Action 4, Osmo 360, and drones with ZERO wire bytes")
    @MainActor
    func serviceStrictIdleGateAndUnsupportedModels() async {
        let fixedDate = Date(timeIntervalSince1970: 1_785_080_526)
        let service = DJIClockSyncService(
            dateNow: { fixedDate },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in },
            pocket3InterCommandDelay: .zero
        )

        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let recordingEP = SpyClockSyncEndpoint(nickname: "Action 6 Rec", model: action6, modelId: 0x0018, recordingState: .recording(elapsedSeconds: 42))
        let unknownEP = SpyClockSyncEndpoint(nickname: "Action 6 Unk", model: action6, modelId: 0x0018, recordingState: .unknown)
        let offlineEP = SpyClockSyncEndpoint(nickname: "Action 6 Off", model: action6, modelId: 0x0018, linkStatus: .disconnected, recordingState: .stopped)
        let busyEP = SpyClockSyncEndpoint(nickname: "Action 6 Busy", model: action6, modelId: 0x0018, recordingState: .stopped, isBusy: true)
        let action4EP = SpyClockSyncEndpoint(nickname: "Action 4", model: CameraModel.resolve(modelId: 0x0014, name: "Osmo Action 4"), modelId: 0x0014, recordingState: .stopped)
        let osmo360EP = SpyClockSyncEndpoint(nickname: "Osmo 360", model: CameraModel.resolve(modelId: 0x0017, name: "Osmo 360"), modelId: 0x0017, recordingState: .stopped)
        let droneEP = SpyClockSyncEndpoint(nickname: "Mavic 3", model: CameraModel.resolve(modelId: 0x0070, name: "Mavic 3"), modelId: 0x0070, recordingState: .stopped)

        let endpoints: [SpyClockSyncEndpoint] = [recordingEP, unknownEP, offlineEP, busyEP, action4EP, osmo360EP, droneEP]
        let summary = await service.syncAll(endpoints: endpoints)
        #expect(summary.syncedCount == 0)
        #expect(summary.results[0].status == .skippedRecording)
        #expect(summary.results[1].status == .skippedRecordingStateUnknown)
        #expect(summary.results[2].status == .skippedDisconnected)
        #expect(summary.results[3].status == .skippedBusy)

        for idx in 4...6 {
            let isUnsupported: Bool = {
                if case .unsupported = summary.results[idx].status { return true }
                return false
            }()
            #expect(isUnsupported)
        }

        for ep in endpoints {
            #expect(ep.sentFrames.isEmpty)
        }

        // Summary text explicitly distinguishes wall-clock sync from SMPTE timecode jam.
        #expect(summary.summaryText.contains("Wall-clock sync"))
        #expect(summary.summaryText.contains("not SMPTE timecode jam"))
    }

    @Test("Contradictory 0x00/0x4B readback (e.g. yesterday) reports .readbackMismatch and is excluded from syncedCount")
    @MainActor
    func readbackMismatchExcludedFromSyncedCount() async {
        let fixedDate = Date(timeIntervalSince1970: 1_785_080_526) // 2026-07-26 17:42:06 CEST
        let service = DJIClockSyncService(
            dateNow: { fixedDate },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in },
            pocket3InterCommandDelay: .zero,
            maxVerifiedReadbackOffsetSeconds: 5.0
        )

        let ep = SpyClockSyncEndpoint(
            nickname: "Action 6 Stale RTC",
            model: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6"),
            modelId: 0x0018
        )
        ep.responder = { frame in
            if frame.cmdId == 0x6A {
                return Duml.Frame(sender: 0x28, receiver: 0x02, seq: frame.seq, flags: 0xC0, cmdSet: 0x00, cmdId: 0x6A, payload: [0x00])
            }
            if frame.cmdId == 0x4B {
                // Camera still reports yesterday (2026-07-25 17:42:06) -> -86400 s offset.
                return Duml.Frame(sender: 0x28, receiver: 0x02, seq: frame.seq, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4B, payload: bytesFromHex("00 ea 07 07 19 11 2a 06 00 00"))
            }
            throw MediaServiceError.unavailable
        }

        let summary = await service.syncAll(endpoints: [ep], verifyReadback: true)
        #expect(summary.syncedCount == 0)
        #expect(summary.results.count == 1)
        let isMismatch: Bool = {
            if case .readbackMismatch(let proto, let reading, let offset) = summary.results[0].status {
                return proto == .unixTimeZone6A && reading.day == 25 && offset == -86_400.0
            }
            return false
        }()
        #expect(isMismatch)
    }

    @Test("Pocket 3 sends 0x04 then 0x28 with fresh timestamp, aborts during sleep on recording start or reconnect, and serializes concurrent syncs")
    @MainActor
    func pocket3TwoStepOrderTOCTOUConnectionGenAndReservation() async {
        let clockBox = MutableDateBox(Date(timeIntervalSince1970: 1_786_964_053))
        let service = DJIClockSyncService(
            dateNow: { clockBox.date },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in clockBox.advance(seconds: 1) },
            pocket3InterCommandDelay: .seconds(1)
        )

        let pocket3Model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let ep = SpyClockSyncEndpoint(nickname: "Pocket 3", model: pocket3Model, modelId: 0x0020, recordingState: .stopped)
        ep.responder = { frame in
            if frame.cmdSet == 0x00 && frame.cmdId == 0x4A && frame.receiver == 0x04 {
                return Duml.Frame(sender: 0x04, receiver: 0x02, seq: frame.seq, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
            }
            if frame.cmdSet == 0x00 && frame.cmdId == 0x4A && frame.receiver == 0x28 {
                return Duml.Frame(sender: 0x28, receiver: 0x02, seq: frame.seq, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
            }
            if frame.cmdSet == 0x00 && frame.cmdId == 0x4B {
                return Duml.Frame(sender: 0x28, receiver: 0x02, seq: frame.seq, flags: 0xC0, cmdSet: 0x00, cmdId: 0x4B, payload: bytesFromHex("00 ea 07 08 11 0c 36 0e 00 00"))
            }
            throw MediaServiceError.unavailable
        }

        let ok = await service.syncClock(on: ep, verifyReadback: true)
        #expect(ep.sentFrames.count == 3)
        #expect(ep.sentFrames[0].cmdId == 0x4A && ep.sentFrames[0].receiver == 0x04)
        #expect(hexString(ep.sentFrames[0].payload) == "ea0708110c360d7800")
        #expect(ep.sentFrames[1].cmdId == 0x4A && ep.sentFrames[1].receiver == 0x28)
        #expect(hexString(ep.sentFrames[1].payload) == "ea0708110c360e7800")
        #expect(ep.sentFrames[2].cmdId == 0x4B && ep.sentFrames[2].receiver == 0x28)

        let isVerifiedZeroOffset: Bool = {
            if case .syncedVerified(let proto, let reading, let offset) = ok.status {
                return proto == .pocket3DateTime4A && reading.second == 14 && offset == 0.0
            }
            return false
        }()
        #expect(isVerifiedZeroOffset)

        // TOCTOU: recording starts DURING the 1 s sleep (NOT in step 1's responder!) -> step 2 MUST abort.
        let toctouEP = SpyClockSyncEndpoint(nickname: "Pocket 3 TOCTOU", model: pocket3Model, modelId: 0x0020, recordingState: .stopped)
        toctouEP.responder = { frame in
            if frame.receiver == 0x04 {
                return Duml.Frame(sender: 0x04, receiver: 0x02, seq: frame.seq, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
            }
            throw MediaServiceError.unavailable
        }
        let toctouService = DJIClockSyncService(
            dateNow: { clockBox.date },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in
                await MainActor.run {
                    toctouEP.recordingState = .recording(elapsedSeconds: 1)
                }
            },
            pocket3InterCommandDelay: .seconds(1)
        )
        let partialRec = await toctouService.syncClock(on: toctouEP, verifyReadback: true)
        #expect(toctouEP.sentFrames.count == 1)
        #expect(toctouEP.sentFrames[0].receiver == 0x04)
        let isPartialRecording: Bool = {
            if case .partial(let proto, let reason) = partialRec.status {
                return proto == .pocket3DateTime4A && reason.contains("recording")
            }
            return false
        }()
        #expect(isPartialRecording)

        // Connection-generation change DURING the 1 s sleep (disconnect + reconnect back to .stopped)
        // MUST abort before step 2 so 0x28 is never sent on a replacement link without 0x04.
        let reconnectEP = SpyClockSyncEndpoint(nickname: "Pocket 3 Reconnect", model: pocket3Model, modelId: 0x0020, recordingState: .stopped, connectionGeneration: 5)
        reconnectEP.responder = { frame in
            if frame.receiver == 0x04 {
                return Duml.Frame(sender: 0x04, receiver: 0x02, seq: frame.seq, flags: 0x80, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
            }
            throw MediaServiceError.unavailable
        }
        let reconnectService = DJIClockSyncService(
            dateNow: { clockBox.date },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in
                await MainActor.run {
                    reconnectEP.connectionGeneration = 6
                    reconnectEP.recordingState = .stopped
                }
            },
            pocket3InterCommandDelay: .seconds(1)
        )
        let partialReconnect = await reconnectService.syncClock(on: reconnectEP, verifyReadback: true)
        #expect(reconnectEP.sentFrames.count == 1)
        #expect(reconnectEP.sentFrames[0].receiver == 0x04)
        let isPartialReconnect: Bool = {
            if case .partial(let proto, let reason) = partialReconnect.status {
                return proto == .pocket3DateTime4A && reason.contains("Connection changed")
            }
            return false
        }()
        #expect(isPartialReconnect)

        // Concurrent clock sync reservation: a second call during step 1->2 sleep returns .skippedBusy.
        let concurrentEP = SpyClockSyncEndpoint(nickname: "Pocket 3 Concurrent", model: pocket3Model, modelId: 0x0020, recordingState: .stopped)
        concurrentEP.responder = { frame in
            let flags: UInt8 = frame.receiver == 0x04 ? 0x80 : 0xC0
            return Duml.Frame(sender: frame.receiver, receiver: 0x02, seq: frame.seq, flags: flags, cmdSet: 0x00, cmdId: 0x4A, payload: [0x00])
        }
        var secondResultDuringSleep: DJIClockSyncCameraResult?
        let secondService = DJIClockSyncService(
            dateNow: { clockBox.date },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in },
            pocket3InterCommandDelay: .zero
        )
        let firstService = DJIClockSyncService(
            dateNow: { clockBox.date },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in
                let res = await secondService.syncClock(on: concurrentEP, verifyReadback: false)
                await MainActor.run {
                    secondResultDuringSleep = res
                }
            },
            pocket3InterCommandDelay: .seconds(1)
        )
        let firstResult = await firstService.syncClock(on: concurrentEP, verifyReadback: false)
        #expect(firstResult.status.isSynced)
        #expect(secondResultDuringSleep?.status == .skippedBusy)
        #expect(concurrentEP.sentFrames.count == 2)
    }

    @Test("Cancelling syncAll stops transmissions immediately so subsequent cameras receive ZERO frames")
    @MainActor
    func syncAllStopsImmediatelyOnCancellation() async {
        let fixedDate = Date(timeIntervalSince1970: 1_785_080_526)
        let service = DJIClockSyncService(
            dateNow: { fixedDate },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in },
            pocket3InterCommandDelay: .zero
        )

        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let cam1 = SpyClockSyncEndpoint(nickname: "Cam 1", model: action6, modelId: 0x0018)
        let cam2 = SpyClockSyncEndpoint(nickname: "Cam 2", model: action6, modelId: 0x0018)

        var syncTask: Task<DJIClockSyncBatchSummary, Never>?
        cam1.responder = { _ in
            syncTask?.cancel()
            throw CancellationError()
        }

        syncTask = Task { @MainActor in
            await service.syncAll(endpoints: [cam1, cam2], verifyReadback: false)
        }
        let summary = await syncTask!.value
        #expect(cam1.sentFrames.count == 1)
        #expect(cam2.sentFrames.isEmpty)
        #expect(summary.results.count == 1)
        #expect(summary.results[0].status == .cancelled)
    }

    @Test("DJIStationClockSyncEndpoint integrates with DJIStationSession, honors extraBusyCheck, and keeps TimecodeJamService SMPTE refusal intact")
    @MainActor
    func stationSessionIntegrationAndTimecodeRefusalIntact() async {
        let host = "192.168.8.222"
        let transport = ClockTestTransport()
        transport.responder = { _, seq, frame, onFrame in
            if frame.cmdSet == 0x00 && frame.cmdId == 0x6A && frame.receiver == 0x28 {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: 0x28,
                        receiver: 0x02,
                        seq: seq,
                        flags: 0xC0,
                        cmdSet: 0x00,
                        cmdId: 0x6A,
                        payload: [0x00, 0x01, 0x00]
                    ))
                }
            } else if frame.cmdSet == 0x00 && frame.cmdId == 0x4B && frame.receiver == 0x28 {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: 0x28,
                        receiver: 0x02,
                        seq: seq,
                        flags: 0xC0,
                        cmdSet: 0x00,
                        cmdId: 0x4B,
                        payload: bytesFromHex("00 ea 07 07 1a 11 2a 06 00 00") // 2026-07-26 17:42:06 CEST
                    ))
                }
            }
        }

        let camera = KitCamera(
            nickname: "Action 6 Main",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: host
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(200))
        )
        await session.connect(explicitHost: host, allowBLEFallback: false)
        transport.onFrameByHost[host]?(makeClockRecordingStatusFrame(recording: false))
        transport.handlesByHost[host]?.sentFrames.removeAll()

        @MainActor
        final class PlaybackFlag {
            var inFlight = true
        }
        let playbackFlag = PlaybackFlag()
        let endpoint = DJIStationClockSyncEndpoint(
            session: session,
            extraBusyCheck: { playbackFlag.inFlight }
        )
        let fixedDate = Date(timeIntervalSince1970: 1_785_080_526) // 2026-07-26 15:42:06 UTC = 17:42:06 CEST
        let service = DJIClockSyncService(
            dateNow: { fixedDate },
            timeZoneNow: { TimeZone(identifier: "Europe/Madrid")! },
            sleep: { _ in },
            replyTimeout: .milliseconds(200),
            pocket3InterCommandDelay: .zero
        )

        // While playback entry is pending via extraBusyCheck, clock sync is blocked with zero wire bytes.
        let blockedByPlayback = await service.syncClock(on: endpoint, verifyReadback: true)
        #expect(blockedByPlayback.status == .skippedBusy)
        #expect(transport.handlesByHost[host]?.sentFrames.isEmpty == true)

        playbackFlag.inFlight = false
        let result = await service.syncClock(on: endpoint, verifyReadback: true)
        let syncedOK: Bool = {
            if case .syncedVerified(let proto, let reading, let offset) = result.status {
                return proto == .unixTimeZone6A && reading.year == 2026 && offset == 0.0
            }
            return false
        }()
        #expect(syncedOK)

        // Verify TimecodeJamService's native SMPTE write refusal remains completely intact!
        let tcEndpoint = DJIStationNativeTimecodeEndpoint(session: session)
        #expect(tcEndpoint.supportsNativeTimecodeWrite == false)
        var threwRefusal = false
        do {
            try await tcEndpoint.writeNativeTimecode(
                mode: .freeRun,
                origin: CameraTimecode(hours: 12, minutes: 0, seconds: 0, frames: 0)
            )
        } catch is TimecodeJamRefusal {
            threwRefusal = true
        } catch {
            threwRefusal = false
        }
        #expect(threwRefusal)
    }
}
