package com.buildtoapp.ir_net

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.location.LocationManagerCompat
import androidx.core.os.CancellationSignal
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** One coarse network-provider fix. No GPS, service or background permission. */
class ShieldLocation(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object { const val REQUEST = 1403 }
    private val handler = Handler(Looper.getMainLooper())
    private var permission: MethodChannel.Result? = null
    private var signal: CancellationSignal? = null
    private var reading: MethodChannel.Result? = null
    private val timeout = Runnable { cancel() }

    private fun allowed() = ContextCompat.checkSelfPermission(activity, Manifest.permission.ACCESS_COARSE_LOCATION) ==
        PackageManager.PERMISSION_GRANTED

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestPermission" -> {
                if (allowed() || permission != null) result.success(allowed())
                else {
                    permission = result
                    ActivityCompat.requestPermissions(activity, arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION), REQUEST)
                }
            }
            "read" -> read(result)
            "cancel" -> { cancel(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    fun permissionResult() { permission?.success(allowed()); permission = null }

    @Suppress("MissingPermission")
    private fun read(result: MethodChannel.Result) {
        cancel()
        if (!allowed()) { result.success(null); return }
        val manager = activity.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        reading = result
        try {
            val provider = LocationManager.NETWORK_PROVIDER
            if (!manager.isProviderEnabled(provider)) { cancel(); return }
            val cached = manager.getLastKnownLocation(provider)
            if (cached != null && System.currentTimeMillis() - cached.time in 0L until 7200000L) {
                finish(cached)
                return
            }
            val token = CancellationSignal()
            signal = token
            handler.postDelayed(timeout, 10000)
            LocationManagerCompat.getCurrentLocation(manager, provider, token, ContextCompat.getMainExecutor(activity)) {
                if (signal === token) finish(it)
            }
        } catch (_: RuntimeException) { cancel() }
    }

    private fun finish(location: Location?) {
        handler.removeCallbacks(timeout)
        signal = null
        reading?.success(location?.takeIf { it.hasAccuracy() }?.let {
            mapOf("lat" to it.latitude, "lon" to it.longitude, "accuracy" to it.accuracy.toDouble(), "time" to it.time)
        })
        reading = null
    }

    fun cancel() {
        val token = signal
        finish(null)
        token?.cancel()
    }

    fun close() { cancel(); permission?.success(false); permission = null }
}
