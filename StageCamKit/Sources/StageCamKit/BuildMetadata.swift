import Foundation

/// Non-secret Git and GitHub Actions build metadata embedded at build time in `BuildMetadata.json`.
public struct AppBuildMetadata: Codable, Equatable, Sendable {
    public static let defaultResourceName = "BuildMetadata"
    public static let defaultResourceExtension = "json"
    public static let defaultGitHubRepository = "littledog-inds/stagecam"

    public let gitCommitShort: String?
    public let gitCommitFull: String?
    public let gitBranch: String?
    public let gitDirty: Bool
    public let buildTimestampUTC: String?
    public let githubRepository: String
    public let githubRunNumber: String?
    public let githubRunID: String?
    public let githubWorkflow: String?
    public let buildSource: String

    private enum CodingKeys: String, CodingKey {
        case gitCommitShort
        case gitCommitFull
        case gitBranch
        case gitDirty
        case buildTimestampUTC
        case githubRepository
        case githubRunNumber
        case githubRunID
        case githubWorkflow
        case buildSource
    }

    public init(
        gitCommitShort: String? = nil,
        gitCommitFull: String? = nil,
        gitBranch: String? = nil,
        gitDirty: Bool = false,
        buildTimestampUTC: String? = nil,
        githubRepository: String = AppBuildMetadata.defaultGitHubRepository,
        githubRunNumber: String? = nil,
        githubRunID: String? = nil,
        githubWorkflow: String? = nil,
        buildSource: String = "local"
    ) {
        self.gitCommitShort = gitCommitShort
        self.gitCommitFull = gitCommitFull
        self.gitBranch = gitBranch
        self.gitDirty = gitDirty
        self.buildTimestampUTC = buildTimestampUTC
        self.githubRepository = githubRepository
        self.githubRunNumber = githubRunNumber
        self.githubRunID = githubRunID
        self.githubWorkflow = githubWorkflow
        self.buildSource = buildSource
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.gitCommitShort = try container.decodeIfPresent(String.self, forKey: .gitCommitShort)
        self.gitCommitFull = try container.decodeIfPresent(String.self, forKey: .gitCommitFull)
        self.gitBranch = try container.decodeIfPresent(String.self, forKey: .gitBranch)
        self.gitDirty = try container.decode(Bool.self, forKey: .gitDirty)
        self.buildTimestampUTC = try container.decodeIfPresent(String.self, forKey: .buildTimestampUTC)
        self.githubRepository = try container.decodeIfPresent(String.self, forKey: .githubRepository)
            ?? Self.defaultGitHubRepository
        self.githubRunNumber = try container.decodeIfPresent(String.self, forKey: .githubRunNumber)
        self.githubRunID = try container.decodeIfPresent(String.self, forKey: .githubRunID)
        self.githubWorkflow = try container.decodeIfPresent(String.self, forKey: .githubWorkflow)
        self.buildSource = try container.decode(String.self, forKey: .buildSource)
    }

    /// Decodes build metadata JSON bytes, returning `nil` when malformed.
    public static func decode(from data: Data) -> AppBuildMetadata? {
        try? JSONDecoder().decode(AppBuildMetadata.self, from: data)
    }

    /// Loads `BuildMetadata.json` from `bundle` (defaults to `Bundle.main`).
    /// Returns `nil` gracefully when the resource is absent or malformed.
    public static func load(
        from bundle: Bundle = .main,
        resourceName: String = defaultResourceName
    ) -> AppBuildMetadata? {
        guard let url = bundle.url(forResource: resourceName, withExtension: defaultResourceExtension),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        return decode(from: data)
    }

    /// True when this build was produced by GitHub Actions.
    public var isGitHubActions: Bool {
        buildSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "github-actions"
    }

    /// Validated 40-character lowercase hex commit SHA, or `nil` when absent/invalid.
    public var validatedFullCommitSHA: String? {
        guard let raw = gitCommitFull?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isValidFullCommitSHA(raw)
        else {
            return nil
        }
        return raw.lowercased()
    }

