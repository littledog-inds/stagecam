import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Qualification outcome deciding whether a captured `0x02/0xA0` Audio DSP blob may be safely
/// mutated and written back via `0x02/0x9F` for a specific DJI camera model.
public enum DJIAudioDspBlobQualification: Equatable, Hashable, Sendable {
    /// Model and blob length match a wire-verified layout (`26 B` or `27 B`).
    case qualified(expectedLength: Int)
    /// Mutation MUST be refused (e.g. truncated 26-byte blob on a 27-byte Pocket 3 / Pocket 4 Pro,
    /// unexpected length mismatch, or unqualified/unknown body).
    case refused(reason: String)

    public var isQualified: Bool {
        if case .qualified = self { return true }
        return false
    }

    public var refusalReason: String? {
        if case .refused(let reason) = self { return reason }
        return nil
    }
}

/// Length-preserving Audio DSP blob decoded from a DJI `0x02/0xA0` GET reply.
///
/// Pinned/upstream OpenCine's `AudioDspBlob.blob(fromGetReply:)` slices to 26 bytes, truncating
/// the 27-byte blob returned by Osmo Pocket 3 and Osmo Pocket 4 Pro. This wrapper retains the
/// exact camera-reported byte slice (26 B, 27 B, or longer) and every unknown byte untouched.
public struct DJIAudioDspBlob: Equatable, Hashable, Sendable {
    /// Exact blob bytes extracted from `payload[1...]` of a `0x02/0xA0` reply (`[0x00, blob...]`).
    public let bytes: [UInt8]

    /// Creates a blob from raw camera bytes, rejecting malformed lengths below `minimumBlobLength`
    /// (26 B) or above `maximumBlobLength` (64 B).
    public init?(bytes: [UInt8]) {
        guard bytes.count >= DJIAudioDspBlobCodec.minimumBlobLength,
              bytes.count <= DJIAudioDspBlobCodec.maximumBlobLength
        else { return nil }
        self.bytes = bytes
    }

    public var count: Int { bytes.count }

    /// Shared Wind Noise Reduction + Directional Mic byte at `@2`.
    public var byte2: UInt8 { bytes[DJIAudioDspBlobCodec.windAndDirectionalByteOffset] }

    public var windNoiseReduction: WindNoiseReduction? {
        AudioDspBlob.wind(from: byte2)
    }

    public var directionalAudio: DirectionalAudio? {
        AudioDspBlob.directional(from: byte2)
    }

    public var at2: AudioDspAt2? {
        AudioDspAt2(raw: byte2)
    }
}

/// Model-aware, length-preserving codec for DJI `0x02/0xA0` (GET) and `0x02/0x9F` (SET) Audio DSP
/// blobs.
///
/// Safety guarantees:
/// - Decoding NEVER truncates 27-byte (or longer) camera blobs down to 26 bytes.
/// - Patching ONLY modifies byte `@2`, preserving all other bytes (`0, 1, 3..<count`), including
///   the trailing 27th byte (`@26`) on Pocket 3 and Pocket 4 Pro.
/// - Mutation and SET frame encoding refuse unqualified models, drones, or length mismatches
///   (including a 26-byte truncated blob presented for Pocket 3 or Pocket 4 Pro).
public enum DJIAudioDspBlobCodec {
    /// Minimum wire-verified Audio DSP blob length (Pocket 4 / Nano / Action 6 baseline).
    public static let minimumBlobLength: Int = AudioDspBlob.size
    /// Wire-verified Audio DSP blob length for Osmo Pocket 3 and Osmo Pocket 4 Pro.
    public static let pocketExtendedBlobLength: Int = 27
    /// Defensive upper bound to reject corrupt or non-DSP payloads.
    public static let maximumBlobLength: Int = 64
    /// Byte offset inside the Audio DSP blob carrying Wind NR and Directional Mic state.
    public static let windAndDirectionalByteOffset: Int = 2

    /// Outcome of attempting to patch a `DJIAudioDspBlob` for `0x02/0x9F` write-back.
    public enum PatchResult: Equatable, Hashable, Sendable {
        case patched(DJIAudioDspBlob)
        case refused(reason: String)

        public var blob: DJIAudioDspBlob? {
            if case .patched(let blob) = self { return blob }
            return nil
        }

        public var refusalReason: String? {
            if case .refused(let reason) = self { return reason }
            return nil
        }
    }

    /// Wire-verified model allowlist for safe `0x02/0x9F` Audio DSP mutation.
    /// Family membership alone (e.g. an unverified "Osmo Pocket 2") never qualifies a body.
    private static let qualified27ByteModels: Set<String> = [
        "osmopocket3",
        "xtramuse",
        "osmopocket4pro",
    ]
    private static let qualified26ByteModels: Set<String> = [
        "osmopocket4",
        "osmonano",
        "xtraatto",
        "osmoaction6",
    ]
    private static let qualifiedDirectionalModels: Set<String> = [
        "osmopocket3",
        "xtramuse",
        "osmopocket4",
        "osmopocket4pro",
    ]

    private static func normalizedModelKey(_ model: CameraModel) -> String {
        model.name.lowercased().replacingOccurrences(of: " ", with: "")
    }

    /// Returns the wire-verified Audio DSP blob length required before allowing `0x02/0x9F` writes
    /// on `model`, or `nil` when the model is unknown/unqualified for mutation.
    public static func expectedBlobLength(for model: CameraModel?) -> Int? {
        guard let model, !model.isDrone else { return nil }
        let key = normalizedModelKey(model)
        if qualified27ByteModels.contains(key) {
            return pocketExtendedBlobLength
        }
        if qualified26ByteModels.contains(key) {
            return minimumBlobLength
        }
        return nil
    }

