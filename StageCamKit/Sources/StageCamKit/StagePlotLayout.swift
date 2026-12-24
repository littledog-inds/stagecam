import Foundation

// MARK: - Stage Plot Persistence Models

/// Normalized 2D point in Stage Plot venue space (`x ∈ [0, 1]` house-left→house-right,
/// `y ∈ [0, 1]` upstage→FOH/house).
public struct StagePlotPoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = Self.clampUnit(x)
        self.y = Self.clampUnit(y)
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawX = try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.5
        let rawY = try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.5
        self.init(x: rawX, y: rawY)
    }

    public static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0.0), 1.0)
    }
}

/// Normalized stage deck rectangle inside the top-down venue floor plan.
public struct StagePlotRect: Codable, Equatable, Hashable, Sendable {
    public static let defaultStage = StagePlotRect(x: 0.14, y: 0.08, width: 0.72, height: 0.28)

    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let safeW = width.isFinite ? min(max(width, 0.10), 1.0) : 0.72
        let safeH = height.isFinite ? min(max(height, 0.08), 0.85) : 0.28
        let safeX = x.isFinite ? min(max(x, 0.0), max(0.0, 1.0 - safeW)) : 0.14
        let safeY = y.isFinite ? min(max(y, 0.0), max(0.0, 1.0 - safeH)) : 0.08
        self.x = safeX
        self.y = safeY
        self.width = safeW
        self.height = safeH
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
        case width
        case height
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try c.decodeIfPresent(Double.self, forKey: .x) ?? Self.defaultStage.x,
            y: try c.decodeIfPresent(Double.self, forKey: .y) ?? Self.defaultStage.y,
            width: try c.decodeIfPresent(Double.self, forKey: .width) ?? Self.defaultStage.width,
            height: try c.decodeIfPresent(Double.self, forKey: .height) ?? Self.defaultStage.height
        )
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var center: StagePlotPoint { StagePlotPoint(x: x + width * 0.5, y: y + height * 0.5) }

    public func contains(_ point: StagePlotPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

/// Named stage performer or position marker on the Stage Plot (e.g. `"Lead Vocal"`, `"Drums"`,
/// `"Guitar"`, `"Center Stage"`).
public struct StagePlotMarker: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let maxNameLength = 32

    public var id: UUID
    public var name: String
    public var x: Double
    public var y: Double
    /// Optional performer head elevation above venue floor (meters) for pitch bearing math.
    public var heightMeters: Double?
    /// SF Symbol icon rendered on the dark-auditorium Stage Plot.
    public var symbolName: String

    public init(
        id: UUID = UUID(),
        name: String,
        x: Double,
        y: Double,
        heightMeters: Double? = nil,
        symbolName: String = "star.fill"
    ) {
        self.id = id
        self.name = Self.sanitizeName(name)
        self.x = StagePlotPoint.clampUnit(x)
        self.y = StagePlotPoint.clampUnit(y)
        self.heightMeters = heightMeters.flatMap { ($0.isFinite && $0 >= 0 && $0 <= 30) ? $0 : nil }
        let trimmedSymbol = symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.symbolName = trimmedSymbol.isEmpty ? "star.fill" : trimmedSymbol
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case x
        case y
        case heightMeters
        case symbolName
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            name: try c.decodeIfPresent(String.self, forKey: .name) ?? "Stage Marker",
            x: try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.5,
            y: try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.24,
            heightMeters: try c.decodeIfPresent(Double.self, forKey: .heightMeters),
            symbolName: try c.decodeIfPresent(String.self, forKey: .symbolName) ?? "star.fill"
        )
    }

    public var point: StagePlotPoint {
        StagePlotPoint(x: x, y: y)
    }

    public static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxNameLength))
    }

    public static let defaultMarkers: [StagePlotMarker] = [
        StagePlotMarker(
            id: UUID(uuidString: "57A6E000-0000-4000-8000-000000000001")!,
            name: "Center Stage",
            x: 0.50,
            y: 0.23,
            symbolName: "star.fill"
        ),
        StagePlotMarker(
            id: UUID(uuidString: "57A6E000-0000-4000-8000-000000000002")!,
            name: "Lead Vocal",
            x: 0.50,
            y: 0.31,
            symbolName: "mic.fill"
        ),
        StagePlotMarker(
            id: UUID(uuidString: "57A6E000-0000-4000-8000-000000000003")!,
            name: "Drums",
            x: 0.50,
            y: 0.14,
            symbolName: "circle.grid.2x2.fill"
        ),
        StagePlotMarker(
            id: UUID(uuidString: "57A6E000-0000-4000-8000-000000000004")!,
            name: "Guitar",
            x: 0.28,
            y: 0.24,
            symbolName: "guitars.fill"
        ),
        StagePlotMarker(
            id: UUID(uuidString: "57A6E000-0000-4000-8000-000000000005")!,
            name: "Keys",
            x: 0.72,
            y: 0.24,
            symbolName: "pianokeys"
        ),
    ]
}

