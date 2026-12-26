import Foundation

/// Parsed CLI options for `stagecam-sync`.
public struct CLIOptions: Equatable, Sendable {
    public var takePath: String?
    public var clipPaths: [String]
    public var outPath: String?
    public var fps: LTCFrameRate?
    public var masterAudio: String?
    public var angleOverrides: [String: String]
    public var jsonOutput: Bool
    public var plainOutput: Bool
    public var strictTimecode: Bool
    public var maxAudioAnalysisSeconds: Double?
    public var validateFCPXML: Bool
    public var showHelp: Bool
    public var showVersion: Bool

    public init(
        takePath: String? = nil,
        clipPaths: [String] = [],
        outPath: String? = nil,
        fps: LTCFrameRate? = nil,
        masterAudio: String? = nil,
        angleOverrides: [String: String] = [:],
        jsonOutput: Bool = false,
        plainOutput: Bool = false,
        strictTimecode: Bool = false,
        maxAudioAnalysisSeconds: Double? = SyncConfiguration.defaultMaxAudioAnalysisSeconds,
        validateFCPXML: Bool = true,
        showHelp: Bool = false,
        showVersion: Bool = false
    ) {
        self.takePath = takePath
        self.clipPaths = clipPaths
        self.outPath = outPath
        self.fps = fps
        self.masterAudio = masterAudio
        self.angleOverrides = angleOverrides
        self.jsonOutput = jsonOutput
        self.plainOutput = plainOutput
        self.strictTimecode = strictTimecode
        self.maxAudioAnalysisSeconds = maxAudioAnalysisSeconds
        self.validateFCPXML = validateFCPXML
        self.showHelp = showHelp
        self.showVersion = showVersion
    }
}

public enum CLIParseError: Error, LocalizedError, Equatable, Sendable {
    case missingValue(String)
    case unknownFlag(String)
    case invalidValue(flag: String, value: String, hint: String)
    case missingClips
    case conflictingFlags(String)

    public var errorDescription: String? {
        switch self {
        case .missingValue(let flag):
            "Missing value for \(flag). Run `stagecam-sync --help` for usage."
        case .unknownFlag(let flag):
            "Unknown option '\(flag)'. Run `stagecam-sync --help` for supported flags."
        case .invalidValue(let flag, let value, let hint):
            "Invalid value '\(value)' for \(flag). \(hint)"
        case .missingClips:
            "No input clips specified. Pass `--clips <dir-or-file>` (repeatable)."
        case .conflictingFlags(let detail):
            detail
        }
    }
}

/// Structured machine-readable report emitted by `stagecam-sync --json`.
public struct SyncCLIReport: Codable, Equatable, Sendable {
    public let toolVersion: String
    public let fcpxmlVersion: String
    public let validated: Bool
    public let outputPath: String?
    public let plan: SyncPlan

    public init(
        toolVersion: String,
        fcpxmlVersion: String,
        validated: Bool,
        outputPath: String?,
        plan: SyncPlan
    ) {
        self.toolVersion = toolVersion
        self.fcpxmlVersion = fcpxmlVersion
        self.validated = validated
        self.outputPath = outputPath
        self.plan = plan
    }
}

public struct CLIRunResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Pure, testable CLI dispatcher for `stagecam-sync` following `clig.dev` conventions.
public enum StageCamSyncCLI {
    public static let version = "0.6.1"

    public static let conciseUsage = """
    stagecam-sync — deterministic macOS multicam sync & Final Cut Pro FCPXML v1.11 exporter

    Examples:
      stagecam-sync --take show-take.json --clips ./footage --out recital.fcpxml
      stagecam-sync --clips cam1.mov cam2.mov zoom.wav --out sync.fcpxml --json

    Core flags:
      --take <path>     StageCam show-take.json sidecar (camera roles & live cue markers)
      --clips <path...> Media files or directories (repeatable)
      --out <path>      Destination .fcpxml file (or `-` for stdout)
      --json            Emit structured JSON sync report to stdout
      -h, --help        Show full help and options
    """

