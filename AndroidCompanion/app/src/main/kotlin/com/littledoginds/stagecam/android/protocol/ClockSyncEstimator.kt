package com.littledoginds.stagecam.android.protocol

import kotlin.math.max

/**
 * Local-LAN 4-timestamp NTP / RecSync-android clock offset alignment estimate.
 *
 * Reference: MobileRoboticsSkoltech/RecSync-android (Apache-2.0, documented in `docs/reference-repos.md`).
 * Convention: `nodeClock ≈ controllerClock + offsetMs`.
 */
data class ClockSyncEstimate(
    val offsetMs: Double,
    val roundTripMs: Long,
    val uncertaintyMs: Double,
    val sampleCount: Int,
    val source: String = SOURCE_LAN_NTP,
    val observedAtUtcMs: Long = 0L,
) {
    fun toObservation(fallbackObservedAtUtcMs: Long): ClockSyncObservation =
        ClockSyncObservation(
            source = source,
            offsetMs = offsetMs,
            uncertaintyMs = uncertaintyMs,
            observedAtUtcMs = if (observedAtUtcMs > 0L) observedAtUtcMs else fallbackObservedAtUtcMs,
            roundTripMs = roundTripMs,
            sampleCount = sampleCount,
        )

    companion object {
        const val SOURCE_LAN_NTP: String = "lan_ntp"
        const val SOURCE_ONE_WAY_ESTIMATE: String = "controller_one_way_estimate"
        const val SOURCE_LOCAL_CLOCK: String = "local_device_clock"
        const val MAX_UNCERTAINTY_MS: Double = 60_000.0

        /**
         * Validates and normalizes an inbound clock-sync estimate from the LAN protocol.
         * Returns `null` if offset or uncertainty is non-finite or negative.
         */
        fun validated(
            source: String?,
            offsetMs: Double,
            uncertaintyMs: Double,
            observedAtUtcMs: Long,
            roundTripMs: Long? = null,
            sampleCount: Int? = null,
        ): ClockSyncEstimate? {
            if (!offsetMs.isFinite() || !uncertaintyMs.isFinite() || uncertaintyMs < 0.0) {
                return null
            }
            val cleanSource = source?.trim()?.takeIf { it.isNotEmpty() } ?: SOURCE_LAN_NTP
            val clampedUncertainty = uncertaintyMs.coerceIn(0.0, MAX_UNCERTAINTY_MS)
            val resolvedRtt = (roundTripMs ?: (clampedUncertainty * 2.0).toLong()).coerceIn(0L, 120_000L)
            return ClockSyncEstimate(
                offsetMs = offsetMs,
                roundTripMs = resolvedRtt,
                uncertaintyMs = clampedUncertainty,
                sampleCount = (sampleCount ?: 1).coerceAtLeast(1),
                source = cleanSource,
                observedAtUtcMs = observedAtUtcMs,
            )
        }
    }
}

/**
 * Sliding-window minimum-RTT LAN clock offset estimator.
 *
 * Keeps the latest [maxSamples] valid 4-timestamp (`t1`, `t2`, `t3`, `t4`) exchanges and selects
 * the sample with minimum round-trip delay to reject asymmetric Wi-Fi queuing spikes.
 */
class ClockSyncEstimator(
    private val maxSamples: Int = 8,
) {
    private data class Sample(
        val offsetMs: Double,
        val roundTripMs: Long,
        val observedAtUtcMs: Long,
    )

    private val windowSize: Int = max(1, maxSamples)
    private val samples = ArrayDeque<Sample>(windowSize)

    @Synchronized
    fun reset() {
        samples.clear()
    }

    /**
     * Records a 4-timestamp exchange (`t1` controller send, `t2` node receive, `t3` node transmit,
     * `t4` controller receive) in epoch milliseconds. Returns `null` if timestamps are invalid.
     */
    @Synchronized
    fun recordExchange(
        t1ControllerSendMs: Long,
        t2NodeReceiveMs: Long,
        t3NodeTransmitMs: Long,
        t4ControllerReceiveMs: Long,
    ): ClockSyncEstimate? {
        val totalElapsed = t4ControllerReceiveMs - t1ControllerSendMs
        val nodeProcessing = t3NodeTransmitMs - t2NodeReceiveMs
        if (totalElapsed < 0L || nodeProcessing < 0L) return null

        val rtt = max(0L, totalElapsed - nodeProcessing)
        val offset = ((t2NodeReceiveMs - t1ControllerSendMs).toDouble() +
            (t3NodeTransmitMs - t4ControllerReceiveMs).toDouble()) / 2.0

        samples.addLast(Sample(offsetMs = offset, roundTripMs = rtt, observedAtUtcMs = t3NodeTransmitMs))
        while (samples.size > windowSize) {
            samples.removeFirst()
        }
        return currentEstimate()
    }

    @Synchronized
    fun currentEstimate(): ClockSyncEstimate? {
        val best = samples.minByOrNull { it.roundTripMs } ?: return null
        return ClockSyncEstimate(
            offsetMs = best.offsetMs,
            roundTripMs = best.roundTripMs,
            uncertaintyMs = best.roundTripMs / 2.0,
            sampleCount = samples.size,
            source = ClockSyncEstimate.SOURCE_LAN_NTP,
            observedAtUtcMs = best.observedAtUtcMs,
        )
    }

    companion object {
        /**
         * Computes crystal drift in parts per million between Start and Stop clock-sync
         * observations when both exist and the take lasted at least [minDurationSeconds].
         */
        fun computeDriftPpm(
            start: ClockSyncObservation?,
            stop: ClockSyncObservation?,
            minDurationSeconds: Double = 5.0,
        ): Double? {
            if (start == null || stop == null) return null
            if (!start.offsetMs.isFinite() || !stop.offsetMs.isFinite()) return null
            val elapsedMs = stop.observedAtUtcMs - start.observedAtUtcMs
            val elapsedSeconds = elapsedMs / 1000.0
            if (elapsedSeconds < minDurationSeconds) return null
            val deltaOffsetMs = stop.offsetMs - start.offsetMs
            val ppm = (deltaOffsetMs / elapsedMs.toDouble()) * 1_000_000.0
            return if (ppm.isFinite()) ppm else null
        }
        /**
         * Creates a `pong` reply stamping node receive (`t2`) and transmit (`t3`) epoch ms.
         */
        fun buildPong(
            clientTimestampMs: Long,
            nodeReceiveTimestampMs: Long,
            nodeTransmitTimestampMs: Long,
        ): StageCamEvent.Pong {
            val safeTransmit = max(nodeReceiveTimestampMs, nodeTransmitTimestampMs)
            return StageCamEvent.Pong(
                timestampMs = clientTimestampMs,
                nodeReceiveTimestampMs = nodeReceiveTimestampMs,
                nodeTransmitTimestampMs = safeTransmit,
            )
        }
    }
}
