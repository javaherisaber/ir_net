package com.buildtoapp.ir_net

import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import libv2ray.CoreCallbackHandler
import libv2ray.CoreController
import libv2ray.Libv2ray
import org.json.JSONObject
import java.io.File
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Shares IRNet's VPN with nearby devices (lib/v2ray/share): a WireGuard
 * server in a second Xray core, run by this foreground service in its own
 * process (":share") with its own notification. Sharing goes on with the
 * app closed, and a crash here can't take the app or the VPN down with it.
 *
 * The app hands over two configs: one for while IRNet's VPN is on (shared
 * traffic goes into the VPN core's loopback entry) and one for while it's
 * off (this device's connection, or nowhere). The service follows the VPN
 * service's status broadcasts to pick between them, so a VPN turned on or
 * off without the app (Quick Settings, its notification, another VPN app
 * taking over) is followed too. While it runs it also answers the local
 * network's "where is share X?" ([DISCOVERY_PORT]); pairing itself happens
 * in the app, while its code is on screen. When the app asks, it also keeps
 * a hotspot of its own up for the other devices ([ShareHotspot]).
 */
class VpnShareService : Service() {
    companion object {
        private const val TAG = "IRNetShare"
        private const val ACTION_START = "com.buildtoapp.ir_net.share.START"
        private const val ACTION_PAIRING = "com.buildtoapp.ir_net.share.PAIRING"
        private const val ACTION_STOP = "com.buildtoapp.ir_net.share.STOP"
        private const val ACTION_STOP_BUTTON = "com.buildtoapp.ir_net.share.STOP_BUTTON"

        /** Package-only broadcast with the status JSON ("status" extra), for the app. */
        const val STATUS_BROADCAST = "com.buildtoapp.ir_net.share.STATUS"

        private const val NOTIFICATION_ID = 7302
        private const val CHANNEL_ID = "irnet_vpn_share"
        /** The same as lib/v2ray/share (ShareNet.discoveryPort). */
        const val DISCOVERY_PORT = 17831

        /** The VPN service reports every second while connected; silence this long means it's gone. */
        private const val VPN_SILENCE_MS = 5_000L

        /** A VPN state must hold this long before the core switches (mode changes report both). */
        private const val SETTLE_MS = 1_500L

        /** What the app reads back (also after a restart): running, error, stopped by the user. */
        private fun statusFile(context: Context) = File(context.filesDir, "vpn_share_status.json")

        /** The last start request, for Android restarting the service on its own. Holds keys. */
        private fun specFile(context: Context) = File(context.noBackupFilesDir, "vpn_share_spec.json")

        /** Starts sharing, or updates it in place, with [spec] (built by lib/v2ray/share). */
        fun start(context: Context, spec: String) {
            val intent = Intent(context, VpnShareService::class.java).setAction(ACTION_START).putExtra("spec", spec)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        /** Discovery answers devices without a share id until [untilMs] (wall clock), 0 for no longer. */
        fun pairing(context: Context, untilMs: Long) {
            if (!isRunning(context)) return
            context.startService(
                Intent(context, VpnShareService::class.java).setAction(ACTION_PAIRING).putExtra("until", untilMs)
            )
        }

        fun stop(context: Context) {
            specFile(context).delete()
            if (!isRunning(context)) {
                writeStatus(context, JSONObject().put("running", false))
                return
            }
            try {
                context.startService(Intent(context, VpnShareService::class.java).setAction(ACTION_STOP))
            } catch (e: Exception) {
                context.stopService(Intent(context, VpnShareService::class.java))
            }
        }

        /** Whether the service runs, from any of the app's processes. */
        @Suppress("DEPRECATION")
        fun isRunning(context: Context): Boolean {
            val am = context.getSystemService(ActivityManager::class.java) ?: return false
            return try {
                am.getRunningServices(Int.MAX_VALUE).any {
                    it.service.className == VpnShareService::class.java.name && it.started
                }
            } catch (_: Exception) {
                false
            }
        }

        /** The last status, with "running" checked live. */
        fun status(context: Context): Map<String, Any?> {
            val json = try {
                JSONObject(statusFile(context).readText())
            } catch (_: Exception) {
                JSONObject()
            }
            val out = plainMap(json)
            out["running"] = isRunning(context)
            return out
        }

        /** [json] as values a Flutter channel can carry (nested objects as maps). */
        fun plainMap(json: JSONObject): MutableMap<String, Any?> {
            val out = mutableMapOf<String, Any?>()
            for (key in json.keys()) {
                out[key] = when (val v = json.opt(key)) {
                    JSONObject.NULL -> null
                    is JSONObject -> plainMap(v)
                    else -> v
                }
            }
            return out
        }

        /** Forgets "stopped from the notification" once the app has seen it. */
        fun clearStoppedByUser(context: Context) {
            val file = statusFile(context)
            try {
                val json = JSONObject(file.readText())
                if (json.optBoolean("stoppedByUser")) writeStatus(context, json.put("stoppedByUser", false))
            } catch (_: Exception) {
            }
        }

        private fun writeStatus(context: Context, json: JSONObject) {
            json.put("at", System.currentTimeMillis())
            try {
                val file = statusFile(context)
                val tmp = File(file.parentFile, file.name + ".tmp")
                tmp.writeText(json.toString())
                tmp.renameTo(file)
            } catch (e: Exception) {
                Log.w(TAG, "Couldn't save the status", e)
            }
            context.sendBroadcast(Intent(STATUS_BROADCAST).setPackage(context.packageName).putExtra("status", json.toString()))
        }

        /** Only devices on this hotspot or Wi-Fi (or this device) are answered. */
        fun isLocal(a: InetAddress): Boolean =
            a.isLoopbackAddress || a.isLinkLocalAddress || a.isSiteLocalAddress ||
                (a is Inet6Address && (a.address[0].toInt() and 0xfe) == 0xfc)
    }

    /** One start request from the app. */
    private class Spec(json: JSONObject) {
        val configOn: String = json.getString("configOn")
        val configOff: String = json.getString("configOff")
        val vpnOn: Boolean = json.optBoolean("vpnOn")
        val hostId: String = json.getString("hostId")
        val hostName: String = json.optString("hostName", "")
        val port: Int = json.getInt("port")
        val title: String = json.optString("title", "Sharing your VPN")
        val textOn: String = json.optString("textOn", "")
        val textOff: String = json.optString("textOff", "")
        val stopLabel: String = json.optString("stopLabel", "Stop sharing")

        /** Turn on IRNet's own hotspot (Android's local-only hotspot) for the other devices. */
        val hotspot: Boolean = json.optBoolean("hotspot")
    }

    private val main = Handler(Looper.getMainLooper())

    /** Core starts and stops: never on the main thread (they block while Go holds its lock). */
    private val executor = Executors.newSingleThreadExecutor { r -> Thread(r, "IRNetShareCore").apply { isDaemon = true } }

    private val core: CoreController by lazy {
        Libv2ray.initCoreEnv(filesDir.absolutePath, "")
        Libv2ray.newCoreController(object : CoreCallbackHandler {
            override fun startup(): Long = 0
            override fun shutdown(): Long = 0
            override fun onEmitStatus(code: Long, message: String?): Long = 0
        })
    }

    /** Executor thread only: the config the core runs now. */
    private var runningConfig: String? = null

    @Volatile
    private var spec: Spec? = null

    @Volatile
    private var pairingUntil = 0L

    /** The state the core follows, and the latest one reported (applied after [SETTLE_MS]). */
    private var vpnOn = false
    private var observed = false
    private var lastVpnReport = 0L
    private var error: String? = null
    private var stoppedByUser = false
    private var responder: Responder? = null
    private val ownHotspot by lazy { ShareHotspot(this) { publish() } }

    private val settle = Runnable {
        if (observed != vpnOn) {
            vpnOn = observed
            Log.i(TAG, "IRNet's VPN is ${if (vpnOn) "on" else "off"}")
            applyCore()
        }
    }

    private val watchdog = object : Runnable {
        override fun run() {
            if (observed && SystemClock.elapsedRealtime() - lastVpnReport > VPN_SILENCE_MS) {
                lastVpnReport = 0L
                observe(false)
            }
            main.postDelayed(this, 2_000L)
        }
    }

    private val vpnStatus = object : BroadcastReceiver() {
        override fun onReceive(c: Context, intent: Intent) {
            @Suppress("DEPRECATION")
            when (intent.getSerializableExtra("STATE")?.toString()) {
                "V2RAY_CONNECTED" -> {
                    lastVpnReport = SystemClock.elapsedRealtime()
                    observe(true)
                }
                "V2RAY_DISCONNECTED" -> observe(false)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        // Promptly, as Android requires; the text follows once there's a spec.
        promote(notification())
        ContextCompat.registerReceiver(
            this, vpnStatus, IntentFilter("V2RAY_CONNECTION_INFO"), ContextCompat.RECEIVER_NOT_EXPORTED
        )
        main.postDelayed(watchdog, 2_000L)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> intent.getStringExtra("spec")?.let { begin(it, save = true) }
            ACTION_PAIRING -> pairingUntil = intent.getLongExtra("until", 0L)
            ACTION_STOP -> finish(byUser = false)
            ACTION_STOP_BUTTON -> finish(byUser = true)
            // Restarted by Android after its process was killed: go on as before.
            null -> {
                val saved = try {
                    specFile(this).readText()
                } catch (_: Exception) {
                    null
                }
                if (saved == null) finish(byUser = false) else begin(saved, save = false)
            }
        }
        return START_STICKY
    }

    private fun begin(text: String, save: Boolean) {
        val s = try {
            Spec(JSONObject(text))
        } catch (e: Exception) {
            Log.e(TAG, "Bad share spec", e)
            error = "Bad settings from the app"
            publish()
            return
        }
        if (save) {
            try {
                specFile(this).writeText(text)
            } catch (e: Exception) {
                Log.w(TAG, "Couldn't save the share spec", e)
            }
        }
        spec = s
        stoppedByUser = false
        // The VPN service's own reports win; without recent ones (the VPN is
        // off, or the service just started) the app's view is the best there is.
        val now = SystemClock.elapsedRealtime()
        if (lastVpnReport == 0L || now - lastVpnReport > VPN_SILENCE_MS) {
            main.removeCallbacks(settle)
            vpnOn = s.vpnOn
            observed = s.vpnOn
            lastVpnReport = if (s.vpnOn) now else 0L
        }
        if (responder == null) responder = Responder().also { it.start() }
        if (s.hotspot) ownHotspot.ensure() else ownHotspot.stop()
        applyCore()
    }

    /** Runs the config for the current VPN state, unless it already runs. */
    private fun applyCore() {
        val s = spec ?: return
        val want = if (vpnOn) s.configOn else s.configOff
        publish()
        executor.execute {
            if (want == runningConfig && core.isRunning) return@execute
            val failure = try {
                if (core.isRunning) core.stopLoop()
                runningConfig = null
                core.startLoop(want, 0)
                if (!core.isRunning) throw IllegalStateException("The share core didn't start")
                runningConfig = want
                null
            } catch (t: Throwable) {
                Log.e(TAG, "Share core failed", t)
                t.message ?: t.toString()
            }
            main.post {
                if (spec !== s) return@post
                error = failure
                publish()
            }
        }
    }

    private fun finish(byUser: Boolean) {
        stoppedByUser = byUser
        spec = null
        ownHotspot.stop()
        specFile(this).delete()
        writeStatus(this, JSONObject().put("running", false).put("stoppedByUser", byUser))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        ownHotspot.stop()
        try {
            unregisterReceiver(vpnStatus)
        } catch (_: Exception) {
        }
        responder?.close()
        responder = null
        executor.execute {
            try {
                if (core.isRunning) core.stopLoop()
            } catch (t: Throwable) {
                Log.w(TAG, "Couldn't stop the share core", t)
            }
            runningConfig = null
        }
        executor.shutdown()
        try {
            executor.awaitTermination(3, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** Status file, broadcast and notification, from the current state. */
    private fun publish() {
        val s = spec ?: return
        writeStatus(
            this,
            JSONObject()
                .put("running", true)
                .put("vpnOn", vpnOn)
                .put("error", error ?: JSONObject.NULL)
                .put("stoppedByUser", stoppedByUser)
                .put("hostId", s.hostId)
                // Its name and password, for the pairing QR code.
                .put("hotspot", ownHotspot.state)
        )
        val manager = getSystemService(NotificationManager::class.java)
        manager?.notify(NOTIFICATION_ID, notification())
    }

    private fun promote(n: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, n)
        }
    }

    private fun notification(): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && manager?.getNotificationChannel(CHANNEL_ID) == null) {
            val channel = NotificationChannel(CHANNEL_ID, "VPN sharing", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Shown while this device shares its VPN with other devices"
                setShowBadge(false)
            }
            manager?.createNotificationChannel(channel)
        }
        val s = spec
        val text = when {
            s == null -> "Starting…"
            error != null -> "Couldn't share: $error"
            vpnOn -> s.textOn
            else -> s.textOff
        }
        val launch = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
        }
        val immutable = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(this, 0, launch, immutable)
        val stop = PendingIntent.getService(
            this, 1, Intent(this, VpnShareService::class.java).setAction(ACTION_STOP_BUTTON), immutable
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_share)
            .setContentTitle(s?.title ?: "Sharing your VPN")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setContentIntent(open)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, s?.stopLabel ?: "Stop sharing", stop)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
    }

    /** VPN reports, debounced (see [SETTLE_MS]). */
    private fun observe(on: Boolean) {
        if (on == observed) return
        observed = on
        main.removeCallbacks(settle)
        main.postDelayed(settle, SETTLE_MS)
    }

    /**
     * Answers {"t":"find","v":1[,"id":share]} with where this share is
     * ({"t":"here",...}, the format of lib/v2ray/share/share_pairing.dart's
     * ShareResponder): always for its own id, and without one only while a
     * pairing code is on screen.
     */
    private inner class Responder : Thread("IRNetShareDiscovery") {
        @Volatile
        private var socket: DatagramSocket? = null

        @Volatile
        private var closed = false

        override fun run() {
            try {
                val s = DatagramSocket(null).apply {
                    reuseAddress = true
                    broadcast = true
                    bind(InetSocketAddress(DISCOVERY_PORT))
                }
                socket = s
                if (closed) s.close()
                val buffer = ByteArray(1500)
                while (!closed) {
                    val packet = DatagramPacket(buffer, buffer.size)
                    s.receive(packet)
                    if (packet.length > 1024 || !isLocal(packet.address)) continue
                    val reply = answer(String(packet.data, 0, packet.length, Charsets.UTF_8)) ?: continue
                    val bytes = reply.toByteArray(Charsets.UTF_8)
                    s.send(DatagramPacket(bytes, bytes.size, packet.address, packet.port))
                }
            } catch (e: Exception) {
                if (!closed) Log.w(TAG, "Discovery stopped", e)
            } finally {
                socket?.close()
            }
        }

        private fun answer(text: String): String? {
            val s = spec ?: return null
            return try {
                val m = JSONObject(text)
                if (m.optString("t") != "find") return null
                val wanted = if (m.isNull("id")) null else m.optString("id")
                val pairing = System.currentTimeMillis() < pairingUntil
                if (wanted != s.hostId && !(wanted == null && pairing)) return null
                JSONObject()
                    .put("t", "here")
                    .put("v", 1)
                    .put("id", s.hostId)
                    .put("name", s.hostName)
                    .put("wg", s.port)
                    .put("pairing", pairing)
                    .toString()
            } catch (_: Exception) {
                null
            }
        }

        fun close() {
            closed = true
            socket?.close()
        }
    }
}
