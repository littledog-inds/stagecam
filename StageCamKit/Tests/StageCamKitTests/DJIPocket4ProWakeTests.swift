import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@Suite("DJI Pocket 4 Pro Sleeping BLE Wake (0x00/0x2B)")
struct DJIPocket4ProWakeTests {
    // MARK: - Helpers

    private func makeCameraWakeRequest(
        sender: UInt8 = Duml.rxSession,
        receiver: UInt8 = Duml.senderApp,
        seq: UInt16 = 0x1234,
        flags: UInt8 = Duml.flagRequest,
        cmdSet: UInt8 = 0x00,
        cmdId: UInt8 = 0x2B,
        payload: [UInt8] = [0x04, 0x00]
    ) -> Duml.Frame {
        Duml.Frame(
            sender: sender,
            receiver: receiver,
            seq: seq,
            flags: flags,
            cmdSet: cmdSet,
            cmdId: cmdId,
            payload: payload
        )
    }

    // MARK: - Exact DUML v1 Encoding & Independent CRC Verification

    @Test("makeWakeReply produces exact DUML fields and echoes sequence verbatim")
    func makeWakeReplyFieldsAndSeqEcho() {
        let sequences: [UInt16] = [0x0000, 0x0001, 0x002B, 0x1234, 0x802B, 0xBEEF, 0xFFFF]
        for seq in sequences {
            let reply = DJIPocket4ProWake.makeWakeReply(seq: seq)
            #expect(reply.sender == 0x02)
            #expect(reply.receiver == 0xF0)
            #expect(reply.seq == seq)
            #expect(reply.flags == 0xC0)
            #expect(reply.cmdSet == 0x00)
            #expect(reply.cmdId == 0x2B)
            #expect(reply.payload == [0x04, 0x00])
        }
    }

    @Test("encodeWakeReply matches independently computed DUML v1 CRC-8 and CRC-16 byte vectors")
    func encodeWakeReplyExactWireBytesAndIndependentCRCs() throws {
        // Independently verified DUML v1 reflected CRC-8 (init 0x77, poly 0x8C) and
        // reflected CRC-16 (init 0x3692, poly 0x8408) reference vectors:
        // Header [55 0F 04] -> CRC-8 = 0xA2.
        let vectors: [(seq: UInt16, expected: [UInt8])] = [
            (0x0000, [0x55, 0x0F, 0x04, 0xA2, 0x02, 0xF0, 0x00, 0x00, 0xC0, 0x00, 0x2B, 0x04, 0x00, 0xD2, 0xDA]),
            (0x1234, [0x55, 0x0F, 0x04, 0xA2, 0x02, 0xF0, 0x34, 0x12, 0xC0, 0x00, 0x2B, 0x04, 0x00, 0x08, 0x29]),
            (0x802B, [0x55, 0x0F, 0x04, 0xA2, 0x02, 0xF0, 0x2B, 0x80, 0xC0, 0x00, 0x2B, 0x04, 0x00, 0x71, 0xCA]),
            (0xFFFF, [0x55, 0x0F, 0x04, 0xA2, 0x02, 0xF0, 0xFF, 0xFF, 0xC0, 0x00, 0x2B, 0x04, 0x00, 0x5D, 0xA9]),
        ]

        for vector in vectors {
            let encoded = DJIPocket4ProWake.encodeWakeReply(seq: vector.seq)
            try #require(encoded.count == 15)
            #expect(encoded == vector.expected)

            // Round-trip through OpenCine's DumlTransport.scanFrames and DumlNotificationAssembler.
            let scanned = DumlTransport.scanFrames(encoded)
            #expect(scanned == [DJIPocket4ProWake.makeWakeReply(seq: vector.seq)])

            var assembler = DumlNotificationAssembler()
            let chunkA = assembler.append(Array(encoded.prefix(7)))
            let chunkB = assembler.append(Array(encoded.dropFirst(7)))
            #expect(chunkA.isEmpty)
            #expect(chunkB == [DJIPocket4ProWake.makeWakeReply(seq: vector.seq)])
        }
    }

    // MARK: - Strict Model Gating (Explicit Pocket 4 Pro 0x0022 ONLY)

    @Test("Pocket 4 Pro with explicit 0x0022 matches sleeping 0x00/0x2B request and echoes exact seq")
    func pocket4ProMatchesAndReplies() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let request = makeCameraWakeRequest(seq: 0x42A1)

