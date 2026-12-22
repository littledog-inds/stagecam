import Foundation
import Testing
@testable import StageCamAICore

private struct SyntheticFrameAnalyzer: AngleFrameAnalyzer {
    let timelines: [String: AngleAnalysisTimeline]

    func analyze(angle: AngleInput, sampleIntervalSeconds: Double) async throws -> AngleAnalysisTimeline {
        try angle.validateLocalURL()
        guard let timeline = timelines[angle.id] else {
            throw EditorError.missingMediaFile(angle.mediaURL.path)
        }
        return timeline
    }
}

private struct SyntheticAudioAnalyzer: AudioActivityAnalyzer {
    let timeline: AudioAnalysisTimeline

    func analyze(audioURL: URL, windowDurationSeconds: Double) async throws -> AudioAnalysisTimeline {
        guard audioURL.isFileURL else {
            throw EditorError.nonLocalMediaURL(audioURL.absoluteString)
        }
        return timeline
    }
}

private func makeAngle(
    id: String,
    name: String,
    role: AngleRole,
    isWideSafety: Bool = false,
    isProgramAudio: Bool = false,
    duration: Double = 20.0
) -> AngleInput {
    AngleInput(
        id: id,
        displayName: name,
        role: role,
        isWideSafety: isWideSafety,
        isProgramAudio: isProgramAudio,
        mediaURL: URL(fileURLWithPath: "/tmp/stagecam-test/\(id).mov"),
        durationSeconds: duration,
        width: 1920,
        height: 1080,
        frameRate: 30.0
    )
}

private func makeUniformVideoTimeline(
    angleID: String,
    duration: Double,
    step: Double = 0.5,
    sampleAt: (Double) -> FrameSample
) -> AngleAnalysisTimeline {
    var samples: [FrameSample] = []
    var t = 0.0
    while t <= duration + 1e-6 {
        samples.append(sampleAt(t))
        t += step
    }
    return AngleAnalysisTimeline(angleID: angleID, durationSeconds: duration, samples: samples)
}

private func makeAudioTimeline(
    duration: Double,
    step: Double = 0.5,
    transitionsAt: [Double: [AudioTransitionKind]] = [:],
    applauseAt: Set<Double> = []
) -> AudioAnalysisTimeline {
    var samples: [AudioWindowSample] = []
    var t = 0.0
    while t <= duration + 1e-6 {
        let key = (t * 10).rounded() / 10
        let transitions = transitionsAt[key] ?? []
        let applause = applauseAt.contains(key) ? 0.92 : 0.02
        samples.append(
            AudioWindowSample(
                timestampSeconds: t,
                rmsDB: -18.0,
                onsetStrength: transitions.contains(.beat) ? 0.85 : 0.1,
                speechActivity: transitions.contains(.speechTransition) ? 0.85 : 0.1,
                applauseConfidence: applause,
                musicConfidence: 0.75,
                silenceConfidence: 0.05,
                transitions: transitions
            )
        )
        t += step
    }
    return AudioAnalysisTimeline(durationSeconds: duration, samples: samples)
}

