package com.buildtoapp.ir_net

import com.github.blueboytm.flutter_v2ray.v2ray.V2raySession
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The vendored plugin's patch 7: which VPN session a report or a stop is about. */
class V2raySessionTest {
    /** The app's side. */
    private val session = V2raySession()

    /** The phone's clock, in nanoseconds since it started. */
    private var clock = 5_000_000_000L

    private fun start(): Long = session.start(++clock)

    private fun stop() = session.stop(++clock)

    /** A report as the app handles it: dropped, or shown and followed. */
    private fun report(id: Long, connected: Boolean): Boolean {
        if (!session.accepts(id, !connected)) return false
        session.follow(id, connected, !connected)
        return true
    }

    @Test
    fun `switching configs, the old VPN's last words don't end the new one`() {
        val old = start()
        assertTrue(report(old, connected = true))
        // A switch is a stop and a start a few ms apart...
        stop()
        val new = start()
        assertTrue(new > old)
        // ...and only then do the app's own "disconnected" and the old
        // VPN's come in, along with a last "connected" of its.
        assertFalse(report(V2raySession.NONE, connected = false))
        assertFalse(report(old, connected = true))
        assertFalse(report(old, connected = false))
        assertTrue("the new session still counts as on", session.isRunning)
        assertTrue(session.isCurrent(new))
        assertTrue(report(new, connected = true))
    }

    @Test
    fun `a VPN that stops by itself is over`() {
        val id = start()
        assertTrue(report(id, connected = true))
        // From the notification's button, another VPN app, or a crash.
        assertTrue(report(id, connected = false))
        assertFalse(session.isRunning)
        assertFalse("a late report doesn't bring it back", report(id, connected = true))
        assertFalse(session.isRunning)
    }

    @Test
    fun `after a stop, the app hears both ends but no late connected`() {
        val first = start()
        val second = start()
        stop()
        assertFalse(session.isRunning)
        // Not even from the one before the last: it isn't a VPN found running.
        assertFalse(report(first, connected = true))
        assertFalse(report(second, connected = true))
        assertTrue("the app's own disconnected", report(V2raySession.NONE, connected = false))
        assertTrue("the VPN's, with why it stopped", report(second, connected = false))
        assertFalse(session.isRunning)
        // One of them still connected is one that missed its stop.
        assertTrue(session.isOver(first))
        assertTrue(session.isOver(second))
    }

    @Test
    fun `a VPN still running when the app's process is new counts as on`() {
        // This process never asked for it.
        val found = clock
        assertFalse(session.isRunning)
        assertFalse(session.isOver(found))
        assertTrue(report(found, connected = true))
        assertTrue(session.isRunning)
        assertTrue(session.isCurrent(found))
        // It can end, and be switched from, like any other.
        val next = start()
        assertFalse(report(found, connected = false))
        assertTrue(session.isCurrent(next))
        assertTrue(session.isOver(found))
    }

    @Test
    fun `a disconnected from a VPN this process never knew changes nothing`() {
        assertTrue(report(clock, connected = false))
        assertFalse(session.isRunning)
    }

    @Test
    fun `a stop ends what was asked for before it, in whatever order they get there`() {
        // The VPN's process keeps its own, told by each stop.
        val vpn = V2raySession()
        val old = start()
        // A switch: the stop before the new start covers only the old one...
        val new = start()
        vpn.stop(session.over())
        assertTrue(vpn.isOver(old))
        assertFalse("...also when the start got there first", vpn.isOver(new))
        // A stop right after a start ends it, though its start comes later.
        stop()
        vpn.stop(session.over())
        assertTrue(vpn.isOver(new))
        // The next one is free to run, whatever old stops still come in.
        val next = start()
        vpn.stop(old)
        assertFalse(vpn.isOver(next))
        assertTrue(vpn.isOver(new))
        assertFalse("no session at all", vpn.isOver(V2raySession.NONE))
    }

    @Test
    fun `sessions are told apart even within one tick of the clock`() {
        val ids = List(3) { session.start(clock) }
        assertEquals(ids.sorted().distinct(), ids)
        session.stop(clock)
        assertTrue(ids.all { session.isOver(it) })
        val after = session.start(clock)
        assertFalse(session.isOver(after))
        assertTrue(session.isCurrent(after))
    }

    @Test
    fun `a change of settings keeps the session, so the VPN's reports still count`() {
        // Patch 8: the running VPN takes the new config, under the session
        // it runs (V2rayConnectionCoordinator.replace sends current()).
        assertEquals(V2raySession.NONE, session.current())
        val running = start()
        assertTrue(report(running, connected = true))
        assertEquals(running, session.current())
        assertTrue(report(running, connected = true))
        // It's gone when the change gets there: its "disconnected" under the
        // same id counts, and ends it.
        assertTrue(report(running, connected = false))
        assertEquals(V2raySession.NONE, session.current())
        assertFalse(session.isRunning())
    }
}
