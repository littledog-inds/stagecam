package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.protocol.TakeIdentityPayload
import kotlinx.serialization.Serializable
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlin.math.roundToLong

/**
 * Privacy-safe Camera2 optics, exposure, and color-space telemetry captured for `manifest.json`.
 * Never stores hardware serial numbers, raw device UUIDs, or unconsented GPS coordinates.
 */
@Serializable
data class CameraOpticsMetadata(
    val lensBucket: String? = null,
    val lensDisplayLabel: String? = null,
    val focalLengthMm: Double? = null,
    val focalLengthEquivalent35mm: Int? = null,
    val sensorPhysicalWidthMm: Double? = null,
    val sensorPhysicalHeightMm: Double? = null,
    val apertureFNumber: Double? = null,
    val isoSensitivity: Int? = null,
    val exposureTimeNs: Long? = null,
    val colorStandard: String? = null,
    val colorTransfer: String? = null,
    val colorRange: String? = null,
    val whiteBalanceMode: String? = null,
    val stabilizationMode: String? = null,
    val timestampSource: String? = null,
)

/**
 * Actual Android audio input route recorded alongside a take (including USB-C audio interfaces
 * and optional LTC timecode channel designation).
 */
@Serializable
data class AudioRouteMetadata(
    val routeCategory: String,
    val deviceLabel: String? = null,
    val isUsbAudioInterface: Boolean = false,
    val ltcChannelDesignation: String? = null,
    val sampleRateHz: Int = 48_000,
    val channelCount: Int = 1,
    val encoding: String = "aac-lc",
)

/**
 * Optional show/take editorial identity pushed from StageCam controller or local node settings.
 * Hard privacy invariant: `cameraAlias` never stores raw RFC-4122 UUIDs or hardware serials.
 */
@Serializable
data class TakeIdentityMetadata(
    val showID: String? = null,
    val showTitle: String? = null,
    val takeNumber: Int? = null,
    val scene: String? = null,
    val cameraAlias: String? = null,
    val cameraRole: String? = null,
    val deviceLabel: String? = null,
)

/**
 * Idempotent live cue entry recorded in `manifest.json` (deduplicated by uppercase UUID `id`).
 */
@Serializable
data class TakeCueEntry(
    val id: String,
    val label: String,
    val note: String? = null,
    val cueType: String = "mark",
    val timestampUtcMs: Long? = null,
    val elapsedSeconds: Double? = null,
)

/**
 * First-frame timing estimate anchored to the first encoded video frame PTS and optional LAN clock sync.
 */
data class FirstFrameTimingEstimate(
    val firstVideoPtsUs: Long,
    val firstFrameNodeUtcMs: Long,
    val firstFrameUtcMs: Long,
    val firstFrameUtc: String,
)

/**
 * Pure-Kotlin audio route classifier mapping Android `AudioDeviceInfo.TYPE_*` integers into
 * structured, privacy-safe [AudioRouteMetadata].
 */
object AudioRouteClassifier {
    // Standard AOSP AudioDeviceInfo.TYPE_* integer constants (API 23..31).
    const val TYPE_WIRED_HEADSET: Int = 3
    const val TYPE_LINE_ANALOG: Int = 5
    const val TYPE_BLUETOOTH_SCO: Int = 7
    const val TYPE_USB_DEVICE: Int = 11
    const val TYPE_USB_ACCESSORY: Int = 12
    const val TYPE_BUILTIN_MIC: Int = 15
    const val TYPE_AUX_LINE: Int = 19
    const val TYPE_USB_HEADSET: Int = 22
    const val TYPE_REMOTE_SUBMIX: Int = 25
    const val TYPE_BLE_HEADSET: Int = 26

    fun classify(
        deviceType: Int?,
        productName: String?,
        sampleRateHz: Int = 48_000,
        channelCount: Int = 1,
        encoding: String = "aac-lc",
        ltcChannelDesignation: String? = null,
    ): AudioRouteMetadata {
        val isUsb = deviceType == TYPE_USB_DEVICE ||
            deviceType == TYPE_USB_ACCESSORY ||
            deviceType == TYPE_USB_HEADSET
        val category = when (deviceType) {
            TYPE_USB_DEVICE, TYPE_USB_ACCESSORY, TYPE_USB_HEADSET -> "usb_audio_interface"
            TYPE_LINE_ANALOG, TYPE_AUX_LINE -> "line_in"
            TYPE_WIRED_HEADSET -> "wired_headset"
            TYPE_BLUETOOTH_SCO, TYPE_BLE_HEADSET -> "bluetooth_headset"
            TYPE_BUILTIN_MIC -> "builtin_mic"
            TYPE_REMOTE_SUBMIX -> "remote_submix"
            else -> "builtin_mic"
        }
        val cleanLabel = TakeMetadataSanitizer.sanitizeDeviceLabel(productName)
        val cleanLtc = sanitizeLtcDesignation(ltcChannelDesignation)
        return AudioRouteMetadata(
            routeCategory = category,
            deviceLabel = cleanLabel,
            isUsbAudioInterface = isUsb,
            ltcChannelDesignation = cleanLtc,
            sampleRateHz = sampleRateHz.coerceIn(8_000, 192_000),
            channelCount = channelCount.coerceIn(1, 8),
            encoding = encoding,
        )
    }