        #expect(DJIPocket4ProWake.isEligible(modelId: 0x0022) == true)
        #expect(DJIPocket4ProWake.isEligible(model: pocket4Pro, modelId: 0x0022) == true)

        let replyByModel = DJIPocket4ProWake.wakeReplyIfNeeded(
            for: request,
            model: pocket4Pro,
            modelId: 0x0022
        )
        #expect(replyByModel == DJIPocket4ProWake.makeWakeReply(seq: 0x42A1))

        let replyById = DJIPocket4ProWake.wakeReplyIfNeeded(for: request, modelId: 0x0022)
        #expect(replyById == DJIPocket4ProWake.makeWakeReply(seq: 0x42A1))

        let discovered = DJIDiscoveredCamera(
            id: UUID(),
            name: "OsmoPocket4P-9A3F",
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        #expect(DJIPocket4ProWake.isEligible(camera: discovered) == true)
        let replyByCamera = DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: discovered)
        #expect(replyByCamera == DJIPocket4ProWake.makeWakeReply(seq: 0x42A1))

        // Identifier suffixes containing digits like "360A" or "0018" must NOT trigger false rejection.
        let suffix360 = DJIDiscoveredCamera(
            id: UUID(),
            name: "OsmoPocket4P-360A",
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        #expect(DJIPocket4ProWake.isEligible(camera: suffix360) == true)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: suffix360) == DJIPocket4ProWake.makeWakeReply(seq: 0x42A1))

        // Generic initial BLE advert name ("DJI camera") with explicit 0x0022 modelId is eligible.
        let genericNamed0022 = DJIDiscoveredCamera(
            id: UUID(),
            name: "DJI camera",
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        #expect(DJIPocket4ProWake.isEligible(camera: genericNamed0022) == true)
    }

    @Test("Missing (nil) modelId fails closed even when name or model looks like Pocket 4 Pro")
    func missingModelIdFailsClosed() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let request = makeCameraWakeRequest(seq: 0x1111)

        #expect(DJIPocket4ProWake.isEligible(modelId: nil) == false)
        #expect(DJIPocket4ProWake.isEligible(model: pocket4Pro, modelId: nil) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, modelId: nil) == nil)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, model: pocket4Pro, modelId: nil) == nil)

        let nameOnlySighting = DJIDiscoveredCamera(
            id: UUID(),
            name: "OsmoPocket4P-9A3F",
            modelName: "Osmo Pocket 4 Pro",
            modelId: nil
        )
        #expect(DJIPocket4ProWake.isEligible(camera: nameOnlySighting) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: nameOnlySighting) == nil)

        var responder = DJIPocket4ProWakeResponder(camera: nameOnlySighting)
        #expect(responder.isEnabled == false)
        var sentCount = 0
        #expect(responder.handleIncomingFrame(request) { _ in sentCount += 1 } == nil)
        #expect(sentCount == 0)
    }

    @Test("Action 6 (0x0018), Pocket 3 (0x0020), Osmo Nano (0x0019), and Pocket 4 (0x0021) NEVER emit wake replies")
    func nonPocket4ProModelsStrictlyRejected() {
        let forbidden: [(name: String, bleName: String, modelId: Int)] = [
            ("Osmo Action 6", "OsmoAction6-1122", 0x0018),
            ("Osmo Nano", "OsmoNano-3344", 0x0019),
            ("Osmo Pocket 3", "OsmoPocket3-5566", 0x0020),
            ("Osmo Pocket 4", "OsmoPocket4-7788", 0x0021),
            ("Osmo Action 5 Pro", "OsmoAction5Pro-9900", 0x0015),
            ("Osmo Action 4", "OsmoAction4-1234", 0x0014),
            ("Osmo 360", "Osmo360-5678", 0x0017),
            ("Mavic 3", "Mavic3-ABCD", 0x0070),
            ("DJI Neo 2", "Neo2-EF01", 0x007E),
        ]
        let request = makeCameraWakeRequest(seq: 0x0042)

        for entry in forbidden {
            let model = CameraModel.resolve(modelId: entry.modelId, name: entry.bleName)
            #expect(DJIPocket4ProWake.isEligible(modelId: entry.modelId) == false)
            #expect(DJIPocket4ProWake.isEligible(model: model, modelId: entry.modelId) == false)
            #expect(DJIPocket4ProWake.isEligible(model: model, modelId: nil) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, modelId: entry.modelId) == nil)
            #expect(
                DJIPocket4ProWake.wakeReplyIfNeeded(
                    for: request,
                    model: model,
                    modelId: entry.modelId
                ) == nil
            )
            let discovered = DJIDiscoveredCamera(
                id: UUID(),
                name: entry.bleName,
                modelName: entry.name,
                modelId: entry.modelId
            )
            #expect(DJIPocket4ProWake.isEligible(camera: discovered) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: discovered) == nil)
        }