/// Saved top-down floor position and base tripod heading for one camera on the Stage Plot.
///
/// Heading convention:
/// - `0°`: pointing straight UP toward the stage (`-y`).
/// - `+90°`: pointing RIGHT (`+x`).
/// - `-90°`: pointing LEFT (`-x`).
/// - `±180°`: pointing DOWN toward the house (`+y`).
/// Live gimbal `yawDeg` adds clockwise (`worldHeading = baseHeadingDegrees + liveGimbalYawDeg`).
public struct StagePlotCameraPlacement: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let defaultConeRangeNormalized: Double = 0.62

    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var x: Double
    public var y: Double
    public var baseHeadingDegrees: Double
    /// Visual cone length in normalized plot units (`0.15...1.0`).
    public var coneRangeNormalized: Double
    /// Optional tripod/mount elevation above floor (meters) for optional pitch bearing math.
    public var mountHeightMeters: Double?

    public init(
        cameraID: UUID,
        x: Double,
        y: Double,
        baseHeadingDegrees: Double = 0.0,
        coneRangeNormalized: Double = StagePlotCameraPlacement.defaultConeRangeNormalized,
        mountHeightMeters: Double? = nil
    ) {
        self.cameraID = cameraID
        self.x = StagePlotPoint.clampUnit(x)
        self.y = StagePlotPoint.clampUnit(y)
        self.baseHeadingDegrees = StagePlotFOVGeometry.wrapSignedDegrees(baseHeadingDegrees)
        let safeRange = coneRangeNormalized.isFinite ? coneRangeNormalized : Self.defaultConeRangeNormalized
        self.coneRangeNormalized = min(max(safeRange, 0.15), 1.0)
        self.mountHeightMeters = mountHeightMeters.flatMap { ($0.isFinite && $0 >= 0 && $0 <= 30) ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case cameraID
        case x
        case y
        case baseHeadingDegrees
        case coneRangeNormalized
        case mountHeightMeters
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            cameraID: try c.decode(UUID.self, forKey: .cameraID),
            x: try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.5,
            y: try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.78,
            baseHeadingDegrees: try c.decodeIfPresent(Double.self, forKey: .baseHeadingDegrees) ?? 0.0,
            coneRangeNormalized: try c.decodeIfPresent(Double.self, forKey: .coneRangeNormalized)
                ?? Self.defaultConeRangeNormalized,
            mountHeightMeters: try c.decodeIfPresent(Double.self, forKey: .mountHeightMeters)
        )
    }

    public var point: StagePlotPoint {
        StagePlotPoint(x: x, y: y)
    }
}

/// Persisted per-venue top-down Stage Plot stored alongside show/venue data in `ShowKit`.
/// Fully backwards-compatible with legacy `show-kit.json` files lacking `stagePlot`.
public struct StagePlotLayout: Codable, Equatable, Hashable, Sendable {
    public static let defaultVenueWidthMeters: Double = 18.0
    public static let defaultVenueDepthMeters: Double = 14.0

    public var venueName: String
    public var venueWidthMeters: Double
    public var venueDepthMeters: Double
    public var stageBounds: StagePlotRect
    public var markers: [StagePlotMarker]
    public var cameraPlacements: [StagePlotCameraPlacement]
    /// Optional 1-point reference anchor on stage used for quick base-heading alignment.
    public var referenceAnchorPoint: StagePlotPoint?

