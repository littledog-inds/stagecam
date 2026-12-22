package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import org.junit.Assert.assertEquals
import org.junit.Test

class PhysicalLensEnumeratorTest {

    @Test
    fun enumeratesSamsungGalaxyUltraQuadPhysicalLenses() {
        // Representative Camera2 physical sensors behind logical rear camera "0" on Samsung S24/S25 Ultra:
        // Ultra Wide (~13mm eq -> 0.6x), Wide (~23mm eq -> 1x), 3x Tele (~69mm eq -> 3x), 5x Periscope (~115mm eq -> 5x).
        val sensors = listOf(
            CameraSensorDescriptor("2", "0", "2", true, 2.2f, 5.6f, 4.2f, 12_000_000L),
            CameraSensorDescriptor("4", "0", "4", true, 6.3f, 9.6f, 7.2f, 50_000_000L),
            CameraSensorDescriptor("5", "0", "5", true, 7.9f, 4.0f, 3.0f, 10_000_000L),
            CameraSensorDescriptor("6", "0", "6", true, 18.6f, 5.6f, 4.2f, 50_000_000L),
            // Front selfie camera must be ignored.
            CameraSensorDescriptor("1", "1", null, false, 3.2f, 4.8f, 3.6f, 12_000_000L),
        )

        val lenses = PhysicalLensClassifier.enumerate(sensors)
        assertEquals(
            listOf(
                PhoneCameraLens.ULTRA_WIDE,
                PhoneCameraLens.WIDE,
                PhoneCameraLens.TELEPHOTO,
                PhoneCameraLens.SUPER_TELEPHOTO,
            ),
            lenses.map { it.descriptor.lens },
        )
        assertEquals(listOf("0.6x", "1x", "3x", "5x"), lenses.map { it.descriptor.displayLabel })
        assertEquals(listOf("2", "4", "5", "6"), lenses.map { it.physicalCameraId })
    }

    @Test
    fun enumeratesGooglePixelProTripleRearLenses() {
        // Pixel 9 Pro exposes Ultra Wide (~12mm eq -> 0.5x), Wide (~24mm eq -> 1x), and 5x Super Tele (~115mm eq -> 5x).
        val sensors = listOf(
            CameraSensorDescriptor("2", "0", "2", true, 2.0f, 5.6f, 4.2f, 48_000_000L),
            CameraSensorDescriptor("3", "0", "3", true, 6.9f, 9.8f, 7.35f, 50_000_000L),
            CameraSensorDescriptor("4", "0", "4", true, 18.0f, 5.3f, 4.0f, 48_000_000L),
        )

        val lenses = PhysicalLensClassifier.enumerate(sensors)
        assertEquals(
            listOf(
                PhoneCameraLens.ULTRA_WIDE,
                PhoneCameraLens.WIDE,
                PhoneCameraLens.SUPER_TELEPHOTO,
            ),
            lenses.map { it.descriptor.lens },
        )
        assertEquals(listOf("0.5x", "1x", "5x"), lenses.map { it.descriptor.displayLabel })
    }

    @Test
    fun deduplicatesDuplicatePhysicalIdsAndProvidesSafeSingleLensFallback() {
        val duplicated = listOf(
            CameraSensorDescriptor("0", "0", null, true, 6.3f, 9.6f, 7.2f, 12_000_000L),
            CameraSensorDescriptor("4", "0", "4", true, 6.3f, 9.6f, 7.2f, 50_000_000L),
        )
        val result = PhysicalLensClassifier.enumerate(duplicated)
        assertEquals(1, result.size)
        assertEquals(PhoneCameraLens.WIDE, result[0].descriptor.lens)
        assertEquals("4", result[0].physicalCameraId)

        // Empty or invalid sensor metadata falls back safely to a single 1x wide lens.
        val fallback = PhysicalLensClassifier.enumerate(emptyList())
        assertEquals(1, fallback.size)
        assertEquals(PhoneCameraLens.WIDE, fallback[0].descriptor.lens)
        assertEquals("1x", fallback[0].descriptor.displayLabel)
    }
}
