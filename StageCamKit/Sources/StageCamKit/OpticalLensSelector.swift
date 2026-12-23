import Foundation
import OpenCineCameraVocabulary
import OpenCineDJI

/// Brand-neutral representation of one selectable lens stop on a camera body.
///
/// Multi-lens cameras expose multiple physical sensors (for example DJI Osmo Pocket 4 Pro `1x`/`3x`,
/// iPhone Ultra Wide/Wide/Telephoto `0.5x`/`1x`/`5x`, or Android `0.6x`/`1x`/`3x`/`5x`), plus
/// optional sensor-crop stops (`isOpticalNative == false`, such as a 48 MP `2x` crop).
public struct OpticalLens: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Stable identifier for this lens (for example `"ultrawide-0.6x"`, `"wide-1x"`, `"tele-3x"`).
    public let id: String
    /// Compact pill label shown in controller cards and HUDs (for example `"0.6x"`, `"1x"`, `"3x"`).
    public let displayLabel: String
    /// Nominal zoom factor relative to the camera's `1.0x` main wide lens.
    public let zoomFactor: Double
    /// Optional 35 mm equivalent focal length in millimeters (for example `13`, `24`, `70`, `120`).
    public let focalLengthEquivalentMm: Int?
    /// `true` when backed by a dedicated physical optical lens/sensor; `false` for sensor-crop/digital stops.
    public let isOpticalNative: Bool

    public init(
        id: String? = nil,
        displayLabel: String? = nil,
        zoomFactor: Double,
        focalLengthEquivalentMm: Int? = nil,
        isOpticalNative: Bool = true
    ) {
        let formatted = displayLabel ?? Self.formatZoomLabel(zoomFactor)
        self.id = id ?? Self.defaultID(forZoomFactor: zoomFactor)
        self.displayLabel = formatted
        self.zoomFactor = zoomFactor
        self.focalLengthEquivalentMm = focalLengthEquivalentMm
        self.isOpticalNative = isOpticalNative
    }

    /// Standard `1x` primary wide lens.
    public static let wide1x = OpticalLens(
        id: "wide-1x",
        displayLabel: "1x",
        zoomFactor: 1.0,
        focalLengthEquivalentMm: nil,
        isOpticalNative: true
    )

    /// Locale-independent compact zoom stop label (`0.5x`, `0.6x`, `1x`, `2x`, `3x`, `5x`).
    /// Rejects non-finite, non-positive, or absurdly large factors so untrusted payloads can never
    /// trap during integer conversion.
    public static func formatZoomLabel(_ factor: Double) -> String {
        guard factor.isFinite, factor > 0, factor <= 1_000.0 else { return "1x" }
        let rounded = factor.rounded()
        if abs(factor - rounded) < 0.005 {
            return "\(Int(rounded))x"
        }
        return String(format: "%.1fx", locale: Locale(identifier: "en_US_POSIX"), factor)
    }

    public static func defaultID(forZoomFactor factor: Double) -> String {
        let label = formatZoomLabel(factor)
        if factor < 0.95 {
            return "ultrawide-\(label)"
        }
        if abs(factor - 1.0) < 0.05 {
            return "wide-\(label)"
        }
        return "tele-\(label)"
    }
}

