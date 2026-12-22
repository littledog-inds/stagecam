import Foundation

/// Configurable editorial guardrails enforced deterministically by `EditorialPlanner`.
public struct EditorialGuardrailConfig: Codable, Equatable, Sendable {
    /// Minimum allowed shot length in seconds (default 2.5 s) to prevent rapid-fire strobe cuts.
    public var minShotDurationSeconds: Double
    /// Soft maximum shot length in seconds before preferring an editorial refresh on the next safe cue/transition.
    public var maxShotDurationSeconds: Double
    /// Evaluation cadence in seconds for regular timeline scanning.
    public var sampleStepSeconds: Double
    /// Minimum normalized Laplacian sharpness (`0...1`) required to keep or enter a camera angle.
    public var minSharpness: Double
    /// Maximum allowed occlusion score (`0...1`) before triggering safety fallback.
    public var maxOcclusion: Double
    /// Minimum visual analysis confidence (`0...1`) required for a camera angle.
    public var minConfidence: Double
    /// Minimum subject framing score (`0...1`) required for a non-wide angle.
    public var minFramingScore: Double
    /// Maximum frame-to-frame motion magnitude (`0...1`) before treating a tight shot as unstable.
    public var maxMotionMagnitude: Double
    /// When true, `.closeUp` angles must detect at least one face in frame to remain safe.
    public var requireFaceForTightShots: Bool
    /// Minimum score improvement required to switch angles on a discretionary audio transition.
    public var switchHysteresisMargin: Double
    /// Minimum applause confidence (`0...1`) to trigger an applause-led cut to the wide safety angle.
    public var applauseThreshold: Double
    /// When true, applause transitions favor switching to and holding the designated wide safety angle.
    public var preferWideOnApplause: Bool
    /// When true, discretionary cuts before `maxShotDurationSeconds` require an audio transition.
    public var requireAudioTransitionForDiscretionaryCuts: Bool
    /// When true, live `show-take.json` cue markers reserve the upcoming window and cut at exact cue frames.
    public var strictlyHonorLiveCues: Bool

    public init(
        minShotDurationSeconds: Double = 2.5,
        maxShotDurationSeconds: Double = 18.0,
        sampleStepSeconds: Double = 0.5,
        minSharpness: Double = 0.35,
        maxOcclusion: Double = 0.45,
        minConfidence: Double = 0.40,
        minFramingScore: Double = 0.30,
        maxMotionMagnitude: Double = 0.75,
        requireFaceForTightShots: Bool = true,
        switchHysteresisMargin: Double = 0.12,
        applauseThreshold: Double = 0.65,
        preferWideOnApplause: Bool = true,
        requireAudioTransitionForDiscretionaryCuts: Bool = true,
        strictlyHonorLiveCues: Bool = true
    ) {
        self.minShotDurationSeconds = minShotDurationSeconds
        self.maxShotDurationSeconds = maxShotDurationSeconds
        self.sampleStepSeconds = sampleStepSeconds
        self.minSharpness = minSharpness
        self.maxOcclusion = maxOcclusion
        self.minConfidence = minConfidence
        self.minFramingScore = minFramingScore
        self.maxMotionMagnitude = maxMotionMagnitude
        self.requireFaceForTightShots = requireFaceForTightShots
        self.switchHysteresisMargin = switchHysteresisMargin
        self.applauseThreshold = applauseThreshold
        self.preferWideOnApplause = preferWideOnApplause
        self.requireAudioTransitionForDiscretionaryCuts = requireAudioTransitionForDiscretionaryCuts
        self.strictlyHonorLiveCues = strictlyHonorLiveCues
    }

    public func validate() throws {
        guard minShotDurationSeconds.isFinite, minShotDurationSeconds > 0 else {
            throw EditorError.invalidGuardrailConfig("minShotDurationSeconds must be > 0.")
        }
        guard maxShotDurationSeconds.isFinite, maxShotDurationSeconds >= minShotDurationSeconds else {
            throw EditorError.invalidGuardrailConfig("maxShotDurationSeconds must be >= minShotDurationSeconds.")
        }
        guard sampleStepSeconds.isFinite, sampleStepSeconds > 0 else {
            throw EditorError.invalidGuardrailConfig("sampleStepSeconds must be > 0.")
        }
        for (name, value) in [
            ("minSharpness", minSharpness),
            ("maxOcclusion", maxOcclusion),
            ("minConfidence", minConfidence),
            ("minFramingScore", minFramingScore),
            ("maxMotionMagnitude", maxMotionMagnitude),
            ("applauseThreshold", applauseThreshold),
        ] {
            guard value.isFinite, (0.0...1.0).contains(value) else {
                throw EditorError.invalidGuardrailConfig("\(name) must be in 0.0...1.0.")
            }
        }
        guard switchHysteresisMargin.isFinite, switchHysteresisMargin >= 0 else {
            throw EditorError.invalidGuardrailConfig("switchHysteresisMargin must be >= 0.")
        }
    }
}

/// Deterministic local editorial planner enforcing StageCam's four Phase 2b guardrails:
/// 1. Minimum shot duration floor (no rapid-fire strobe cuts).
/// 2. Audio-led cuts on beats, phrase boundaries, applause, and speech transitions.
/// 3. Wide-angle safety fallback whenever tight angles lose framing, blur, occlude, or drop confidence.
/// 4. Live cue marker priority from `show-take.json` at exact rational frame timestamps.
public struct EditorialPlanner: Sendable {
    public let config: EditorialGuardrailConfig

    public init(config: EditorialGuardrailConfig = EditorialGuardrailConfig()) {
        self.config = config
    }

