import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Model-gated sleeping BLE wake responder for **DJI Osmo Pocket 4 Pro (`0x0022`)**.
///
/// Wire contract (wire-confirmed on Osmo Pocket 4 Pro `0x0022` via `HumanOffDuty/faketap`, MIT):
/// - Immediately after BLE GATT connects to a sleeping folded Pocket 4 Pro, the camera sends a
///   DUML v1 request: `cmdSet = 0x00`, `cmdId = 0x2B`, `flags = 0x40`, `payload = [0x04, 0x00]`.
/// - Replying to receiver `0xF0` (from app sender `0x02`) with the **exact matching sequence
///   number**, `flags = 0xC0`, `cmdSet = 0x00`, `cmdId = 0x2B`, `payload = [0x04, 0x00]` boots
///   the camera and raises its gimbal.
///
/// Model-safety invariant:
/// - Strictly gated to **Osmo Pocket 4 Pro (`0x0022`)** ONLY, requiring explicit numeric BLE
///   `modelId == 0x0022` (missing/`nil` IDs fail closed and never emit wake replies).
/// - Never emits on **Osmo Action 6 (`0x0018`)** (2026-12-22 physical capture confirmed DJI Mimo
///   leaves all 16 camera `00/2B` requests unanswered on Action 6), **Osmo Pocket 3 (`0x0020`)**,
///   **Osmo Nano (`0x0019`)**, **Osmo Pocket 4 (`0x0021`)**, drones, Xtra rebrands, conflicting
///   BLE names, or unknown models.
///
/// OpenCine integration note:
/// - Pinned OpenCine (`936570cc`) `DjiAppleControlExchange.receive(_:)` and `DJIStationCommissioner`
///   answer only `0x07/0x46` and do not expose an inbound BLE frame hook on `DJIStationCommissioner`.
/// - Furthermore, OpenCine's `DjiAppleMultiviewProvisioner.connect(_:)` subscribes to `ble.frames`
///   only after `ble.connect(_:)` finishes, which can drop early notifications arriving between
///   CCCD notify enable and pairing-arm write completion.
/// - On iOS, `DJIAppleStationTransport` uses OpenCine's public `DjiAppleBluetoothLink` directly
///   for verified Pocket 4 Pro (`0x0022`) connections, subscribing to `ble.frames` *before*
///   `ble.connect(_:)` so early sleeping `0x00/0x2B` requests are buffered and answered via
///   `DJIPocket4ProWakeResponder` immediately once GATT arming finishes.
public enum DJIPocket4ProWake {
    /// Strict target model classification for the sleeping BLE `0x00/0x2B` wake reply.
    public enum TargetModel: Equatable, Hashable, Sendable {
        /// DJI Osmo Pocket 4 Pro (BLE model ID `0x0022`). Only model permitted to emit wake replies.
        case osmoPocket4Pro
        /// Any other model (Action 6, Pocket 3, Osmo Nano, Pocket 4 non-Pro, drones, unknown).
        case unsupported

        /// Resolves strictly from a numeric DJI BLE model identifier.
        /// Missing (`nil`) or non-`0x0022` IDs always resolve to `.unsupported`.
        public static func resolve(modelId: Int?) -> TargetModel {
            modelId == DJIPocket4ProWake.pocket4ProModelID ? .osmoPocket4Pro : .unsupported
        }

        /// Resolves strictly from an OpenCine `CameraModel` and explicit BLE `modelId`.
        ///
        /// Fails closed whenever numeric `modelId` is missing (`nil`) or not `0x0022`, or when
        /// `model` is a drone, Xtra rebrand, or non-Pocket-4-Pro body.
        public static func resolve(model: CameraModel, modelId: Int?) -> TargetModel {
            guard modelId == DJIPocket4ProWake.pocket4ProModelID,
                  isCanonicalPocket4Pro(model)
            else {
                return .unsupported
            }
            return .osmoPocket4Pro
        }