/// Brand-neutral shooting mode key used to gate optical lens availability without vendor lock-in.
public struct OpticalShootingMode: RawRepresentable, Codable, Equatable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let video = Self(rawValue: "video")
    public static let slowMotion = Self(rawValue: "slowMotion")
    public static let timeLapse = Self(rawValue: "timeLapse")
    public static let hyperLapse = Self(rawValue: "hyperLapse")
    public static let lowLight = Self(rawValue: "lowLight")
    public static let photo = Self(rawValue: "photo")
    public static let livePhoto = Self(rawValue: "livePhoto")
    public static let cinematic = Self(rawValue: "cinematic")
    public static let proRes = Self(rawValue: "proRes")

    public static func custom(_ value: String) -> Self {
        Self(rawValue: value)
    }

    public var displayName: String {
        switch self {
        case .video: "Video"
        case .slowMotion: "Slow-Mo"
        case .timeLapse: "Time-Lapse"
        case .hyperLapse: "Hyper-Lapse"
        case .lowLight: "Low-Light"
        case .photo: "Photo"
        case .livePhoto: "Live Photo"
        case .cinematic: "Cinematic"
        case .proRes: "ProRes"
        default: rawValue
        }
    }

    /// Maps OpenCine's DJI `ShootingMode` into the brand-neutral shooting mode key.
    public init(djiShootingMode mode: ShootingMode) {
        switch mode {
        case .video: self = .video
        case .slowMo: self = .slowMotion
        case .timeLapse: self = .timeLapse
        case .hyperLapse: self = .hyperLapse
        case .superNight: self = .lowLight
        case .photo: self = .photo
        case .livePhoto: self = .livePhoto
        }
    }
}

/// Brand-neutral resolution key used to enforce per-resolution optical/zoom ceilings.
public struct OpticalResolutionKey: RawRepresentable, Codable, Equatable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let p720 = Self(rawValue: "720p")
    public static let p1080 = Self(rawValue: "1080p")
    public static let p2_7K = Self(rawValue: "2.7K")
    public static let p2160Square = Self(rawValue: "2160-1x1")
    public static let p3K = Self(rawValue: "3K")
    public static let p4K = Self(rawValue: "4K")
    public static let p6K = Self(rawValue: "6K")
    public static let p8K = Self(rawValue: "8K")

    public static func custom(_ value: String) -> Self {
        Self(rawValue: value)
    }

    public var displayName: String {
        switch self {
        case .p2160Square: "2160 (1:1)"
        default: rawValue
        }
    }

    /// Maps OpenCine's `VideoResolution` without collapsing distinct DJI ceiling tiers (for example
    /// keeping `2160 1:1` separate from `4K` so Pocket 3's 3x vs 2x ceilings remain exact).
    public init(djiResolution resolution: VideoResolution) {
        switch resolution.rawValue {
        case 0x0A, 0x0C, 0x42, 0x69:
            self = .p1080
        case 0x2D, 0x43, 0x5F:
            self = .p2_7K
        case 0x6A:
            self = .p2160Square
        case 0x6B, 0x6C, 0xD4:
            self = .p3K
        case 0x10, 0x67, 0x7D, 0xD3, 0xD6:
            self = .p4K
        case 0xD1:
            self = .p6K
        case 0xD0, 0xD5:
            self = .p8K
        default:
            self = .custom(String(format: "0x%02X", resolution.rawValue))
        }
    }
}

/// Brand-neutral color profile key used to enforce color-mode lens/zoom restrictions
/// (for example DJI D-Log2 locking zoom to `1x` on Pocket 4 Pro).
public struct OpticalColorProfile: RawRepresentable, Codable, Equatable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let normal = Self(rawValue: "normal")
    public static let normal10 = Self(rawValue: "normal10")
    public static let hdr = Self(rawValue: "hdr")
    public static let dLog = Self(rawValue: "dLog")
    public static let dLogM = Self(rawValue: "dLogM")
    public static let dLog2 = Self(rawValue: "dLog2")
    public static let iLog = Self(rawValue: "iLog")
    public static let dolbyVision = Self(rawValue: "dolbyVision")
    public static let appleLog = Self(rawValue: "appleLog")

    public static func custom(_ value: String) -> Self {
        Self(rawValue: value)
    }

    public var displayName: String {
        switch self {
        case .normal: "Normal"
        case .normal10: "Normal 10-bit"
        case .hdr: "HDR"
        case .dLog: "D-Log"
        case .dLogM: "D-Log M"
        case .dLog2: "D-Log2"
        case .iLog: "I-Log"
        case .dolbyVision: "Dolby Vision"
        case .appleLog: "Apple Log"
        default: rawValue
        }
    }

    /// Maps OpenCine's DJI `ColorMode` into the brand-neutral color profile key.
    public init(djiColorMode mode: ColorMode) {
        switch mode {
        case .normal: self = .normal
        case .normal10: self = .normal10
        case .hdr: self = .hdr
        case .dLog: self = .dLog
        case .dLogM: self = .dLogM
        case .dLog2: self = .dLog2
        case .iLog: self = .iLog
        case .dolbyVision: self = .dolbyVision
        }
    }
}

