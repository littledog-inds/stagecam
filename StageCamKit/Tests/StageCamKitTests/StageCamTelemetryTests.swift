import Foundation
import Testing
@testable import StageCamKit

@Suite("Unified Telemetry, Privacy Redaction & MetricKit Diagnostics")
struct StageCamTelemetryTests {
    @Test("StageCamLogCategory maps every domain onto the six os.Logger categories")
    func categoryMappingCoversAllSixDomains() {
        #expect(StageCamLogCategory.allCases.count == 6)
        #expect(StageCamTelemetry.subsystem == "com.littledoginds.stagecam")

        #expect(StageCamLogCategory.classify(rawCategory: "app") == .app)
        #expect(StageCamLogCategory.classify(rawCategory: "system") == .app)
        #expect(StageCamLogCategory.classify(rawCategory: "metrickit") == .app)

        #expect(StageCamLogCategory.classify(rawCategory: "dji") == .camera)
        #expect(StageCamLogCategory.classify(rawCategory: "cam:Pocket 3") == .camera)
        #expect(StageCamLogCategory.classify(rawCategory: "phone:Stage Left") == .camera)
        #expect(StageCamLogCategory.classify(rawCategory: "insta360-luna:Center") == .camera)
        #expect(StageCamLogCategory.classify(rawCategory: "group") == .camera)

        #expect(StageCamLogCategory.classify(rawCategory: "video") == .video)
        #expect(StageCamLogCategory.classify(rawCategory: "woodstock") == .video)
        #expect(StageCamLogCategory.classify(rawCategory: "switcher") == .video)

        #expect(StageCamLogCategory.classify(rawCategory: "audio") == .audio)
        #expect(StageCamLogCategory.classify(rawCategory: "ltc") == .audio)
        #expect(StageCamLogCategory.classify(rawCategory: "zoom-bta1") == .audio)

        #expect(StageCamLogCategory.classify(rawCategory: "storage") == .storage)
        #expect(StageCamLogCategory.classify(rawCategory: "offload") == .storage)
        #expect(StageCamLogCategory.classify(rawCategory: "sidecar") == .storage)

        #expect(StageCamLogCategory.classify(rawCategory: "sync") == .sync)
        #expect(StageCamLogCategory.classify(rawCategory: "timecode") == .sync)
        #expect(StageCamLogCategory.classify(rawCategory: "clock") == .sync)
    }

    @Test("Telemetry redaction strips passwords, tokens, GPS, IPv4, and IPv6 while keeping SMPTE timecodes and timestamps")
    func privacyRedactionStripsSecretsAndIPsWithoutCorruptingTimecodes() {
        let input = "ts=2026-12-23T21:00:00.123Z tc=01:02:03:24 df=01:02:03;24 host=192.168.8.101. v6=fe80::1a2b:3c4d%en0 seven=2001:db8:1:2:3:4:5:: fullv6=2001:0db8:85a3:0000:0000:8a2e:0370:7334 password=ShowSecret! lat=37.7749 lon=-122.4194 fw=01.02.1149.1"
        let redacted = StageCamTelemetry.redactSensitiveAndNetworkValues(input)

        #expect(!redacted.contains("192.168.8.101"))
        #expect(!redacted.contains("fe80::1a2b:3c4d"))
        #expect(!redacted.contains("2001:db8:1:2:3:4:5::"))
        #expect(!redacted.contains("2001:0db8:85a3"))
        #expect(!redacted.contains("ShowSecret!"))
        #expect(!redacted.contains("37.7749"))
        #expect(!redacted.contains("-122.4194"))
        #expect(redacted.contains("host=[REDACTED-IP]."))
        #expect(redacted.contains("seven=[REDACTED-IP]"))
        #expect(redacted.contains("[REDACTED]"))

        // Non-sensitive broadcast telemetry MUST stay intact.
        #expect(redacted.contains("ts=2026-12-23T21:00:00.123Z"))
        #expect(redacted.contains("tc=01:02:03:24"))
        #expect(redacted.contains("df=01:02:03;24"))
        #expect(redacted.contains("fw=01.02.1149.1"))
    }

    @Test("MetricKit diagnostic and metric snapshots format locally with redaction and zero empty spam")
    @MainActor
    func metricKitSummariesFormatAndRecordLocally() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-metrickit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logStore = SessionLogStore(
            fileURL: tempDir.appendingPathComponent("session.log"),
            hydrateFromDisk: false
        )

