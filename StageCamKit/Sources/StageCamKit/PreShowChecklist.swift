import Foundation
import Observation

/// Session-scoped observable store holding operator-confirmed physical pre-show checks so
/// `PreferencesView` and `PreShowChecklistView` stay synchronized across navigation.
/// Automatically invalidates confirmations whenever a new camera is added to the show kit.
@MainActor
@Observable
public final class PreShowChecklistSession {
    public static let shared = PreShowChecklistSession()

    public private(set) var confirmedManualChecks: Set<PreShowManualCheck>
    public private(set) var confirmedCameraIDs: Set<UUID>

    public init(
        confirmedManualChecks: Set<PreShowManualCheck> = [],
        confirmedCameraIDs: Set<UUID> = []
    ) {
        self.confirmedManualChecks = confirmedManualChecks
        self.confirmedCameraIDs = confirmedCameraIDs
    }

    /// Returns active confirmations valid for `currentCameraIDs`. If a new camera joined the kit
    /// since the confirmations were recorded, returns an empty set so the new camera must be checked.
    public func activeConfirmations(for currentCameraIDs: Set<UUID>) -> Set<PreShowManualCheck> {
        guard !confirmedManualChecks.isEmpty else { return [] }
        guard currentCameraIDs.isSubset(of: confirmedCameraIDs) else { return [] }
        return confirmedManualChecks
    }

    /// Toggles `check` for the current kit membership, first clearing stale confirmations if a new
    /// camera has been added since prior checks were recorded.
    public func toggle(_ check: PreShowManualCheck, for currentCameraIDs: Set<UUID> = []) {
        if !confirmedManualChecks.isEmpty && !currentCameraIDs.isSubset(of: confirmedCameraIDs) {
            confirmedManualChecks.removeAll()
        }
        if confirmedManualChecks.contains(check) {
            confirmedManualChecks.remove(check)
        } else {
            confirmedManualChecks.insert(check)
        }
        confirmedCameraIDs = currentCameraIDs
    }

    public func reset() {
        confirmedManualChecks.removeAll()
        confirmedCameraIDs.removeAll()
    }
}

/// Advisory traffic-light status for a pre-show check or camera.
/// Strictly informational — StageCam never blocks emergency manual or group recording.
public enum PreShowCheckStatus: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case ready
    case warning
    case notReady

    private var severityRank: Int {
        switch self {
        case .ready: 0
        case .warning: 1
        case .notReady: 2
        }
    }

    public static func < (lhs: PreShowCheckStatus, rhs: PreShowCheckStatus) -> Bool {
        lhs.severityRank < rhs.severityRank
    }

    public var badgeLabel: String {
        switch self {
        case .ready: "Ready"
        case .warning: "Check"
        case .notReady: "Action"
        }
    }
}

/// Physical pre-show checks that the controller cannot verify over Wi-Fi/BLE telemetry.
public enum PreShowManualCheck: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case autoPowerOffDisabled
    case djiMimoForceClosed
    case ltcChirpTested

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .autoPowerOffDisabled:
            "Auto Power Off Disabled / USB-C Power"
        case .djiMimoForceClosed:
            "DJI Mimo & Vendor Apps Force-Closed"
        case .ltcChirpTested:
            "LTC Sync Chirp Tested & Audible"
        }
    }

    public var guidance: String {
        switch self {
        case .autoPowerOffDisabled:
            "Confirm every camera has Auto Power Off disabled or is fed by continuous USB-C power."
        case .djiMimoForceClosed:
            "Force-close DJI Mimo / Insta360 apps on all nearby phones so cameras stay bound to this iPad."
        case .ltcChirpTested:
            "Play the 3-second LTC chirp in the room and verify every camera mic can hear it cleanly."
        }
    }
}

