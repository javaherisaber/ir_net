package com.buildtoapp.ir_net

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

/**
 * VPN sharing's native side for the app (channel "ir_net/lan_share"):
 * starts, updates and stops [VpnShareService], reads its status, and the
 * bits Dart can't get on Android (the device's name, hotspot settings).
 */
class LanShare(private val context: Context) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "deviceName" -> result.success(deviceName())
            "openHotspotSettings" -> result.success(openHotspotSettings())
            "start" -> {
                val spec = call.argument<String>("spec")
                if (spec == null) {
                    result.error("bad_args", "Missing spec", null)
                    return
                }
                try {
                    VpnShareService.start(context, spec)
                    result.success(true)
                } catch (e: Exception) {
                    // Android 12+ refuses foreground services started from the background.
                    Log.w("IRNetShare", "Couldn't start sharing", e)
                    result.error("start_failed", e.message ?: e.toString(), null)
                }
            }
            "pairing" -> {
                VpnShareService.pairing(context, call.argument<Number>("until")?.toLong() ?: 0L)
                result.success(null)
            }
            "stop" -> {
                VpnShareService.stop(context)
                result.success(null)
            }
            "status" -> result.success(VpnShareService.status(context))
            "clearStoppedByUser" -> {
                VpnShareService.clearStoppedByUser(context)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** The name the user gave the phone ("Galaxy S25 Ultra"), else its model. */
    private fun deviceName(): String {
        val named = try {
            Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
        } catch (_: Exception) {
            null
        }
        if (!named.isNullOrBlank()) return named.trim()
        val model = Build.MODEL ?: "Android"
        val maker = Build.MANUFACTURER ?: ""
        return if (maker.isEmpty() || model.startsWith(maker, ignoreCase = true)) model
        else "${maker.replaceFirstChar { it.uppercase() }} $model"
    }

    /**
     * Apps can't turn the hotspot on, so this opens its settings: Android
     * has no public intent for that page, so the known screens are tried,
     * then the network settings.
     */
    private fun openHotspotSettings(): Boolean {
        val candidates = listOf(
            Intent().setComponent(ComponentName("com.android.settings", "com.android.settings.Settings\$TetherSettingsActivity")),
            Intent().setComponent(ComponentName("com.android.settings", "com.android.settings.TetherSettings")),
            Intent("android.settings.TETHER_SETTINGS"),
            Intent(Settings.ACTION_WIRELESS_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        for (intent in candidates) {
            try {
                context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return true
            } catch (_: Exception) {
            }
        }
        return false
    }
}

/** [VpnShareService]'s status as it changes (channel "ir_net/lan_share_status"). */
class LanShareStatusStream(private val context: Context) : EventChannel.StreamHandler {
    private var receiver: BroadcastReceiver? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        onCancel(null)
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                val text = intent.getStringExtra("status") ?: return
                try {
                    val json = JSONObject(text)
                    val map = mutableMapOf<String, Any?>()
                    for (key in json.keys()) map[key] = json.opt(key).takeUnless { it == JSONObject.NULL }
                    events.success(map)
                } catch (e: Exception) {
                    Log.w("IRNetShare", "Bad status broadcast", e)
                }
            }
        }
        ContextCompat.registerReceiver(
            context, r, IntentFilter(VpnShareService.STATUS_BROADCAST), ContextCompat.RECEIVER_NOT_EXPORTED
        )
        receiver = r
    }

    override fun onCancel(arguments: Any?) {
        receiver?.let {
            try {
                context.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        receiver = null
    }
}
