package com.littledoginds.stagecam.android.camera

import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import java.util.Locale
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * Hardware-agnostic optical descriptor extracted from Android Camera2 `CameraCharacteristics`.
 * Pure Kotlin so Samsung Galaxy / Google Pixel multi-lens logic is 100% JVM unit-testable.
 */
data class CameraSensorDescriptor(
    val cameraId: String,
    val logicalCameraId: String,
    val physicalCameraId: String?,
    val lensFacingBack: Boolean,
    val focalLengthMm: Float,
    val sensorWidthMm: Float,
    val sensorHeightMm: Float,
    val activePixelCount: Long = 0L,
)

/**
 * Classified physical rear lens binding a StageCam wire descriptor to its Camera2 routing target.
 */
data class EnumeratedPhysicalLens(
    val descriptor: PhoneLensDescriptor,
    val logicalCameraId: String,
    val physicalCameraId: String?,
    val focalLengthMm: Double? = null,
    val sensorWidthMm: Double? = null,
    val sensorHeightMm: Double? = null,
)

/**
 * Classifies Android Camera2 rear sensors into StageCam's brand-neutral lens buckets
 * (`0.5x`/`0.6x` Ultra Wide, `1x` Wide, `3x` Telephoto, `5x`/`10x` Super Telephoto)
 * using 35 mm full-frame equivalent focal length math.
 */
object PhysicalLensClassifier {
    private const val FULL_FRAME_DIAGONAL_MM = 43.2666153
    private const val CANONICAL_WIDE_EQ_MM = 24.0

    private val canonicalOrder = listOf(
        PhoneCameraLens.ULTRA_WIDE,
        PhoneCameraLens.WIDE,
        PhoneCameraLens.TELEPHOTO,
        PhoneCameraLens.SUPER_TELEPHOTO,
    )

    fun equivalentFocalLengthMm(
        focalLengthMm: Float,
        sensorWidthMm: Float,
        sensorHeightMm: Float,
    ): Double? {
        if (!focalLengthMm.isFinite() || focalLengthMm <= 0f) return null
        if (!sensorWidthMm.isFinite() || sensorWidthMm <= 0f) return null
        if (!sensorHeightMm.isFinite() || sensorHeightMm <= 0f) return null
        val diagonal = hypot(sensorWidthMm.toDouble(), sensorHeightMm.toDouble())
        if (diagonal <= 0.0) return null
        return focalLengthMm.toDouble() * (FULL_FRAME_DIAGONAL_MM / diagonal)
    }

    fun enumerate(sensors: List<CameraSensorDescriptor>): List<EnumeratedPhysicalLens> {
        val rearWithEq = sensors
            .filter { it.lensFacingBack }
            .mapNotNull { sensor ->
                val eq = equivalentFocalLengthMm(
                    focalLengthMm = sensor.focalLengthMm,
                    sensorWidthMm = sensor.sensorWidthMm,
                    sensorHeightMm = sensor.sensorHeightMm,
                ) ?: return@mapNotNull null
                sensor to eq
            }

        if (rearWithEq.isEmpty()) {
            return listOf(
                EnumeratedPhysicalLens(
                    descriptor = PhoneLensDescriptor(
                        lens = PhoneCameraLens.WIDE,
                        displayLabel = "1x",
                        zoomFactor = 1.0,
                        physicalCameraID = null,
                        focalLengthEquivalentMm = 24,
                    ),
                    logicalCameraId = "0",
                    physicalCameraId = null,
                )
            )
        }

        // Deduplicate duplicate physical IDs (e.g. a sensor listed both as logical sub-camera and standalone).
        val dedupedByCameraKey = LinkedHashMap<String, Pair<CameraSensorDescriptor, Double>>()
        for (entry in rearWithEq) {
            val key = entry.first.physicalCameraId ?: entry.first.cameraId
            val existing = dedupedByCameraKey[key]
            if (existing == null ||
                (existing.first.physicalCameraId == null && entry.first.physicalCameraId != null)
            ) {
                dedupedByCameraKey[key] = entry
            }
        }
        val candidates = dedupedByCameraKey.values.toList()

        // Find primary 1x Wide anchor closest to 24 mm 35mm-equivalent.
        val wideAnchorEq = candidates
            .minByOrNull { abs(it.second - CANONICAL_WIDE_EQ_MM) }
            ?.second
            ?: CANONICAL_WIDE_EQ_MM

        val bestPerBucket = LinkedHashMap<PhoneCameraLens, Pair<CameraSensorDescriptor, EnumeratedPhysicalLens>>()

        for ((sensor, eqMm) in candidates) {
            val rawZoom = eqMm / wideAnchorEq
            val bucket = classifyBucket(rawZoom)
            val normalizedZoom = normalizeZoomFactor(bucket, rawZoom)
            val label = formatZoomLabel(normalizedZoom)
            val mapped = EnumeratedPhysicalLens(
                descriptor = PhoneLensDescriptor(
                    lens = bucket,
                    displayLabel = label,
                    zoomFactor = normalizedZoom,
                    physicalCameraID = sensor.physicalCameraId ?: sensor.cameraId,
                    focalLengthEquivalentMm = eqMm.roundToInt(),
                ),
                logicalCameraId = sensor.logicalCameraId,
                physicalCameraId = sensor.physicalCameraId,
                focalLengthMm = sensor.focalLengthMm.toDouble(),
                sensorWidthMm = sensor.sensorWidthMm.toDouble(),
                sensorHeightMm = sensor.sensorHeightMm.toDouble(),
            )

            val existing = bestPerBucket[bucket]
            if (existing == null || isBetterCandidate(sensor, existing.first)) {
                bestPerBucket[bucket] = sensor to mapped
            }
        }

        return canonicalOrder.mapNotNull { bestPerBucket[it]?.second }
    }