    /// Validated short commit SHA (7–40 lowercase hex characters), falling back to the first
    /// 7 characters of `validatedFullCommitSHA` when `gitCommitShort` is absent or invalid.
    public var validatedShortCommitSHA: String? {
        if let raw = gitCommitShort?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isValidShortCommitSHA(raw)
        {
            return raw.lowercased()
        }
        if let full = validatedFullCommitSHA {
            return String(full.prefix(7))
        }
        return nil
    }

    /// Short commit display string with optional `-dirty` suffix, e.g. `f0a0139`, `f0a0139-dirty`, or `Unknown`.
    public var shortCommitDisplay: String {
        guard let short = validatedShortCommitSHA else {
            return "Unknown"
        }
        return gitDirty ? "\(short)-dirty" : short
    }

    /// Sanitized branch or tag display string, or `Unknown` when unavailable.
    public var branchDisplay: String {
        guard let cleaned = Self.sanitizeDisplayText(gitBranch) else {
            return "Unknown"
        }
        return cleaned
    }

    /// Branch or tag safe for copied bug reports: redacts embedded IPv4 addresses while
    /// preserving normal branch names and semantic version tags (e.g. `v0.4.0`).
    public var diagnosticBranchDisplay: String {
        Self.redactIPv4Addresses(in: branchDisplay)
    }

    /// Validated numeric GitHub Actions run number, or `nil`.
    public var validatedRunNumber: String? {
        Self.validatedDigits(githubRunNumber, maxLength: 20)
    }

    /// Validated numeric GitHub Actions run ID, or `nil`.
    public var validatedRunID: String? {
        Self.validatedDigits(githubRunID, maxLength: 30)
    }

    /// Sanitized GitHub Actions workflow name, or `nil`.
    public var validatedWorkflow: String? {
        Self.sanitizeDisplayText(githubWorkflow)
    }

    /// Human-readable build origin, e.g. `GitHub Actions #42`, `GitHub Actions`, or `Local Build`.
    public var buildSourceDisplay: String {
        guard isGitHubActions else {
            return "Local Build"
        }
        if let runNumber = validatedRunNumber {
            return "GitHub Actions #\(runNumber)"
        }
        return "GitHub Actions"
    }

