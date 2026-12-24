package com.littledoginds.stagecam.android.protocol

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonClassDiscriminator

/**
 * Shared JSON serializer configured to match `StageCamKit`'s `PhoneCameraProtocol.swift`
 * wire format byte-for-byte:
 * - `encodeDefaults = true` guarantees required fields (e.g. `isRecording = false`) are always emitted.
 * - `explicitNulls = false` omits null optional fields cleanly just like Swift's `encodeIfPresent`.
 * - `ignoreUnknownKeys = true` keeps forward compatibility with newer controllers.
 * - `classDiscriminator = "type"` uses flat `"type"` discriminators matching Swift's CodingKeys.
 */
@OptIn(ExperimentalSerializationApi::class)
val StageCamJson: Json = Json {
    encodeDefaults = true
    explicitNulls = false
    ignoreUnknownKeys = true
    classDiscriminator = "type"
}

@Serializable
enum class PhoneCameraLens {
    @SerialName("ultraWide")
    ULTRA_WIDE,

    @SerialName("wide")
    WIDE,

    @SerialName("telephoto")
    TELEPHOTO,

    @SerialName("superTelephoto")
    SUPER_TELEPHOTO,
}

@Serializable
data class PhoneLensDescriptor(
    val lens: PhoneCameraLens,
    val displayLabel: String,
    val zoomFactor: Double,
    val physicalCameraID: String? = null,
    val focalLengthEquivalentMm: Int? = null,
)

@Serializable
enum class PhoneThermalState {
    @SerialName("nominal")
    NOMINAL,

    @SerialName("fair")
    FAIR,

    @SerialName("serious")
    SERIOUS,

    @SerialName("critical")
    CRITICAL,
}

@Serializable
enum class PresetResolution {
    @SerialName("1080p")
    P1080,

    @SerialName("4K")
    P4K,
}

object PhoneNodePlatformSerializer : KSerializer<PhoneNodePlatform> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("PhoneNodePlatform", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: PhoneNodePlatform) {
        encoder.encodeString(
            when (value) {
                PhoneNodePlatform.IOS -> "ios"
                PhoneNodePlatform.ANDROID -> "android"
                PhoneNodePlatform.UNKNOWN -> "unknown"
            }
        )
    }

    override fun deserialize(decoder: Decoder): PhoneNodePlatform =
        when (decoder.decodeString().lowercase()) {
            "ios" -> PhoneNodePlatform.IOS
            "android" -> PhoneNodePlatform.ANDROID
            else -> PhoneNodePlatform.UNKNOWN
        }
}

@Serializable(with = PhoneNodePlatformSerializer::class)
enum class PhoneNodePlatform {
    IOS,
    ANDROID,
    UNKNOWN,
}

/**
 * Authoritative telemetry snapshot pushed from the Android Camera Node to StageCam Controller.
 * Property names match `PhoneCameraStatus` in `PhoneCameraProtocol.swift` exactly.
 */
@Serializable
data class PhoneCameraStatus(
    val nodeID: String,
    val deviceName: String,
    val modelName: String,
    val osVersion: String,
    val isRecording: Boolean,
    val recordingElapsedSeconds: Int? = null,
    val activeTakeID: String? = null,
    val activeLens: PhoneCameraLens = PhoneCameraLens.WIDE,
    val availableLenses: List<PhoneLensDescriptor> = listOf(
        PhoneLensDescriptor(lens = PhoneCameraLens.WIDE, displayLabel = "1x", zoomFactor = 1.0)
    ),
    val resolution: PresetResolution = PresetResolution.P4K,
    val frameRate: Double = 30.0,
    val movieFragmentIntervalSeconds: Double = StageCamProtocol.DEFAULT_FRAGMENT_INTERVAL_SECONDS,
    val batteryPercent: Int? = null,
    val isCharging: Boolean? = null,
    val storageFreeMB: Int? = null,
    val storageTotalMB: Int? = null,
    val recordRemainingSeconds: Int? = null,
    val thermalState: PhoneThermalState = PhoneThermalState.NOMINAL,
    val timecode: String? = null,
    val audioLeftDBFS: Double? = null,
    val audioRightDBFS: Double? = null,
    val isPreviewStreaming: Boolean = false,
    val serverPort: Int = StageCamProtocol.DEFAULT_PORT,
    val platform: PhoneNodePlatform = PhoneNodePlatform.ANDROID,
    val clockOffsetMs: Double? = null,
    val clockUncertaintyMs: Double? = null,
    val containerFormat: String? = "mp4-segmented",
    val videoCodec: String? = "hevc",
)

@Serializable
data class ClockSyncObservation(
    val source: String,
    val offsetMs: Double,
    val uncertaintyMs: Double,
    val observedAtUtcMs: Long,
    val roundTripMs: Long? = null,
    val sampleCount: Int? = null,
)

@Serializable
data class TakeIdentityPayload(
    val showID: String? = null,
    val showTitle: String? = null,
    val takeNumber: Int? = null,
    val scene: String? = null,
    val cameraAlias: String? = null,
    val cameraRole: String? = null,
    val deviceLabel: String? = null,
)

@Serializable
data class TakeCuePayload(
    val id: String,
    val label: String,
    val note: String? = null,
    val cueType: String = "mark",
    val timestampUtcMs: Long? = null,
    val elapsedSeconds: Double? = null,
)