    private fun sanitizeLtcDesignation(raw: String?): String? {
        val normalized = raw?.trim()?.lowercase(Locale.US) ?: return null
        return when (normalized) {
            "left", "ch1", "channel_1" -> "left"
            "right", "ch2", "channel_2" -> "right"
            "mono", "all" -> "mono"
            else -> null
        }
    }
}

/**
 * Pure-Kotlin sanitization, idempotent cue deduplication, and first-frame UTC computation helpers.
 */
object TakeMetadataSanitizer {
    private val uuidRegex = Regex(
        "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
    )
    private val macRegex = Regex(
        "(?i)\\b(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}\\b"
    )
    private val allowedCueTypes = setOf("mark", "highlight", "sloMo", "segment", "badTake")

    fun isUuidLike(value: String?): Boolean {
        val trimmed = value?.trim() ?: return false
        return uuidRegex.matches(trimmed)
    }

    fun sanitizeHumanAlias(raw: String?, maxLength: Int = 64): String? {
        val trimmed = raw?.trim()?.replace(Regex("[\\r\\n\\t]+"), " ") ?: return null
        if (trimmed.isEmpty()) return null
        if (uuidRegex.matches(trimmed)) return null
        if (macRegex.containsMatchIn(trimmed)) return null
        return trimmed.take(maxLength)
    }

    fun sanitizeDeviceLabel(raw: String?, maxLength: Int = 80): String? {
        val trimmed = raw?.trim()?.replace(Regex("[\\r\\n\\t]+"), " ") ?: return null
        if (trimmed.isEmpty()) return null
        val scrubbed = macRegex.replace(trimmed, "").trim()
        if (scrubbed.isEmpty() || uuidRegex.matches(scrubbed)) return null
        return scrubbed.take(maxLength)
    }

    fun sanitizeShortText(raw: String?, maxLength: Int = 120): String? {
        val trimmed = raw?.trim()?.replace(Regex("[\\r\\n\\t]+"), " ") ?: return null
        return if (trimmed.isEmpty()) null else trimmed.take(maxLength)
    }

    fun sanitizeIdentity(
        payload: TakeIdentityPayload?,
        fallbackDeviceLabel: String? = null,
    ): TakeIdentityMetadata? {
        if (payload == null && fallbackDeviceLabel == null) return null
        val showID = payload?.showID?.trim()?.takeIf { uuidRegex.matches(it) }?.uppercase(Locale.US)
        val showTitle = sanitizeShortText(payload?.showTitle, maxLength = 120)
        val takeNumber = payload?.takeNumber?.takeIf { it in 1..99_999 }
        val scene = sanitizeShortText(payload?.scene, maxLength = 80)
        val cameraAlias = sanitizeHumanAlias(payload?.cameraAlias, maxLength = 64)
        val cameraRole = sanitizeHumanAlias(payload?.cameraRole, maxLength = 64)
        val deviceLabel = sanitizeDeviceLabel(payload?.deviceLabel ?: fallbackDeviceLabel, maxLength = 80)
        if (showID == null && showTitle == null && takeNumber == null && scene == null &&
            cameraAlias == null && cameraRole == null && deviceLabel == null
        ) {
            return null
        }
        return TakeIdentityMetadata(
            showID = showID,
            showTitle = showTitle,
            takeNumber = takeNumber,
            scene = scene,
            cameraAlias = cameraAlias,
            cameraRole = cameraRole,
            deviceLabel = deviceLabel,
        )
    }

