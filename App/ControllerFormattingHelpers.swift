import Foundation
import StageCamKit
import SwiftUI

/// Pure, unit-testable layout and formatting helpers shared by `ControllerView` and
/// `PhoneCameraRecorder`.
enum ControllerLayoutMetrics {
    /// Computes the camera card column count for the main controller grid given viewport width,
    /// Dynamic Type accessibility sizing, compact size class, user layout preference, and camera count.
    static func gridColumnCount(
        viewportWidth: CGFloat,
        isCompactWidth: Bool,
        isAccessibilitySize: Bool,
        layoutPreference: ControlsLayoutStyle,
        sessionCount: Int
    ) -> Int {
        if isAccessibilitySize || isCompactWidth || layoutPreference == .list {
            return 1
        }
        if viewportWidth > 1080 && sessionCount >= 5 {
            return 3
        }
        return 2
    }

    /// Determines whether the asymmetric hero-plus-stack layout should activate.
    static func shouldUseAsymmetricMosaic(
        layoutPreference: ControlsLayoutStyle,
        isAccessibilitySize: Bool,
        isCompactWidth: Bool,
        sessionCount: Int
    ) -> Bool {
        layoutPreference == .asymmetric
            && !isAccessibilitySize
            && !isCompactWidth
            && sessionCount >= 3
    }

    /// Formats the network pill label, falling back to an actionable prompt when unset.
    static func displayNetworkName(rawSSID: String) -> String {
        let trimmed = rawSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Set Show Wi-Fi" : trimmed
    }

    /// Formats a concise critical-storage alert banner from connected camera storage snapshots.
    static func criticalStorageBannerMessage(
        from entries: [(nickname: String, alertLevel: StorageAlertLevel, compactSummary: String?)]
    ) -> String? {
        let urgent = entries.filter { $0.alertLevel >= .critical }
        guard !urgent.isEmpty else { return nil }

        let full = urgent.filter { $0.alertLevel == .full }
        if !full.isEmpty {
            let names = full.map(\.nickname).joined(separator: ", ")
            return "\(names): storage full — swap SD card or free space before recording."
        }
        let details = urgent.map { item in
            if let summary = item.compactSummary, !summary.isEmpty {
                return "\(item.nickname) (\(summary))"
            }
            return item.nickname
        }.joined(separator: ", ")
        return "Low camera storage: \(details)."
    }

    /// Clamps user-configured Camera Node movie fragment intervals to `[1.0, 30.0]` seconds so
    /// fragmented QuickTime capture always flushes crash-safe `moof` fragments.
    static func clampedFragmentInterval(seconds: Double) -> Double {
        guard seconds.isFinite else { return PhoneCameraProtocol.defaultFragmentIntervalSeconds }
        return min(max(seconds, 1.0), 30.0)
    }
}
