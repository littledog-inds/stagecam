import Foundation
import Testing
@testable import StageCamKit

@Suite("SMPTE 12M LTC Generator & Pre-Show Checklist")
struct LTCAndChecklistTests {

    // MARK: - SMPTE 12M 80-bit Frame Layout & Parity

    @Test("80-bit SMPTE 12M frame encodes BCD fields, DF flag, parity bit, and 0x3FFD sync word")
    func exact80BitFrameLayout() throws {
        // 12:34:56;23 at 29.97 DF
        let tc = try SMPTETimecode(hours: 12, minutes: 34, seconds: 56, frames: 23, frameRate: .fps2997DropFrame)
        let bits = try LTCGenerator.encodeFrameBits(timecode: tc, frameRate: .fps2997DropFrame)
        #expect(bits.count == 80)

        // Frame units = 3 (0011 LSB-first -> 1, 1, 0, 0)
        #expect(Array(bits[0..<4]) == [true, true, false, false])
        // Frame tens = 2 (10 LSB-first -> 0, 1)
        #expect(Array(bits[8..<10]) == [false, true])
        // Drop-frame flag bit 10 = 1
        #expect(bits[10] == true)
        // Color-frame flag bit 11 = 0
        #expect(bits[11] == false)

        // Seconds units = 6 (0110 LSB-first -> 0, 1, 1, 0)
        #expect(Array(bits[16..<20]) == [false, true, true, false])
        // Seconds tens = 5 (101 LSB-first -> 1, 0, 1)
        #expect(Array(bits[24..<27]) == [true, false, true])

        // Minutes units = 4 (0100 LSB-first -> 0, 0, 1, 0)
        #expect(Array(bits[32..<36]) == [false, false, true, false])
        // Minutes tens = 3 (011 LSB-first -> 1, 1, 0)
        #expect(Array(bits[40..<43]) == [true, true, false])

        // Hours units = 2 (0010 LSB-first -> 0, 1, 0, 0)
        #expect(Array(bits[48..<52]) == [false, true, false, false])
        // Hours tens = 1 (01 LSB-first -> 1, 0)
        #expect(Array(bits[56..<58]) == [true, false])

        // Sync word bits 64..79 = 0x3FFD (0011 1111 1111 1101)
        let expectedSync: [Bool] = [
            false, false,
            true, true, true, true,
            true, true, true, true,
            true, true, true, true,
            false, true,
        ]
        #expect(Array(bits[64..<80]) == expectedSync)

        // Even parity across all 80 bits (polarity correction bit 27 for 29.97 DF, bit 59 remains 0)
        #expect(bits[59] == false)
        let oneCount = bits.filter { $0 }.count
        #expect(oneCount % 2 == 0)

        // Packed 10-byte representation matches bit order
        let bytes = try LTCGenerator.encodeFrameBytes(timecode: tc, frameRate: .fps2997DropFrame)
        #expect(bytes.count == 10)
        #expect(bytes[8] == 0xFC) // bits 64..71: 0,0,1,1,1,1,1,1 -> 0b11111100
        #expect(bytes[9] == 0xBF) // bits 72..79: 1,1,1,1,1,1,0,1 -> 0b10111111
    }

    @Test("25 fps places biphase polarity correction on bit 59 while 24/29.97/30 fps use bit 27")
    func biphaseCorrectionBitPositionByFrameRate() throws {
        // 00:00:00:00 has 13 ones in sync word -> parity bit must be 1 to achieve 14 (even) ones.
        let tc25 = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: .fps25)
        let bits25 = try LTCGenerator.encodeFrameBits(timecode: tc25, frameRate: .fps25)
        #expect(bits25[59] == true)
        #expect(bits25[27] == false)
        #expect(bits25.filter { $0 }.count % 2 == 0)

