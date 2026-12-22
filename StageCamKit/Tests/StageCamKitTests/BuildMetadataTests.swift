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
}
