import StageCamKit
import SwiftUI

/// Dedicated sheet for router-free Direct Camera Wi-Fi (SoftAP) mode.
/// Supports one-tap BLE Auto-Join (temporary `NEHotspotConfiguration` with `joinOnce = true`) and
/// manual Settings Wi-Fi detection (`192.168.2.1` DJI Osmo / `192.168.42.1` Insta360 Luna), feeding
/// directly into Wireless Clip Offload, Camera Inspector, and Live Preview without touching saved
/// `SHOW` network credentials.
struct DirectSoftAPSheet: View {
    let store: StageControllerStore
    var onOpenMediaOffload: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showingMediaOffload = false
    @State private var showingInspector = false
    @State private var showingLivePreview = false
    @State private var wireLogTarget: WireLogTarget?

    private var coordinator: DirectSoftAPCoordinator { store.directSoftAP }
    private var blockReason: DirectSoftAPBlockReason? { coordinator.entryBlockReason() }
    private var isBlocked: Bool { blockReason != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        recordingLockBanner
                        progressOrErrorBanner
                        activeSessionSection
                        bleAutoJoinSection
                        manualFallbackSection
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .navigationTitle("Direct Camera Wi-Fi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onDisappear {
                store.stopBLEScan()
            }
            .sheet(isPresented: $showingMediaOffload) {
                MediaOffloadView(
                    store: store,
                    initialCameraID: store.activeDirectDJISession?.cameraID
                )
            }
            .sheet(isPresented: $showingInspector) {
                if let directSession = store.activeDirectDJISession {
                    CameraInspectorView(store: store, session: directSession)
                }
            }
            .sheet(item: $wireLogTarget) { target in
                WireLogSheet(store: store, target: target)
            }
            .fullScreenCover(isPresented: $showingLivePreview) {
                if let directSession = store.activeDirectDJISession {
                    ExpandedCameraPreviewView(store: store, cameraID: directSession.cameraID)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Banners

    @ViewBuilder
    private var recordingLockBanner: some View {
        if let block = blockReason {
            banner(
                text: block.localizedDescription,
                icon: "record.circle.fill",
                tint: .red
            )
        }
    }

    @ViewBuilder
    private var progressOrErrorBanner: some View {
        if let refusal = coordinator.lastRefusalMessage, coordinator.state.isActive {
            VStack(alignment: .leading, spacing: 8) {
                banner(text: refusal, icon: "exclamationmark.triangle.fill", tint: .orange)
                HStack {
                    Spacer()
                    Button {
                        coordinator.clearError()
                    } label: {
                        Text("Dismiss")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        switch coordinator.state {
        case .joiningBLE(let cameraName):
            busyBanner(title: "Joining \(cameraName) Direct Wi-Fi…", detail: coordinator.statusDetail)
        case .detectingManualSoftAP:
            busyBanner(title: "Detecting Direct Camera Wi-Fi…", detail: coordinator.statusDetail)
        case .disconnecting:
            busyBanner(title: "Disconnecting Direct Wi-Fi…", detail: coordinator.statusDetail)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                banner(text: message, icon: "exclamationmark.triangle.fill", tint: .orange)
                HStack {
                    Spacer()
                    Button {
                        coordinator.clearError()
                    } label: {
                        Text("Dismiss")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                }
            }
        case .idle, .connected:
            EmptyView()
        }
    }

    // MARK: - Active Direct Session

    @ViewBuilder
    private var activeSessionSection: some View {
        if let session = coordinator.activeSession {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.cameraName)
                            .font(.headline)
                        Text("\(session.vendor.displayName) · \(session.gatewayHost) · \(session.joinPath.displayLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let ssid = session.joinPath.displaySSID {
                            Text("SoftAP SSID: \(ssid)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let localIP = session.localIPv4 {
                            Text("Controller IP: \(localIP) · \(session.vendor.controlPortSummary)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    Text("DIRECT")
                        .font(.caption2.weight(.bold))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.22), in: Capsule())
                        .foregroundStyle(.green)
                }

                Label(
                    "Saved SHOW network credentials remain untouched.",
                    systemImage: "lock.shield"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)

                activeSessionActions(for: session)

                Button {
                    Task { await coordinator.disconnectDirectSoftAP() }
                } label: {
                    Label("Disconnect Direct Wi-Fi", systemImage: "wifi.slash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(ConsolePalette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(ConsolePalette.amberWarning.opacity(0.65), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(coordinator.state.isBusy)
                .accessibilityLabel("Disconnect Direct Camera Wi-Fi and return to show network")

                if let tempSSID = session.joinPath.temporaryHotspotSSID {
                    Text("Disconnecting removes temporary hotspot \(tempSSID) so iOS rejoins your SHOW or home Wi-Fi.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(ConsolePalette.cardSurface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(ConsolePalette.emeraldBorder.opacity(0.55), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func activeSessionActions(for session: DirectSoftAPSession) -> some View {
        if session.vendor.supportsDJIMediaOffloadAndInspector,
           store.activeDirectDJISession != nil
        {
            VStack(spacing: 8) {
                Button {
                    if let onOpenMediaOffload {
                        onOpenMediaOffload()
                    } else {
                        showingMediaOffload = true
                    }
                } label: {
                    Label("Open Media Offload (.LRF / .MP4)", systemImage: "tray.and.arrow.down.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.steelInteractive)

                let secondaryLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 8))
                secondaryLayout {
                    Button {
                        showingLivePreview = true
                    } label: {
                        Label("Live Preview", systemImage: "video.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showingInspector = true
                    } label: {
                        Label("Camera Inspector", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }

                if let directSession = store.activeDirectDJISession {
                    Button {
                        wireLogTarget = WireLogTarget(
                            id: directSession.cameraID,
                            nickname: directSession.camera.nickname,
                            entries: directSession.commandLog
                        )
                    } label: {
                        Label(
                            store.kit.preferences.protocolInspectorEnabled
                                ? "Wire Log & Live Wire"
                                : "Wire Log",
                            systemImage: "waveform.path.ecg.rectangle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
        } else {
            Label(
                "Direct SoftAP route verified at \(session.gatewayHost) (\(session.vendor.controlPortSummary)). Wireless .LRF/.MP4 clip offload applies to DJI Osmo bodies.",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - One-Tap BLE Auto-Join

    @ViewBuilder
    private var bleAutoJoinSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("One-Tap BLE Auto-Join")
                        .font(.headline)
                    Text("Pairs over Bluetooth, reads camera SoftAP Wi-Fi, and joins temporarily without pushing SHOW credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    if store.isScanningBLE {
                        store.stopBLEScan()
                    } else {
                        store.startBLEScan()
                    }
                } label: {
                    Label(
                        store.isScanningBLE ? "Stop" : "Scan",
                        systemImage: store.isScanningBLE ? "stop.circle" : "dot.radiowaves.left.and.right"
                    )
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(isBlocked || coordinator.state.isBusy)
            }

            if store.discoveredCameras.isEmpty {
                HStack(spacing: 8) {
                    if store.isScanningBLE {
                        ProgressView()
                            .controlSize(.small)
                        Text("Scanning for nearby DJI Osmo cameras…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "wave.3.right")
                            .foregroundStyle(.secondary)
                        Text("Tap Scan to find a nearby DJI camera for router-free direct offload.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 8) {
                    ForEach(store.discoveredCameras) { camera in
                        bleCameraRow(camera)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private func bleCameraRow(_ camera: DJIDiscoveredCamera) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(camera.name)
                    .font(.subheadline.weight(.semibold))
                    .consoleTailTruncatingLabel()
                Text(camera.modelName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
            }
            Spacer(minLength: 6)
            Button {
                Task { _ = await coordinator.joinViaBLE(camera: camera) }
            } label: {
                Text("Auto-Join")
                    .font(.caption.weight(.bold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(isBlocked || coordinator.state.isBusy)
            .accessibilityLabel("Auto-join \(camera.name) direct camera Wi-Fi")
        }
        .padding(10)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Manual Join Fallback

    @ViewBuilder
    private var manualFallbackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Manual Join Fallback")
                    .font(.headline)
                Text("Already joined the camera's SoftAP in Settings > Wi-Fi? Connect directly without Bluetooth or station setup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { _ = await coordinator.connectManualSoftAP(preferredVendor: .djiOsmo) }
            } label: {
                Label("Connect Manual DJI SoftAP (192.168.2.1)", systemImage: "wifi")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(isBlocked || coordinator.state.isBusy)
            .accessibilityLabel("Detect and connect manual DJI camera SoftAP at 192.168.2.1")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    manualSecondarySoftAPButtons
                }
                VStack(spacing: 8) {
                    manualSecondarySoftAPButtons
                }
            }
        }
        .padding(14)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var manualSecondarySoftAPButtons: some View {
        Button {
            Task { _ = await coordinator.connectManualSoftAP(preferredVendor: nil) }
        } label: {
            Label("Auto-Detect SoftAP", systemImage: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(isBlocked || coordinator.state.isBusy)

        Button {
            Task { _ = await coordinator.connectManualSoftAP(preferredVendor: .insta360Luna) }
        } label: {
            Label("Luna (192.168.42.1)", systemImage: "camera")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(isBlocked || coordinator.state.isBusy)
    }

    // MARK: - Shared Helpers

    private func busyBanner(title: String, detail: String?) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Color.blue.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.blue.opacity(0.35), lineWidth: 1)
        )
    }

    private func banner(text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
            Spacer()
        }
        .padding(10)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
    }
}