    public init(
        venueName: String = "",
        venueWidthMeters: Double = StagePlotLayout.defaultVenueWidthMeters,
        venueDepthMeters: Double = StagePlotLayout.defaultVenueDepthMeters,
        stageBounds: StagePlotRect = .defaultStage,
        markers: [StagePlotMarker] = StagePlotMarker.defaultMarkers,
        cameraPlacements: [StagePlotCameraPlacement] = [],
        referenceAnchorPoint: StagePlotPoint? = nil
    ) {
        self.venueName = String(venueName.trimmingCharacters(in: .newlines).prefix(80))
        self.venueWidthMeters = venueWidthMeters.isFinite ? min(max(venueWidthMeters, 3.0), 200.0) : Self.defaultVenueWidthMeters
        self.venueDepthMeters = venueDepthMeters.isFinite ? min(max(venueDepthMeters, 3.0), 200.0) : Self.defaultVenueDepthMeters
        self.stageBounds = stageBounds
        self.markers = markers
        self.cameraPlacements = cameraPlacements
        self.referenceAnchorPoint = referenceAnchorPoint
    }

    private enum CodingKeys: String, CodingKey {
        case venueName
        case venueWidthMeters
        case venueDepthMeters
        case stageBounds
        case markers
        case cameraPlacements
        case referenceAnchorPoint
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            venueName: try c.decodeIfPresent(String.self, forKey: .venueName) ?? "",
            venueWidthMeters: try c.decodeIfPresent(Double.self, forKey: .venueWidthMeters) ?? Self.defaultVenueWidthMeters,
            venueDepthMeters: try c.decodeIfPresent(Double.self, forKey: .venueDepthMeters) ?? Self.defaultVenueDepthMeters,
            stageBounds: try c.decodeIfPresent(StagePlotRect.self, forKey: .stageBounds) ?? .defaultStage,
            markers: try c.decodeIfPresent([StagePlotMarker].self, forKey: .markers) ?? StagePlotMarker.defaultMarkers,
            cameraPlacements: try c.decodeIfPresent([StagePlotCameraPlacement].self, forKey: .cameraPlacements) ?? [],
            referenceAnchorPoint: try c.decodeIfPresent(StagePlotPoint.self, forKey: .referenceAnchorPoint)
        )
    }

    public func placement(for cameraID: UUID) -> StagePlotCameraPlacement? {
        cameraPlacements.first { $0.cameraID == cameraID }
    }

    /// Returns a sensible initial placement along a gentle FOH arc aimed at stage center so newly
    /// added cameras immediately render clean non-overlapping FOV cones on first visit.
    public func defaultPlacement(
        for cameraID: UUID,
        index: Int,
        totalCount: Int
    ) -> StagePlotCameraPlacement {
        let count = max(totalCount, 1)
        let t: Double = count == 1 ? 0.5 : Double(index) / Double(count - 1)
        let x = 0.20 + t * 0.60
        let arcLift = sin(t * .pi) * 0.08
        let y = 0.80 - arcLift
        let target = stageBounds.center
        let heading = StagePlotFOVGeometry.worldBearingDegrees(
            from: StagePlotPoint(x: x, y: y),
            to: target,
            venueWidthMeters: venueWidthMeters,
            venueDepthMeters: venueDepthMeters
        )
        return StagePlotCameraPlacement(
            cameraID: cameraID,
            x: x,
            y: y,
            baseHeadingDegrees: heading
        )
    }

    /// Returns the saved placement for `cameraID` or a deterministic default placement.
    public func resolvedPlacement(
        for cameraID: UUID,
        index: Int,
        totalCount: Int
    ) -> StagePlotCameraPlacement {
        placement(for: cameraID) ?? defaultPlacement(for: cameraID, index: index, totalCount: totalCount)
    }

    public mutating func upsertPlacement(_ placement: StagePlotCameraPlacement) {
        if let idx = cameraPlacements.firstIndex(where: { $0.cameraID == placement.cameraID }) {
            cameraPlacements[idx] = placement
        } else {
            cameraPlacements.append(placement)
        }
    }

    public mutating func removePlacement(for cameraID: UUID) {
        cameraPlacements.removeAll { $0.cameraID == cameraID }
    }

    public mutating func upsertMarker(_ marker: StagePlotMarker) {
        if let idx = markers.firstIndex(where: { $0.id == marker.id }) {
            markers[idx] = marker
        } else {
            markers.append(marker)
        }
    }

    public mutating func removeMarker(id: UUID) {
        markers.removeAll { $0.id == id }
    }

    /// 1-point reference anchor alignment: calibrates `baseHeadingDegrees` so that the camera's
    /// current live gimbal `yawDeg` points directly at `anchorPoint` on the stage plot.
    public mutating func alignCameraHeading(
        cameraID: UUID,
        liveGimbalYawDeg: Double,
        toAnchorPoint anchorPoint: StagePlotPoint
    ) {
        guard let idx = cameraPlacements.firstIndex(where: { $0.cameraID == cameraID }) else { return }
        let placement = cameraPlacements[idx]
        let bearing = StagePlotFOVGeometry.worldBearingDegrees(
            from: placement.point,
            to: anchorPoint,
            venueWidthMeters: venueWidthMeters,
            venueDepthMeters: venueDepthMeters
        )
        cameraPlacements[idx].baseHeadingDegrees = StagePlotFOVGeometry.wrapSignedDegrees(bearing - liveGimbalYawDeg)
        referenceAnchorPoint = anchorPoint
    }

    public func normalized() -> StagePlotLayout {
        StagePlotLayout(
            venueName: venueName,
            venueWidthMeters: venueWidthMeters,
            venueDepthMeters: venueDepthMeters,
            stageBounds: stageBounds,
            markers: markers,
            cameraPlacements: cameraPlacements,
            referenceAnchorPoint: referenceAnchorPoint
        )
    }
}

