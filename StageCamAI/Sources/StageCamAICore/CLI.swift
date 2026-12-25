import Foundation

/// Parsed CLI configuration for `stagecam-edit`.
public struct StageCamEditOptions: Equatable, Sendable {
    public var takeManifestPath: String?
    public var angleSpecs: [String]
    public var wideSafetySelector: String?
    public var programAudioPath: String?
    public var outputPath: String?
    public var minShotDurationSeconds: Double
    public var maxShotDurationSeconds: Double
    public var frameRate: RationalFrameRate?
    public var sampleIntervalSeconds: Double
    public var jsonOutput: Bool
    public var showHelp: Bool
    public var showVersion: Bool

    public init(
        takeManifestPath: String? = nil,
        angleSpecs: [String] = [],
        wideSafetySelector: String? = nil,
        programAudioPath: String? = nil,
        outputPath: String? = nil,
        minShotDurationSeconds: Double = 2.5,
        maxShotDurationSeconds: Double = 18.0,
        frameRate: RationalFrameRate? = nil,
        sampleIntervalSeconds: Double = 0.5,
        jsonOutput: Bool = false,
        showHelp: Bool = false,
        showVersion: Bool = false
    ) {
        self.takeManifestPath = takeManifestPath
        self.angleSpecs = angleSpecs
        self.wideSafetySelector = wideSafetySelector
        self.programAudioPath = programAudioPath
        self.outputPath = outputPath
        self.minShotDurationSeconds = minShotDurationSeconds
        self.maxShotDurationSeconds = maxShotDurationSeconds
        self.frameRate = frameRate
        self.sampleIntervalSeconds = sampleIntervalSeconds
        self.jsonOutput = jsonOutput
        self.showHelp = showHelp
        self.showVersion = showVersion
    }
}

/// Structured JSON output payload emitted by `stagecam-edit --json`.
public struct CLIJSONSummary: Codable, Equatable, Sendable {
    public var offlineOnly: Bool
    public var outputPath: String?
    public var showTitle: String
    public var frameRate: RationalFrameRate
    public var totalDurationSeconds: Double
    public var wideSafetyAngleID: String
    public var programAudioAngleID: String?
    public var guardrailReport: GuardrailReport
    public var decisions: [EditDecision]
    public var suppressedCues: [SuppressedCueNote]

    public init(outputPath: String?, timeline: EditTimeline) {
        self.offlineOnly = true
        self.outputPath = outputPath
        self.showTitle = timeline.showTitle
        self.frameRate = timeline.frameRate
        self.totalDurationSeconds = timeline.totalDurationSeconds
        self.wideSafetyAngleID = timeline.wideSafetyAngleID
        self.programAudioAngleID = timeline.programAudioAngleID
        self.guardrailReport = timeline.guardrailReport
        self.decisions = timeline.decisions
        self.suppressedCues = timeline.suppressedCues
    }
}

/// Parser and helper utilities for the `stagecam-edit` macOS CLI.
public enum StageCamEditCLI {
    public static let versionString = "stagecam-edit 0.6.0 (Apple Silicon local AI editor, 100% offline)"

