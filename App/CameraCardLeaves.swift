import StageCamKit
import SwiftUI

struct CameraNicknameLabel: View {
    let presentation: CameraPresentationState
    let isDimmed: Bool

    var body: some View {
        let status = presentation.rosterStatus
        let isChargingConnected = status.isConnected && presentation.battery.isCharging == true
        Text(status.nickname)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isDimmed ? Color(white: 0.78) : .primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityLabel(
                isChargingConnected
                    ? "\(status.nickname), charging"
                    : status.nickname
            )
    }
}

/// Isolated Phone Camera Node battery, storage, thermal, and OS readout leaf.
struct PhoneBatteryStorageStripView: View {
    let session: PhoneCameraSession
    let preferences: ControllerPreferences
    let showBatteryAndStorage: Bool
    let showFirmwareBadge: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                metrics
                Spacer(minLength: 4)
                osVersion
            }
            VStack(alignment: .leading, spacing: 3) {
                metrics
                osVersion
            }
        }
    }

    @ViewBuilder
    private var metrics: some View {
        let battery = session.presentation.battery
        let storage = session.presentation.storage
        HStack(spacing: 8) {
            if showBatteryAndStorage {
                BatteryPill(
                    battery: battery,
                    preferences: preferences,
                    includeVoltageAndETA: false,
                    showLowBadge: true,
                    font: .caption.monospacedDigit()
                )
                StoragePill(
                    storage: storage,
                    font: .caption.monospacedDigit(),
                    showUsedBar: true
                )
            }
            if let thermal = session.thermalState, thermal >= .serious {
                Label(thermal == .critical ? "Hot" : "Warm", systemImage: "thermometer.high")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(thermal == .critical ? .red : .orange)
                    .consoleSingleLinePill()
            }
        }
    }

    @ViewBuilder
    private var osVersion: some View {
        if showFirmwareBadge, let os = session.presentation.rosterStatus.firmware {
            Text(os)
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolated DJI battery, ETA, and storage strip observing ONLY `presentation.battery` and
/// `presentation.storage` so power/storage updates never invalidate the parent camera tile.
struct DJIBatteryStorageStripView: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                BatteryPill(
                    battery: presentation.battery,
                    preferences: preferences,
                    includeVoltageAndETA: true,
                    showLowBadge: true,
                    font: .caption2.monospacedDigit()
                )
                .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 6)
                StoragePill(
                    storage: presentation.storage,
                    font: .caption2.monospacedDigit(),
                    showUsedBar: true
                )
                .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 3) {
                BatteryPill(
                    battery: presentation.battery,
                    preferences: preferences,
                    includeVoltageAndETA: true,
                    showLowBadge: true,
                    font: .caption2.monospacedDigit()
                )
                StoragePill(
                    storage: presentation.storage,
                    font: .caption2.monospacedDigit(),
                    showUsedBar: true
                )
            }
        }
    }
}

/// Isolates high-frequency phone timecode observation so 30 fps timecode updates never re-evaluate
/// `WoodstockPhoneCameraTile` on A12 iPads.
struct PhoneTimecodeBadge: View {
    let session: PhoneCameraSession

    var body: some View {
        if let tc = session.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolates high-frequency timecode observation to this tiny view so 30 fps timecode changes
/// never re-evaluate the rest of `WoodstockCameraTile` on the A12 iPad mini 5.
struct TimecodeBadge: View {
    let session: DJIStationSession

    var body: some View {
        if let tc = session.timecode {
            Text(tc)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

/// Isolates 10–30 Hz stereo audio level observation so meter updates never invalidate parent tiles.
struct AudioMeterBar: View {
    let session: DJIStationSession
    var dimmed: Bool = false

    private func normalizedLevel(_ dbfs: Double) -> CGFloat {
        guard dbfs.isFinite else { return 0 }
        // Map -60 dBFS...0 dBFS into 0.0...1.0
        let clamped = min(max(dbfs, -60.0), 0.0)
        return CGFloat((clamped + 60.0) / 60.0)
    }

    private func barColor(_ dbfs: Double) -> Color {
        if dbfs >= -3.0 { return .red }
        if dbfs >= -12.0 { return .orange }
        return .green.opacity(0.85)
    }

    @State private var throttledA11yLabel = "Audio meter silent"
    @State private var lastA11yUpdate: Date?
    @State private var lastA11yClipping = false
    @State private var trailingA11yTask: Task<Void, Never>?

    private func peakSummary(from levels: AudioChannelLevel) -> (peak: Double?, isClipping: Bool) {
        let candidates = [levels.leftPeakDBFS, levels.rightPeakDBFS, levels.leftDBFS, levels.rightDBFS]
            .compactMap { $0 }
            .filter(\.isFinite)
        let peak = candidates.max()
        let isClipping = (peak ?? -.infinity) >= -1.0
        return (peak, isClipping)
    }

    var body: some View {
        if let levels = session.audioLevels,
            levels.leftDBFS != nil || levels.rightDBFS != nil
        {
            let summary = peakSummary(from: levels)
            VStack(spacing: 2) {
                if let left = levels.leftDBFS {
                    meterChannel(label: "L", dbfs: left, peakDBFS: levels.leftPeakDBFS)
                }
                if let right = levels.rightDBFS {
                    meterChannel(label: "R", dbfs: right, peakDBFS: levels.rightPeakDBFS)
                }
            }
            .opacity(dimmed ? 0.45 : 1.0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio meter")
            .accessibilityValue(throttledA11yLabel)
            .onAppear {
                trailingA11yTask?.cancel()
                trailingA11yTask = nil
                throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                    peakDBFS: summary.peak,
                    isClipping: summary.isClipping
                )
                lastA11yUpdate = Date()
                lastA11yClipping = summary.isClipping
            }
            .onChange(of: levels) { _, nextLevels in
                let next = peakSummary(from: nextLevels)
                let now = Date()
                let minInterval: TimeInterval = 0.75
                if AudioMeterAccessibilityFormatter.shouldAnnounceUpdate(
                    previousTimestamp: lastA11yUpdate,
                    now: now,
                    wasClipping: lastA11yClipping,
                    isClipping: next.isClipping,
                    minInterval: minInterval
                ) {
                    trailingA11yTask?.cancel()
                    trailingA11yTask = nil
                    throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                        peakDBFS: next.peak,
                        isClipping: next.isClipping
                    )
                    lastA11yUpdate = now
                    lastA11yClipping = next.isClipping
                } else {
                    let elapsed = lastA11yUpdate.map { now.timeIntervalSince($0) } ?? 0
                    let remaining = max(0.05, minInterval - elapsed)
                    trailingA11yTask?.cancel()
                    trailingA11yTask = Task {
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            throttledA11yLabel = AudioMeterAccessibilityFormatter.label(
                                peakDBFS: next.peak,
                                isClipping: next.isClipping
                            )
                            lastA11yUpdate = Date()
                            lastA11yClipping = next.isClipping
                            trailingA11yTask = nil
                        }
                    }
                }
            }
            .onDisappear {
                trailingA11yTask?.cancel()
                trailingA11yTask = nil
            }
        }
    }

    private func meterChannel(label: String, dbfs: Double, peakDBFS: Double?) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .consoleMicroBadgeFont(.bold, design: .monospaced)
                .foregroundStyle(.secondary)
                .frame(width: 10, alignment: .leading)
            GeometryReader { geo in
                let width = geo.size.width
                let levelWidth = max(2, width * normalizedLevel(dbfs))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(barColor(dbfs))
                        .frame(width: levelWidth)
                    if let peakDBFS, peakDBFS.isFinite, peakDBFS > -59.5 {
                        let peakX = min(max(0, width * normalizedLevel(peakDBFS) - 2), max(0, width - 2))
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(barColor(peakDBFS))
                            .frame(width: 2, height: 5)
                            .offset(x: peakX)
                    }
                }
            }
            .frame(height: 5)
        }
    }
}

