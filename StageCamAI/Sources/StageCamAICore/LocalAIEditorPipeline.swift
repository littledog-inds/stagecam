import Foundation

/// End-to-end 100% local macOS AI editor pipeline:
/// 1. Validates local `file://` inputs on local volumes (rejecting remote URLs & network mounts).
/// 2. Probes actual local media track metadata (dimensions, frame rate, duration, audio tracks) when files exist.
/// 3. Analyzes every camera angle concurrently via `AngleFrameAnalyzer` (Apple Silicon Vision).
/// 4. Analyzes program/master audio via `AudioActivityAnalyzer` (AVFoundation DSP + SoundAnalysis).
/// 5. Applies strict editorial guardrails via `EditorialPlanner`.
/// 6. Renders non-destructive FCPXML v1.11 via `FCPXMLEditExporter`.
public struct LocalAIEditorPipeline: Sendable {
    public let frameAnalyzer: any AngleFrameAnalyzer
    public let audioAnalyzer: any AudioActivityAnalyzer
    public let planner: EditorialPlanner

    public init(
        frameAnalyzer: any AngleFrameAnalyzer = VisionAngleFrameAnalyzer(),
        audioAnalyzer: any AudioActivityAnalyzer = SoundAnalysisAudioAnalyzer(),
        guardrails: EditorialGuardrailConfig = EditorialGuardrailConfig()
    ) {
        self.frameAnalyzer = frameAnalyzer
        self.audioAnalyzer = audioAnalyzer
        self.planner = EditorialPlanner(config: guardrails)
    }

    public struct RunResult: Equatable, Sendable {
        public var timeline: EditTimeline
        public var fcpxml: String

        public init(timeline: EditTimeline, fcpxml: String) {
            self.timeline = timeline
            self.fcpxml = fcpxml
        }
    }

    /// Executes full local analysis, editorial planning, and FCPXML v1.11 rendering.
    public func run(
        showTitle: String,
        angles: [AngleInput],
        programAudioURL: URL? = nil,
        cueMarkers: [TakeCueMarker] = [],
        frameRate: RationalFrameRate = .fps30,
        sampleIntervalSeconds: Double = 0.5,
        explicitDurationSeconds: Double? = nil
    ) async throws -> RunResult {
        guard !angles.isEmpty else { throw EditorError.noAngles }
        for angle in angles {
            try angle.validateLocalURL()
        }
        if let programAudioURL {
            try LocalStoragePolicy.validateLocalURL(programAudioURL)
        }

        let step = (sampleIntervalSeconds.isFinite && sampleIntervalSeconds > 0) ? sampleIntervalSeconds : 0.5
        let analyzer = self.frameAnalyzer

        // Enrich local media angles with real track dimensions/FPS/audio presence when files exist on disk.
        var enrichedAngles = angles
        for idx in enrichedAngles.indices {
            let url = enrichedAngles[idx].mediaURL
            if FileManager.default.fileExists(atPath: url.path),
               let probed = try? await LocalMediaInspector.inspect(url: url)
            {
                if let w = probed.width, let h = probed.height {
                    enrichedAngles[idx].width = w
                    enrichedAngles[idx].height = h
                }
                if let probedFPS = probed.frameRate {
                    enrichedAngles[idx].frameRate = probedFPS
                }
                if probed.durationSeconds > 0 {
                    enrichedAngles[idx].durationSeconds = probed.durationSeconds
                }
                enrichedAngles[idx].hasAudio = probed.hasAudio
                enrichedAngles[idx].audioChannels = probed.audioChannels
                enrichedAngles[idx].audioSampleRate = probed.audioSampleRate
            }
        }

        let videoTimelines: [String: AngleAnalysisTimeline] = try await withThrowingTaskGroup(
            of: (String, AngleAnalysisTimeline).self
        ) { group in
            for angle in enrichedAngles {
                group.addTask {
                    let timeline = try await analyzer.analyze(angle: angle, sampleIntervalSeconds: step)
                    return (angle.id, timeline)
                }
            }
            var collected: [String: AngleAnalysisTimeline] = [:]
            for try await (id, timeline) in group {
                collected[id] = timeline
            }
            return collected
        }

        // Synchronize actual analyzed durations back into angle metadata for accurate FCPXML asset durations.
        for idx in enrichedAngles.indices {
            if let analyzedDuration = videoTimelines[enrichedAngles[idx].id]?.durationSeconds,
               analyzedDuration > 0,
               enrichedAngles[idx].durationSeconds == nil
            {
                enrichedAngles[idx].durationSeconds = analyzedDuration
            }
        }

        // Build dedicated MasterAudioInput when external program audio is supplied (matching design.md).
        var masterAudio: MasterAudioInput?
        let audioURL: URL
        if let programAudioURL {
            audioURL = programAudioURL
            var channels = 2
            var sampleRate = 48_000
            var duration: Double?
            if FileManager.default.fileExists(atPath: programAudioURL.path),
               let probed = try? await LocalMediaInspector.inspect(url: programAudioURL)
            {
                channels = probed.audioChannels
                sampleRate = probed.audioSampleRate
                if probed.durationSeconds > 0 {
                    duration = probed.durationSeconds
                }
            }
            let audioName = programAudioURL.deletingPathExtension().lastPathComponent
            masterAudio = MasterAudioInput(
                id: uniqueMasterAudioID(excluding: Set(enrichedAngles.map(\.id))),
                displayName: audioName.isEmpty ? "Master Audio" : "Master Audio — \(audioName)",
                mediaURL: programAudioURL,
                durationSeconds: duration,
                audioChannels: channels,
                audioSampleRate: sampleRate
            )
        } else {
            let audioSourceAngle = enrichedAngles.first(where: { $0.isProgramAudio && $0.hasAudio })
                ?? enrichedAngles.first(where: { $0.isWideSafety && $0.hasAudio })
                ?? enrichedAngles.first(where: \.hasAudio)
                ?? enrichedAngles[0]
            audioURL = audioSourceAngle.mediaURL
        }

        let audioTimeline = try await audioAnalyzer.analyze(audioURL: audioURL, windowDurationSeconds: step)
        if masterAudio != nil && masterAudio?.durationSeconds == nil && audioTimeline.durationSeconds > 0 {
            masterAudio?.durationSeconds = audioTimeline.durationSeconds
        }

        let timeline = try planner.plan(
            showTitle: showTitle,
            angles: enrichedAngles,
            videoTimelines: videoTimelines,
            audioTimeline: audioTimeline,
            masterAudio: masterAudio,
            cueMarkers: cueMarkers,
            frameRate: frameRate,
            explicitDurationSeconds: explicitDurationSeconds
        )
        let fcpxml = try FCPXMLEditExporter.render(timeline)
        return RunResult(timeline: timeline, fcpxml: fcpxml)
    }

    private func uniqueMasterAudioID(excluding usedIDs: Set<String>) -> String {
        var candidate = "master-audio"
        var index = 2
        while usedIDs.contains(candidate) {
            candidate = "master-audio-\(index)"
            index += 1
        }
        return candidate
    }
}
