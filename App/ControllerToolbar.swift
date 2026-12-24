import StageCamKit
import SwiftUI

extension ControllerView {
    @ToolbarContentBuilder
    var controllerToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Button {
                    activeSheet = .showNetwork
                } label: {
                    Label("Show Wi-Fi (\(displayNetworkName))", systemImage: "wifi")
                }

                Button {
                    activeSheet = .bringToCurrentWiFi
                } label: {
                    Label("Bring All Cameras to Current Wi-Fi", systemImage: "wifi.circle.fill")
                }

                Button {
                    activeSheet = .directSoftAP
                } label: {
                    Label(
                        store.directSoftAP.isDirectModeActive
                            ? "Direct Camera Wi-Fi (Active)"
                            : "Direct Camera Wi-Fi (SoftAP)",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                }

                if store.directSoftAP.isDirectModeActive {
                    Divider()
                    Button(role: .destructive) {
                        Task { await store.directSoftAP.disconnectDirectSoftAP() }
                    } label: {
                        Label("Disconnect Direct Wi-Fi", systemImage: "wifi.slash")
                    }
                }
            } label: {
                Label(
                    store.directSoftAP.activeSession?.cameraName ?? displayNetworkName,
                    systemImage: store.directSoftAP.isDirectModeActive
                        ? "antenna.radiowaves.left.and.right"
                        : (store.localStationIP != nil ? "wifi" : "wifi.slash")
                )
                .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Wi-Fi and Direct Camera SoftAP options")
        }

