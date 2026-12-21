import Foundation

/// Offline-safe catalog of known-latest camera firmware versions (expanded with home-Wi-Fi refresh
/// in Chunk 9). Never fabricates a firmware version or claims a model is current without a catalog match.
public struct FirmwareCatalog: Equatable, Sendable {
    /// Map of normalized model key (lowercased, alphanumeric) -> latest known dotted numeric version.
    public let latestByNormalizedModel: [String: String]
    public let catalogDate: String

    public init(latestByNormalizedModel: [String: String], catalogDate: String = "2026-12-21") {
        var normalized: [String: String] = [:]
        for (key, value) in latestByNormalizedModel {
            normalized[Self.normalizeModelKey(key)] = Self.cleanVersion(value)
        }
        self.latestByNormalizedModel = normalized
        self.catalogDate = catalogDate
    }

    /// Bundled known-latest firmware versions verified against DJI release notes (Dec 2026).
    public static let bundled = FirmwareCatalog(
        latestByNormalizedModel: [
            "Osmo Pocket 4 Pro": "01.02.1149",
            "Osmo Pocket 3": "01.06.10.04",
            "Osmo Nano": "01.01.27.51",
            "Osmo Action 6": "01.06.01.37",
        ],
        catalogDate: "2026-12-21"
    )

    /// Compares a camera's reported firmware string against the catalog's known-latest entry.
    /// Returns `.unknown` when unreported, `.unlisted` when the model is absent from the catalog
    /// or the version format cannot be strictly ordered against the catalog entry.
    public func status(forModel modelName: String, reportedFirmware: String?) -> FirmwareStatus {
        guard let rawReported = reportedFirmware else { return .unknown }
        let reported = Self.cleanVersion(rawReported)
        guard !reported.isEmpty else { return .unknown }

        let key = Self.normalizeModelKey(modelName)
        guard let latest = latestByNormalizedModel[key], !latest.isEmpty else {
            return .unlisted(reported: reported)
        }

        guard let order = Self.compareStrictNumericVersions(reported, latest) else {
            return .unlisted(reported: reported)
        }

        switch order {
        case .orderedAscending:
            return .downlevel(reported: reported, latest: latest)
        case .orderedSame, .orderedDescending:
            return .current(reported: reported)
        }
    }

    /// Returns `true` when the camera's live firmware differs from the firmware recorded during its
    /// last passed 3 s capability test (preserving non-numeric suffixes like `-beta`).
    public static func hasDriftedSinceTest(reported: String?, tested: String?) -> Bool {
        guard let r = reported.map(cleanVersion), !r.isEmpty,
            let t = tested.map(cleanVersion), !t.isEmpty
        else {
            return false
        }
        if let order = compareStrictNumericVersions(r, t) {
            return order != .orderedSame
        }
        return r.caseInsensitiveCompare(t) != .orderedSame
    }

    /// Strict dotted numeric version comparison. Returns `nil` if either string contains non-numeric
    /// suffixes (e.g. `-beta`) or mismatched segment counts (e.g. `01.02.1149` vs `01.02.11.49`).
    public static func compareStrictNumericVersions(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let a = strictNumericComponents(lhs),
            let b = strictNumericComponents(rhs),
            a.count == b.count
        else {
            return nil
        }
        for (av, bv) in zip(a, b) {
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        return .orderedSame
    }

    private static func normalizeModelKey(_ model: String) -> String {
        model.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func cleanVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    private static func strictNumericComponents(_ version: String) -> [Int]? {
        let cleaned = cleanVersion(version)
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                let value = Int(part)
            else {
                return nil
            }
            nums.append(value)
        }
        return nums
    }
}
