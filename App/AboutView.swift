import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Dark-auditorium About StageCam content view. Can be pushed inside `PreferencesView`
/// or wrapped in `AboutSheetView` when presented directly from the main controller toolbar.
struct AboutView: View {
    let info: StageCamAboutInfo
    @ScaledMetric(relativeTo: .title) private var heroBadgeSize: CGFloat = 68
    @State private var copiedBuildInfo = false
    @State private var copiedCommit = false
    @State private var copiedPin = false
    @State private var commitResetTask: Task<Void, Never>?
    @State private var pinResetTask: Task<Void, Never>?
    @State private var buildInfoResetTask: Task<Void, Never>?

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
            headerSection
            whatsNewSection
            buildAndDependenciesSection
            safetyGuaranteesSection
            openSourceSection
        }
        .consoleFormStyle()
        .navigationTitle("About StageCam")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            commitResetTask?.cancel()
            pinResetTask?.cancel()
            buildInfoResetTask?.cancel()
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var headerSection: some View {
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
                        .frame(width: min(heroBadgeSize, 96), height: min(heroBadgeSize, 96))
                    Image(systemName: "rectangle.split.2x2.fill")
                        .font(.title.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .accessibilityHidden(true)

                Text(info.appName)
                    .font(.title2.weight(.bold))

                Text(info.tagline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        headerVersionBadges
                    }
                    VStack(spacing: 6) {
                        headerVersionBadges
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var headerVersionBadges: some View {
        Text(info.versionDisplay)
            .font(.caption.monospaced().weight(.semibold).monospacedDigit())
            .consoleSingleLinePill()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.08), in: Capsule())
            .foregroundStyle(.primary)

        if let metadata = info.buildMetadata, metadata.validatedShortCommitSHA != nil {
            Text(metadata.shortCommitDisplay)
                .font(.caption.monospaced().weight(.semibold))
                .consoleSingleLinePill()
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    (metadata.gitDirty ? ConsolePalette.amberWarning.opacity(0.20) : Color.white.opacity(0.08)),
                    in: Capsule()
                )
                .foregroundStyle(metadata.gitDirty ? ConsolePalette.amberText : .secondary)
        }
    }

    @ViewBuilder
    private var whatsNewSection: some View {
        Section {
            NavigationLink {
                ChangeHistoryView(info: info)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ConsolePalette.steelHighlight)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("What's New & Change History")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(whatsNewSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if let badge = whatsNewBadge {
                        Text(badge)
                            .font(.caption2.monospaced().weight(.semibold))
                            .monospacedDigit()
                            .consoleSingleLinePill()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ConsolePalette.steelInteractive.opacity(0.20), in: Capsule())
                            .foregroundStyle(ConsolePalette.steelHighlight)
                    }
                }
                .padding(.vertical, 2)
            }
            .accessibilityHint("Shows recent commits bundled in this build and full release history")
        }
    }

    private var whatsNewSubtitle: String {
        guard let metadata = info.buildMetadata else {
            return "Commits in this build and release notes"
        }
        if let tag = metadata.validatedLastReleaseTag, !metadata.recentCommits.isEmpty {
            return "Changes since \(tag) & full release notes"
        }
        if !metadata.changelogReleases.isEmpty {
            return "Release notes & build history"
        }
        return "Commits in this build and release notes"
    }

    private var whatsNewBadge: String? {
        guard let metadata = info.buildMetadata else { return nil }
        if !metadata.recentCommits.isEmpty {
            let count = metadata.recentCommits.count
            return "\(count) \(count == 1 ? "commit" : "commits")"
        }
        if !metadata.changelogReleases.isEmpty {
            let count = metadata.changelogReleases.count
            return "\(count) \(count == 1 ? "release" : "releases")"
        }
        return nil
    }

    @ViewBuilder
    private var buildAndDependenciesSection: some View {
        Section("Build & Dependencies") {
            LabeledContent("Version", value: info.marketingVersion)
            LabeledContent("Build", value: info.buildNumber)

            if let metadata = info.buildMetadata {
                buildMetadataRows(metadata)
            } else {
                LabeledContent("Git Commit", value: "Unavailable")
            }

            LabeledContent("Bundle ID") {
                Text(info.bundleIdentifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            openCinePinButton

            LabeledContent("Firmware Catalog", value: info.firmwareCatalogDate)

            copyBuildInfoButton
        }
    }

    @ViewBuilder
    private func buildMetadataRows(_ metadata: AppBuildMetadata) -> some View {
        if let copyValue = metadata.validatedFullCommitSHA ?? metadata.validatedShortCommitSHA {
            Button {
                copyToPasteboard(copyValue)
                copiedCommit = true
                commitResetTask?.cancel()
                commitResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    copiedCommit = false
                }
            } label: {
                HStack {
                    Text("Git Commit")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(copiedCommit ? "Copied SHA" : metadata.shortCommitDisplay)
                        .font(.caption.monospaced())
                        .foregroundStyle(
                            copiedCommit ? .green : (metadata.gitDirty ? .orange : .secondary)
                        )
                }
            }
            .accessibilityLabel("Copy Git commit SHA")
        } else {
            LabeledContent("Git Commit", value: metadata.shortCommitDisplay)
        }

        LabeledContent("Branch / Tag") {
            Text(metadata.branchDisplay)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }

        LabeledContent("Build Source") {
            Text(metadata.buildSourceDisplay)
                .font(.caption)
                .foregroundStyle(metadata.isGitHubActions ? .primary : .secondary)
        }

        if metadata.isGitHubActions, let workflow = metadata.validatedWorkflow {
            LabeledContent("Workflow") {
                Text(workflow)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }

        LabeledContent("Built (UTC)") {
            Text(metadata.formattedBuildDate)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }

        if let commitURL = metadata.commitURL {
            Link(destination: commitURL) {
                HStack {
                    Label("View Commit on GitHub", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if let runURL = metadata.workflowRunURL {
            Link(destination: runURL) {
                HStack {
                    Label("View GitHub Actions Run", systemImage: "gearshape.2")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var openCinePinButton: some View {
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
    }

    @ViewBuilder
    private var copyBuildInfoButton: some View {
        Button {
            copyToPasteboard(info.diagnosticSummary(deviceModel: deviceModel, osVersion: osVersion))
            copiedBuildInfo = true
            buildInfoResetTask?.cancel()
            buildInfoResetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                copiedBuildInfo = false
            }
        } label: {
            Label(
                copiedBuildInfo ? "Build Info Copied" : "Copy Build Info",
                systemImage: copiedBuildInfo ? "checkmark.circle.fill" : "doc.on.doc"
            )
            .foregroundStyle(copiedBuildInfo ? .green : .accentColor)
        }
    }

    @ViewBuilder
    private var safetyGuaranteesSection: some View {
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

            Link(destination: info.privacyPolicyURL) {
                HStack {
                    Label("Privacy Policy", systemImage: "hand.raised")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var openSourceSection: some View {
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
        .consoleFormStyle()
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
