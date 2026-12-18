package com.follow.clash.service

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import androidx.core.content.getSystemService
import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress

internal class NetworkSelection<N : Any>(private val publish: (String, Boolean, Boolean) -> Unit) {
    var selected: N? = null
        private set
    private var sentNetwork: N? = null
    private var sentDns = ""

    fun select(network: N): Boolean {
        if (selected == network) return false
        selected = network
        return true
    }

    fun lost(network: N): Boolean {
        if (selected != network) return false
        selected = null
        return true
    }

    fun update(dns: String) {
        val network = selected
        val changed = network != null && sentNetwork != null && network != sentNetwork
        if (dns != sentDns || changed) {
            publish(dns, dns != sentDns, changed)
            sentDns = dns
        }
        if (network != null) sentNetwork = network
    }
}

// Outlives every service run: the Core also tests delays and updates providers
// while stopped, and a `system` nameserver has no upstream until DNS arrives here.
object NetworkObserver {

    private val connectivity by lazy {
        GlobalState.application.getSystemService<ConnectivityManager>()
    }
    private val handler by lazy {
        Handler(HandlerThread("NetworkObserve").apply { start() }.looper)
    }
    private val selection = NetworkSelection<Network>(Core::updateNetwork)
    private var properties: LinkProperties? = null
    private var started = false

    private val request = NetworkRequest.Builder()
        .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
        .build()

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            handler.post {
                if (selection.select(network)) {
                    properties = null
                    schedule()
                }
            }
        }

        override fun onLost(network: Network) {
            handler.post {
                if (selection.lost(network)) {
                    properties = null
                    schedule()
                }
            }
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            handler.post {
                if (selection.selected == network && properties != linkProperties) {
                    properties = linkProperties
                    schedule()
                }
            }
        }
    }

    @Synchronized
    fun start() {
        if (started) return
        runCatching {
            val manager = requireNotNull(connectivity)
            // From Android P the app's default can be its own VPN. Ask for the single best underlying network.
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
                    manager.registerBestMatchingNetworkCallback(request, callback, handler)
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P -> manager.requestNetwork(request, callback, handler)
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> manager.registerDefaultNetworkCallback(callback, handler)
                else -> manager.registerDefaultNetworkCallback(callback)
            }
        }.onSuccess { started = true }
            .onFailure { error -> GlobalState.log("Unable to observe networks: $error") }
    }

    private val update = Runnable(::publish)

    private fun schedule() {
        handler.removeCallbacks(update)
        handler.postDelayed(update, DNS_UPDATE_DELAY_MILLIS)
    }

    private fun publish() {
        val link = properties ?: selection.selected?.let { connectivity?.getLinkProperties(it) }
        val dns = link?.dnsServers.orEmpty().map { it.asSocketAddressText(DNS_PORT) }.distinct()
        selection.update(dns.joinToString(","))
    }
}

private const val DNS_PORT = 53
private const val DNS_UPDATE_DELAY_MILLIS = 200L

private fun InetAddress.asSocketAddressText(port: Int): String = when (this) {
    is Inet6Address -> "[$hostAddress]:$port"
    is Inet4Address -> "$hostAddress:$port"
    else -> error("Unsupported address type: ${javaClass.name}")
}