        if isCompactWidth {
            ToolbarItem(placement: .principal) {
                woodstockModePillButton
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    activeSheet = .addCamera
                } label: {
                    Label("Add Camera", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add Camera")
            }
        } else {
            ToolbarSpacer(.fixed, placement: .topBarLeading)

            ToolbarItem(placement: .topBarLeading) {
                controlsWoodstockSegmentedSwitcher
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        activeSheet = .preShowChecklist
                    } label: {
                        Label("Pre-Show Checklist & LTC", systemImage: "checklist")
                    }

                    Button {
                        activeSheet = .venueSoundCheck
                    } label: {
                        Label("Sound Check & Audio Presets", systemImage: "waveform.and.mic")
                    }

                    Button {
                        activeSheet = .stagePlot
                    } label: {
                        Label("Stage Plot & Auto-Aim", systemImage: "viewfinder.circle")
                    }

                    Divider()

                    Menu {
                        ForEach(store.kit.presets) { preset in
                            Button {
                                Task { _ = await store.applyPresetToAllIdle(preset) }
                            } label: {
                                Text("\(preset.name) (\(preset.summary))")
                            }
                        }
                    } label: {
                        Label("Pre-Roll Presets", systemImage: "slider.horizontal.3")
                    }
                    .disabled(store.allOrderedSessions.isEmpty || store.isGroupCommandInFlight)

                    Button {
                        Task { _ = await store.applyAuditoriumStealthMode() }
                    } label: {
                        Label("Auditorium Stealth Mode", systemImage: "moon.fill")
                    }
                    .disabled(store.orderedSessions.isEmpty || store.isApplyingStealthMode || store.isGroupCommandInFlight)

                    Button {
                        activeSheet = .liveDirector
                    } label: {
                        Label("Timecode Jam & Director", systemImage: "clock.arrow.2.circlepath")
                    }
                    .disabled(store.orderedSessions.isEmpty)

                    Button {
                        activeSheet = .mediaOffload
                    } label: {
                        Label("Wireless Clips & Offload", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads)
                } label: {
                    Label("Show Tools", systemImage: "slider.horizontal.3")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Show tools: pre-show checklist, presets, stealth, director, and clips")

                Button {
                    showingActivityLogPage = true
                } label: {
                    ActivityLogBadgeIcon(unreadCount: store.notifications.unreadAlertCount)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(activityLogAccessibilityLabel)

                Button {
                    activeSheet = .preferences
                } label: {
                    Label("Preferences", systemImage: "gearshape")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Preferences")
            }

            ToolbarSpacer(.fixed, placement: .topBarTrailing)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    activeSheet = .addCamera
                } label: {
                    Label("Add Camera", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add Camera")
            }
        }
    }

    /// Unmistakable segmented Controls | Woodstock mode switcher for regular-width iPad bars.
    private var controlsWoodstockSegmentedSwitcher: some View {
        HStack(spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.below.rectangle")
                    .font(.caption.weight(.semibold))
                Text("Controls")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.16), in: Capsule())
            .consoleAccessibleHitTarget()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Controls view, active")
            .accessibilityAddTraits(.isSelected)

            Button {
                showingWoodstockMosaic = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x2.fill")
                        .font(.caption.weight(.semibold))
                    WoodstockWordmarkView(
                        fontSize: 11.5,
                        isActive: !store.allOrderedSessions.isEmpty,
                        isDimmed: isDimmed
                    )
                }
                .foregroundStyle(store.allOrderedSessions.isEmpty ? Color.white.opacity(0.32) : Color.white.opacity(0.86))
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(store.allOrderedSessions.isEmpty)
            .accessibilityLabel("Open pure-video Woodstock mosaic")
        }
        .padding(3)
        .frame(minHeight: 44)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Compact labeled Woodstock pill button for iPhone widths so the mode action never truncates.
    private var woodstockModePillButton: some View {
        Button {
            showingWoodstockMosaic = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.split.2x2.fill")
                    .font(.caption.weight(.semibold))
                WoodstockWordmarkView(
                    fontSize: 11.5,
                    isActive: !store.allOrderedSessions.isEmpty,
                    isDimmed: isDimmed
                )
            }
            .foregroundStyle(store.allOrderedSessions.isEmpty ? Color.white.opacity(0.35) : .white)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.12), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
            )
            .consoleAccessibleHitTarget()
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        .disabled(store.allOrderedSessions.isEmpty)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Open pure-video Woodstock mosaic")
    }

    /// Compact-width secondary bar keeping Presets, Stealth, Director, Clips, Preferences, and About
    /// cleanly separated with >= 44 pt hit targets and zero navigation-bar truncation on iPhone widths.
    var compactUtilityBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                Menu {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            Task { _ = await store.applyPresetToAllIdle(preset) }
                        } label: {
                            Text("\(preset.name) (\(preset.summary))")
                        }
                    }
                } label: {
                    compactUtilityChip(title: "Presets", systemImage: "slider.horizontal.3")
                }
                .disabled(store.allOrderedSessions.isEmpty || store.isGroupCommandInFlight)
                .accessibilityLabel("Apply pre-roll camera preset")

                Button {
                    Task { _ = await store.applyAuditoriumStealthMode() }
                } label: {
                    compactUtilityChip(title: "Stealth", systemImage: "moon.fill")
                }
                .buttonStyle(.plain)
                .disabled(store.orderedSessions.isEmpty || store.isApplyingStealthMode || store.isGroupCommandInFlight)
                .opacity(store.orderedSessions.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Apply Auditorium Stealth Mode to all idle DJI cameras")

                Button {
                    activeSheet = .liveDirector
                } label: {
                    compactUtilityChip(title: "Director", systemImage: "clock.arrow.2.circlepath")
                }
                .buttonStyle(.plain)
                .disabled(store.orderedSessions.isEmpty)
                .opacity(store.orderedSessions.isEmpty ? 0.45 : 1)
                .accessibilityLabel("Open Pre-Roll Timecode Jam and Live Director")

                Button {
                    activeSheet = .mediaOffload
                } label: {
                    compactUtilityChip(title: "Clips", systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(.plain)
                .disabled(store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads)
                .opacity((store.mediaOffloadSessions.isEmpty && !store.hasCompletedMediaDownloads) ? 0.45 : 1)
                .accessibilityLabel("Wireless clip and proxy offload")

                Button {
                    activeSheet = .preShowChecklist
                } label: {
                    compactUtilityChip(title: "Pre-Show", systemImage: "checklist")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Pre-Show Checklist and LTC sync")

                Button {
                    activeSheet = .venueSoundCheck
                } label: {
                    compactUtilityChip(title: "Audio", systemImage: "waveform.and.mic")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Sound Check and Venue Audio Presets")

                Button {
                    activeSheet = .stagePlot
                } label: {
                    compactUtilityChip(title: "Stage Plot", systemImage: "viewfinder.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Stage Plot with live FOV cones and Gimbal Auto-Aim")

                Button {
                    showingActivityLogPage = true
                } label: {
                    compactActivityLogChip
                }
                .buttonStyle(.plain)
                .accessibilityLabel(activityLogAccessibilityLabel)

                Button {
                    activeSheet = .preferences
                } label: {
                    compactUtilityChip(title: "Prefs", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preferences")
            }
        }
        .scrollIndicators(.hidden)
    }

    private var activityLogAccessibilityLabel: String {
        let unread = store.notifications.unreadAlertCount
        if unread > 0 {
            return String(AttributedString(localized: "Activity Log, ^[\(unread) unread warning](inflect: true)").characters)
        }
        return String(localized: "Activity Log")
    }

    private var compactActivityLogChip: some View {
        let unread = store.notifications.unreadAlertCount
        return HStack(spacing: 4) {
            Image(systemName: "list.bullet.rectangle")
                .font(.caption2.weight(.semibold))
            Text("Log")
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
            if unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)")
                    .consoleMicroBadgeFont(.bold, monospacedDigits: true)
                    .consoleSingleLinePill()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange, in: Capsule())
            }
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(unread > 0 ? Color.orange.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
    }

    private func compactUtilityChip(title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.highlight)
    }
}

/// Isolated top status bar observing network, coarse recording/online counts, and FPS audit
/// without invalidating `ControllerView.body` or the camera grid.
struct ControllerTopBarView: View {
    let store: StageControllerStore
    let displayNetworkName: String
    let isCompactWidth: Bool
    let isDimmed: Bool
    let onOpenCameraFromAlert: (UUID) -> Void
    let onRequestResetMixedFPSOverride: () -> Void

    private var recordingCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    private var connectedCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.isConnected }.count
    }

    var body: some View {
        let subnetAudit = store.showSubnetAudit
        let wifiGoodColor: Color = isDimmed ? Color(red: 0.28, green: 0.52, blue: 0.32) : .green
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    networkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                    Spacer(minLength: 6)
                    HStack(spacing: 8) {
                        statusItems
                        recordingBadge
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        networkCluster(subnetAudit: subnetAudit, wifiGoodColor: wifiGoodColor)
                        Spacer(minLength: 4)
                        recordingBadge
                            .layoutPriority(1)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            statusItems
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if isCompactWidth {
                CameraAlertObserver(
                    store: store,
                    mode: .compactTopBarChipsRow,
                    isCompactWidth: true,
                    isDimmed: isDimmed,
                    onOpenCamera: onOpenCameraFromAlert
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(Color(white: isDimmed ? 0.05 : 0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private func networkCluster(
        subnetAudit: ShowSubnetAudit,
        wifiGoodColor: Color
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: store.localStationIP == nil ? "wifi.slash" : (subnetAudit.isMismatch ? "wifi.exclamationmark" : "wifi"))
                .foregroundStyle(store.localStationIP != nil && !subnetAudit.isMismatch ? wifiGoodColor : .orange)
            Text(displayNetworkName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isDimmed ? .secondary : .primary)
                .consoleTailTruncatingLabel()
            if let ip = store.localStationIP {
                if !isDimmed || subnetAudit.isMismatch {
                    Text(ip)
                        .font(.caption2.monospaced().monospacedDigit())
                        .foregroundStyle(subnetAudit.isMismatch ? .orange : .secondary)
                        .consoleTailTruncatingLabel()
                }
                if subnetAudit.isMismatch {
                    Text("Wrong Wi-Fi?")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                        .consoleSingleLinePill()
                }
            } else {
                Text("Not joined")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .consoleSingleLinePill()
            }
        }
    }

    @ViewBuilder
    private var statusItems: some View {
        if store.disconnectedCount > 0 || store.isConnectingAll {
            Button {
                Task { await store.connectAllOffline() }
            } label: {
                Group {
                    if store.isConnectingAll {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                            Text("Connecting…")
                                .font(.caption2.weight(.semibold))
                                .consoleSingleLinePill()
                        }
                    } else {
                        Label("Connect All (\(store.disconnectedCount))", systemImage: "bolt.horizontal.fill")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .consoleSingleLinePill()
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : ConsolePalette.steelInteractive,
                    in: Capsule()
                )
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(store.isConnectingAll || store.commissioningStatus != nil)
            .accessibilityLabel("Connect all \(store.disconnectedCount) offline cameras")
        }
        if !isCompactWidth {
            CameraAlertObserver(
                store: store,
                mode: .topBarChips,
                isCompactWidth: false,
                isDimmed: isDimmed,
                onOpenCamera: onOpenCameraFromAlert
            )
        }
        let audit = store.frameRateAudit
        if audit.isWarning {
            Label("FPS Mismatch", systemImage: "film.stack")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
                .consoleSingleLinePill()
        } else if !isDimmed && audit.isInfoNotice {
            Label(audit.harmonicBadgeLabel, systemImage: "film.stack")
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        } else if !isDimmed && audit.isOverrideActive {
            Button(action: onRequestResetMixedFPSOverride) {
                Label("Mixed FPS (Override)", systemImage: "film.stack")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .accessibilityLabel("Mixed frame rate override active. Tap to reset override.")
        }
        let totalCount = store.roster.controlsSessions.count
        if !isDimmed || connectedCount < totalCount {
            Label("\(connectedCount)/\(totalCount) online", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    @ViewBuilder
    private var recordingBadge: some View {
        if recordingCount > 0 {
            Label("\(recordingCount) REC", systemImage: "record.circle.fill")
                .font(.caption.weight(.bold).monospacedDigit())
                .contentTransition(.numericText(value: Double(recordingCount)))
                .foregroundStyle(isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge)
                .consoleSingleLinePill()
        }
    }
}

/// Isolated global Start All / Stop All + Cue Pad bar computing `groupEligibility` once per
/// structural change without invalidating `ControllerView.body`.