    public static let fullHelp = """
    stagecam-sync \(version)
    Deterministic macOS post-production sync and Final Cut Pro multicam FCPXML v1.11 exporter.
    Runs 100% locally on macOS (zero network calls, zero GPL/LGPL libraries).

    USAGE
      stagecam-sync [--take <show-take.json>] --clips <path...> [--out <file.fcpxml>] [options]

    EXAMPLES
      # Sync a multi-vendor footage folder with StageCam show-take.json cues
      stagecam-sync --take Take01/show-take.json --clips Take01/Footage --out Take01/multicam.fcpxml

      # Sync individual clips (DJI, Insta360, iPhone, Zoom) and emit a JSON report
      stagecam-sync --clips DJI_0001.MP4 GO3S.MP4 IMG_0012.MOV ZOOM0001.WAV --out sync.fcpxml --json

      # Override timeline frame rate and pin master audio to the Zoom recorder
      stagecam-sync --clips ./clips --fps 29.97 --master-audio Zoom --out show.fcpxml

    OPTIONS
      --take <path>             Path to StageCam show-take.json sidecar
      --clips <path...>         One or more media files or directories (repeatable)
      --out <path>              Output .fcpxml file path (use `-` to write FCPXML to stdout)
      --fps <rate>              Timeline frame rate: 24, 25, 29.97, or 30 (default: auto)
      --master-audio <name>     Prefer angle or filename matching <name> for master audio
      --angle <file=Label>      Override angle label for a specific clip filename (repeatable)
      --json                    Write machine-readable JSON sync report to stdout
      --plain                   Write tab-separated sync summary (one line per segment) to stdout
      --analysis-window <sec>   Max audio seconds analyzed per clip (default: 180; `full` for unbounded)
      --strict-timecode         Keep embedded timecodes even if one diverges from the cluster
      --no-validate             Skip XMLDocument / FCPXML v1.11 DTD validation before writing
      -V, --version             Print version and exit
      -h, --help                Show this help message and exit

    SYNC LAYERS (AUTOMATIC FALLBACK)
      1. Embedded QuickTime/MP4 tmcd/tc64 track, Broadcast Wave bext, or <clip>.tc.json sidecar
      2. Pure-Swift SMPTE 12M LTC audio chirp decode (sub-sample accurate + drift ppm)
      3. Accelerate vDSP overlap-normalized FFT audio waveform cross-correlation
      4. StageCam show-take.json timecode / UTC start fallback

    EXIT CODES
      0  Success
      1  Media inspection, sync, validation, or I/O error
      2  Invalid CLI usage or arguments
    """

