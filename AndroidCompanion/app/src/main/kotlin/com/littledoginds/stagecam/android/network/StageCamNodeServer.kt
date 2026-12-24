package com.littledoginds.stagecam.android.network

import com.littledoginds.stagecam.android.camera.PreviewApplyResult
import com.littledoginds.stagecam.android.camera.PreviewDemand
import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.camera.TakeIdentityMetadata
import com.littledoginds.stagecam.android.camera.TelemetrySnapshot
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimate
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.ConstantTimeAuth
import com.littledoginds.stagecam.android.protocol.FrameError
import com.littledoginds.stagecam.android.protocol.IncrementalFrameDecoder
import com.littledoginds.stagecam.android.protocol.PhoneCameraStatus
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.PreviewFrame
import com.littledoginds.stagecam.android.protocol.StageCamCommand
import com.littledoginds.stagecam.android.protocol.StageCamEvent
import com.littledoginds.stagecam.android.protocol.StageCamFrameCodec
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.protocol.WireFrame
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Hardware callbacks invoked by [StageCamNodeServer] when authenticated commands arrive.
 * Pure Kotlin interface so [StageCamNodeServer] can be fully unit-tested on the JVM without Android.
 */
interface NodeHardwareHooks {
    fun onStartRecording(takeID: String): Result<Unit> = Result.success(Unit)
    fun onStartRecording(
        takeID: String,
        clockSyncStart: ClockSyncObservation?,
        takeIdentity: TakeIdentityMetadata?,
    ): Result<Unit> = onStartRecording(takeID)

    fun onStopRecording(): Result<Unit> = Result.success(Unit)
    fun onStopRecording(clockSyncStop: ClockSyncObservation?): Result<Unit> = onStopRecording()

    fun onCueAdded(cue: TakeCuePayload) {}
    fun onTakeIdentityUpdated(identity: TakeIdentityMetadata?) {}

    fun onSelectLens(descriptor: PhoneLensDescriptor): Result<Unit> = Result.success(Unit)
    fun onSetFormat(resolution: PresetResolution, frameRate: Int): Result<Unit> = Result.success(Unit)
    fun onPreviewDemandChanged(demand: PreviewDemand): PreviewApplyResult =
        if (demand.enabled) PreviewApplyResult.ACTIVE else PreviewApplyResult.STOPPED
    fun onConnectedControllersChanged(controllerNames: List<String>) {}
    fun onStatusChanged(status: PhoneCameraStatus) {}
}

/**
 * Bounded per-client outbound wire queue preventing unbounded memory growth on stalled sockets.
 *
 * Priority and eviction guarantees:
 * - Critical control frames (`Welcome`, `Identity`, `CommandReply`, `Pong`, `ErrorEvent`) live in
 *   a lossless FIFO [controlQueue], drain ahead of telemetry and preview, and are NEVER evicted
 *   by periodic telemetry overflow.
 * - Periodic telemetry frames (`Status`) live in a bounded [telemetryQueue] of at most
 *   [maxTelemetryQueueDepth] entries; when full, the oldest stale telemetry snapshot is dropped.
 * - Preview frames occupy a single-slot drop-if-busy buffer.
 * - At most one drain task is scheduled on [writeExecutor] at any time.
 */
