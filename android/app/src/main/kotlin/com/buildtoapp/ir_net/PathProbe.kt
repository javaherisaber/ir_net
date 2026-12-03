package com.buildtoapp.ir_net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileDescriptor
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * Network quality's "Where it breaks" check (channel `ir_net/path`): the
 * Wi-Fi, Ethernet or mobile network under any VPN, plus router pings and TCP
 * handshakes tied to it so they skip the VPN, IRNet's or another app's.
 *
 * Sockets are tied to the network the official way ([Network.bindSocket]),
 * which works without a VPN, around a VPN that allows bypassing and around
 * IRNet's own (it leaves IRNet out). A VPN that refuses (EPERM) is gone
 * around with SO_BINDTOIFINDEX, as Dart does for its UDP probes with
 * SO_BINDTODEVICE; whether that got around it shows in the public address
 * the probes come out from, which the Dart side checks.
 */
class PathProbe(private val context: Context) : MethodChannel.MethodCallHandler {

    companion object {
        /** Linux `SO_BINDTOIFINDEX` (asm-generic/socket.h), Linux 5.0+. */
        private const val SO_BINDTOIFINDEX = 62
        private const val ICMP_ECHO_REQUEST = 8
        private const val ICMP_ECHO_REPLY = 0
    }

    private val executor = Executors.newFixedThreadPool(3)
    private val main = Handler(Looper.getMainLooper())
    private val sequence = AtomicInteger((Math.random() * 0xffff).toInt())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "physicalLink" -> background(result) { physicalLink() }
            "ping" -> {
                val name = call.argument<String>("interface")
                val address = call.argument<String>("address")
                val timeout = call.argument<Int>("timeoutMs") ?: 1000
                if (name == null || address == null) return result.error("args", "interface and address needed", null)
                background(result) { ping(name, address, timeout) }
            }
            "tcpConnect" -> {
                val name = call.argument<String>("interface")
                val address = call.argument<String>("address")
                val port = call.argument<Int>("port") ?: 443
                val timeout = call.argument<Int>("timeoutMs") ?: 3000
                if (name == null || address == null) return result.error("args", "interface and address needed", null)
                background(result) { tcpConnect(name, address, port, timeout) }
            }
            else -> result.notImplemented()
        }
    }

    /** Runs [work] off the main thread; [Unavailable] becomes a PlatformException. */
    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        executor.execute {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: Unavailable) {
                main.post { result.error("unavailable", e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("failed", e.message ?: e.toString(), null) }
            }
        }
    }

    private class Unavailable(message: String) : Exception(message)

    private val connectivity: ConnectivityManager?
        get() = context.getSystemService(ConnectivityManager::class.java)

    /** The best network that isn't a VPN (validated first, then Ethernet, Wi-Fi, mobile). */
    private fun physicalNetwork(cm: ConnectivityManager): Network? {
        val active = cm.activeNetwork
        @Suppress("DEPRECATION")
        return cm.allNetworks.mapNotNull { n ->
            val caps = cm.getNetworkCapabilities(n) ?: return@mapNotNull null
            if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            ) return@mapNotNull null
            val score = (if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) 100 else 0) +
                (if (n == active) 50 else 0) +
                when {
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 3
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 2
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 1
                    else -> 0
                }
            n to score
        }.maxByOrNull { it.second }?.first
    }

    private fun physicalLink(): Map<String, Any?>? {
        val cm = connectivity ?: return null
        val network = physicalNetwork(cm) ?: return null
        val props = cm.getLinkProperties(network) ?: return null
        val name = props.interfaceName ?: return null
        val address = props.linkAddresses.map { it.address }
            .firstOrNull { it is Inet4Address && !it.isLinkLocalAddress } ?: return null
        val gateway = props.routes.firstOrNull { r ->
            val g = r.gateway
            r.isDefaultRoute && g is Inet4Address && !g.isAnyLocalAddress
        }?.gateway
        val caps = cm.getNetworkCapabilities(network)
        // IRNet's own traffic goes through a VPN: another app's (IRNet's own
        // leaves IRNet out of it).
        val vpn = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
            ?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        val transport = when {
            caps == null -> "other"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            else -> "other"
        }
        return mapOf(
            "interface" to name,
            "address" to address.hostAddress,
            "gateway" to gateway?.hostAddress,
            "transport" to transport,
            "vpn" to vpn,
            "validated" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true),
        )
    }

    private fun networkOf(name: String): Network? {
        val cm = connectivity ?: return null
        @Suppress("DEPRECATION")
        return cm.allNetworks.firstOrNull { cm.getLinkProperties(it)?.interfaceName == name }
    }

    /** Ties [fd] to the network on interface [name]. */
    private fun tie(fd: FileDescriptor, name: String) {
        try {
            networkOf(name)?.let {
                it.bindSocket(fd)
                return
            }
        } catch (_: IOException) {
            // A VPN that doesn't let IRNet around it (EPERM): by interface below.
        }
        bindToInterface(fd, name)
    }

    /** Ties [socket] (not yet connected) to the network on interface [name]. */
    private fun tie(socket: Socket, name: String) {
        try {
            networkOf(name)?.let {
                it.bindSocket(socket)
                return
            }
        } catch (_: IOException) {
            // As above. A duplicate descriptor shares the socket's options.
        }
        socket.reuseAddress // makes sure the descriptor exists
        ParcelFileDescriptor.fromSocket(socket).use { bindToInterface(it.fileDescriptor, name) }
    }

    /** SO_BINDTOIFINDEX: Linux 5.7+ lets any app set it on a socket not yet tied. */
    private fun bindToInterface(fd: FileDescriptor, name: String) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            throw Unavailable("Can't tie checks to $name around the VPN on this Android version")
        }
        val index = NetworkInterface.getByName(name)?.index ?: throw Unavailable("$name is gone")
        try {
            Os.setsockoptInt(fd, OsConstants.SOL_SOCKET, SO_BINDTOIFINDEX, index)
        } catch (e: ErrnoException) {
            throw Unavailable("Can't tie checks to $name around the VPN (${e.message})")
        }
    }

    /**
     * One ICMP echo to [address] over [name] from an unprivileged ping
     * socket: the round trip in ms, or null without a reply in [timeoutMs].
     */
    private fun ping(name: String, address: String, timeoutMs: Int): Double? {
        val target = InetAddress.getByName(address) as? Inet4Address
            ?: throw Unavailable("Not an IPv4 router: $address")
        val fd = try {
            Os.socket(OsConstants.AF_INET, OsConstants.SOCK_DGRAM, OsConstants.IPPROTO_ICMP)
        } catch (e: ErrnoException) {
            throw Unavailable("Can't ping here (${e.message})")
        }
        try {
            tie(fd, name)
            val seq = sequence.incrementAndGet() and 0xffff
            val packet = ByteArray(16)
            packet[0] = ICMP_ECHO_REQUEST.toByte() // id and checksum: the kernel's
            packet[6] = (seq shr 8).toByte()
            packet[7] = seq.toByte()
            val start = System.nanoTime()
            val deadline = start + timeoutMs * 1_000_000L
            try {
                Os.sendto(fd, packet, 0, packet.size, 0, target, 0)
            } catch (_: ErrnoException) {
                return null // no route, network down: no reply
            } catch (_: java.net.SocketException) {
                return null
            }
            val buffer = ByteArray(1500)
            while (true) {
                val left = ((deadline - System.nanoTime()) / 1_000_000L).toInt()
                if (left <= 0) return null
                val poll = StructPollfd().apply {
                    this.fd = fd
                    events = OsConstants.POLLIN.toShort()
                }
                if (Os.poll(arrayOf(poll), left) <= 0) continue
                val n = try {
                    Os.recvfrom(fd, buffer, 0, buffer.size, 0, null)
                } catch (_: ErrnoException) {
                    continue
                }
                // A ping socket delivers the ICMP message without the IP header.
                if (n >= 8 && buffer[0].toInt() == ICMP_ECHO_REPLY &&
                    (((buffer[6].toInt() and 0xff) shl 8) or (buffer[7].toInt() and 0xff)) == seq
                ) {
                    return (System.nanoTime() - start) / 1_000_000.0
                }
            }
        } finally {
            try {
                Os.close(fd)
            } catch (_: ErrnoException) {
            }
        }
    }

    /**
     * A TCP handshake with [address]:[port] over [name]: its time in ms, or
     * null when it didn't complete in [timeoutMs].
     */
    private fun tcpConnect(name: String, address: String, port: Int, timeoutMs: Int): Double? {
        val target = InetAddress.getByName(address)
        Socket().use { socket ->
            tie(socket, name)
            val start = System.nanoTime()
            return try {
                socket.connect(InetSocketAddress(target, port), timeoutMs)
                (System.nanoTime() - start) / 1_000_000.0
            } catch (_: IOException) {
                null
            }
        }
    }
}
