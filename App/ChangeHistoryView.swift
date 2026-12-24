import StageCamKit
import SwiftUI

/// Dark-auditorium in-app What's New & Change History page displaying both per-commit changes
/// bundled into the installed build and structured `CHANGELOG.md` release history.
struct ChangeHistoryView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case thisBuild = "This Build"
        case releases = "Releases"

        var id: String { rawValue }
    }

    let info: StageCamAboutInfo

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var selectedScope: Scope
    @State private var expandedReleases: Set<String>

    private var metadata: AppBuildMetadata? { info.buildMetadata }
    private var recentCommits: [BuildCommitEntry] { metadata?.recentCommits ?? [] }
    private var releases: [BuildChangelogRelease] { metadata?.changelogReleases ?? [] }

    init(info: StageCamAboutInfo) {
        self.info = info
        let commits = info.buildMetadata?.recentCommits ?? []
        let releaseEntries = info.buildMetadata?.changelogReleases ?? []
        _selectedScope = State(initialValue: commits.isEmpty && !releaseEntries.isEmpty ? .releases : .thisBuild)
        // Expand Unreleased and the latest tagged release by default; collapse older releases.
        let defaultExpanded = Set(releaseEntries.prefix(2).map(\.version))
        _expandedReleases = State(initialValue: defaultExpanded)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                buildSummaryCard

                Picker("History Scope", selection: $selectedScope) {
                    ForEach(Scope.allCases) { scope in
                        Text(scopeLabel(for: scope)).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .sensoryFeedback(.selection, trigger: selectedScope)

                switch selectedScope {
                case .thisBuild:
                    thisBuildSection
                case .releases:
                    releasesSection
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(ConsolePalette.canvas.ignoresSafeArea())
        .tint(ConsolePalette.steelInteractive)
        .navigationTitle("What's New")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }

    private func scopeLabel(for scope: Scope) -> String {
        switch scope {
        case .thisBuild:
            return recentCommits.isEmpty ? "This Build" : "This Build (\(recentCommits.count))"
        case .releases:
            return releases.isEmpty ? "Releases" : "Releases (\(releases.count))"
        }
    }

    // MARK: - Build Header Card

    @ViewBuilder
    private var buildSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    buildSummaryBadges
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 6) {
                    buildSummaryBadges
                }
            }

            if let metadata {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        metadataMetaItems(metadata)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        metadataMetaItems(metadata)
                    }
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ConsolePalette.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    ConsolePalette.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        )
    }

    @ViewBuilder
    private var buildSummaryBadges: some View {
        Text(info.appName)
            .font(.headline.weight(.bold))
            .foregroundStyle(.primary)

        Text(info.versionDisplay)
            .font(.caption.monospaced().weight(.semibold))
            .monospacedDigit()
            .consoleSingleLinePill()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(ConsolePalette.elevatedSurface, in: Capsule())
            .foregroundStyle(.primary)

        if let metadata, metadata.validatedShortCommitSHA != nil {
            Text(metadata.shortCommitDisplay)
                .font(.caption.monospaced().weight(.semibold))
                .consoleSingleLinePill()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (metadata.gitDirty
                        ? ConsolePalette.amberWarning.opacity(0.20)
                        : ConsolePalette.steelInteractive.opacity(0.22)),
                    in: Capsule()
                )
                .foregroundStyle(metadata.gitDirty ? ConsolePalette.amberText : ConsolePalette.steelHighlight)
        }
    }

    @ViewBuilder
    private func metadataMetaItems(_ metadata: AppBuildMetadata) -> some View {
        Label(metadata.branchDisplay, systemImage: "arrow.triangle.branch")
            .lineLimit(1)
        Label(metadata.buildSourceDisplay, systemImage: metadata.isGitHubActions ? "gearshape.2" : "hammer")
            .lineLimit(1)
        Label(metadata.formattedBuildDate, systemImage: "clock")
            .monospacedDigit()
            .lineLimit(1)
    }

    // MARK: - This Build (Recent Commits)

    @ViewBuilder
    private var thisBuildSection: some View {
        if recentCommits.isEmpty {
            ContentUnavailableView(
                "No Commit History Bundled",
                systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                description: Text("Build StageCam from a Git checkout to embed per-commit history for the installed build.")
            )
            .padding(.vertical, 28)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(commitSectionHeading)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .tracking(0.6)

                    Spacer()

                    Text("\(recentCommits.count) \(recentCommits.count == 1 ? "commit" : "commits")")
                        .font(.caption.monospaced().weight(.semibold))
                        .monospacedDigit()
                        .consoleSingleLinePill()
                        .contentTransition(.numericText())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(recentCommits.enumerated()), id: \.element.id) { index, commit in
                        commitRow(commit)
                        if index < recentCommits.count - 1 {
                            Divider()
                                .overlay(ConsolePalette.hairline)
                                .padding(.leading, 14)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(ConsolePalette.cardSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(ConsolePalette.hairline, lineWidth: 1)
                )
            }
        }
    }

    private var commitSectionHeading: String {
        if let tag = metadata?.validatedLastReleaseTag {
            return "Changes Since \(tag)"
        }
        return "Recent Commits in This Build"
    }

    @ViewBuilder
    private func commitRow(_ commit: BuildCommitEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if let tag = commit.categoryTag {
                    Text(tag)
                        .font(.caption2.monospaced().weight(.bold))
                        .textCase(.uppercase)
                        .consoleSingleLinePill()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(categoryColor(for: tag).opacity(0.18), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .foregroundStyle(categoryColor(for: tag))
                        .padding(.top, 1)
                }

                Text(verbatim: commit.summaryWithoutPrefix)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                if let shaURL = commit.validatedFullSHA.flatMap({ metadata?.commitURL(for: $0) }) {
                    Link(destination: shaURL) {
                        HStack(spacing: 3) {
                            Text(commit.validatedShortSHA)
                                .font(.caption.monospaced().weight(.semibold))
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(ConsolePalette.steelHighlight)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Open commit \(commit.validatedShortSHA) on GitHub")
                } else {
                    Text(commit.validatedShortSHA)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                if let prNumber = commit.validatedPRNumber {
                    if let prURL = metadata?.pullRequestURL(for: prNumber) {
                        Link(destination: prURL) {
                            Text("#\(prNumber)")
                                .font(.caption2.monospaced().weight(.semibold))
                                .consoleSingleLinePill()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(ConsolePalette.elevatedSurface, in: Capsule())
                                .foregroundStyle(ConsolePalette.steelHighlight)
                                .consoleAccessibleHitTarget()
                        }
                        .accessibilityLabel("Open pull request \(prNumber) on GitHub")
                    } else {
                        Text("#\(prNumber)")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)

                if !commit.dateUTC.isEmpty {
                    Text(commit.dateUTC)
                        .font(.caption.monospaced())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }

    private func categoryColor(for tag: String) -> Color {
        switch tag {
        case "feat":
            return ConsolePalette.steelHighlight
        case "fix":
            return ConsolePalette.emeraldText
        case "polish", "perf", "refactor":
            return ConsolePalette.amberText
        case "security", "sec":
            return ConsolePalette.crimsonBadge
        default:
            return .secondary
        }
    }

    // MARK: - Release Notes (CHANGELOG.md)

    @ViewBuilder
    private var releasesSection: some View {
        if releases.isEmpty {
            ContentUnavailableView(
                "No Release Notes Bundled",
                systemImage: "doc.text",
                description: Text("CHANGELOG.md entries are embedded automatically when StageCam is built.")
            )
            .padding(.vertical, 28)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(releases) { release in
                    releaseCard(release)
                }
            }
        }
    }

    @ViewBuilder
    private func releaseCard(_ release: BuildChangelogRelease) -> some View {
        let isExpanded = expandedReleases.contains(release.version)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .snappy(duration: 0.22)) {
                    if isExpanded {
                        expandedReleases.remove(release.version)
                    } else {
                        expandedReleases.insert(release.version)
                    }
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        releaseVersionBadge(release)
                        if let date = release.date, !date.isEmpty {
                            Text(date)
                                .font(.caption.monospaced())
                                .monospacedDigit()
                                .consoleSingleLinePill()
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text("\(release.totalItemCount) \(release.totalItemCount == 1 ? "entry" : "entries")")
                            .font(.caption.monospaced())
                            .monospacedDigit()
                            .consoleSingleLinePill()
                            .foregroundStyle(.secondary)
                        releaseDisclosureChevron(isExpanded: isExpanded)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            releaseVersionBadge(release)
                            Spacer(minLength: 4)
                            releaseDisclosureChevron(isExpanded: isExpanded)
                        }
                        HStack(spacing: 8) {
                            if let date = release.date, !date.isEmpty {
                                Text(date)
                                    .font(.caption.monospaced())
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Text("\(release.totalItemCount) \(release.totalItemCount == 1 ? "entry" : "entries")")
                                .font(.caption.monospaced())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: isExpanded)
            .accessibilityLabel("\(release.displayTitle) release notes")
            .accessibilityHint(isExpanded ? "Collapses release details" : "Expands release details")

            if isExpanded {
                Divider()
                    .overlay(ConsolePalette.hairline)

                VStack(alignment: .leading, spacing: 14) {
                    if let summary = release.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(release.sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: sectionSymbol(for: section.title))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(sectionColor(for: section.title))
                                Text(section.title)
                                    .font(.caption.weight(.bold))
                                    .textCase(.uppercase)
                                    .tracking(0.6)
                                    .foregroundStyle(sectionColor(for: section.title))
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                                    HStack(alignment: .top, spacing: 8) {
                                        Circle()
                                            .fill(sectionColor(for: section.title).opacity(0.65))
                                            .frame(width: 5, height: 5)
                                            .padding(.top, 7)
                                            .accessibilityHidden(true)

                                        Text(verbatim: item)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ConsolePalette.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ConsolePalette.hairline, lineWidth: 1)
        )
    }

    private func releaseVersionBadge(_ release: BuildChangelogRelease) -> some View {
        Text(release.displayTitle)
            .font(.subheadline.monospaced().weight(.bold))
            .consoleSingleLinePill()
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                (release.isUnreleased
                    ? ConsolePalette.amberWarning.opacity(0.20)
                    : ConsolePalette.steelInteractive.opacity(0.22)),
                in: Capsule()
            )
            .foregroundStyle(release.isUnreleased ? ConsolePalette.amberText : ConsolePalette.steelHighlight)
    }

    private func releaseDisclosureChevron(isExpanded: Bool) -> some View {
        Image(systemName: "chevron.forward")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
    }

    private func sectionSymbol(for title: String) -> String {
        switch title.lowercased() {
        case "highlights":
            return "sparkles"
        case "added":
            return "plus.circle.fill"
        case "changed":
            return "arrow.triangle.2.circlepath"
        case "fixed":
            return "wrench.and.screwdriver.fill"
        case "security":
            return "lock.shield.fill"
        case "internal":
            return "cpu"
        default:
            return "list.bullet"
        }
    }

    private func sectionColor(for title: String) -> Color {
        switch title.lowercased() {
        case "highlights":
            return ConsolePalette.amberText
        case "added":
            return ConsolePalette.steelHighlight
        case "fixed":
            return ConsolePalette.emeraldText
        case "security":
            return ConsolePalette.crimsonBadge
        default:
            return .secondary
        }
    }
}
