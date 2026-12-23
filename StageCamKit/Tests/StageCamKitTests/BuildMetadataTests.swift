import Foundation
import Testing
@testable import StageCamKit

@Suite("Build metadata loader and formatter")
struct BuildMetadataTests {
    private static let sampleFullSHA = "f0a013942a8b1c9d0e7f6a5b4c3d2e1f0a9b8c7d"

    @Test("Decodes clean local build JSON and formats fields accurately")
    func decodesLocalBuildJSON() {
        let json = """
        {
          "buildSource": "local",
          "buildTimestampUTC": "2026-12-22T22:55:00Z",
          "gitBranch": "main",
          "gitCommitFull": "\(Self.sampleFullSHA)",
          "gitCommitShort": "f0a0139",
          "gitDirty": false,
          "githubRepository": "littledog-inds/stagecam",
          "githubRunID": null,
          "githubRunNumber": null,
          "githubWorkflow": null
        }
        """

        let metadata = AppBuildMetadata.decode(from: Data(json.utf8))
        #expect(metadata != nil)
        #expect(metadata?.isGitHubActions == false)
        #expect(metadata?.shortCommitDisplay == "f0a0139")
        #expect(metadata?.branchDisplay == "main")
        #expect(metadata?.buildSourceDisplay == "Local Build")
        #expect(metadata?.formattedBuildDate == "2026-12-22 22:55:00 UTC")
        #expect(
            metadata?.commitURL?.absoluteString
                == "https://github.com/littledog-inds/stagecam/commit/\(Self.sampleFullSHA)"
        )
        #expect(metadata?.workflowRunURL == nil)
        #expect(metadata?.validatedWorkflow == nil)
    }

    @Test("Decodes GitHub Actions build JSON with run number, workflow, and run URL")
    func decodesGitHubActionsBuildJSON() {
        let json = """
        {
          "buildSource": "github-actions",
          "buildTimestampUTC": "2026-12-22T23:10:45Z",
          "gitBranch": "v0.4.0",
          "gitCommitFull": "\(Self.sampleFullSHA.uppercased())",
          "gitCommitShort": "F0A0139",
          "gitDirty": false,
          "githubRepository": "littledog-inds/stagecam",
          "githubRunID": "12345678901",
          "githubRunNumber": "42",
          "githubWorkflow": "iOS Build & Test"
        }
        """

        let metadata = BuildMetadata.decode(from: Data(json.utf8))
        #expect(metadata != nil)
        #expect(metadata?.isGitHubActions == true)
        #expect(metadata?.shortCommitDisplay == "f0a0139")
        #expect(metadata?.branchDisplay == "v0.4.0")
        #expect(metadata?.buildSourceDisplay == "GitHub Actions #42")
        #expect(metadata?.validatedWorkflow == "iOS Build & Test")
        #expect(metadata?.formattedBuildDate == "2026-12-22 23:10:45 UTC")
        #expect(
            metadata?.commitURL?.absoluteString
                == "https://github.com/littledog-inds/stagecam/commit/\(Self.sampleFullSHA)"
        )
        #expect(
            metadata?.workflowRunURL?.absoluteString
                == "https://github.com/littledog-inds/stagecam/actions/runs/12345678901"
        )
    }

    @Test("GitHub Actions build without run number omits hash suffix")
    func githubActionsWithoutRunNumber() {
        let metadata = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitBranch: "main",
            gitDirty: false,
            buildTimestampUTC: "2026-12-22T22:55:00Z",
            githubRunNumber: nil,
            buildSource: "github-actions"
        )
        #expect(metadata.buildSourceDisplay == "GitHub Actions")
    }

    @Test("Formats dirty indicator, short SHA fallback from full SHA, and Unknown fallback")
    func dirtyBadgeAndCommitFallbacks() {
        let dirtyShort = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitDirty: true
        )
        #expect(dirtyShort.shortCommitDisplay == "f0a0139-dirty")

        let derivedFromFull = AppBuildMetadata(
            gitCommitShort: nil,
            gitCommitFull: Self.sampleFullSHA,
            gitDirty: true
        )
        #expect(derivedFromFull.shortCommitDisplay == "f0a0139-dirty")

        let invalidShortUsesFull = AppBuildMetadata(
            gitCommitShort: "not-hex!",
            gitCommitFull: Self.sampleFullSHA,
            gitDirty: false
        )
        #expect(invalidShortUsesFull.shortCommitDisplay == "f0a0139")

        let unknownCommit = AppBuildMetadata(
            gitCommitShort: "xyz",
            gitCommitFull: "short",
            gitDirty: true
        )
        #expect(unknownCommit.shortCommitDisplay == "Unknown")
    }

    @Test("Gracefully falls back to nil when bundle resource is absent or malformed")
    func missingAndMalformedFallbacks() throws {
        #expect(AppBuildMetadata.load(from: .module, resourceName: "DoesNotExist") == nil)
        #expect(AppBuildMetadata.decode(from: Data("{not valid json".utf8)) == nil)
        #expect(AppBuildMetadata.decode(from: Data("[]".utf8)) == nil)
        #expect(AppBuildMetadata.decode(from: Data("{}".utf8)) == nil)
        #expect(AppBuildMetadata.decode(from: Data(#"{"gitDirty": "yes", "buildSource": "local"}"#.utf8)) == nil)

        // Verify loading from an actual on-disk Bundle containing BuildMetadata.json.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamBuildMetadataTests-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = tempRoot.appendingPathComponent("Fixture.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validJSON = """
        {
          "buildSource": "local",
          "buildTimestampUTC": "2026-12-22T22:55:00Z",
          "gitBranch": "feat/test-fixture",
          "gitCommitFull": "\(Self.sampleFullSHA)",
          "gitCommitShort": "f0a0139",
          "gitDirty": true,
          "githubRepository": "littledog-inds/stagecam"
        }
        """
        let metadataFile = bundleURL.appendingPathComponent("BuildMetadata.json")
        try Data(validJSON.utf8).write(to: metadataFile)

        let fixtureBundle = try #require(Bundle(url: bundleURL))
        let loaded = AppBuildMetadata.load(from: fixtureBundle)
        #expect(loaded != nil)
        #expect(loaded?.shortCommitDisplay == "f0a0139-dirty")
        #expect(loaded?.branchDisplay == "feat/test-fixture")
    }

    @Test("Rejects unsafe repository strings, invalid SHAs, and non-numeric run IDs in URL builders")
    func strictURLValidationRejectsInjectionAndTraversal() {
        let unsafeRepos = [
            "",
            "littledog-inds",
            "littledog-inds/stagecam/extra",
            "../evil/repo",
            "littledog-inds/..",
            "littledog-inds/.",
            "littledog-inds/stage..cam",
            "littledog-inds/stagecam?redirect=evil.com",
            "littledog-inds/stagecam#fragment",
            "littledog-inds/stagecam%2f..",
            "https://evil.example/a/b",
            "-bad-owner/stagecam",
            "bad-owner-/stagecam",
            "owner with space/repo",
            "owner/repo\nX-Injected: 1",
        ]

        for repo in unsafeRepos {
            let meta = AppBuildMetadata(
                gitCommitShort: "f0a0139",
                gitCommitFull: Self.sampleFullSHA,
                githubRepository: repo,
                githubRunID: "987654321",
                buildSource: "github-actions"
            )
            #expect(meta.commitURL == nil, "Expected commitURL to reject repo: \(repo)")
            #expect(meta.workflowRunURL == nil, "Expected workflowRunURL to reject repo: \(repo)")
        }

        let invalidSHAs = [
            "",
            "f0a0139",
            String(repeating: "a", count: 39),
            String(repeating: "a", count: 41),
            "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
            "\(Self.sampleFullSHA)?raw=1",
            "\(Self.sampleFullSHA)/../evil",
        ]

        for sha in invalidSHAs {
            let meta = AppBuildMetadata(
                gitCommitFull: sha,
                githubRepository: "littledog-inds/stagecam"
            )
            #expect(meta.commitURL == nil, "Expected commitURL to reject SHA: \(sha)")
        }

        let invalidRunIDs = [
            "",
            "abc",
            "123abc",
            "-42",
            "42/../99",
            "42?x=1",
            "42 99",
            String(repeating: "9", count: 31),
        ]

        for runID in invalidRunIDs {
            let meta = AppBuildMetadata(
                githubRepository: "littledog-inds/stagecam",
                githubRunID: runID,
                buildSource: "github-actions"
            )
            #expect(meta.workflowRunURL == nil, "Expected workflowRunURL to reject runID: \(runID)")
        }
    }

    @Test("Parses UTC timestamps with fractional seconds or offsets and falls back on invalid values")
    func timestampFormatting() {
        let fractional = AppBuildMetadata(buildTimestampUTC: "2026-12-22T22:55:00.456Z")
        #expect(fractional.formattedBuildDate == "2026-12-22 22:55:00 UTC")

        let offset = AppBuildMetadata(buildTimestampUTC: "2026-12-22T17:55:00-05:00")
        #expect(offset.formattedBuildDate == "2026-12-22 22:55:00 UTC")

        let invalid = AppBuildMetadata(buildTimestampUTC: "not-a-timestamp")
        #expect(invalid.formattedBuildDate == "Unknown")

        let missing = AppBuildMetadata(buildTimestampUTC: nil)
        #expect(missing.formattedBuildDate == "Unknown")
    }

    @Test("Copyable summary and StageCamAboutInfo diagnostic summary include build metadata cleanly")
    func copyableAndDiagnosticSummaries() {
        let metadata = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitBranch: "feat/embed-github-build-metadata",
            gitDirty: true,
            buildTimestampUTC: "2026-12-22T22:55:00Z",
            githubRepository: "littledog-inds/stagecam",
            githubRunNumber: "81",
            githubRunID: "5551234",
            githubWorkflow: "iOS Build & Test",
            buildSource: "github-actions"
        )

        let summary = metadata.copyableSummary(
            version: "0.4.0",
            buildNumber: "81",
            openCineRevision: OpenCinePin.revision
        )
        #expect(summary.contains("StageCam v0.4.0 (81)"))
        #expect(summary.contains("Commit: f0a0139-dirty (\(Self.sampleFullSHA))"))
        #expect(summary.contains("Branch: feat/embed-github-build-metadata"))
        #expect(summary.contains("Build Source: GitHub Actions #81 (iOS Build & Test)"))
        #expect(summary.contains("Built: 2026-12-22 22:55:00 UTC"))
        #expect(summary.contains("OpenCine: \(OpenCinePin.shortRevision) (\(OpenCinePin.revision))"))
        #expect(summary.contains("Commit URL: https://github.com/littledog-inds/stagecam/commit/\(Self.sampleFullSHA)"))
        #expect(summary.contains("Workflow Run: https://github.com/littledog-inds/stagecam/actions/runs/5551234"))

        let aboutInfo = StageCamAboutInfo(
            marketingVersion: "0.4.0",
            buildNumber: "81",
            bundleIdentifier: "com.littledoginds.stagecam",
            firmwareCatalogDate: "2026-12-21",
            buildMetadata: metadata
        )
        let diagnostic = aboutInfo.diagnosticSummary(deviceModel: "iPad mini", osVersion: "iPadOS 26.0")
        #expect(diagnostic.contains("Commit: f0a0139-dirty (\(Self.sampleFullSHA))"))
        #expect(diagnostic.contains("Branch: feat/embed-github-build-metadata"))
        #expect(diagnostic.contains("Build Source: GitHub Actions #81 (iOS Build & Test)"))
        #expect(diagnostic.contains("Built: 2026-12-22 22:55:00 UTC"))
        #expect(diagnostic.contains("Workflow Run: https://github.com/littledog-inds/stagecam/actions/runs/5551234"))
        #expect(diagnostic.contains("Device: iPad mini · iPadOS 26.0"))
    }

    @Test("Copied diagnostics redact IPv4 addresses embedded in branch names without affecting version tags")
    func branchIPv4RedactionInDiagnostics() {
        let leakyBranch = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitBranch: "fix/camera-192.168.1.20",
            buildTimestampUTC: "2026-12-22T22:55:00Z"
        )
        let summary = leakyBranch.copyableSummary(version: "0.4.0", buildNumber: "10")
        #expect(!summary.contains("192.168.1.20"))
        #expect(summary.contains("Branch: fix/camera-[redacted-ip]"))

        let about = StageCamAboutInfo(
            marketingVersion: "0.4.0",
            buildNumber: "10",
            bundleIdentifier: "com.littledoginds.stagecam",
            firmwareCatalogDate: "2026-12-21",
            buildMetadata: leakyBranch
        )
        let diagnostic = about.diagnosticSummary(deviceModel: "iPad mini", osVersion: "iPadOS 26.0")
        #expect(!diagnostic.contains("192.168.1.20"))
        #expect(diagnostic.contains("Branch: fix/camera-[redacted-ip]"))

        let dotBoundedBranch = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitBranch: "fix/camera.192.168.1.20.timeout",
            buildTimestampUTC: "2026-12-22T22:55:00Z"
        )
        let dotSummary = dotBoundedBranch.copyableSummary(version: "0.4.0", buildNumber: "10")
        #expect(!dotSummary.contains("192.168.1.20"))
        #expect(dotSummary.contains("Branch: fix/camera.[redacted-ip].timeout"))

        let semverTag = AppBuildMetadata(gitBranch: "v0.4.0")
        #expect(semverTag.diagnosticBranchDisplay == "v0.4.0")
    }

    @Test("Decodes bundled recentCommits, lastReleaseTag, and changelogReleases while keeping legacy JSON compatible")
    func decodesChangeHistoryAndLegacyFallback() {
        let richJSON = """
        {
          "buildSource": "local",
          "buildTimestampUTC": "2026-12-23T16:00:00Z",
          "gitBranch": "main",
          "gitCommitFull": "\(Self.sampleFullSHA)",
          "gitCommitShort": "f0a0139",
          "gitDirty": false,
          "githubRepository": "littledog-inds/stagecam",
          "lastReleaseTag": "v0.5.0",
          "recentCommits": [
            {
              "dateUTC": "2026-12-23",
              "fullSHA": "\(Self.sampleFullSHA)",
              "prNumber": "123",
              "shortSHA": "f0a0139",
              "subject": "feat(ui): separate Activity Log page and compact record buttons"
            },
            {
              "dateUTC": "2026-12-22",
              "fullSHA": "1111111111111111111111111111111111111111",
              "prNumber": null,
              "shortSHA": "1111111",
              "subject": "fix(dji): guard camera 192.168.8.108 reconnect\\u0007"
            }
          ],
          "changelogReleases": [
            {
              "date": null,
              "sections": [
                {
                  "items": ["Added in-app What's New page (#130)."],
                  "title": "Added"
                }
              ],
              "summary": null,
              "version": "Unreleased"
            },
            {
              "date": "2026-12-22",
              "sections": [
                {
                  "items": ["Virtual Live Switcher (#80).", "Shot Recall Presets (#78)."],
                  "title": "Highlights"
                }
              ],
              "summary": "Broadcast Control Room workflows and multi-vendor drivers.",
              "version": "0.5.0"
            }
          ]
        }
        """

        let decoded = AppBuildMetadata.decode(from: Data(richJSON.utf8))
        #expect(decoded != nil)
        #expect(decoded?.hasChangeHistory == true)
        #expect(decoded?.validatedLastReleaseTag == "v0.5.0")
        #expect(decoded?.recentCommits.count == 2)

        let first = decoded?.recentCommits.first
        #expect(first?.validatedShortSHA == "f0a0139")
        #expect(first?.validatedFullSHA == Self.sampleFullSHA)
        #expect(first?.validatedPRNumber == "123")
        #expect(first?.categoryTag == "feat")
        #expect(first?.summaryWithoutPrefix == "separate Activity Log page and compact record buttons")

        let second = decoded?.recentCommits.last
        #expect(second?.categoryTag == "fix")
        #expect(second?.displaySubject == "fix(dji): guard camera [redacted-ip] reconnect")
        #expect(second?.summaryWithoutPrefix == "guard camera [redacted-ip] reconnect")

        #expect(decoded?.changelogReleases.count == 2)
        let unreleased = decoded?.changelogReleases.first
        #expect(unreleased?.isUnreleased == true)
        #expect(unreleased?.displayTitle == "Unreleased")
        #expect(unreleased?.totalItemCount == 1)

        let v050 = decoded?.changelogReleases.last
        #expect(v050?.isUnreleased == false)
        #expect(v050?.displayTitle == "v0.5.0")
        #expect(v050?.date == "2026-12-22")
        #expect(v050?.totalItemCount == 2)

        // Legacy JSON without change-history keys must still decode cleanly.
        let legacyJSON = """
        {
          "buildSource": "local",
          "buildTimestampUTC": "2026-12-22T22:55:00Z",
          "gitBranch": "main",
          "gitCommitFull": "\(Self.sampleFullSHA)",
          "gitCommitShort": "f0a0139",
          "gitDirty": false
        }
        """
        let legacy = AppBuildMetadata.decode(from: Data(legacyJSON.utf8))
        #expect(legacy != nil)
        #expect(legacy?.lastReleaseTag == nil)
        #expect(legacy?.recentCommits.isEmpty == true)
        #expect(legacy?.changelogReleases.isEmpty == true)
        #expect(legacy?.hasChangeHistory == false)
    }

    @Test("Validates per-commit and pull-request GitHub URL builders strictly")
    func commitAndPullRequestURLValidation() {
        let meta = AppBuildMetadata(githubRepository: "littledog-inds/stagecam")
        #expect(
            meta.commitURL(for: Self.sampleFullSHA.uppercased())?.absoluteString
                == "https://github.com/littledog-inds/stagecam/commit/\(Self.sampleFullSHA)"
        )
        #expect(meta.commitURL(for: "not-a-sha") == nil)
        #expect(meta.commitURL(for: "\(Self.sampleFullSHA)/../evil") == nil)

        #expect(
            meta.pullRequestURL(for: "130")?.absoluteString
                == "https://github.com/littledog-inds/stagecam/pull/130"
        )
        #expect(meta.pullRequestURL(for: "") == nil)
        #expect(meta.pullRequestURL(for: "130/../evil") == nil)
        #expect(meta.pullRequestURL(for: "abc") == nil)
        #expect(meta.pullRequestURL(for: "12345678901") == nil)

        let unsafeRepo = AppBuildMetadata(githubRepository: "../evil/repo")
        #expect(unsafeRepo.commitURL(for: Self.sampleFullSHA) == nil)
        #expect(unsafeRepo.pullRequestURL(for: "130") == nil)
    }

    @Test("generate-build-metadata.sh emits valid change history JSON without leaking local paths")
    func generatorScriptProducesValidChangeHistory() throws {
        #if os(macOS)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/generate-build-metadata.sh")
        guard FileManager.default.fileExists(atPath: scriptURL.path) else {
            return
        }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamGeneratedMetadata-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["bash", scriptURL.path, tempFile.path]
        process.currentDirectoryURL = repoRoot
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let data = try Data(contentsOf: tempFile)
        let rawText = try #require(String(data: data, encoding: .utf8))
        #expect(!rawText.contains("/Users/"))
        #expect(!rawText.contains("/home/"))

        let decoded = try #require(AppBuildMetadata.decode(from: data))
        #expect(decoded.hasChangeHistory)
        #expect(!decoded.changelogReleases.isEmpty)
        let allReleasesHaveContent = decoded.changelogReleases.allSatisfy { release in
            !release.version.isEmpty && (release.summary != nil || !release.sections.isEmpty)
        }
        #expect(allReleasesHaveContent)

        // Verify v0.1.0 migration warning text is preserved when present in the bundled releases.
        if let v010 = decoded.changelogReleases.first(where: { $0.version == "0.1.0" }) {
            let summary = v010.summary ?? ""
            #expect(summary.contains("Bundle ID cutover"))
        }

        // Verify synthetic privacy redaction (paths after `=`, credential assignments, IPv4) and alert preservation
        // against an isolated temporary git repository + changelog fixture.
        let fixtureDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamMetadataFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDir) }

        let fixtureScripts = fixtureDir.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureScripts, withIntermediateDirectories: true)
        let copiedScript = fixtureScripts.appendingPathComponent("generate-build-metadata.sh")
        try FileManager.default.copyItem(at: scriptURL, to: copiedScript)

        let fixtureChangelog = """
        # Changelog

        ## [1.0.0] - 2026-12-23

        Release summary.

        > [!IMPORTANT]
        > **Migration notice:** Preserve warning body for operators.

        ### Added

        - Long bullet verifying no 320-character truncation: \(String(repeating: "stagecam ", count: 45))END_MARKER (#42).
        """
        try Data(fixtureChangelog.utf8).write(to: fixtureDir.appendingPathComponent("CHANGELOG.md"))

        func runGit(_ args: [String]) throws {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            git.arguments = ["git", "-C", fixtureDir.path] + args
            git.environment = [
                "GIT_AUTHOR_NAME": "Test",
                "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test",
                "GIT_COMMITTER_EMAIL": "test@example.com",
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            ]
            try git.run()
            git.waitUntilExit()
            #expect(git.terminationStatus == 0)
        }

        try runGit(["init", "-q"])
        try runGit(["add", "CHANGELOG.md"])
        try runGit(["commit", "-q", "-m", "fix(net): path=/Users/dev/test password=supersecret ip 192.168.8.108 (#99)"])

        let fixtureOut = fixtureDir.appendingPathComponent("out.json")
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        gen.arguments = ["bash", copiedScript.path, fixtureOut.path]
        gen.currentDirectoryURL = fixtureDir
        try gen.run()
        gen.waitUntilExit()
        #expect(gen.terminationStatus == 0)

        let fixtureData = try Data(contentsOf: fixtureOut)
        let fixtureRaw = try #require(String(data: fixtureData, encoding: .utf8))
        #expect(!fixtureRaw.contains("/Users/dev/test"))
        #expect(!fixtureRaw.contains("supersecret"))
        #expect(!fixtureRaw.contains("192.168.8.108"))

        let fixtureDecoded = try #require(AppBuildMetadata.decode(from: fixtureData))
        let commit = try #require(fixtureDecoded.recentCommits.first)
        #expect(commit.validatedPRNumber == "99")
        #expect(commit.displaySubject.contains("[redacted-path]"))
        #expect(commit.displaySubject.contains("password=[redacted]"))
        #expect(commit.displaySubject.contains("[redacted-ip]"))

        let release = try #require(fixtureDecoded.changelogReleases.first)
        #expect(release.summary?.contains("Migration notice: Preserve warning body for operators.") == true)
        let bullet = try #require(release.sections.first?.items.first)
        #expect(bullet.contains("END_MARKER"))
        #else
        // On iOS Simulator (where Foundation.Process is unavailable), verify full Codable round-trip
        // of change-history metadata so macOS host and iPad Simulator execute matching test counts.
        let sample = AppBuildMetadata(
            gitCommitShort: "f0a0139",
            gitCommitFull: Self.sampleFullSHA,
            gitBranch: "main",
            gitDirty: false,
            buildTimestampUTC: "2026-12-23T16:00:00Z",
            lastReleaseTag: "v0.5.0",
            recentCommits: [
                BuildCommitEntry(
                    shortSHA: "f0a0139",
                    fullSHA: Self.sampleFullSHA,
                    dateUTC: "2026-12-23",
                    subject: "feat(about): add change history",
                    prNumber: "131"
                ),
            ],
            changelogReleases: [
                BuildChangelogRelease(
                    version: "0.5.0",
                    date: "2026-12-22",
                    summary: "Broadcast release.",
                    sections: [BuildChangelogSection(title: "Added", items: ["What's New page (#130)."])]
                ),
            ]
        )
        let encoded = try JSONEncoder().encode(sample)
        let roundTripped = try #require(AppBuildMetadata.decode(from: encoded))
        #expect(roundTripped == sample)
        #expect(roundTripped.hasChangeHistory)
        #endif
    }
}