    public static func parse(arguments: [String]) throws -> CLIOptions {
        var opts = CLIOptions()

        // `-h` or `--help` anywhere shows full help immediately (per clig.dev).
        if arguments.contains("-h") || arguments.contains("--help") {
            opts.showHelp = true
            return opts
        }
        if arguments.contains("-V") || arguments.contains("--version") {
            opts.showVersion = true
            return opts
        }

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--take":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--take") }
                opts.takePath = arguments[i]
            case "--clips":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--clips") }
                var added = 0
                while i < arguments.count {
                    let candidate = arguments[i]
                    if candidate.hasPrefix("-") && candidate != "-" && added > 0 {
                        i -= 1
                        break
                    }
                    if candidate.hasPrefix("--") && added == 0 {
                        throw CLIParseError.missingValue("--clips")
                    }
                    opts.clipPaths.append(candidate)
                    added += 1
                    i += 1
                }
            case "--out":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--out") }
                opts.outPath = arguments[i]
            case "--fps":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--fps") }
                let raw = arguments[i]
                guard let parsed = LTCFrameRate.parse(raw) else {
                    throw CLIParseError.invalidValue(
                        flag: "--fps",
                        value: raw,
                        hint: "Use one of: 24, 25, 29.97, 30."
                    )
                }
                opts.fps = parsed
            case "--master-audio":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--master-audio") }
                opts.masterAudio = arguments[i]
            case "--angle":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--angle") }
                let raw = arguments[i]
                guard let eq = raw.firstIndex(of: "=") else {
                    throw CLIParseError.invalidValue(
                        flag: "--angle",
                        value: raw,
                        hint: "Format must be <filename>=<Angle Label>."
                    )
                }
                let key = String(raw[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(raw[raw.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !val.isEmpty else {
                    throw CLIParseError.invalidValue(
                        flag: "--angle",
                        value: raw,
                        hint: "Both filename and angle label must be non-empty."
                    )
                }
                opts.angleOverrides[key] = val
            case "--json":
                opts.jsonOutput = true
            case "--plain":
                opts.plainOutput = true
            case "--strict-timecode":
                opts.strictTimecode = true
            case "--analysis-window":
                i += 1
                guard i < arguments.count else { throw CLIParseError.missingValue("--analysis-window") }
                let raw = arguments[i].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if raw == "full" || raw == "none" {
                    opts.maxAudioAnalysisSeconds = nil
                } else if let sec = Double(raw), sec.isFinite, sec > 0, sec <= 86_400.0 {
                    opts.maxAudioAnalysisSeconds = sec
                } else {
                    throw CLIParseError.invalidValue(
                        flag: "--analysis-window",
                        value: arguments[i],
                        hint: "Specify a duration between 0 and 86400 seconds (e.g., 180) or `full`."
                    )
                }
            case "--no-validate":
                opts.validateFCPXML = false
            default:
                if arg.hasPrefix("-") {
                    throw CLIParseError.unknownFlag(arg)
                } else {
                    // Treat stray positional arguments as unknown unless passed via --clips.
                    throw CLIParseError.unknownFlag(arg)
                }
            }
            i += 1
        }

        if opts.jsonOutput && opts.plainOutput {
            throw CLIParseError.conflictingFlags("Cannot combine --json and --plain. Choose one output format.")
        }
        if (opts.jsonOutput || opts.plainOutput) && opts.outPath == "-" {
            let activeFlag = opts.jsonOutput ? "--json" : "--plain"
            throw CLIParseError.conflictingFlags("Cannot combine \(activeFlag) with `--out -` (both write to stdout). Pass a file path to --out.")
        }
        if opts.clipPaths.isEmpty {
            throw CLIParseError.missingClips
        }

        return opts
    }

    public static func run(arguments: [String]) async -> CLIRunResult {
        if arguments.isEmpty {
            return CLIRunResult(exitCode: 2, stdout: "", stderr: conciseUsage + "\n")
        }

        let opts: CLIOptions
        do {
            opts = try parse(arguments: arguments)
        } catch {
            return CLIRunResult(exitCode: 2, stdout: "", stderr: "Error: \(error.localizedDescription)\n")
        }

        if opts.showHelp {
            return CLIRunResult(exitCode: 0, stdout: fullHelp + "\n", stderr: "")
        }
        if opts.showVersion {
            return CLIRunResult(exitCode: 0, stdout: "stagecam-sync \(version)\n", stderr: "")
        }

        do {
            let sidecar: ShowTakeSidecar?
            if let takePath = opts.takePath {
                let takeURL = URL(fileURLWithPath: takePath).standardizedFileURL
                sidecar = try ShowTakeSidecar.load(from: takeURL)
            } else {
                sidecar = nil
            }

            let clipURLs = opts.clipPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            let discoveredClipURLs = try MediaInspector.discoverClips(at: clipURLs)

            // Hard safety guard: never allow `--out` to overwrite any input clip or `--take` sidecar.
            if let outPath = opts.outPath, outPath != "-" {
                let outURL = URL(fileURLWithPath: outPath).standardizedFileURL
                let canonicalOut = outURL.resolvingSymlinksInPath().path
                var protectedPaths: Set<String> = []
                for clip in discoveredClipURLs {
                    let std = clip.standardizedFileURL
                    protectedPaths.insert(std.resolvingSymlinksInPath().path)
                    for sidecarURL in MediaInspector.sidecarCandidateURLs(for: std) {
                        protectedPaths.insert(sidecarURL.standardizedFileURL.resolvingSymlinksInPath().path)
                    }
                }
                for rawClip in clipURLs {
                    protectedPaths.insert(rawClip.resolvingSymlinksInPath().path)
                }
                if let takePath = opts.takePath {
                    let takeCanonical = URL(fileURLWithPath: takePath).standardizedFileURL.resolvingSymlinksInPath().path
                    protectedPaths.insert(takeCanonical)
                }
                if protectedPaths.contains(canonicalOut) {
                    return CLIRunResult(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Error: Refusing to overwrite input file '\(outURL.path)'. Choose a separate destination path for --out.\n"
                    )
                }
            }

            let config = SyncConfiguration(
                targetFrameRate: opts.fps,
                angleNameOverrides: opts.angleOverrides,
                masterAudioPreference: opts.masterAudio,
                maxAudioAnalysisSeconds: opts.maxAudioAnalysisSeconds,
                strictEmbeddedTimecode: opts.strictTimecode
            )

            let plan = try await SyncEngine.synchronize(
                clipURLs: discoveredClipURLs,
                takeSidecar: sidecar,
                configuration: config
            )

            let fcpxml = FCPXMLMulticamExporter.render(plan)
            if opts.validateFCPXML {
                try FCPXMLValidator.validate(fcpxml)
            }

            var stderrLines: [String] = []
            for warning in plan.warnings {
                stderrLines.append("Warning: \(warning)")
            }

            var resolvedOutPath: String?
            if let outPath = opts.outPath, outPath != "-" {
                let outURL = URL(fileURLWithPath: outPath).standardizedFileURL
                let parent = outURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try Data(fcpxml.utf8).write(to: outURL, options: [.atomic])
                resolvedOutPath = outURL.path
            }

            if opts.jsonOutput {
                let report = SyncCLIReport(
                    toolVersion: version,
                    fcpxmlVersion: "1.11",
                    validated: opts.validateFCPXML,
                    outputPath: resolvedOutPath,
                    plan: plan
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let jsonData = try encoder.encode(report)
                let jsonStr = String(decoding: jsonData, as: UTF8.self) + "\n"
                return CLIRunResult(
                    exitCode: 0,
                    stdout: jsonStr,
                    stderr: stderrLines.isEmpty ? "" : stderrLines.joined(separator: "\n") + "\n"
                )
            }

            if opts.plainOutput {
                var rows: [String] = []
                for angle in plan.angles {
                    for seg in angle.segments {
                        rows.append([
                            angle.angleID,
                            angle.name,
                            seg.clip.vendor.rawValue,
                            seg.method.rawValue,
                            "\(seg.offsetFrames)",
                            seg.syncedStartTimecode.formatted,
                            "\(seg.durationFrames)",
                            seg.clip.fileName,
                        ].joined(separator: "\t"))
                    }
                }
                return CLIRunResult(
                    exitCode: 0,
                    stdout: rows.joined(separator: "\n") + "\n",
                    stderr: stderrLines.isEmpty ? "" : stderrLines.joined(separator: "\n") + "\n"
                )
            }

            if opts.outPath == "-" || opts.outPath == nil {
                return CLIRunResult(
                    exitCode: 0,
                    stdout: fcpxml,
                    stderr: stderrLines.isEmpty ? "" : stderrLines.joined(separator: "\n") + "\n"
                )
            }

            let summary = formatHumanSummary(plan: plan, outputPath: resolvedOutPath ?? "")
            return CLIRunResult(
                exitCode: 0,
                stdout: summary,
                stderr: stderrLines.isEmpty ? "" : stderrLines.joined(separator: "\n") + "\n"
            )
        } catch {
            return CLIRunResult(
                exitCode: 1,
                stdout: "",
                stderr: "Error: \(error.localizedDescription)\n"
            )
        }
    }

    private static func formatHumanSummary(plan: SyncPlan, outputPath: String) -> String {
        var lines: [String] = [
            "Synced \(plan.angles.count) angle(s) for \"\(plan.showTitle)\" @ \(plan.frameRate.displayLabel) (tcStart \(plan.timelineStartTimecode.formatted), duration \(plan.totalDurationFrames)f)",
        ]
        for angle in plan.angles {
            for seg in angle.segments {
                let drift = seg.estimatedDriftPPM.map { String(format: " drift=%.1fppm", $0) } ?? ""
                lines.append(
                    "  [\(angle.angleID)] \(angle.name) (\(seg.clip.vendor.displayName)) — offset \(seg.offsetFrames)f (\(seg.syncedStartTimecode.formatted)) via \(seg.method.rawValue)\(drift) — \(seg.clip.fileName)"
                )
            }
        }
        if !plan.markers.isEmpty {
            lines.append("Cue markers: \(plan.markers.count)")
        }
        lines.append("Wrote validated FCPXML v1.11: \(outputPath)")
        return lines.joined(separator: "\n") + "\n"
    }
}