    public func plan(
        showTitle: String,
        angles: [AngleInput],
        videoTimelines: [String: AngleAnalysisTimeline],
        audioTimeline: AudioAnalysisTimeline,
        masterAudio: MasterAudioInput? = nil,
        cueMarkers: [TakeCueMarker] = [],
        frameRate: RationalFrameRate = .fps30,
        explicitDurationSeconds: Double? = nil
    ) throws -> EditTimeline {
        try config.validate()
        guard !angles.isEmpty else { throw EditorError.noAngles }

        var seenIDs = Set<String>()
        for angle in angles {
            try angle.validateLocalURL()
            guard seenIDs.insert(angle.id).inserted else {
                throw EditorError.duplicateAngleID(angle.id)
            }
        }
        if let masterAudio {
            try masterAudio.validateLocalURL()
            guard !seenIDs.contains(masterAudio.id) else {
                throw EditorError.duplicateAngleID(masterAudio.id)
            }
        }
        var seenCueIDs = Set<UUID>()
        for cue in cueMarkers {
            guard seenCueIDs.insert(cue.id).inserted else {
                throw EditorError.duplicateCueID(cue.id)
            }
        }

        let wideSafetyAngle = angles.first(where: \.isWideSafety)
            ?? angles.first(where: { $0.role == .wideSafety })
            ?? angles.first(where: { $0.role != .closeUp })
            ?? angles[0]

        let inferredDuration = resolveDurationSeconds(
            explicit: explicitDurationSeconds,
            angles: angles,
            videoTimelines: videoTimelines,
            audioTimeline: audioTimeline
        )
        guard inferredDuration.isFinite, inferredDuration > 0 else {
            throw EditorError.invalidTimelineDuration(inferredDuration)
        }

        let totalFrames = max(1, frameRate.ceilingFrames(forSeconds: inferredDuration))
        let totalDurationSeconds = frameRate.seconds(forFrames: totalFrames)
        let lastVisibleFrameSeconds = frameRate.seconds(forFrames: max(0, totalFrames - 1))
        let minShotFrames = max(1, frameRate.ceilingFrames(forSeconds: config.minShotDurationSeconds))
        let maxShotFrames = max(minShotFrames, frameRate.ceilingFrames(forSeconds: config.maxShotDurationSeconds))

        var warnings: [String] = []
        let (programAudioAngleID, programAudioOffsetSeconds) = resolveProgramAudio(
            masterAudio: masterAudio,
            angles: angles,
            wideSafetyAngle: wideSafetyAngle,
            videoTimelines: videoTimelines,
            audioTimeline: audioTimeline,
            requiredEndSeconds: lastVisibleFrameSeconds,
            warnings: &warnings
        )

        let sortedCues = cueMarkers
            .filter { $0.elapsedSeconds >= 0 && $0.elapsedSeconds <= totalDurationSeconds + 1e-6 }
            .sorted { lhs, rhs in
                if lhs.elapsedSeconds != rhs.elapsedSeconds {
                    return lhs.elapsedSeconds < rhs.elapsedSeconds
                }
                return lhs.label < rhs.label
            }

        var suppressedCues: [SuppressedCueNote] = []

        var cuesByFrame: [Int: [TakeCueMarker]] = [:]
        for cue in sortedCues {
            if cue.isBadTake {
                suppressedCues.append(
                    SuppressedCueNote(
                        cueID: cue.id,
                        label: cue.label,
                        elapsedSeconds: cue.elapsedSeconds,
                        reason: "Bad Take marker excluded from automatic cut decisions; preserved as FCPXML review marker."
                    )
                )
                continue
            }
            let cueFrame = min(totalFrames - 1, max(0, frameRate.frameIndex(forSeconds: cue.elapsedSeconds)))
            cuesByFrame[cueFrame, default: []].append(cue)
        }

        let candidateFrames = buildCandidateFrames(
            totalFrames: totalFrames,
            minShotFrames: minShotFrames,
            frameRate: frameRate,
            angles: angles,
            videoTimelines: videoTimelines,
            audioTimeline: audioTimeline,
            programAudioOffsetSeconds: programAudioOffsetSeconds,
            cueFrames: Array(cuesByFrame.keys)
        )

        // Select the opening shot at frame 0.
        let openingCue = cuesByFrame[0]?.first
        let openingSelection = selectOpeningAngle(
            angles: angles,
            wideSafetyAngle: wideSafetyAngle,
            videoTimelines: videoTimelines,
            openingCue: openingCue,
            minShotFrames: min(minShotFrames, totalFrames),
            totalFrames: totalFrames,
            frameRate: frameRate,
            suppressedCues: &suppressedCues,
            warnings: &warnings
        )

        var activeAngle = openingSelection.angle
        var activeStartFrame = 0
        var activeReason: CutReason = openingSelection.reason
        var activeRationale = openingSelection.rationale
        var activeConfidence = openingSelection.confidence
        var decisions: [EditDecision] = []
        var liveCueHonoredCount = 0

        if let openingCues = cuesByFrame[0], !openingCues.isEmpty {
            if case .liveCuePriority = openingSelection.reason {
                liveCueHonoredCount += 1
            }
            for extraCue in openingCues.dropFirst() {
                suppressedCues.append(
                    SuppressedCueNote(
                        cueID: extraCue.id,
                        label: extraCue.label,
                        elapsedSeconds: extraCue.elapsedSeconds,
                        reason: "Co-located at frame 0 with earlier live cue; preserved as FCPXML marker."
                    )
                )
            }
        }

        let audioTolerance = max(config.sampleStepSeconds * 0.55, frameRate.frameDurationSeconds * 2.0)

        for frame in candidateFrames where frame > 0 && frame < totalFrames {
            let t = frameRate.seconds(forFrames: frame)
            let elapsedFrames = frame - activeStartFrame
            let remainingFrames = totalFrames - frame
            let cuesAtFrame = cuesByFrame[frame] ?? []

            // Tail guard: never create a trailing shot shorter than the minimum shot floor.
            if remainingFrames < minShotFrames {
                for cue in cuesAtFrame {
                    suppressedCues.append(
                        SuppressedCueNote(
                            cueID: cue.id,
                            label: cue.label,
                            elapsedSeconds: cue.elapsedSeconds,
                            reason: "Within \(String(format: "%.2f", config.minShotDurationSeconds))s of timeline end; preserved as FCPXML marker without creating a sub-floor trailing shot."
                        )
                    )
                }
                continue
            }

            // Priority 1: Live cue marker priority.
            if config.strictlyHonorLiveCues, !cuesAtFrame.isEmpty {
                let primaryCue = cuesAtFrame[0]
                if elapsedFrames < minShotFrames {
                    for cue in cuesAtFrame {
                        suppressedCues.append(
                            SuppressedCueNote(
                                cueID: cue.id,
                                label: cue.label,
                                elapsedSeconds: cue.elapsedSeconds,
                                reason: "Suppressed cut to uphold minimum shot duration floor (\(String(format: "%.2f", config.minShotDurationSeconds))s); preserved as FCPXML marker."
                            )
                        )
                    }
                } else {
                    let chosen = selectAngleForLiveCue(
                        cue: primaryCue,
                        currentAngle: activeAngle,
                        angles: angles,
                        wideSafetyAngle: wideSafetyAngle,
                        videoTimelines: videoTimelines,
                        atFrame: frame,
                        minShotFrames: minShotFrames,
                        totalFrames: totalFrames,
                        frameRate: frameRate,
                        warnings: &warnings
                    )
                    if chosen.angle.id != activeAngle.id {
                        decisions.append(
                            makeDecision(
                                angle: activeAngle,
                                startFrame: activeStartFrame,
                                endFrame: frame,
                                frameRate: frameRate,
                                reason: activeReason,
                                rationale: activeRationale,
                                confidence: activeConfidence
                            )
                        )
                        activeAngle = chosen.angle
                        activeStartFrame = frame
                        activeReason = .liveCuePriority(label: primaryCue.label, note: primaryCue.note)
                        activeRationale = chosen.rationale
                        activeConfidence = chosen.confidence
                        liveCueHonoredCount += 1
                    } else {
                        liveCueHonoredCount += 1
                    }

                    for extraCue in cuesAtFrame.dropFirst() {
                        suppressedCues.append(
                            SuppressedCueNote(
                                cueID: extraCue.id,
                                label: extraCue.label,
                                elapsedSeconds: extraCue.elapsedSeconds,
                                reason: "Multiple cues on the same frame; preserved as FCPXML marker."
                            )
                        )
                    }
                    continue
                }
            }

            // Hard minimum shot duration floor for all subsequent guardrails.
            guard elapsedFrames >= minShotFrames else {
                continue
            }

            // Priority 2: Safety fallback whenever the active angle fails safety now OR will fail/run out of footage
            // inside the final unrecoverable tail window (before no legal cut remains).
            let immediateFailure = safetyFailure(
                for: activeAngle,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                at: t
            )
            let upcomingTailFailure: SafetyFailureReason? = (immediateFailure == nil && remainingFrames < 2 * minShotFrames)
                ? firstFailureInWindow(
                    for: activeAngle,
                    wideSafetyID: wideSafetyAngle.id,
                    videoTimelines: videoTimelines,
                    startFrame: frame,
                    endFrameExclusive: totalFrames,
                    frameRate: frameRate
                )
                : nil

            if let failure = immediateFailure ?? upcomingTailFailure {
                let fallback = selectSafeFallbackAngle(
                    excluding: activeAngle.id,
                    angles: angles,
                    wideSafetyAngle: wideSafetyAngle,
                    videoTimelines: videoTimelines,
                    atFrame: frame,
                    minShotFrames: minShotFrames,
                    totalFrames: totalFrames,
                    frameRate: frameRate,
                    trigger: failure,
                    failedAngleName: activeAngle.displayName,
                    warnings: &warnings
                )
                if let fallback, fallback.angle.id != activeAngle.id {
                    decisions.append(
                        makeDecision(
                            angle: activeAngle,
                            startFrame: activeStartFrame,
                            endFrame: frame,
                            frameRate: frameRate,
                            reason: activeReason,
                            rationale: activeRationale,
                            confidence: activeConfidence
                        )
                    )
                    activeAngle = fallback.angle
                    activeStartFrame = frame
                    activeReason = .wideSafetyFallback(trigger: failure)
                    activeRationale = fallback.rationale
                    activeConfidence = fallback.confidence
                    continue
                }
            }

            // Lookahead cue reservation: avoid discretionary cuts that would block an imminent live cue.
            if config.strictlyHonorLiveCues,
               hasUpcomingCueWithinWindow(
                   currentFrame: frame,
                   windowFrames: minShotFrames,
                   totalFrames: totalFrames,
                   minTailFrames: minShotFrames,
                   cuesByFrame: cuesByFrame
               )
            {
                continue
            }

            // Priority 3: Audio-led cuts (applause, phrase boundary, speech transition, beat onset) aligned by audio offset.
            let audioSourceTime = t - programAudioOffsetSeconds
            let audioSample = audioTimeline.sample(near: audioSourceTime, toleranceSeconds: audioTolerance)
            if let audioTransition = selectAudioTransition(from: audioSample) {
                if audioTransition == .applause, config.preferWideOnApplause {
                    let wideUsable = isSafeThroughoutWindow(
                        angle: wideSafetyAngle,
                        wideSafetyID: wideSafetyAngle.id,
                        videoTimelines: videoTimelines,
                        startFrame: frame,
                        minShotFrames: minShotFrames,
                        totalFrames: totalFrames,
                        frameRate: frameRate
                    )
                    if activeAngle.id == wideSafetyAngle.id && wideUsable {
                        // Hold the wide safety angle during sustained applause rather than bouncing back to tight.
                        continue
                    }
                    if activeAngle.id != wideSafetyAngle.id && wideUsable {
                        decisions.append(
                            makeDecision(
                                angle: activeAngle,
                                startFrame: activeStartFrame,
                                endFrame: frame,
                                frameRate: frameRate,
                                reason: activeReason,
                                rationale: activeRationale,
                                confidence: activeConfidence
                            )
                        )
                        activeAngle = wideSafetyAngle
                        activeStartFrame = frame
                        activeReason = .audioLedCut(kind: .applause)
                        activeRationale = "Cut to wide safety angle '\(wideSafetyAngle.displayName)' on audience applause."
                        activeConfidence = sampleConfidence(for: wideSafetyAngle, videoTimelines: videoTimelines, at: t)
                        continue
                    }
                }

                if let target = bestSafeAlternative(
                    currentAngle: activeAngle,
                    angles: angles,
                    wideSafetyAngle: wideSafetyAngle,
                    videoTimelines: videoTimelines,
                    atFrame: frame,
                    minShotFrames: minShotFrames,
                    totalFrames: totalFrames,
                    frameRate: frameRate,
                    requireScoreAdvantage: elapsedFrames < maxShotFrames
                ) {
                    decisions.append(
                        makeDecision(
                            angle: activeAngle,
                            startFrame: activeStartFrame,
                            endFrame: frame,
                            frameRate: frameRate,
                            reason: activeReason,
                            rationale: activeRationale,
                            confidence: activeConfidence
                        )
                    )
                    activeAngle = target.angle
                    activeStartFrame = frame
                    activeReason = .audioLedCut(kind: audioTransition)
                    activeRationale = "Audio-led cut on \(audioTransition.displayLabel) to '\(target.angle.displayName)' (score \(String(format: "%.2f", target.score)) vs \(String(format: "%.2f", target.previousScore)))."
                    activeConfidence = target.confidence
                    continue
                }
            }

            // Priority 4: Soft max-shot editorial refresh when audio transitions are sparse.
            let refreshThresholdFrames = config.requireAudioTransitionForDiscretionaryCuts
                ? Int((Double(maxShotFrames) * 1.5).rounded())
                : maxShotFrames
            if elapsedFrames >= refreshThresholdFrames,
               let target = bestSafeAlternative(
                   currentAngle: activeAngle,
                   angles: angles,
                   wideSafetyAngle: wideSafetyAngle,
                   videoTimelines: videoTimelines,
                   atFrame: frame,
                   minShotFrames: minShotFrames,
                   totalFrames: totalFrames,
                   frameRate: frameRate,
                   requireScoreAdvantage: false
               )
            {
                decisions.append(
                    makeDecision(
                        angle: activeAngle,
                        startFrame: activeStartFrame,
                        endFrame: frame,
                        frameRate: frameRate,
                        reason: activeReason,
                        rationale: activeRationale,
                        confidence: activeConfidence
                    )
                )
                activeAngle = target.angle
                activeStartFrame = frame
                activeReason = .editorialRefresh
                activeRationale = "Refreshed long shot (\(String(format: "%.1f", frameRate.seconds(forFrames: elapsedFrames)))s) to '\(target.angle.displayName)'."
                activeConfidence = target.confidence
            }
        }

        // Close final shot cleanly at totalFrames.
        decisions.append(
            makeDecision(
                angle: activeAngle,
                startFrame: activeStartFrame,
                endFrame: totalFrames,
                frameRate: frameRate,
                reason: activeReason,
                rationale: activeRationale,
                confidence: activeConfidence
            )
        )

        let durations = decisions.map(\.durationSeconds)
        let shortest = durations.min() ?? 0
        let longest = durations.max() ?? 0
        var audioLedCount = 0
        var safetyFallbackCount = 0
        var refreshCount = 0
        for decision in decisions {
            switch decision.reason {
            case .audioLedCut: audioLedCount += 1
            case .wideSafetyFallback: safetyFallbackCount += 1
            case .editorialRefresh: refreshCount += 1
            case .openingShot, .liveCuePriority: break
            }
        }

        let report = GuardrailReport(
            offlineOnlyExecution: true,
            configuredMinShotDurationSeconds: config.minShotDurationSeconds,
            shortestShotDurationSeconds: shortest,
            longestShotDurationSeconds: longest,
            totalShots: decisions.count,
            audioLedCutCount: audioLedCount,
            wideSafetyFallbackCount: safetyFallbackCount,
            liveCueHonoredCount: liveCueHonoredCount,
            liveCueSuppressedCount: suppressedCues.count,
            editorialRefreshCount: refreshCount,
            warnings: deduplicatePreservingOrder(warnings)
        )

        return EditTimeline(
            showTitle: showTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled Show" : showTitle,
            frameRate: frameRate,
            totalFrames: totalFrames,
            totalDurationSeconds: totalDurationSeconds,
            angles: angles,
            masterAudio: masterAudio,
            programAudioAngleID: programAudioAngleID,
            wideSafetyAngleID: wideSafetyAngle.id,
            decisions: decisions,
            cueMarkers: sortedCues,
            suppressedCues: suppressedCues,
            guardrailReport: report
        )
    }

