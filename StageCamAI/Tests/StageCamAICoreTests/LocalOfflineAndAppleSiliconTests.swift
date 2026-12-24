import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import StageCamAICore

@Suite("Offline Zero-Network Enforcement & Apple Silicon Vision/SoundAnalysis")
struct LocalOfflineAndAppleSiliconTests {
    @Test("Static source audit confirms zero network APIs, cloud endpoints, or URLSession usage in StageCamAI/Sources")
    func zeroNetworkSourceAudit() throws {
        // Locate StageCamAI/Sources relative to this test file.
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent() // StageCamAICoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // StageCamAI
        let sourcesDir = packageRoot.appendingPathComponent("Sources", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: sourcesDir.path))

        let enumerator = try #require(FileManager.default.enumerator(
            at: sourcesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ))

        let forbiddenTokens = [
            "URLSession",
            "NSURLConnection",
            "NWConnection",
            "NWBrowser",
            "NWPathMonitor",
            "import Network",
            "import CFNetwork",
            "http://",
            "https://",
            "api.openai.com",
            "generativelanguage.googleapis.com",
            "api.anthropic.com",
        ]

        var swiftFileCount = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            swiftFileCount += 1
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            for token in forbiddenTokens {
                #expect(
                    !content.contains(token),
                    "Forbidden network/cloud token '\(token)' found in \(fileURL.lastPathComponent)"
                )
            }
        }
        #expect(swiftFileCount >= 5)
    }

    @Test("Runtime offline policy rejects remote HTTP/HTTPS URLs across planner, analyzers, manifest, and CLI")
    func rejectsRemoteURLsAtRuntime() async throws {
        let remoteURL = try #require(URL(string: "https://example.com/camera1.mov"))
        let remoteAngle = AngleInput(
            id: "remote",
            displayName: "Remote Camera",
            role: .wideSafety,
            mediaURL: remoteURL
        )

        #expect(throws: EditorError.nonLocalMediaURL("https://example.com/camera1.mov")) {
            try remoteAngle.validateLocalURL()
        }
        #expect(throws: EditorError.nonLocalMediaURL("https://example.com/camera1.mov")) {
            _ = try StageCamEditCLI.resolveLocalFileURL("https://example.com/camera1.mov")
        }
        #expect(throws: EditorError.nonLocalMediaURL("https://example.com/show-take.json")) {
            _ = try TakeSidecarManifest.load(from: URL(string: "https://example.com/show-take.json")!)
        }

        let vision = VisionAngleFrameAnalyzer()
        await #expect(throws: EditorError.nonLocalMediaURL("https://example.com/camera1.mov")) {
            _ = try await vision.analyze(angle: remoteAngle, sampleIntervalSeconds: 0.5)
        }

        let audio = SoundAnalysisAudioAnalyzer()
        await #expect(throws: EditorError.nonLocalMediaURL("https://example.com/audio.wav")) {
            _ = try await audio.analyze(audioURL: URL(string: "https://example.com/audio.wav")!, windowDurationSeconds: 0.5)
        }

        // Network-mounted volumes (e.g., SMB/NFS under /Volumes) must also be rejected when volumeIsLocal == false.
        let smbClip = URL(fileURLWithPath: "/Volumes/StudioNAS/show/cam1.mov")
        let smbProbe: @Sendable (URL) -> Bool? = { _ in false }
        #expect(throws: EditorError.nonLocalMediaURL(smbClip.path)) {
            try LocalStoragePolicy.validateLocalURL(smbClip, volumeLocalityProbe: smbProbe)
        }
        #expect(throws: EditorError.nonLocalMediaURL(smbClip.path)) {
            _ = try StageCamEditCLI.resolveLocalFileURL(smbClip.path, volumeLocalityProbe: smbProbe)
        }
        #expect(throws: EditorError.nonLocalMediaURL(smbClip.path)) {
            _ = try TakeSidecarManifest.load(from: smbClip, volumeLocalityProbe: smbProbe)
        }
        #expect(throws: EditorError.nonLocalMediaURL(smbClip.path)) {
            try StageCamEditCLI.validateOutputDoesNotOverwriteInputs(
                outputURL: smbClip,
                inputURLs: [],
                volumeLocalityProbe: smbProbe
            )
        }

        // Unknown/unreadable volume locality (probe returns nil) must fail closed under the offline policy.
        let nilProbe: @Sendable (URL) -> Bool? = { _ in nil }
        #expect(throws: EditorError.nonLocalMediaURL(smbClip.path)) {
            try LocalStoragePolicy.validateLocalURL(smbClip, volumeLocalityProbe: nilProbe)
        }

        // Damaged audio file must report decode/track error rather than silently succeeding as silence,
        // and audio-only WAV passed to VisionAngleFrameAnalyzer must be rejected with missingVideoTrack.
        let badAudioDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-bad-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: badAudioDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: badAudioDir) }
        let corruptWav = badAudioDir.appendingPathComponent("corrupt.wav")
        try Data("NOT_A_VALID_WAV_HEADER".utf8).write(to: corruptWav)
        await #expect(throws: (any Error).self) {
            _ = try await audio.analyze(audioURL: corruptWav, windowDurationSeconds: 0.5)
        }
        let validWav = badAudioDir.appendingPathComponent("audio-only.wav")
        try writeSyntheticWav(to: validWav, durationSeconds: 2.0, sampleRate: 16_000)
        let audioOnlyAngle = AngleInput(id: "wav", displayName: "WAV", role: .wideSafety, mediaURL: validWav)
        await #expect(throws: EditorError.missingVideoTrack(validWav.path)) {
            _ = try await vision.analyze(angle: audioOnlyAngle, sampleIntervalSeconds: 0.5)
        }
    }

    @Test("Real Apple Silicon Vision + SoundAnalysis + AVFoundation pipeline analyzes local synthetic clips end-to-end")
    func endToEndAppleSiliconLocalPipeline() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-ai-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wideURL = dir.appendingPathComponent("wide.mov")
        let tightURL = dir.appendingPathComponent("tight.mov")
        let audioURL = dir.appendingPathComponent("master.wav")

        // Generate 6-second local clips:
        // - wide.mov: crisp high-contrast checkerboard texture throughout
        // - tight.mov: solid black/occluded throughout so Vision detects occlusion and guards against cutting to it
        // - master.wav: silence 0..2s, loud 440Hz tone 2..4s, silence 4..6s so AVFoundation DSP detects phrase boundaries
        try await writeSyntheticVideo(to: wideURL, durationSeconds: 6.0, fps: 10, occluded: false)
        try await writeSyntheticVideo(to: tightURL, durationSeconds: 6.0, fps: 10, occluded: true)
        try writeSyntheticWav(to: audioURL, durationSeconds: 6.0, sampleRate: 16_000)

        let wideAngle = AngleInput(
            id: "wide",
            displayName: "Wide Safety — Pocket 3",
            role: .wideSafety,
            isWideSafety: true,
            isProgramAudio: true,
            mediaURL: wideURL,
            width: 160,
            height: 90,
            frameRate: 30
        )
        let tightAngle = AngleInput(
            id: "tight",
            displayName: "Close-up — Pocket 4P",
            role: .closeUp,
            isWideSafety: false,
            mediaURL: tightURL,
            width: 160,
            height: 90,
            frameRate: 30
        )

        let vision = VisionAngleFrameAnalyzer()
        let wideAnalysis = try await vision.analyze(angle: wideAngle, sampleIntervalSeconds: 2.0)
        let tightAnalysis = try await vision.analyze(angle: tightAngle, sampleIntervalSeconds: 2.0)

        #expect(wideAnalysis.samples.count >= 3)
        #expect(tightAnalysis.samples.count >= 3)
        // High-contrast checkerboard must score much sharper and far less occluded than solid black frame.
        let wideMeanSharpness = wideAnalysis.samples.map(\.sharpness).reduce(0, +) / Double(wideAnalysis.samples.count)
        let tightMeanOcclusion = tightAnalysis.samples.map(\.occlusionScore).reduce(0, +) / Double(tightAnalysis.samples.count)
        #expect(wideMeanSharpness > 0.5)
        #expect(tightMeanOcclusion > 0.8)

        let soundAnalyzer = SoundAnalysisAudioAnalyzer()
        let audioAnalysis = try await soundAnalyzer.analyze(audioURL: audioURL, windowDurationSeconds: 0.5)
        #expect(audioAnalysis.samples.count >= 10)
        // Verify PCM DSP detects quiet -> tone phrase boundary transition.
        let detectedTransitions = audioAnalysis.samples.flatMap(\.transitions)
        #expect(detectedTransitions.contains(.phraseBoundary) || detectedTransitions.contains(.beat))

        // Run full pipeline end-to-end using the real Vision + SoundAnalysis analyzers.
        let pipeline = LocalAIEditorPipeline(
            frameAnalyzer: vision,
            audioAnalyzer: soundAnalyzer,
            guardrails: EditorialGuardrailConfig(minShotDurationSeconds: 2.5)
        )
        let result = try await pipeline.run(
            showTitle: "Local Apple Silicon Smoke",
            angles: [wideAngle, tightAngle],
            programAudioURL: audioURL,
            cueMarkers: [
                TakeCueMarker(elapsedSeconds: 3.0, label: "Cue 1", note: "Mid-piece check")
            ],
            frameRate: .fps30,
            sampleIntervalSeconds: 2.0
        )

        // Because tight.mov is completely occluded, wide safety must be held cleanly with valid FCPXML v1.11.
        #expect(result.timeline.guardrailReport.offlineOnlyExecution)
        #expect(result.timeline.decisions.allSatisfy { $0.angleID == wideAngle.id })
        #expect(result.timeline.guardrailReport.shortestShotDurationSeconds >= 2.5)
        #expect(result.timeline.masterAudio?.mediaURL == audioURL)
        #expect(result.timeline.programAudioAngleID == result.timeline.masterAudio?.id)

        let doc = try FCPXMLEditExporter.validateXML(result.fcpxml)
        let cueMarkers = try doc.nodes(forXPath: "//marker[@value='Cue: Cue 1']")
        #expect(cueMarkers.count == 1)

        // Verify supplied external master audio is exported as its own multicam angle and wired as continuous audio,
        // while video-only camera assets do not fabricate audio tracks.
        let masterAudioSources = try doc.nodes(forXPath: "//sequence/spine/mc-clip/mc-source[@srcEnable='audio']")
        #expect(masterAudioSources.count == result.timeline.decisions.count)
        let firstAudioSource = try #require(masterAudioSources.first as? XMLElement)
        #expect(firstAudioSource.attribute(forName: "angleID")?.stringValue == "master-audio")
        let wideAsset = try #require(try doc.nodes(forXPath: "//resources/asset[@name='Wide Safety — Pocket 3']").first as? XMLElement)
        #expect(wideAsset.attribute(forName: "hasAudio") == nil)
        // Source 10 fps clip preserves its real 1/10s rational frame duration instead of substituting 23.976 fps.
        #expect(result.fcpxml.contains(#"frameDuration="1/10s""#))
    }

    // MARK: - Local Synthetic Media Helpers (100% Offline)

    private func writeSyntheticVideo(to url: URL, durationSeconds: Double, fps: Int, occluded: Bool) async throws {
        let width = 160
        let height = 90
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Uncompressed 32BGRA passthrough avoids VideoToolbox / VTEncoderXPCService hardware
        // encoder hangs on headless macOS CI virtual machines while remaining readable by AVAssetImageGenerator.
        var formatDesc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: Int32(width),
            height: Int32(height),
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard descStatus == noErr, let formatDesc else {
            throw EditorError.invalidFCPXML("Failed to create CMVideoFormatDescription (\(descStatus))")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDesc)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? EditorError.invalidFCPXML("AVAssetWriter.startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((durationSeconds * Double(fps)).rounded())
        for frame in 0..<totalFrames {
            var spins = 0
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw writer.error ?? EditorError.invalidFCPXML("AVAssetWriter stopped mid-write (status=\(writer.status.rawValue))")
                }
                spins += 1
                if spins > 2_000 {
                    throw EditorError.invalidFCPXML("Timed out waiting for AVAssetWriterInput readiness")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            var pbOpt: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &pbOpt
            )
            guard status == kCVReturnSuccess, let pb = pbOpt else {
                throw EditorError.invalidFCPXML("Failed to allocate synthetic CVPixelBuffer")
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = y * bytesPerRow + x * 4
                        let luma: UInt8
                        if occluded {
                            luma = 4
                        } else {
                            let check = (((x / 8) + (y / 8)) % 2 == 0)
                            luma = check ? 235 : 25
                        }
                        ptr[offset] = luma
                        ptr[offset + 1] = luma
                        ptr[offset + 2] = luma
                        ptr[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            var frameDesc: CMVideoFormatDescription?
            let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescriptionOut: &frameDesc
            )
            guard fdStatus == noErr, let frameDesc else {
                throw EditorError.invalidFCPXML("CMVideoFormatDescriptionCreateForImageBuffer failed (\(fdStatus))")
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                presentationTimeStamp: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)),
                decodeTimeStamp: .invalid
            )
            var sampleBuf: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescription: frameDesc,
                sampleTiming: &timing,
                sampleBufferOut: &sampleBuf
            )
            guard sbStatus == noErr, let sampleBuf else {
                throw EditorError.invalidFCPXML("CMSampleBufferCreateReadyWithImageBuffer failed (\(sbStatus))")
            }
            guard input.append(sampleBuf) else {
                throw writer.error ?? EditorError.invalidFCPXML("AVAssetWriterInput.append failed at frame \(frame)")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        if let err = writer.error { throw err }
    }

    private func writeSyntheticWav(to url: URL, durationSeconds: Double, sampleRate: Int) throws {
        let totalSamples = Int((durationSeconds * Double(sampleRate)).rounded())
        var pcm = [Int16](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            if t >= 2.0 && t < 4.0 {
                let value = sin(2.0 * Double.pi * 440.0 * t) * 0.75
                pcm[i] = Int16(value * Double(Int16.max))
            } else {
                pcm[i] = 0
            }
        }

        // Write standard 16-bit mono RIFF/WAVE header + PCM payload.
        let dataSize = UInt32(totalSamples * 2)
        let chunkSize = UInt32(36) + dataSize
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(littleEndian: chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(littleEndian: UInt32(16))
        wav.append(littleEndian: UInt16(1)) // PCM
        wav.append(littleEndian: UInt16(1)) // Mono
        wav.append(littleEndian: UInt32(sampleRate))
        wav.append(littleEndian: UInt32(sampleRate * 2))
        wav.append(littleEndian: UInt16(2))
        wav.append(littleEndian: UInt16(16))
        wav.append(contentsOf: "data".utf8)
        wav.append(littleEndian: dataSize)
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: url, options: [.atomic])
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
