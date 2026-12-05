package com.buildtoapp.ir_net

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Collections
import kotlin.concurrent.thread

/** One request as Kerio's web interface would see it. */
private data class Seen(val requestLine: String, val headers: Map<String, String>, val body: String)

/** Answers every request with [answer] (status line and headers), like dologin.php. */
private class FakeKerio(private val answer: () -> String) : AutoCloseable {
    private val socket = ServerSocket(0, 50, InetAddress.getLoopbackAddress())
    val port: Int get() = socket.localPort
    val seen: MutableList<Seen> = Collections.synchronizedList(mutableListOf())

    init {
        thread(isDaemon = true) {
            while (!socket.isClosed) {
                val client = try {
                    socket.accept()
                } catch (e: Exception) {
                    break
                }
                thread(isDaemon = true) { client.use { serve(it) } }
            }
        }
    }

    private fun serve(s: Socket) {
        val reader = s.getInputStream().bufferedReader(Charsets.ISO_8859_1)
        val requestLine = reader.readLine() ?: return
        val headers = mutableMapOf<String, String>()
        while (true) {
            val line = reader.readLine() ?: break
            if (line.isEmpty()) break
            val i = line.indexOf(':')
            if (i > 0) headers[line.substring(0, i).trim().lowercase()] = line.substring(i + 1).trim()
        }
        val body = CharArray(headers["content-length"]?.toIntOrNull() ?: 0)
        var read = 0
        while (read < body.size) {
            val n = reader.read(body, read, body.size - read)
            if (n < 0) break
            read += n
        }
        seen.add(Seen(requestLine, headers, String(body, 0, read)))
        s.getOutputStream().apply {
            write(answer().toByteArray(Charsets.ISO_8859_1))
            flush()
        }
    }

    override fun close() = socket.close()
}

class KerioLoginTest {
    private val loggedIn = "HTTP/1.1 302 Found\r\n" +
        "Location: /\r\n" +
        "Set-Cookie: SESSION_CONTROL_WEBIFACE=abc; path=/; HttpOnly\r\n" +
        "Set-Cookie: TOKEN_CONTROL_WEBIFACE=def; path=/\r\n" +
        "Content-Length: 0\r\nConnection: close\r\n\r\n"
    private val turnedDown = "HTTP/1.1 302 Found\r\n" +
        "Location: /login/?reason=failure\r\n" +
        "Content-Length: 0\r\nConnection: close\r\n\r\n"

    private var answer = loggedIn
    private val kerio = FakeKerio { answer }

    @After
    fun tearDown() = kerio.close()

    private fun account(username: String = "user", password: String = "secret") =
        KerioAccount.parse("127.0.0.1:${kerio.port}", username, password)!!

    @Test
    fun `posts the saved account to Kerio's login page`() {
        val outcome = KerioLogin(timeoutMs = 3_000).run(account(password = "p&ss w=rd+۱"))

        assertEquals(KerioLoginOutcome.LoggedIn, outcome)
        val request = kerio.seen.single()
        assertEquals("POST /internal/dologin.php HTTP/1.1", request.requestLine)
        assertEquals("127.0.0.1:${kerio.port}", request.headers["host"])
        assertTrue(request.headers["content-type"]!!.startsWith("application/x-www-form-urlencoded"))
        assertEquals("kerio_username=user&kerio_password=p%26ss+w%3Drd%2B%DB%B1", request.body)
    }

    @Test
    fun `logs in on the socket it is given (the Wi-Fi network's)`() {
        var given: Socket? = null
        val outcome = KerioLogin(timeoutMs = 3_000).run(account()) { Socket().also { given = it } }

        assertEquals(KerioLoginOutcome.LoggedIn, outcome)
        assertEquals(kerio.port, given!!.port)
        assertTrue(given!!.isClosed)
    }

    @Test
    fun `blocked LAN socket retries through the ordinary route`() {
        val outcome = KerioLogin().preferLan(account(),
            endpoint = { error("Socket creation should fail first") },
            newSocket = { throw java.io.IOException("VPN denied LAN binding") })
        assertEquals(KerioLoginOutcome.LoggedIn, outcome)
        assertEquals(1, kerio.seen.size)
    }

    @Test
    fun `LAN rejection never resends credentials through the fallback`() {
        answer = turnedDown
        val outcome = KerioLogin().preferLan(account(),
            endpoint = { java.net.InetSocketAddress("127.0.0.1", kerio.port) },
            newSocket = { Socket() })
        assertEquals(KerioLoginOutcome.Rejected, outcome)
        assertEquals(1, kerio.seen.size)
    }

    @Test
    fun `reports a login Kerio turns down`() {
        answer = turnedDown
        assertEquals(KerioLoginOutcome.Rejected, KerioLogin(timeoutMs = 3_000).run(account()))
    }

    @Test
    fun `reports a network with no Kerio on it`() {
        val closed = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { it.localPort }
        val outcome = KerioLogin(timeoutMs = 2_000).run(KerioAccount("127.0.0.1", closed, "user", "secret"))
        assertTrue(outcome.toString(), outcome is KerioLoginOutcome.Unreachable)
    }

    @Test
    fun `reports something else answering at that address`() {
        answer = "SSH-2.0-OpenSSH_9.6\r\n"
        val outcome = KerioLogin(timeoutMs = 3_000).run(account())
        assertTrue(outcome.toString(), outcome is KerioLoginOutcome.Unreachable)
    }

    @Test
    fun `reads the address as the app saves it`() {
        assertEquals(KerioAccount("172.18.18.1", 4080, "user", "secret"), KerioAccount.parse(" 172.18.18.1:4080 ", "user", "secret"))
        assertEquals(80, KerioAccount.parse("kerio.example", "user", "secret")!!.port)
    }

    @Test
    fun `has no account until the address, username and password are saved`() {
        assertNull(KerioAccount.parse("172.18.18.1:4080", null, null)) // a fresh install
        assertNull(KerioAccount.parse("172.18.18.1:4080", "user", ""))
        assertNull(KerioAccount.parse("", "user", "secret"))
        assertNull(KerioAccount.parse("not an address", "user", "secret"))
    }
}