// MARK: - Live FOV Cone Geometry, Bearings & Stage Coverage Analysis

/// Live rendered horizontal FOV cone for one camera on the top-down Stage Plot.
/// Uses physical venue dimensions (`venueWidthMeters × venueDepthMeters`) so drawn cones,
/// drag handles, bearings, and stage coverage checks share one exact Euclidean coordinate system.
public struct StagePlotFOVCone: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let origin: StagePlotPoint
    public let worldHeadingDegrees: Double
    public let horizontalFOVDegrees: Double
    public let rangeNormalized: Double
    public let rangeMeters: Double
    public let venueWidthMeters: Double
    public let venueDepthMeters: Double
    public let leftEdgePoint: StagePlotPoint
    public let rightEdgePoint: StagePlotPoint
    public let centerHandlePoint: StagePlotPoint

    public init(
        cameraID: UUID,
        origin: StagePlotPoint,
        worldHeadingDegrees: Double,
        horizontalFOVDegrees: Double,
        rangeNormalized: Double,
        rangeMeters: Double,
        venueWidthMeters: Double = StagePlotLayout.defaultVenueWidthMeters,
        venueDepthMeters: Double = StagePlotLayout.defaultVenueDepthMeters,
        leftEdgePoint: StagePlotPoint,
        rightEdgePoint: StagePlotPoint,
        centerHandlePoint: StagePlotPoint
    ) {
        self.cameraID = cameraID
        self.origin = origin
        self.worldHeadingDegrees = worldHeadingDegrees
        self.horizontalFOVDegrees = horizontalFOVDegrees
        self.rangeNormalized = rangeNormalized
        self.rangeMeters = rangeMeters
        self.venueWidthMeters = venueWidthMeters
        self.venueDepthMeters = venueDepthMeters
        self.leftEdgePoint = leftEdgePoint
        self.rightEdgePoint = rightEdgePoint
        self.centerHandlePoint = centerHandlePoint
    }

    /// True when `point` lies inside this camera's physical horizontal FOV sector and visual range.
    public func contains(_ point: StagePlotPoint) -> Bool {
        let dxMeters = (point.x - origin.x) * venueWidthMeters
        let dyMeters = (point.y - origin.y) * venueDepthMeters
        let distMeters = hypot(dxMeters, dyMeters)
        guard distMeters <= rangeMeters else { return false }
        if distMeters < 1e-6 { return true }
        let bearing = StagePlotFOVGeometry.worldBearingDegrees(
            from: origin,
            to: point,
            venueWidthMeters: venueWidthMeters,
            venueDepthMeters: venueDepthMeters
        )
        let angleDiff = abs(StagePlotFOVGeometry.shortestSignedAngleDegrees(from: worldHeadingDegrees, to: bearing))
        return angleDiff <= (horizontalFOVDegrees * 0.5)
    }
}

