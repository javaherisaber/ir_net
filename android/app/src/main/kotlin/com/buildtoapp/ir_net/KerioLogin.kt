package com.buildtoapp.ir_net

import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.net.URLEncoder

/** The Kerio Control account from the app's settings. */
data class KerioAccount(val host: String, val port: Int, val username: String, val password: String) {
    companion object {
        /**
         * Null until the address ("172.18.18.1:4080"), username and password
         * are all saved, as on the Dart side (KerioUtils).
         */
        fun parse(address: String?, username: String?, password: String?): KerioAccount? {
            val a = address?.trim().orEmpty()
            if (a.isEmpty() || username.isNullOrEmpty() || password.isNullOrEmpty()) return null
            val uri = try {
                URI("http://$a")
            } catch (e: Exception) {
                return null
            }
            val host = uri.host?.takeIf { it.isNotEmpty() } ?: return null
            return KerioAccount(host, if (uri.port > 0) uri.port else 80, username, password)
        }
    }
}

sealed class KerioLoginOutcome {
    object LoggedIn : KerioLoginOutcome()

    /** Kerio answered without a session: wrong username or password. */
    object Rejected : KerioLoginOutcome()

    /** No Kerio at that address on this network (or not yet). */
    data class Unreachable(val reason: String) : KerioLoginOutcome()
}

/**
 * The same login the Dart side does (KerioUtils.login): a form POST to
 * Kerio's web interface, which then lets this device's traffic through.
 *
 * Written on a plain socket so that it can be bound to the Wi-Fi network
 * while that isn't the default one yet, and because Android's HTTP client
 * refuses plain HTTP to hosts outside network_security_config.xml (the
 * Kerio address is whatever the user saved).
 */
class KerioLogin(private val timeoutMs: Int = 5_000) {

    /** [newSocket] gives an unconnected socket on the network to log in from. */
    fun run(account: KerioAccount, newSocket: () -> Socket = { Socket() }): KerioLoginOutcome = try {
        newSocket().use { socket ->
            socket.soTimeout = timeoutMs
            socket.connect(InetSocketAddress(account.host.removeSurrounding("[", "]"), account.port), timeoutMs)
            val body = "kerio_username=${encode(account.username)}&kerio_password=${encode(account.password)}"
                .toByteArray(Charsets.UTF_8)
            val head = "POST /internal/dologin.php HTTP/1.1\r\n" +
                "Host: ${account.host}:${account.port}\r\n" +
                "User-Agent: IRNet\r\n" +
                "Content-Type: application/x-www-form-urlencoded; charset=utf-8\r\n" +
                "Content-Length: ${body.size}\r\n" +
                "Connection: close\r\n\r\n"
            socket.getOutputStream().apply {
                write(head.toByteArray(Charsets.ISO_8859_1))
                write(body)
                flush()
            }
            val reader = socket.getInputStream().bufferedReader(Charsets.ISO_8859_1)
            val status = reader.readLine().orEmpty()
            if (!status.startsWith("HTTP/")) return KerioLoginOutcome.Unreachable("not an HTTP answer")
            // Kerio answers a good login with its session cookies (and a redirect).
            var session = false
            var lines = 0
            while (lines++ < MAX_HEADERS) {
                val line = reader.readLine()
                if (line.isNullOrEmpty()) break
                if (line.startsWith("set-cookie:", ignoreCase = true) && line.contains(SESSION_COOKIE)) session = true
            }
            if (session) KerioLoginOutcome.LoggedIn else KerioLoginOutcome.Rejected
        }
    } catch (e: Exception) {
        KerioLoginOutcome.Unreachable(e.toString())
    }

    private fun encode(value: String) = URLEncoder.encode(value, "UTF-8")

    private companion object {
        const val SESSION_COOKIE = "TOKEN_CONTROL_WEBIFACE="
        const val MAX_HEADERS = 100
    }
}
