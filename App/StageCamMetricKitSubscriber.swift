import Foundation
import StageCamKit

#if canImport(MetricKit)
import MetricKit

/// Local-only `MXMetricManagerSubscriber` that captures Apple MetricKit crash, hang, exit, memory,
/// and disk-write exception summaries into StageCam's redacted local `SessionLogStore` and
/// `os.Logger`.
///
/// Privacy invariant (see `PRIVACY.md`): strictly zero network upload, zero device identifiers,
/// and zero unsanitized paths or stack traces.
final class StageCamMetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = StageCamMetricKitSubscriber()

    private let stateQueue = DispatchQueue(label: "com.littledoginds.stagecam.metrickit.subscriber")
    private var isSubscribed = false
    private var logStore: SessionLogStore = .shared

    var isActive: Bool {
        stateQueue.sync { isSubscribed }
    }

    /// Registers this subscriber with `MXMetricManager.shared` (idempotent and serialized).
    func start(logStore: SessionLogStore = .shared) {
        let didStart: Bool = stateQueue.sync {
            self.logStore = logStore
            guard !isSubscribed else { return false }
            MXMetricManager.shared.add(self)
            isSubscribed = true
            return true
        }
        if didStart {
            StageCamTelemetry.log(.app, severity: .info, event: "metrickit_subscriber_started")
        }
    }

    /// Unregisters this subscriber from `MXMetricManager.shared` (idempotent and serialized).
    func stop() {
        let didStop: Bool = stateQueue.sync {
            guard isSubscribed else { return false }
            MXMetricManager.shared.remove(self)
            isSubscribed = false
            return true
        }
        if didStop {
            StageCamTelemetry.log(.app, severity: .info, event: "metrickit_subscriber_stopped")
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        let store = stateQueue.sync { logStore }
        for payload in payloads {
            let snapshot = Self.makeMetricSnapshot(from: payload)
            StageCamMetricDiagnostics.recordMetricSummary(snapshot, to: store)
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let store = stateQueue.sync { logStore }
        for payload in payloads {
            let snapshot = Self.makeDiagnosticSnapshot(from: payload)
            StageCamMetricDiagnostics.recordDiagnosticSummary(snapshot, to: store)
        }
    }

    /// Sums individual `bucketCount` values across all buckets of a MetricKit histogram so
    /// multiple hangs within the same duration bucket are counted accurately.
    static func totalHistogramSampleCount<UnitType: Unit>(
        _ histogram: MXHistogram<UnitType>?
    ) -> Int {
        guard let histogram else { return 0 }
        var total = 0
        for case let bucket as MXHistogramBucket<UnitType> in histogram.bucketEnumerator {
            total += max(0, bucket.bucketCount)
        }
        return total
    }

    /// Pure sample-summation helper for unit testing multi-sample bucket aggregation.
    static func totalSampleCount(bucketCounts: [Int]) -> Int {
        bucketCounts.reduce(0) { $0 + max(0, $1) }
    }

    static func makeMetricSnapshot(from payload: MXMetricPayload) -> StageCamMetricSummarySnapshot {
        let peakMemoryMB = payload.memoryMetrics?.peakMemoryUsage
            .converted(to: .megabytes)
            .value

        let fgExits = payload.applicationExitMetrics?.foregroundExitData
        let bgExits = payload.applicationExitMetrics?.backgroundExitData
        let abnormalExits = (fgExits?.cumulativeAbnormalExitCount ?? 0)
            + (bgExits?.cumulativeAbnormalExitCount ?? 0)
        let watchdogExits = (fgExits?.cumulativeAppWatchdogExitCount ?? 0)
            + (bgExits?.cumulativeAppWatchdogExitCount ?? 0)
        let memoryLimitExits = (fgExits?.cumulativeMemoryResourceLimitExitCount ?? 0)
            + (bgExits?.cumulativeMemoryResourceLimitExitCount ?? 0)

        let hangSampleCount = totalHistogramSampleCount(
            payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime
        )

        return StageCamMetricSummarySnapshot(
            windowStart: payload.timeStampBegin,
            windowEnd: payload.timeStampEnd,
            peakMemoryMB: peakMemoryMB,
            abnormalExitCount: abnormalExits,
            watchdogExitCount: watchdogExits,
            memoryLimitExitCount: memoryLimitExits,
            hangSampleCount: hangSampleCount
        )
    }

    static func makeDiagnosticSnapshot(from payload: MXDiagnosticPayload) -> StageCamDiagnosticSummarySnapshot {
        let crashes = payload.crashDiagnostics ?? []
        let hangs = payload.hangDiagnostics ?? []
        let cpuExceptions = payload.cpuExceptionDiagnostics ?? []
        let diskWriteExceptions = payload.diskWriteExceptionDiagnostics ?? []
        let launchDiagnostics = payload.appLaunchDiagnostics ?? []

        let signalSummaries: [String] = crashes.prefix(4).compactMap { crash in
            var fields: [String] = []
            if let sig = crash.signal?.intValue {
                fields.append("sig=\(sig)")
            }
            if let excType = crash.exceptionType?.intValue {
                fields.append("excType=\(excType)")
            }
            if let excCode = crash.exceptionCode?.intValue {
                fields.append("excCode=\(excCode)")
            }
            return fields.isEmpty ? nil : fields.joined(separator: "/")
        }

        return StageCamDiagnosticSummarySnapshot(
            windowStart: payload.timeStampBegin,
            windowEnd: payload.timeStampEnd,
            crashCount: crashes.count,
            hangCount: hangs.count,
            cpuExceptionCount: cpuExceptions.count,
            diskWriteExceptionCount: diskWriteExceptions.count,
            appLaunchDiagnosticCount: launchDiagnostics.count,
            signalSummaries: signalSummaries
        )
    }
}
#else
final class StageCamMetricKitSubscriber: @unchecked Sendable {
    static let shared = StageCamMetricKitSubscriber()
    var isActive: Bool { false }
    func start(logStore: SessionLogStore = .shared) {}
    func stop() {}
    static func totalSampleCount(bucketCounts: [Int]) -> Int {
        bucketCounts.reduce(0) { $0 + max(0, $1) }
    }
}
#endif
