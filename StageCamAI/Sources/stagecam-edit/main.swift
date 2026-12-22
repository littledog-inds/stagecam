import Foundation
import StageCamAICore

@main
struct StageCamEditMain {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            let options = try StageCamEditCLI.parse(args)

            if options.showHelp {
                print(StageCamEditCLI.helpText)
                exit(0)
            }
            if options.showVersion {
                print(StageCamEditCLI.versionString)
                exit(0)
            }

            let takeURL: URL?
            let manifest: TakeSidecarManifest?
            if let takePath = options.takeManifestPath {
                let resolvedTake = try StageCamEditCLI.resolveLocalFileURL(takePath)
                takeURL = resolvedTake
                manifest = try TakeSidecarManifest.load(from: resolvedTake)
            } else {
                takeURL = nil
                manifest = nil
            }

            let angles = try StageCamEditCLI.resolveAngles(
                specs: options.angleSpecs,
                manifest: manifest,
                wideSafetySelector: options.wideSafetySelector
            )

            let programAudioURL: URL?
            if let audioPath = options.programAudioPath {
                programAudioURL = try StageCamEditCLI.resolveLocalFileURL(audioPath)
            } else {
                programAudioURL = nil
            }

            // Guard BEFORE analysis starts: refuse if --out points to any input movie, audio file, or take manifest.
            let outputURL: URL?
            if let outputPath = options.outputPath, outputPath != "-" {
                let resolvedOut = try StageCamEditCLI.resolveLocalFileURL(outputPath)
                var protectedInputs = angles.map(\.mediaURL)
                if let programAudioURL { protectedInputs.append(programAudioURL) }
                if let takeURL { protectedInputs.append(takeURL) }
                try StageCamEditCLI.validateOutputDoesNotOverwriteInputs(
                    outputURL: resolvedOut,
                    inputURLs: protectedInputs
                )
                outputURL = resolvedOut
            } else {
                outputURL = nil
            }

            let frameRate: RationalFrameRate
            if let explicitFPS = options.frameRate {
                frameRate = explicitFPS
            } else if let camFPS = manifest?.cameras.compactMap(\.frameRate).first {
                guard let exact = RationalFrameRate.exact(for: camFPS) else {
                    throw EditorError.unsupportedFrameRate(String(camFPS))
                }
                frameRate = exact
            } else {
                frameRate = .fps30
            }

            let guardrails = EditorialGuardrailConfig(
                minShotDurationSeconds: options.minShotDurationSeconds,
                maxShotDurationSeconds: options.maxShotDurationSeconds,
                sampleStepSeconds: options.sampleIntervalSeconds
            )
            let pipeline = LocalAIEditorPipeline(guardrails: guardrails)
            let result = try await pipeline.run(
                showTitle: manifest?.displayTitle ?? "StageCam Multicam Edit",
                angles: angles,
                programAudioURL: programAudioURL,
                cueMarkers: manifest?.markers ?? [],
                frameRate: frameRate,
                sampleIntervalSeconds: options.sampleIntervalSeconds
            )

            if let outputURL {
                let parentDir = outputURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                try Data(result.fcpxml.utf8).write(to: outputURL, options: [.atomic])
            }

            if options.jsonOutput {
                let summary = CLIJSONSummary(
                    outputPath: outputURL?.path,
                    timeline: result.timeline
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(summary)
                if let json = String(data: data, encoding: .utf8) {
                    print(json)
                }
            } else if outputURL == nil {
                print(result.fcpxml, terminator: "")
            } else if let outPath = options.outputPath {
                let report = result.timeline.guardrailReport
                FileHandle.standardError.write(
                    Data(
                        "Wrote FCPXML v1.11 to \(outPath) (\(report.totalShots) shots, min shot \(String(format: "%.2f", report.shortestShotDurationSeconds))s, 100% offline)\n".utf8
                    )
                )
            }
        } catch {
            FileHandle.standardError.write(Data("stagecam-edit: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