/// Live snapshot of one kit camera passed into `PreShowChecklistEvaluator`.
public struct PreShowCameraSnapshot: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let isConnected: Bool
    public let isHardwareVerified: Bool
    public let batteryPercent: Int?
    public let isCharging: Bool?
    public let batteryAlertLevel: BatteryAlertLevel
    public let recordRemainingSeconds: Int?
    public let storageFreeMB: Int?
    public let frameRate: Double?
    public let allowMixedFrameRateOverride: Bool
    public let hasFirmwareDrifted: Bool
    public let lastKnownHost: String?
    public let supportsVoiceControlKillSwitch: Bool
    public let voiceControlState: DJIVoiceControlState?

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        isConnected: Bool,
        isHardwareVerified: Bool,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        batteryAlertLevel: BatteryAlertLevel = .normal,
        recordRemainingSeconds: Int? = nil,
        storageFreeMB: Int? = nil,
        frameRate: Double? = nil,
        allowMixedFrameRateOverride: Bool = false,
        hasFirmwareDrifted: Bool = false,
        lastKnownHost: String? = nil,
        supportsVoiceControlKillSwitch: Bool = false,
        voiceControlState: DJIVoiceControlState? = nil
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.isConnected = isConnected
        self.isHardwareVerified = isHardwareVerified
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.batteryAlertLevel = batteryAlertLevel
        self.recordRemainingSeconds = recordRemainingSeconds
        self.storageFreeMB = storageFreeMB
        self.frameRate = frameRate
        self.allowMixedFrameRateOverride = allowMixedFrameRateOverride
        self.hasFirmwareDrifted = hasFirmwareDrifted
        self.lastKnownHost = lastKnownHost
        self.supportsVoiceControlKillSwitch = supportsVoiceControlKillSwitch
        self.voiceControlState = voiceControlState
    }
}

/// Pure input bundle for evaluating the pre-show kit readiness checklist.
public struct PreShowChecklistInput: Equatable, Sendable {
    public let showWiFiSSID: String
    public let localStationIP: String?
    public let subnetWarning: String?
    public let cameras: [PreShowCameraSnapshot]
    public let frameRateAudit: FrameRateAudit
    public let confirmedManualChecks: Set<PreShowManualCheck>
    public let minimumStorageMinutes: Int

    public init(
        showWiFiSSID: String,
        localStationIP: String?,
        subnetWarning: String? = nil,
        cameras: [PreShowCameraSnapshot],
        frameRateAudit: FrameRateAudit,
        confirmedManualChecks: Set<PreShowManualCheck> = [],
        minimumStorageMinutes: Int = 60
    ) {
        self.showWiFiSSID = showWiFiSSID
        self.localStationIP = localStationIP
        self.subnetWarning = subnetWarning
        self.cameras = cameras
        self.frameRateAudit = frameRateAudit
        self.confirmedManualChecks = confirmedManualChecks
        self.minimumStorageMinutes = max(15, minimumStorageMinutes)
    }
}

/// Single evaluated checklist row (automated or manual).
public struct PreShowCheckItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let status: PreShowCheckStatus
    public let manualCheck: PreShowManualCheck?

    public var isManual: Bool { manualCheck != nil }

    public init(
        id: String,
        title: String,
        detail: String,
        status: PreShowCheckStatus,
        manualCheck: PreShowManualCheck? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.status = status
        self.manualCheck = manualCheck
    }
}

/// Per-camera readiness summary surfacing every unready condition before Showtime.
public struct PreShowCameraReadiness: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let status: PreShowCheckStatus
    public let issues: [String]

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        status: PreShowCheckStatus,
        issues: [String]
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.status = status
        self.issues = issues
    }
}

/// Complete advisory pre-show readiness report.
public struct PreShowChecklistReport: Equatable, Sendable {
    /// Always `false`: the pre-show checklist is strictly advisory and never blocks recording.
    public let blocksRecording: Bool = false
    public let overallStatus: PreShowCheckStatus
    public let automatedItems: [PreShowCheckItem]
    public let manualItems: [PreShowCheckItem]
    public let cameraStatuses: [PreShowCameraReadiness]

