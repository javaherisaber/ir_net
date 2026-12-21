package com.buildtoapp.ir_net

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.github.blueboytm.flutter_v2ray.v2ray.utils.ShareWifiNetwork
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.net.Inet4Address

/**
 * VPN sharing's native side for the app (channel "ir_net/lan_share"):
 * starts, updates and stops [VpnShareService], reads its status, and the
 * bits Dart can't get on Android: the device's name, hotspot settings, the
 * permission IRNet's own hotspot needs ([ShareHotspot]), and joining another
 * device's hotspot to pair with it ([ShareWifiNetwork]).
 */
class LanShare(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        const val REQUEST = 1405
    }

    private val context: Context = activity.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private var pendingAccess: MethodChannel.Result? = null

    /** Joining another device's hotspot to pair: the join, its answer, and the network the app is bound to. */
    private var joining: ShareWifiNetwork? = null
    private var joinResult: MethodChannel.Result? = null
    private var boundNetwork: Network? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "deviceName" -> result.success(deviceName())
            "openHotspotSettings" -> result.success(openHotspotSettings())
            "hotspotAccess" -> hotspotAccess(call.argument<Boolean>("request") == true, result)
            "openLocationSettings" -> result.success(open(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)))
            "openAppSettings" -> result.success(
                open(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
            )
            "joinWifi" -> joinWifi(call, result)
            "handOverWifi" -> handOverWifi(result)
            "releaseWifi" -> {
                releaseWifi(forget = call.argument<Boolean>("forget") != false)
                result.success(null)
            }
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

    private fun open(intent: Intent): Boolean = try {
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: Exception) {
        false
    }

    // ───────────────────────────── IRNet's own hotspot ─────────────────────────────

    /** Whether IRNet may start its hotspot: the permission, and on Android 12 and older the location switch. */
    private fun accessState(asked: Boolean): Map<String, Any?> {
        val permission = when {
            ShareHotspot.hasPermission(context) -> "granted"
            !asked -> "notDetermined"
            ShareHotspot.permissions().any { ActivityCompat.shouldShowRequestPermissionRationale(activity, it) } -> "denied"
            // Denied for good: only the app's settings can change it now.
            else -> "blocked"
        }
        return mapOf(
            "supported" to ShareHotspot.supported,
            "permission" to permission,
            "needsLocation" to ShareHotspot.needsLocation,
            "locationOn" to ShareHotspot.locationOn(context),
        )
    }

    private fun hotspotAccess(request: Boolean, result: MethodChannel.Result) {
        if (!request || !ShareHotspot.supported || ShareHotspot.hasPermission(context) || pendingAccess != null) {
            result.success(accessState(asked = false))
            return
        }
        pendingAccess = result
        ActivityCompat.requestPermissions(activity, ShareHotspot.permissions(), REQUEST)
    }

    /** From MainActivity.onRequestPermissionsResult. */
    fun permissionResult() {
        val result = pendingAccess ?: return
        pendingAccess = null
        result.success(accessState(asked = true))
    }

    // ───────────────────────────── joining another device's hotspot ─────────────────────────────

    /**
     * Joins the sharing device's hotspot (Android asks the user on 10 and
     * later) and binds the app to it, so pairing reaches that device; it
     * has no internet, so Android wouldn't send anything there by itself.
     */
    private fun joinWifi(call: MethodCall, result: MethodChannel.Result) {
        val ssid = call.argument<String>("ssid")
        if (ssid.isNullOrEmpty()) {
            result.error("bad_args", "Missing ssid", null)
            return
        }
        releaseWifi(forget = true)
        joinResult = result
        val join = ShareWifiNetwork(
            context, ssid, call.argument<String>("pass"), call.argument<String>("security"),
            call.argument<List<String>>("targets") ?: emptyList(), main,
            object : ShareWifiNetwork.Callback {
                override fun onAvailable(network: Network, link: LinkProperties?) {
                    bind(network)
                    answer(
                        mapOf(
                            "joined" to true,
                            "addresses" to (link?.linkAddresses ?: emptyList())
                                .filter { it.address is Inet4Address }
                                .map { "${it.address.hostAddress}/${it.prefixLength}" },
                            "gateway" to ShareWifiNetwork.gateway(link)?.hostAddress,
                        )
                    )
                }

                override fun onLost(network: Network) {
                    if (network == boundNetwork) unbind()
                }

                override fun onFailed(reason: String) {
                    answer(mapOf("joined" to false, "reason" to reason))
                    releaseWifi(forget = true)
                }
            },
        )
        joining = join
        join.start(call.argument<Int>("timeoutMs") ?: 60_000)
    }

    private fun answer(value: Map<String, Any?>) {
        val r = joinResult ?: return
        joinResult = null
        r.success(value)
    }

    private fun bind(network: Network) {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return
        if (cm.bindProcessToNetwork(network)) boundNetwork = network
    }

    private fun unbind() {
        if (boundNetwork == null) return
        boundNetwork = null
        context.getSystemService(ConnectivityManager::class.java)?.bindProcessToNetwork(null)
    }

    /**
     * Paired: the VPN joins the hotspot next, from its own process. On
     * Android 10 and later IRNet lets go of it first, and answers once the
     * phone has left it: while both ask for it, Android 16 gives them one
     * connection, ends that when IRNet lets go, and never joins again for
     * the VPN. On Android 9 and older the phone stays on it ([releaseWifi]).
     */
    private fun handOverWifi(result: MethodChannel.Result) {
        val network = boundNetwork
        unbind()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.success(null)
            return
        }
        releaseWifi(forget = true)
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val until = SystemClock.elapsedRealtime() + 3_000
        fun check() {
            val left = network == null || cm?.getNetworkCapabilities(network) == null
            if (left || SystemClock.elapsedRealtime() >= until) {
                result.success(null)
            } else {
                main.postDelayed({ check() }, 50)
            }
        }
        check()
    }

    /**
     * Lets the hotspot go. After pairing, [forget] false keeps the network
     * Android 9 and older saved for it: the VPN uses it next, and removes
     * it when it stops.
     */
    private fun releaseWifi(forget: Boolean) {
        unbind()
        joining?.release(forget)
        joining = null
        answer(mapOf("joined" to false, "reason" to "cancelled"))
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
                    events.success(VpnShareService.plainMap(JSONObject(text)))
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
