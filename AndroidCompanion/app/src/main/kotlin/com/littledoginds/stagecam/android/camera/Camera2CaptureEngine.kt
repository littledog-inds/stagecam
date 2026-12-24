package com.littledoginds.stagecam.android.camera

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.media.MediaCodec
import android.os.Handler
import android.os.HandlerThread
import android.util.Range
import android.util.Size
import android.view.Surface
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.PreviewFrame
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs

/**
 * Android Camera2 capture engine supporting logical multi-camera physical lens routing (API 28+),
 * crash-safe hardware H.264/HEVC segmented recording via [FragmentedMp4Recorder], and throttled
 * low-bitrate JPEG preview frame emission over StageCam's LAN protocol.
 *
 * All Camera2 session lifecycle mutations are serialized behind [sessionLock].
 */
class Camera2CaptureEngine(
    context: Context,
    outputRootDir: File,
    private val onPreviewFrame: (PreviewFrame) -> Unit,
    private val onAudioLevelDb: (Double?) -> Unit = {},
    private val onCaptureSessionLost: () -> Unit = {},
) {
    private val cameraManager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private val recorder = FragmentedMp4Recorder(
        outputRootDir = outputRootDir,
        onAudioLevelDb = onAudioLevelDb,
    )

    private val sessionLock = Any()
    private val cameraThread = HandlerThread("stagecam-camera2").apply { start() }
    private val cameraHandler = Handler(cameraThread.looper)
    private val cameraExecutor = Executor { command -> cameraHandler.post(command) }

    val discoveredLenses: List<EnumeratedPhysicalLens> =
        Camera2LensEnumerator.discoverRearLenses(cameraManager)

    @Volatile private var activeLens: EnumeratedPhysicalLens =
        discoveredLenses.firstOrNull { it.descriptor.lens == PhoneCameraLens.WIDE }
            ?: discoveredLenses.first()
    @Volatile private var activeResolution: PresetResolution = PresetResolution.P4K
    @Volatile private var activeFrameRate: Int = 30
    @Volatile private var previewDemand: PreviewDemand = PreviewDemand(enabled = false)
    @Volatile private var localPreviewSurface: Surface? = null

    private val cameraDeviceRef = AtomicReference<CameraDevice?>(null)
    private var captureSession: CameraCaptureSession? = null
    private var previewImageReader: ImageReader? = null
    private var previewReaderSize: Size? = null
    @Volatile private var previewSessionActive: Boolean = false
    private var lastPreviewEmitMs: Long = 0L
    private val previewSeq = AtomicLong(0L)
    private val lastOpticsSampleMs = AtomicLong(0L)

    val lensDescriptors: List<PhoneLensDescriptor>
        get() = discoveredLenses.map { it.descriptor }

    val activeCodecLabel: String
        get() = recorder.activeCodecLabel

    fun attachLocalPreviewSurface(surface: Surface?) {
        synchronized(sessionLock) {
            if (localPreviewSurface === surface) return
            val isRecordingNow = recorder.inputSurface != null
            localPreviewSurface = surface
            // While recording, avoid tearing down the active capture session unless the prior
            // viewfinder surface was destroyed (null) and must be removed from repeating targets.
            if (cameraDeviceRef.get() != null && (!isRecordingNow || surface == null)) {
                recreateCaptureSessionLocked()
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun openCamera(): Result<Unit> = synchronized(sessionLock) {
        openCameraLocked()
    }

    @SuppressLint("MissingPermission")
    private fun openCameraLocked(): Result<Unit> = runCatching {
        closeCameraOnlyLocked()
        val target = activeLens
        val latch = CountDownLatch(1)
        val timedOut = AtomicBoolean(false)
        var openedDevice: CameraDevice? = null
        var openError: Throwable? = null

        cameraManager.openCamera(
            target.logicalCameraId,
            cameraExecutor,
            object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    if (timedOut.get()) {
                        runCatching { camera.close() }
                        return
                    }
                    openedDevice = camera
                    latch.countDown()
                }

                override fun onDisconnected(camera: CameraDevice) {
                    openError = IllegalStateException("Camera2 device disconnected during open.")
                    runCatching { camera.close() }
                    cameraDeviceRef.compareAndSet(camera, null)
                    previewSessionActive = false
                    latch.countDown()
                    onCaptureSessionLost()
                }

                override fun onError(camera: CameraDevice, error: Int) {
                    openError = IllegalStateException("Camera2 open error code=$error")
                    runCatching { camera.close() }
                    cameraDeviceRef.compareAndSet(camera, null)
                    previewSessionActive = false
                    latch.countDown()
                    onCaptureSessionLost()
                }
            },
        )
        if (!latch.await(5, TimeUnit.SECONDS)) {
            timedOut.set(true)
            throw IllegalStateException("Timed out opening Camera2 device ${target.logicalCameraId}.")
        }
        openError?.let { throw it }
        val device = openedDevice
            ?: throw IllegalStateException("Camera2 device ${target.logicalCameraId} unavailable.")
        cameraDeviceRef.set(device)
        recreateCaptureSessionLocked().getOrThrow()
    }

    fun selectLens(descriptor: PhoneLensDescriptor): Result<Unit> = synchronized(sessionLock) {
        runCatching {
            check(recorder.inputSurface == null) { "Cannot switch lenses while recording." }
            val match = discoveredLenses.firstOrNull { it.descriptor.lens == descriptor.lens }
                ?: throw IllegalArgumentException("Lens ${descriptor.lens} unavailable.")
            val needsReopen = match.logicalCameraId != activeLens.logicalCameraId || cameraDeviceRef.get() == null
            activeLens = match
            if (needsReopen) {
                openCameraLocked().getOrThrow()
            } else {
                recreateCaptureSessionLocked().getOrThrow()
            }
        }
    }

    fun setFormat(resolution: PresetResolution, frameRate: Int): Result<Unit> = synchronized(sessionLock) {
        runCatching {
            check(recorder.inputSurface == null) { "Cannot change format while recording." }
            val cameraId = activeLens.physicalCameraId ?: activeLens.logicalCameraId
            validateFormatSupported(cameraId, resolution, frameRate)
            activeResolution = resolution
            activeFrameRate = frameRate
            if (cameraDeviceRef.get() != null) {
                recreateCaptureSessionLocked().getOrThrow()
            }
        }
    }

    fun updatePreviewDemand(demand: PreviewDemand): PreviewApplyResult {
        synchronized(sessionLock) {
            if (!demand.enabled) {
                val hadReader = previewImageReader != null
                previewDemand = demand
                // Never disrupt an active recording capture session; halt JPEG encoding in-place
                // (maybeEmitPreviewFrame checks previewDemand.enabled) and only detach the reader
                // when idle so thermal cool-down during recording can resume immediately.
                if (hadReader && cameraDeviceRef.get() != null && recorder.inputSurface == null) {
                    recreateCaptureSessionLocked()
                }
                return PreviewApplyResult.STOPPED
            }

            if (recorder.inputSurface != null) {
                // Active recording: if preview ImageReader is actively attached to the live
                // repeating capture session, update demand in-place without rebuilding the session.
                // Otherwise report honestly that preview is deferred rather than pretending it is streaming.
                return if (previewSessionActive && previewImageReader != null) {
                    previewDemand = demand
                    PreviewApplyResult.ACTIVE
                } else {
                    previewDemand = PreviewDemand(enabled = false)
                    PreviewApplyResult.DEFERRED_WHILE_RECORDING
                }
            }

            val sizeChanged = demand.maxWidth != previewDemand.maxWidth
            val needsRebuild = !previewSessionActive || previewImageReader == null || sizeChanged
            previewDemand = demand
            if (cameraDeviceRef.get() == null) {
                previewSessionActive = false
                return PreviewApplyResult.UNAVAILABLE
            }
            if (!needsRebuild) {
                return PreviewApplyResult.ACTIVE
            }
            return if (recreateCaptureSessionLocked().isSuccess && previewSessionActive) {
                PreviewApplyResult.ACTIVE
            } else {
                previewDemand = PreviewDemand(enabled = false)
                PreviewApplyResult.UNAVAILABLE
            }
        }
    }

    fun startRecording(
        takeID: String,
        includeAudio: Boolean = true,
        clockOffsetMs: Double? = null,
        clockUncertaintyMs: Double? = null,
        clockSyncStart: ClockSyncObservation? = null,
        takeIdentity: TakeIdentityMetadata? = null,
        ltcChannelDesignation: String? = null,
    ): Result<Unit> = synchronized(sessionLock) {
        runCatching {
            if (cameraDeviceRef.get() == null) {
                openCameraLocked().getOrThrow()
            }
            val cameraId = activeLens.physicalCameraId ?: activeLens.logicalCameraId
            val useRealtimeBootClock = isRealtimeTimestampSource(cameraId)
            val initialOptics = runCatching {
                buildStaticCameraOpticsLocked(cameraId, useRealtimeBootClock)
            }.getOrNull()
            lastOpticsSampleMs.set(0L)
            recorder.start(
                takeID = takeID,
                resolution = activeResolution,
                frameRate = activeFrameRate,
                preferHevc = true,
                includeAudio = includeAudio,
                useRealtimeBootClock = useRealtimeBootClock,
                clockOffsetMs = clockOffsetMs,
                clockUncertaintyMs = clockUncertaintyMs,
                clockSyncStart = clockSyncStart,
                cameraOptics = initialOptics,
                takeIdentity = takeIdentity,
                ltcChannelDesignation = ltcChannelDesignation,
            ).getOrThrow()

            // Await actual CameraCaptureSession confirmation; roll back recorder if HAL rejects config.
            val configured = recreateCaptureSessionLocked()
            if (configured.isFailure) {
                runCatching { captureSession?.stopRepeating() }
                runCatching { captureSession?.close() }
                captureSession = null
                recorder.stop()
                recreateCaptureSessionLocked()
                throw configured.exceptionOrNull()
                    ?: IllegalStateException("Camera2 recording session configuration failed.")
            }
        }
    }

    fun stopRecording(clockSyncStop: ClockSyncObservation? = null): Result<Unit> = synchronized(sessionLock) {
        runCatching {
            // Detach recorder input Surface from Camera2 BEFORE releasing MediaCodec / Surface
            // so the HAL never queues frames into an abandoned BufferQueue.
            runCatching { captureSession?.stopRepeating() }
            runCatching { captureSession?.abortCaptures() }
            runCatching { captureSession?.close() }
            captureSession = null
            previewSessionActive = false

            val stopResult = recorder.stop(clockSyncStop = clockSyncStop)
            if (cameraDeviceRef.get() != null) {
                recreateCaptureSessionLocked()
            }
            stopResult.getOrThrow()
            Unit
        }
    }

    fun recordCue(payload: TakeCuePayload): Boolean =
        runCatching { recorder.recordCue(payload) }.getOrDefault(false)

    fun updateTakeIdentity(identity: TakeIdentityMetadata?) {
        runCatching { recorder.updateTakeIdentity(identity) }
    }

    fun recoverIncompleteTakes(): List<ConsolidationOutcome> =
        recorder.recoverIncompleteTakes()

    fun release() {
        synchronized(sessionLock) {
            runCatching { captureSession?.stopRepeating() }
            closeCameraOnlyLocked()
            recorder.release()
        }
        cameraThread.quitSafely()
    }

    private fun closeCameraOnlyLocked() {
        runCatching { captureSession?.close() }
        captureSession = null
        previewSessionActive = false
        runCatching { previewImageReader?.close() }
        previewImageReader = null
        previewReaderSize = null
        runCatching { cameraDeviceRef.getAndSet(null)?.close() }
    }

    private fun recreateCaptureSessionLocked(): Result<Unit> {
        val device = cameraDeviceRef.get() ?: return Result.failure(IllegalStateException("Camera2 device not open."))
        runCatching { captureSession?.close() }
        captureSession = null
        previewSessionActive = false

        val outputs = mutableListOf<OutputConfiguration>()
        val targetSurfaces = mutableListOf<Surface>()
        val physicalId = activeLens.physicalCameraId

        fun addTarget(surface: Surface) {
            val cfg = OutputConfiguration(surface)
            if (physicalId != null) {
                cfg.setPhysicalCameraId(physicalId)
            }
            outputs += cfg
            targetSurfaces += surface
        }

        localPreviewSurface?.takeIf { it.isValid }?.let(::addTarget)
        recorder.inputSurface?.takeIf { it.isValid }?.let(::addTarget)

        var attachedPreviewReader = false
        if (previewDemand.enabled) {
            ensurePreviewImageReaderLocked()?.let {
                addTarget(it.surface)
                attachedPreviewReader = true
            }
        } else {
            runCatching { previewImageReader?.close() }
            previewImageReader = null
            previewReaderSize = null
        }

        if (outputs.isEmpty()) {
            return Result.success(Unit)
        }

        val template = if (recorder.inputSurface != null) {
            CameraDevice.TEMPLATE_RECORD
        } else {
            CameraDevice.TEMPLATE_PREVIEW
        }

        val latch = CountDownLatch(1)
        var configError: Throwable? = null
        val cameraId = activeLens.physicalCameraId ?: activeLens.logicalCameraId

        val sessionConfig = SessionConfiguration(
            SessionConfiguration.SESSION_REGULAR,
            outputs,
            cameraExecutor,
            object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) {
                    captureSession = session
                    runCatching {
                        val builder = device.createCaptureRequest(template).apply {
                            for (surface in targetSurfaces) {
                                addTarget(surface)
                            }
                            set(
                                CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE,
                                selectBestFpsRange(cameraId, activeFrameRate),
                            )
                            set(
                                CaptureRequest.CONTROL_AF_MODE,
                                CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO,
                            )
                        }
                        val captureCallback = if (recorder.inputSurface != null) {
                            object : CameraCaptureSession.CaptureCallback() {
                                override fun onCaptureCompleted(
                                    session: CameraCaptureSession,
                                    request: CaptureRequest,
                                    result: TotalCaptureResult,
                                ) {
                                    sampleLiveOpticsFromResult(result)
                                }
                            }
                        } else {
                            null
                        }
                        session.setRepeatingRequest(builder.build(), captureCallback, cameraHandler)
                    }.onFailure { err ->
                        configError = err
                    }
                    latch.countDown()
                }

                override fun onConfigureFailed(session: CameraCaptureSession) {
                    configError = IllegalStateException("Camera2 capture session configuration failed.")
                    runCatching { session.close() }
                    latch.countDown()
                }
            },
        )

        return runCatching {
            device.createCaptureSession(sessionConfig)
            if (!latch.await(5, TimeUnit.SECONDS)) {
                throw IllegalStateException("Timed out configuring Camera2 capture session.")
            }
            configError?.let { throw it }
            previewSessionActive = attachedPreviewReader && captureSession != null && previewImageReader != null
        }.onFailure {
            previewSessionActive = false
            onCaptureSessionLost()
        }
    }

    private fun validateFormatSupported(cameraId: String, resolution: PresetResolution, frameRate: Int) {
        val chars = runCatching { cameraManager.getCameraCharacteristics(cameraId) }.getOrNull() ?: return
        val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
        val wantW = if (resolution == PresetResolution.P4K) 3840 else 1920
        val wantH = if (resolution == PresetResolution.P4K) 2160 else 1080
        val supportedSizes = map?.getOutputSizes(MediaCodec::class.java).orEmpty()
        if (supportedSizes.isNotEmpty() && supportedSizes.none { it.width == wantW && it.height == wantH }) {
            throw IllegalArgumentException("Resolution ${wantW}x$wantH is not supported on lens $cameraId.")
        }
        val fpsRanges = chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES).orEmpty()
        if (fpsRanges.isNotEmpty() && fpsRanges.none { it.upper >= frameRate }) {
            throw IllegalArgumentException("Frame rate ${frameRate}p is not supported on lens $cameraId.")
        }
    }

    private fun isRealtimeTimestampSource(cameraId: String): Boolean {
        val source = runCatching {
            cameraManager.getCameraCharacteristics(cameraId)
                .get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE)
        }.getOrNull()
        return source == CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
    }

    private fun buildStaticCameraOpticsLocked(
        cameraId: String,
        useRealtimeBootClock: Boolean,
    ): CameraOpticsMetadata {
        val chars = runCatching { cameraManager.getCameraCharacteristics(cameraId) }.getOrNull()
        val focalMm = activeLens.focalLengthMm
            ?: chars?.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)
                ?.firstOrNull { it.isFinite() && it > 0f }
                ?.toDouble()
        val sensorSize = chars?.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)
        val sensorW = activeLens.sensorWidthMm ?: sensorSize?.width?.toDouble()
        val sensorH = activeLens.sensorHeightMm ?: sensorSize?.height?.toDouble()
        val eq35mm = activeLens.descriptor.focalLengthEquivalentMm
            ?: if (focalMm != null && sensorW != null && sensorH != null) {
                PhysicalLensClassifier.equivalentFocalLengthMm(
                    focalLengthMm = focalMm.toFloat(),
                    sensorWidthMm = sensorW.toFloat(),
                    sensorHeightMm = sensorH.toFloat(),
                )?.toInt()
            } else {
                null
            }
        val aperture = chars?.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES)
            ?.firstOrNull { it.isFinite() && it > 0f }
            ?.toDouble()
        val lensBucketName = when (activeLens.descriptor.lens) {
            PhoneCameraLens.ULTRA_WIDE -> "ultraWide"
            PhoneCameraLens.WIDE -> "wide"
            PhoneCameraLens.TELEPHOTO -> "telephoto"
            PhoneCameraLens.SUPER_TELEPHOTO -> "superTelephoto"
        }
        return CameraOpticsMetadata(
            lensBucket = lensBucketName,
            lensDisplayLabel = activeLens.descriptor.displayLabel,
            focalLengthMm = focalMm,
            focalLengthEquivalent35mm = eq35mm,
            sensorPhysicalWidthMm = sensorW,
            sensorPhysicalHeightMm = sensorH,
            apertureFNumber = aperture,
            timestampSource = if (useRealtimeBootClock) "REALTIME" else "UNKNOWN",
        )
    }

    private fun sampleLiveOpticsFromResult(result: TotalCaptureResult) {
        val nowMs = System.currentTimeMillis()
        val prev = lastOpticsSampleMs.get()
        if (prev != 0L && (nowMs - prev) < 5_000L) return
        if (!lastOpticsSampleMs.compareAndSet(prev, nowMs)) return

        runCatching {
            val focal = result.get(CaptureResult.LENS_FOCAL_LENGTH)?.takeIf { it.isFinite() && it > 0f }?.toDouble()
            val aperture = result.get(CaptureResult.LENS_APERTURE)?.takeIf { it.isFinite() && it > 0f }?.toDouble()
            val iso = result.get(CaptureResult.SENSOR_SENSITIVITY)?.takeIf { it > 0 }
            val exposureNs = result.get(CaptureResult.SENSOR_EXPOSURE_TIME)?.takeIf { it > 0L }
            val awb = TakeMetadataSanitizer.mapWhiteBalanceMode(result.get(CaptureResult.CONTROL_AWB_MODE))
            val oisMode = result.get(CaptureResult.LENS_OPTICAL_STABILIZATION_MODE)
            val videoStabMode = result.get(CaptureResult.CONTROL_VIDEO_STABILIZATION_MODE)
            val stabLabel = when {
                oisMode != null && oisMode != CaptureResult.LENS_OPTICAL_STABILIZATION_MODE_OFF -> "OPTICAL"
                videoStabMode != null && videoStabMode != CaptureResult.CONTROL_VIDEO_STABILIZATION_MODE_OFF -> "VIDEO"
                oisMode != null || videoStabMode != null -> "OFF"
                else -> null
            }
            recorder.updateOpticsTelemetry { existing ->
                val base = existing ?: CameraOpticsMetadata()
                base.copy(
                    focalLengthMm = focal ?: base.focalLengthMm,
                    apertureFNumber = aperture ?: base.apertureFNumber,
                    isoSensitivity = iso ?: base.isoSensitivity,
                    exposureTimeNs = exposureNs ?: base.exposureTimeNs,
                    whiteBalanceMode = awb ?: base.whiteBalanceMode,
                    stabilizationMode = stabLabel ?: base.stabilizationMode,
                )
            }
        }
    }

    private fun selectBestFpsRange(cameraId: String, targetFps: Int): Range<Int> {
        val ranges = runCatching {
            cameraManager.getCameraCharacteristics(cameraId)
                .get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
        }.getOrNull().orEmpty()

        return ranges.firstOrNull { it.lower == targetFps && it.upper == targetFps }
            ?: ranges.filter { it.upper == targetFps }.maxByOrNull { it.lower }
            ?: ranges.minByOrNull { abs(it.upper - targetFps) }
            ?: Range(targetFps, targetFps)
    }

    private fun chooseSupportedPreviewSize(maxWidth: Int): Size {
        val cameraId = activeLens.physicalCameraId ?: activeLens.logicalCameraId
        val supported = runCatching {
            cameraManager.getCameraCharacteristics(cameraId)
                .get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
                ?.getOutputSizes(ImageFormat.YUV_420_888)
        }.getOrNull().orEmpty()
            .filter { it.width % 2 == 0 && it.height % 2 == 0 && it.width <= maxWidth && it.width >= 240 }

        val best = supported.maxByOrNull { size ->
            val aspectPenalty = abs((size.width.toDouble() / size.height.toDouble()) - (16.0 / 9.0))
            size.width.toDouble() - (aspectPenalty * 200.0)
        }
        if (best != null) return best

        val evenW = (maxWidth.coerceIn(240, 960) / 2) * 2
        val evenH = (((evenW * 9) / 16).coerceAtLeast(180) / 2) * 2
        return Size(evenW, evenH)
    }

    private fun ensurePreviewImageReaderLocked(): ImageReader? {
        val desiredMaxW = previewDemand.maxWidth.takeIf { it in 240..960 } ?: 640
        val desiredSize = chooseSupportedPreviewSize(desiredMaxW)
        val existing = previewImageReader
        if (existing != null && previewReaderSize == desiredSize) {
            return existing
        }
        runCatching { existing?.close() }
        val reader = ImageReader.newInstance(
            desiredSize.width,
            desiredSize.height,
            ImageFormat.YUV_420_888,
            2,
        )
        reader.setOnImageAvailableListener({ r ->
            val image = runCatching { r.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
            try {
                maybeEmitPreviewFrame(image)
            } finally {
                image.close()
            }
        }, cameraHandler)
        previewImageReader = reader
        previewReaderSize = desiredSize
        return reader
    }

    private fun maybeEmitPreviewFrame(image: Image) {
        val demand = previewDemand
        if (!demand.enabled || demand.maxFPS <= 0) return
        val nowMs = System.currentTimeMillis()
        val minIntervalMs = 1000L / demand.maxFPS.coerceIn(1, 15)
        if (nowMs - lastPreviewEmitMs < minIntervalMs) return
        lastPreviewEmitMs = nowMs

        val jpeg = yuv420ToJpeg(image, (demand.jpegQuality * 100.0).toInt().coerceIn(20, 80)) ?: return
        val seq = previewSeq.incrementAndGet()
        onPreviewFrame(
            PreviewFrame(
                sequence = seq,
                width = image.width,
                height = image.height,
                codec = StageCamProtocol.PreviewCodec.JPEG,
                data = jpeg,
            )
        )
    }

    private fun yuv420ToJpeg(image: Image, quality: Int): ByteArray? {
        if (image.format != ImageFormat.YUV_420_888 || image.planes.size < 3) return null
        val width = image.width
        val height = image.height
        val ySize = width * height
        val nv21 = ByteArray(ySize + ySize / 2)

        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]

        copyPlane(yPlane.buffer, yPlane.rowStride, yPlane.pixelStride, width, height, nv21, 0, 1)
        val chromaW = width / 2
        val chromaH = height / 2
        copyPlane(vPlane.buffer, vPlane.rowStride, vPlane.pixelStride, chromaW, chromaH, nv21, ySize, 2)
        copyPlane(uPlane.buffer, uPlane.rowStride, uPlane.pixelStride, chromaW, chromaH, nv21, ySize + 1, 2)

        val out = ByteArrayOutputStream()
        val yuv = YuvImage(nv21, ImageFormat.NV21, width, height, null)
        return if (yuv.compressToJpeg(Rect(0, 0, width, height), quality, out)) {
            out.toByteArray()
        } else {
            null
        }
    }

    private fun copyPlane(
        buffer: java.nio.ByteBuffer,
        rowStride: Int,
        pixelStride: Int,
        width: Int,
        height: Int,
        out: ByteArray,
        outOffset: Int,
        outPixelStride: Int,
    ) {
        val dup = buffer.duplicate()
        var dst = outOffset
        for (row in 0 until height) {
            val rowStart = row * rowStride
            for (col in 0 until width) {
                val src = rowStart + col * pixelStride
                if (src < dup.limit() && dst < out.size) {
                    out[dst] = dup.get(src)
                }
                dst += outPixelStride
            }
        }
    }
}