    /// Parsed UTC build timestamp, or `nil` when absent or unparseable.
    public var buildDate: Date? {
        guard let raw = buildTimestampUTC?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    /// Human-readable UTC build timestamp, e.g. `2026-12-22 22:55:00 UTC`, or `Unknown`.
    public var formattedBuildDate: String {
        guard let date = buildDate else {
            return "Unknown"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        return formatter.string(from: date)
    }

    /// Validated `owner/repo` string, or `nil` when malformed or unsafe.
    public var validatedRepository: String? {
        let trimmed = githubRepository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidGitHubRepository(trimmed) else {
            return nil
        }
        return trimmed
    }

    /// Safe GitHub commit URL (`https://github.com/<owner>/<repo>/commit/<40-hex-sha>`),
    /// returned only when both `gitCommitFull` and `githubRepository` pass strict validation.
    public var commitURL: URL? {
        guard let repo = validatedRepository,
              let fullSHA = validatedFullCommitSHA,
              let url = URL(string: "https://github.com/\(repo)/commit/\(fullSHA)"),
              url.scheme == "https",
              url.host == "github.com"
        else {
            return nil
        }
        return url
    }

    /// Safe GitHub Actions workflow run URL (`https://github.com/<owner>/<repo>/actions/runs/<digits>`),
    /// returned only when `githubRunID` is pure ASCII digits and `githubRepository` passes strict validation.
    public var workflowRunURL: URL? {
        guard let repo = validatedRepository,
              let runID = validatedRunID,
              let url = URL(string: "https://github.com/\(repo)/actions/runs/\(runID)"),
              url.scheme == "https",
              url.host == "github.com"
        else {
            return nil
        }
        return url
    }

    /// Secret-free summary formatted for one-tap clipboard copy into bug reports.
    public func copyableSummary(
        version: String,
        buildNumber: String,
        openCineRevision: String = OpenCinePin.revision
    ) -> String {
        let cleanVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBuild = buildNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel = cleanVersion.isEmpty ? "Unknown" : cleanVersion
        let buildLabel = cleanBuild.isEmpty ? "Unknown" : cleanBuild
        let cleanOpenCine = openCineRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        let openCineShort = String(cleanOpenCine.prefix(12))

        var lines = [
            "StageCam v\(versionLabel) (\(buildLabel))",
        ]

        if let fullSHA = validatedFullCommitSHA {
            lines.append("Commit: \(shortCommitDisplay) (\(fullSHA))")
        } else {
            lines.append("Commit: \(shortCommitDisplay)")
        }
        lines.append("Branch: \(diagnosticBranchDisplay)")
        if isGitHubActions, let workflow = validatedWorkflow {
            lines.append("Build Source: \(buildSourceDisplay) (\(workflow))")
        } else {
            lines.append("Build Source: \(buildSourceDisplay)")
        }
        lines.append("Built: \(formattedBuildDate)")
        if !cleanOpenCine.isEmpty {
            lines.append("OpenCine: \(openCineShort) (\(cleanOpenCine))")
        }
        if let url = commitURL {
            lines.append("Commit URL: \(url.absoluteString)")
        }
        if let runURL = workflowRunURL {
            lines.append("Workflow Run: \(runURL.absoluteString)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Strict Validation Helpers

    private static func isASCIIHexDigit(_ scalar: UnicodeScalar) -> Bool {
        (0x30...0x39).contains(scalar.value)
            || (0x41...0x46).contains(scalar.value)
            || (0x61...0x66).contains(scalar.value)
    }

    private static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        (0x30...0x39).contains(scalar.value)
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (0x30...0x39).contains(scalar.value)
            || (0x41...0x5A).contains(scalar.value)
            || (0x61...0x7A).contains(scalar.value)
    }

    public static func isValidFullCommitSHA(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        return scalars.count == 40 && scalars.allSatisfy(isASCIIHexDigit)
    }

    public static func isValidShortCommitSHA(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        return (7...40).contains(scalars.count) && scalars.allSatisfy(isASCIIHexDigit)
    }

    public static func isValidGitHubRepository(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let owner = parts[0]
        let repo = parts[1]

        let ownerScalars = owner.unicodeScalars
        guard (1...39).contains(ownerScalars.count),
              let firstOwner = ownerScalars.first,
              let lastOwner = ownerScalars.last,
              isASCIIAlphanumeric(firstOwner),
              isASCIIAlphanumeric(lastOwner),
              ownerScalars.allSatisfy({ isASCIIAlphanumeric($0) || $0 == "-" })
        else {
            return false
        }

        let repoScalars = repo.unicodeScalars
        guard (1...100).contains(repoScalars.count),
              repo != ".",
              repo != "..",
              !repo.contains(".."),
              repoScalars.allSatisfy({ isASCIIAlphanumeric($0) || $0 == "-" || $0 == "_" || $0 == "." })
        else {
            return false
        }

        return true
    }

    private static func validatedDigits(_ value: String?, maxLength: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.unicodeScalars.count <= maxLength,
              trimmed.unicodeScalars.allSatisfy(isASCIIDigit)
        else {
            return nil
        }
        return trimmed
    }

    private static func sanitizeDisplayText(_ value: String?) -> String? {
        guard let raw = value else { return nil }
        let scalars = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func redactIPv4Addresses(in text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![0-9])(?<![0-9]\.)(?:(?:25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])(?![0-9])(?!\.[0-9])"#
        ) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[redacted-ip]")
    }
}

/// Alias matching Issue #81 terminology.
public typealias BuildMetadata = AppBuildMetadata