        for rate in [LTCFrameRate.fps24, .fps2997DropFrame, .fps30] {
            let tc = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
            let bits = try LTCGenerator.encodeFrameBits(timecode: tc, frameRate: rate)
            #expect(bits[59] == false)
            #expect(bits.filter { $0 }.count % 2 == 0)
            // For 24 & 30 fps (DF=0), bit 27 must be 1; for 29.97 DF (DF=1 at bit 10), total ones is already 14 so bit 27 is 0.
            #expect(bits[27] == !rate.isDropFrame)
        }
    }

    // MARK: - Strict Validation & 29.97 Drop-Frame Rollover

    @Test("29.97 drop-frame skips frames 00 and 01 at non-10th minutes and keeps them at every 10th minute")
    func dropFrameRolloverRules() throws {
        // 00:00:59;29 -> 00:01:00;02
        let beforeMin1 = try SMPTETimecode(hours: 0, minutes: 0, seconds: 59, frames: 29, frameRate: .fps2997DropFrame)
        let atMin1 = try beforeMin1.nextFrame(frameRate: .fps2997DropFrame)
        #expect(atMin1.formatted == "00:01:00;02")
        #expect(atMin1.hours == 0 && atMin1.minutes == 1 && atMin1.seconds == 0 && atMin1.frames == 2)

        // 00:09:59;29 -> 00:10:00;00 (10th minute keeps 00 & 01)
        let beforeMin10 = try SMPTETimecode(hours: 0, minutes: 9, seconds: 59, frames: 29, frameRate: .fps2997DropFrame)
        let atMin10 = try beforeMin10.nextFrame(frameRate: .fps2997DropFrame)
        #expect(atMin10.formatted == "00:10:00;00")
        let atMin10Frame1 = try atMin10.nextFrame(frameRate: .fps2997DropFrame)
        #expect(atMin10Frame1.formatted == "00:10:00;01")

        // 23:59:59;29 wraps to 00:00:00;00 (minute 0 is divisible by 10)
        let endOfDay = try SMPTETimecode(hours: 23, minutes: 59, seconds: 59, frames: 29, frameRate: .fps2997DropFrame)
        let midnight = try endOfDay.nextFrame(frameRate: .fps2997DropFrame)
        #expect(midnight.formatted == "00:00:00;00")
    }

    @Test("SMPTETimecode rejects out-of-range components and forbidden drop-frame values")
    func strictTimecodeValidation() {
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 24, minutes: 0, seconds: 0, frames: 0)
        }
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 60, seconds: 0, frames: 0)
        }
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 0, seconds: 60, frames: 0)
        }
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 24, frameRate: .fps24)
        }
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 25, frameRate: .fps25)
        }
        // Forbidden DF frames 00 & 01 at minute 01:00
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: 0, frameRate: .fps2997DropFrame)
        }
        #expect(throws: LTCError.self) {
            _ = try SMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: 1, frameRate: .fps2997DropFrame)
        }

        // Codable decoding enforces the exact same bounds and drop-frame rules
        let invalidHourJSON = Data(#"{"hours":24,"minutes":0,"seconds":0,"frames":0,"dropFrame":false}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(SMPTETimecode.self, from: invalidHourJSON)
        }
        let invalidDFJSON = Data(#"{"hours":0,"minutes":1,"seconds":0,"frames":0,"dropFrame":true}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(SMPTETimecode.self, from: invalidDFJSON)
        }
    }

    // MARK: - Full 48 kHz PCM / WAV Round-Trip Across All Frame Rates

    @Test("48 kHz PCM WAV round-trip decodes exact SMPTE timecodes at 24, 25, 29.97 DF, and 30 fps")
    func fullPCMWAVRoundTripAllFrameRates() throws {
        let cases: [(rate: LTCFrameRate, start: (Int, Int, Int, Int), duration: Double)] = [
            (.fps24, (19, 45, 58, 20), 2.0),
            (.fps25, (20, 15, 58, 22), 2.0),
            // Starts just before minute 01 rollover so the decoded WAV proves DF skipping inside audio!
            (.fps2997DropFrame, (14, 0, 58, 25), 3.0),
            (.fps30, (21, 30, 58, 25), 3.0),
        ]

        for testCase in cases {
            let startTC = try SMPTETimecode(
                hours: testCase.start.0,
                minutes: testCase.start.1,
                seconds: testCase.start.2,
                frames: testCase.start.3,
                frameRate: testCase.rate
            )
            let payload = try LTCGenerator.generateChirp(
                startTimecode: startTC,
                frameRate: testCase.rate,
                durationSeconds: testCase.duration,
                sampleRate: LTCGenerator.defaultSampleRate,
                gainDBFS: LTCGenerator.defaultGainDBFS
            )

            // Peak amplitude respects -12 dBFS (~0.251) headroom without clipping.
            let peak = payload.pcmSamples.map { abs($0) }.max() ?? 0
            #expect(peak > 0.20 && peak <= 0.26)

            // Round-trip directly from serialized 16-bit WAV bytes back into SMPTETimecode frames!
            let decoded = try LTCDecoder.decodeWAV(payload.wavData, frameRate: testCase.rate)
            #expect(decoded.count == payload.frameCount)

            var expected = startTC
            for (index, actual) in decoded.enumerated() {
                #expect(actual == expected, "Mismatch at frame \(index) for \(testCase.rate.displayLabel)")
                if index + 1 < decoded.count {
                    expected = try expected.nextFrame(frameRate: testCase.rate)
                }
            }
            #expect(decoded.last == payload.endTimecode)

            if testCase.rate == .fps2997DropFrame {
                #expect(decoded.contains { $0.formatted == "14:00:59;29" })
                #expect(decoded.contains { $0.formatted == "14:01:00;02" })
                #expect(!decoded.contains { $0.minutes == 1 && $0.seconds == 0 && $0.frames < 2 })
            }
        }
    }

    @Test("LTCFrameRate.recommended distinguishes 30/60 integer rates from 29.97/59.94 NTSC and selects all four rates")
    func frameRateRecommendation() {
        #expect(LTCFrameRate.recommended(for: 23.976) == .fps24)
        #expect(LTCFrameRate.recommended(for: 24.0) == .fps24)
        #expect(LTCFrameRate.recommended(for: 25.0) == .fps25)
        #expect(LTCFrameRate.recommended(for: 50.0) == .fps25)
        #expect(LTCFrameRate.recommended(for: 29.97) == .fps2997DropFrame)
        #expect(LTCFrameRate.recommended(for: 59.94) == .fps2997DropFrame)
        #expect(LTCFrameRate.recommended(for: 30.0) == .fps30)
        #expect(LTCFrameRate.recommended(for: 60.0) == .fps30)
        #expect(LTCFrameRate.recommended(for: nil) == .fps30)

        let camA = UUID()
        let camB = UUID()
        let audit24 = FrameRateAudit.evaluate(
            samples: [
                FrameRateCameraSample(cameraID: camA, nickname: "A", fps: 24.0, isConnected: true),
                FrameRateCameraSample(cameraID: camB, nickname: "B", fps: 24.0, isConnected: true),
            ],
            globalOverrideEnabled: false
        )
        #expect(LTCFrameRate.recommended(for: audit24) == .fps24)

        let audit25 = FrameRateAudit.evaluate(
            samples: [
                FrameRateCameraSample(cameraID: camA, nickname: "A", fps: 25.0, isConnected: true),
                FrameRateCameraSample(cameraID: camB, nickname: "B", fps: 25.0, isConnected: true),
            ],
            globalOverrideEnabled: false
        )
        #expect(LTCFrameRate.recommended(for: audit25) == .fps25)

        let audit2997 = FrameRateAudit.evaluate(
            samples: [
                FrameRateCameraSample(cameraID: camA, nickname: "A", fps: 29.97, isConnected: true),
                FrameRateCameraSample(cameraID: camB, nickname: "B", fps: 29.97, isConnected: true),
            ],
            globalOverrideEnabled: false
        )
        #expect(LTCFrameRate.recommended(for: audit2997) == .fps2997DropFrame)

        let audit30 = FrameRateAudit.evaluate(
            samples: [
                FrameRateCameraSample(cameraID: camA, nickname: "A", fps: 30.0, isConnected: true),
                FrameRateCameraSample(cameraID: camB, nickname: "B", fps: 60.0, isConnected: true),
            ],
            globalOverrideEnabled: false
        )
        #expect(LTCFrameRate.recommended(for: audit30) == .fps30)

        // Mixed kit with primary 29.97 camera + overridden 25p camera preserves 29.97 DF recommendation
        let auditMixedNTSC = FrameRateAudit.evaluate(
            samples: [
                FrameRateCameraSample(cameraID: camA, nickname: "Main", fps: 29.97, isConnected: true, isOverrideAllowed: false),
                FrameRateCameraSample(cameraID: camB, nickname: "B-Cam", fps: 25.0, isConnected: true, isOverrideAllowed: true),
            ],
            globalOverrideEnabled: false
        )
        #expect(LTCFrameRate.recommended(for: auditMixedNTSC) == .fps2997DropFrame)

        let auditEmpty = FrameRateAudit.evaluate(samples: [], globalOverrideEnabled: false)
        #expect(LTCFrameRate.recommended(for: auditEmpty) == .fps30)
    }

    @Test("WAV decoder handles Data slices with nonzero startIndex and nextFrameBoundary aligns to grid")
    func wavSliceAndFrameBoundary() throws {
        let startTC = try SMPTETimecode(hours: 10, minutes: 20, seconds: 30, frames: 5, frameRate: .fps25)
        let payload = try LTCGenerator.generateChirp(
            startTimecode: startTC,
            frameRate: .fps25,
            durationSeconds: 0.5
        )
        var prefixed = Data([0xAA, 0xBB, 0xCC, 0xDD])
        prefixed.append(payload.wavData)
        let slice = prefixed.dropFirst(4)
        #expect(slice.startIndex == 4)
        let decoded = try LTCDecoder.decodeWAV(slice, frameRate: .fps25)
        #expect(decoded.count == payload.frameCount)
        #expect(decoded.first == startTC)

        // 39 ms into a second at 25 fps (40 ms/frame) rounds forward cleanly to frame 01 at 40 ms
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let noon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 12, minute: 0, second: 0))!
        let boundary = SMPTETimecode.nextFrameBoundary(after: noon.addingTimeInterval(0.039), frameRate: .fps25, timeZone: utc)
        #expect(boundary.timecode.formatted == "12:00:00:01")
        #expect(abs(boundary.airDate.timeIntervalSince(noon) - 0.040) < 0.0001)
    }

    @Test("SMPTETimecode.fromDate uses exact 30000/1001 drop-frame cadence across minute boundaries")
    func dropFrameWallClockCadence() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 0, minute: 0, second: 0))!

        // Exact frame index 1799 (last frame before 1m) and 1800 (first frame of 1m -> ;02)
        let frameDuration = 1_001.0 / 30_000.0
        let t1799 = midnight.addingTimeInterval((1799.0 + 0.5) * frameDuration)
        let t1800 = midnight.addingTimeInterval((1800.0 + 0.5) * frameDuration)
        let t1801 = midnight.addingTimeInterval((1801.0 + 0.5) * frameDuration)
        #expect(SMPTETimecode.fromDate(t1799, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:00:59;29")
        #expect(SMPTETimecode.fromDate(t1800, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:01:00;02")
        #expect(SMPTETimecode.fromDate(t1801, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:01:00;03")

        // Exact frame index 17981 (last frame before 10m) and 17982 (first frame of 10m -> ;00)
        let t17981 = midnight.addingTimeInterval((17_981.0 + 0.5) * frameDuration)
        let t17982 = midnight.addingTimeInterval((17_982.0 + 0.5) * frameDuration)
        let t17983 = midnight.addingTimeInterval((17_983.0 + 0.5) * frameDuration)
        #expect(SMPTETimecode.fromDate(t17981, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:09:59;29")
        #expect(SMPTETimecode.fromDate(t17982, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:10:00;00")
        #expect(SMPTETimecode.fromDate(t17983, frameRate: .fps2997DropFrame, timeZone: utc).formatted == "00:10:00;01")

        // Verify continuous monotonicity over 2000 frames matches step-by-step nextFrame()
        var stepped = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: .fps2997DropFrame)
        for idx in 0..<2_000 {
            let fromIdx = SMPTETimecode.fromFrameIndex(idx, frameRate: .fps2997DropFrame)
            #expect(fromIdx == stepped)
            stepped = try stepped.nextFrame(frameRate: .fps2997DropFrame)
        }
    }

    // MARK: - Pre-Show Kit Readiness Checklist Evaluator

    @Test("Pre-show checklist reports all-ready when Wi-Fi, cameras, FPS, and manual checks pass")
    func checklistAllReady() {
        let id1 = UUID()
        let id2 = UUID()
        let cameras = [
            PreShowCameraSnapshot(
                cameraID: id1,
                nickname: "Pocket 4P",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 92,
                isCharging: false,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5400,
                storageFreeMB: 64_000,
                frameRate: 30.0
            ),
            PreShowCameraSnapshot(
                cameraID: id2,
                nickname: "Pocket 3",
                modelName: "Osmo Pocket 3",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 85,
                isCharging: true,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 4800,
                storageFreeMB: 48_000,
                frameRate: 30.0
            ),
        ]
        let fpsAudit = FrameRateAudit.evaluate(
            samples: cameras.map {
                FrameRateCameraSample(cameraID: $0.cameraID, nickname: $0.nickname, fps: $0.frameRate, isConnected: $0.isConnected)
            },
            globalOverrideEnabled: false
        )
        let report = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "192.168.8.175",
                cameras: cameras,
                frameRateAudit: fpsAudit,
                confirmedManualChecks: Set(PreShowManualCheck.allCases)
            )
        )

        #expect(report.overallStatus == .ready)
        #expect(report.blocksRecording == false)
        #expect(report.notReadyCount == 0)
        #expect(report.warningCount == 0)
        #expect(report.unreadyCameras.isEmpty)
    }

    @Test("Pre-show checklist flags offline, unverified, low battery, low storage, and FPS mismatch while staying advisory")
    func checklistSurfacesUnreadyCamerasAndWarnings() {
        let idOffline = UUID()
        let idLowBatt = UUID()
        let idMismatch = UUID()

        let cameras = [
            PreShowCameraSnapshot(
                cameraID: idOffline,
                nickname: "Stage Left",
                modelName: "Osmo Nano",
                isConnected: false,
                isHardwareVerified: false
            ),
            PreShowCameraSnapshot(
                cameraID: idLowBatt,
                nickname: "Center Close",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 12,
                isCharging: false,
                batteryAlertLevel: .critical,
                recordRemainingSeconds: 600, // 10 min -> critical
                storageFreeMB: 1_500,
                frameRate: 24.0
            ),
            PreShowCameraSnapshot(
                cameraID: idMismatch,
                nickname: "Wide Balcony",
                modelName: "Osmo Pocket 3",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 70,
                isCharging: false,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 7200,
                storageFreeMB: 60_000,
                frameRate: 30.0,
                hasFirmwareDrifted: true
            ),
        ]
        let fpsAudit = FrameRateAudit.evaluate(
            samples: cameras.map {
                FrameRateCameraSample(cameraID: $0.cameraID, nickname: $0.nickname, fps: $0.frameRate, isConnected: $0.isConnected)
            },
            globalOverrideEnabled: false
        )

        let report = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: nil, // No Wi-Fi IP
                cameras: cameras,
                frameRateAudit: fpsAudit,
                confirmedManualChecks: [.autoPowerOffDisabled]
            )
        )

        #expect(report.overallStatus == .notReady)
        #expect(report.blocksRecording == false)
        #expect(report.unreadyCameras.count == 3)

        let byID = Dictionary(uniqueKeysWithValues: report.automatedItems.map { ($0.id, $0) })
        #expect(byID["show-wifi"]?.status == .notReady)
        #expect(byID["cameras-connected"]?.status == .notReady)
        #expect(byID["cameras-verified"]?.status == .warning)
        #expect(byID["cameras-battery"]?.status == .notReady)
        #expect(byID["cameras-storage"]?.status == .notReady)
        #expect(byID["frame-rates"]?.status == .notReady)

        // Manual checkboxes: 1 confirmed (.ready), 2 remaining (.warning)
        let readyManual = report.manualItems.filter { $0.status == .ready }
        let pendingManual = report.manualItems.filter { $0.status == .warning }
        #expect(readyManual.count == 1)
        #expect(pendingManual.count == 2)

        // Per-camera issues explicitly name what is wrong on each camera
        let offlineStatus = report.cameraStatuses.first { $0.cameraID == idOffline }
        #expect(offlineStatus?.status == .notReady)
        #expect(offlineStatus?.issues.contains("Offline") == true)
        #expect(offlineStatus?.issues.contains("Not hardware-verified") == true)

        let lowBattStatus = report.cameraStatuses.first { $0.cameraID == idLowBatt }
        #expect(lowBattStatus?.status == .notReady)
        #expect(lowBattStatus?.issues.contains { $0.contains("Critical battery") } == true)
        #expect(lowBattStatus?.issues.contains { $0.contains("Critical storage") } == true)
        #expect(lowBattStatus?.issues.contains { $0.contains("FPS mismatch") } == true)

        let driftedStatus = report.cameraStatuses.first { $0.cameraID == idMismatch }
        #expect(driftedStatus?.status == .notReady)
        #expect(driftedStatus?.issues.contains("Firmware changed since test") == true)
    }

    @Test("Pre-show checklist treats intentional frame-rate overrides as ready and manual checks as advisory warnings")
    func checklistManualAndOverrideHandling() {
        let id1 = UUID()
        let id2 = UUID()
        let cameras = [
            PreShowCameraSnapshot(
                cameraID: id1,
                nickname: "Main",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 80,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5000,
                frameRate: 30.0
            ),
            PreShowCameraSnapshot(
                cameraID: id2,
                nickname: "SlowMo",
                modelName: "Osmo Action 6",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 75,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5000,
                frameRate: 60.0,
                allowMixedFrameRateOverride: true
            ),
        ]
        let fpsAudit = FrameRateAudit.evaluate(
            samples: cameras.map {
                FrameRateCameraSample(
                    cameraID: $0.cameraID,
                    nickname: $0.nickname,
                    fps: $0.frameRate,
                    isConnected: $0.isConnected,
                    isOverrideAllowed: $0.allowMixedFrameRateOverride
                )
            },
            globalOverrideEnabled: false
        )

        let report = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "192.168.8.175",
                cameras: cameras,
                frameRateAudit: fpsAudit,
                confirmedManualChecks: [] // none checked yet -> amber warning, not red
            )
        )

        let fpsItem = report.automatedItems.first { $0.id == "frame-rates" }
        #expect(fpsItem?.status == .ready)
        #expect(report.overallStatus == .warning)
        #expect(report.notReadyCount == 0)
        #expect(report.unreadyCameras.isEmpty)
        #expect(report.blocksRecording == false)
    }

    @Test("Pre-show checklist flags connected cameras with missing FPS and warns on Wi-Fi subnet mismatch")
    func checklistFlagsMissingFPSAndSubnetMismatch() {
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let cameras = [
            PreShowCameraSnapshot(
                cameraID: id1,
                nickname: "Cam A",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 90,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5000,
                frameRate: 30.0
            ),
            PreShowCameraSnapshot(
                cameraID: id2,
                nickname: "Cam B",
                modelName: "Osmo Pocket 3",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 85,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5000,
                frameRate: 30.0
            ),
            PreShowCameraSnapshot(
                cameraID: id3,
                nickname: "Cam C",
                modelName: "Osmo Nano",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 80,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5000,
                frameRate: nil // missing FPS!
            ),
        ]
        let fpsAudit = FrameRateAudit.evaluate(
            samples: cameras.map {
                FrameRateCameraSample(cameraID: $0.cameraID, nickname: $0.nickname, fps: $0.frameRate, isConnected: $0.isConnected)
            },
            globalOverrideEnabled: false
        )
        let missingFPSReport = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "192.168.8.175",
                cameras: cameras,
                frameRateAudit: fpsAudit,
                confirmedManualChecks: Set(PreShowManualCheck.allCases)
            )
        )

        #expect(missingFPSReport.automatedItems.first { $0.id == "frame-rates" }?.status == .warning)
        #expect(missingFPSReport.overallStatus == .warning)
        let camC = missingFPSReport.cameraStatuses.first { $0.cameraID == id3 }
        #expect(camC?.status == .warning)
        #expect(camC?.issues.contains("Frame rate unknown") == true)

        // Offline cameras on 192.168.8.x while iPad is on 10.0.1.50 triggers subnet mismatch warning
        let offlineCameras = [
            PreShowCameraSnapshot(
                cameraID: id1,
                nickname: "Cam A",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: false,
                isHardwareVerified: true,
                lastKnownHost: "192.168.8.144"
            ),
        ]
        let subnetReport = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "10.0.1.50",
                cameras: offlineCameras,
                frameRateAudit: FrameRateAudit.evaluate(samples: [], globalOverrideEnabled: false),
                confirmedManualChecks: []
            )
        )
        let wifiItem = subnetReport.automatedItems.first { $0.id == "show-wifi" }
        #expect(wifiItem?.status == .warning)
        #expect(wifiItem?.detail.contains("192.168.8.x") == true)
    }

    @Test("PreShowChecklistSession shares manual confirmations and invalidates when a new camera joins")
    @MainActor
    func checklistSessionTogglesAndInvalidatesOnKitChange() {
        let cam1 = UUID()
        let cam2 = UUID()
        let session = PreShowChecklistSession()
        #expect(session.activeConfirmations(for: [cam1]).isEmpty)
        session.toggle(.autoPowerOffDisabled, for: [cam1])
        session.toggle(.ltcChirpTested, for: [cam1])
        #expect(session.activeConfirmations(for: [cam1]) == [.autoPowerOffDisabled, .ltcChirpTested])

        // Adding a new camera invalidates previous confirmations until re-confirmed
        #expect(session.activeConfirmations(for: [cam1, cam2]).isEmpty)

        // Toggling on the expanded kit clears stale entries and records the fresh check
        session.toggle(.djiMimoForceClosed, for: [cam1, cam2])
        #expect(session.activeConfirmations(for: [cam1, cam2]) == [.djiMimoForceClosed])

        session.reset()
        #expect(session.activeConfirmations(for: [cam1, cam2]).isEmpty)
    }

    @Test("Pre-show checklist warns when a connected camera reports free MB without remaining duration estimate")
    func checklistWarnsWhenStorageDurationMissing() {
        let id1 = UUID()
        let id2 = UUID()
        let cameras = [
            PreShowCameraSnapshot(
                cameraID: id1,
                nickname: "Pocket 4P",
                modelName: "Osmo Pocket 4 Pro",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 90,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5400,
                storageFreeMB: 60_000,
                frameRate: 30.0
            ),
            PreShowCameraSnapshot(
                cameraID: id2,
                nickname: "Pocket 3",
                modelName: "Osmo Pocket 3",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 85,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: nil,
                storageFreeMB: 3_072, // 3 GB free, no duration estimate
                frameRate: 30.0
            ),
        ]
        let fpsAudit = FrameRateAudit.evaluate(
            samples: cameras.map {
                FrameRateCameraSample(cameraID: $0.cameraID, nickname: $0.nickname, fps: $0.frameRate, isConnected: $0.isConnected)
            },
            globalOverrideEnabled: false
        )
        let report = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "192.168.8.175",
                cameras: cameras,
                frameRateAudit: fpsAudit,
                confirmedManualChecks: Set(PreShowManualCheck.allCases)
            )
        )
        let storageItem = report.automatedItems.first { $0.id == "cameras-storage" }
        #expect(storageItem?.status == .warning)
        #expect(storageItem?.detail.contains("Pocket 3") == true)
        let cam2Status = report.cameraStatuses.first { $0.cameraID == id2 }
        #expect(cam2Status?.status == .warning)
        #expect(cam2Status?.issues.contains { $0.contains("Duration unknown") } == true)
    }
}
