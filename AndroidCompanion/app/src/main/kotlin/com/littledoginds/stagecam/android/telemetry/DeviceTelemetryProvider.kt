package com.littledoginds.stagecam.android.telemetry

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.StatFs
import com.littledoginds.stagecam.android.camera.TelemetrySnapshot
import com.littledoginds.stagecam.android.protocol.PhoneThermalState
import com.littledoginds.stagecam.android.protocol.PresetResolution
import java.io.File

/**
 * Samples live Android battery, storage, and thermal telemetry for StageCam's 1 Hz status push.
 */
class DeviceTelemetryProvider(
    private val context: Context,
    private val recordingRootDir: File,
) {
    private val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager

    fun sample(
        resolution: PresetResolution,
        frameRate: Int,
        audioLeftDBFS: Double?,
    ): TelemetrySnapshot {
        val batteryIntent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = batteryIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = batteryIntent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val batteryPercent = if (level >= 0 && scale > 0) {
            ((level * 100) / scale).coerceIn(0, 100)
        } else {
            null
        }
        val plugged = batteryIntent?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        val isCharging = plugged != 0

        val storage = sampleStorage(resolution, frameRate)
        val thermal = sampleThermal()

        return TelemetrySnapshot(
            batteryPercent = batteryPercent,
            isCharging = isCharging,
            storageFreeMB = storage.freeMB,
            storageTotalMB = storage.totalMB,
            recordRemainingSeconds = storage.remainingSeconds,
            thermalState = thermal,
            audioLeftDBFS = audioLeftDBFS,
            audioRightDBFS = audioLeftDBFS,
        )
    }

    private data class StorageSample(
        val freeMB: Int?,
        val totalMB: Int?,
        val remainingSeconds: Int?,
    )

    private fun sampleStorage(resolution: PresetResolution, frameRate: Int): StorageSample {
        return runCatching {
            if (!recordingRootDir.exists()) recordingRootDir.mkdirs()
            val stat = StatFs(recordingRootDir.absolutePath)
            val freeBytes = stat.availableBytes
            val totalBytes = stat.totalBytes
            val freeMB = (freeBytes / (1024L * 1024L)).toInt().coerceAtLeast(0)
            val totalMB = (totalBytes / (1024L * 1024L)).toInt().coerceAtLeast(0)
            val estimatedBytesPerSecond = when {
                resolution == PresetResolution.P4K && frameRate >= 50 -> 7_000_000L
                resolution == PresetResolution.P4K -> 4_900_000L
                frameRate >= 50 -> 2_600_000L
                else -> 1_850_000L
            }
            val remaining = (freeBytes / estimatedBytesPerSecond).toInt().coerceAtLeast(0)
            StorageSample(freeMB, totalMB, remaining)
        }.getOrDefault(StorageSample(null, null, null))
    }

    private fun sampleThermal(): PhoneThermalState {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return PhoneThermalState.NOMINAL
        }
        return when (powerManager.currentThermalStatus) {
            PowerManager.THERMAL_STATUS_NONE,
            PowerManager.THERMAL_STATUS_LIGHT -> PhoneThermalState.NOMINAL
            PowerManager.THERMAL_STATUS_MODERATE -> PhoneThermalState.FAIR
            PowerManager.THERMAL_STATUS_SEVERE -> PhoneThermalState.SERIOUS
            PowerManager.THERMAL_STATUS_CRITICAL,
            PowerManager.THERMAL_STATUS_EMERGENCY,
            PowerManager.THERMAL_STATUS_SHUTDOWN -> PhoneThermalState.CRITICAL
            else -> PhoneThermalState.FAIR
        }
    }
}
