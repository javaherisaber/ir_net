package com.buildtoapp.ir_net

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.location.LocationManager
import android.provider.Settings
import androidx.core.location.LocationManagerCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Connection shield: whether location services are on, and links to the
 * settings that fix its findings. It never reads a location, so it needs no
 * location permission.
 */
class ShieldLocation(private val context: Context) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isEnabled" -> {
                val manager = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
                result.success(manager?.let { LocationManagerCompat.isLocationEnabled(it) })
            }
            "openLocationSettings" -> result.success(open(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
            "openDateSettings" -> result.success(open(Settings.ACTION_DATE_SETTINGS))
            else -> result.notImplemented()
        }
    }

    private fun open(action: String): Boolean = try {
        context.startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: ActivityNotFoundException) {
        false
    }
}