        /// Resolves strictly from a discovered BLE camera sighting.
        ///
        /// Requires explicit numeric `camera.modelId == 0x0022` AND enforces an explicit allowlist
        /// for advertised `name` (canonical Pocket 4 Pro names / `OsmoPocket4P-*` or generic
        /// nameless placeholders like `"DJI camera"`) and `modelName`, rejecting any contradictory
        /// camera or drone name (such as `"OsmoAction6-1122"` or `"DJI Mini 4 Pro"`).
        public static func resolve(camera: DJIDiscoveredCamera) -> TargetModel {
            guard camera.modelId == DJIPocket4ProWake.pocket4ProModelID else {
                return .unsupported
            }
            guard DJIPocket4ProWake.isPermittedAdvertisedNameForPocket4Pro(camera.name) else {
                return .unsupported
            }
            let resolved = CameraModel.resolve(modelId: camera.modelId, name: camera.name)
            guard resolve(model: resolved, modelId: camera.modelId) == .osmoPocket4Pro else {
                return .unsupported
            }
            if !camera.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !DJIPocket4ProWake.isCanonicalPocket4ProName(camera.modelName)
            {
                return .unsupported
            }
            return .osmoPocket4Pro
        }
    }

    /// BLE model identifier for DJI Osmo Pocket 4 Pro.
    public static let pocket4ProModelID: Int = 0x0022

    /// DUML command set (`0x00` — general / session).
    public static let wakeCmdSet: UInt8 = 0x00

    /// DUML command ID (`0x2B` — BLE session wake / heartbeat).
    public static let wakeCmdId: UInt8 = 0x2B

    /// DUML flags byte on incoming camera sleeping wake request (`0x40`).
    public static let wakeRequestFlags: UInt8 = Duml.flagRequest

    /// DUML flags byte on outbound app wake reply (`0xC0`).
    public static let wakeReplyFlags: UInt8 = Duml.flagResponse

    /// DUML sender byte on outbound app wake reply (`0x02` — App).
    public static let wakeReplySender: UInt8 = Duml.senderApp

    /// DUML receiver byte on outbound app wake reply (`0xF0` — BLE session endpoint).
    public static let wakeReplyReceiver: UInt8 = Duml.rxSession

    /// Exact 2-byte payload for the Pocket 4 Pro sleeping BLE wake handshake (`04 00`).
    public static let wakePayload: [UInt8] = [0x04, 0x00]

    /// Returns `true` strictly for BLE model ID `0x0022`.
    public static func isEligible(modelId: Int?) -> Bool {
        TargetModel.resolve(modelId: modelId) == .osmoPocket4Pro
    }

    /// Returns `true` strictly for Osmo Pocket 4 Pro with explicit `modelId == 0x0022` and
    /// non-conflicting `CameraModel` metadata.
    public static func isEligible(model: CameraModel, modelId: Int?) -> Bool {
        TargetModel.resolve(model: model, modelId: modelId) == .osmoPocket4Pro
    }

    /// Returns `true` strictly when the discovered BLE camera has explicit `modelId == 0x0022`
    /// and non-contradictory advertised `name` / `modelName`.
    public static func isEligible(camera: DJIDiscoveredCamera) -> Bool {
        TargetModel.resolve(camera: camera) == .osmoPocket4Pro
    }

    /// Matches an incoming camera-originated sleeping BLE wake request (`0x00/0x2B`).
    ///
    /// Requires:
    /// - `frame.sender != 0x02` (never echo our own outbound `Commands.sessionWake` request)
    /// - `frame.flags == 0x40` (`Duml.flagRequest`)
    /// - `frame.cmdSet == 0x00`
    /// - `frame.cmdId == 0x2B`
    /// - `frame.payload == [0x04, 0x00]`
    public static func isSleepingWakeRequest(_ frame: Duml.Frame) -> Bool {
        frame.sender != Duml.senderApp
            && frame.flags == wakeRequestFlags
            && frame.cmdSet == wakeCmdSet
            && frame.cmdId == wakeCmdId
            && frame.payload == wakePayload
    }

    /// Builds the exact DUML v1 wake reply frame echoing `seq`:
    /// `sender: 0x02`, `receiver: 0xF0`, `seq: seq`, `flags: 0xC0`,
    /// `cmdSet: 0x00`, `cmdId: 0x2B`, `payload: [0x04, 0x00]`.
    public static func makeWakeReply(seq: UInt16) -> Duml.Frame {
        Duml.Frame(
            sender: wakeReplySender,
            receiver: wakeReplyReceiver,
            seq: seq,
            flags: wakeReplyFlags,
            cmdSet: wakeCmdSet,
            cmdId: wakeCmdId,
            payload: wakePayload
        )
    }

