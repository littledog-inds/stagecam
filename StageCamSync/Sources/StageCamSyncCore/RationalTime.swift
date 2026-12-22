import Foundation

/// Exact rational time (`numerator / denominator` seconds) for frame-accurate Final Cut Pro FCPXML timing.
public struct RationalTime: Codable, Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let numerator: Int64
    public let denominator: Int64

    public static let zero = RationalTime(numerator: 0, denominator: 1)

    public init(numerator: Int64, denominator: Int64 = 1) {
        precondition(denominator != 0, "RationalTime denominator must be non-zero")
        let sign: Int64 = denominator < 0 ? -1 : 1
        let num = numerator * sign
        let den = abs(denominator)
        if num == 0 {
            self.numerator = 0
            self.denominator = 1
        } else {
            let divisor = Self.gcd(abs(num), den)
            self.numerator = num / divisor
            self.denominator = den / divisor
        }
    }

    /// Creates an exact rational time representing `frameCount` frames at `frameDuration`.
    public init(frames frameCount: Int64, frameDuration: RationalTime) {
        let (product, overflow) = frameCount.multipliedReportingOverflow(by: frameDuration.numerator)
        if overflow {
            let seconds = Double(frameCount) * frameDuration.seconds
            let rounded = Int64((seconds * Double(frameDuration.denominator)).rounded())
            self.init(numerator: rounded, denominator: frameDuration.denominator)
        } else {
            self.init(numerator: product, denominator: frameDuration.denominator)
        }
    }

    public var seconds: Double {
        Double(numerator) / Double(denominator)
    }

    /// Formats the time as a canonical FCPXML rational string (e.g., `"0s"`, `"10s"`, `"1001/30000s"`).
    public var fcpxmlString: String {
        if numerator == 0 {
            return "0s"
        }
        if denominator == 1 {
            return "\(numerator)s"
        }
        return "\(numerator)/\(denominator)s"
    }

    public var description: String { fcpxmlString }

    /// Quantizes a floating-point duration/position in seconds to an exact integer frame count.
    public static func quantizedFrames(
        seconds: Double,
        frameDuration: RationalTime,
        rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero
    ) -> Int64 {
        guard seconds.isFinite else { return 0 }
        let frames = seconds * Double(frameDuration.denominator) / Double(frameDuration.numerator)
        return Int64(frames.rounded(rounding))
    }

    /// Quantizes `seconds` onto the frame grid defined by `frameDuration`.
    public static func quantized(
        seconds: Double,
        frameDuration: RationalTime,
        rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero
    ) -> RationalTime {
        let frames = quantizedFrames(seconds: seconds, frameDuration: frameDuration, rounding: rounding)
        return RationalTime(frames: frames, frameDuration: frameDuration)
    }

    /// Parses an FCPXML rational time string (`"0s"`, `"10s"`, `"1001/30000s"`, `"-5/30s"`).
    public static func parseFCPXML(_ raw: String) -> RationalTime? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("s") else { return nil }
        let body = trimmed.dropLast()
        if let slash = body.firstIndex(of: "/") {
            let numStr = String(body[..<slash])
            let denStr = String(body[body.index(after: slash)...])
            guard let num = Int64(numStr), let den = Int64(denStr), den > 0 else { return nil }
            return RationalTime(numerator: num, denominator: den)
        } else {
            guard let whole = Int64(body) else { return nil }
            return RationalTime(numerator: whole, denominator: 1)
        }
    }

    public static func + (lhs: RationalTime, rhs: RationalTime) -> RationalTime {
        let divisor = gcd(lhs.denominator, rhs.denominator)
        let lScale = rhs.denominator / divisor
        let rScale = lhs.denominator / divisor
        let num = lhs.numerator * lScale + rhs.numerator * rScale
        let den = (lhs.denominator / divisor) * rhs.denominator
        return RationalTime(numerator: num, denominator: den)
    }

    public static func - (lhs: RationalTime, rhs: RationalTime) -> RationalTime {
        lhs + RationalTime(numerator: -rhs.numerator, denominator: rhs.denominator)
    }

    public static func < (lhs: RationalTime, rhs: RationalTime) -> Bool {
        let lhsVal = Double(lhs.numerator) * Double(rhs.denominator)
        let rhsVal = Double(rhs.numerator) * Double(lhs.denominator)
        if lhsVal != rhsVal {
            return lhsVal < rhsVal
        }
        // Fallback exact comparison when Double loses precision on very large values.
        let divisor = gcd(lhs.denominator, rhs.denominator)
        let lNum = lhs.numerator.multipliedFullWidth(by: rhs.denominator / divisor)
        let rNum = rhs.numerator.multipliedFullWidth(by: lhs.denominator / divisor)
        if lNum.high != rNum.high {
            return lNum.high < rNum.high
        }
        return lNum.low < rNum.low
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a
        var y = b
        while y != 0 {
            let r = x % y
            x = y
            y = r
        }
        return max(1, x)
    }
}