    public var allItems: [PreShowCheckItem] { automatedItems + manualItems }
    public var readyCount: Int { allItems.filter { $0.status == .ready }.count }
    public var warningCount: Int { allItems.filter { $0.status == .warning }.count }
    public var notReadyCount: Int { allItems.filter { $0.status == .notReady }.count }
    public var unreadyCameras: [PreShowCameraReadiness] { cameraStatuses.filter { $0.status != .ready } }

    public var summaryLine: String {
        if overallStatus == .ready {
            let camCount = cameraStatuses.count
            return "All \(camCount) camera\(camCount == 1 ? "" : "s") and pre-show checks ready."
        }
        var parts: [String] = []
        if !unreadyCameras.isEmpty {
            parts.append("\(unreadyCameras.count) camera\(unreadyCameras.count == 1 ? "" : "s") need attention")
        }
        let unconfirmedManual = manualItems.filter { $0.status != .ready }.count
        if unconfirmedManual > 0 {
            parts.append("\(unconfirmedManual) manual check\(unconfirmedManual == 1 ? "" : "s") remaining")
        }
        if parts.isEmpty {
            if notReadyCount > 0 {
                parts.append("\(notReadyCount) critical item\(notReadyCount == 1 ? "" : "s")")
            } else if warningCount > 0 {
                parts.append("\(warningCount) advisory warning\(warningCount == 1 ? "" : "s")")
            }
        }
        return parts.joined(separator: " · ")
    }

    public init(
        overallStatus: PreShowCheckStatus,
        automatedItems: [PreShowCheckItem],
        manualItems: [PreShowCheckItem],
        cameraStatuses: [PreShowCameraReadiness]
    ) {
        self.overallStatus = overallStatus
        self.automatedItems = automatedItems
        self.manualItems = manualItems
        self.cameraStatuses = cameraStatuses
    }
}

/// Pure, deterministic evaluator for StageCam's advisory pre-show kit readiness checklist.
public enum PreShowChecklistEvaluator {
    /// Minimum remaining recording seconds before storage escalates to red `.notReady` (15 minutes).
    public static let criticalStorageSeconds: Int = 15 * 60
    /// Minimum free storage in MB before storage escalates to red `.notReady` (2 GB).
    public static let criticalStorageMB: Int = 2_048