/**
 * Controller -> Camera Node commands (`FrameKind.CONTROL_JSON`).
 * `startRecording` and `stopRecording` are strictly separate commands — NEVER a toggle.
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
@JsonClassDiscriminator("type")
sealed interface StageCamCommand {
    val commandName: String

    @Serializable
    @SerialName("probeIdentity")
    data class ProbeIdentity(
        val requestID: String,
    ) : StageCamCommand {
        override val commandName: String get() = "probeIdentity"
    }

    @Serializable
    @SerialName("hello")
    data class Hello(
        val protocolVersion: Int,
        val controllerID: String,
        val controllerName: String,
        val authToken: String? = null,
    ) : StageCamCommand {
        override val commandName: String get() = "hello"
    }

    @Serializable
    @SerialName("identifyStatus")
    data class IdentifyStatus(
        val requestID: String,
    ) : StageCamCommand {
        override val commandName: String get() = "identifyStatus"
    }

    @Serializable
    @SerialName("startRecording")
    data class StartRecording(
        val requestID: String,
        val requireStopped: Boolean = false,
        val clockOffsetMs: Double? = null,
        val clockUncertaintyMs: Double? = null,
        val clockSyncSource: String? = null,
        val controllerTimestampMs: Long? = null,
        val takeIdentity: TakeIdentityPayload? = null,
    ) : StageCamCommand {
        override val commandName: String get() = "startRecording"
    }

    @Serializable
    @SerialName("stopRecording")
    data class StopRecording(
        val requestID: String,
        val expectedTakeID: String? = null,
        val clockOffsetMs: Double? = null,
        val clockUncertaintyMs: Double? = null,
        val clockSyncSource: String? = null,
        val controllerTimestampMs: Long? = null,
    ) : StageCamCommand {
        override val commandName: String get() = "stopRecording"
    }

    @Serializable
    @SerialName("selectLens")
    data class SelectLens(
        val requestID: String,
        val lens: PhoneCameraLens,
    ) : StageCamCommand {
        override val commandName: String get() = "selectLens"
    }

    @Serializable
    @SerialName("setFormat")
    data class SetFormat(
        val requestID: String,
        val resolution: PresetResolution,
        val frameRate: Int,
    ) : StageCamCommand {
        override val commandName: String get() = "setFormat"
    }

    @Serializable
    @SerialName("startPreview")
    data class StartPreview(
        val requestID: String,
        val maxFPS: Int,
        val maxWidth: Int,
        val jpegQuality: Double,
    ) : StageCamCommand {
        override val commandName: String get() = "startPreview"
    }

    @Serializable
    @SerialName("stopPreview")
    data class StopPreview(
        val requestID: String,
    ) : StageCamCommand {
        override val commandName: String get() = "stopPreview"
    }

    @Serializable
    @SerialName("ping")
    data class Ping(
        val timestampMs: Long,
        val lastOffsetMs: Double? = null,
        val lastUncertaintyMs: Double? = null,
        val lastRoundTripMs: Long? = null,
        val clockSyncSource: String? = null,
    ) : StageCamCommand {
        override val commandName: String get() = "ping"
    }

    @Serializable
    @SerialName("syncClock")
    data class SyncClock(
        val requestID: String,
        val source: String = "lan_ntp",
        val offsetMs: Double,
        val uncertaintyMs: Double,
        val roundTripMs: Long? = null,
        val observedAtUtcMs: Long? = null,
        val sampleCount: Int? = null,
    ) : StageCamCommand {
        override val commandName: String get() = "syncClock"
    }

    @Serializable
    @SerialName("addCue")
    data class AddCue(
        val requestID: String,
        val cue: TakeCuePayload,
    ) : StageCamCommand {
        override val commandName: String get() = "addCue"
    }

    @Serializable
    @SerialName("updateTakeMetadata")
    data class UpdateTakeMetadata(
        val requestID: String,
        val takeIdentity: TakeIdentityPayload,
    ) : StageCamCommand {
        override val commandName: String get() = "updateTakeMetadata"
    }
}

/**
 * Camera Node -> Controller events (`FrameKind.CONTROL_JSON`).
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
@JsonClassDiscriminator("type")
sealed interface StageCamEvent {
    @Serializable
    @SerialName("identity")
    data class Identity(
        val requestID: String,
        val nodeID: String,
        val deviceName: String,
        val protocolVersion: Int,
    ) : StageCamEvent

    @Serializable
    @SerialName("welcome")
    data class Welcome(
        val protocolVersion: Int,
        val status: PhoneCameraStatus,
    ) : StageCamEvent

    @Serializable
    @SerialName("status")
    data class Status(
        val status: PhoneCameraStatus,
    ) : StageCamEvent

    @Serializable
    @SerialName("commandReply")
    data class CommandReply(
        val requestID: String,
        val command: String,
        val accepted: Boolean,
        val errorCode: String? = null,
        val message: String? = null,
        val status: PhoneCameraStatus? = null,
    ) : StageCamEvent

    @Serializable
    @SerialName("pong")
    data class Pong(
        val timestampMs: Long,
        val nodeReceiveTimestampMs: Long? = null,
        val nodeTransmitTimestampMs: Long? = null,
    ) : StageCamEvent

    @Serializable
    @SerialName("error")
    data class ErrorEvent(
        val code: String,
        val message: String,
    ) : StageCamEvent
}