        // Unknown / zero model ID and default model must also reject.
        #expect(DJIPocket4ProWake.isEligible(modelId: 0x0000) == false)
        #expect(DJIPocket4ProWake.isEligible(model: .default, modelId: 0x0022) == false)
        #expect(DJIPocket4ProWake.isEligible(model: .default, modelId: nil) == false)
    }

    @Test("Conflicting BLE names, mismatched model IDs, drones, Xtra rebrands, and spoofed names fail closed")
    func conflictingMetadataFailsClosed() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let request = makeCameraWakeRequest(seq: 0x0505)

        // Non-0x0022 modelId overrides a Pocket 4 Pro model struct.
        #expect(DJIPocket4ProWake.isEligible(model: pocket4Pro, modelId: 0x0018) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, model: pocket4Pro, modelId: 0x0018) == nil)

        // 0x0022 modelId paired with an Action 6 model struct fails closed.
        #expect(DJIPocket4ProWake.isEligible(model: action6, modelId: 0x0022) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, model: action6, modelId: 0x0022) == nil)

        // Non-Pocket-4-Pro BLE advertised names (including drones outside any denylist like
        // "DJI Mini 4 Pro") paired with 0x0022 + "Osmo Pocket 4 Pro" MUST fail closed.
        let conflictingNames = [
            "OsmoAction6-1122",
            "OsmoPocket3-5566",
            "OsmoNano-3344",
            "OsmoPocket4-7788",
            "Osmo Pocket 4",
            "Osmo Pocket 4 Plus",
            "DJI Mini 4 Pro",
            "DJI Air 3S",
            "Xtra Edge Pro",
            "Mavic3-ABCD",
            "Neo2-EF01",
        ]
        for conflictingName in conflictingNames {
            let conflictingCamera = DJIDiscoveredCamera(
                id: UUID(),
                name: conflictingName,
                modelName: "Osmo Pocket 4 Pro",
                modelId: 0x0022
            )
            #expect(DJIPocket4ProWake.isEligible(camera: conflictingCamera) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: conflictingCamera) == nil)
        }

        // Discovered camera with contradictory modelName fails closed.
        let contradictoryModelName = DJIDiscoveredCamera(
            id: UUID(),
            name: "OsmoPocket4P-0001",
            modelName: "Osmo Action 6",
            modelId: 0x0022
        )
        #expect(DJIPocket4ProWake.isEligible(camera: contradictoryModelName) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: request, camera: contradictoryModelName) == nil)

        // Drone flag, Xtra rebrand, non-canonical "Pocket 4 Plus", or wrong family fail closed even with 0x0022.
        let droneSpoof = CameraModel(name: "Osmo Pocket 4 Pro", isDrone: true, family: .pocket)
        let xtraSpoof = CameraModel(name: "Xtra Osmo Pocket 4 Pro", datalinkPort: 10004, tcpPoke: false, family: .pocket)
        let plusSpoof = CameraModel(name: "Osmo Pocket 4 Plus", family: .pocket)
        let wrongFamily = CameraModel(name: "Osmo Pocket 4 Pro", family: .other)

        #expect(DJIPocket4ProWake.isEligible(model: droneSpoof, modelId: 0x0022) == false)
        #expect(DJIPocket4ProWake.isEligible(model: xtraSpoof, modelId: 0x0022) == false)
        #expect(DJIPocket4ProWake.isEligible(model: plusSpoof, modelId: 0x0022) == false)
        #expect(DJIPocket4ProWake.isEligible(model: wrongFamily, modelId: 0x0022) == false)
    }

    // MARK: - Strict Frame Matching (Flags, Opcode, Payload, Sender)

    @Test("Matcher strictly rejects wrong flags, wrong cmdSet/cmdId, wrong payload, and app-originated loopback")
    func strictFrameMatcherRejectsNonMatchingFrames() {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")

        // Wrong flags: 0xC0 (reply), 0x00 (notify), 0x80 (ack80), 0x41.
        for badFlags: UInt8 in [0x00, 0x80, 0xC0, 0x41, 0xFF] {
            let frame = makeCameraWakeRequest(flags: badFlags)
            #expect(DJIPocket4ProWake.isSleepingWakeRequest(frame) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: frame, model: pocket4Pro, modelId: 0x0022) == nil)
        }

        // Wrong cmdSet or cmdId.
        let wrongOpcodes: [(UInt8, UInt8)] = [
            (0x07, 0x2B),
            (0x02, 0x2B),
            (0x00, 0x2A),
            (0x00, 0x2C),
            (0x07, 0x46),
        ]
        for (set, cmd) in wrongOpcodes {
            let frame = makeCameraWakeRequest(cmdSet: set, cmdId: cmd)
            #expect(DJIPocket4ProWake.isSleepingWakeRequest(frame) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: frame, model: pocket4Pro, modelId: 0x0022) == nil)
        }

        // Wrong payloads: 1 Hz session keepalive [0x01, 0x01], empty, truncated, extended, reversed.
        let wrongPayloads: [[UInt8]] = [
            [0x01, 0x01],
            [],
            [0x04],
            [0x00, 0x04],
            [0x04, 0x00, 0x00],
            [0x04, 0x01],
            [0x00, 0x00],
        ]
        for badPayload in wrongPayloads {
            let frame = makeCameraWakeRequest(payload: badPayload)
            #expect(DJIPocket4ProWake.isSleepingWakeRequest(frame) == false)
            #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: frame, model: pocket4Pro, modelId: 0x0022) == nil)
        }

        // Outbound app-originated Commands.sessionWake (sender == 0x02) must NEVER be echoed back.
        let outboundAppWake = Commands.sessionWake(id: 0x802B)
        #expect(DJIPocket4ProWake.isSleepingWakeRequest(outboundAppWake) == false)
        #expect(DJIPocket4ProWake.wakeReplyIfNeeded(for: outboundAppWake, model: pocket4Pro, modelId: 0x0022) == nil)
    }

    // MARK: - Stateful BLE Responder & Pre-Handshake Buffering

    @Test("DJIPocket4ProWakeResponder replies with exact encoded bytes for Pocket 4 Pro and tracks counts")
    func responderHandlesPocket4ProStream() throws {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        var responder = DJIPocket4ProWakeResponder(model: pocket4Pro, modelId: 0x0022)
        #expect(responder.isEnabled == true)
        #expect(responder.wakeRepliesSent == 0)
        #expect(responder.lastRepliedSequence == nil)

        var sentFrames: [Duml.Frame] = []
        var sentRaw: [[UInt8]] = []

        // Unrelated frames and keepalives are ignored without calling send.
        let keepalive = makeCameraWakeRequest(seq: 0x0001, payload: [0x01, 0x01])
        let pairPrompt = makeCameraWakeRequest(seq: 0x0002, cmdSet: 0x07, cmdId: 0x46, payload: [0x00])
        #expect(responder.handleIncomingFrame(keepalive, send: { sentFrames.append($0) }) == nil)
        #expect(responder.handleIncomingFrame(pairPrompt, send: { sentFrames.append($0) }) == nil)
        #expect(sentFrames.isEmpty)
        #expect(responder.wakeRepliesSent == 0)

        // First sleeping wake request (seq 0x010A).
        let req1 = makeCameraWakeRequest(seq: 0x010A)
        let reply1 = responder.handleIncomingFrame(req1) { sentFrames.append($0) }
        #expect(reply1 == DJIPocket4ProWake.makeWakeReply(seq: 0x010A))
        try #require(sentFrames.count == 1)
        #expect(sentFrames == [DJIPocket4ProWake.makeWakeReply(seq: 0x010A)])
        #expect(responder.wakeRepliesSent == 1)
        #expect(responder.lastRepliedSequence == 0x010A)

        // Second sleeping wake request via raw byte callback (seq 0x010B).
        let req2 = makeCameraWakeRequest(seq: 0x010B)
        let bytes2 = responder.handleIncomingFrameEncoded(req2) { sentRaw.append($0) }
        #expect(bytes2 == DJIPocket4ProWake.encodeWakeReply(seq: 0x010B))
        try #require(sentRaw.count == 1)
        #expect(sentRaw == [DJIPocket4ProWake.encodeWakeReply(seq: 0x010B)])
        #expect(responder.wakeRepliesSent == 2)
        #expect(responder.lastRepliedSequence == 0x010B)
    }

    @Test("Pre-handshake buffering drains early wake reply strictly before sessionWake and SetPairingPIN")
    @MainActor
    func preSubscribedStreamSendsWakeReplyBeforePairingPin() async throws {
        let pocket4Pro = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        var responder = DJIPocket4ProWakeResponder(model: pocket4Pro, modelId: 0x0022)
        responder.beginPreHandshakeBuffering()
        #expect(responder.isHandshakeReady == false)

        // Simulate Pocket4ProWakeStationCommission.connect(): subscribe stream & start router
        // before GATT handshake completes.
        var continuation: AsyncStream<Duml.Frame>.Continuation?
        let stream = AsyncStream<Duml.Frame> { continuation = $0 }
        let cont = try #require(continuation)

        var outbound: [Duml.Frame] = []
        var router: Task<Void, Never>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            router = Task { @MainActor in
                started.resume()
                for await frame in stream {
                    responder.handleIncomingFrame(frame) { outbound.append($0) }
                }
            }
        }

        // Early GATT notifications arrive before arm-pairing finishes: buffered, zero writes yet.
        cont.yield(makeCameraWakeRequest(seq: 0x00A1))
        cont.yield(makeCameraWakeRequest(seq: 0x00A2, payload: [0x01, 0x01]))
        await withCheckedContinuation { (flushed: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { flushed.resume() }
        }
        #expect(outbound.isEmpty)
        #expect(responder.pendingPreHandshakeCount == 1)

        // Handshake completes: drain buffered wake replies synchronously BEFORE sessionWake / PIN.
        let drained = responder.completeHandshakeAndDrain { outbound.append($0) }
        #expect(responder.isHandshakeReady == true)
        #expect(responder.pendingPreHandshakeCount == 0)
        #expect(drained == [DJIPocket4ProWake.makeWakeReply(seq: 0x00A1)])

        let wakeFrame = Commands.sessionWake(id: 1201)
        let pinFrame = Commands.setPairingPin(pin: pocket4Pro.pairingToken, id: 1202)
        outbound.append(wakeFrame)
        outbound.append(pinFrame)

        // A later wake request arriving after pairing started is answered immediately.
        cont.yield(makeCameraWakeRequest(seq: 0x00A3))
        cont.finish()
        await router?.value

        #expect(outbound == [
            DJIPocket4ProWake.makeWakeReply(seq: 0x00A1),
            wakeFrame,
            pinFrame,
            DJIPocket4ProWake.makeWakeReply(seq: 0x00A3),
        ])
        #expect(responder.wakeRepliesSent == 2)
        #expect(responder.lastRepliedSequence == 0x00A3)
    }

    @Test("DJIPocket4ProWakeResponder leaves all 16 Action 6 0x00/0x2B requests completely unanswered")
    func responderSilentOnAction6() {
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        var responder = DJIPocket4ProWakeResponder(model: action6, modelId: 0x0018)
        #expect(responder.isEnabled == false)

        var sentCount = 0
        for seq: UInt16 in 1...16 {
            let req = makeCameraWakeRequest(seq: seq)
            let reply = responder.handleIncomingFrame(req) { _ in
                sentCount += 1
            }
            #expect(reply == nil)
        }
        #expect(sentCount == 0)
        #expect(responder.wakeRepliesSent == 0)
        #expect(responder.lastRepliedSequence == nil)
    }

    @Test("DJIPocket4ProWakeResponder stays silent for Pocket 3 and Osmo Nano")
    func responderSilentOnPocket3AndNano() {
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let nano = CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")

        var pocket3Responder = DJIPocket4ProWakeResponder(model: pocket3, modelId: 0x0020)
        var nanoResponder = DJIPocket4ProWakeResponder(model: nano, modelId: 0x0019)

        #expect(pocket3Responder.isEnabled == false)
        #expect(nanoResponder.isEnabled == false)

        var sentCount = 0
        let req = makeCameraWakeRequest(seq: 0x7777)
        #expect(pocket3Responder.handleIncomingFrame(req, send: { _ in sentCount += 1 }) == nil)
        #expect(nanoResponder.handleIncomingFrame(req, send: { _ in sentCount += 1 }) == nil)
        #expect(sentCount == 0)
        #expect(pocket3Responder.wakeRepliesSent == 0)
        #expect(nanoResponder.wakeRepliesSent == 0)
    }
}