        let now = Date()
        let emptyMetrics = StageCamMetricSummarySnapshot(windowStart: now.addingTimeInterval(-3600), windowEnd: now)
        #expect(StageCamMetricDiagnostics.formatMetricSummary(emptyMetrics) == nil)
        #expect(StageCamMetricDiagnostics.recordMetricSummary(emptyMetrics, to: logStore) == nil)

        let healthyMetrics = StageCamMetricSummarySnapshot(
            windowStart: now.addingTimeInterval(-3600),
            windowEnd: now,
            peakMemoryMB: 142.4,
            hangSampleCount: 0
        )
        let healthyEntry = StageCamMetricDiagnostics.recordMetricSummary(healthyMetrics, to: logStore)
        #expect(healthyEntry?.severity == .info)
        #expect(healthyEntry?.rawCategory == "metrickit")
        #expect(healthyEntry?.message.contains("peakMemMB=142.4") == true)

        let thermalMetrics = StageCamMetricSummarySnapshot(
            windowStart: now.addingTimeInterval(-3600),
            windowEnd: now,
            peakMemoryMB: 210.0,
            watchdogExitCount: 1,
            hangSampleCount: 7,
            thermalCriticalSeconds: 18.2
        )
        let thermalEntry = StageCamMetricDiagnostics.recordMetricSummary(thermalMetrics, to: logStore)
        #expect(thermalEntry?.severity == .warning)
        #expect(thermalEntry?.message.contains("watchdogExits=1") == true)
        #expect(thermalEntry?.message.contains("hangSamples=7") == true)
        #expect(thermalEntry?.message.contains("thermalCriticalSec=18") == true)

        let emptyDiag = StageCamDiagnosticSummarySnapshot(windowStart: now.addingTimeInterval(-3600), windowEnd: now)
        #expect(StageCamMetricDiagnostics.formatDiagnosticSummary(emptyDiag) == nil)

        let crashDiag = StageCamDiagnosticSummarySnapshot(
            windowStart: now.addingTimeInterval(-3600),
            windowEnd: now,
            crashCount: 1,
            hangCount: 2,
            diskWriteExceptionCount: 1,
            signalSummaries: ["sig=11 host=192.168.8.101"]
        )
        let diagEntry = StageCamMetricDiagnostics.recordDiagnosticSummary(crashDiag, to: logStore)
        #expect(diagEntry?.severity == .warning)
        #expect(diagEntry?.message.contains("crashes=1") == true)
        #expect(diagEntry?.message.contains("hangs=2") == true)
        #expect(diagEntry?.message.contains("diskWriteExceptions=1") == true)
        #expect(diagEntry?.message.contains("192.168.8.101") == false)
        #expect(diagEntry?.message.contains("[REDACTED-IP]") == true)

        logStore.flush()
    }

    @Test("SessionLogStore reports persistent disk-write failures once without spamming or recursing")
    @MainActor
    func sessionLogStoreReportsDiskWriteFailuresOnce() async throws {
        // Pointing fileURL at an existing directory guarantees every file write fails deterministically
        // without relying on root-bypassable POSIX chmod permissions.
        let dirAsLogTarget = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-dir-as-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsLogTarget, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirAsLogTarget) }

        let store = SessionLogStore(
            fileURL: dirAsLogTarget,
            maxEntries: 50,
            hydrateFromDisk: false
        )

        store.append("dji", "first event while disk unwritable", severity: .info)
        store.append("dji", "second event while disk unwritable", severity: .info)
        store.append("dji", "third event while disk unwritable", severity: .info)
        store.flush()

        #expect(store.diskWriteFailureCount == 3)

        // Allow the background failure notification to drain onto @MainActor.
        for _ in 0..<100 where store.entries.count < 4 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        let failureWarnings = store.entries.filter {
            $0.rawCategory == "storage" && $0.message.contains("Session log disk write failed")
        }
        #expect(failureWarnings.count == 1)
        #expect(failureWarnings.first?.severity == .warning)

        // Remove the colliding directory so subsequent writes succeed and reset the one-shot latch.
        try FileManager.default.removeItem(at: dirAsLogTarget)
        store.append("dji", "recovered event", severity: .info)
        store.flush()

        let recoveredText = try String(contentsOf: dirAsLogTarget, encoding: .utf8)
        #expect(recoveredText.contains("recovered event"))
        #expect(store.diskWriteFailureCount == 3)
    }
}