/// Active brand-neutral capture mode, resolution, and color profile used to evaluate legal optical lenses.
public struct OpticalCaptureContext: Codable, Equatable, Hashable, Sendable {
    public var shootingMode: OpticalShootingMode?
    public var resolution: OpticalResolutionKey?
    public var colorProfile: OpticalColorProfile?

    public init(
        shootingMode: OpticalShootingMode? = nil,
        resolution: OpticalResolutionKey? = nil,
        colorProfile: OpticalColorProfile? = nil
    ) {
        self.shootingMode = shootingMode
        self.resolution = resolution
        self.colorProfile = colorProfile
    }

    public init(
        djiRawShootingMode: Int,
        djiResolution: VideoResolution?,
        djiColorMode: ColorMode? = nil
    ) {
        self.shootingMode = ShootingMode.fromStatus(djiRawShootingMode).map(OpticalShootingMode.init(djiShootingMode:))
        self.resolution = djiResolution.map(OpticalResolutionKey.init(djiResolution:))
        self.colorProfile = djiColorMode.map(OpticalColorProfile.init(djiColorMode:))
    }
}

/// Mode- or resolution-scoped restriction rule over optical lenses and zoom stops.
public struct OpticalLensRestriction: Codable, Equatable, Hashable, Sendable {
    /// Optional explicit allowlist of lens IDs. When non-nil, only listed lens IDs are selectable.
    public var allowedLensIDs: Set<String>?
    /// Optional minimum legal zoom factor (for example `1.0` when Ultra Wide is unavailable).
    public var minZoomFactor: Double?
    /// Optional maximum legal zoom factor (for example `2.0` for a 4K zoom ceiling).
    public var maxZoomFactor: Double?
    /// Optional explicit legal zoom stops in this mode/resolution (for example `[1, 3]` in Slow-Mo).
    public var allowedZoomStops: [Double]?
    /// Optional operator-facing reason explaining why restricted lenses are unavailable.
    public var reason: String?
    /// When `true`, the camera rejects ALL zoom/lens write commands while this restriction is active
    /// (for example DJI D-Log2 rejects every `0x02/0xB8` SET, including `1x`), even though the active
    /// lens remains visible and highlighted.
    public var blocksZoomWrites: Bool

    public init(
        allowedLensIDs: Set<String>? = nil,
        minZoomFactor: Double? = nil,
        maxZoomFactor: Double? = nil,
        allowedZoomStops: [Double]? = nil,
        reason: String? = nil,
        blocksZoomWrites: Bool = false
    ) {
        self.allowedLensIDs = allowedLensIDs
        self.minZoomFactor = minZoomFactor
        self.maxZoomFactor = maxZoomFactor
        self.allowedZoomStops = allowedZoomStops
        self.reason = reason
        self.blocksZoomWrites = blocksZoomWrites
    }

    /// Evaluates whether a lens satisfies every active bound on this restriction.
    public func allows(_ lens: OpticalLens, tolerance: Double = OpticalLensProfile.zoomMatchTolerance) -> Bool {
        if let allowedLensIDs, !allowedLensIDs.contains(lens.id) {
            return false
        }
        if let minZoomFactor, lens.zoomFactor < minZoomFactor - tolerance {
            return false
        }
        if let maxZoomFactor, lens.zoomFactor > maxZoomFactor + tolerance {
            return false
        }
        if let allowedZoomStops, !allowedZoomStops.contains(where: { abs($0 - lens.zoomFactor) <= tolerance }) {
            return false
        }
        return true
    }
}

