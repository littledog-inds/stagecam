import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Dark-auditorium About StageCam content view. Can be pushed inside `PreferencesView`
/// or wrapped in `AboutSheetView` when presented directly from the main controller toolbar.
struct AboutView: View {
    let info: StageCamAboutInfo
    @State private var copiedDiagnostics = false
    @State private var copiedPin = false
    @State private var pinResetTask: Task<Void, Never>?
    @State private var diagnosticsResetTask: Task<Void, Never>?

    private var deviceModel: String {
        #if canImport(UIKit)
        UIDevice.current.model
        #else
        "Mac"
        #endif
    }

    private var osVersion: String {
        #if canImport(UIKit)
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(red: 0.72, green: 0.12, blue: 0.18), Color(red: 0.25, green: 0.06, blue: 0.10)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 68, height: 68)
                        Image(systemName: "rectangle.split.2x2.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)

                    Text(info.appName)
                        .font(.title2.weight(.bold))

                    Text(info.tagline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(info.versionDisplay)
                        .font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .listRowBackground(Color.clear)

            Section("Build & Dependencies") {
                LabeledContent("Version", value: info.marketingVersion)
                LabeledContent("Build", value: info.buildNumber)
                LabeledContent("Bundle ID") {
                    Text(info.bundleIdentifier)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Button {
                    copyToPasteboard(info.openCineRevision)
                    copiedPin = true
                    pinResetTask?.cancel()
                    pinResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        copiedPin = false
                    }
                } label: {
                    HStack {
                        Text("OpenCine Pin")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(copiedPin ? "Copied SHA" : info.openCineShortRevision)
                            .font(.caption.monospaced())
                            .foregroundStyle(copiedPin ? .green : .secondary)
                    }
                }
                .accessibilityLabel("Copy full OpenCine commit SHA")

                LabeledContent("Firmware Catalog", value: info.firmwareCatalogDate)

                Button {
                    copyToPasteboard(info.diagnosticSummary(deviceModel: deviceModel, osVersion: osVersion))
                    copiedDiagnostics = true
                    diagnosticsResetTask?.cancel()
                    diagnosticsResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        copiedDiagnostics = false
                    }
                } label: {
                    Label(
                        copiedDiagnostics ? "Diagnostics Copied" : "Copy Build Diagnostics",
                        systemImage: copiedDiagnostics ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                    .foregroundStyle(copiedDiagnostics ? .green : .accentColor)
                }
            }

            Section("Recording Safety & Privacy") {
                ForEach(info.safetyGuarantees) { guarantee in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: guarantee.systemImage)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(guarantee.title)
                                .font(.subheadline.weight(.semibold))
                            Text(guarantee.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                LabeledContent("License", value: info.licenseName)
                Link(destination: info.repositoryURL) {
                    HStack {
                        Label("Source Code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    LicensesView(info: info)
                } label: {
                    Label("Licenses & Third-Party Notices", systemImage: "doc.text.magnifyingglass")
                }
            } header: {
                Text("Open Source")
            } footer: {
                Text(info.trademarkNotice)
            }
        }
        .navigationTitle("About StageCam")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            pinResetTask?.cancel()
            diagnosticsResetTask?.cancel()
        }
        .preferredColorScheme(.dark)
    }

    private func copyToPasteboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
}

/// Modal presentation wrapper for opening About StageCam directly from the main toolbar.
struct AboutSheetView: View {
    let info: StageCamAboutInfo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AboutView(info: info)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .preferredColorScheme(.dark)
    }
}

/// Full in-app license & attribution viewer shipping StageCam's MIT License alongside
/// OpenCine's complete Apache License 2.0 text and NOTICE file for TestFlight/binary compliance.
struct LicensesView: View {
    let info: StageCamAboutInfo

    var body: some View {
        Form {
            Section("StageCam") {
                LabeledContent("License", value: info.licenseName)
                NavigationLink {
                    FullLicenseDocumentView(
                        title: "StageCam — MIT License",
                        bodyText: info.stageCamLicenseText
                    )
                } label: {
                    Label("View Full MIT License", systemImage: "doc.plaintext")
                }
            }

            ForEach(info.thirdPartyNotices) { notice in
                Section(notice.name) {
                    LabeledContent("License", value: notice.license)
                    Text(notice.copyright)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let revision = notice.revision {
                        LabeledContent("Pinned Commit") {
                            Text(String(revision.prefix(12)))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !notice.linkedModules.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Linked Modules")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(notice.linkedModules.joined(separator: ", "))
                                .font(.caption.monospaced())
                        }
                    }
                    Text(notice.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !notice.licenseText.isEmpty {
                        NavigationLink {
                            FullLicenseDocumentView(
                                title: "\(notice.name) — \(notice.license)",
                                bodyText: notice.licenseText
                            )
                        } label: {
                            Label("View Full \(notice.license)", systemImage: "doc.plaintext")
                        }
                    }
                    if let noticeText = notice.noticeText, !noticeText.isEmpty {
                        NavigationLink {
                            FullLicenseDocumentView(
                                title: "\(notice.name) — NOTICE",
                                bodyText: noticeText
                            )
                        } label: {
                            Label("View \(notice.name) NOTICE", systemImage: "text.document")
                        }
                    }
                    Link(destination: notice.repositoryURL) {
                        HStack {
                            Text(notice.repositoryURL.absoluteString)
                                .font(.caption)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Trademarks & Non-Affiliation") {
                Text(info.trademarkNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Licenses & Notices")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}

private struct FullLicenseDocumentView: View {
    let title: String
    let bodyText: String

    var body: some View {
        ScrollView {
            Text(bodyText)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}