/// Bearing solution from a placed camera to a tapped stage marker or venue point.
public struct StagePlotBearingSolution: Equatable, Hashable, Sendable {
    public let worldBearingDegrees: Double
    /// Signed shortest angular offset from the camera's tripod `baseHeadingDegrees`.
    public let relativeYawDegrees: Double
    /// Resolved gimbal yaw target in the camera's unwrapped mechanical pan domain.
    public let targetYawDegrees: Double
    /// Resolved gimbal pitch target in display tilt coordinates (`-44°...+70°`).
    public let targetPitchDegrees: Double
    public let distanceNormalized: Double
    public let isWithinGimbalReach: Bool
    public let wasClamped: Bool

    public init(
        worldBearingDegrees: Double,
        relativeYawDegrees: Double,
        targetYawDegrees: Double,
        targetPitchDegrees: Double,
        distanceNormalized: Double,
        isWithinGimbalReach: Bool,
        wasClamped: Bool
    ) {
        self.worldBearingDegrees = worldBearingDegrees
        self.relativeYawDegrees = relativeYawDegrees
        self.targetYawDegrees = targetYawDegrees
        self.targetPitchDegrees = targetPitchDegrees
        self.distanceNormalized = distanceNormalized
        self.isWithinGimbalReach = isWithinGimbalReach
        self.wasClamped = wasClamped
    }
}

/// Multi-camera stage coverage and overlap summary powering both the HUD header and VoiceOver.
public struct StagePlotCoverageSummary: Equatable, Hashable, Sendable {
    public let coveredFraction: Double
    public let overlapFraction: Double
    public let blindSpotFraction: Double
    public let markerCoverageCounts: [UUID: Int]
    public let spokenSummary: String

    public init(
        coveredFraction: Double,
        overlapFraction: Double,
        blindSpotFraction: Double,
        markerCoverageCounts: [UUID: Int],
        spokenSummary: String
    ) {
        self.coveredFraction = coveredFraction
        self.overlapFraction = overlapFraction
        self.blindSpotFraction = blindSpotFraction
        self.markerCoverageCounts = markerCoverageCounts
        self.spokenSummary = spokenSummary
    }

    public var coveredPercent: Int { Int((coveredFraction * 100.0).rounded()) }
    public var overlapPercent: Int { Int((overlapFraction * 100.0).rounded()) }
    public var blindSpotPercent: Int { Int((blindSpotFraction * 100.0).rounded()) }
}

/// Pure, deterministic Stage Plot geometry engine computing zoom-responsive FOV cones,
/// yaw-rotated live heading vectors, target look-at bearings, and multi-angle stage coverage.
public enum StagePlotFOVGeometry {
    /// Wraps any angle in degrees into `(-180°, +180°]`.
    public static func wrapSignedDegrees(_ deg: Double) -> Double {
        guard deg.isFinite else { return 0.0 }
        var wrapped = deg.truncatingRemainder(dividingBy: 360.0)
        if wrapped > 180.0 { wrapped -= 360.0 }
        if wrapped <= -180.0 { wrapped += 360.0 }
        return abs(wrapped) < 1e-9 ? 0.0 : wrapped
    }

    /// Shortest signed angular delta in degrees (`(-180°, +180°]`) rotating from `fromDeg` to `toDeg`.
    public static func shortestSignedAngleDegrees(from fromDeg: Double, to toDeg: Double) -> Double {
        wrapSignedDegrees(toDeg - fromDeg)
    }

