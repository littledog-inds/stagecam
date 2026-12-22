package com.littledoginds.stagecam.android.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class ClockSyncEstimatorTest {

    @Test
    fun selectsMinimumRttSampleAcrossJitterSpikes() {
        val estimator = ClockSyncEstimator(maxSamples = 4)

        // Asymmetric 30 ms Wi-Fi spike.
        val noisy = estimator.recordExchange(
            t1ControllerSendMs = 10_000L,
            t2NodeReceiveMs = 10_075L,
            t3NodeTransmitMs = 10_077L,
            t4ControllerReceiveMs = 10_032L,
        )
        assertNotNull(noisy)
        assertEquals(30L, noisy!!.roundTripMs)
        assertEquals(60.0, noisy.offsetMs, 0.001)

        // Clean 4 ms LAN sample with exact +50 ms node offset.
        val clean = estimator.recordExchange(
            t1ControllerSendMs = 11_000L,
            t2NodeReceiveMs = 11_052L,
            t3NodeTransmitMs = 11_054L,
            t4ControllerReceiveMs = 11_006L,
        )
        assertNotNull(clean)
        assertEquals(4L, clean!!.roundTripMs)
        assertEquals(50.0, clean.offsetMs, 0.001)
        assertEquals(2.0, clean.uncertaintyMs, 0.001)
        assertEquals(2, clean.sampleCount)

        // Negative clock offset works identically when node clock lags controller.
        val lagEstimator = ClockSyncEstimator()
        val lag = lagEstimator.recordExchange(
            t1ControllerSendMs = 20_000L,
            t2NodeReceiveMs = 19_962L, // -40 ms skew + 2 ms uplink
            t3NodeTransmitMs = 19_963L, // 1 ms processing
            t4ControllerReceiveMs = 20_005L, // 2 ms downlink => RTT = 4 ms
        )
        assertEquals(-40.0, lag!!.offsetMs, 0.001)
        assertEquals(4L, lag.roundTripMs)
    }

    @Test
    fun rejectsBackwardClockJumpsAndRespectsSlidingWindow() {
        val estimator = ClockSyncEstimator(maxSamples = 2)

        assertNull(estimator.recordExchange(10_000L, 10_010L, 10_011L, 9_999L))
        assertNull(estimator.recordExchange(10_000L, 10_015L, 10_010L, 10_020L))
        assertNull(estimator.currentEstimate())

        // Fill window of 2: first sample has RTT=2 ms, next two have RTT=10 ms and RTT=8 ms.
        estimator.recordExchange(1_000L, 1_001L, 1_001L, 1_002L)
        estimator.recordExchange(2_000L, 2_015L, 2_015L, 2_010L)
        estimator.recordExchange(3_000L, 3_014L, 3_014L, 3_008L)

        // Oldest 2 ms sample was evicted; remaining samples have RTT 10 ms and 8 ms.
        val est = estimator.currentEstimate()!!
        assertEquals(2, est.sampleCount)
        assertEquals(8L, est.roundTripMs)
        assertEquals(10.0, est.offsetMs, 0.001)
    }

    @Test
    fun buildPongClampsTransmitTimestampMonotonically() {
        val pong = ClockSyncEstimator.buildPong(
            clientTimestampMs = 5_000L,
            nodeReceiveTimestampMs = 5_050L,
            nodeTransmitTimestampMs = 5_045L,
        )
        assertEquals(5_000L, pong.timestampMs)
        assertEquals(5_050L, pong.nodeReceiveTimestampMs)
        assertEquals(5_050L, pong.nodeTransmitTimestampMs)
    }
}
