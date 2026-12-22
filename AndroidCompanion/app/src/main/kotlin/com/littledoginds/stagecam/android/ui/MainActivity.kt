package com.littledoginds.stagecam.android.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import java.util.Locale

/**
 * Dark, low-glare auditorium UI for the Android Camera2 companion node.
 * Keeps the screen awake (`FLAG_KEEP_SCREEN_ON`) and supports a pitch-black Dim Mode while
 * keeping local recording and LAN control uninterrupted.
 */
class MainActivity : ComponentActivity() {
    private val viewModel: StageCamNodeViewModel by viewModels()

    private val permissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        // Check actual CAMERA permission state rather than `grants[CAMERA]` so previously granted
        // CAMERA permission still starts the node even if optional RECORD_AUDIO/POST_NOTIFICATIONS
        // were denied.
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
            == PackageManager.PERMISSION_GRANTED
        ) {
            viewModel.startNodeServices()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        ensurePermissionsAndStart()

        setContent {
            MaterialTheme(colorScheme = darkColorScheme(background = Color.Black, surface = Color(0xFF101012))) {
                val state by viewModel.uiState.collectAsState()
                StageCamNodeScreen(
                    state = state,
                    onAttachSurface = { viewModel.attachPreviewSurface(it) },
                    onSelectLens = { viewModel.selectLocalLens(it) },
                    onStartRecording = { viewModel.startLocalRecording() },
                    onConfirmStopRecording = { takeID -> viewModel.stopLocalRecording(takeID) },
                    onToggleDimMode = { viewModel.toggleDimMode() },
                    onUpdatePasscode = { viewModel.updatePasscode(it) },
                )
            }
        }
    }

    private fun ensurePermissionsAndStart() {
        val needed = buildList {
            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.CAMERA)
                != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.CAMERA)
            }
            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.RECORD_AUDIO)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
        if (needed.isEmpty()) {
            viewModel.startNodeServices()
        } else {
            permissionLauncher.launch(needed.toTypedArray())
        }
    }
}