    /// Evaluates whether `blob` is qualified for safe read-modify-write on `model`.
    public static func qualification(
        for blob: DJIAudioDspBlob,
        model: CameraModel?
    ) -> DJIAudioDspBlobQualification {
        guard let model else {
            return .refused(reason: "Unknown camera model; refusing unverified 0x02/0x9F audio DSP write.")
        }
        guard !model.isDrone else {
            return .refused(reason: "\(model.name) is a drone and is not qualified for Osmo audio DSP writes.")
        }
        guard let expectedLength = expectedBlobLength(for: model) else {
            return .refused(reason: "\(model.name) is not qualified for 0x02/0x9F audio DSP mutation.")
        }
        guard blob.count == expectedLength else {
            if expectedLength == pocketExtendedBlobLength && blob.count == minimumBlobLength {
                return .refused(
                    reason: "\(model.name) requires a \(expectedLength)-byte Audio DSP blob; refusing truncated \(blob.count)-byte blob."
                )
            }
            return .refused(
                reason: "\(model.name) expects a \(expectedLength)-byte Audio DSP blob, but camera returned \(blob.count) bytes."
            )
        }
        guard blob.windNoiseReduction != nil else {
            let hexByte = String(format: "0x%02X", blob.byte2)
            return .refused(
                reason: "\(model.name) Audio DSP byte @2 (\(hexByte)) has an unknown encoding; refusing unsafe 0x02/0x9F mutation."
            )
        }
        return .qualified(expectedLength: expectedLength)
    }

    /// Decodes a `0x02/0xA0` GET reply payload (`[0x00, blob...]`) preserving the exact blob length
    /// (26 B, 27 B, or longer up to `maximumBlobLength`) and every unknown byte.
    ///
    /// Returns `nil` when status byte `@0 != 0x00` or when the trailing blob length is outside
    /// `minimumBlobLength...maximumBlobLength`.
    public static func decode(fromGetReply payload: [UInt8]) -> DJIAudioDspBlob? {
        guard let status = payload.first, status == 0x00 else { return nil }
        let rawBlob = Array(payload.dropFirst())
        return DJIAudioDspBlob(bytes: rawBlob)
    }

    /// Decodes a full inbound DUML `0x02/0xA0` command reply frame.
    public static func decode(frame: Duml.Frame) -> DJIAudioDspBlob? {
        guard Duml.isCommandReply(frame.flags),
              frame.cmdSet == 0x02,
              frame.cmdId == 0xA0
        else { return nil }
        return decode(fromGetReply: frame.payload)
    }

    /// Safely patches Wind Noise Reduction at `@2` while preserving exact blob length and every
    /// other byte. When turning Wind NR `.on` while a directional pattern is already active at `@2`,
    /// retains that directional byte (which already includes the wind-on bit).
    ///
    /// Refuses mutation when `blob` / `model` is not qualified.
    public static func patchWind(
        _ blob: DJIAudioDspBlob,
        wind: WindNoiseReduction,
        model: CameraModel?
    ) -> PatchResult {
        if case .refused(let reason) = qualification(for: blob, model: model) {
            return .refused(reason: reason)
        }
        var next = blob.bytes
        switch wind {
        case .off:
            next[windAndDirectionalByteOffset] = WindNoiseReduction.off.rawValue
        case .on:
            if let existingDirectional = blob.directionalAudio {
                next[windAndDirectionalByteOffset] = existingDirectional.rawValue
            } else {
                next[windAndDirectionalByteOffset] = WindNoiseReduction.on.rawValue
            }
        }
        guard let patched = DJIAudioDspBlob(bytes: next) else {
            return .refused(reason: "Patched Audio DSP blob failed length validation.")
        }
        return .patched(patched)
    }

    /// Safely patches Directional Mic Pattern at `@2` while preserving exact blob length and every
    /// other byte. Restricted to Pocket-family bodies (`model.family == .pocket`).
    public static func patchDirectional(
        _ blob: DJIAudioDspBlob,
        directional: DirectionalAudio,
        model: CameraModel?
    ) -> PatchResult {
        if case .refused(let reason) = qualification(for: blob, model: model) {
            return .refused(reason: reason)
        }
        guard let model, qualifiedDirectionalModels.contains(normalizedModelKey(model)) else {
            let name = model?.name ?? "Unknown camera"
            return .refused(reason: "\(name) does not support directional microphone patterns.")
        }
        var next = blob.bytes
        next[windAndDirectionalByteOffset] = directional.rawValue
        guard let patched = DJIAudioDspBlob(bytes: next) else {
            return .refused(reason: "Patched Audio DSP blob failed length validation.")
        }
        return .patched(patched)
    }

    /// Encodes a `0x02/0x9F` Audio DSP SET frame preserving the exact qualified blob length
    /// (`26 B` or `27 B`). Returns `nil` when `blob` / `model` fails qualification.
    public static func encodeSetFrame(
        _ blob: DJIAudioDspBlob,
        model: CameraModel?,
        seq: UInt16 = 0
    ) -> Duml.Frame? {
        guard qualification(for: blob, model: model).isQualified else { return nil }
        return Commands.audioDspSet(blob.bytes, seq: seq)
    }

    /// Applies a decoded length-preserving Audio DSP blob to OpenCine's `CameraStatus` without
    /// truncating the stored `audioDspBlob`. Assigns both optional Wind NR and Directional Mic
    /// fields directly so wind-off (`0x18`) or unknown `@2` readbacks clear stale values.
    public static func apply(_ blob: DJIAudioDspBlob, to status: inout CameraStatus) {
        status.audioDspBlob = blob.bytes
        status.audioDspAt2 = blob.at2
        status.windNR = blob.windNoiseReduction
        status.directionalAudio = blob.directionalAudio
    }
}
