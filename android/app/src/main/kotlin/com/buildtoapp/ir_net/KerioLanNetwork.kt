package com.buildtoapp.ir_net

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.net.InetAddress
import java.util.concurrent.Executors

/** Resolves Kerio using the LAN's DNS, including captive Wi-Fi before login. */
object KerioLanNetwork {
    private val worker = Executors.newSingleThreadExecutor()

    fun resolve(context: Context, host: String, result: MethodChannel.Result) {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        worker.execute {
            val lan = runCatching {
                val literal = if (host.contains(':') || host.matches(Regex("[0-9.]+"))) {
                    runCatching { InetAddress.getByName(host) }.getOrNull()
                } else null
                @Suppress("DEPRECATION")
                val networks = cm.allNetworks.filter { n ->
                    val caps = cm.getNetworkCapabilities(n) ?: return@filter false
                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                        (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
                }.sortedByDescending { n ->
                    if (literal == null) 0 else cm.getLinkProperties(n)?.routes
                        ?.filter { it.destination.contains(literal) }
                        ?.maxOfOrNull { it.destination.prefixLength } ?: -1
                }
                networks.firstNotNullOfOrNull { n ->
                    val addresses = runCatching { n.getAllByName(host).map { it.address } }.getOrNull()
                    if (addresses.isNullOrEmpty()) null else mapOf("handle" to n.networkHandle, "addresses" to addresses)
                }
            }.getOrNull()
            Handler(Looper.getMainLooper()).post { result.success(lan) }
        }
    }
}
