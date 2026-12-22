import Foundation

/// Input snapshot for one camera evaluated by `FrameRateAudit`.
public struct FrameRateCameraSample: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let fps: Double?
    public let isConnected: Bool
    public let isOverrideAllowed: Bool

    public init(
        cameraID: UUID,
        nickname: String,
        fps: Double?,
        isConnected: Bool,
        isOverrideAllowed: Bool = false
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.fps = fps
        self.isConnected = isConnected
        self.isOverrideAllowed = isOverrideAllowed
    }
}

/// One connected camera reporting a valid frame rate in a `FrameRateAudit`.
public struct FrameRateAuditEntry: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let fps: Double
    public let isOverrideAllowed: Bool

    public init(cameraID: UUID, nickname: String, fps: Double, isOverrideAllowed: Bool) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.fps = fps
        self.isOverrideAllowed = isOverrideAllowed
    }

    public var formattedFPS: String {
        FrameRateAudit.formatFPS(fps)
    }
}

/// Un-overridden frame rate relationship across cameras reporting valid frame rates.
public enum RawFrameRateRelation: Equatable, Hashable, Sendable {
    case aligned(fps: Double)
    case harmonicMultiple(baseFPS: Double)
    case mismatch
}

/// Why a mixed frame-rate warning is currently suppressed by an explicit operator override.
public enum FrameRateOverrideScope: String, Codable, Equatable, Hashable, Sendable {
    case global
    case perCamera
}

/// Overall pre-roll frame rate audit result across connected cameras.
/// Always advisory — never blocks manual or group recording.
public enum FrameRateAuditStatus: Equatable, Hashable, Sendable {
    /// Fewer than two connected cameras report a valid frame rate.
    case insufficientData
    /// All reporting connected cameras match within `0.005` fps.
    case aligned(fps: Double)
    /// Cameras share a clean 2x / 4x / 8x power-of-two harmonic multiple (e.g., 30p + 60p slow-mo).
    case harmonicMultiple(baseFPS: Double)
    /// Cameras have incompatible frame rates (e.g., 24 vs 30, 25 vs 30, or 29.97 vs 30.00).
    case mismatch
    /// Mixed frame rates are present, and the operator explicitly allowed them.
    case overridden(underlying: RawFrameRateRelation, scope: FrameRateOverrideScope)
}

/// Pure, deterministic evaluator for pre-roll frame rate alignment across connected cameras.
public struct FrameRateAudit: Equatable, Sendable {
    /// Maximum delta (fps) considered identical. Keeps 29.97 vs 30.00 (0.03) and 23.976 vs 24.00 (0.024) distinct.
    public static let matchTolerance: Double = 0.005
    /// Maximum ratio error for a clean harmonic multiple. Keeps 29.97 vs 60.00 (ratio 2.002) distinct from 2.0.
    public static let harmonicRatioTolerance: Double = 0.001

    public let status: FrameRateAuditStatus
    public let entries: [FrameRateAuditEntry]
    public let globalOverrideEnabled: Bool

    public init(
        status: FrameRateAuditStatus,
        entries: [FrameRateAuditEntry],
        globalOverrideEnabled: Bool
    ) {
        self.status = status
        self.entries = entries
        self.globalOverrideEnabled = globalOverrideEnabled
    }

    /// Evaluates connected cameras' reported frame rates against alignment, harmonic multiples,
    /// and global or per-camera intentional overrides.
    public static func evaluate(
        samples: [FrameRateCameraSample],
        globalOverrideEnabled: Bool
    ) -> FrameRateAudit {
        let validEntries: [FrameRateAuditEntry] = samples.compactMap { sample in
            guard sample.isConnected,
                  let fps = sample.fps,
                  fps.isFinite,
                  fps > 0,
                  fps < 1000
            else { return nil }
            return FrameRateAuditEntry(
                cameraID: sample.cameraID,
                nickname: sample.nickname,
                fps: fps,
                isOverrideAllowed: sample.isOverrideAllowed
            )
        }

        guard validEntries.count >= 2 else {
            return FrameRateAudit(
                status: .insufficientData,
                entries: validEntries,
                globalOverrideEnabled: globalOverrideEnabled
            )
        }

        let overallRelation = classify(rates: validEntries.map(\.fps))
        switch overallRelation {
        case .aligned(let fps):
            return FrameRateAudit(
                status: .aligned(fps: fps),
                entries: validEntries,
                globalOverrideEnabled: globalOverrideEnabled
            )
        case .harmonicMultiple(let baseFPS):
            if globalOverrideEnabled {
                return FrameRateAudit(
                    status: .overridden(underlying: .harmonicMultiple(baseFPS: baseFPS), scope: .global),
                    entries: validEntries,
                    globalOverrideEnabled: true
                )
            }
            let nonOverridden = validEntries.filter { !$0.isOverrideAllowed }
            if nonOverridden.count < validEntries.count,
               nonOverridden.count < 2 || isAligned(rates: nonOverridden.map(\.fps))
            {
                return FrameRateAudit(
                    status: .overridden(underlying: .harmonicMultiple(baseFPS: baseFPS), scope: .perCamera),
                    entries: validEntries,
                    globalOverrideEnabled: false
                )
            }
            return FrameRateAudit(
                status: .harmonicMultiple(baseFPS: baseFPS),
                entries: validEntries,
                globalOverrideEnabled: false
            )
        case .mismatch:
            if globalOverrideEnabled {
                return FrameRateAudit(
                    status: .overridden(underlying: .mismatch, scope: .global),
                    entries: validEntries,
                    globalOverrideEnabled: true
                )
            }
            let nonOverridden = validEntries.filter { !$0.isOverrideAllowed }
            if nonOverridden.count < validEntries.count {
                if nonOverridden.count < 2 || isAligned(rates: nonOverridden.map(\.fps)) {
                    return FrameRateAudit(
                        status: .overridden(underlying: .mismatch, scope: .perCamera),
                        entries: validEntries,
                        globalOverrideEnabled: false
                    )
                }
                if case .harmonicMultiple(let remainingBase) = classify(rates: nonOverridden.map(\.fps)) {
                    return FrameRateAudit(
                        status: .harmonicMultiple(baseFPS: remainingBase),
                        entries: validEntries,
                        globalOverrideEnabled: false
                    )
                }
            }
            return FrameRateAudit(
                status: .mismatch,
                entries: validEntries,
                globalOverrideEnabled: false
            )
        }
    }

