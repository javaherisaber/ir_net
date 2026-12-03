package com.buildtoapp.ir_net

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The Call quality section's native side ("ir_net/media"): the microphone
 * permission (the camera plugin asks for the camera itself), the app's
 * settings page, and the names of the current audio route.
 */
class MediaAccess(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object { const val REQUEST = 1404 }

    private var pending: Pair<String, MethodChannel.Result>? = null

    private fun permissionOf(kind: String?) = when (kind) {
        "microphone" -> Manifest.permission.RECORD_AUDIO
        "camera" -> Manifest.permission.CAMERA
        else -> null
    }

    private fun granted(permission: String) =
        ContextCompat.checkSelfPermission(activity, permission) == PackageManager.PERMISSION_GRANTED

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "permission" -> permission(call.argument<String>("kind"), call.argument<Boolean>("request") == true, result)
            "openSettings" -> {
                val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                result.success(runCatching { activity.startActivity(intent) }.isSuccess)
            }
            "audioRoute" -> result.success(audioRoute())
            "outputLevel" -> result.success(outputLevel())
            else -> result.notImplemented()
        }
    }

    private fun permission(kind: String?, request: Boolean, result: MethodChannel.Result) {
        val permission = permissionOf(kind)
        when {
            permission == null || granted(permission) -> result.success("granted")
            !request -> result.success("notDetermined")
            pending != null -> result.success("notDetermined")
            else -> {
                pending = permission to result
                ActivityCompat.requestPermissions(activity, arrayOf(permission), REQUEST)
            }
        }
    }

    /** From MainActivity.onRequestPermissionsResult. */
    fun permissionResult() {
        val (permission, result) = pending ?: return
        pending = null
        result.success(if (granted(permission)) "granted" else "denied")
    }

    /** The media volume (what the checks play at) and whether it's muted. */
    private fun outputLevel(): Map<String, Any> {
        val audio = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        val level = mutableMapOf<String, Any>(
            "muted" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && audio.isStreamMute(AudioManager.STREAM_MUSIC)),
        )
        if (max > 0) level["volume"] = audio.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / max
        return level
    }

    /**
     * What a recording and a sound would use right now: a wired or USB headset
     * takes over both; Bluetooth takes over the sound (its microphone is only
     * used in calls); otherwise the phone's own.
     */
    private fun audioRoute(): Map<String, String> {
        val audio = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        fun name(device: AudioDeviceInfo, fallback: String) =
            device.productName?.toString()?.takeIf { it.isNotBlank() && it != Build.MODEL } ?: fallback
        val outputs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val inputs = audio.getDevices(AudioManager.GET_DEVICES_INPUTS)
        val wiredTypes = setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_USB_HEADSET)
        val output = outputs.firstOrNull { it.type in wiredTypes }?.let { name(it, "Headphones") }
            ?: outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP }?.let { name(it, "Bluetooth") }
            ?: "Phone speaker"
        val input = inputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET || it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
            ?.let { name(it, "Headset microphone") }
            ?: "Phone microphone"
        return mapOf("input" to input, "output" to output)
    }
}