    /// Computes unit direction vector `(dx, dy)` in normalized plot space for a top-down heading
    /// (`0°` = upstage `(0, -1)`, `+90°` = right `(+1, 0)`, `-90°` = left `(-1, 0)`).
    public static func directionVector(forHeadingDegrees headingDeg: Double) -> (dx: Double, dy: Double) {
        let rad = headingDeg * .pi / 180.0
        return (sin(rad), -cos(rad))
    }

    /// Top-down physical world bearing in degrees (`-180°...+180°`) from `origin` to `target`
    /// using the venue's real width and depth (`venueWidthMeters × venueDepthMeters`).
    public static func worldBearingDegrees(
        from origin: StagePlotPoint,
        to target: StagePlotPoint,
        venueWidthMeters: Double = StagePlotLayout.defaultVenueWidthMeters,
        venueDepthMeters: Double = StagePlotLayout.defaultVenueDepthMeters
    ) -> Double {
        let safeW = (venueWidthMeters.isFinite && venueWidthMeters > 0) ? venueWidthMeters : StagePlotLayout.defaultVenueWidthMeters
        let safeD = (venueDepthMeters.isFinite && venueDepthMeters > 0) ? venueDepthMeters : StagePlotLayout.defaultVenueDepthMeters
        let dxMeters = (target.x - origin.x) * safeW
        let dyMeters = (target.y - origin.y) * safeD
        guard hypot(dxMeters, dyMeters) > 1e-9 else { return 0.0 }
        let rad = atan2(dxMeters, -dyMeters)
        return wrapSignedDegrees(rad * 180.0 / .pi)
    }

    /// Computes live horizontal FOV cone angle (degrees) from `CameraFeatureProfile`, active
    /// `zoomFactor`, and optional phone `videoFieldOfView` (degrees).
    public static func horizontalFOVDegrees(
        profile: CameraFeatureProfile,
        zoomFactor: Double? = nil,
        phoneVideoFieldOfViewDeg: Double? = nil
    ) -> Double {
        GimbalFieldOfView.resolve(
            for: profile,
            zoomFactor: zoomFactor,
            phoneVideoFieldOfViewDeg: phoneVideoFieldOfViewDeg
        ).horizontalDeg
    }

    /// Builds a live physical-space FOV cone rotated by `liveGimbalYawDegrees` relative to
    /// `placement.baseHeadingDegrees`.
    /// For fixed cameras (`Action 6`, `Osmo Nano`, iPhone/Android Camera Nodes), pass `liveGimbalYawDegrees = 0`.
    public static func cone(
        placement: StagePlotCameraPlacement,
        profile: CameraFeatureProfile,
        zoomFactor: Double? = nil,
        liveGimbalYawDegrees: Double = 0.0,
        phoneVideoFieldOfViewDeg: Double? = nil,
        venueWidthMeters: Double = StagePlotLayout.defaultVenueWidthMeters,
        venueDepthMeters: Double = StagePlotLayout.defaultVenueDepthMeters
    ) -> StagePlotFOVCone {
        let safeW = (venueWidthMeters.isFinite && venueWidthMeters > 0) ? venueWidthMeters : StagePlotLayout.defaultVenueWidthMeters
        let safeD = (venueDepthMeters.isFinite && venueDepthMeters > 0) ? venueDepthMeters : StagePlotLayout.defaultVenueDepthMeters
        let hfov = horizontalFOVDegrees(
            profile: profile,
            zoomFactor: zoomFactor,
            phoneVideoFieldOfViewDeg: phoneVideoFieldOfViewDeg
        )
        let effectiveYaw = (profile.supportsMotorizedGimbalAim && liveGimbalYawDegrees.isFinite)
            ? liveGimbalYawDegrees
            : 0.0
        let worldHeading = wrapSignedDegrees(placement.baseHeadingDegrees + effectiveYaw)
        let halfAngle = hfov * 0.5
        let rangeNorm = placement.coneRangeNormalized
        let rangeMeters = rangeNorm * min(safeW, safeD)

        let leftDir = directionVector(forHeadingDegrees: worldHeading - halfAngle)
        let rightDir = directionVector(forHeadingDegrees: worldHeading + halfAngle)
        let centerDir = directionVector(forHeadingDegrees: worldHeading)

        let leftPt = StagePlotPoint(
            x: placement.x + (leftDir.dx * rangeMeters) / safeW,
            y: placement.y + (leftDir.dy * rangeMeters) / safeD
        )
        let rightPt = StagePlotPoint(
            x: placement.x + (rightDir.dx * rangeMeters) / safeW,
            y: placement.y + (rightDir.dy * rangeMeters) / safeD
        )
        let handleMeters = min(rangeMeters * 0.72, min(safeW, safeD) * 0.42)
        let handlePt = StagePlotPoint(
            x: placement.x + (centerDir.dx * handleMeters) / safeW,
            y: placement.y + (centerDir.dy * handleMeters) / safeD
        )

        return StagePlotFOVCone(
            cameraID: placement.cameraID,
            origin: placement.point,
            worldHeadingDegrees: worldHeading,
            horizontalFOVDegrees: hfov,
            rangeNormalized: rangeNorm,
            rangeMeters: rangeMeters,
            venueWidthMeters: safeW,
            venueDepthMeters: safeD,
            leftEdgePoint: leftPt,
            rightEdgePoint: rightPt,
            centerHandlePoint: handlePt
        )
    }