    private fun classifyBucket(rawZoom: Double): PhoneCameraLens = when {
        rawZoom < 0.85 -> PhoneCameraLens.ULTRA_WIDE
        rawZoom <= 1.45 -> PhoneCameraLens.WIDE
        rawZoom < 4.2 -> PhoneCameraLens.TELEPHOTO
        else -> PhoneCameraLens.SUPER_TELEPHOTO
    }

    private fun normalizeZoomFactor(bucket: PhoneCameraLens, rawZoom: Double): Double = when (bucket) {
        PhoneCameraLens.ULTRA_WIDE -> {
            // Samsung Galaxy Ultra reports ~0.55–0.62x (13mm/23mm); Pixel/iPhone report ~0.5x.
            val roundedTenth = (rawZoom * 10.0).roundToInt() / 10.0
            roundedTenth.coerceIn(0.4, 0.8)
        }
        PhoneCameraLens.WIDE -> 1.0
        PhoneCameraLens.TELEPHOTO -> {
            // Snap close to common optical stops (2x, 2.5x, 3x) while keeping exotic stops accurate.
            val halfStep = (rawZoom * 2.0).roundToInt() / 2.0
            halfStep.coerceIn(1.5, 4.0)
        }
        PhoneCameraLens.SUPER_TELEPHOTO -> {
            val roundedInt = rawZoom.roundToInt().toDouble()
            if (abs(rawZoom - roundedInt) <= 0.45) {
                roundedInt.coerceAtLeast(4.0)
            } else {
                ((rawZoom * 2.0).roundToInt() / 2.0).coerceAtLeast(4.0)
            }
        }
    }

    fun formatZoomLabel(zoomFactor: Double): String {
        val rounded = zoomFactor.roundToInt().toDouble()
        return if (abs(zoomFactor - rounded) < 0.05) {
            "${rounded.toInt()}x"
        } else {
            String.format(Locale.US, "%.1fx", zoomFactor)
        }
    }

    private fun isBetterCandidate(
        candidate: CameraSensorDescriptor,
        current: CameraSensorDescriptor,
    ): Boolean {
        if (candidate.activePixelCount != current.activePixelCount) {
            return candidate.activePixelCount > current.activePixelCount
        }
        return candidate.physicalCameraId != null && current.physicalCameraId == null
    }
}

/**
 * Android Camera2 adapter enumerating logical multi-camera physical sensors (API 28+)
 * as well as standalone back-facing cameras exposed by Samsung / Pixel OEMs.
 */
object Camera2LensEnumerator {
    fun discoverRearLenses(cameraManager: CameraManager): List<EnumeratedPhysicalLens> {
        val descriptors = mutableListOf<CameraSensorDescriptor>()
        val cameraIds = runCatching { cameraManager.cameraIdList }.getOrDefault(emptyArray())

        for (cameraId in cameraIds) {
            val chars = runCatching { cameraManager.getCameraCharacteristics(cameraId) }.getOrNull()
                ?: continue
            val facing = chars.get(CameraCharacteristics.LENS_FACING)
            if (facing != CameraCharacteristics.LENS_FACING_BACK) continue

            val capabilities = chars.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
                ?: IntArray(0)
            val isLogicalMultiCam = capabilities.contains(
                CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA
            )

            val physicalIds = if (isLogicalMultiCam) {
                chars.physicalCameraIds
            } else {
                emptySet()
            }

            if (physicalIds.isNotEmpty()) {
                for (physicalId in physicalIds) {
                    val pChars = runCatching { cameraManager.getCameraCharacteristics(physicalId) }
                        .getOrNull() ?: continue
                    extractSensorDescriptor(
                        cameraId = physicalId,
                        logicalCameraId = cameraId,
                        physicalCameraId = physicalId,
                        chars = pChars,
                    )?.let(descriptors::add)
                }
            } else {
                extractSensorDescriptor(
                    cameraId = cameraId,
                    logicalCameraId = cameraId,
                    physicalCameraId = null,
                    chars = chars,
                )?.let(descriptors::add)
            }
        }

        return PhysicalLensClassifier.enumerate(descriptors)
    }

    private fun extractSensorDescriptor(
        cameraId: String,
        logicalCameraId: String,
        physicalCameraId: String?,
        chars: CameraCharacteristics,
    ): CameraSensorDescriptor? {
        val capabilities = chars.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
            ?: IntArray(0)
        // Exclude non-RGB auxiliary sensors (ToF/depth, infrared, monochrome-only).
        if (!capabilities.contains(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_BACKWARD_COMPATIBLE)) {
            return null
        }
        val focalLengths = chars.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)
            ?: return null
        val focalLength = focalLengths.firstOrNull { it.isFinite() && it > 0f } ?: return null
        val sensorSize = chars.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE) ?: return null
        val activeArray = chars.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
        val pixels = if (activeArray != null) {
            activeArray.width().toLong() * activeArray.height().toLong()
        } else {
            0L
        }
        return CameraSensorDescriptor(
            cameraId = cameraId,
            logicalCameraId = logicalCameraId,
            physicalCameraId = physicalCameraId,
            lensFacingBack = chars.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK,
            focalLengthMm = focalLength,
            sensorWidthMm = sensorSize.width,
            sensorHeightMm = sensorSize.height,
            activePixelCount = pixels,
        )
    }
}