    /// Encodes the exact 15-byte DUML v1 wake reply frame with valid SOF (`0x55`),
    /// length/version header, CRC-8, body, and trailing CRC-16.
    public static func encodeWakeReply(seq: UInt16) -> [UInt8] {
        Duml.encode(makeWakeReply(seq: seq))
    }

    /// Returns the exact wake reply frame iff `targetModel == .osmoPocket4Pro` and `frame`
    /// strictly matches an incoming camera sleeping wake request; otherwise returns `nil`.
    public static func wakeReplyIfNeeded(
        for frame: Duml.Frame,
        targetModel: TargetModel
    ) -> Duml.Frame? {
        guard targetModel == .osmoPocket4Pro, isSleepingWakeRequest(frame) else {
            return nil
        }
        return makeWakeReply(seq: frame.seq)
    }

    /// Returns the exact wake reply frame iff `(model, modelId)` resolves strictly to Pocket 4 Pro
    /// (`0x0022`) and `frame` matches the sleeping wake request; otherwise returns `nil`.
    public static func wakeReplyIfNeeded(
        for frame: Duml.Frame,
        model: CameraModel,
        modelId: Int?
    ) -> Duml.Frame? {
        wakeReplyIfNeeded(
            for: frame,
            targetModel: TargetModel.resolve(model: model, modelId: modelId)
        )
    }

    /// Returns the exact wake reply frame iff `modelId == 0x0022` and `frame` matches the sleeping
    /// wake request; otherwise returns `nil`.
    public static func wakeReplyIfNeeded(
        for frame: Duml.Frame,
        modelId: Int?
    ) -> Duml.Frame? {
        wakeReplyIfNeeded(
            for: frame,
            targetModel: TargetModel.resolve(modelId: modelId)
        )
    }

    /// Returns the exact wake reply frame iff `camera` resolves strictly to Pocket 4 Pro (`0x0022`)
    /// and `frame` matches the sleeping wake request; otherwise returns `nil`.
    public static func wakeReplyIfNeeded(
        for frame: Duml.Frame,
        camera: DJIDiscoveredCamera
    ) -> Duml.Frame? {
        wakeReplyIfNeeded(
            for: frame,
            targetModel: TargetModel.resolve(camera: camera)
        )
    }

    fileprivate static func isCanonicalPocket4Pro(_ model: CameraModel) -> Bool {
        guard !model.isDrone,
              model.family == .pocket,
              model.isPocket4Pro
        else {
            return false
        }
        return isCanonicalPocket4ProName(model.name)
    }

    fileprivate static func isCanonicalPocket4ProName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains("xtra") else { return false }
        let compact = trimmed.filter { $0.isLetter || $0.isNumber }
        if compact == "osmopocket4pro" || compact == "pocket4pro" || compact == "djiosmopocket4pro" {
            return true
        }
        if trimmed == "osmopocket4p" {
            return true
        }
        // BLE advertised local name shape: "OsmoPocket4P-<alphanumeric-suffix>" (e.g. "OsmoPocket4P-360A").
        // Check model prefix separately from the device identifier suffix so suffixes like "360A"
        // are never misclassified as another model.
        if trimmed.hasPrefix("osmopocket4p-") {
            let suffix = trimmed.dropFirst("osmopocket4p-".count)
            return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        return false
    }

    /// Strict allowlist for BLE advertised `name` when numeric `modelId == 0x0022` is present.
    /// Accepts canonical Pocket 4 Pro names (`Osmo Pocket 4 Pro`, `OsmoPocket4P-<id>`) and
    /// OpenCine's generic nameless placeholders (`""`, `"DJI camera"`, `"DJI Osmo camera"`).
    /// Rejects all other model or drone names (e.g. `"OsmoAction6-1122"`, `"DJI Mini 4 Pro"`).
    fileprivate static func isPermittedAdvertisedNameForPocket4Pro(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "dji camera" || trimmed == "dji osmo camera" {
            return true
        }
        return isCanonicalPocket4ProName(trimmed)
    }
}