    /// Computes required gimbal `(targetYawDegrees, targetPitchDegrees)` from a placed camera
    /// toward any stage marker or tapped point on the floor plan using physical venue meters,
    /// resolving unwrapped pan candidates (e.g. `+195°` when `baseHeading = 0°`) into the camera's
    /// mechanical pan reach.
    public static func bearingToTarget(
        from placement: StagePlotCameraPlacement,
        to target: StagePlotPoint,
        targetHeightMeters: Double? = nil,
        venueWidthMeters: Double = StagePlotLayout.defaultVenueWidthMeters,
        venueDepthMeters: Double = StagePlotLayout.defaultVenueDepthMeters,
        currentYawDeg: Double = 0.0,
        currentPitchDeg: Double = 0.0,
        limits: GimbalAimLimits = .defaultPocket
    ) -> StagePlotBearingSolution {
        let safeW = (venueWidthMeters.isFinite && venueWidthMeters > 0) ? venueWidthMeters : StagePlotLayout.defaultVenueWidthMeters
        let safeD = (venueDepthMeters.isFinite && venueDepthMeters > 0) ? venueDepthMeters : StagePlotLayout.defaultVenueDepthMeters
        let dx = target.x - placement.x
        let dy = target.y - placement.y
        let distNorm = hypot(dx, dy)
        let worldBearing = worldBearingDegrees(
            from: placement.point,
            to: target,
            venueWidthMeters: safeW,
            venueDepthMeters: safeD
        )
        let relativeSigned = shortestSignedAngleDegrees(from: placement.baseHeadingDegrees, to: worldBearing)

        // Check both principal `relativeSigned` and `±360°` unwrapped equivalents (e.g. -165° == +195°
        // on Pocket 3/4 Pro whose pan range reaches +218°/+225°).
        let candidates = [relativeSigned, relativeSigned + 360.0, relativeSigned - 360.0]
        let reachable = candidates.filter { limits.panRangeDeg.contains($0) }

        let chosenYaw: Double
        let isWithinReach: Bool
        var wasClamped = false

        if let best = reachable.min(by: { abs($0 - currentYawDeg) < abs($1 - currentYawDeg) }) {
            chosenYaw = best
            isWithinReach = true
        } else {
            // Clamp closest candidate into mechanical pan bounds.
            let closest = candidates.min(by: {
                let d0 = min(abs($0 - limits.panRangeDeg.lowerBound), abs($0 - limits.panRangeDeg.upperBound))
                let d1 = min(abs($1 - limits.panRangeDeg.lowerBound), abs($1 - limits.panRangeDeg.upperBound))
                return d0 < d1
            }) ?? relativeSigned
            chosenYaw = min(max(closest, limits.panRangeDeg.lowerBound), limits.panRangeDeg.upperBound)
            isWithinReach = false
            wasClamped = true
        }

        // Compute optional elevation pitch when both camera mount height and target height are known;
        // otherwise preserve the camera's current pitch so aiming never tilts unexpectedly.
        let rawPitch: Double
        if let mountH = placement.mountHeightMeters,
           let targetH = targetHeightMeters
        {
            let dxMeters = dx * venueWidthMeters
            let dyMeters = dy * venueDepthMeters
            let horizMeters = max(hypot(dxMeters, dyMeters), 0.1)
            rawPitch = atan2(targetH - mountH, horizMeters) * 180.0 / .pi
        } else {
            rawPitch = currentPitchDeg.isFinite ? currentPitchDeg : 0.0
        }
        let clampedPitch = min(max(rawPitch, limits.tiltRangeDeg.lowerBound), limits.tiltRangeDeg.upperBound)
        if abs(clampedPitch - rawPitch) > 1e-6 {
            wasClamped = true
        }

        let quantizedYaw = (chosenYaw * 10.0).rounded() / 10.0
        let quantizedPitch = (clampedPitch * 10.0).rounded() / 10.0

        return StagePlotBearingSolution(
            worldBearingDegrees: worldBearing,
            relativeYawDegrees: relativeSigned,
            targetYawDegrees: abs(quantizedYaw) < 0.05 ? 0.0 : quantizedYaw,
            targetPitchDegrees: abs(quantizedPitch) < 0.05 ? 0.0 : quantizedPitch,
            distanceNormalized: distNorm,
            isWithinGimbalReach: isWithinReach,
            wasClamped: wasClamped
        )
    }

