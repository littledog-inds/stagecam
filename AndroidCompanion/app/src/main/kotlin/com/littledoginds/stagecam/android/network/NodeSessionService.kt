package com.littledoginds.stagecam.android.network

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.view.Surface
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.littledoginds.stagecam.android.R
import com.littledoginds.stagecam.android.camera.Camera2CaptureEngine
import com.littledoginds.stagecam.android.camera.PreviewApplyResult
import com.littledoginds.stagecam.android.camera.PreviewDemand
import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.camera.TakeConsolidationCoordinator
import com.littledoginds.stagecam.android.camera.TakeIdentityMetadata
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneCameraStatus
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.telemetry.DeviceTelemetryProvider
import com.littledoginds.stagecam.android.ui.NodeUiState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Process-scoped camera node runtime owned by [NodeSessionService].
 *
 * Keeping capture, fragmented MP4 recording, NSD, and the TCP server outside `MainActivity` /
 * `ViewModel` guarantees that pressing Back, swiping the Activity, or memory-pressure Activity
 * destruction NEVER stops an active recording.
 */
class StageCamNodeRuntime(private val appContext: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val prefs = appContext.getSharedPreferences("stagecam_node", Context.MODE_PRIVATE)
    private val nodeID: String = prefs.getString("node_id", null) ?: UUID.randomUUID()
        .toString()
        .uppercase()
        .also { prefs.edit().putString("node_id", it).apply() }

    private val recordingRootDir = File(
        appContext.getExternalFilesDir(null) ?: appContext.filesDir,
        "StageCamTakes",
    )

    @Volatile
    private var latestAudioDb: Double? = null

    @Volatile
    private var currentPasscode: String = prefs.getString("passcode", "") ?: ""

    private val captureEngine = Camera2CaptureEngine(
        context = appContext,
        outputRootDir = recordingRootDir,
        onPreviewFrame = { frame -> server.broadcastPreviewFrame(frame) },
        onAudioLevelDb = { db -> latestAudioDb = db },
        onCaptureSessionLost = {
            // Dispatch asynchronously to avoid any lock-order inversion between Camera2 sessionLock
            // and StageCamNodeServer previewSyncLock.
            scope.launch { server.onCaptureSessionLost() }
        },
    )

    private val deviceDisplayName =
        "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"
    private val osVersionLabel = "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})"

    private val stateMachine = RecordingSafetyStateMachine(
        nodeID = nodeID,
        deviceName = deviceDisplayName,
        modelName = "${Build.MANUFACTURER} ${Build.MODEL}",
        osVersion = osVersionLabel,
        availableLenses = captureEngine.lensDescriptors,
        initialLens = PhoneCameraLens.WIDE,
        containerFormat = TakeConsolidationCoordinator.CONTAINER_CONSOLIDATED,
        initialVideoCodec = captureEngine.activeCodecLabel,
    )

    private val telemetryProvider = DeviceTelemetryProvider(appContext, recordingRootDir)
    private val nsdAdvertiser = NsdAdvertiser(appContext)
    private val started = AtomicBoolean(false)

    private val server: StageCamNodeServer = StageCamNodeServer(
        stateMachine = stateMachine,
        hooks = object : NodeHardwareHooks {
            override fun onStartRecording(
                takeID: String,
                clockSyncStart: ClockSyncObservation?,
                takeIdentity: TakeIdentityMetadata?,
            ): Result<Unit> {
                val status = stateMachine.currentStatus()
                val result = captureEngine.startRecording(
                    takeID = takeID,
                    includeAudio = hasRecordAudioPermission(),
                    clockOffsetMs = clockSyncStart?.offsetMs ?: status.clockOffsetMs,
                    clockUncertaintyMs = clockSyncStart?.uncertaintyMs ?: status.clockUncertaintyMs,
                    clockSyncStart = clockSyncStart,
                    takeIdentity = takeIdentity ?: TakeIdentityMetadata(deviceLabel = deviceDisplayName),
                )
                if (result.isSuccess) {
                    stateMachine.updateVideoCodec(captureEngine.activeCodecLabel)
                }
                return result
            }

            override fun onStopRecording(clockSyncStop: ClockSyncObservation?): Result<Unit> =
                captureEngine.stopRecording(clockSyncStop = clockSyncStop)

            override fun onCueAdded(cue: TakeCuePayload) {
                captureEngine.recordCue(cue)
            }

            override fun onTakeIdentityUpdated(identity: TakeIdentityMetadata?) {
                captureEngine.updateTakeIdentity(identity)
            }

            override fun onSelectLens(descriptor: PhoneLensDescriptor): Result<Unit> =
                captureEngine.selectLens(descriptor)

            override fun onSetFormat(resolution: PresetResolution, frameRate: Int): Result<Unit> =
                captureEngine.setFormat(resolution, frameRate)

            override fun onPreviewDemandChanged(demand: PreviewDemand): PreviewApplyResult =
                captureEngine.updatePreviewDemand(demand)

            override fun onConnectedControllersChanged(controllerNames: List<String>) {
                _uiState.update { it.copy(connectedControllers = controllerNames) }
            }

            override fun onStatusChanged(status: PhoneCameraStatus) {
                _uiState.update { it.copy(status = status) }
                NodeSessionService.refreshNotification(
                    appContext,
                    isRecording = status.isRecording,
                    address = "${_uiState.value.localIpAddress ?: "No Wi-Fi"}:${_uiState.value.boundPort}",
                )
            }
        },
        authTokenProvider = { currentPasscode.ifBlank { null } },
    )

    private val _uiState = MutableStateFlow(
        NodeUiState(
            status = stateMachine.currentStatus(),
            localIpAddress = NetworkAddressHelper.findLocalWifiIPv4(),
            passcode = currentPasscode,
        )
    )
    val uiState: StateFlow<NodeUiState> = _uiState.asStateFlow()

    fun ensureStarted() {
        if (!started.compareAndSet(false, true)) return

        scope.launch {
            // Recover any takes interrupted by a prior hard kill asynchronously so camera open
            // and LAN control startup are never delayed.
            scope.launch {
                runCatching { captureEngine.recoverIncompleteTakes() }
            }
            captureEngine.openCamera().onSuccess {
                server.resyncPreviewDemand()
            }.onFailure { err ->
                _uiState.update { it.copy(lastError = err.message) }
            }
            val boundPort = server.start(StageCamProtocol.DEFAULT_PORT)
            val ip = NetworkAddressHelper.findLocalWifiIPv4()
            _uiState.update {
                it.copy(
                    boundPort = boundPort,
                    localIpAddress = ip,
                    status = stateMachine.currentStatus(),
                )
            }
            nsdAdvertiser.startAdvertising(
                serviceName = deviceDisplayName,
                nodeID = nodeID,
                modelName = "${Build.MANUFACTURER} ${Build.MODEL}",
                port = boundPort,
            ) { registeredName, error ->
                _uiState.update { it.copy(nsdServiceName = registeredName, nsdError = error) }
            }
            NodeSessionService.refreshNotification(
                appContext,
                isRecording = stateMachine.currentStatus().isRecording,
                address = "${ip ?: "No Wi-Fi"}:$boundPort",
            )
            runTelemetryRefreshLoop()
        }
    }

    fun attachPreviewSurface(surface: Surface?) {
        // Dispatch off the Main UI thread so SurfaceHolder callbacks never block on Camera2
        // session configuration or openCamera()/stopRecording() latches (prevents ANRs).
        scope.launch {
            captureEngine.attachLocalPreviewSurface(surface)
        }
    }

    fun toggleDimMode() {
        _uiState.update { it.copy(isDimMode = !it.isDimMode) }
    }

    fun updatePasscode(newPasscode: String) {
        currentPasscode = newPasscode.trim()
        prefs.edit().putString("passcode", currentPasscode).apply()
        _uiState.update { it.copy(passcode = currentPasscode) }
    }

    fun startLocalRecording() {
        scope.launch {
            val status = stateMachine.currentStatus()
            val clockSyncStart = stateMachine.currentClockSyncObservation()
            val identity = stateMachine.currentTakeIdentity()
                ?: TakeIdentityMetadata(deviceLabel = deviceDisplayName)
            val outcome = stateMachine.startRecording(requireStopped = false) { takeID ->
                val result = captureEngine.startRecording(
                    takeID = takeID,
                    includeAudio = hasRecordAudioPermission(),
                    clockOffsetMs = clockSyncStart?.offsetMs ?: status.clockOffsetMs,
                    clockUncertaintyMs = clockSyncStart?.uncertaintyMs ?: status.clockUncertaintyMs,
                    clockSyncStart = clockSyncStart,
                    takeIdentity = identity,
                )
                if (result.isSuccess) {
                    stateMachine.updateVideoCodec(captureEngine.activeCodecLabel)
                }
                result
            }
            val latestStatus = stateMachine.currentStatus()
            if (outcome.accepted) {
                server.broadcastStatus(latestStatus)
            }
            _uiState.update {
                it.copy(
                    status = latestStatus,
                    lastError = if (outcome.accepted) null else outcome.message,
                )
            }
            NodeSessionService.refreshNotification(
                appContext,
                isRecording = latestStatus.isRecording,
                address = "${_uiState.value.localIpAddress ?: "No Wi-Fi"}:${_uiState.value.boundPort}",
            )
        }
    }

    fun stopLocalRecording(expectedTakeID: String?) {
        scope.launch {
            val clockSyncStop = stateMachine.currentClockSyncObservation()
            val outcome = stateMachine.stopRecording(expectedTakeID = expectedTakeID) {
                captureEngine.stopRecording(clockSyncStop = clockSyncStop)
            }
            if (outcome.accepted) {
                server.resyncPreviewDemand()
                val latestStatus = stateMachine.currentStatus()
                server.broadcastStatus(latestStatus)
            }
            val latestStatus = stateMachine.currentStatus()
            _uiState.update {
                it.copy(
                    status = latestStatus,
                    lastError = if (outcome.accepted) null else outcome.message,
                )
            }
            NodeSessionService.refreshNotification(
                appContext,
                isRecording = latestStatus.isRecording,
                address = "${_uiState.value.localIpAddress ?: "No Wi-Fi"}:${_uiState.value.boundPort}",
            )
        }
    }

    fun selectLocalLens(lens: PhoneCameraLens) {
        scope.launch {
            val outcome = stateMachine.selectLens(lens) { descriptor ->
                captureEngine.selectLens(descriptor)
            }
            if (outcome.accepted) {
                server.broadcastStatus(outcome.status)
            }
            _uiState.update {
                it.copy(
                    status = outcome.status,
                    lastError = if (outcome.accepted) null else outcome.message,
                )
            }
        }
    }

    fun shutdownIfIdle(): Boolean {
        if (stateMachine.currentStatus().isRecording) return false
        nsdAdvertiser.stopAdvertising()
        server.stop()
        captureEngine.release()
        started.set(false)
        return true
    }

    private fun hasRecordAudioPermission(): Boolean =
        ContextCompat.checkSelfPermission(appContext, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private suspend fun runTelemetryRefreshLoop() {
        while (scope.isActive) {
            val current = stateMachine.currentStatus()
            val sample = telemetryProvider.sample(
                resolution = current.resolution,
                frameRate = current.frameRate.toInt(),
                audioLeftDBFS = latestAudioDb,
            )
            server.updateTelemetry(sample)
            val refreshed = stateMachine.currentStatus()
            val ip = NetworkAddressHelper.findLocalWifiIPv4()
            _uiState.update {
                it.copy(
                    status = refreshed,
                    localIpAddress = ip ?: it.localIpAddress,
                )
            }
            delay(1_000L)
        }
    }
}

/**
 * Foreground service (`camera`, plus `microphone` only when `RECORD_AUDIO` is granted) owning
 * [StageCamNodeRuntime] so active recording and LAN control survive Activity destruction,
 * backgrounding, and controller disconnects.
 */
class NodeSessionService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel(this)
        isServiceRunning.set(true)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val hasCamera = ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        if (!hasCamera) {
            stopSelf()
            return START_NOT_STICKY
        }

        val runtime = runtime(applicationContext)
        val status = runtime.uiState.value.status
        val isRecording = intent?.getBooleanExtra(EXTRA_IS_RECORDING, status.isRecording)
            ?: status.isRecording
        val addressText = intent?.getStringExtra(EXTRA_ADDRESS)
            ?: "${runtime.uiState.value.localIpAddress ?: "No Wi-Fi"}:${runtime.uiState.value.boundPort}"
        val notification = buildNotification(this, isRecording, addressText)

        val fgStarted = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val hasMic = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
                    PackageManager.PERMISSION_GRANTED
                val serviceType = if (hasMic) {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                } else {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
                }
                startForeground(NOTIFICATION_ID, notification, serviceType)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        }.isSuccess

        if (!fgStarted) {
            stopSelf()
            return START_NOT_STICKY
        }

        runtime.ensureStarted()
        // START_NOT_STICKY avoids Android 14/15 background camera-FGS restart crashes if the OS
        // kills the process; crash-safe segmented MP4 files preserve footage up to the last roll.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isServiceRunning.set(false)
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "stagecam_camera_node"
        private const val NOTIFICATION_ID = 47812
        const val EXTRA_IS_RECORDING = "is_recording"
        const val EXTRA_ADDRESS = "address"

        private val isServiceRunning = AtomicBoolean(false)

        @Volatile
        private var runtimeInstance: StageCamNodeRuntime? = null

        fun runtime(context: Context): StageCamNodeRuntime =
            runtimeInstance ?: synchronized(this) {
                runtimeInstance ?: StageCamNodeRuntime(context.applicationContext).also {
                    runtimeInstance = it
                }
            }

        /**
         * Starts the foreground service while the Activity is in the foreground (safe on API 31+).
         */
        fun startFromForeground(context: Context) {
            ensureChannel(context)
            val rt = runtime(context)
            val state = rt.uiState.value
            val intent = Intent(context, NodeSessionService::class.java).apply {
                putExtra(EXTRA_IS_RECORDING, state.status.isRecording)
                putExtra(EXTRA_ADDRESS, "${state.localIpAddress ?: "No Wi-Fi"}:${state.boundPort}")
            }
            ContextCompat.startForegroundService(context, intent)
        }

        /**
         * Updates the ongoing notification via [NotificationManager.notify] without re-invoking
         * `startForegroundService()` from background threads (avoiding Android 12+
         * `ForegroundServiceStartNotAllowedException`).
         */
        fun refreshNotification(context: Context, isRecording: Boolean, address: String) {
            if (!isServiceRunning.get()) return
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            ensureChannel(context)
            manager.notify(NOTIFICATION_ID, buildNotification(context, isRecording, address))
        }

        private fun ensureChannel(context: Context) {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = context.getString(R.string.notification_channel_description)
                setShowBadge(false)
            }
            manager.createNotificationChannel(channel)
        }

        private fun buildNotification(
            context: Context,
            isRecording: Boolean,
            addressText: String,
        ): Notification {
            val title = if (isRecording) "StageCam Node · RECORDING" else "StageCam Node · Standby"
            val body = if (isRecording) {
                "Recording locally (disconnect-safe) · $addressText"
            } else {
                "Advertising _stagecam._tcp · $addressText"
            }
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.presence_video_online)
                .setContentTitle(title)
                .setContentText(body)
                .setOngoing(true)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .build()
        }
    }
}
