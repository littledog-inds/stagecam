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
)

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

        samples.addLast(Sample(offsetMs = offset, roundTripMs = rtt))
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
        )
    }

    companion object {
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