    /// Evaluates stage-deck coverage, multi-angle overlap, blind spots, and per-marker coverage
    /// counts across `cones`, plus a concise VoiceOver spoken summary.
    public static func coverageSummary(
        layout: StagePlotLayout,
        cones: [StagePlotFOVCone],
        columns: Int = 24,
        rows: Int = 12
    ) -> StagePlotCoverageSummary {
        let cols = max(columns, 1)
        let rws = max(rows, 1)
        let totalSamples = cols * rws
        var covered = 0
        var overlapped = 0

        let stage = layout.stageBounds
        for r in 0..<rws {
            let y = stage.minY + (Double(r) + 0.5) / Double(rws) * stage.height
            for c in 0..<cols {
                let x = stage.minX + (Double(c) + 0.5) / Double(cols) * stage.width
                let pt = StagePlotPoint(x: x, y: y)
                var count = 0
                for cone in cones where cone.contains(pt) {
                    count += 1
                    if count >= 2 { break }
                }
                if count >= 1 { covered += 1 }
                if count >= 2 { overlapped += 1 }
            }
        }

        let coveredFraction = Double(covered) / Double(totalSamples)
        let overlapFraction = Double(overlapped) / Double(totalSamples)
        let blindSpotFraction = max(0.0, 1.0 - coveredFraction)

        var markerCounts: [UUID: Int] = [:]
        var markerPhrases: [String] = []
        for marker in layout.markers {
            let pt = marker.point
            let hits = cones.reduce(0) { $0 + ($1.contains(pt) ? 1 : 0) }
            markerCounts[marker.id] = hits
            let camWord = hits == 1 ? "camera" : "cameras"
            markerPhrases.append("\(marker.name) covered by \(hits) \(camWord)")
        }

        let covPct = Int((coveredFraction * 100.0).rounded())
        let ovPct = Int((overlapFraction * 100.0).rounded())
        let blindPct = Int((blindSpotFraction * 100.0).rounded())
        var spoken = "Stage coverage \(covPct) percent, multi-angle overlap \(ovPct) percent, blind spots \(blindPct) percent."
        if !markerPhrases.isEmpty {
            spoken += " " + markerPhrases.joined(separator: ", ") + "."
        }

        return StagePlotCoverageSummary(
            coveredFraction: coveredFraction,
            overlapFraction: overlapFraction,
            blindSpotFraction: blindSpotFraction,
            markerCoverageCounts: markerCounts,
            spokenSummary: spoken
        )
    }
}