internal class ClientOutboundQueue(
    maxTelemetryQueueDepth: Int = DEFAULT_MAX_TELEMETRY_QUEUE_DEPTH,
    maxControlQueueDepth: Int = DEFAULT_MAX_CONTROL_QUEUE_DEPTH,
    private val writeExecutor: ExecutorService,
    private val writeFrame: (ByteArray) -> Boolean,
    private val canSendPreview: () -> Boolean = { true },
    private val onWriteFailed: () -> Unit = {},
) {
    companion object {
        const val DEFAULT_MAX_TELEMETRY_QUEUE_DEPTH = 4
        const val DEFAULT_MAX_CONTROL_QUEUE_DEPTH = 64
    }

    private data class QueuedTelemetry(
        val bytes: ByteArray,
        val revision: Long,
    )

    private val telemetryLimit = maxTelemetryQueueDepth.coerceAtLeast(1)
    private val controlLimit = maxControlQueueDepth.coerceAtLeast(1)
    private val queueLock = Any()
    private val controlQueue = ArrayDeque<ByteArray>()
    private val telemetryQueue = ArrayDeque<QueuedTelemetry>()
    private var highestControlStatusRevision: Long = -1L
    private var pendingPreview: ByteArray? = null
    private var previewWriteInFlight = false
    private var drainScheduled = false
    @Volatile private var closed = false
    private val droppedTelemetry = AtomicLong(0L)
    private val droppedPreview = AtomicLong(0L)

    val droppedTelemetryCount: Long
        get() = droppedTelemetry.get()

    val droppedPreviewCount: Long
        get() = droppedPreview.get()

    val pendingTelemetryCount: Int
        get() = synchronized(queueLock) { telemetryQueue.size }

    val pendingControlCount: Int
        get() = synchronized(queueLock) { controlQueue.size }

    val isClosed: Boolean
        get() = closed

    /**
     * Enqueues a critical control frame (`Welcome`, `Identity`, `CommandReply`, `Pong`, `ErrorEvent`).
     * When [statusRevision] is provided (e.g. a reply carrying a status snapshot at that revision),
     * ONLY older queued telemetry snapshots (`revision <= statusRevision`) are discarded while any
     * newer telemetry (`revision > statusRevision`) is preserved. If a stalled client exceeds
     * [maxControlQueueDepth], the client is closed to prevent unbounded memory growth without ever
     * affecting active recording.
     */
    fun enqueueControl(bytes: ByteArray, statusRevision: Long? = null) {
        var shouldSchedule = false
        var overflowed = false
        synchronized(queueLock) {
            if (closed) return
            if (controlQueue.size >= controlLimit) {
                closed = true
                controlQueue.clear()
                telemetryQueue.clear()
                pendingPreview = null
                drainScheduled = false
                overflowed = true
            } else {
                if (statusRevision != null) {
                    if (statusRevision > highestControlStatusRevision) {
                        highestControlStatusRevision = statusRevision
                    }
                    if (telemetryQueue.isNotEmpty()) {
                        val before = telemetryQueue.size
                        telemetryQueue.removeAll { it.revision <= statusRevision }
                        val removed = before - telemetryQueue.size
                        if (removed > 0) {
                            droppedTelemetry.addAndGet(removed.toLong())
                        }
                    }
                }
                controlQueue.addLast(bytes)
                if (!drainScheduled) {
                    drainScheduled = true
                    shouldSchedule = true
                }
            }
        }
        if (overflowed) {
            onWriteFailed()
            return
        }
        if (shouldSchedule) scheduleDrain()
    }

    fun enqueueTelemetry(bytes: ByteArray, revision: Long = Long.MAX_VALUE) {
        var shouldSchedule = false
        synchronized(queueLock) {
            if (closed) return
            if (revision <= highestControlStatusRevision) {
                droppedTelemetry.incrementAndGet()
                return
            }
            while (telemetryQueue.size >= telemetryLimit) {
                telemetryQueue.removeFirst()
                droppedTelemetry.incrementAndGet()
            }
            telemetryQueue.addLast(QueuedTelemetry(bytes = bytes, revision = revision))
            if (!drainScheduled) {
                drainScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) scheduleDrain()
    }

    fun enqueuePreview(bytes: ByteArray) {
        var shouldSchedule = false
        synchronized(queueLock) {
            if (closed) return
            if (!canSendPreview()) {
                pendingPreview = null
                droppedPreview.incrementAndGet()
                return
            }
            // Drop whenever a previous preview frame is queued OR actively in flight so a
            // stalled socket never accumulates stale images behind an in-progress write.
            if (previewWriteInFlight || pendingPreview != null) {
                droppedPreview.incrementAndGet()
                return
            }
            pendingPreview = bytes
            if (!drainScheduled) {
                drainScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) scheduleDrain()
    }

    fun clearPendingPreview() {
        synchronized(queueLock) {
            if (pendingPreview != null) {
                pendingPreview = null
                droppedPreview.incrementAndGet()
            }
        }
    }

    fun close() {
        synchronized(queueLock) {
            closed = true
            controlQueue.clear()
            telemetryQueue.clear()
            pendingPreview = null
            drainScheduled = false
        }
    }

    private fun scheduleDrain() {
        if (closed || writeExecutor.isShutdown) {
            synchronized(queueLock) { drainScheduled = false }
            return
        }
        runCatching {
            writeExecutor.execute { drainLoop() }
        }.onFailure {
            synchronized(queueLock) { drainScheduled = false }
        }
    }

    private fun drainLoop() {
        while (!closed) {
            var isPreviewFrame = false
            val next: ByteArray? = synchronized(queueLock) {
                if (closed) {
                    drainScheduled = false
                    return@synchronized null
                }
                controlQueue.removeFirstOrNull()
                    ?: telemetryQueue.removeFirstOrNull()?.bytes
                    ?: run {
                        val candidate = pendingPreview
                        pendingPreview = null
                        if (candidate != null && canSendPreview()) {
                            previewWriteInFlight = true
                            isPreviewFrame = true
                            candidate
                        } else {
                            if (candidate != null) {
                                droppedPreview.incrementAndGet()
                            }
                            drainScheduled = false
                            null
                        }
                    }
            }
            if (next == null) return
            val ok = try {
                runCatching { writeFrame(next) }.getOrDefault(false)
            } finally {
                if (isPreviewFrame) {
                    synchronized(queueLock) { previewWriteInFlight = false }
                }
            }
            if (!ok) {
                close()
                onWriteFailed()
                return
            }
        }
    }
}

/**
 * Local-LAN TCP server speaking the exact StageCam Camera Node protocol (`STCM` v1 framing).
 *
 * Hard safety guarantees:
 * - Client disconnects or [stop] NEVER stop an active recording on the Android node.
 * - `startRecording` and `stopRecording` are strictly separate idempotent commands.
 * - `ping` replies carry `nodeReceiveTimestampMs` (`t2`) and `nodeTransmitTimestampMs` (`t3`)
 *   for NTP / RecSync-android LAN clock offset alignment.
 * - Outbound control frames are strictly FIFO-ordered per client; preview frames drop per-client
 *   whenever a previous preview send is still in flight.
 */
class StageCamNodeServer(
    private val stateMachine: RecordingSafetyStateMachine,
    private val hooks: NodeHardwareHooks = object : NodeHardwareHooks {},
    private val authTokenProvider: () -> String? = { null },
    private val telemetryIntervalMs: Long = 1000L,
    private val wallClockMs: () -> Long = { System.currentTimeMillis() },
) {
    private class ClientSession(
        val id: String,
        val socket: Socket,
        isPreviewAllowed: () -> Boolean,
        maxTelemetryQueueDepth: Int = ClientOutboundQueue.DEFAULT_MAX_TELEMETRY_QUEUE_DEPTH,
    ) {
        val decoder = IncrementalFrameDecoder()
        val writeLock = Any()
        val writeExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "stagecam-client-tx-${id.take(6)}").apply { isDaemon = true }
        }
        @Volatile var isAuthenticated: Boolean = false
        @Volatile var controllerName: String? = null
        @Volatile var wantsPreview: Boolean = false
        @Volatile var isClosed: Boolean = false
        val outboundQueue = ClientOutboundQueue(
            maxTelemetryQueueDepth = maxTelemetryQueueDepth,
            writeExecutor = writeExecutor,
            writeFrame = ::writeBytesSync,
            canSendPreview = { !isClosed && isAuthenticated && wantsPreview && isPreviewAllowed() },
            onWriteFailed = ::closeQuietly,
        )

        fun writeBytesSync(bytes: ByteArray): Boolean {
            if (isClosed || socket.isClosed) return false
            return synchronized(writeLock) {
                if (isClosed || socket.isClosed) return@synchronized false
                try {
                    val out = socket.getOutputStream()
                    out.write(bytes)
                    out.flush()
                    true
                } catch (_: IOException) {
                    closeQuietly()
                    false
                }
            }
        }

        fun enqueueControlWrite(bytes: ByteArray, statusRevision: Long? = null) {
            if (isClosed || writeExecutor.isShutdown) return
            outboundQueue.enqueueControl(bytes, statusRevision = statusRevision)
        }

        fun enqueueTelemetryWrite(bytes: ByteArray, revision: Long) {
            if (isClosed || writeExecutor.isShutdown) return
            outboundQueue.enqueueTelemetry(bytes, revision = revision)
        }

        fun enqueuePreviewWrite(bytes: ByteArray) {
            if (isClosed || writeExecutor.isShutdown) return
            outboundQueue.enqueuePreview(bytes)
        }

        fun clearPendingPreview() {
            outboundQueue.clearPendingPreview()
        }

        fun closeQuietly() {
            isClosed = true
            outboundQueue.close()
            runCatching { socket.close() }
            runCatching { writeExecutor.shutdownNow() }
        }
    }

    private val running = AtomicBoolean(false)
    private val clients = ConcurrentHashMap<String, ClientSession>()
    private val previewSyncLock = Any()
    private var lastAppliedPreviewDemand: PreviewDemand? = null
    private var lastAppliedPreviewResult: PreviewApplyResult = PreviewApplyResult.STOPPED
    private var serverSocket: ServerSocket? = null

    init {
        stateMachine.setRequireHardwarePreviewConfirmation(true)
    }
    private var acceptExecutor: ExecutorService? = null
    private var clientExecutor: ExecutorService? = null
    private var telemetryScheduler: ScheduledExecutorService? = null
    private var telemetryFuture: ScheduledFuture<*>? = null

    @Volatile
    var listeningPort: Int = StageCamProtocol.DEFAULT_PORT
        private set

    val isRunning: Boolean
        get() = running.get()

    fun connectedControllerNames(): List<String> =
        clients.values
            .filter { it.isAuthenticated && !it.isClosed }
            .mapNotNull { it.controllerName }
            .sorted()

    /**
     * Binds TCP listener on [preferredPort] (falling back to an OS-assigned ephemeral port if busy).
     * Pass `preferredPort = 0` in tests to bind an ephemeral loopback port immediately.
     */
    fun start(preferredPort: Int = StageCamProtocol.DEFAULT_PORT): Int {
        stop()

        val boundSocket = bindSocket(preferredPort)
        serverSocket = boundSocket
        listeningPort = boundSocket.localPort
        stateMachine.updateServerPort(listeningPort)

        acceptExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "stagecam-tcp-accept").apply { isDaemon = true }
        }
        clientExecutor = Executors.newCachedThreadPool { r ->
            Thread(r, "stagecam-tcp-client").apply { isDaemon = true }
        }
        running.set(true)

        acceptExecutor?.execute { acceptLoop(boundSocket) }

        if (telemetryIntervalMs > 0L) {
            val scheduler = Executors.newSingleThreadScheduledExecutor { r ->
                Thread(r, "stagecam-telemetry-push").apply { isDaemon = true }
            }
            telemetryScheduler = scheduler
            telemetryFuture = scheduler.scheduleAtFixedRate(
                {
                    if (running.get() && clients.values.any { it.isAuthenticated && !it.isClosed }) {
                        broadcastStatus()
                    }
                },
                telemetryIntervalMs,
                telemetryIntervalMs,
                TimeUnit.MILLISECONDS,
            )
        }

        return listeningPort
    }

    /**
     * Stops listening and closes active controller sockets WITHOUT EVER stopping an active recording.
     */
    fun stop() {
        running.set(false)
        telemetryFuture?.cancel(false)
        telemetryFuture = null
        telemetryScheduler?.shutdownNow()
        telemetryScheduler = null

        runCatching { serverSocket?.close() }
        serverSocket = null

        val active = clients.values.toList()
        clients.clear()
        active.forEach { it.closeQuietly() }

        acceptExecutor?.shutdownNow()
        acceptExecutor = null
        clientExecutor?.shutdownNow()
        clientExecutor = null

        stateMachine.onAllControllersDisconnected()
        syncCurrentPreviewDemandToHardware(force = true)
        hooks.onConnectedControllersChanged(emptyList())
    }

    /**
     * Applies fresh device telemetry (battery, storage, thermal, audio) to [stateMachine],
     * propagates thermal-driven preview demand transitions (e.g., CRITICAL halt / cool-down
     * restore) to hardware without ever stopping active recording, and notifies controllers if
     * preview streaming state changed.
     */
    fun updateTelemetry(snapshot: TelemetrySnapshot): PreviewDemand {
        val beforeStreaming = stateMachine.isPreviewStreamingNow()
        val demand = stateMachine.updateTelemetry(snapshot)
        syncCurrentPreviewDemandToHardware(force = false)
        val versioned = stateMachine.currentVersionedStatus()
        if (versioned.status.isPreviewStreaming != beforeStreaming) {
            hooks.onStatusChanged(versioned.status)
            broadcastStatus(versioned.status, versioned.revision)
        }
        return demand
    }

    /**
     * Re-applies current preview demand to hardware (for example after a recording stops or
     * Camera2 finishes opening/recovering).
     */
    fun resyncPreviewDemand(): PreviewApplyResult {
        val beforeStreaming = stateMachine.isPreviewStreamingNow()
        val result = syncCurrentPreviewDemandToHardware(force = true).second
        val versioned = stateMachine.currentVersionedStatus()
        if (versioned.status.isPreviewStreaming != beforeStreaming) {
            hooks.onStatusChanged(versioned.status)
            broadcastStatus(versioned.status, versioned.revision)
        }
        return result
    }

    /**
     * Invalidates cached preview hardware state when Camera2 disconnects or loses its capture
     * session so status never falsely reports live streaming and subsequent telemetry retries recovery.
     */
    fun onCaptureSessionLost() {
        val beforeStreaming = stateMachine.isPreviewStreamingNow()
        synchronized(previewSyncLock) {
            lastAppliedPreviewDemand = null
            lastAppliedPreviewResult = PreviewApplyResult.UNAVAILABLE
            stateMachine.applyPreviewHardwareResult(PreviewApplyResult.UNAVAILABLE)
            clearAllPendingPreviewFrames()
        }
        val versioned = stateMachine.currentVersionedStatus()
        if (versioned.status.isPreviewStreaming != beforeStreaming) {
            hooks.onStatusChanged(versioned.status)
            broadcastStatus(versioned.status, versioned.revision)
        }
    }

    fun broadcastStatus(
        status: PhoneCameraStatus? = null,
        revision: Long? = null,
    ) {
        val resolvedStatus: PhoneCameraStatus
        val resolvedRevision: Long
        if (status == null || revision == null) {
            val snap = stateMachine.currentVersionedStatus()
            resolvedStatus = status ?: snap.status
            resolvedRevision = revision ?: snap.revision
        } else {
            resolvedStatus = status
            resolvedRevision = revision
        }
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(StageCamEvent.Status(resolvedStatus)) }
            .getOrNull() ?: return
        for (client in clients.values) {
            if (client.isAuthenticated && !client.isClosed) {
                client.enqueueTelemetryWrite(bytes, revision = resolvedRevision)
            }
        }
    }

    /**
     * Pushes a low-bitrate binary preview frame to authenticated clients that requested preview,
     * dropping frames per-client if a previous preview write is still in flight or while preview
     * is paused (e.g., critical thermal pressure).
     */
    fun broadcastPreviewFrame(frame: PreviewFrame) {
        if (!stateMachine.isPreviewStreamingNow()) return
        val targets = clients.values.filter { it.isAuthenticated && it.wantsPreview && !it.isClosed }
        if (targets.isEmpty()) return
        val bytes = runCatching { StageCamFrameCodec.encodePreview(frame) }.getOrNull() ?: return
        for (client in targets) {
            client.enqueuePreviewWrite(bytes)
        }
    }

    /**
     * Serializes reading the latest preview demand from [stateMachine] with applying it to
     * hardware so concurrent StartPreview and CRITICAL thermal transitions can never apply a
     * stale enabled demand after thermal shutdown.
     */
    private fun syncCurrentPreviewDemandToHardware(
        force: Boolean = false,
    ): Pair<PreviewDemand, PreviewApplyResult> = synchronized(previewSyncLock) {
        val demand = stateMachine.currentPreviewDemand()
        // Never skip retrying when the last attempt failed with UNAVAILABLE so camera recovery
        // automatically restores preview streaming on the next telemetry or resync cycle.
        if (!force && demand == lastAppliedPreviewDemand && lastAppliedPreviewResult != PreviewApplyResult.UNAVAILABLE) {
            return@synchronized demand to lastAppliedPreviewResult
        }
        val result = hooks.onPreviewDemandChanged(demand)
        lastAppliedPreviewDemand = demand
        lastAppliedPreviewResult = result
        stateMachine.applyPreviewHardwareResult(result)
        if (!demand.enabled || result != PreviewApplyResult.ACTIVE) {
            clearAllPendingPreviewFrames()
        }
        demand to result
    }

    private fun clearAllPendingPreviewFrames() {
        for (client in clients.values) {
            client.clearPendingPreview()
        }
    }

    private fun bindSocket(preferredPort: Int): ServerSocket {
        if (preferredPort > 0) {
            try {
                return ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(preferredPort))
                }
            } catch (_: IOException) {
                // Fall back to an ephemeral port if preferredPort is occupied.
            }
        }
        return ServerSocket().apply {
            reuseAddress = true
            bind(InetSocketAddress(0))
        }
    }

    private fun acceptLoop(listener: ServerSocket) {
        while (running.get() && !listener.isClosed) {
            val socket = try {
                listener.accept()
            } catch (_: SocketException) {
                break
            } catch (_: IOException) {
                if (!running.get()) break else continue
            }

            runCatching {
                socket.tcpNoDelay = true
                socket.keepAlive = true
            }
            val session = ClientSession(
                id = UUID.randomUUID().toString(),
                socket = socket,
                isPreviewAllowed = stateMachine::isPreviewStreamingNow,
            )
            clients[session.id] = session
            val exec = clientExecutor
            if (exec == null || exec.isShutdown) {
                disconnectClient(session)
                break
            }
            runCatching {
                exec.execute { readLoop(session) }
            }.onFailure {
                disconnectClient(session)
            }
        }
    }

    private fun readLoop(client: ClientSession) {
        val readBuffer = ByteArray(16_384)
        try {
            val input = client.socket.getInputStream()
            while (running.get() && !client.isClosed) {
                val read = input.read(readBuffer)
                if (read < 0) break
                if (read == 0) continue

                val receiveMs = wallClockMs()
                val frames = try {
                    client.decoder.append(readBuffer, 0, read)
                } catch (e: FrameError) {
                    sendEventImmediate(
                        client,
                        StageCamEvent.ErrorEvent(
                            code = "framing_error",
                            message = e.message ?: "Invalid frame header.",
                        ),
                    )
                    break
                }

                for (frame in frames) {
                    if (frame !is WireFrame.ControlJson) continue
                    val command = try {
                        StageCamFrameCodec.decodeCommand(frame.payload)
                    } catch (e: Exception) {
                        sendEventOrdered(
                            client,
                            StageCamEvent.ErrorEvent(
                                code = "decode_error",
                                message = e.message ?: "Invalid JSON control payload.",
                            ),
                        )
                        continue
                    }
                    val keepOpen = handleCommand(client, command, receiveMs)
                    if (!keepOpen) return
                }
            }
        } catch (_: IOException) {
            // Unexpected socket close — NEVER stops active recording.
        } finally {
            disconnectClient(client)
        }
    }

    private fun handleCommand(
        client: ClientSession,
        command: StageCamCommand,
        receiveMs: Long,
    ): Boolean {
        when (command) {
            is StageCamCommand.ProbeIdentity -> {
                val status = stateMachine.currentStatus()
                sendEventOrdered(
                    client,
                    StageCamEvent.Identity(
                        requestID = command.requestID,
                        nodeID = status.nodeID,
                        deviceName = status.deviceName,
                        protocolVersion = StageCamProtocol.PROTOCOL_VERSION.toInt(),
                    ),
                )
                return true
            }

            is StageCamCommand.Hello -> {
                if (command.protocolVersion != StageCamProtocol.PROTOCOL_VERSION.toInt()) {
                    sendEventImmediate(
                        client,
                        StageCamEvent.ErrorEvent(
                            code = "unsupported_version",
                            message = "Unsupported protocol version ${command.protocolVersion}.",
                        ),
                    )
                    return false
                }
                if (!ConstantTimeAuth.tokensMatch(authTokenProvider(), command.authToken)) {
                    sendEventImmediate(
                        client,
                        StageCamEvent.ErrorEvent(
                            code = "unauthorized",
                            message = "Passcode rejected by Android camera node.",
                        ),
                    )
                    return false
                }
                client.isAuthenticated = true
                client.controllerName = command.controllerName.ifBlank {
                    client.socket.remoteSocketAddress?.toString() ?: "Controller"
                }
                hooks.onConnectedControllersChanged(connectedControllerNames())
                val welcomeSnap = stateMachine.currentVersionedStatus()
                sendEventOrdered(
                    client,
                    StageCamEvent.Welcome(
                        protocolVersion = StageCamProtocol.PROTOCOL_VERSION.toInt(),
                        status = welcomeSnap.status,
                    ),
                    statusRevision = welcomeSnap.revision,
                )
                return true
            }

            is StageCamCommand.Ping -> {
                if (!client.isAuthenticated) {
                    sendEventOrdered(
                        client,
                        StageCamEvent.ErrorEvent(
                            code = "unauthenticated",
                            message = "Send hello before ping.",
                        ),
                    )
                    return true
                }
                val transmitMs = wallClockMs()
                // Production LAN clock-sync wiring: adopt verified controller-pushed RTT/offset
                // if attached to ping, or record a conservative unverified one-way estimate ONLY
                // when no verified estimate exists yet.
                if (command.lastOffsetMs != null && command.lastUncertaintyMs != null) {
                    ClockSyncEstimate.validated(
                        source = command.clockSyncSource ?: ClockSyncEstimate.SOURCE_LAN_NTP,
                        offsetMs = command.lastOffsetMs,
                        uncertaintyMs = command.lastUncertaintyMs,
                        observedAtUtcMs = receiveMs,
                        roundTripMs = command.lastRoundTripMs,
                    )?.let { stateMachine.updateClockSyncEstimate(it) }
                } else if (command.timestampMs > 0L) {
                    val oneWayOffsetMs = (receiveMs - command.timestampMs).toDouble()
                    ClockSyncEstimate.validated(
                        source = ClockSyncEstimate.SOURCE_ONE_WAY_ESTIMATE,
                        offsetMs = oneWayOffsetMs,
                        uncertaintyMs = 150.0,
                        observedAtUtcMs = receiveMs,
                        roundTripMs = 300L,
                    )?.let { stateMachine.updateClockSyncEstimateIfUnverified(it) }
                }
                sendEventOrdered(
                    client,
                    com.littledoginds.stagecam.android.protocol.ClockSyncEstimator.buildPong(
                        clientTimestampMs = command.timestampMs,
                        nodeReceiveTimestampMs = receiveMs,
                        nodeTransmitTimestampMs = transmitMs,
                    ),
                )
                return true
            }

            is StageCamCommand.SyncClock -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val validated = ClockSyncEstimate.validated(
                    source = command.source,
                    offsetMs = command.offsetMs,
                    uncertaintyMs = command.uncertaintyMs,
                    observedAtUtcMs = command.observedAtUtcMs ?: receiveMs,
                    roundTripMs = command.roundTripMs,
                    sampleCount = command.sampleCount,
                )
                if (validated == null) {
                    val snap = stateMachine.currentVersionedStatus()
                    sendEventOrdered(
                        client,
                        StageCamEvent.CommandReply(
                            requestID = command.requestID,
                            command = command.commandName,
                            accepted = false,
                            errorCode = "invalid_clock_sync",
                            message = "Clock offset and uncertainty must be finite non-negative numbers.",
                            status = snap.status,
                        ),
                        statusRevision = snap.revision,
                    )
                    return true
                }
                stateMachine.updateClockSyncEstimate(validated)
                val snap = stateMachine.currentVersionedStatus()
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = snap.status,
                    ),
                    statusRevision = snap.revision,
                )
                hooks.onStatusChanged(snap.status)
                return true
            }

            is StageCamCommand.AddCue -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val outcome = stateMachine.recordCue(command.cue)
                if (outcome.accepted) {
                    runCatching { hooks.onCueAdded(command.cue) }
                }
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = outcome.accepted,
                        errorCode = outcome.errorCode,
                        message = outcome.message,
                        status = outcome.status,
                    ),
                    statusRevision = outcome.statusRevision,
                )
                return true
            }

            is StageCamCommand.UpdateTakeMetadata -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val updatedIdentity = stateMachine.updateTakeIdentity(command.takeIdentity)
                runCatching { hooks.onTakeIdentityUpdated(updatedIdentity) }
                val snap = stateMachine.currentVersionedStatus()
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = snap.status,
                    ),
                    statusRevision = snap.revision,
                )
                return true
            }

            is StageCamCommand.IdentifyStatus -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val snap = stateMachine.currentVersionedStatus()
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = snap.status,
                    ),
                    statusRevision = snap.revision,
                )
                return true
            }

            is StageCamCommand.StartRecording -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                applyInboundClockSync(
                    clockOffsetMs = command.clockOffsetMs,
                    clockUncertaintyMs = command.clockUncertaintyMs,
                    clockSyncSource = command.clockSyncSource,
                    controllerTimestampMs = command.controllerTimestampMs,
                    receiveMs = receiveMs,
                )
                val startClockObs = stateMachine.currentClockSyncObservation(nowUtcMs = receiveMs)
                val takeIdentity = if (command.takeIdentity != null) {
                    stateMachine.updateTakeIdentity(command.takeIdentity)
                } else {
                    stateMachine.currentTakeIdentity()
                }
                val outcome = stateMachine.startRecording(
                    requireStopped = command.requireStopped,
                    startHardware = { takeID ->
                        hooks.onStartRecording(takeID, startClockObs, takeIdentity)
                    },
                )
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = outcome.accepted,
                        errorCode = outcome.errorCode,
                        message = outcome.message,
                        status = outcome.status,
                    ),
                    statusRevision = outcome.statusRevision,
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status, outcome.statusRevision)
                }
                return true
            }

            is StageCamCommand.StopRecording -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                applyInboundClockSync(
                    clockOffsetMs = command.clockOffsetMs,
                    clockUncertaintyMs = command.clockUncertaintyMs,
                    clockSyncSource = command.clockSyncSource,
                    controllerTimestampMs = command.controllerTimestampMs,
                    receiveMs = receiveMs,
                )
                val stopClockObs = stateMachine.currentClockSyncObservation(nowUtcMs = receiveMs)
                val outcome = stateMachine.stopRecording(
                    expectedTakeID = command.expectedTakeID,
                    stopHardware = { hooks.onStopRecording(stopClockObs) },
                )
                // Always transmit the Stop reply immediately BEFORE attempting any deferred preview
                // Camera2 session rebuild so a slow preview configuration can never cause Stop to time out.
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = outcome.accepted,
                        errorCode = outcome.errorCode,
                        message = outcome.message,
                        status = outcome.status,
                    ),
                    statusRevision = outcome.statusRevision,
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status, outcome.statusRevision)
                    if (stateMachine.currentPreviewDemand().enabled) {
                        resyncPreviewDemand()
                    }
                }
                return true
            }

            is StageCamCommand.SelectLens -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val outcome = stateMachine.selectLens(
                    lens = command.lens,
                    applyHardwareLens = hooks::onSelectLens,
                )
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = outcome.accepted,
                        errorCode = outcome.errorCode,
                        message = outcome.message,
                        status = outcome.status,
                    ),
                    statusRevision = outcome.statusRevision,
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status, outcome.statusRevision)
                    if (stateMachine.currentPreviewDemand().enabled) {
                        resyncPreviewDemand()
                    }
                }
                return true
            }

            is StageCamCommand.SetFormat -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val outcome = stateMachine.setFormat(
                    newResolution = command.resolution,
                    newFrameRate = command.frameRate,
                    applyHardwareFormat = hooks::onSetFormat,
                )
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = outcome.accepted,
                        errorCode = outcome.errorCode,
                        message = outcome.message,
                        status = outcome.status,
                    ),
                    statusRevision = outcome.statusRevision,
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status, outcome.statusRevision)
                    if (stateMachine.currentPreviewDemand().enabled) {
                        resyncPreviewDemand()
                    }
                }
                return true
            }

            is StageCamCommand.StartPreview -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                client.wantsPreview = true
                stateMachine.setClientPreview(
                    clientId = client.id,
                    enabled = true,
                    maxFPS = command.maxFPS,
                    maxWidth = command.maxWidth,
                    jpegQuality = command.jpegQuality,
                )
                val (effectiveDemand, applyResult) = syncCurrentPreviewDemandToHardware(force = true)
                val snap = stateMachine.currentVersionedStatus()
                val updated = snap.status
                hooks.onStatusChanged(updated)
                val reply = if (!effectiveDemand.enabled) {
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = false,
                        errorCode = "thermal_critical",
                        message = "Preview paused due to critical device thermal state.",
                        status = updated,
                    )
                } else {
                    when (applyResult) {
                        PreviewApplyResult.ACTIVE -> StageCamEvent.CommandReply(
                            requestID = command.requestID,
                            command = command.commandName,
                            accepted = true,
                            status = updated,
                        )
                        PreviewApplyResult.DEFERRED_WHILE_RECORDING -> StageCamEvent.CommandReply(
                            requestID = command.requestID,
                            command = command.commandName,
                            accepted = false,
                            errorCode = "preview_deferred",
                            message = "Preview cannot start mid-recording without interrupting capture; preview will resume when recording stops.",
                            status = updated,
                        )
                        PreviewApplyResult.UNAVAILABLE,
                        PreviewApplyResult.STOPPED -> StageCamEvent.CommandReply(
                            requestID = command.requestID,
                            command = command.commandName,
                            accepted = false,
                            errorCode = "preview_unavailable",
                            message = "Camera preview output is currently unavailable.",
                            status = updated,
                        )
                    }
                }
                sendEventOrdered(client, reply, statusRevision = snap.revision)
                return true
            }

            is StageCamCommand.StopPreview -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                client.wantsPreview = false
                client.clearPendingPreview()
                stateMachine.setClientPreview(clientId = client.id, enabled = false)
                syncCurrentPreviewDemandToHardware(force = true)
                val snap = stateMachine.currentVersionedStatus()
                val updated = snap.status
                hooks.onStatusChanged(updated)
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = updated,
                    ),
                    statusRevision = snap.revision,
                )
                return true
            }
        }
    }

    private fun applyInboundClockSync(
        clockOffsetMs: Double?,
        clockUncertaintyMs: Double?,
        clockSyncSource: String?,
        controllerTimestampMs: Long?,
        receiveMs: Long,
    ) {
        if (clockOffsetMs != null && clockUncertaintyMs != null) {
            ClockSyncEstimate.validated(
                source = clockSyncSource ?: ClockSyncEstimate.SOURCE_LAN_NTP,
                offsetMs = clockOffsetMs,
                uncertaintyMs = clockUncertaintyMs,
                observedAtUtcMs = receiveMs,
            )?.let { stateMachine.updateClockSyncEstimate(it) }
        } else if (controllerTimestampMs != null && controllerTimestampMs > 0L) {
            ClockSyncEstimate.validated(
                source = ClockSyncEstimate.SOURCE_ONE_WAY_ESTIMATE,
                offsetMs = (receiveMs - controllerTimestampMs).toDouble(),
                uncertaintyMs = 150.0,
                observedAtUtcMs = receiveMs,
                roundTripMs = 300L,
            )?.let { stateMachine.updateClockSyncEstimateIfUnverified(it) }
        }
    }

    private fun requireAuthenticated(client: ClientSession, requestID: String, command: String): Boolean {
        if (client.isAuthenticated) return true
        sendEventOrdered(
            client,
            StageCamEvent.CommandReply(
                requestID = requestID,
                command = command,
                accepted = false,
                errorCode = "unauthenticated",
                message = "Authenticate with hello before sending commands.",
                status = null,
            ),
        )
        return false
    }

    private fun sendEventOrdered(
        client: ClientSession,
        event: StageCamEvent,
        statusRevision: Long? = null,
    ) {
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(event) }.getOrNull() ?: return
        client.enqueueControlWrite(bytes, statusRevision = statusRevision)
    }

    private fun sendEventImmediate(client: ClientSession, event: StageCamEvent) {
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(event) }.getOrNull() ?: return
        client.writeBytesSync(bytes)
    }

    private fun disconnectClient(client: ClientSession) {
        clients.remove(client.id)
        client.closeQuietly()
        // HARD SAFETY RULE: Disconnecting a controller NEVER stops an active recording.
        stateMachine.onControllerDisconnected(client.id)
        syncCurrentPreviewDemandToHardware(force = true)
        hooks.onConnectedControllersChanged(connectedControllerNames())
    }
}
