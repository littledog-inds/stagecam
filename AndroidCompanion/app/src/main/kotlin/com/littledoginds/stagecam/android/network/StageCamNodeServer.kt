package com.littledoginds.stagecam.android.network

import com.littledoginds.stagecam.android.camera.PreviewDemand
import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimator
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

/**
 * Hardware callbacks invoked by [StageCamNodeServer] when authenticated commands arrive.
 * Pure Kotlin interface so [StageCamNodeServer] can be fully unit-tested on the JVM without Android.
 */
interface NodeHardwareHooks {
    fun onStartRecording(takeID: String): Result<Unit> = Result.success(Unit)
    fun onStopRecording(): Result<Unit> = Result.success(Unit)
    fun onSelectLens(descriptor: PhoneLensDescriptor): Result<Unit> = Result.success(Unit)
    fun onSetFormat(resolution: PresetResolution, frameRate: Int): Result<Unit> = Result.success(Unit)
    fun onPreviewDemandChanged(demand: PreviewDemand) {}
    fun onConnectedControllersChanged(controllerNames: List<String>) {}
    fun onStatusChanged(status: PhoneCameraStatus) {}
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
    ) {
        val decoder = IncrementalFrameDecoder()
        val writeLock = Any()
        val isSendingPreview = AtomicBoolean(false)
        val writeExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "stagecam-client-tx-${id.take(6)}").apply { isDaemon = true }
        }
        @Volatile var isAuthenticated: Boolean = false
        @Volatile var controllerName: String? = null
        @Volatile var wantsPreview: Boolean = false
        @Volatile var isClosed: Boolean = false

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

        fun enqueueControlWrite(bytes: ByteArray) {
            if (isClosed || writeExecutor.isShutdown) return
            runCatching {
                writeExecutor.execute { writeBytesSync(bytes) }
            }
        }

        fun enqueuePreviewWrite(bytes: ByteArray) {
            if (isClosed || writeExecutor.isShutdown) return
            if (!isSendingPreview.compareAndSet(false, true)) return
            runCatching {
                writeExecutor.execute {
                    try {
                        writeBytesSync(bytes)
                    } finally {
                        isSendingPreview.set(false)
                    }
                }
            }.onFailure {
                isSendingPreview.set(false)
            }
        }

        fun closeQuietly() {
            isClosed = true
            runCatching { socket.close() }
            runCatching { writeExecutor.shutdownNow() }
        }
    }

    private val running = AtomicBoolean(false)
    private val clients = ConcurrentHashMap<String, ClientSession>()
    private var serverSocket: ServerSocket? = null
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

        val demand = stateMachine.onAllControllersDisconnected()
        hooks.onPreviewDemandChanged(demand)
        hooks.onConnectedControllersChanged(emptyList())
    }

    fun broadcastStatus(status: PhoneCameraStatus = stateMachine.currentStatus()) {
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(StageCamEvent.Status(status)) }
            .getOrNull() ?: return
        for (client in clients.values) {
            if (client.isAuthenticated && !client.isClosed) {
                client.enqueueControlWrite(bytes)
            }
        }
    }

    /**
     * Pushes a low-bitrate binary preview frame to authenticated clients that requested preview,
     * dropping frames per-client if a previous preview write is still in flight.
     */
    fun broadcastPreviewFrame(frame: PreviewFrame) {
        val targets = clients.values.filter { it.isAuthenticated && it.wantsPreview && !it.isClosed }
        if (targets.isEmpty()) return
        val bytes = runCatching { StageCamFrameCodec.encodePreview(frame) }.getOrNull() ?: return
        for (client in targets) {
            client.enqueuePreviewWrite(bytes)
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
                sendEventOrdered(
                    client,
                    StageCamEvent.Welcome(
                        protocolVersion = StageCamProtocol.PROTOCOL_VERSION.toInt(),
                        status = stateMachine.currentStatus(),
                    ),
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
                sendEventOrdered(
                    client,
                    ClockSyncEstimator.buildPong(
                        clientTimestampMs = command.timestampMs,
                        nodeReceiveTimestampMs = receiveMs,
                        nodeTransmitTimestampMs = transmitMs,
                    ),
                )
                return true
            }

            is StageCamCommand.IdentifyStatus -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = stateMachine.currentStatus(),
                    ),
                )
                return true
            }

            is StageCamCommand.StartRecording -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val outcome = stateMachine.startRecording(
                    requireStopped = command.requireStopped,
                    startHardware = hooks::onStartRecording,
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
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status)
                }
                return true
            }

            is StageCamCommand.StopRecording -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                val outcome = stateMachine.stopRecording(
                    expectedTakeID = command.expectedTakeID,
                    stopHardware = hooks::onStopRecording,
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
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status)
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
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status)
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
                )
                if (outcome.accepted) {
                    hooks.onStatusChanged(outcome.status)
                    broadcastStatus(outcome.status)
                }
                return true
            }

            is StageCamCommand.StartPreview -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                client.wantsPreview = true
                val demand = stateMachine.setClientPreview(
                    clientId = client.id,
                    enabled = true,
                    maxFPS = command.maxFPS,
                    maxWidth = command.maxWidth,
                    jpegQuality = command.jpegQuality,
                )
                hooks.onPreviewDemandChanged(demand)
                val updated = stateMachine.currentStatus()
                hooks.onStatusChanged(updated)
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = updated,
                    ),
                )
                return true
            }

            is StageCamCommand.StopPreview -> {
                if (!requireAuthenticated(client, command.requestID, command.commandName)) return true
                client.wantsPreview = false
                val demand = stateMachine.setClientPreview(clientId = client.id, enabled = false)
                hooks.onPreviewDemandChanged(demand)
                val updated = stateMachine.currentStatus()
                hooks.onStatusChanged(updated)
                sendEventOrdered(
                    client,
                    StageCamEvent.CommandReply(
                        requestID = command.requestID,
                        command = command.commandName,
                        accepted = true,
                        status = updated,
                    ),
                )
                return true
            }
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

    private fun sendEventOrdered(client: ClientSession, event: StageCamEvent) {
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(event) }.getOrNull() ?: return
        client.enqueueControlWrite(bytes)
    }

    private fun sendEventImmediate(client: ClientSession, event: StageCamEvent) {
        val bytes = runCatching { StageCamFrameCodec.encodeEvent(event) }.getOrNull() ?: return
        client.writeBytesSync(bytes)
    }

    private fun disconnectClient(client: ClientSession) {
        clients.remove(client.id)
        client.closeQuietly()
        // HARD SAFETY RULE: Disconnecting a controller NEVER stops an active recording.
        val demand = stateMachine.onControllerDisconnected(client.id)
        hooks.onPreviewDemandChanged(demand)
        hooks.onConnectedControllersChanged(connectedControllerNames())
    }
}
