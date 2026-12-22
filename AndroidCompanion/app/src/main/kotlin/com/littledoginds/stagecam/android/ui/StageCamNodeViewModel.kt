package com.littledoginds.stagecam.android.ui

import android.app.Application
import android.view.Surface
import androidx.lifecycle.AndroidViewModel
import com.littledoginds.stagecam.android.network.NodeSessionService
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneCameraStatus
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import kotlinx.coroutines.flow.StateFlow

data class NodeUiState(
    val status: PhoneCameraStatus,
    val localIpAddress: String? = null,
    val boundPort: Int = StageCamProtocol.DEFAULT_PORT,
    val nsdServiceName: String? = null,
    val nsdError: String? = null,
    val connectedControllers: List<String> = emptyList(),
    val isDimMode: Boolean = false,
    val lastError: String? = null,
    val passcode: String = "",
)

/**
 * Thin Activity-scoped facade over the process-scoped [NodeSessionService] runtime.
 *
 * Hard safety rule: clearing this ViewModel (Back button, swipe, or OS memory pressure)
 * ONLY detaches the viewfinder surface and NEVER stops an active recording or the LAN server.
 */
class StageCamNodeViewModel(application: Application) : AndroidViewModel(application) {
    private val runtime = NodeSessionService.runtime(application)
    val uiState: StateFlow<NodeUiState> = runtime.uiState

    fun startNodeServices() {
        NodeSessionService.startFromForeground(getApplication())
    }

    fun attachPreviewSurface(surface: Surface?) {
        runtime.attachPreviewSurface(surface)
    }

    fun toggleDimMode() {
        runtime.toggleDimMode()
    }

    fun updatePasscode(newPasscode: String) {
        runtime.updatePasscode(newPasscode)
    }

    fun startLocalRecording() {
        runtime.startLocalRecording()
    }

    fun stopLocalRecording(expectedTakeID: String?) {
        runtime.stopLocalRecording(expectedTakeID)
    }

    fun selectLocalLens(lens: PhoneCameraLens) {
        runtime.selectLocalLens(lens)
    }

    override fun onCleared() {
        // Hard safety rule: NEVER stop active recording or LAN server when Activity/ViewModel clears.
        runtime.attachPreviewSurface(null)
        super.onCleared()
    }
}
