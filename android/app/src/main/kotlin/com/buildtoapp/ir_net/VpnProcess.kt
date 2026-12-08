package com.buildtoapp.ir_net

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build

/**
 * Whether flutter_v2ray's VPN process (":RunSoLibV2RayDaemon") is still
 * there, for AndroidVpnEngine's watchdog. Android can kill it (low memory),
 * or the core in it can crash, and then it reports nothing at all, not even
 * that it stopped.
 *
 * Only a process that ended while it still ran the VPN counts as killed.
 * After a normal stop, or after Android gave the VPN to another app, the
 * process stays on, empty, until Android reclaims it, and its own broadcast
 * has already said why the VPN stopped (which can reach IRNet late while
 * IRNet is in the background; restarting then would take the VPN back from
 * the other app).
 */
object VpnProcess {
    private const val SUFFIX = ":RunSoLibV2RayDaemon"

    /** Exit times are wall-clock milliseconds, like the app's. */
    private const val CLOCK_SLACK_MS = 2_000L

    /**
     * "running"; "ended" (it had stopped the VPN first); or "killed", with
     * a "reason" where Android says ("memory", "crash", "anr"). [sinceMs]:
     * when this connection started, so an older process's exit isn't read
     * as this one's.
     */
    fun state(context: Context, sinceMs: Long?): Map<String, Any?> {
        val am = context.getSystemService(ActivityManager::class.java) ?: return mapOf("state" to "running")
        val name = context.packageName + SUFFIX
        // Lists only this app's own processes (Android 5.1+).
        if (am.runningAppProcesses?.any { it.processName == name } != false) return mapOf("state" to "running")
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return mapOf("state" to "killed")
        val exit = try {
            am.getHistoricalProcessExitReasons(context.packageName, 0, 16).firstOrNull {
                it.processName == name && (sinceMs == null || it.timestamp >= sinceMs - CLOCK_SLACK_MS)
            }
        } catch (_: Exception) {
            null
        } ?: return mapOf("state" to "killed")
        // A process running the VPN is a foreground service; an empty one
        // is cached.
        if (exit.importance >= ActivityManager.RunningAppProcessInfo.IMPORTANCE_CACHED) {
            return mapOf("state" to "ended")
        }
        val reason = when (exit.reason) {
            ApplicationExitInfo.REASON_LOW_MEMORY -> "memory"
            ApplicationExitInfo.REASON_CRASH, ApplicationExitInfo.REASON_CRASH_NATIVE -> "crash"
            ApplicationExitInfo.REASON_ANR -> "anr"
            else -> null
        }
        return mapOf("state" to "killed", "reason" to reason)
    }
}