    public static let helpText = """
    stagecam-edit — Local on-device macOS AI multicam editor for StageCam (100% offline)

    USAGE:
      stagecam-edit --angles <spec>[,<spec>...] [--take <show-take.json>] [--out <edit.fcpxml>] [options]

    EXAMPLES:
      stagecam-edit --take show-take.json \\
        --angles wide=cam1_wide.mov,closeup=cam2_p4p.mov,instrument=cam3_piano.mov \\
        --min-shot 2.5 --out recital-ai-edit.fcpxml

      stagecam-edit --angles "Pocket3:wide=p3.mov,Pocket4P:closeup=p4p.mov" --out edit.fcpxml --json

    OPTIONS:
      --take <path>             Path to StageCam show-take.json sidecar (loads title, cameras, live Mark cues)
      --angles <spec>           Comma-separated or repeatable angle specs:
                                  <path> | <role>=<path> | <name>:<role>=<path>
                                Roles: wide, closeup, medium, instrument, handheld, stage-left, stage-right
      --out <path>              Output FCPXML v1.11 file path (use '-' for stdout)
      --min-shot <seconds>      Minimum shot duration floor in seconds (default: 2.5)
      --max-shot <seconds>      Soft maximum shot duration in seconds (default: 18.0)
      --wide <id-or-name>       Explicitly designate the wide-angle safety fallback camera
      --audio <path>            Optional local master audio file path (WAV/MOV/M4A)
      --fps <rate>              Timeline frame rate: 23.976, 24, 25, 29.97, 30, 50, 59.94, 60 (default: 30)
      --sample-interval <sec>   Analysis sample cadence in seconds (default: 0.5)
      --json                    Print structured JSON edit timeline and guardrail report to stdout
      -h, --help                Show this help text and exit 0
      --version                 Show version information and exit 0

    GUARDRAILS & PRIVACY:
      - Runs 100% locally on Apple Silicon macOS (Vision + SoundAnalysis + AVFoundation).
      - Makes zero outbound network calls and rejects remote URLs or network-mounted volumes.
      - Enforces minimum shot duration, audio-led cuts, wide-angle safety fallback, and live cue priority.
      - Exports non-destructive Final Cut Pro FCPXML v1.11 referencing original clips with review markers.
    """