struct CameraBrandBadge: View {
    let family: CameraFamily
    let modelName: String
    var dimmed: Bool = false

    private enum FormFactor {
        case pocketGimbal
        case actionBox
        case nanoPill
        case spherical360
        case phone
        case audioRecorder
    }

    private var formFactor: FormFactor {
        let lower = modelName.lowercased()
        switch family {
        case .djiStation, .djiBluetooth:
            if lower.contains("action") { return .actionBox }
            if lower.contains("nano") { return .nanoPill }
            return .pocketGimbal
        case .insta360GPSRemote, .insta360Bluetooth:
            return .spherical360
        case .insta360Luna:
            return .pocketGimbal
        case .iPhoneCamera:
            return .phone
        case .zoomBTA1:
            return .audioRecorder
        }
    }

    var body: some View {
        let (label, tint): (String, Color) = switch family {
        case .djiStation, .djiBluetooth:
            ("DJI", .cyan)
        case .insta360GPSRemote, .insta360Bluetooth, .insta360Luna:
            ("360", .yellow)
        case .iPhoneCamera:
            ("iOS", .mint)
        case .zoomBTA1:
            ("ZOOM", .orange)
        }
        return VStack(spacing: 2) {
            CameraFormFactorGlyph(formFactor: formFactor)
                .frame(width: 16, height: 14)
            Text(label)
                .consoleMicroBadgeFont(.black, design: .rounded)
                .consoleSingleLinePill()
                .tracking(0.6)
        }
        .foregroundStyle(tint)
        .frame(width: 38, height: 38)
        .background(tint.opacity(dimmed ? 0.08 : 0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tint.opacity(dimmed ? 0.22 : 0.38), lineWidth: 1)
        )
        .opacity(dimmed ? 0.42 : 1.0)
        .accessibilityLabel("\(label) \(modelName)")
    }

    private struct CameraFormFactorGlyph: View {
        let formFactor: FormFactor

        var body: some View {
            switch formFactor {
            case .pocketGimbal:
                // Original miniature handheld gimbal camera silhouette (head + neck + grip).
                VStack(spacing: 1) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 2.5)
                            .strokeBorder(lineWidth: 1.4)
                            .frame(width: 10, height: 6)
                        Circle()
                            .frame(width: 3, height: 3)
                    }
                    RoundedRectangle(cornerRadius: 1.5)
                        .frame(width: 5, height: 6.5)
                }
            case .actionBox:
                // Original compact action-cam body silhouette with offset lens ring.
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 15, height: 11)
                    HStack(spacing: 2) {
                        Circle()
                            .strokeBorder(lineWidth: 1.4)
                            .frame(width: 6, height: 6)
                        RoundedRectangle(cornerRadius: 1)
                            .frame(width: 3.5, height: 4.5)
                    }
                }
            case .nanoPill:
                // Original compact thumb-camera pill silhouette with center lens.
                ZStack {
                    Capsule()
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 15, height: 9)
                    Circle()
                        .frame(width: 4, height: 4)
                }
            case .spherical360:
                // Original vertical dual-lens 360 camera silhouette.
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(lineWidth: 1.4)
                        .frame(width: 9, height: 14)
                    Circle()
                        .frame(width: 4, height: 4)
                        .offset(y: -2.5)
                }
            case .phone:
                Image(systemName: "iphone")
                    .font(.caption.weight(.semibold))
            case .audioRecorder:
                Image(systemName: "mic.fill")
                    .font(.caption.weight(.semibold))
            }
        }
    }
}

