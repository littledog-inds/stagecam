package com.littledoginds.stagecam.android.network

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Advertises this Android Camera Node over mDNS/DNS-SD (`_stagecam._tcp.`) using Android's
 * platform [NsdManager] so StageCam iPad Controllers discover it automatically alongside iPhones.
 */
class NsdAdvertiser(context: Context) {
    private val nsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private var registrationListener: NsdManager.RegistrationListener? = null

    @Volatile
    var registeredServiceName: String? = null
        private set

    fun startAdvertising(
        serviceName: String,
        nodeID: String,
        modelName: String,
        port: Int,
        onStateChanged: (registeredName: String?, error: String?) -> Unit = { _, _ -> },
    ) {
        stopAdvertising()

        val info = NsdServiceInfo().apply {
            this.serviceName = serviceName
            this.serviceType = StageCamProtocol.NSD_SERVICE_TYPE
            this.port = port
            setAttribute("v", StageCamProtocol.PROTOCOL_VERSION.toInt().toString())
            setAttribute("nodeID", nodeID)
            setAttribute("name", serviceName)
            setAttribute("model", modelName)
            setAttribute("port", port.toString())
            setAttribute("platform", "android")
        }

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(nsdServiceInfo: NsdServiceInfo) {
                registeredServiceName = nsdServiceInfo.serviceName
                onStateChanged(nsdServiceInfo.serviceName, null)
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                registeredServiceName = null
                onStateChanged(null, "NSD registration failed (code $errorCode)")
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                registeredServiceName = null
                onStateChanged(null, null)
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                onStateChanged(registeredServiceName, "NSD unregistration failed (code $errorCode)")
            }
        }

        registrationListener = listener
        runCatching {
            nsdManager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }.onFailure { err ->
            registrationListener = null
            onStateChanged(null, err.message ?: "Unable to register _stagecam._tcp NSD service.")
        }
    }

    fun stopAdvertising() {
        val listener = registrationListener ?: return
        registrationListener = null
        registeredServiceName = null
        runCatching { nsdManager.unregisterService(listener) }
    }
}

/**
 * Resolves the device's current local Wi-Fi IPv4 address for on-screen manual IP:port fallback
 * whenever a venue router filters multicast mDNS packets.
 */
object NetworkAddressHelper {
    fun findLocalWifiIPv4(): String? {
        val interfaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }
            .getOrNull() ?: return null

        val candidates = mutableListOf<Pair<Int, String>>()
        for (iface in interfaces) {
            if (!iface.isUp || iface.isLoopback || iface.isVirtual) continue
            val name = iface.name.lowercase()
            val priority = when {
                name.startsWith("wlan") -> 0
                name.startsWith("ap") || name.startsWith("swlan") -> 1
                name.startsWith("eth") -> 2
                else -> 3
            }
            for (addr in iface.inetAddresses.toList()) {
                if (addr is Inet4Address && !addr.isLoopbackAddress && addr.isSiteLocalAddress) {
                    addr.hostAddress?.let { candidates += priority to it }
                }
            }
        }
        return candidates.minByOrNull { it.first }?.second
    }
}