    // MARK: - Scoring & Safety Helpers

    /// Evaluates whether an angle violates any visual safety guardrail at timeline `timestamp`.
    /// Checks signal availability, occlusion, blur, and confidence for ALL angles (including the wide safety angle),
    /// and additionally checks motion and face/subject framing for tight/non-wide angles.
    public func safetyFailure(
        for angle: AngleInput,
        wideSafetyID: String,
        videoTimelines: [String: AngleAnalysisTimeline],
        at timestamp: Double
    ) -> SafetyFailureReason? {
        let sourceTime = angle.sourceTime(forTimelineTime: timestamp)
        guard let timeline = videoTimelines[angle.id],
              let sample = timeline.sample(at: sourceTime)
        else {
            return .missingSignal
        }

        if sample.occlusionScore > config.maxOcclusion {
            return .occluded
        }
        if sample.sharpness < config.minSharpness {
            return .blur
        }
        if sample.confidence < config.minConfidence {
            return .lowConfidence
        }
        // Genuine wide safety angles do not require close-up face framing or tight stability thresholds.
        // If a tight/close-up camera became an automatic fallback with no wide camera present, keep its role checks!
        if angle.id == wideSafetyID && (angle.role == .wideSafety || angle.isWideSafety) && angle.role != .closeUp {
            return nil
        }

        if sample.motionMagnitude > config.maxMotionMagnitude {
            return .excessiveMotion
        }
        if angle.role == .closeUp {
            if config.requireFaceForTightShots && sample.faceCount == 0 {
                return .lostSubjectFraming
            }
            if sample.framingScore < config.minFramingScore {
                return .lostSubjectFraming
            }
        } else if sample.framingScore < config.minFramingScore {
            return .lostSubjectFraming
        }
        return nil
    }