/// Stateful, model-locked BLE inbound DUML frame responder for Pocket 4 Pro (`0x0022`) wake.
///
/// Designed for direct attachment to a BLE DUML frame stream (such as `DJIAppleStationTransport`'s
/// Pocket 4 Pro BLE link on iOS) or any unit-tested BLE delegate seam.
/// When initialized for any model other than Pocket 4 Pro (`0x0022`), `isEnabled` is `false`
/// and `handleIncomingFrame` never invokes `send`.
public struct DJIPocket4ProWakeResponder: Equatable, Sendable {
    public let targetModel: DJIPocket4ProWake.TargetModel
    public private(set) var wakeRepliesSent: Int = 0
    public private(set) var lastRepliedSequence: UInt16?
    public private(set) var isHandshakeReady: Bool = true
    private var bufferedPreHandshakeFrames: [Duml.Frame] = []
    private static let maxBufferedPreHandshakeFrames = 32

    public var isEnabled: Bool {
        targetModel == .osmoPocket4Pro
    }

    public var pendingPreHandshakeCount: Int {
        bufferedPreHandshakeFrames.count
    }

    public init(targetModel: DJIPocket4ProWake.TargetModel) {
        self.targetModel = targetModel
    }

    public init(model: CameraModel, modelId: Int?) {
        self.targetModel = DJIPocket4ProWake.TargetModel.resolve(model: model, modelId: modelId)
    }

    public init(modelId: Int?) {
        self.targetModel = DJIPocket4ProWake.TargetModel.resolve(modelId: modelId)
    }

    public init(camera: DJIDiscoveredCamera) {
        self.targetModel = DJIPocket4ProWake.TargetModel.resolve(camera: camera)
    }

    /// Buffers matching `0x00/0x2B` wake requests arriving during GATT handshake (between CCCD
    /// notify enable and pairing-arm write completion) without writing to `fff5` yet.
    public mutating func beginPreHandshakeBuffering() {
        isHandshakeReady = false
        bufferedPreHandshakeFrames.removeAll()
    }

    /// Marks the GATT handshake complete and synchronously drains all buffered pre-handshake
    /// wake requests in arrival order, invoking `send` for each reply before pairing begins.
    @discardableResult
    public mutating func completeHandshakeAndDrain(
        send: (Duml.Frame) -> Void
    ) -> [Duml.Frame] {
        isHandshakeReady = true
        let pending = bufferedPreHandshakeFrames
        bufferedPreHandshakeFrames.removeAll()
        var replies: [Duml.Frame] = []
        for frame in pending {
            if let reply = handleIncomingFrame(frame, send: send) {
                replies.append(reply)
            }
        }
        return replies
    }

    /// Evaluates one inbound BLE DUML frame.
    /// - When ineligible or non-matching, returns `nil` without mutating state or calling `send`.
    /// - When pre-handshake buffering is active (`!isHandshakeReady`), buffers matching requests
    ///   without calling `send` until `completeHandshakeAndDrain(send:)` runs.
    /// - Otherwise, records the reply, forwards the `Duml.Frame` to `send`, and returns it.
    @discardableResult
    public mutating func handleIncomingFrame(
        _ frame: Duml.Frame,
        send: (Duml.Frame) -> Void
    ) -> Duml.Frame? {
        guard let reply = DJIPocket4ProWake.wakeReplyIfNeeded(
            for: frame,
            targetModel: targetModel
        ) else {
            return nil
        }
        if !isHandshakeReady {
            if bufferedPreHandshakeFrames.count < Self.maxBufferedPreHandshakeFrames {
                bufferedPreHandshakeFrames.append(frame)
            }
            return nil
        }
        wakeRepliesSent += 1
        lastRepliedSequence = reply.seq
        send(reply)
        return reply
    }

    /// Convenience variant that forwards exact encoded DUML v1 wire bytes (`[UInt8]`) to
    /// `send` when a sleeping Pocket 4 Pro wake request matches.
    @discardableResult
    public mutating func handleIncomingFrameEncoded(
        _ frame: Duml.Frame,
        send: ([UInt8]) -> Void
    ) -> [UInt8]? {
        var encoded: [UInt8]?
        _ = handleIncomingFrame(frame) { reply in
            let bytes = Duml.encode(reply)
            encoded = bytes
            send(bytes)
        }
        return encoded
    }
}
