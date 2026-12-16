package com.buildtoapp.ir_net

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.core.location.LocationManagerCompat
import org.json.JSONObject
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * VPN sharing's own hotspot: Android's local-only hotspot, turned on with
 * sharing so other devices have a network to reach this one on, without the
 * user turning the phone's hotspot on (apps can't). It has no internet of
 * its own: devices go online through the share. Android picks its name and
 * password, new each time it starts; they go into the pairing QR code, and
 * IRNet on the other device joins with them.
 *
 * Runs in [VpnShareService]'s process, whose foreground service keeps it up
 * (the hotspot lasts while the app that asked for it is in the foreground or
 * has a foreground service). Main thread only.
 */
class ShareHotspot(private val context: Context, private val onChange: () -> Unit) {
    companion object {
        private const val TAG = "IRNetShareHotspot"

        /** What Android asks for before an app may start a local hotspot. */
        fun permissions(): Array<String> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else {
            // Android 12 and older: location access (IRNet never reads where
            // the phone is), and the location switch on.
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        }

        fun hasPermission(context: Context): Boolean {
            val needed = when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> Manifest.permission.NEARBY_WIFI_DEVICES
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> Manifest.permission.ACCESS_FINE_LOCATION
                // Android 9 checks the coarse one (asked for with fine).
                else -> Manifest.permission.ACCESS_COARSE_LOCATION
            }
            return ContextCompat.checkSelfPermission(context, needed) == PackageManager.PERMISSION_GRANTED
        }

        /** Android 12 and older start a local hotspot only with location services on. */
        val needsLocation: Boolean get() = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU

        fun locationOn(context: Context): Boolean {
            val manager = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return false
            return LocationManagerCompat.isLocationEnabled(manager)
        }

        val supported: Boolean get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O