    fun mergeIdentity(
        existing: TakeIdentityMetadata?,
        update: TakeIdentityMetadata?,
    ): TakeIdentityMetadata? {
        if (existing == null) return update
        if (update == null) return existing
        return TakeIdentityMetadata(
            showID = update.showID ?: existing.showID,
            showTitle = update.showTitle ?: existing.showTitle,
            takeNumber = update.takeNumber ?: existing.takeNumber,
            scene = update.scene ?: existing.scene,
            cameraAlias = update.cameraAlias ?: existing.cameraAlias,
            cameraRole = update.cameraRole ?: existing.cameraRole,
            deviceLabel = update.deviceLabel ?: existing.deviceLabel,
        )
    }

    /**
     * Merges a cue payload idempotently by uppercase UUID. Retried controller cue packets with
     * the same UUID update in place rather than creating duplicate chapters/markers.
     */
    fun mergeCueIdempotent(
        existing: List<TakeCueEntry>,
        payload: TakeCuePayload,
        fallbackTimestampUtcMs: Long? = null,
        fallbackElapsedSeconds: Double? = null,
    ): List<TakeCueEntry> {
        val rawId = payload.id.trim()
        if (!uuidRegex.matches(rawId)) return existing
        val normalizedId = rawId.uppercase(Locale.US)
        val label = sanitizeShortText(payload.label, maxLength = 120) ?: return existing
        val note = sanitizeShortText(payload.note, maxLength = 240)
        val cueType = payload.cueType.trim().takeIf { it in allowedCueTypes } ?: "mark"
        val elapsed = (payload.elapsedSeconds ?: fallbackElapsedSeconds)
            ?.takeIf { it.isFinite() && it >= 0.0 }
        val tsMs = payload.timestampUtcMs ?: fallbackTimestampUtcMs

        val entry = TakeCueEntry(
            id = normalizedId,
            label = label,
            note = note,
            cueType = cueType,
            timestampUtcMs = tsMs,
            elapsedSeconds = elapsed,
        )
        val out = existing.toMutableList()
        val idx = out.indexOfFirst { it.id.equals(normalizedId, ignoreCase = true) }
        if (idx >= 0) {
            out[idx] = entry
        } else {
            out += entry
        }
        return out
    }

    /**
     * Estimates first-frame UTC timestamp from the first encoded video PTS, current capture clock,
     * current node wall clock, and optional LAN clock offset (`nodeClock ≈ controllerClock + offsetMs`).
     */
    fun estimateFirstFrameTiming(
        firstVideoPtsUs: Long,
        currentCaptureClockUs: Long,
        currentWallUtcMs: Long,
        startClockSync: ClockSyncObservation?,
    ): FirstFrameTimingEstimate {
        // Account for encoder pipeline latency (clamped to [0, 5s] to defend against rogue timestamps).
        val pipelineLagUs = (currentCaptureClockUs - firstVideoPtsUs).coerceIn(0L, 5_000_000L)
        val nodeFirstFrameUtcMs = currentWallUtcMs - (pipelineLagUs / 1_000L)
        val alignedUtcMs = if (startClockSync != null && startClockSync.offsetMs.isFinite()) {
            nodeFirstFrameUtcMs - startClockSync.offsetMs.roundToLong()
        } else {
            nodeFirstFrameUtcMs
        }
        return FirstFrameTimingEstimate(
            firstVideoPtsUs = firstVideoPtsUs,
            firstFrameNodeUtcMs = nodeFirstFrameUtcMs,
            firstFrameUtcMs = alignedUtcMs,
            firstFrameUtc = formatIso8601UtcMillis(alignedUtcMs),
        )
    }

    fun formatIso8601UtcMillis(epochMs: Long): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date(epochMs))

    fun mapColorStandard(code: Int?): String? = when (code) {
        1 -> "BT709"
        2 -> "BT601_PAL"
        4 -> "BT601_NTSC"
        6 -> "BT2020"
        else -> null
    }

    fun mapColorTransfer(code: Int?): String? = when (code) {
        1 -> "LINEAR"
        3 -> "SDR_VIDEO"
        6 -> "ST2084"
        7 -> "HLG"
        else -> null
    }

    fun mapColorRange(code: Int?): String? = when (code) {
        1 -> "FULL"
        2 -> "LIMITED"
        else -> null
    }

    fun mapWhiteBalanceMode(mode: Int?): String? = when (mode) {
        0 -> "OFF"
        1 -> "AUTO"
        2 -> "INCANDESCENT"
        3 -> "FLUORESCENT"
        4 -> "WARM_FLUORESCENT"
        5 -> "DAYLIGHT"
        6 -> "CLOUDY_DAYLIGHT"
        7 -> "TWILIGHT"
        8 -> "SHADE"
        else -> null
    }
}