    /// Parses CLI arguments (excluding argv[0]). Both `-h` and `--help` always show full help regardless of other flags.
    public static func parse(_ arguments: [String]) throws -> StageCamEditOptions {
        if arguments.contains("-h") || arguments.contains("--help") {
            return StageCamEditOptions(showHelp: true)
        }
        if arguments.contains("--version") {
            return StageCamEditOptions(showVersion: true)
        }
        if arguments.isEmpty {
            throw EditorError.invalidCLIArgument("Missing required --angles option. Run 'stagecam-edit --help' for usage.")
        }

        var options = StageCamEditOptions()
        var index = 0

        func nextValue(for flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw EditorError.invalidCLIArgument("Missing value for \(flag). Run 'stagecam-edit --help' for usage.")
            }
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--take":
                options.takeManifestPath = try nextValue(for: "--take")
            case "--angles", "--angle":
                let raw = try nextValue(for: arg)
                let parts = raw
                    .split(separator: ",", omittingEmptySubsequences: true)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                options.angleSpecs.append(contentsOf: parts)
            case "--wide":
                options.wideSafetySelector = try nextValue(for: "--wide")
            case "--audio":
                options.programAudioPath = try nextValue(for: "--audio")
            case "--out", "-o":
                options.outputPath = try nextValue(for: arg)
            case "--min-shot":
                let raw = try nextValue(for: "--min-shot")
                guard let value = Double(raw), value.isFinite, value > 0 else {
                    throw EditorError.invalidCLIArgument("Invalid --min-shot value '\(raw)'. Expected a positive number of seconds.")
                }
                options.minShotDurationSeconds = value
            case "--max-shot":
                let raw = try nextValue(for: "--max-shot")
                guard let value = Double(raw), value.isFinite, value > 0 else {
                    throw EditorError.invalidCLIArgument("Invalid --max-shot value '\(raw)'. Expected a positive number of seconds.")
                }
                options.maxShotDurationSeconds = value
            case "--fps":
                let raw = try nextValue(for: "--fps")
                options.frameRate = try RationalFrameRate.parseStrict(raw)
            case "--sample-interval":
                let raw = try nextValue(for: "--sample-interval")
                guard let value = Double(raw), value.isFinite, value > 0 else {
                    throw EditorError.invalidCLIArgument("Invalid --sample-interval value '\(raw)'. Expected a positive number of seconds.")
                }
                options.sampleIntervalSeconds = value
            case "--json":
                options.jsonOutput = true
            default:
                throw EditorError.invalidCLIArgument("Unknown argument '\(arg)'. Run 'stagecam-edit --help' for usage.")
            }
            index += 1
        }

        if options.angleSpecs.isEmpty {
            throw EditorError.invalidCLIArgument("At least one angle must be specified via --angles. Run 'stagecam-edit --help' for usage.")
        }
        if options.maxShotDurationSeconds < options.minShotDurationSeconds {
            options.maxShotDurationSeconds = max(options.minShotDurationSeconds, options.maxShotDurationSeconds)
        }
        if options.jsonOutput, options.outputPath == "-" {
            throw EditorError.invalidCLIArgument("Cannot combine --json with '--out -' (both write to stdout). Pass a file path to --out.")
        }

        return options
    }

    /// Ensures the FCPXML output path cannot overwrite any input video clip, master audio file, or take manifest.
    public static func validateOutputDoesNotOverwriteInputs(
        outputURL: URL,
        inputURLs: [URL],
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws {
        try LocalStoragePolicy.validateLocalURL(outputURL, volumeLocalityProbe: volumeLocalityProbe)
        let canonicalOutput = canonicalPath(for: outputURL)
        for input in inputURLs {
            if canonicalPath(for: input) == canonicalOutput {
                throw EditorError.outputOverwritesInput(outputURL.path)
            }
        }
    }

    /// Converts CLI angle specs into validated local `AngleInput` values, enriching with `TakeSidecarManifest` metadata when available.
    public static func resolveAngles(
        specs: [String],
        manifest: TakeSidecarManifest?,
        wideSafetySelector: String?,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws -> [AngleInput] {
        guard !specs.isEmpty else { throw EditorError.noAngles }

        var angles: [AngleInput] = []
        var usedIDs = Set<String>()

        for (index, rawSpec) in specs.enumerated() {
            let (explicitName, explicitRoleText, pathString) = splitAngleSpec(rawSpec)
            let url = try resolveLocalFileURL(
                pathString,
                relativeTo: workingDirectory,
                volumeLocalityProbe: volumeLocalityProbe
            )
            let stem = url.deletingPathExtension().lastPathComponent
            let baseName = explicitName ?? (stem.isEmpty ? "Angle \(index + 1)" : stem)

            let matchedCam = matchSidecarCamera(
                baseName: baseName,
                explicitRoleText: explicitRoleText,
                in: manifest?.cameras ?? []
            )

            let roleSource = explicitRoleText ?? matchedCam?.role ?? baseName
            let inferred = AngleRole.infer(from: roleSource)
            let displayName = explicitName ?? matchedCam?.angleDisplayName ?? baseName

            var candidateID = sanitizeIdentifier(explicitName ?? matchedCam?.nickname ?? stem, fallback: "angle-\(index + 1)")
            var suffix = 2
            while usedIDs.contains(candidateID) {
                candidateID = "\(sanitizeIdentifier(stem, fallback: "angle"))-\(suffix)"
                suffix += 1
            }
            usedIDs.insert(candidateID)

            angles.append(
                AngleInput(
                    id: candidateID,
                    displayName: displayName,
                    role: inferred.role,
                    isWideSafety: inferred.isWideSafety,
                    isProgramAudio: index == 0,
                    mediaURL: url,
                    frameRate: matchedCam?.frameRate ?? 30.0
                )
            )
        }

        // Apply explicit --wide selector with exact-match priority and ambiguity rejection.
        // If no angle was explicitly marked wide, prefer a non-closeup fallback angle rather than blindly marking a close-up wide.
        if let selector = wideSafetySelector?.trimmingCharacters(in: .whitespacesAndNewlines), !selector.isEmpty {
            let matchIdx = try resolveWideSafetyIndex(selector: selector, angles: angles)
            for i in angles.indices {
                angles[i].isWideSafety = (i == matchIdx)
            }
        } else if !angles.contains(where: \.isWideSafety) {
            if let nonCloseUpIdx = angles.firstIndex(where: { $0.role != .closeUp }) {
                angles[nonCloseUpIdx].isWideSafety = true
            }
        }

        return angles
    }

    private static func matchSidecarCamera(
        baseName: String,
        explicitRoleText: String?,
        in cameras: [TakeCameraMetadata]
    ) -> TakeCameraMetadata? {
        guard !cameras.isEmpty else { return nil }
        // 1. Exact nickname match first.
        if let exactNick = cameras.first(where: { $0.nickname.caseInsensitiveCompare(baseName) == .orderedSame }) {
            return exactNick
        }
        // 2. Exact non-empty role match.
        if let role = explicitRoleText?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
            let roleMatches = cameras.filter {
                !$0.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.role.caseInsensitiveCompare(role) == .orderedSame
            }
            if roleMatches.count == 1 {
                return roleMatches[0]
            }
        }
        // 3. Unique partial nickname match.
        let partialMatches = cameras.filter {
            !$0.nickname.isEmpty && baseName.localizedCaseInsensitiveContains($0.nickname)
        }
        return partialMatches.count == 1 ? partialMatches[0] : nil
    }

    /// Resolves a local file path or `file://` URL on a local volume, rejecting remote network schemes or network mounts.
    public static func resolveLocalFileURL(
        _ rawPath: String,
        relativeTo baseDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EditorError.invalidCLIArgument("Empty media path.")
        }
        let resolved: URL
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed), url.isFileURL else {
                throw EditorError.nonLocalMediaURL(trimmed)
            }
            resolved = url.standardizedFileURL
        } else if trimmed.hasPrefix("/") {
            resolved = URL(fileURLWithPath: trimmed).standardizedFileURL
        } else {
            resolved = URL(fileURLWithPath: trimmed, relativeTo: baseDirectory).standardizedFileURL
        }
        try LocalStoragePolicy.validateLocalURL(resolved, volumeLocalityProbe: volumeLocalityProbe)
        return resolved
    }

    private static func resolveWideSafetyIndex(selector: String, angles: [AngleInput]) throws -> Int {
        let lower = selector.lowercased()

        // 1. Exact ID match.
        let exactIDMatches = angles.indices.filter { angles[$0].id.lowercased() == lower }
        if exactIDMatches.count == 1 { return exactIDMatches[0] }

        // 2. Exact displayName match.
        let exactNameMatches = angles.indices.filter { angles[$0].displayName.lowercased() == lower }
        if exactNameMatches.count == 1 { return exactNameMatches[0] }
        if exactNameMatches.count > 1 {
            throw EditorError.invalidCLIArgument("Wide safety selector '\(selector)' matched multiple angles by name; specify an exact angle ID.")
        }

        // 3. Exact role match (must be unique).
        let exactRoleMatches = angles.indices.filter { angles[$0].role.rawValue.lowercased() == lower }
        if exactRoleMatches.count == 1 { return exactRoleMatches[0] }
        if exactRoleMatches.count > 1 {
            let names = exactRoleMatches.map { angles[$0].displayName }.joined(separator: ", ")
            throw EditorError.invalidCLIArgument("Wide safety selector '\(selector)' is ambiguous across role matches (\(names)); specify an exact angle name or ID.")
        }

        // 4. Unique partial displayName match.
        let partialMatches = angles.indices.filter { angles[$0].displayName.lowercased().contains(lower) }
        if partialMatches.count == 1 { return partialMatches[0] }
        if partialMatches.count > 1 {
            let names = partialMatches.map { angles[$0].displayName }.joined(separator: ", ")
            throw EditorError.invalidCLIArgument("Wide safety selector '\(selector)' is ambiguous across partial matches (\(names)); specify an exact angle name or ID.")
        }

        throw EditorError.invalidCLIArgument("Wide safety angle '\(selector)' did not match any provided --angles entry.")
    }

    private static func canonicalPath(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        if FileManager.default.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().path
        }
        let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(standardized.lastPathComponent).path
    }

    private static func splitAngleSpec(_ spec: String) -> (name: String?, role: String?, path: String) {
        guard let eqIndex = spec.firstIndex(of: "=") else {
            return (nil, nil, spec)
        }
        let lhs = String(spec[..<eqIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = String(spec[spec.index(after: eqIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let colonIndex = lhs.firstIndex(of: ":") {
            let name = String(lhs[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let role = String(lhs[lhs.index(after: colonIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (name.isEmpty ? nil : name, role.isEmpty ? nil : role, rhs)
        }
        return (nil, lhs.isEmpty ? nil : lhs, rhs)
    }

    private static func sanitizeIdentifier(_ raw: String, fallback: String) -> String {
        let allowed = raw.lowercased().map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") {
                return ch
            }
            return "-"
        }
        let collapsed = String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? fallback : collapsed
    }
}