        /**
         * Reservations of hotspots that ended. Android closes one it finds
         * unreferenced, and closing any of them turns off the hotspot IRNet
         * runs *now*, without a word to it: one turned on again after the
         * phone's idle timeout went off minutes later (seen on Android 9).
         * So each is closed when its hotspot ends, and kept for as long as
         * this process lives: each time sharing turns on there's a new
         * [ShareHotspot] in the same process.
         */
        private val ended = mutableListOf<WifiManager.LocalOnlyHotspotReservation>()
    }

    private val main = Handler(Looper.getMainLooper())
    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var starting = false
    private var wanted = false

    private fun end(r: WifiManager.LocalOnlyHotspotReservation) {
        ended += r
        try {
            r.close()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Couldn't close the hotspot", e)
        }
    }

    /** For the status JSON: {"state": "off"|"starting"|"on"|"failed", ssid, pass, security, reason}. */
    var state: JSONObject = JSONObject().put("state", "off")
        private set

    private fun set(json: JSONObject) {
        state = json
        onChange()
    }

    private fun failed(reason: String) = set(JSONObject().put("state", "failed").put("reason", reason))

    /** Starts the hotspot unless it's on (or starting), or says why it can't. */
    fun ensure() {
        wanted = true
        if (reservation != null || starting) return
        val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
        when {
            !supported || wifi == null -> return failed("unsupported")
            !hasPermission(context) -> return failed("permission")
            needsLocation && !locationOn(context) -> return failed("location")
            // Without a hotspot beside Wi-Fi, it would take this phone off
            // its Wi-Fi: devices use that Wi-Fi instead.
            onWifiAlone(wifi) -> return failed("wifi")
        }
        starting = true
        set(JSONObject().put("state", "starting"))
        try {
            wifi!!.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
                override fun onStarted(r: WifiManager.LocalOnlyHotspotReservation) {
                    starting = false
                    if (!wanted) {
                        end(r)
                        return
                    }
                    reservation = r
                    val on = describe(r)
                    hotspotInterface()?.let { on.put("iface", it) }
                    Log.i(TAG, "Hotspot on: ${on.optString("ssid")} (${on.optString("iface")})")
                    set(on)
                }

                override fun onStopped() {
                    // Turned off in the system's settings, or by Android.
                    Log.i(TAG, "Hotspot stopped")
                    starting = false
                    reservation?.let { end(it) }
                    reservation = null
                    set(JSONObject().put("state", "off").put("reason", "stopped"))
                }

                override fun onFailed(reason: Int) {
                    Log.w(TAG, "Hotspot failed: $reason")
                    starting = false
                    failed(
                        when (reason) {
                            ERROR_NO_CHANNEL -> "no_channel"
                            // The phone's own hotspot is on (or IRNet wasn't in front).
                            ERROR_INCOMPATIBLE_MODE -> "busy"
                            ERROR_TETHERING_DISALLOWED -> "disallowed"
                            else -> "error"
                        }
                    )
                }
            }, main)
        } catch (e: SecurityException) {
            Log.w(TAG, "Hotspot refused", e)
            starting = false
            failed(if (needsLocation && !locationOn(context)) "location" else "permission")
        } catch (e: RuntimeException) {
            // IllegalStateException: an earlier request is still active.
            Log.w(TAG, "Hotspot failed", e)
            starting = false
            failed("error")
        }
    }

    /** Turns the hotspot off (sharing stopped). */
    fun stop() {
        wanted = false
        starting = false
        reservation?.let { end(it) }
        reservation = null
        if (state.optString("state") != "off") state = JSONObject().put("state", "off")
    }

    private fun onWifiAlone(wifi: WifiManager): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return false
        @Suppress("DEPRECATION")
        val onWifi = cm.allNetworks.any { n ->
            val caps = cm.getNetworkCapabilities(n)
            caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        }
        val alongside = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wifi.isStaApConcurrencySupported
        return onWifi && !alongside
    }

    /**
     * The hotspot's interface, so its address is shown as the hotspot's:
     * phones without a hotspot beside Wi-Fi run it on wlan0, which looks
     * like Wi-Fi by its name. It's up, has a private IPv4 address, and isn't
     * one of Android's networks (a hotspot never is).
     */
    private fun hotspotInterface(): String? = try {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        val networks = cm?.allNetworks?.mapNotNull { cm.getLinkProperties(it)?.interfaceName }?.toSet().orEmpty()
        val wifiLike = Regex("^(wlan|ap|swlan|softap)")
        NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
            .filter { ni ->
                ni.isUp && !ni.isLoopback && ni.name !in networks &&
                    !ni.name.startsWith("tun") && !ni.name.startsWith("rmnet") &&
                    ni.inetAddresses.toList().any { it is Inet4Address && it.isSiteLocalAddress }
            }
            .sortedByDescending { wifiLike.containsMatchIn(it.name) }
            .firstOrNull()?.name
    } catch (e: Exception) {
        Log.w(TAG, "Couldn't find the hotspot's interface", e)
        null
    }

    private fun describe(r: WifiManager.LocalOnlyHotspotReservation): JSONObject {
        var ssid: String? = null
        var pass: String? = null
        var security = "wpa2"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val c = r.softApConfiguration
            ssid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                c.wifiSsid?.toString()?.removeSurrounding("\"")
            } else {
                @Suppress("DEPRECATION")
                c.ssid
            }
            pass = c.passphrase
            security = when (c.securityType) {
                SoftApConfiguration.SECURITY_TYPE_OPEN,
                SoftApConfiguration.SECURITY_TYPE_WPA3_OWE_TRANSITION -> "open"
                SoftApConfiguration.SECURITY_TYPE_WPA3_SAE -> "wpa3"
                // WPA2, and WPA3 transition (WPA2 devices join it too).
                else -> "wpa2"
            }
        } else {
            @Suppress("DEPRECATION")
            val c = r.wifiConfiguration
            ssid = c?.SSID?.removeSurrounding("\"")
            pass = c?.preSharedKey?.removeSurrounding("\"")
            if (pass.isNullOrEmpty()) security = "open"
        }
        if (ssid.isNullOrEmpty()) return JSONObject().put("state", "failed").put("reason", "error")
        return JSONObject()
            .put("state", "on")
            .put("ssid", ssid)
            .put("pass", pass ?: "")
            .put("security", security)
    }
}