@Composable
private fun StageCamNodeScreen(
    state: NodeUiState,
    onAttachSurface: (android.view.Surface?) -> Unit,
    onSelectLens: (PhoneCameraLens) -> Unit,
    onStartRecording: () -> Unit,
    onConfirmStopRecording: (String?) -> Unit,
    onToggleDimMode: () -> Unit,
    onUpdatePasscode: (String) -> Unit,
) {
    var pendingStopTakeID by remember { mutableStateOf<String?>(null) }
    var showStopConfirm by remember { mutableStateOf(false) }
    var showPasscodeDialog by remember { mutableStateOf(false) }
    var passcodeDraft by remember(state.passcode) { mutableStateOf(state.passcode) }

    val status = state.status
    val tallyColor = if (status.isRecording) Color(0xFFD32F2F) else Color(0xFF1B5E20)

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            // Tally + manual IP:port header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(tallyColor.copy(alpha = 0.25f), RoundedCornerShape(10.dp))
                    .border(1.dp, tallyColor, RoundedCornerShape(10.dp))
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column {
                    val elapsed = status.recordingElapsedSeconds?.let { sec ->
                        String.format(Locale.US, "%02d:%02d", sec / 60, sec % 60)
                    }
                    Text(
                        text = if (status.isRecording) "REC ${elapsed ?: ""}".trim() else "STANDBY",
                        color = if (status.isRecording) Color(0xFFFF5252) else Color(0xFF81C784),
                        fontWeight = FontWeight.Bold,
                        fontSize = 18.sp,
                        fontFamily = FontFamily.Monospace,
                    )
                    Text(
                        text = "${status.deviceName} · ${status.videoCodec?.uppercase() ?: "HEVC"} ${status.movieFragmentIntervalSeconds.toInt()}s frag",
                        color = Color(0xFFB0B0B5),
                        fontSize = 12.sp,
                    )
                }
                Column(horizontalAlignment = Alignment.End) {
                    Text(
                        text = "${state.localIpAddress ?: "No Wi-Fi"}:${state.boundPort}",
                        color = Color.White,
                        fontWeight = FontWeight.SemiBold,
                        fontFamily = FontFamily.Monospace,
                        fontSize = 13.sp,
                    )
                    Text(
                        text = state.nsdServiceName?.let { "mDNS: $it" }
                            ?: (state.nsdError ?: "mDNS starting…"),
                        color = Color(0xFF9E9EA4),
                        fontSize = 11.sp,
                    )
                }
            }

            // Live Camera2 viewfinder surface
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .border(
                        width = if (status.isRecording) 2.dp else 1.dp,
                        color = if (status.isRecording) Color(0xFFFF5252) else Color(0xFF2C2C30),
                        shape = RoundedCornerShape(10.dp),
                    ),
            ) {
                AndroidView(
                    modifier = Modifier.fillMaxSize(),
                    factory = { ctx ->
                        SurfaceView(ctx).apply {
                            holder.addCallback(object : SurfaceHolder.Callback {
                                override fun surfaceCreated(holder: SurfaceHolder) {
                                    onAttachSurface(holder.surface)
                                }

                                override fun surfaceChanged(
                                    holder: SurfaceHolder,
                                    format: Int,
                                    width: Int,
                                    height: Int,
                                ) {
                                    onAttachSurface(holder.surface)
                                }

                                override fun surfaceDestroyed(holder: SurfaceHolder) {
                                    onAttachSurface(null)
                                }
                            })
                        }
                    },
                )
            }

            // Physical rear lens selector (0.6x / 1x / 3x / 5x) — disabled while recording
            if (status.availableLenses.size > 1) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    for (lens in status.availableLenses) {
                        val selected = status.activeLens == lens.lens
                        Button(
                            onClick = { onSelectLens(lens.lens) },
                            enabled = !status.isRecording,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = if (selected) Color(0xFF00897B) else Color(0xFF1F1F24),
                                contentColor = Color.White,
                            ),
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(
                                text = lens.displayLabel,
                                fontWeight = FontWeight.Bold,
                                fontFamily = FontFamily.Monospace,
                            )
                        }
                    }
                }
            }

            // Telemetry bar (battery, storage, thermal, connected controllers)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Color(0xFF121216), RoundedCornerShape(8.dp))
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                val batteryText = status.batteryPercent?.let { pct ->
                    "$pct%${if (status.isCharging == true) " ⚡" else ""}"
                } ?: "Bat —"
                val storageText = status.storageFreeMB?.let { mb ->
                    if (mb >= 1024) String.format(Locale.US, "%.1f GB", mb / 1024.0) else "$mb MB"
                } ?: "Disk —"
                val ctrlText = if (state.connectedControllers.isEmpty()) {
                    "0 controllers"
                } else {
                    state.connectedControllers.joinToString(", ")
                }
                Text(text = "$batteryText · $storageText · ${status.thermalState.name}", color = Color(0xFFCCCCCC), fontSize = 12.sp)
                Text(text = ctrlText, color = Color(0xFF80CBC4), fontSize = 12.sp)
            }

            state.lastError?.let { errorMsg ->
                Text(
                    text = errorMsg,
                    color = Color(0xFFFFAB40),
                    fontSize = 12.sp,
                )
            }

            // Separate Start and guarded Stop controls + Passcode + Auditorium Dim Mode toggle
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Button(
                    onClick = onStartRecording,
                    enabled = !status.isRecording,
                    colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFC62828)),
                    modifier = Modifier.weight(1f),
                ) {
                    Text("START REC", fontWeight = FontWeight.Bold)
                }
                Button(
                    onClick = {
                        pendingStopTakeID = status.activeTakeID
                        showStopConfirm = true
                    },
                    enabled = status.isRecording,
                    colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF37474F)),
                    modifier = Modifier.weight(1f),
                ) {
                    Text("STOP REC", fontWeight = FontWeight.Bold)
                }
                OutlinedButton(onClick = {
                    passcodeDraft = state.passcode
                    showPasscodeDialog = true
                }) {
                    Text(
                        text = if (state.passcode.isBlank()) "OPEN" else "PIN",
                        color = if (state.passcode.isBlank()) Color(0xFFB0B0B5) else Color(0xFF80CBC4),
                    )
                }
                OutlinedButton(onClick = onToggleDimMode) {
                    Text("DIM", color = Color(0xFFB0B0B5))
                }
            }
        }

        // Auditorium pitch-black Dim Mode overlay (keeps screen awake & recording untouched)
        if (state.isDimMode) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black)
                    .clickable { onToggleDimMode() },
                contentAlignment = Alignment.Center,
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(
                        text = if (status.isRecording) "● REC" else "STANDBY",
                        color = if (status.isRecording) Color(0xFF4A1010) else Color(0xFF1C2A1C),
                        fontSize = 16.sp,
                        fontFamily = FontFamily.Monospace,
                    )
                    Spacer(modifier = Modifier.height(6.dp))
                    Text(
                        text = "Tap anywhere to wake HUD",
                        color = Color(0xFF28282C),
                        fontSize = 11.sp,
                    )
                }
            }
        }
    }

    if (showStopConfirm) {
        AlertDialog(
            onDismissRequest = { showStopConfirm = false },
            title = { Text("Stop local recording?") },
            text = { Text("Active take will finalize its current crash-safe MP4 segment.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        showStopConfirm = false
                        onConfirmStopRecording(pendingStopTakeID)
                    }
                ) {
                    Text("Stop Recording", color = Color(0xFFFF5252))
                }
            },
            dismissButton = {
                TextButton(onClick = { showStopConfirm = false }) {
                    Text("Keep Recording")
                }
            },
        )
    }

    if (showPasscodeDialog) {
        AlertDialog(
            onDismissRequest = { showPasscodeDialog = false },
            title = { Text("LAN Passcode (Optional)") },
            text = {
                OutlinedTextField(
                    value = passcodeDraft,
                    onValueChange = { passcodeDraft = it },
                    singleLine = true,
                    label = { Text("Leave blank for open LAN") },
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showPasscodeDialog = false
                        onUpdatePasscode(passcodeDraft)
                    }
                ) {
                    Text("Save")
                }
            },
            dismissButton = {
                TextButton(onClick = { showPasscodeDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }
}