    public static func evaluate(_ input: PreShowChecklistInput) -> PreShowChecklistReport {
        var automated: [PreShowCheckItem] = []

        // 1. Show Wi-Fi & Local Station IP (plus advisory /24 subnet check against saved camera hosts)
        let trimmedSSID = input.showWiFiSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIP = input.localStationIP?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSubnetWarning = input.subnetWarning ?? Self.subnetMismatchWarning(
            localStationIP: trimmedIP,
            cameras: input.cameras,
            showSSID: trimmedSSID
        )
        if trimmedSSID.isEmpty {
            automated.append(
                PreShowCheckItem(
                    id: "show-wifi",
                    title: "Show Wi-Fi Network",
                    detail: "No Show Wi-Fi SSID configured. Open Wi-Fi Credentials first.",
                    status: .notReady
                )
            )
        } else if let ip = trimmedIP, !ip.isEmpty {
            if let subnetWarning = resolvedSubnetWarning, !subnetWarning.isEmpty {
                automated.append(
                    PreShowCheckItem(
                        id: "show-wifi",
                        title: "Show Wi-Fi Network",
                        detail: subnetWarning,
                        status: .warning
                    )
                )
            } else {
                automated.append(
                    PreShowCheckItem(
                        id: "show-wifi",
                        title: "Show Wi-Fi Network",
                        detail: "\(trimmedSSID) · iPad IP \(ip)",
                        status: .ready
                    )
                )
            }
        } else {
            automated.append(
                PreShowCheckItem(
                    id: "show-wifi",
                    title: "Show Wi-Fi Network",
                    detail: "SSID '\(trimmedSSID)' saved, but this iPad has no active Wi-Fi IP address.",
                    status: .notReady
                )
            )
        }

        // 2. Cameras Connected
        let totalCameras = input.cameras.count
        let connectedCameras = input.cameras.filter(\.isConnected)
        let offlineCameras = input.cameras.filter { !$0.isConnected }
        if totalCameras == 0 {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-connected",
                    title: "Cameras Connected",
                    detail: "No cameras configured in this show kit yet.",
                    status: .notReady
                )
            )
        } else if !offlineCameras.isEmpty {
            let names = offlineCameras.map(\.nickname).joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-connected",
                    title: "Cameras Connected",
                    detail: "\(connectedCameras.count)/\(totalCameras) online — offline: \(names)",
                    status: .notReady
                )
            )
        } else {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-connected",
                    title: "Cameras Connected",
                    detail: "All \(totalCameras) camera\(totalCameras == 1 ? "" : "s") online.",
                    status: .ready
                )
            )
        }

        // 3. Hardware Capability Verification & Firmware Watch
        let unverified = input.cameras.filter { !$0.isHardwareVerified }
        let drifted = input.cameras.filter(\.hasFirmwareDrifted)
        if totalCameras == 0 {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-verified",
                    title: "Hardware Verified",
                    detail: "Add and run a capability test on each camera before Showtime.",
                    status: .notReady
                )
            )
        } else if !unverified.isEmpty {
            let names = unverified.map(\.nickname).joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-verified",
                    title: "Hardware Verified",
                    detail: "\(totalCameras - unverified.count)/\(totalCameras) verified — test: \(names)",
                    status: .warning
                )
            )
        } else if !drifted.isEmpty {
            let names = drifted.map(\.nickname).joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-verified",
                    title: "Hardware Verified",
                    detail: "Firmware changed since last capability test on: \(names)",
                    status: .warning
                )
            )
        } else {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-verified",
                    title: "Hardware Verified",
                    detail: "All \(totalCameras) camera\(totalCameras == 1 ? "" : "s") verified on current firmware.",
                    status: .ready
                )
            )
        }

        // 4. Battery Levels
        let criticalBattery = connectedCameras.filter { $0.batteryAlertLevel == .critical }
        let warningBattery = connectedCameras.filter { $0.batteryAlertLevel == .warning }
        let missingBattery = connectedCameras.filter { $0.batteryPercent == nil && $0.isCharging != true }
        if connectedCameras.isEmpty {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-battery",
                    title: "Camera Batteries",
                    detail: "Connect cameras to check live battery levels.",
                    status: .warning
                )
            )
        } else if !criticalBattery.isEmpty {
            let names = criticalBattery.map { formatBatteryTag($0) }.joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-battery",
                    title: "Camera Batteries",
                    detail: "Critical battery: \(names)",
                    status: .notReady
                )
            )
        } else if !warningBattery.isEmpty {
            let names = warningBattery.map { formatBatteryTag($0) }.joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-battery",
                    title: "Camera Batteries",
                    detail: "Low battery: \(names)",
                    status: .warning
                )
            )
        } else if !missingBattery.isEmpty {
            let names = missingBattery.map(\.nickname).joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-battery",
                    title: "Camera Batteries",
                    detail: "Battery telemetry not yet reported by: \(names)",
                    status: .warning
                )
            )
        } else {
            let minPct = connectedCameras.compactMap(\.batteryPercent).min()
            let detail = minPct.map { "All connected cameras above threshold (lowest \($0)%)." }
                ?? "Connected cameras on external power."
            automated.append(
                PreShowCheckItem(
                    id: "cameras-battery",
                    title: "Camera Batteries",
                    detail: detail,
                    status: .ready
                )
            )
        }

        // 5. Storage Headroom (every connected camera must report remaining recording duration to pass)
        let minStorageSeconds = input.minimumStorageMinutes * 60
        let criticalStorage = connectedCameras.filter { isStorageCritical($0) }
        let lowStorage = connectedCameras.filter { !isStorageCritical($0) && isStorageLow($0, minSeconds: minStorageSeconds) }
        let unestimatedStorage = connectedCameras.filter { !isStorageCritical($0) && $0.recordRemainingSeconds == nil }
        if connectedCameras.isEmpty {
            automated.append(
                PreShowCheckItem(
                    id: "cameras-storage",
                    title: "Card Storage",
                    detail: "Connect cameras to verify remaining recording capacity.",
                    status: .warning
                )
            )
        } else if !criticalStorage.isEmpty {
            let names = criticalStorage.map { formatStorageTag($0) }.joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-storage",
                    title: "Card Storage",
                    detail: "Critically low storage (<15m or <2 GB): \(names)",
                    status: .notReady
                )
            )
        } else if !lowStorage.isEmpty {
            let names = lowStorage.map { formatStorageTag($0) }.joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-storage",
                    title: "Card Storage",
                    detail: "Under \(input.minimumStorageMinutes)m remaining: \(names)",
                    status: .warning
                )
            )
        } else if !unestimatedStorage.isEmpty {
            let names = unestimatedStorage.map { formatStorageTag($0) }.joined(separator: ", ")
            automated.append(
                PreShowCheckItem(
                    id: "cameras-storage",
                    title: "Card Storage",
                    detail: "Remaining recording duration unavailable on: \(names)",
                    status: .warning
                )
            )
        } else {
            let minRemainingMin = connectedCameras.compactMap(\.recordRemainingSeconds).min().map { $0 / 60 } ?? 0
            automated.append(
                PreShowCheckItem(
                    id: "cameras-storage",
                    title: "Card Storage",
                    detail: "All connected cards have at least \(minRemainingMin) min recording capacity.",
                    status: .ready
                )
            )
        }

        // 6. Frame Rate Alignment (also flags connected cameras whose FPS telemetry is missing)
        automated.append(evaluateFrameRateItem(audit: input.frameRateAudit, cameras: input.cameras))

        // 7. Action 6 Voice Control Pre-Show Safety (separate from LED/beep stealth; shown when Action 6 is in kit)
        if let voiceControlItem = evaluateAction6VoiceControlItem(cameras: input.cameras) {
            automated.append(voiceControlItem)
        }

        // 8. Operator Manual Physical Checks
        let manual: [PreShowCheckItem] = PreShowManualCheck.allCases.map { check in
            let confirmed = input.confirmedManualChecks.contains(check)
            return PreShowCheckItem(
                id: "manual-\(check.rawValue)",
                title: check.title,
                detail: confirmed ? "Confirmed by operator." : check.guidance,
                status: confirmed ? .ready : .warning,
                manualCheck: check
            )
        }

        // Per-camera readiness breakdown
        let cameraStatuses: [PreShowCameraReadiness] = input.cameras.map { cam in
            evaluateCamera(
                cam,
                frameRateAudit: input.frameRateAudit,
                minStorageSeconds: minStorageSeconds
            )
        }

        let allStatuses = (automated + manual).map(\.status) + cameraStatuses.map(\.status)
        let overall = allStatuses.max() ?? .warning

        return PreShowChecklistReport(
            overallStatus: overall,
            automatedItems: automated,
            manualItems: manual,
            cameraStatuses: cameraStatuses
        )
    }

    /// Convenience adapter evaluating the live `@MainActor` `StageControllerStore`.
    @MainActor
    public static func evaluate(
        store: StageControllerStore,
        confirmedManualChecks: Set<PreShowManualCheck>,
        minimumStorageMinutes: Int = 60
    ) -> PreShowChecklistReport {
        let prefs = store.kit.preferences
        let snapshots = store.orderedSessions.map { session in
            PreShowCameraSnapshot(
                cameraID: session.cameraID,
                nickname: session.camera.nickname,
                modelName: session.camera.modelName,
                isConnected: session.linkStatus.isConnected,
                isHardwareVerified: session.camera.isHardwareVerified,
                batteryPercent: session.telemetry.batteryPercent,
                isCharging: session.telemetry.isCharging,
                batteryAlertLevel: session.telemetry.batteryAlertLevel(preferences: prefs),
                recordRemainingSeconds: session.telemetry.recordRemainingSeconds,
                storageFreeMB: session.telemetry.storageFreeMB,
                frameRate: session.telemetry.frameRate,
                allowMixedFrameRateOverride: session.camera.allowMixedFrameRateOverride,
                hasFirmwareDrifted: store.hasFirmwareChangedSinceTest(for: session),
                lastKnownHost: session.camera.lastKnownHost,
                supportsVoiceControlKillSwitch: session.voiceControlCapability.isSupported,
                voiceControlState: session.voiceControlState
            )
        }
        let input = PreShowChecklistInput(
            showWiFiSSID: store.kit.showNetworkSSID,
            localStationIP: store.localStationIP,
            cameras: snapshots,
            frameRateAudit: store.frameRateAudit,
            confirmedManualChecks: confirmedManualChecks,
            minimumStorageMinutes: minimumStorageMinutes
        )
        return evaluate(input)
    }

    /// Detects when the iPad's active Wi-Fi `/24` IPv4 subnet differs from all saved cameras'
    /// last-known show subnet while no camera is connected yet. Clears automatically on connect.
    public static func subnetMismatchWarning(
        localStationIP: String?,
        cameras: [PreShowCameraSnapshot],
        showSSID: String
    ) -> String? {
        guard let rawIP = localStationIP?.trimmingCharacters(in: .whitespacesAndNewlines),
              let localPrefix = ipv4Slash24Prefix(rawIP)
        else { return nil }
        if cameras.contains(where: \.isConnected) { return nil }

        var prefixCounts: [String: Int] = [:]
        for cam in cameras {
            if let host = cam.lastKnownHost, let prefix = ipv4Slash24Prefix(host) {
                prefixCounts[prefix, default: 0] += 1
            }
        }
        guard !prefixCounts.isEmpty, prefixCounts[localPrefix] == nil else { return nil }
        let expectedPrefix = prefixCounts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }?.key ?? ""
        let targetName = showSSID.isEmpty ? "your show Wi-Fi" : showSSID
        return "iPad is on \(rawIP), while cameras last connected on \(expectedPrefix).x. Check iPad Settings > Wi-Fi and join \(targetName)."
    }

    private static func ipv4Slash24Prefix(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0 >= "0" && $0 <= "9" })
            else { return nil }
            if part.count > 1, part.first == "0" { return nil }
            guard let num = Int(part), (0...255).contains(num) else { return nil }
            octets.append(num)
        }
        guard octets[0] > 0 && octets[0] < 224 && octets[0] != 127 else { return nil }
        return "\(octets[0]).\(octets[1]).\(octets[2])"
    }

    private static func hasValidFPS(_ fps: Double?) -> Bool {
        guard let fps else { return false }
        return fps.isFinite && fps > 0 && fps < 1000
    }

    private static func evaluateFrameRateItem(
        audit: FrameRateAudit,
        cameras: [PreShowCameraSnapshot]
    ) -> PreShowCheckItem {
        let totalCameras = cameras.count
        let missingFPSNames = cameras
            .filter { $0.isConnected && !hasValidFPS($0.frameRate) }
            .map(\.nickname)
        let missingSuffix = missingFPSNames.isEmpty
            ? ""
            : " — FPS unknown on: \(missingFPSNames.joined(separator: ", "))"

        switch audit.status {
        case .aligned(let fps):
            if !missingFPSNames.isEmpty {
                return PreShowCheckItem(
                    id: "frame-rates",
                    title: "Frame Rate Alignment",
                    detail: "Reporting cameras aligned at \(FrameRateAudit.formatFPS(fps))\(missingSuffix)",
                    status: .warning
                )
            }
            return PreShowCheckItem(
                id: "frame-rates",
                title: "Frame Rate Alignment",
                detail: "All reporting cameras aligned at \(FrameRateAudit.formatFPS(fps)).",
                status: .ready
            )
        case .overridden:
            if !missingFPSNames.isEmpty {
                return PreShowCheckItem(
                    id: "frame-rates",
                    title: "Frame Rate Alignment",
                    detail: "Mixed frame rates allowed (\(audit.breakdownSummary))\(missingSuffix)",
                    status: .warning
                )
            }
            return PreShowCheckItem(
                id: "frame-rates",
                title: "Frame Rate Alignment",
                detail: "Mixed frame rates intentionally allowed (\(audit.breakdownSummary)).",
                status: .ready
            )
        case .harmonicMultiple(let baseFPS):
            return PreShowCheckItem(
                id: "frame-rates",
                title: "Frame Rate Alignment",
                detail: "\(audit.harmonicBadgeLabel) (base \(FrameRateAudit.formatFPS(baseFPS))) — \(audit.breakdownSummary)\(missingSuffix)",
                status: .warning
            )
        case .mismatch:
            return PreShowCheckItem(
                id: "frame-rates",
                title: "Frame Rate Alignment",
                detail: "Mismatch: \(audit.breakdownSummary)\(missingSuffix)",
                status: .notReady
            )
        case .insufficientData:
            if totalCameras == 1, let single = audit.entries.first, missingFPSNames.isEmpty {
                return PreShowCheckItem(
                    id: "frame-rates",
                    title: "Frame Rate Alignment",
                    detail: "Single camera reporting \(single.formattedFPS).",
                    status: .ready
                )
            }
            return PreShowCheckItem(
                id: "frame-rates",
                title: "Frame Rate Alignment",
                detail: totalCameras == 0
                    ? "Add cameras to verify frame-rate alignment."
                    : (missingFPSNames.isEmpty
                        ? "Waiting for frame-rate telemetry from connected cameras."
                        : "Waiting for frame-rate telemetry from: \(missingFPSNames.joined(separator: ", "))."),
                status: .warning
            )
        }
    }

    private static func evaluateCamera(
        _ cam: PreShowCameraSnapshot,
        frameRateAudit: FrameRateAudit,
        minStorageSeconds: Int
    ) -> PreShowCameraReadiness {
        var issues: [String] = []
        var status: PreShowCheckStatus = .ready

        func escalate(_ next: PreShowCheckStatus, _ message: String) {
            if next > status { status = next }
            issues.append(message)
        }

        if !cam.isConnected {
            escalate(.notReady, "Offline")
        } else {
            switch cam.batteryAlertLevel {
            case .critical:
                escalate(.notReady, formatBatteryIssue(cam, label: "Critical battery"))
            case .warning:
                escalate(.warning, formatBatteryIssue(cam, label: "Low battery"))
            case .normal:
                if cam.batteryPercent == nil && cam.isCharging != true {
                    escalate(.warning, "Battery unknown")
                }
            }

            if isStorageCritical(cam) {
                escalate(.notReady, "Critical storage (\(formatStorageValue(cam)))")
            } else if isStorageLow(cam, minSeconds: minStorageSeconds) {
                escalate(.warning, "Low storage (\(formatStorageValue(cam)))")
            } else if cam.recordRemainingSeconds == nil {
                if cam.storageFreeMB != nil {
                    escalate(.warning, "Duration unknown (\(formatStorageValue(cam)))")
                } else {
                    escalate(.warning, "Storage unknown")
                }
            }

            if !hasValidFPS(cam.frameRate) {
                escalate(.warning, "Frame rate unknown")
            } else if case .mismatch = frameRateAudit.status,
                      !cam.allowMixedFrameRateOverride,
                      let fps = cam.frameRate
            {
                escalate(.notReady, "FPS mismatch (\(FrameRateAudit.formatFPS(fps)))")
            }

            if cam.supportsVoiceControlKillSwitch {
                switch cam.voiceControlState {
                case .on:
                    escalate(.notReady, "Voice Control ON ('Stop Recording'/'Shut Down' risk)")
                case nil:
                    escalate(.warning, "Voice Control unverified")
                case .off:
                    break
                }
            }
        }

        if !cam.isHardwareVerified {
            escalate(.warning, "Not hardware-verified")
        }
        if cam.hasFirmwareDrifted {
            escalate(.warning, "Firmware changed since test")
        }

        return PreShowCameraReadiness(
            cameraID: cam.cameraID,
            nickname: cam.nickname,
            modelName: cam.modelName,
            status: status,
            issues: issues
        )
    }

    private static func evaluateAction6VoiceControlItem(
        cameras: [PreShowCameraSnapshot]
    ) -> PreShowCheckItem? {
        let action6Cameras = cameras.filter(\.supportsVoiceControlKillSwitch)
        guard !action6Cameras.isEmpty else { return nil }

        let connected = action6Cameras.filter(\.isConnected)
        let offline = action6Cameras.filter { !$0.isConnected }

        if connected.isEmpty {
            return PreShowCheckItem(
                id: "action6-voice-control",
                title: "Action 6 Voice Control Safety",
                detail: "Connect Action 6 to verify Voice Control is Off (prevents 'Stop Recording'/'Shut Down' voice triggers).",
                status: .warning
            )
        }

        let enabled = connected.filter { $0.voiceControlState == .on }
        if !enabled.isEmpty {
            let names = enabled.map(\.nickname).joined(separator: ", ")
            return PreShowCheckItem(
                id: "action6-voice-control",
                title: "Action 6 Voice Control Safety",
                detail: "Voice Control ON on \(names) — disable before show to prevent 'Stop Recording'/'Shut Down' voice triggers.",
                status: .notReady
            )
        }

        let unverified = connected.filter { $0.voiceControlState == nil }
        if !unverified.isEmpty {
            let names = unverified.map(\.nickname).joined(separator: ", ")
            return PreShowCheckItem(
                id: "action6-voice-control",
                title: "Action 6 Voice Control Safety",
                detail: "Voice Control unverified on \(names) — check or disable before show (prevents 'Stop Recording'/'Shut Down' voice triggers).",
                status: .warning
            )
        }

        if !offline.isEmpty {
            let offlineNames = offline.map(\.nickname).joined(separator: ", ")
            return PreShowCheckItem(
                id: "action6-voice-control",
                title: "Action 6 Voice Control Safety",
                detail: "Connected Action 6 verified Off; offline: \(offlineNames).",
                status: .warning
            )
        }

        let count = action6Cameras.count
        return PreShowCheckItem(
            id: "action6-voice-control",
            title: "Action 6 Voice Control Safety",
            detail: "Verified Off on all \(count) Action 6 camera\(count == 1 ? "" : "s") (prevents 'Stop Recording'/'Shut Down' voice triggers).",
            status: .ready
        )
    }

    private static func isStorageCritical(_ cam: PreShowCameraSnapshot) -> Bool {
        if let sec = cam.recordRemainingSeconds, sec < criticalStorageSeconds {
            return true
        }
        if let mb = cam.storageFreeMB, mb < criticalStorageMB {
            return true
        }
        return false
    }

    private static func isStorageLow(_ cam: PreShowCameraSnapshot, minSeconds: Int) -> Bool {
        if let sec = cam.recordRemainingSeconds, sec < minSeconds {
            return true
        }
        return false
    }

    private static func formatBatteryTag(_ cam: PreShowCameraSnapshot) -> String {
        if let pct = cam.batteryPercent {
            return "\(cam.nickname) (\(pct)%)"
        }
        return cam.nickname
    }

    private static func formatBatteryIssue(_ cam: PreShowCameraSnapshot, label: String) -> String {
        if let pct = cam.batteryPercent {
            return "\(label) (\(pct)%)"
        }
        return label
    }

    private static func formatStorageTag(_ cam: PreShowCameraSnapshot) -> String {
        "\(cam.nickname) (\(formatStorageValue(cam)))"
    }

    private static func formatStorageValue(_ cam: PreShowCameraSnapshot) -> String {
        if let sec = cam.recordRemainingSeconds {
            return "\(max(0, sec / 60))m left"
        }
        if let mb = cam.storageFreeMB {
            if mb >= 1_024 {
                return String(format: "%.1f GB free", Double(mb) / 1_024.0)
            }
            return "\(mb) MB free"
        }
        return "unknown"
    }
}