    /// Scans only the sorted samples inside `[startFrame, endFrameExclusive)` (O(log N + K)) and checks the exact
    /// first and last visible frame timestamps to avoid rounding past source duration on fractional frame rates.
    private func firstFailureInWindow(
        for angle: AngleInput,
        wideSafetyID: String,
        videoTimelines: [String: AngleAnalysisTimeline],
        startFrame: Int,
        endFrameExclusive: Int,
        frameRate: RationalFrameRate
    ) -> SafetyFailureReason? {
        guard let timeline = videoTimelines[angle.id], !timeline.samples.isEmpty else {
            return .missingSignal
        }
        let startTime = frameRate.seconds(forFrames: startFrame)
        let lastVisibleFrame = max(startFrame, endFrameExclusive - 1)
        let lastVisibleTime = frameRate.seconds(forFrames: lastVisibleFrame)

        if let failure = safetyFailure(for: angle, wideSafetyID: wideSafetyID, videoTimelines: videoTimelines, at: startTime) {
            return failure
        }
        if lastVisibleFrame > startFrame,
           let failure = safetyFailure(for: angle, wideSafetyID: wideSafetyID, videoTimelines: videoTimelines, at: lastVisibleTime)
        {
            return failure
        }

        let startSource = angle.sourceTime(forTimelineTime: startTime)
        let endSource = angle.sourceTime(forTimelineTime: lastVisibleTime)

        // Binary-search for the first sample strictly after startSource.
        var low = 0
        var high = timeline.samples.count
        while low < high {
            let mid = low + (high - low) / 2
            if timeline.samples[mid].timestampSeconds <= startSource {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var idx = low
        while idx < timeline.samples.count {
            let sample = timeline.samples[idx]
            if sample.timestampSeconds > endSource {
                break
            }
            let sampleTimelineT = angle.timelineTime(forSourceTime: sample.timestampSeconds)
            if let failure = safetyFailure(
                for: angle,
                wideSafetyID: wideSafetyID,
                videoTimelines: videoTimelines,
                at: sampleTimelineT
            ) {
                return failure
            }
            idx += 1
        }
        return nil
    }

    /// Lookahead safety check verifying that a candidate angle remains available and safe throughout its minimum
    /// mandatory hold window — extending all the way to `totalFrames` whenever no subsequent cut can fit after it.
    private func isSafeThroughoutWindow(
        angle: AngleInput,
        wideSafetyID: String,
        videoTimelines: [String: AngleAnalysisTimeline],
        startFrame: Int,
        minShotFrames: Int,
        totalFrames: Int,
        frameRate: RationalFrameRate
    ) -> Bool {
        let remainingFrames = totalFrames - startFrame
        let endFrameExclusive = (remainingFrames < 2 * minShotFrames)
            ? totalFrames
            : min(totalFrames, startFrame + minShotFrames)
        return firstFailureInWindow(
            for: angle,
            wideSafetyID: wideSafetyID,
            videoTimelines: videoTimelines,
            startFrame: startFrame,
            endFrameExclusive: endFrameExclusive,
            frameRate: frameRate
        ) == nil
    }

    /// Deterministic local visual quality score in `0.0...1.0` evaluated in synchronized timeline time.
    public func visualScore(
        for angle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        at timestamp: Double
    ) -> Double {
        let sourceTime = angle.sourceTime(forTimelineTime: timestamp)
        guard let sample = videoTimelines[angle.id]?.sample(at: sourceTime) else {
            return 0.0
        }
        let clearVisibility = 1.0 - sample.occlusionScore
        let stability = 1.0 - sample.motionMagnitude
        let faceBonus: Double = (angle.role == .closeUp && sample.faceCount > 0)
            ? min(0.12, 0.06 + sample.primaryFaceCoverage * 0.25)
            : 0.0
        let tightEngagementBonus: Double = (angle.role == .closeUp || angle.role == .instrument || angle.role == .medium) ? 0.05 : 0.0

        let raw =
            (sample.framingScore * 0.34)
            + (sample.sharpness * 0.28)
            + (clearVisibility * 0.16)
            + (sample.confidence * 0.12)
            + (stability * 0.10)
            + faceBonus
            + tightEngagementBonus
        return min(1.0, max(0.0, raw))
    }

    private func sampleConfidence(
        for angle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        at timestamp: Double
    ) -> Double {
        let sourceTime = angle.sourceTime(forTimelineTime: timestamp)
        return videoTimelines[angle.id]?.sample(at: sourceTime)?.confidence ?? 0.0
    }

    private struct OpeningSelection {
        var angle: AngleInput
        var reason: CutReason
        var rationale: String
        var confidence: Double
    }

    private func selectOpeningAngle(
        angles: [AngleInput],
        wideSafetyAngle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        openingCue: TakeCueMarker?,
        minShotFrames: Int,
        totalFrames: Int,
        frameRate: RationalFrameRate,
        suppressedCues: inout [SuppressedCueNote],
        warnings: inout [String]
    ) -> OpeningSelection {
        if config.strictlyHonorLiveCues, let cue = openingCue {
            if let hinted = hintedAngle(for: cue, in: angles) {
                if isSafeThroughoutWindow(
                    angle: hinted,
                    wideSafetyID: wideSafetyAngle.id,
                    videoTimelines: videoTimelines,
                    startFrame: 0,
                    minShotFrames: minShotFrames,
                    totalFrames: totalFrames,
                    frameRate: frameRate
                ) {
                    return OpeningSelection(
                        angle: hinted,
                        reason: .liveCuePriority(label: cue.label, note: cue.note),
                        rationale: "Opened on '\(hinted.displayName)' per live cue '\(cue.label)' at 0.0s.",
                        confidence: sampleConfidence(for: hinted, videoTimelines: videoTimelines, at: 0)
                    )
                } else {
                    suppressedCues.append(
                        SuppressedCueNote(
                            cueID: cue.id,
                            label: cue.label,
                            elapsedSeconds: cue.elapsedSeconds,
                            reason: "Opening cue requested '\(hinted.displayName)', which failed safety checks at 0.0s; preserved as FCPXML marker."
                        )
                    )
                }
            }
        }

        let safeCandidates = angles.filter {
            isSafeThroughoutWindow(
                angle: $0,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: 0,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            )
        }

        if let best = safeCandidates.max(by: { lhs, rhs in
            let lScore = visualScore(for: lhs, videoTimelines: videoTimelines, at: 0)
            let rScore = visualScore(for: rhs, videoTimelines: videoTimelines, at: 0)
            if abs(lScore - rScore) > 1e-6 { return lScore < rScore }
            return lhs.id > rhs.id
        }) {
            let conf = sampleConfidence(for: best, videoTimelines: videoTimelines, at: 0)
            if best.id == wideSafetyAngle.id && safeCandidates.count == 1 {
                return OpeningSelection(
                    angle: best,
                    reason: .openingShot,
                    rationale: "Opened on wide safety angle '\(best.displayName)' while tight angles were unstable or unframed.",
                    confidence: conf
                )
            }
            return OpeningSelection(
                angle: best,
                reason: .openingShot,
                rationale: "Opened on highest-scoring safe angle '\(best.displayName)'.",
                confidence: conf
            )
        }

        // No angle passed the full opening safety window; choose the healthiest available angle and emit warning.
        let availableAtZero = angles.filter {
            videoTimelines[$0.id]?.sample(at: $0.sourceTime(forTimelineTime: 0)) != nil
        }
        let emergency = availableAtZero.max(by: {
            visualScore(for: $0, videoTimelines: videoTimelines, at: 0) < visualScore(for: $1, videoTimelines: videoTimelines, at: 0)
        }) ?? wideSafetyAngle
        warnings.append("No camera angle satisfied full safety checks at 0.0s; opened on '\(emergency.displayName)' for manual review.")
        return OpeningSelection(
            angle: emergency,
            reason: .openingShot,
            rationale: "No angle satisfied full safety checks at 0.0s; opened on best available angle '\(emergency.displayName)'.",
            confidence: sampleConfidence(for: emergency, videoTimelines: videoTimelines, at: 0)
        )
    }

    private struct FallbackSelection {
        var angle: AngleInput
        var rationale: String
        var confidence: Double
    }

    private func selectSafeFallbackAngle(
        excluding failedAngleID: String,
        angles: [AngleInput],
        wideSafetyAngle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        atFrame frame: Int,
        minShotFrames: Int,
        totalFrames: Int,
        frameRate: RationalFrameRate,
        trigger: SafetyFailureReason,
        failedAngleName: String,
        warnings: inout [String]
    ) -> FallbackSelection? {
        let timestamp = frameRate.seconds(forFrames: frame)
        // 1. Prefer the designated wide safety angle when it is available and visually usable.
        if wideSafetyAngle.id != failedAngleID,
           isSafeThroughoutWindow(
               angle: wideSafetyAngle,
               wideSafetyID: wideSafetyAngle.id,
               videoTimelines: videoTimelines,
               startFrame: frame,
               minShotFrames: minShotFrames,
               totalFrames: totalFrames,
               frameRate: frameRate
           )
        {
            return FallbackSelection(
                angle: wideSafetyAngle,
                rationale: "Fallback to wide safety angle '\(wideSafetyAngle.displayName)' after '\(failedAngleName)' reported \(trigger.humanDescription).",
                confidence: sampleConfidence(for: wideSafetyAngle, videoTimelines: videoTimelines, at: timestamp)
            )
        }

        // 2. If the wide safety angle itself is unavailable or occluded, route to the healthiest safe alternative angle.
        let safeAlternatives = angles.filter { candidate in
            candidate.id != failedAngleID &&
            isSafeThroughoutWindow(
                angle: candidate,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: frame,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            )
        }
        if let bestAlt = safeAlternatives.max(by: { lhs, rhs in
            let lScore = visualScore(for: lhs, videoTimelines: videoTimelines, at: timestamp)
            let rScore = visualScore(for: rhs, videoTimelines: videoTimelines, at: timestamp)
            if abs(lScore - rScore) > 1e-6 { return lScore < rScore }
            return lhs.id > rhs.id
        }) {
            warnings.append("Wide safety angle '\(wideSafetyAngle.displayName)' was unusable at \(String(format: "%.2f", timestamp))s; routed fallback to '\(bestAlt.displayName)'.")
            return FallbackSelection(
                angle: bestAlt,
                rationale: "Wide safety angle '\(wideSafetyAngle.displayName)' was unusable; routed safety fallback to '\(bestAlt.displayName)' after '\(failedAngleName)' reported \(trigger.humanDescription).",
                confidence: sampleConfidence(for: bestAlt, videoTimelines: videoTimelines, at: timestamp)
            )
        }

        // 3. No camera angle is usable in this window — record an explicit warning for human review.
        warnings.append("No usable camera angle satisfied safety checks at \(String(format: "%.2f", timestamp))s (trigger: \(trigger.humanDescription)).")
        if wideSafetyAngle.id != failedAngleID,
           videoTimelines[wideSafetyAngle.id]?.sample(at: wideSafetyAngle.sourceTime(forTimelineTime: timestamp)) != nil
        {
            return FallbackSelection(
                angle: wideSafetyAngle,
                rationale: "No angle passed full safety checks at \(String(format: "%.2f", timestamp))s; defaulted to '\(wideSafetyAngle.displayName)' for manual review.",
                confidence: sampleConfidence(for: wideSafetyAngle, videoTimelines: videoTimelines, at: timestamp)
            )
        }
        return nil
    }

    private struct CueSelection {
        var angle: AngleInput
        var rationale: String
        var confidence: Double
    }

    private func selectAngleForLiveCue(
        cue: TakeCueMarker,
        currentAngle: AngleInput,
        angles: [AngleInput],
        wideSafetyAngle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        atFrame frame: Int,
        minShotFrames: Int,
        totalFrames: Int,
        frameRate: RationalFrameRate,
        warnings: inout [String]
    ) -> CueSelection {
        let timestamp = frameRate.seconds(forFrames: frame)
        // 1. Honor explicit angle/role hint in cue label or note if safe.
        if let hinted = hintedAngle(for: cue, in: angles) {
            if isSafeThroughoutWindow(
                angle: hinted,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: frame,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            ) {
                return CueSelection(
                    angle: hinted,
                    rationale: "Live cue '\(cue.label)' prioritized matching angle '\(hinted.displayName)'.",
                    confidence: sampleConfidence(for: hinted, videoTimelines: videoTimelines, at: timestamp)
                )
            }
            // Hinted angle failed safety -> prefer usable wide safety, else best usable angle.
            if isSafeThroughoutWindow(
                angle: wideSafetyAngle,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: frame,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            ) {
                return CueSelection(
                    angle: wideSafetyAngle,
                    rationale: "Live cue '\(cue.label)' requested '\(hinted.displayName)', which failed safety checks; routed safely to '\(wideSafetyAngle.displayName)'.",
                    confidence: sampleConfidence(for: wideSafetyAngle, videoTimelines: videoTimelines, at: timestamp)
                )
            }
            let otherSafe = angles.filter { candidate in
                candidate.id != hinted.id &&
                isSafeThroughoutWindow(
                    angle: candidate,
                    wideSafetyID: wideSafetyAngle.id,
                    videoTimelines: videoTimelines,
                    startFrame: frame,
                    minShotFrames: minShotFrames,
                    totalFrames: totalFrames,
                    frameRate: frameRate
                )
            }
            if let bestSafe = otherSafe.max(by: {
                visualScore(for: $0, videoTimelines: videoTimelines, at: timestamp) < visualScore(for: $1, videoTimelines: videoTimelines, at: timestamp)
            }) {
                warnings.append("Live cue '\(cue.label)' at \(String(format: "%.2f", timestamp))s found both '\(hinted.displayName)' and wide safety unusable; routed to '\(bestSafe.displayName)'.")
                return CueSelection(
                    angle: bestSafe,
                    rationale: "Live cue '\(cue.label)' requested '\(hinted.displayName)' (unsafe) and wide safety was unusable; routed safely to '\(bestSafe.displayName)'.",
                    confidence: sampleConfidence(for: bestSafe, videoTimelines: videoTimelines, at: timestamp)
                )
            }
        }

        // 2. Otherwise pick the strongest safe alternative angle so the live cue produces a fresh visual transition.
        let safeAlternatives = angles.filter { candidate in
            candidate.id != currentAngle.id &&
            isSafeThroughoutWindow(
                angle: candidate,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: frame,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            )
        }
        if let bestAlt = safeAlternatives.max(by: { lhs, rhs in
            let lScore = visualScore(for: lhs, videoTimelines: videoTimelines, at: timestamp)
            let rScore = visualScore(for: rhs, videoTimelines: videoTimelines, at: timestamp)
            if abs(lScore - rScore) > 1e-6 { return lScore < rScore }
            return lhs.id > rhs.id
        }) {
            return CueSelection(
                angle: bestAlt,
                rationale: "Live cue '\(cue.label)' switched to top-scoring safe angle '\(bestAlt.displayName)'.",
                confidence: sampleConfidence(for: bestAlt, videoTimelines: videoTimelines, at: timestamp)
            )
        }

        // 3. No safe alternative available; stay on current angle if safe, else wide safety if available.
        let currentSafe = isSafeThroughoutWindow(
            angle: currentAngle,
            wideSafetyID: wideSafetyAngle.id,
            videoTimelines: videoTimelines,
            startFrame: frame,
            minShotFrames: minShotFrames,
            totalFrames: totalFrames,
            frameRate: frameRate
        )
        let fallback = currentSafe ? currentAngle : wideSafetyAngle
        if !currentSafe {
            warnings.append("Live cue '\(cue.label)' at \(String(format: "%.2f", timestamp))s had no safe angle available.")
        }
        return CueSelection(
            angle: fallback,
            rationale: "Live cue '\(cue.label)' kept '\(fallback.displayName)' (no other angle satisfied safety guardrails).",
            confidence: sampleConfidence(for: fallback, videoTimelines: videoTimelines, at: timestamp)
        )
    }

    /// Matches cue labels/notes against complete angle names or whole-word tokens before applying role inference.
    private func hintedAngle(for cue: TakeCueMarker, in angles: [AngleInput]) -> AngleInput? {
        let haystack = [cue.label, cue.note ?? ""]
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !haystack.isEmpty else { return nil }

        // 1. Exact full label match against displayName or id.
        let trimmedLabel = cue.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = angles.first(where: {
            $0.displayName.lowercased() == trimmedLabel || $0.id.lowercased() == trimmedLabel
        }) {
            return exact
        }

        // 2. Whole-token / word-boundary match against angle displayName or id (prefers longest unambiguous match).
        let tokenMatches = angles.compactMap { angle -> (angle: AngleInput, matchLength: Int)? in
            let name = angle.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let id = angle.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var bestLen = 0
            if !name.isEmpty, containsWholePhrase(name, in: haystack) {
                bestLen = max(bestLen, name.count)
            }
            if !id.isEmpty, containsWholePhrase(id, in: haystack) {
                bestLen = max(bestLen, id.count)
            }
            return bestLen > 0 ? (angle, bestLen) : nil
        }
        if let top = tokenMatches.max(by: { $0.matchLength < $1.matchLength }) {
            let tied = tokenMatches.filter { $0.matchLength == top.matchLength }
            if tied.count == 1 {
                return top.angle
            }
        }

        // 3. Role keyword inference (e.g., "Piano Solo" -> .instrument, "Close-up" -> .closeUp, "Wide" -> .wideSafety).
        let (inferredRole, wantsWide) = AngleRole.infer(from: haystack)
        if wantsWide {
            return angles.first(where: \.isWideSafety) ?? angles.first(where: { $0.role == .wideSafety })
        }
        if inferredRole != .custom {
            return angles.first(where: { $0.role == inferredRole })
        }
        return nil
    }

    private func containsWholePhrase(_ phrase: String, in text: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: phrase, range: searchStart..<text.endIndex)
        {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                beforeOK = !(prev.isLetter || prev.isNumber)
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let next = text[range.upperBound]
                afterOK = !(next.isLetter || next.isNumber)
            }
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private struct AlternativeCandidate {
        var angle: AngleInput
        var score: Double
        var previousScore: Double
        var confidence: Double
    }

    private func bestSafeAlternative(
        currentAngle: AngleInput,
        angles: [AngleInput],
        wideSafetyAngle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        atFrame frame: Int,
        minShotFrames: Int,
        totalFrames: Int,
        frameRate: RationalFrameRate,
        requireScoreAdvantage: Bool
    ) -> AlternativeCandidate? {
        let timestamp = frameRate.seconds(forFrames: frame)
        let currentScore = visualScore(for: currentAngle, videoTimelines: videoTimelines, at: timestamp)
        let safeAlternatives = angles.filter { candidate in
            candidate.id != currentAngle.id &&
            isSafeThroughoutWindow(
                angle: candidate,
                wideSafetyID: wideSafetyAngle.id,
                videoTimelines: videoTimelines,
                startFrame: frame,
                minShotFrames: minShotFrames,
                totalFrames: totalFrames,
                frameRate: frameRate
            )
        }
        guard let best = safeAlternatives.max(by: { lhs, rhs in
            let lScore = visualScore(for: lhs, videoTimelines: videoTimelines, at: timestamp)
            let rScore = visualScore(for: rhs, videoTimelines: videoTimelines, at: timestamp)
            if abs(lScore - rScore) > 1e-6 { return lScore < rScore }
            return lhs.id > rhs.id
        }) else {
            return nil
        }

        let bestScore = visualScore(for: best, videoTimelines: videoTimelines, at: timestamp)
        let returningFromSafety = currentAngle.id == wideSafetyAngle.id && best.id != wideSafetyAngle.id
        if requireScoreAdvantage {
            let threshold = returningFromSafety ? currentScore : (currentScore + config.switchHysteresisMargin)
            guard bestScore >= threshold else { return nil }
        }

        return AlternativeCandidate(
            angle: best,
            score: bestScore,
            previousScore: currentScore,
            confidence: sampleConfidence(for: best, videoTimelines: videoTimelines, at: timestamp)
        )
    }

    private func selectAudioTransition(from sample: AudioWindowSample?) -> AudioTransitionKind? {
        guard let sample else { return nil }
        if sample.applauseConfidence >= config.applauseThreshold || sample.transitions.contains(.applause) {
            return .applause
        }
        for kind in [AudioTransitionKind.phraseBoundary, .speechTransition, .beat] {
            if sample.transitions.contains(kind) {
                return kind
            }
        }
        return nil
    }

    private func hasUpcomingCueWithinWindow(
        currentFrame: Int,
        windowFrames: Int,
        totalFrames: Int,
        minTailFrames: Int,
        cuesByFrame: [Int: [TakeCueMarker]]
    ) -> Bool {
        for cueFrame in cuesByFrame.keys {
            if cueFrame > currentFrame,
               cueFrame < currentFrame + windowFrames,
               totalFrames - cueFrame >= minTailFrames
            {
                return true
            }
        }
        return false
    }

    /// Computes timeline duration strictly from available video footage coverage (never stretching past all cameras).
    private func resolveDurationSeconds(
        explicit: Double?,
        angles: [AngleInput],
        videoTimelines: [String: AngleAnalysisTimeline],
        audioTimeline: AudioAnalysisTimeline
    ) -> Double {
        if let explicit, explicit.isFinite, explicit > 0 {
            return explicit
        }
        var maxVideoCoverage = 0.0
        for angle in angles {
            let clipDuration = videoTimelines[angle.id]?.durationSeconds ?? angle.durationSeconds ?? 0
            if clipDuration > 0 {
                let coverageEnd = angle.timelineTime(forSourceTime: clipDuration)
                if coverageEnd > maxVideoCoverage {
                    maxVideoCoverage = coverageEnd
                }
            }
        }
        if maxVideoCoverage > 0 {
            return maxVideoCoverage
        }
        return audioTimeline.durationSeconds
    }

    /// Selects continuous program audio covering the full edit when available, returning its ID and sync offset,
    /// and emitting an explicit warning if any interval of the edit lacks program audio coverage.
    private func resolveProgramAudio(
        masterAudio: MasterAudioInput?,
        angles: [AngleInput],
        wideSafetyAngle: AngleInput,
        videoTimelines: [String: AngleAnalysisTimeline],
        audioTimeline: AudioAnalysisTimeline,
        requiredEndSeconds: Double,
        warnings: inout [String]
    ) -> (id: String?, offsetSeconds: Double) {
        if let masterAudio {
            let duration = masterAudio.durationSeconds ?? audioTimeline.durationSeconds
            let start = max(0, masterAudio.timeOffsetSeconds)
            let end = masterAudio.timeOffsetSeconds + duration
            if start > 1e-3 || (duration > 0 && end < requiredEndSeconds - 1e-3) {
                warnings.append(
                    "External master audio '\(masterAudio.displayName)' covers \(String(format: "%.2f", start))s–\(String(format: "%.2f", max(start, end)))s of a \(String(format: "%.2f", requiredEndSeconds))s edit; uncovered audio interval requires review."
                )
            }
            return (masterAudio.id, masterAudio.timeOffsetSeconds)
        }

        let audioAngles = angles.filter(\.hasAudio)
        guard !audioAngles.isEmpty else {
            return (nil, 0)
        }

        func coverage(for angle: AngleInput) -> (start: Double, end: Double, coversAll: Bool) {
            let dur = videoTimelines[angle.id]?.durationSeconds ?? angle.durationSeconds ?? 0
            let start = max(0, angle.timeOffsetSeconds)
            let end = angle.timelineTime(forSourceTime: dur)
            let coversAll = start <= 1e-3 && dur > 0 && end >= requiredEndSeconds - 1e-3
            return (start, end, coversAll)
        }

        // Priority: full-coverage explicit program audio -> full-coverage wide safety -> any full-coverage audio angle -> longest coverage.
        let orderedCandidates: [AngleInput] = {
            var list: [AngleInput] = []
            if let explicit = audioAngles.first(where: \.isProgramAudio) { list.append(explicit) }
            if wideSafetyAngle.hasAudio && !list.contains(where: { $0.id == wideSafetyAngle.id }) {
                list.append(wideSafetyAngle)
            }
            for a in audioAngles where !list.contains(where: { $0.id == a.id }) {
                list.append(a)
            }
            return list
        }()

        if let fullCover = orderedCandidates.first(where: { coverage(for: $0).coversAll }) {
            return (fullCover.id, fullCover.timeOffsetSeconds)
        }

        let bestPartial = orderedCandidates.max { lhs, rhs in
            let lc = coverage(for: lhs)
            let rc = coverage(for: rhs)
            return max(0, lc.end - lc.start) < max(0, rc.end - rc.start)
        } ?? audioAngles[0]
        let cov = coverage(for: bestPartial)
        warnings.append(
            "Program audio angle '\(bestPartial.displayName)' covers only \(String(format: "%.2f", cov.start))s–\(String(format: "%.2f", max(cov.start, cov.end)))s of a \(String(format: "%.2f", requiredEndSeconds))s edit; uncovered audio interval requires review."
        )
        return (bestPartial.id, bestPartial.timeOffsetSeconds)
    }

    private func buildCandidateFrames(
        totalFrames: Int,
        minShotFrames: Int,
        frameRate: RationalFrameRate,
        angles: [AngleInput],
        videoTimelines: [String: AngleAnalysisTimeline],
        audioTimeline: AudioAnalysisTimeline,
        programAudioOffsetSeconds: Double,
        cueFrames: [Int]
    ) -> [Int] {
        var set = Set<Int>()
        set.insert(0)
        // Always include the last legal cut boundary so short clips can switch away before entering the final tail.
        let lastLegalCutFrame = totalFrames - minShotFrames
        if lastLegalCutFrame > 0 && lastLegalCutFrame < totalFrames {
            set.insert(lastLegalCutFrame)
        }
        for frame in cueFrames where frame >= 0 && frame < totalFrames {
            set.insert(frame)
        }
        for sample in audioTimeline.samples {
            let timelineT = sample.timestampSeconds + programAudioOffsetSeconds
            if timelineT >= 0 {
                let f = frameRate.frameIndex(forSeconds: timelineT)
                if f >= 0 && f < totalFrames { set.insert(f) }
            }
        }
        for angle in angles {
            if let timeline = videoTimelines[angle.id] {
                for sample in timeline.samples {
                    let timelineT = angle.timelineTime(forSourceTime: sample.timestampSeconds)
                    if timelineT >= 0 {
                        let f = frameRate.frameIndex(forSeconds: timelineT)
                        if f >= 0 && f < totalFrames { set.insert(f) }
                    }
                }
                // Also evaluate right when a shorter clip ends or a delayed clip begins!
                let startT = max(0, angle.timeOffsetSeconds)
                let endT = angle.timelineTime(forSourceTime: timeline.durationSeconds)
                for boundary in [startT, endT] where boundary > 0 {
                    let f = frameRate.frameIndex(forSeconds: boundary)
                    if f >= 0 && f < totalFrames { set.insert(f) }
                }
            }
        }
        let stepFrames = max(1, frameRate.frameIndex(forSeconds: config.sampleStepSeconds))
        var cursor = 0
        while cursor < totalFrames {
            set.insert(cursor)
            cursor += stepFrames
        }
        return set.sorted()
    }

    private func makeDecision(
        angle: AngleInput,
        startFrame: Int,
        endFrame: Int,
        frameRate: RationalFrameRate,
        reason: CutReason,
        rationale: String,
        confidence: Double
    ) -> EditDecision {
        EditDecision(
            angleID: angle.id,
            angleName: angle.displayName,
            startFrame: startFrame,
            endFrame: endFrame,
            startSeconds: frameRate.seconds(forFrames: startFrame),
            endSeconds: frameRate.seconds(forFrames: endFrame),
            reason: reason,
            rationale: rationale,
            confidence: confidence
        )
    }

    private func deduplicatePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}
