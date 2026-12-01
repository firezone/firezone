// Licensed under Apache 2.0 (C) 2024 Firezone, Inc.
package dev.firezone.android.tunnel

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.util.Log
import dev.firezone.android.tunnel.TunnelNotification
import dev.firezone.android.tunnel.TunnelService
import java.net.InetAddress

private const val TAG = "NetworkMonitor"

class NetworkMonitor(
    private val tunnelService: TunnelService,
) : ConnectivityManager.NetworkCallback() {
    private var lastNetwork: Network? = null
    private var lastDns: List<InetAddress>? = null
    private var lastCaptivePortal: Boolean? = null

    override fun onCapabilitiesChanged(
        network: Network,
        networkCapabilities: NetworkCapabilities,
    ) {
        val captivePortal = networkCapabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)

        if (lastCaptivePortal != captivePortal) {
            lastCaptivePortal = captivePortal
            Log.d(TAG, "Captive portal on $network: $captivePortal")
            tunnelService.setCaptivePortal(captivePortal)
        }

        super.onCapabilitiesChanged(network, networkCapabilities)
    }

    // Android checks a network for a captive portal only when it connects. A sign-in that expires
    // later goes unnoticed until something reports that the network stopped working.
    fun reportUnreachable(connectivityManager: ConnectivityManager) {
        lastNetwork?.let { connectivityManager.reportNetworkConnectivity(it, false) }
    }

    override fun onLinkPropertiesChanged(
        network: Network,
        linkProperties: LinkProperties,
    ) {
        if (lastDns != linkProperties.dnsServers) {
            lastDns = linkProperties.dnsServers

            // Strip the scope id from IPv6 addresses. See https://github.com/firezone/firezone/issues/5781
            val dnsList =
                linkProperties.dnsServers.mapNotNull {
                    it.hostAddress?.split("%")?.getOrNull(0)
                }
            Log.d(TAG, "System DNS servers changed: $dnsList")
            tunnelService.setDns(dnsList)
        }

        if (lastNetwork != network) {
            lastNetwork = network
            Log.d(TAG, "Default network changed to $network")
            tunnelService.reset("roam")
        }

        super.onLinkPropertiesChanged(network, linkProperties)
    }
}
