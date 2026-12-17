package com.github.blueboytm.flutter_v2ray.v2ray;

/**
 * IRNet patch 7: tells the VPN's sessions apart.
 *
 * The VPN runs in its own process. The app's commands and the VPN's reports
 * cross between the two as messages, which can come late, overtake each
 * other or (a stop, while that process is only just starting) get lost. A
 * config switch is a stop and a start a few ms apart: the old session's last
 * "disconnected", read as the new session's, made the app take a working VPN
 * for a stopped one, and every check then failed without asking the VPN.
 *
 * So each session has an id, which goes out with its start and comes back in
 * all of its reports. The id is the time it was asked for: a stop ends every
 * session up to its own time, running already or still to come, and none
 * that was asked for later.
 *
 * It also finds a VPN that was already running: Android can restart the
 * app's process while the VPN's own process runs on.
 *
 * Plain Java, so the app's unit tests cover it (V2raySessionTest).
 */
public final class V2raySession {
    /** No session: the "disconnected" the app sends itself. */
    public static final long NONE = 0;

    /** The session this process asked for, or found running. */
    private long current = NONE;

    /** Every session up to this one is over. */
    private long over;

    /**
     * A new session replaces whatever ran; returns its id. [now] is a clock
     * that never goes back and that both processes share (nanoseconds since
     * the phone started).
     */
    public synchronized long start(long now) {
        stop(now - 1);
        current = over + 1;
        return current;
    }

    /** Every session asked for until [now] is over. */
    public synchronized void stop(long now) {
        over = Math.max(now, Math.max(over, current));
        current = NONE;
    }

    /** The session running, or [NONE]. */
    public synchronized long current() {
        return current;
    }

    /** What a stop covers: every session up to this one. */
    public synchronized long over() {
        return over;
    }

    public synchronized boolean isOver(long id) {
        return id != NONE && id <= over;
    }

    public synchronized boolean isRunning() {
        return current != NONE;
    }

    public synchronized boolean isCurrent(long id) {
        return id != NONE && id == current;
    }

    /**
     * Whether a report from session [id] says something about the VPN as it
     * is now. The app's own "disconnected" ([NONE]) is old news once the next
     * session was asked for.
     */
    public synchronized boolean accepts(long id, boolean disconnected) {
        if (current != NONE) return id == current;
        return id == NONE || disconnected || id > over;
    }

    /**
     * Follows a report: the current session that says it stopped (the user
     * stopped it in the notification, say) is over, and a connected one that
     * this process didn't ask for is the current one from now on. Returns
     * whether that changed the current session.
     */
    public synchronized boolean follow(long id, boolean connected, boolean disconnected) {
        if (id == NONE) return false;
        if (disconnected && id == current) {
            stop(id);
            return true;
        }
        if (connected && current == NONE && id > over) {
            current = id;
            return true;
        }
        return false;
    }
}