/// Availability state of a single optical lens in the camera's active capture context.
public enum OpticalLensAvailability: Equatable, Hashable, Sendable {
    case available
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// One lens pill entry paired with its live availability in the active shooting mode and resolution.
public struct OpticalLensOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { lens.id }
    public let lens: OpticalLens
    public let availability: OpticalLensAvailability

    public init(lens: OpticalLens, availability: OpticalLensAvailability) {
        self.lens = lens
        self.availability = availability
    }

    public var isAvailable: Bool { availability.isAvailable }
    public var unavailableReason: String? { availability.unavailableReason }
}

/// Capability-derived optical lens profile for a camera body.
///
/// Drivers construct an `OpticalLensProfile` from hardware capability profiles (such as OpenCine's
/// `DJICaptureCapabilityProfile` / `CameraZoomProfile`, AVFoundation `AVCaptureDevice` lens sets,
/// or Android Camera2 physical focal-length arrays). UI views consume `lenses` and `options(in:)`
/// directly and never branch on camera model names.
public struct OpticalLensProfile: Codable, Equatable, Hashable, Sendable {
    /// Tolerance used when matching reported zoom telemetry against discrete lens stops.
    public static let zoomMatchTolerance: Double = 0.05

    /// Ordered physical/selectable optical lenses on this body (`count > 1` on multi-lens hardware).
    public let lenses: [OpticalLens]
    /// Ordered base zoom stops (optical + digital) declared by the camera's capability profile.
    public let zoomStops: [Double]
    /// Per-shooting-mode restrictions (e.g. OpenCine `CameraZoomProfile.restrictedModes`).
    public let modeRestrictions: [OpticalShootingMode: OpticalLensRestriction]
    /// Per-resolution restrictions (e.g. OpenCine `CameraZoomProfile.resolutionCeilings` or 8K lens limits).
    public let resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction]
    /// Per-color-profile restrictions (e.g. DJI `D-Log2` locking zoom to `1x`).
    public let colorRestrictions: [OpticalColorProfile: OpticalLensRestriction]

    /// Empty profile (used as safe default on drivers without optical lens capability reporting).
    public static let none = OpticalLensProfile(lenses: [], zoomStops: [])

    /// Single-lens camera profile (`isMultiLens == false`, hides lens pills in UI).
    public static let singleLens = OpticalLensProfile(lenses: [.wide1x], zoomStops: [1.0])

    public init(
        lenses: [OpticalLens],
        zoomStops: [Double]? = nil,
        modeRestrictions: [OpticalShootingMode: OpticalLensRestriction] = [:],
        resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction] = [:],
        colorRestrictions: [OpticalColorProfile: OpticalLensRestriction] = [:]
    ) {
        var seenIDs = Set<String>()
        let sanitizedLenses = lenses
            .filter { $0.zoomFactor.isFinite && $0.zoomFactor > 0 }
            .sorted { lhs, rhs in
                if lhs.zoomFactor != rhs.zoomFactor { return lhs.zoomFactor < rhs.zoomFactor }
                return lhs.id < rhs.id
            }
            .filter { seenIDs.insert($0.id).inserted }
        self.lenses = sanitizedLenses

        let rawStops = zoomStops ?? sanitizedLenses.map(\.zoomFactor)
        self.zoomStops = Self.normalizeStops(rawStops)
        self.modeRestrictions = modeRestrictions
        self.resolutionRestrictions = resolutionRestrictions
        self.colorRestrictions = colorRestrictions
    }

    /// `true` only when the camera exposes more than one selectable optical lens stop.
    public var isMultiLens: Bool {
        lenses.count > 1
    }

    /// Evaluates whether `lens` is legal in `context`, returning a clear operator-facing reason if blocked.
    public func availability(
        of lens: OpticalLens,
        in context: OpticalCaptureContext = OpticalCaptureContext()
    ) -> OpticalLensAvailability {
        guard let matched = matchingLens(for: lens) else {
            return .unavailable(reason: "\(lens.displayLabel) lens is not available on this camera.")
        }

        if let mode = context.shootingMode, let restriction = modeRestrictions[mode],
           !restriction.allows(matched)
        {
            return .unavailable(
                reason: restriction.reason ?? "\(matched.displayLabel) is unavailable in \(mode.displayName) mode."
            )
        }

        if let resolution = context.resolution, let restriction = resolutionRestrictions[resolution],
           !restriction.allows(matched)
        {
            return .unavailable(
                reason: restriction.reason ?? "\(matched.displayLabel) is unavailable at \(resolution.displayName)."
            )
        }

        if let color = context.colorProfile, let restriction = colorRestrictions[color],
           !restriction.allows(matched)
        {
            return .unavailable(
                reason: restriction.reason ?? "\(matched.displayLabel) is unavailable in \(color.displayName)."
            )
        }

        return .available
    }

    /// Returns every optical lens on the body paired with its live availability in `context`.
    public func options(in context: OpticalCaptureContext = OpticalCaptureContext()) -> [OpticalLensOption] {
        lenses.map { lens in
            OpticalLensOption(lens: lens, availability: availability(of: lens, in: context))
        }
    }

    /// Returns only the optical lenses currently selectable in `context`.
    public func legalOpticalLenses(in context: OpticalCaptureContext = OpticalCaptureContext()) -> [OpticalLens] {
        options(in: context).compactMap { $0.isAvailable ? $0.lens : nil }
    }

    /// Returns a reason string when ALL zoom/lens write commands are blocked in `context`
    /// (for example DJI `D-Log2`, which rejects every `0x02/0xB8` SET including `1x`), or `nil`
    /// when zoom/lens writes are permitted for available stops.
    public func zoomWriteBlockReason(in context: OpticalCaptureContext = OpticalCaptureContext()) -> String? {
        if let mode = context.shootingMode, let restriction = modeRestrictions[mode], restriction.blocksZoomWrites {
            return restriction.reason ?? "Lens and zoom switching are disabled in \(mode.displayName) mode."
        }
        if let resolution = context.resolution, let restriction = resolutionRestrictions[resolution], restriction.blocksZoomWrites {
            return restriction.reason ?? "Lens and zoom switching are disabled at \(resolution.displayName)."
        }
        if let color = context.colorProfile, let restriction = colorRestrictions[color], restriction.blocksZoomWrites {
            return restriction.reason ?? "Lens and zoom switching are disabled in \(color.displayName)."
        }
        return nil
    }

    /// Derives all legal zoom stops (optical + digital) in `context`, honoring mode, resolution,
    /// color, and allowed-lens-ID restrictions (matching OpenCine's
    /// `CameraZoomProfile.choices(resolution:shootingMode:)` plus `CamFov` color-mode gating).
    public func legalZoomStops(in context: OpticalCaptureContext = OpticalCaptureContext()) -> [Double] {
        let activeModeRestriction = context.shootingMode.flatMap { modeRestrictions[$0] }
        let activeResolutionRestriction = context.resolution.flatMap { resolutionRestrictions[$0] }
        let activeColorRestriction = context.colorProfile.flatMap { colorRestrictions[$0] }

        var stops = zoomStops

        func stopAllowedByLensIDs(_ stop: Double, allowedLensIDs: Set<String>) -> Bool {
            guard !lenses.isEmpty else { return true }
            guard let active = activeLens(forZoomFactor: stop) else { return false }
            return allowedLensIDs.contains(active.id)
        }

        func applyRestriction(_ restriction: OpticalLensRestriction, replaceWithExplicit: Bool) {
            if let explicit = restriction.allowedZoomStops {
                let explicitNormalized = Self.normalizeStops(explicit)
                if replaceWithExplicit {
                    stops = explicitNormalized
                } else {
                    stops = stops.filter { stop in
                        explicitNormalized.contains { abs($0 - stop) <= Self.zoomMatchTolerance }
                    }
                }
            }
            if let allowedLensIDs = restriction.allowedLensIDs {
                stops = stops.filter { stopAllowedByLensIDs($0, allowedLensIDs: allowedLensIDs) }
            }
            if let minFactor = restriction.minZoomFactor {
                stops = stops.filter { $0 >= minFactor - Self.zoomMatchTolerance }
            }
            if let maxFactor = restriction.maxZoomFactor {
                stops = stops.filter { $0 <= maxFactor + Self.zoomMatchTolerance }
            }
        }

        if let activeModeRestriction {
            applyRestriction(activeModeRestriction, replaceWithExplicit: true)
        }
        if let activeColorRestriction {
            applyRestriction(activeColorRestriction, replaceWithExplicit: false)
        }
        if let activeResolutionRestriction {
            applyRestriction(activeResolutionRestriction, replaceWithExplicit: false)
            // Match OpenCine `CameraZoomProfile.choices`: when neither mode, color, nor resolution
            // prescribes an explicit discrete stop list, include an intermediate resolution ceiling
            // (e.g. Pocket 3 2.7K -> 3x) only if it satisfies every active bound and base ceiling.
            if activeModeRestriction?.allowedZoomStops == nil,
               activeColorRestriction?.allowedZoomStops == nil,
               activeResolutionRestriction.allowedZoomStops == nil,
               let ceiling = activeResolutionRestriction.maxZoomFactor,
               ceiling.isFinite, ceiling > 0,
               let baseMax = zoomStops.max(),
               ceiling <= baseMax + Self.zoomMatchTolerance,
               !stops.contains(where: { abs($0 - ceiling) <= Self.zoomMatchTolerance })
            {
                let ceilingAllowedByAllBounds =
                    [activeModeRestriction, activeColorRestriction, activeResolutionRestriction]
                    .compactMap { $0 }
                    .allSatisfy { restriction in
                        let lensOK = restriction.allowedLensIDs.map { stopAllowedByLensIDs(ceiling, allowedLensIDs: $0) } ?? true
                        let minOK = restriction.minZoomFactor.map { ceiling >= $0 - Self.zoomMatchTolerance } ?? true
                        let maxOK = restriction.maxZoomFactor.map { ceiling <= $0 + Self.zoomMatchTolerance } ?? true
                        return lensOK && minOK && maxOK
                    }
                if ceilingAllowedByAllBounds {
                    stops = Self.normalizeStops(stops + [ceiling])
                }
            }
        }

        return stops
    }

    /// Resolves which physical optical lens is currently engaged for `zoomFactor`.
    ///
    /// Uses the physical handoff threshold (for example on Pocket 4 Pro `CamFov.teleEngage == 3.0`
    /// at lens position `651`, factors `< 3.0` stay on the `1x` wide sensor and `>= 3.0` engage the
    /// `3x` telephoto sensor). Tolerance is reserved for matching requested stops, not sensor cutover.
    public func activeLens(forZoomFactor zoomFactor: Double) -> OpticalLens? {
        guard !lenses.isEmpty, zoomFactor.isFinite, zoomFactor > 0 else { return nil }
        return lenses.last(where: { $0.zoomFactor <= zoomFactor + 1e-6 }) ?? lenses.first
    }

    /// Finds the profile's canonical lens matching `lens` by ID or zoom factor.
    public func matchingLens(for lens: OpticalLens) -> OpticalLens? {
        if let byID = lenses.first(where: { $0.id == lens.id }) {
            return byID
        }
        return lenses.first(where: { abs($0.zoomFactor - lens.zoomFactor) <= Self.zoomMatchTolerance })
    }

    // MARK: - Capability-profile derivation (OpenCine DJI & brand-neutral multi-lens factories)

    /// Derives an `OpticalLensProfile` strictly from OpenCine's `CameraCaptureProfile` and
    /// `CameraZoomProfile` without inspecting camera model names.
    ///
    /// - Single-lens bodies (`supportsZoom != true`, or only one optical stop such as Pocket 3 /
    ///   Pocket 4 / Osmo Nano / Action 6) yield `isMultiLens == false` (`lenses.count <= 1`).
    /// - Multi-lens bodies (such as Osmo Pocket 4 Pro with `restrictedStops == [1, 3]` and
    ///   `stops == [1, 3, 6, 12, 18]`) yield `[1x, 3x]` physical optical lenses while preserving
    ///   all OpenCine mode restrictions and resolution ceilings.
    public static func from(
        djiCaptureProfile profile: CameraCaptureProfile,
        opticalNativeStops: [Double]? = nil
    ) -> OpticalLensProfile {
        guard profile.supportsZoom == true, let zoom = profile.zoom else {
            return .singleLens
        }

        let baseStops = normalizeStops(zoom.stops)
        guard !baseStops.isEmpty else {
            return .none
        }

        // OpenCine declares physical optical stops via `restrictedStops` (stops that remain
        // hardware-selectable when digital crop zoom is disabled in restricted shooting modes).
        let candidateOpticalStops: [Double]
        if let explicitOptical = opticalNativeStops {
            candidateOpticalStops = normalizeStops(explicitOptical)
        } else {
            let restrictedNormalized = normalizeStops(zoom.restrictedStops)
            let intersected = restrictedNormalized.filter { stop in
                baseStops.contains { abs($0 - stop) <= zoomMatchTolerance }
            }
            candidateOpticalStops = intersected.isEmpty ? [baseStops[0]] : intersected
        }

        let lenses = candidateOpticalStops.map { factor in
            OpticalLens(
                zoomFactor: factor,
                focalLengthEquivalentMm: nil,
                isOpticalNative: true
            )
        }

        var modeRestrictions: [OpticalShootingMode: OpticalLensRestriction] = [:]
        let restrictedStops = normalizeStops(zoom.restrictedStops)
        for mode in zoom.restrictedModes {
            let neutralMode = OpticalShootingMode(djiShootingMode: mode)
            modeRestrictions[neutralMode] = OpticalLensRestriction(
                allowedZoomStops: restrictedStops,
                reason: "Restricted in \(neutralMode.displayName) mode."
            )
        }

        var resolutionCeilings: [OpticalResolutionKey: Double] = [:]
        for (resolution, ceiling) in zoom.resolutionCeilings where ceiling.isFinite && ceiling > 0 {
            let key = OpticalResolutionKey(djiResolution: resolution)
            if let existing = resolutionCeilings[key] {
                resolutionCeilings[key] = min(existing, ceiling)
            } else {
                resolutionCeilings[key] = ceiling
            }
        }
        var resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction] = [:]
        for (key, ceiling) in resolutionCeilings {
            resolutionRestrictions[key] = OpticalLensRestriction(
                maxZoomFactor: ceiling,
                reason: "\(key.displayName) caps zoom at \(OpticalLens.formatZoomLabel(ceiling))."
            )
        }

        var colorRestrictions: [OpticalColorProfile: OpticalLensRestriction] = [:]
        // OpenCine `CamFov`: D-Log2 rejects every zoom SET off 1x (and cannot hop color while rolling).
        if profile.labels.colorModes?.contains(.dLog2) == true {
            colorRestrictions[.dLog2] = OpticalLensRestriction(
                maxZoomFactor: CamFov.minFactor,
                allowedZoomStops: [CamFov.minFactor],
                reason: "D-Log2 locks the camera to 1x; switch color profile to use telephoto.",
                blocksZoomWrites: true
            )
        }

        return OpticalLensProfile(
            lenses: lenses,
            zoomStops: baseStops,
            modeRestrictions: modeRestrictions,
            resolutionRestrictions: resolutionRestrictions,
            colorRestrictions: colorRestrictions
        )
    }

    /// Convenience derivation from an OpenCine `CameraModel`'s capability profile.
    public static func from(djiModel model: CameraModel) -> OpticalLensProfile {
        let captureProfile = model.captureProfile ?? DJICaptureCapabilityProfile.make(for: model)
        return from(djiCaptureProfile: captureProfile)
    }

    /// Brand-neutral factory for dual-lens smartphones (for example iPhone Ultra Wide + Wide).
    public static func iPhoneDualLens(
        includeSensorCrop2x: Bool = false,
        modeRestrictions: [OpticalShootingMode: OpticalLensRestriction] = [:],
        resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction] = [:]
    ) -> OpticalLensProfile {
        var lenses: [OpticalLens] = [
            OpticalLens(id: "ultrawide-0.5x", displayLabel: "0.5x", zoomFactor: 0.5, focalLengthEquivalentMm: 13, isOpticalNative: true),
            OpticalLens(id: "wide-1x", displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 24, isOpticalNative: true),
        ]
        if includeSensorCrop2x {
            lenses.append(
                OpticalLens(id: "crop-2x", displayLabel: "2x", zoomFactor: 2.0, focalLengthEquivalentMm: 48, isOpticalNative: false)
            )
        }
        return OpticalLensProfile(
            lenses: lenses,
            modeRestrictions: modeRestrictions,
            resolutionRestrictions: resolutionRestrictions
        )
    }

    /// Brand-neutral factory for triple-lens smartphones (for example iPhone Pro Ultra Wide / Wide / Telephoto).
    public static func iPhoneTripleLens(
        telephotoFactor: Double = 5.0,
        telephotoFocalLengthMm: Int? = 120,
        includeSensorCrop2x: Bool = true,
        modeRestrictions: [OpticalShootingMode: OpticalLensRestriction] = [:],
        resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction] = [:]
    ) -> OpticalLensProfile {
        var lenses: [OpticalLens] = [
            OpticalLens(id: "ultrawide-0.5x", displayLabel: "0.5x", zoomFactor: 0.5, focalLengthEquivalentMm: 13, isOpticalNative: true),
            OpticalLens(id: "wide-1x", displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 24, isOpticalNative: true),
        ]
        if includeSensorCrop2x && abs(telephotoFactor - 2.0) > zoomMatchTolerance {
            lenses.append(
                OpticalLens(id: "crop-2x", displayLabel: "2x", zoomFactor: 2.0, focalLengthEquivalentMm: 48, isOpticalNative: false)
            )
        }
        lenses.append(
            OpticalLens(
                id: OpticalLens.defaultID(forZoomFactor: telephotoFactor),
                displayLabel: OpticalLens.formatZoomLabel(telephotoFactor),
                zoomFactor: telephotoFactor,
                focalLengthEquivalentMm: telephotoFocalLengthMm,
                isOpticalNative: true
            )
        )
        return OpticalLensProfile(
            lenses: lenses,
            modeRestrictions: modeRestrictions,
            resolutionRestrictions: resolutionRestrictions
        )
    }

    /// Brand-neutral factory for multi-lens Android devices (for example Samsung Galaxy Ultra `0.6x`/`1x`/`3x`/`5x`).
    public static func androidMultiLens(
        lenses: [OpticalLens] = [
            OpticalLens(id: "ultrawide-0.6x", displayLabel: "0.6x", zoomFactor: 0.6, focalLengthEquivalentMm: 13, isOpticalNative: true),
            OpticalLens(id: "wide-1x", displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 23, isOpticalNative: true),
            OpticalLens(id: "tele-3x", displayLabel: "3x", zoomFactor: 3.0, focalLengthEquivalentMm: 67, isOpticalNative: true),
            OpticalLens(id: "tele-5x", displayLabel: "5x", zoomFactor: 5.0, focalLengthEquivalentMm: 111, isOpticalNative: true),
        ],
        modeRestrictions: [OpticalShootingMode: OpticalLensRestriction] = [:],
        resolutionRestrictions: [OpticalResolutionKey: OpticalLensRestriction] = [:]
    ) -> OpticalLensProfile {
        OpticalLensProfile(
            lenses: lenses,
            modeRestrictions: modeRestrictions,
            resolutionRestrictions: resolutionRestrictions
        )
    }

    private static func normalizeStops(_ raw: [Double]) -> [Double] {
        var result: [Double] = []
        for value in raw where value.isFinite && value > 0 {
            if !result.contains(where: { abs($0 - value) < 0.001 }) {
                result.append(value)
            }
        }
        return result.sorted()
    }
}