    public var isWarning: Bool {
        if case .mismatch = status { return true }
        return false
    }

    public var isInfoNotice: Bool {
        if case .harmonicMultiple = status { return true }
        return false
    }

    public var isOverrideActive: Bool {
        if case .overridden = status { return true }
        return false
    }

    /// Compact label for harmonic multiples (e.g. `Mixed FPS (2x)`, `Mixed FPS (4x)`, or `Harmonic FPS`).
    public var harmonicBadgeLabel: String {
        guard case .harmonicMultiple(let baseFPS) = status, baseFPS > 0 else {
            return "Harmonic FPS"
        }
        let nonOverridden = entries.filter { !$0.isOverrideAllowed }
        let pool = nonOverridden.count >= 2 ? nonOverridden : entries
        let higherMultipliers: Set<Int> = Set(pool.compactMap { entry in
            guard abs(entry.fps - baseFPS) > Self.matchTolerance else { return nil }
            return Int((entry.fps / baseFPS).rounded())
        })
        if higherMultipliers.count == 1, let mult = higherMultipliers.first, mult >= 2 {
            return "Mixed FPS (\(mult)x)"
        }
        return "Harmonic FPS"
    }

    /// Compact per-camera breakdown (e.g., `Pocket 3: 24p · Action 6: 30p`).
    public var breakdownSummary: String {
        entries.map { entry in
            let suffix = entry.isOverrideAllowed ? " (override)" : ""
            return "\(entry.nickname): \(entry.formattedFPS)\(suffix)"
        }
        .joined(separator: " · ")
    }

    /// Suggests the best `PresetFrameRate` to align all non-overridden cameras toward
    /// (majority vote among supported preset rates, breaking ties toward `30p`, else lowest).
    public var suggestedAlignmentFPS: PresetFrameRate? {
        let nonOverridden = entries.filter { !$0.isOverrideAllowed }
        let pool = nonOverridden.isEmpty ? entries : nonOverridden
        guard !pool.isEmpty else { return nil }

        var counts: [PresetFrameRate: Int] = [:]
        for entry in pool {
            if let presetRate = PresetFrameRate.allCases.first(where: { abs(Double($0.rawValue) - entry.fps) <= Self.matchTolerance }) {
                counts[presetRate, default: 0] += 1
            } else if let nearest = PresetFrameRate.allCases.min(by: { abs(Double($0.rawValue) - entry.fps) < abs(Double($1.rawValue) - entry.fps) }),
                      abs(Double(nearest.rawValue) - entry.fps) <= 0.1
            {
                // Maps fractional NTSC rates like 29.97 -> 30p or 23.976 -> 24p for DJI preset alignment.
                counts[nearest, default: 0] += 1
            }
        }
        guard !counts.isEmpty else { return .fps30 }
        return counts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            if lhs.key == .fps30 { return false }
            if rhs.key == .fps30 { return true }
            return lhs.key.rawValue > rhs.key.rawValue
        }?.key
    }

    /// Machine-readable status tag persisted in `show-take.json` for Phase 2a ingest.
    public var sidecarStatusTag: String {
        switch status {
        case .insufficientData: "insufficientData"
        case .aligned: "aligned"
        case .harmonicMultiple: "harmonicMultiple"
        case .mismatch: "mismatch"
        case .overridden: "overridden"
        }
    }

    public static func formatFPS(_ fps: Double) -> String {
        let rounded = fps.rounded()
        if abs(fps - rounded) <= 0.001 {
            return "\(Int(rounded))p"
        }
        if abs(fps - 23.976) <= 0.002 {
            return "23.976p"
        }
        return String(format: "%.2fp", fps)
    }

    private static func isAligned(rates: [Double]) -> Bool {
        guard let first = rates.first else { return true }
        return rates.allSatisfy { abs($0 - first) <= matchTolerance }
    }

    private static func classify(rates: [Double]) -> RawFrameRateRelation {
        guard let minRate = rates.min() else { return .aligned(fps: 0) }
        if rates.allSatisfy({ abs($0 - minRate) <= matchTolerance }) {
            return .aligned(fps: minRate)
        }
        let allowedMultiples: [Double] = [2.0, 4.0, 8.0]
        let allHarmonic = rates.allSatisfy { rate in
            if abs(rate - minRate) <= matchTolerance { return true }
            let ratio = rate / minRate
            return allowedMultiples.contains { abs(ratio - $0) <= harmonicRatioTolerance }
        }
        return allHarmonic ? .harmonicMultiple(baseFPS: minRate) : .mismatch
    }
}