@Suite("Editorial Guardrails & FCPXML v1.11 Export")
struct EditorialGuardrailsAndFCPXMLTests {
    @Test("Minimum shot duration prevents rapid-fire strobe cuts under rapid alternating beats and scores")
    func minimumShotDurationBlocksStrobeCuts() throws {
        let wide = makeAngle(id: "wide", name: "Wide — Pocket 3", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 20)
        let tightA = makeAngle(id: "tight-a", name: "Close-up — Pocket 4P", role: .closeUp, duration: 20)
        let tightB = makeAngle(id: "tight-b", name: "Piano — Osmo Nano", role: .instrument, duration: 20)

        // Rapidly alternate winner every 0.5 s while firing beats every 0.5 s.
        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.03, framingScore: 0.55, sharpness: 0.75, confidence: 0.9)
        }
        let tightATL = makeUniformVideoTimeline(angleID: tightA.id, duration: 20) { t in
            let high = Int((t * 2).rounded()) % 2 == 0
            return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: high ? 0.96 : 0.40, sharpness: high ? 0.95 : 0.45, confidence: 0.95)
        }
        let tightBTL = makeUniformVideoTimeline(angleID: tightB.id, duration: 20) { t in
            let high = Int((t * 2).rounded()) % 2 == 1
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: high ? 0.98 : 0.40, sharpness: high ? 0.96 : 0.45, confidence: 0.95)
        }

        var transitions: [Double: [AudioTransitionKind]] = [:]
        var cursor = 0.5
        while cursor < 20 {
            transitions[(cursor * 10).rounded() / 10] = [.beat]
            cursor += 0.5
        }
        let audio = makeAudioTimeline(duration: 20, transitionsAt: transitions)

        for floor in [2.5, 4.0] {
            let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: floor))
            let timeline = try planner.plan(
                showTitle: "Strobe Guardrail Test",
                angles: [wide, tightA, tightB],
                videoTimelines: [wide.id: wideTL, tightA.id: tightATL, tightB.id: tightBTL],
                audioTimeline: audio,
                frameRate: .fps30
            )
            #expect(timeline.decisions.count >= 2)
            for decision in timeline.decisions {
                #expect(decision.durationSeconds >= floor - 1e-6)
            }
            #expect(timeline.guardrailReport.shortestShotDurationSeconds >= floor - 1e-6)
        }
    }

    @Test("Audio-led cuts wait for phrase boundaries / speech transitions and switch to wide on applause")
    func audioLedCutsAndApplauseWideSwitch() throws {
        let wide = makeAngle(id: "wide", name: "Wide Stage", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 20)
        let solo = makeAngle(id: "solo", name: "Soloist Close-up", role: .closeUp, duration: 20)
        let piano = makeAngle(id: "piano", name: "Piano Keys", role: .instrument, duration: 20)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.02, framingScore: 0.55, sharpness: 0.78, confidence: 0.9)
        }
        // Solo dominates 0..3.5, then Piano visually overtakes at t = 3.5, but audio phrase boundary arrives at t = 6.0.
        // Applause hits at t = 13.0 -> must cut to wide safety angle!
        let soloTL = makeUniformVideoTimeline(angleID: solo.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: t < 3.5 ? 0.95 : 0.45, sharpness: t < 3.5 ? 0.92 : 0.50, confidence: 0.92)
        }
        let pianoTL = makeUniformVideoTimeline(angleID: piano.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: t < 3.5 ? 0.45 : 0.98, sharpness: t < 3.5 ? 0.50 : 0.95, confidence: 0.95)
        }

        let audio = makeAudioTimeline(
            duration: 20,
            transitionsAt: [
                6.0: [.phraseBoundary],
                13.0: [.applause],
            ],
            applauseAt: [13.0]
        )

        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: "Audio-Led Recital",
            angles: [wide, solo, piano],
            videoTimelines: [wide.id: wideTL, solo.id: soloTL, piano.id: pianoTL],
            audioTimeline: audio,
            frameRate: .fps30
        )

        // First shot opens on solo and holds through t = 3.5 until audio phrase boundary at t = 6.0.
        #expect(timeline.decisions.count == 3)
        #expect(timeline.decisions[0].angleID == solo.id)
        #expect(abs(timeline.decisions[0].endSeconds - 6.0) < 0.05)

        // Second shot cuts to piano on phrase boundary at t = 6.0.
        #expect(timeline.decisions[1].angleID == piano.id)
        #expect(timeline.decisions[1].reason == .audioLedCut(kind: .phraseBoundary))
        #expect(abs(timeline.decisions[1].startSeconds - 6.0) < 0.05)

        // Third shot cuts to wide safety on applause at t = 13.0.
        #expect(timeline.decisions[2].angleID == wide.id)
        #expect(timeline.decisions[2].reason == .audioLedCut(kind: .applause))
        #expect(abs(timeline.decisions[2].startSeconds - 13.0) < 0.05)
        #expect(timeline.guardrailReport.audioLedCutCount == 2)
    }

    @Test("Wide-angle safety fallback triggers on lost face framing, blur, occlusion, low confidence, and shake")
    func wideAngleSafetyFallbackAllTriggers() throws {
        struct Scenario {
            let name: String
            let expected: SafetyFailureReason
            let degradedSample: (Double) -> FrameSample
        }

        let scenarios: [Scenario] = [
            Scenario(name: "lost face", expected: .lostSubjectFraming) { t in
                FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.80, sharpness: 0.90, occlusionScore: 0.05, confidence: 0.90)
            },
            Scenario(name: "blur", expected: .blur) { t in
                FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: 0.85, sharpness: 0.12, occlusionScore: 0.05, confidence: 0.90)
            },
            Scenario(name: "occlusion", expected: .occluded) { t in
                FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: 0.85, sharpness: 0.85, occlusionScore: 0.82, confidence: 0.90)
            },
            Scenario(name: "low confidence", expected: .lowConfidence) { t in
                FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: 0.85, sharpness: 0.85, occlusionScore: 0.05, confidence: 0.15)
            },
            Scenario(name: "excessive motion", expected: .excessiveMotion) { t in
                FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: 0.85, sharpness: 0.85, motionMagnitude: 0.92, occlusionScore: 0.05, confidence: 0.90)
            },
        ]

        let wide = makeAngle(id: "wide", name: "Wide Safety", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 14)
        let closeup = makeAngle(id: "closeup", name: "Tight Close-up", role: .closeUp, duration: 14)
        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 14) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.02, framingScore: 0.60, sharpness: 0.78, confidence: 0.92)
        }
        let audio = makeAudioTimeline(duration: 14)
        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))

        for scenario in scenarios {
            let tightTL = makeUniformVideoTimeline(angleID: closeup.id, duration: 14) { t in
                if t < 5.0 {
                    return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.94, sharpness: 0.92, motionMagnitude: 0.05, occlusionScore: 0.02, confidence: 0.95)
                }
                return scenario.degradedSample(t)
            }

            let timeline = try planner.plan(
                showTitle: "Safety \(scenario.name)",
                angles: [wide, closeup],
                videoTimelines: [wide.id: wideTL, closeup.id: tightTL],
                audioTimeline: audio,
                frameRate: .fps30
            )
            #expect(timeline.decisions.count == 2)
            #expect(timeline.decisions[0].angleID == closeup.id)
            #expect(timeline.decisions[1].angleID == wide.id)
            #expect(timeline.decisions[1].reason == .wideSafetyFallback(trigger: scenario.expected))
            #expect(abs(timeline.decisions[1].startSeconds - 5.0) < 0.05)
            #expect(timeline.guardrailReport.wideSafetyFallbackCount == 1)
        }
    }

    @Test("Lookahead refuses to cut into a tight angle that will blur within the minimum shot floor")
    func lookaheadPreventsCuttingIntoImminentlyDegradingTightShot() throws {
        let wide = makeAngle(id: "wide", name: "Wide Safety", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 14)
        let tight = makeAngle(id: "tight", name: "Tight Shot", role: .closeUp, duration: 14)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 14) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.65, sharpness: 0.80, confidence: 0.92)
        }
        // Tight is blurry at 0..4.5, briefly sharp at 5.0..5.5, then occluded at 6.0+ (only 1.0 s clean window < 2.5 s min shot).
        let tightTL = makeUniformVideoTimeline(angleID: tight.id, duration: 14) { t in
            if t >= 5.0 && t <= 5.5 {
                return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.15, framingScore: 0.96, sharpness: 0.96, confidence: 0.96)
            }
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.10, sharpness: 0.10, occlusionScore: 0.90, confidence: 0.20)
        }
        let audio = makeAudioTimeline(duration: 14, transitionsAt: [5.0: [.beat]])
        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: "Lookahead Safety",
            angles: [wide, tight],
            videoTimelines: [wide.id: wideTL, tight.id: tightTL],
            audioTimeline: audio,
            frameRate: .fps30
        )

        #expect(timeline.decisions.count == 1)
        #expect(timeline.decisions[0].angleID == wide.id)
    }

    @Test("Live cue markers from show-take.json suppress conflicting discretionary cuts and fire at exact cue timestamps")
    func liveCueMarkerPriorityAndShowTakeJSONDecoding() throws {
        // Real StageCam show-take.json format (including opt-in GPS fields that must be ignored by AI editor).
        let showTakeJSON = """
        {
          "schemaVersion": 1,
          "id": "11111111-2222-3333-4444-555555555555",
          "showTitle": "Winter Recital & Showcase <Live>",
          "startedAtUTC": "2026-12-22T01:00:00.250Z",
          "stoppedAtUTC": "2026-12-22T01:00:22.250Z",
          "locationTaggingEnabled": true,
          "startLocation": {
            "timestampUTC": "2026-12-22T01:00:00.250Z",
            "latitude": 37.33182,
            "longitude": -122.03118
          },
          "cameras": [
            {
              "cameraID": "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
              "nickname": "Pocket 3",
              "role": "Wide",
              "modelName": "Osmo Pocket 3",
              "frameRate": 30
            },
            {
              "cameraID": "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
              "nickname": "Pocket 4P",
              "role": "Close-up",
              "modelName": "Osmo Pocket 4 Pro",
              "frameRate": 30
            },
            {
              "cameraID": "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
              "nickname": "Osmo Nano",
              "role": "Piano",
              "modelName": "Osmo Nano",
              "frameRate": 30
            }
          ],
          "markers": [
            {
              "id": "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD",
              "timestampUTC": "2026-12-22T01:00:10.250Z",
              "elapsedSeconds": 10.0,
              "label": "Piano Solo",
              "note": "Focus on keys"
            },
            {
              "id": "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE",
              "timestampUTC": "2026-12-22T01:00:11.250Z",
              "elapsedSeconds": 11.0,
              "label": "Double Tap Cue",
              "note": "Too close to previous cue"
            }
          ]
        }
        """

        let manifest = try TakeSidecarManifest.decode(from: Data(showTakeJSON.utf8))
        #expect(manifest.displayTitle == "Winter Recital & Showcase <Live>")
        #expect(manifest.markers.count == 2)
        #expect(manifest.cameras.count == 3)

        let wide = makeAngle(id: "wide", name: "Wide — Pocket 3", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 22)
        let closeup = makeAngle(id: "closeup", name: "Close-up — Pocket 4P", role: .closeUp, duration: 22)
        let piano = makeAngle(id: "piano", name: "Piano — Osmo Nano", role: .instrument, duration: 22)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 22) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.60, sharpness: 0.80, confidence: 0.90)
        }
        let closeupTL = makeUniformVideoTimeline(angleID: closeup.id, duration: 22) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: t < 8.0 ? 0.95 : 0.65, sharpness: 0.90, confidence: 0.95)
        }
        let pianoTL = makeUniformVideoTimeline(angleID: piano.id, duration: 22) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.92, sharpness: 0.92, confidence: 0.94)
        }

        // Beat at t = 8.5 sits inside the 2.5 s lookahead reservation before live cue at t = 10.0;
        // planner must hold back the discretionary beat cut so the live cue fires cleanly at exact t = 10.0!
        let audio = makeAudioTimeline(duration: 22, transitionsAt: [8.5: [.beat]])
        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: manifest.displayTitle,
            angles: [wide, closeup, piano],
            videoTimelines: [wide.id: wideTL, closeup.id: closeupTL, piano.id: pianoTL],
            audioTimeline: audio,
            cueMarkers: manifest.markers,
            frameRate: .fps30
        )

        // Exact cue at t = 10.0 (frame 300) switches to Piano; double-tap cue at t = 11.0 is suppressed without strobe cut.
        #expect(timeline.decisions.count == 2)
        #expect(timeline.decisions[0].angleID == closeup.id)
        #expect(timeline.decisions[0].endFrame == 300)
        #expect(timeline.decisions[1].angleID == piano.id)
        #expect(timeline.decisions[1].startFrame == 300)
        #expect(timeline.decisions[1].reason == .liveCuePriority(label: "Piano Solo", note: "Focus on keys"))
        #expect(timeline.guardrailReport.liveCueHonoredCount == 1)
        #expect(timeline.guardrailReport.liveCueSuppressedCount == 1)
        #expect(timeline.suppressedCues.first?.label == "Double Tap Cue")

        // Render and validate FCPXML v1.11 via Foundation XMLDocument.
        let xml = try FCPXMLEditExporter.render(timeline)
        let doc = try FCPXMLEditExporter.validateXML(xml)

        // Verify zero GPS coordinates leak into FCPXML and XML special chars are properly escaped.
        #expect(!xml.contains("37.33182"))
        #expect(!xml.contains("-122.03118"))
        #expect(xml.contains("Winter Recital &amp; Showcase &lt;Live&gt;"))

        // Verify non-destructive multicam structure and exact rational cue markers via XPath.
        let assets = try doc.nodes(forXPath: "//resources/asset/media-rep")
        #expect(assets.count == 3)
        for node in assets {
            let elem = try #require(node as? XMLElement)
            let src = try #require(elem.attribute(forName: "src")?.stringValue)
            #expect(src.hasPrefix("file://"))
            #expect(!src.contains("http://"))
            #expect(!src.contains("https://"))
        }

        let mcAngles = try doc.nodes(forXPath: "//resources/media/multicam/mc-angle")
        #expect(mcAngles.count == 3)

        let clips = try doc.nodes(forXPath: "//sequence/spine/mc-clip")
        #expect(clips.count == 2)
        let secondClip = try #require(clips[1] as? XMLElement)
        #expect(secondClip.attribute(forName: "offset")?.stringValue == "300/30s")
        #expect(secondClip.attribute(forName: "duration")?.stringValue == "360/30s")

        // Both live cues (honored at 300/30s and suppressed at 330/30s) appear as <marker> elements for human review.
        let markers = try doc.nodes(forXPath: "//sequence/spine/mc-clip/marker")
        let markerValues = markers.compactMap { ($0 as? XMLElement)?.attribute(forName: "value")?.stringValue }
        #expect(markerValues.contains("Cue: Piano Solo"))
        #expect(markerValues.contains("Cue: Double Tap Cue"))
        #expect(markerValues.contains(where: { $0.contains("Cut 2: Live cue 'Piano Solo'") }))
    }

    @Test("FCPXML v1.11 supports fractional 29.97 fps drop-frame rational arithmetic and contiguous spine")
    func fcpxmlFractionalFrameRateContiguity() async throws {
        let wide = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 12)
        let tight = makeAngle(id: "tight", name: "Tight", role: .closeUp, duration: 12)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.65, sharpness: 0.80, confidence: 0.90)
        }
        let tightTL = makeUniformVideoTimeline(angleID: tight.id, duration: 12) { t in
            if t < 6.0 {
                return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.95, sharpness: 0.95, confidence: 0.95)
            }
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.10, sharpness: 0.15, occlusionScore: 0.70, confidence: 0.25)
        }

        let pipeline = LocalAIEditorPipeline(
            frameAnalyzer: SyntheticFrameAnalyzer(timelines: [wide.id: wideTL, tight.id: tightTL]),
            audioAnalyzer: SyntheticAudioAnalyzer(timeline: makeAudioTimeline(duration: 12)),
            guardrails: EditorialGuardrailConfig(minShotDurationSeconds: 2.5)
        )
        let result = try await pipeline.run(
            showTitle: "NTSC 29.97 Show",
            angles: [wide, tight],
            frameRate: .fps29_97
        )

        #expect(result.timeline.frameRate == .fps29_97)
        #expect(result.fcpxml.contains(#"frameDuration="1001/30000s""#))
        #expect(result.fcpxml.contains(#"tcFormat="DF""#))

        // Verify contiguous non-overlapping frames across all decisions.
        var cursor = 0
        for decision in result.timeline.decisions {
            #expect(decision.startFrame == cursor)
            #expect(decision.durationFrames > 0)
            cursor = decision.endFrame
        }
        #expect(cursor == result.timeline.totalFrames)

        let doc = try FCPXMLEditExporter.validateXML(result.fcpxml)
        let seq = try #require(try doc.nodes(forXPath: "//sequence").first as? XMLElement)
        #expect(seq.attribute(forName: "duration")?.stringValue == "\(result.timeline.totalFrames * 1001)/30000s")
    }

    @Test("CLI parser validates flags, help, json mode, angle specs, and rejects invalid inputs")
    func cliParsingAndValidation() throws {
        let helpOpts = try StageCamEditCLI.parse(["--unknown-flag", "--help"])
        #expect(helpOpts.showHelp)

        let shortHelp = try StageCamEditCLI.parse(["-h"])
        #expect(shortHelp.showHelp)

        let versionOpts = try StageCamEditCLI.parse(["--version"])
        #expect(versionOpts.showVersion)

        let opts = try StageCamEditCLI.parse([
            "--take", "/tmp/show-take.json",
            "--angles", "Pocket3:wide=/tmp/p3.mov,Pocket4P:closeup=/tmp/p4p.mov",
            "--angles", "instrument=/tmp/nano.mov",
            "--min-shot", "3.0",
            "--max-shot", "20",
            "--fps", "29.97",
            "--out", "/tmp/out.fcpxml",
            "--json",
        ])
        #expect(opts.takeManifestPath == "/tmp/show-take.json")
        #expect(opts.angleSpecs.count == 3)
        #expect(opts.minShotDurationSeconds == 3.0)
        #expect(opts.maxShotDurationSeconds == 20.0)
        #expect(opts.frameRate == .fps29_97)
        #expect(opts.outputPath == "/tmp/out.fcpxml")
        #expect(opts.jsonOutput)

        let angles = try StageCamEditCLI.resolveAngles(
            specs: opts.angleSpecs,
            manifest: nil,
            wideSafetySelector: nil
        )
        #expect(angles.count == 3)
        #expect(angles[0].displayName == "Pocket3")
        #expect(angles[0].isWideSafety == true)
        #expect(angles[1].role == .closeUp)
        #expect(angles[2].role == .instrument)

        // Reject --json combined with --out -
        #expect(throws: EditorError.self) {
            _ = try StageCamEditCLI.parse(["--angles", "/tmp/a.mov", "--out", "-", "--json"])
        }
        // Reject invalid guardrail config
        #expect(throws: EditorError.self) {
            try EditorialGuardrailConfig(minShotDurationSeconds: 0).validate()
        }
        #expect(throws: EditorError.self) {
            try EditorialGuardrailConfig(minShotDurationSeconds: 5, maxShotDurationSeconds: 2).validate()
        }
    }

    @Test("Speech transition triggers audio-led cut and unsafe live cue hint routes safely to wide safety")
    func speechTransitionAndUnsafeCueSafetyRouting() throws {
        let wide = makeAngle(id: "wide", name: "Wide Safety", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 20)
        let speaker = makeAngle(id: "speaker", name: "Close-up Speaker", role: .closeUp, duration: 20)
        let piano = makeAngle(id: "piano", name: "Piano Keys", role: .instrument, duration: 20)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.60, sharpness: 0.80, confidence: 0.90)
        }
        let speakerTL = makeUniformVideoTimeline(angleID: speaker.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: t >= 4.0 ? 0.14 : 0.02, framingScore: t >= 4.0 ? 0.96 : 0.40, sharpness: t >= 4.0 ? 0.94 : 0.42, confidence: 0.94)
        }
        // Piano angle is strongest at t < 4.0, then occluded at t >= 10.0 so a "Piano" cue at t = 12.0 must route safely to wide instead.
        let pianoTL = makeUniformVideoTimeline(angleID: piano.id, duration: 20) { t in
            if t < 10.0 {
                return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: t < 4.0 ? 0.95 : 0.65, sharpness: t < 4.0 ? 0.94 : 0.65, confidence: 0.94)
            }
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.15, sharpness: 0.20, occlusionScore: 0.85, confidence: 0.20)
        }

        let audio = makeAudioTimeline(
            duration: 20,
            transitionsAt: [5.0: [.speechTransition]]
        )
        let cue = TakeCueMarker(elapsedSeconds: 12.0, label: "Piano Entrance", note: "Switch to piano")
        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: "Speech & Unsafe Cue Routing",
            angles: [wide, speaker, piano],
            videoTimelines: [wide.id: wideTL, speaker.id: speakerTL, piano.id: pianoTL],
            audioTimeline: audio,
            cueMarkers: [cue],
            frameRate: .fps30
        )

        #expect(timeline.decisions.contains(where: { $0.reason == .audioLedCut(kind: .speechTransition) && $0.angleID == speaker.id }))
        let cueDecision = try #require(timeline.decisions.first(where: { $0.startFrame == 360 }))
        #expect(cueDecision.angleID == wide.id)
        #expect(cueDecision.reason == .liveCuePriority(label: "Piano Entrance", note: "Switch to piano"))
        #expect(cueDecision.rationale.contains("failed safety checks"))
    }

    @Test("Sustained applause holds the wide safety angle instead of oscillating back to tight")
    func sustainedApplauseHoldsWideAngle() throws {
        let wide = makeAngle(id: "wide", name: "Wide Safety", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 18)
        let tight = makeAngle(id: "tight", name: "Close-up", role: .closeUp, duration: 18)

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 18) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.62, sharpness: 0.80, confidence: 0.90)
        }
        let tightTL = makeUniformVideoTimeline(angleID: tight.id, duration: 18) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.96, sharpness: 0.96, confidence: 0.96)
        }

        // Applause starts at t = 6.0 and continues through t = 15.0.
        var applauseTimes = Set<Double>()
        var transitions: [Double: [AudioTransitionKind]] = [:]
        var cursor = 6.0
        while cursor <= 15.0 {
            let key = (cursor * 10).rounded() / 10
            applauseTimes.insert(key)
            transitions[key] = [.applause, .beat]
            cursor += 0.5
        }
        let audio = makeAudioTimeline(duration: 18, transitionsAt: transitions, applauseAt: applauseTimes)

        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: "Sustained Applause",
            angles: [wide, tight],
            videoTimelines: [wide.id: wideTL, tight.id: tightTL],
            audioTimeline: audio,
            frameRate: .fps30
        )

        // Opens on tight, cuts to wide at t = 6.0 on applause, and HOLDS wide through the entire applause block.
        #expect(timeline.decisions.count == 2)
        #expect(timeline.decisions[0].angleID == tight.id)
        #expect(timeline.decisions[1].angleID == wide.id)
        #expect(timeline.decisions[1].reason == .audioLedCut(kind: .applause))
        #expect(abs(timeline.decisions[1].startSeconds - 6.0) < 0.05)
    }

    @Test("Planner respects clip coverage bounds, sync offsets, trailing safety window, and wide-angle health")
    func coverageBoundsSyncOffsetsTrailingLookaheadAndWideHealth() throws {
        // 1. Shorter clip (10s) inside 20s take + delayed clip (+5s offset) + negative-offset clip (-2s).
        let wide = makeAngle(id: "wide", name: "Wide Safety", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 20)
        let shortTight = AngleInput(
            id: "short-tight",
            displayName: "Short Close-up",
            role: .closeUp,
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-test/short-tight.mov"),
            timeOffsetSeconds: 0,
            durationSeconds: 10.0,
            width: 3840,
            height: 2160,
            frameRate: 50.0,
            hasAudio: false
        )
        let delayedAngle = AngleInput(
            id: "delayed",
            displayName: "Delayed Piano",
            role: .instrument,
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-test/delayed.mov"),
            timeOffsetSeconds: 5.0,
            durationSeconds: 15.0,
            width: 1920,
            height: 1080,
            frameRate: 30.0,
            hasAudio: true
        )
        let preRolledAngle = AngleInput(
            id: "preroll",
            displayName: "PreRolled Cam",
            role: .medium,
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-test/preroll.mov"),
            timeOffsetSeconds: -2.0,
            durationSeconds: 22.0,
            width: 1920,
            height: 1080,
            frameRate: 30.0,
            hasAudio: true
        )

        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.60, sharpness: 0.80, confidence: 0.90)
        }
        let shortTL = makeUniformVideoTimeline(angleID: shortTight.id, duration: 10) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.96, sharpness: 0.95, confidence: 0.95)
        }
        let delayedTL = makeUniformVideoTimeline(angleID: delayedAngle.id, duration: 15) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.85, sharpness: 0.88, confidence: 0.90)
        }
        let preRolledTL = makeUniformVideoTimeline(angleID: preRolledAngle.id, duration: 22) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.65, sharpness: 0.78, confidence: 0.88)
        }

        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let timeline = try planner.plan(
            showTitle: "Coverage & Sync Offsets",
            angles: [wide, shortTight, delayedAngle, preRolledAngle],
            videoTimelines: [
                wide.id: wideTL,
                shortTight.id: shortTL,
                delayedAngle.id: delayedTL,
                preRolledAngle.id: preRolledTL,
            ],
            audioTimeline: makeAudioTimeline(duration: 20),
            frameRate: .fps30
        )

        // short-tight MUST NOT remain active past its 10.0s clip duration!
        for decision in timeline.decisions where decision.angleID == shortTight.id {
            #expect(decision.endSeconds <= 10.05)
        }
        // delayed MUST NOT be selected before its 5.0s sync offset!
        for decision in timeline.decisions where decision.angleID == delayedAngle.id {
            #expect(decision.startSeconds >= 5.0 - 1e-6)
        }

        // Export FCPXML and verify distinct formats (project 4K30 + source 1080p30 + source 4K50), silent asset omitting hasAudio, and negative-offset start trim.
        let xml = try FCPXMLEditExporter.render(timeline)
        let doc = try FCPXMLEditExporter.validateXML(xml)
        let formats = try doc.nodes(forXPath: "//resources/format")
        #expect(formats.count == 3)
        #expect(xml.contains(#"name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080""#))
        #expect(xml.contains(#"name="FFVideoFormat3840x2160p50" frameDuration="1/50s" width="3840" height="2160""#))
        let shortAsset = try #require(try doc.nodes(forXPath: "//resources/asset[@name='Short Close-up']").first as? XMLElement)
        #expect(shortAsset.attribute(forName: "hasAudio") == nil)
        #expect(shortAsset.attribute(forName: "duration")?.stringValue == "500/50s")
        let preRollClip = try #require(try doc.nodes(forXPath: "//mc-angle[@angleID='preroll']/asset-clip").first as? XMLElement)
        #expect(preRollClip.attribute(forName: "offset")?.stringValue == "0s")
        #expect(preRollClip.attribute(forName: "start")?.stringValue == "60/30s")

        // 2. Trailing safety window: 10s take, beat at 7.0s, tight fails at 9.5s (inside unrecoverable tail).
        let tailWide = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 10)
        let tailTight = makeAngle(id: "tight", name: "Tight", role: .closeUp, duration: 10)
        let tailWideTL = makeUniformVideoTimeline(angleID: tailWide.id, duration: 10) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.65, sharpness: 0.80, confidence: 0.90)
        }
        let tailTightTL = makeUniformVideoTimeline(angleID: tailTight.id, duration: 10) { t in
            if t >= 7.0 && t < 9.5 {
                return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.96, sharpness: 0.96, confidence: 0.96)
            }
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.10, sharpness: 0.10, occlusionScore: 0.90, confidence: 0.20)
        }
        let tailTimeline = try planner.plan(
            showTitle: "Trailing Safety Window",
            angles: [tailWide, tailTight],
            videoTimelines: [tailWide.id: tailWideTL, tailTight.id: tailTightTL],
            audioTimeline: makeAudioTimeline(duration: 10, transitionsAt: [7.0: [.beat]]),
            frameRate: .fps30
        )
        #expect(tailTimeline.decisions.count == 1)
        #expect(tailTimeline.decisions[0].angleID == tailWide.id)

        // 3. Wide safety occluded -> fallback routes to healthy alternative and emits a warning.
        let blockedWide = makeAngle(id: "wide", name: "Blocked Wide", role: .wideSafety, isWideSafety: true, duration: 12)
        let failingTight = makeAngle(id: "tight1", name: "Tight 1", role: .closeUp, duration: 12)
        let healthyBackup = makeAngle(id: "med", name: "Medium Backup", role: .medium, duration: 12)
        let blockedWideTL = makeUniformVideoTimeline(angleID: blockedWide.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.1, sharpness: 0.1, occlusionScore: 0.95, confidence: 0.1)
        }
        let failingTightTL = makeUniformVideoTimeline(angleID: failingTight.id, duration: 12) { t in
            if t < 5.0 {
                return FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.96, sharpness: 0.96, confidence: 0.96)
            }
            return FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.1, sharpness: 0.1, occlusionScore: 0.9, confidence: 0.1)
        }
        let healthyBackupTL = makeUniformVideoTimeline(angleID: healthyBackup.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.80, sharpness: 0.85, confidence: 0.90)
        }
        let blockedWideResult = try planner.plan(
            showTitle: "Blocked Wide Fallback",
            angles: [blockedWide, failingTight, healthyBackup],
            videoTimelines: [blockedWide.id: blockedWideTL, failingTight.id: failingTightTL, healthyBackup.id: healthyBackupTL],
            audioTimeline: makeAudioTimeline(duration: 12),
            frameRate: .fps30
        )
        #expect(blockedWideResult.decisions.count == 2)
        #expect(blockedWideResult.decisions[1].angleID == healthyBackup.id)
        #expect(!blockedWideResult.guardrailReport.warnings.isEmpty)
    }

    @Test("Whole-token cue matching, exact wide selector, 50 fps preset, duplicate cues, and overwrite protection")
    func cueTokensWideSelectors50FPSDuplicateCuesAndOverwriteGuard() throws {
        // 1. Whole-token cue matching: camera named "A" must NOT steal cue "Piano" from the instrument camera!
        let camA = makeAngle(id: "a", name: "A", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 14)
        let camB = makeAngle(id: "b", name: "B", role: .closeUp, duration: 14)
        let piano = makeAngle(id: "keys", name: "Keys", role: .instrument, duration: 14)

        let tlA = makeUniformVideoTimeline(angleID: camA.id, duration: 14) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.60, sharpness: 0.80, confidence: 0.90)
        }
        let tlB = makeUniformVideoTimeline(angleID: camB.id, duration: 14) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.95, sharpness: 0.94, confidence: 0.95)
        }
        let tlPiano = makeUniformVideoTimeline(angleID: piano.id, duration: 14) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.88, sharpness: 0.90, confidence: 0.92)
        }

        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))
        let cueTimeline = try planner.plan(
            showTitle: "Token Matching",
            angles: [camA, camB, piano],
            videoTimelines: [camA.id: tlA, camB.id: tlB, piano.id: tlPiano],
            audioTimeline: makeAudioTimeline(duration: 14),
            cueMarkers: [TakeCueMarker(elapsedSeconds: 6.0, label: "Piano")],
            frameRate: .fps50
        )
        #expect(cueTimeline.frameRate == .fps50)
        #expect(cueTimeline.decisions.count == 2)
        #expect(cueTimeline.decisions[1].angleID == piano.id)
        let xml50 = try FCPXMLEditExporter.render(cueTimeline)
        #expect(xml50.contains(#"frameDuration="1/50s""#))
        #expect(xml50.contains(#"FFVideoFormat1080p50"#))

        // 2. CLI --fps 50 accepted; unsupported --fps 42 rejected.
        let opts50 = try StageCamEditCLI.parse(["--angles", "/tmp/a.mov", "--fps", "50"])
        #expect(opts50.frameRate == .fps50)
        #expect(throws: EditorError.unsupportedFrameRate("42")) {
            _ = try StageCamEditCLI.parse(["--angles", "/tmp/a.mov", "--fps", "42"])
        }

        // 3. Explicit --wide matches exact "Wide" before partial "WideLeft", and rejects ambiguous role selector.
        let exactWideAngles = try StageCamEditCLI.resolveAngles(
            specs: ["WideLeft:wide=/tmp/a.mov", "Wide:wide=/tmp/b.mov"],
            manifest: nil,
            wideSafetySelector: "Wide"
        )
        #expect(exactWideAngles[0].isWideSafety == false)
        #expect(exactWideAngles[1].isWideSafety == true)
        #expect(throws: EditorError.self) {
            _ = try StageCamEditCLI.resolveAngles(
                specs: ["WideLeft:wide=/tmp/a.mov", "WideRight:wide=/tmp/b.mov"],
                manifest: nil,
                wideSafetySelector: "wide"
            )
        }

        // 4. Output path overwriting an input file (or symlink to it) is rejected cleanly.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-overwrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let inputClip = tempDir.appendingPathComponent("cam1.mov")
        let aliasClip = tempDir.appendingPathComponent("alias.mov")
        try Data("stub".utf8).write(to: inputClip)
        try FileManager.default.createSymbolicLink(at: aliasClip, withDestinationURL: inputClip)

        #expect(throws: EditorError.outputOverwritesInput(inputClip.path)) {
            try StageCamEditCLI.validateOutputDoesNotOverwriteInputs(outputURL: inputClip, inputURLs: [inputClip])
        }
        #expect(throws: EditorError.outputOverwritesInput(aliasClip.path)) {
            try StageCamEditCLI.validateOutputDoesNotOverwriteInputs(outputURL: aliasClip, inputURLs: [inputClip])
        }

        // 5. Duplicate cue IDs are rejected by manifest decoder and never trap FCPXML exporter.
        let dupUUID = UUID()
        let dupJSON = """
        {
          "schemaVersion": 1,
          "id": "11111111-2222-3333-4444-555555555555",
          "showTitle": "Dup Cue Test",
          "startedAtUTC": "2026-12-22T01:00:00Z",
          "cameras": [],
          "markers": [
            {"id": "\(dupUUID.uuidString)", "elapsedSeconds": 2.0, "label": "One"},
            {"id": "\(dupUUID.uuidString)", "elapsedSeconds": 4.0, "label": "Two"}
          ]
        }
        """
        #expect(throws: EditorError.duplicateCueID(dupUUID)) {
            _ = try TakeSidecarManifest.decode(from: Data(dupJSON.utf8))
        }
        var manualTimeline = cueTimeline
        manualTimeline.suppressedCues = [
            SuppressedCueNote(cueID: dupUUID, label: "One", elapsedSeconds: 2.0, reason: "First"),
            SuppressedCueNote(cueID: dupUUID, label: "Two", elapsedSeconds: 4.0, reason: "Second"),
        ]
        _ = try FCPXMLEditExporter.render(manualTimeline)
    }

    @Test("Short clip exits before unrecoverable tail, audio offset aligns cuts, program audio coverage warns, and unsafe frame-0 cue is reported")
    func round2TailExitAudioOffsetCoverageAndOpeningCueSuppression() throws {
        let planner = EditorialPlanner(config: EditorialGuardrailConfig(minShotDurationSeconds: 2.5))

        // 1. A 9-second close-up inside a 10-second take must switch back to wide at t = 7.5s (last legal cut)
        // rather than extending past 9s!
        let wide10 = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 10)
        let short9 = makeAngle(id: "short9", name: "Close-up 9s", role: .closeUp, duration: 9)
        let wide10TL = makeUniformVideoTimeline(angleID: wide10.id, duration: 10) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: 0.60, sharpness: 0.80, confidence: 0.90)
        }
        let short9TL = makeUniformVideoTimeline(angleID: short9.id, duration: 9) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.96, sharpness: 0.95, confidence: 0.95)
        }
        let shortTailResult = try planner.plan(
            showTitle: "Short Clip Tail Exit",
            angles: [wide10, short9],
            videoTimelines: [wide10.id: wide10TL, short9.id: short9TL],
            audioTimeline: makeAudioTimeline(duration: 10),
            frameRate: .fps30
        )
        #expect(shortTailResult.decisions.count == 2)
        #expect(shortTailResult.decisions[0].angleID == short9.id)
        #expect(shortTailResult.decisions[0].endSeconds <= 7.55)
        #expect(shortTailResult.decisions[1].angleID == wide10.id)
        #expect(shortTailResult.decisions[1].reason == .wideSafetyFallback(trigger: .missingSignal))

        // 2. Program audio offset shifts beat at source 3.0s -> timeline 8.0s when master audio starts at +5.0s,
        // and warns about uncovered 0..5s program audio interval.
        let wide16 = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, duration: 16)
        let tight16 = makeAngle(id: "tight", name: "Tight", role: .closeUp, duration: 16)
        let wide16TL = makeUniformVideoTimeline(angleID: wide16.id, duration: 16) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: t < 6.0 ? 0.95 : 0.55, sharpness: 0.90, confidence: 0.95)
        }
        let tight16TL = makeUniformVideoTimeline(angleID: tight16.id, duration: 16) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: t < 6.0 ? 0.01 : 0.14, framingScore: t < 6.0 ? 0.35 : 0.96, sharpness: t < 6.0 ? 0.40 : 0.94, confidence: 0.95)
        }
        let offsetMaster = MasterAudioInput(
            id: "master-audio",
            displayName: "Late Master",
            mediaURL: URL(fileURLWithPath: "/tmp/stagecam-test/late-master.wav"),
            timeOffsetSeconds: 5.0,
            durationSeconds: 11.0
        )
        let offsetResult = try planner.plan(
            showTitle: "Offset Master Audio",
            angles: [wide16, tight16],
            videoTimelines: [wide16.id: wide16TL, tight16.id: tight16TL],
            audioTimeline: makeAudioTimeline(duration: 11, transitionsAt: [3.0: [.beat]]),
            masterAudio: offsetMaster,
            frameRate: .fps30
        )
        try #require(offsetResult.decisions.count == 2)
        #expect(offsetResult.decisions[1].angleID == tight16.id)
        #expect(abs(offsetResult.decisions[1].startSeconds - 8.0) < 0.05)
        #expect(offsetResult.guardrailReport.warnings.contains(where: { $0.contains("uncovered audio interval") }))

        // 3. 29.97 fps cut at t = 9.0s in a 12.0s take succeeds because lookahead checks last visible frame (11.978s < 12.0s).
        let ntscWide = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 12)
        let ntscTight = makeAngle(id: "tight", name: "Tight", role: .closeUp, duration: 12)
        let ntscWideTL = makeUniformVideoTimeline(angleID: ntscWide.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, framingScore: t < 8.0 ? 0.95 : 0.50, sharpness: 0.90, confidence: 0.95)
        }
        let ntscTightTL = makeUniformVideoTimeline(angleID: ntscTight.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: t < 8.0 ? 0.01 : 0.14, framingScore: t < 8.0 ? 0.35 : 0.96, sharpness: t < 8.0 ? 0.40 : 0.95, confidence: 0.95)
        }
        let ntscResult = try planner.plan(
            showTitle: "NTSC Trailing Cut",
            angles: [ntscWide, ntscTight],
            videoTimelines: [ntscWide.id: ntscWideTL, ntscTight.id: ntscTightTL],
            audioTimeline: makeAudioTimeline(duration: 12, transitionsAt: [9.0: [.beat]]),
            frameRate: .fps29_97
        )
        try #require(ntscResult.decisions.count == 2)
        #expect(ntscResult.decisions[1].angleID == ntscTight.id)

        // 4. Opening cue at frame 0 requesting an unsafe angle is explicitly recorded in suppressedCues.
        let unsafeTightTL = makeUniformVideoTimeline(angleID: ntscTight.id, duration: 12) { t in
            FrameSample(timestampSeconds: t, faceCount: 0, framingScore: 0.1, sharpness: 0.1, occlusionScore: 0.9, confidence: 0.1)
        }
        let openingCueResult = try planner.plan(
            showTitle: "Opening Cue Suppression",
            angles: [ntscWide, ntscTight],
            videoTimelines: [ntscWide.id: ntscWideTL, ntscTight.id: unsafeTightTL],
            audioTimeline: makeAudioTimeline(duration: 12),
            cueMarkers: [TakeCueMarker(elapsedSeconds: 0.0, label: "Tight Intro")],
            frameRate: .fps30
        )
        #expect(openingCueResult.decisions[0].angleID == ntscWide.id)
        #expect(openingCueResult.suppressedCues.count == 1)
        #expect(openingCueResult.suppressedCues[0].label == "Tight Intro")

        // 5. No wide camera present: close-up must NOT lose its face/framing checks when auto-selected as fallback.
        let noWideAngles = try StageCamEditCLI.resolveAngles(
            specs: ["closeup=/tmp/solo.mov", "medium=/tmp/stage.mov"],
            manifest: nil,
            wideSafetySelector: nil
        )
        #expect(noWideAngles[0].role == .closeUp)
        #expect(noWideAngles[0].isWideSafety == false)
        #expect(noWideAngles[1].isWideSafety == true)
    }

    @Test("Issue #63 Bad Take cues never trigger automatic camera cuts and export as incomplete FCPXML review markers")
    func badTakeCuesExcludedFromAutomaticCuts() throws {
        let wide = makeAngle(id: "wide", name: "Wide", role: .wideSafety, isWideSafety: true, isProgramAudio: true, duration: 20)
        let tight = makeAngle(id: "tight", name: "Close-up", role: .closeUp, duration: 20)
        let wideTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.08, framingScore: 0.88, sharpness: 0.90, confidence: 0.92)
        }
        let tightTL = makeUniformVideoTimeline(angleID: tight.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: 0.94, sharpness: 0.94, confidence: 0.94)
        }

        let badTakeCue = TakeCueMarker(
            elapsedSeconds: 8.0,
            label: "Bad Take 1",
            note: "Mic bump",
            cueType: "badTake"
        )
        let planner = EditorialPlanner(config: .init(
            minShotDurationSeconds: 2.0,
            maxShotDurationSeconds: 25.0,
            strictlyHonorLiveCues: true
        ))
        let plan = try planner.plan(
            showTitle: "Bad Take Guardrail",
            angles: [wide, tight],
            videoTimelines: [wide.id: wideTL, tight.id: tightTL],
            audioTimeline: makeAudioTimeline(duration: 20),
            cueMarkers: [badTakeCue],
            frameRate: .fps30
        )

        // Bad Take cue must NOT cause an automatic cut at t = 8.0s and is recorded as suppressed for review.
        #expect(plan.decisions.count == 1)
        #expect(plan.decisions[0].angleID == tight.id)
        #expect(plan.guardrailReport.liveCueHonoredCount == 0)
        #expect(plan.suppressedCues.count == 1)
        #expect(plan.suppressedCues[0].cueID == badTakeCue.id)

        // FCPXML preserves the Bad Take marker with completed="0" for human review.
        let xml = try FCPXMLEditExporter.render(plan)
        let doc = try FCPXMLEditExporter.validateXML(xml)
        let markers = try doc.nodes(forXPath: "//sequence/spine/mc-clip/marker").compactMap { $0 as? XMLElement }
        let badMarker = try #require(markers.first { $0.attribute(forName: "value")?.stringValue == "Cue: Bad Take 1" })
        #expect(badMarker.attribute(forName: "completed")?.stringValue == "0")

        // Verify Segment exports as <chapter-marker> and ranged Highlight crossing a cut emits
        // clipped <keyword> segments on both <mc-clip>s.
        let typedCues = [
            TakeCueMarker(elapsedSeconds: 4.0, label: "Song 1", cueType: "segment"),
            TakeCueMarker(
                elapsedSeconds: 10.0,
                label: "Highlight 1",
                note: "Big finish",
                cueType: "highlight",
                rangeStartOffsetSeconds: 5.0,
                rangeEndOffsetSeconds: 15.0
            ),
        ]
        let wideLeadTL = makeUniformVideoTimeline(angleID: wide.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.12, framingScore: t < 10.0 ? 0.96 : 0.80, sharpness: 0.94, confidence: 0.95)
        }
        let tightLeadTL = makeUniformVideoTimeline(angleID: tight.id, duration: 20) { t in
            FrameSample(timestampSeconds: t, faceCount: 1, primaryFaceCoverage: 0.14, framingScore: t < 10.0 ? 0.72 : 0.96, sharpness: 0.94, confidence: 0.95)
        }
        let cutTimeline = try planner.plan(
            showTitle: "Typed Cue AI Export",
            angles: [wide, tight],
            videoTimelines: [wide.id: wideLeadTL, tight.id: tightLeadTL],
            audioTimeline: makeAudioTimeline(duration: 20),
            cueMarkers: typedCues,
            frameRate: .fps30
        )
        #expect(cutTimeline.decisions.count >= 2)
        let typedXML = try FCPXMLEditExporter.render(cutTimeline)
        let typedDoc = try FCPXMLEditExporter.validateXML(typedXML)
        let chapters = try typedDoc.nodes(forXPath: "//sequence/spine/mc-clip/chapter-marker").compactMap { $0 as? XMLElement }
        #expect(chapters.count == 1)
        #expect(chapters[0].attribute(forName: "value")?.stringValue == "Cue: Song 1")
        let keywords = try typedDoc.nodes(forXPath: "//sequence/spine/mc-clip/keyword").compactMap { $0 as? XMLElement }
        #expect(keywords.count >= 2)
        #expect(keywords.allSatisfy { $0.attribute(forName: "value")?.stringValue == "Highlight" })
        // Total Highlight duration across split <mc-clip> segments equals the full 10s (300 frames) range.
        let totalHighlightFrames = keywords.compactMap { elem -> Int? in
            guard let dur = elem.attribute(forName: "duration")?.stringValue,
                  let slash = dur.firstIndex(of: "/")
            else { return nil }
            return Int(dur[..<slash])
        }.reduce(0, +)
        #expect(totalHighlightFrames == 300)
    }
}
