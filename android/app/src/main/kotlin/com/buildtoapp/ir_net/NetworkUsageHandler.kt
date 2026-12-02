package com.buildtoapp.ir_net

import android.app.AppOpsManager
import android.app.usage.NetworkStats
import android.app.usage.NetworkStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.ConnectivityManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream

/**
 * Per-app traffic from [NetworkStatsManager] for the Data usage section.
 *
 * Needs the "Usage access" special permission, which only the user can grant
 * in system settings. Android charges traffic that goes through a VPN to the
 * app that generated it, so the VPN app itself only shows its own overhead.
 */
class NetworkUsageHandler(private val context: Context) : MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasUsageAccess" -> result.success(hasUsageAccess())
            "openUsageAccessSettings" -> {
                val intent = Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(intent)
                result.success(null)
            }
            "querySummary" -> {
                val start = (call.argument<Number>("start") ?: 0).toLong()
                val end = (call.argument<Number>("end") ?: System.currentTimeMillis()).toLong()
                // Binder calls into the stats service can be slow: keep them
                // off the UI thread.
                Thread {
                    try {
                        val rows = querySummary(start, end)
                        mainHandler.post { result.success(rows) }
                    } catch (e: SecurityException) {
                        mainHandler.post { result.error("NO_ACCESS", e.message, null) }
                    } catch (e: Exception) {
                        mainHandler.post { result.error("FAILED", e.message, null) }
                    }
                }.start()
            }
            // What the apps behind these uids are called now, for usage that
            // was stored while a name wasn't known ("App 10436").
            "appNames" -> {
                val uids = call.argument<List<Number>>("uids").orEmpty()
                result.success(uids.associate { it.toInt() to describe(it.toInt()).second })
            }
            // Launcher icons (PNG) for the apps in the Data usage list, by
            // the name they are listed under; "package" when it is known.
            "appIcons" -> {
                val apps = call.argument<List<Map<String, Any?>>>("apps").orEmpty()
                val size = (call.argument<Number>("size") ?: 96).toInt().coerceIn(24, 256)
                Thread {
                    val icons = try {
                        appIcons(apps, size)
                    } catch (e: Exception) {
                        emptyMap()
                    }
                    mainHandler.post { result.success(icons) }
                }.start()
            }
            else -> result.notImplemented()
        }
    }

    /** Installed apps by their (lower-case) label, built on first use. */
    @Volatile
    private var packagesByLabel: Map<String, String>? = null

    private fun packageOfLabel(label: String): String? {
        val index = packagesByLabel ?: run {
            val pm = context.packageManager
            val built = HashMap<String, String>()
            for (info in pm.getInstalledApplications(0)) {
                val name = try {
                    pm.getApplicationLabel(info).toString()
                } catch (e: Exception) {
                    continue
                }
                built.putIfAbsent(name.lowercase(), info.packageName)
            }
            built.also { packagesByLabel = it }
        }
        return index[label.lowercase()]
    }

    private fun appIcons(apps: List<Map<String, Any?>>, size: Int): Map<String, ByteArray> {
        val pm = context.packageManager
        val icons = HashMap<String, ByteArray>()
        for (app in apps) {
            val name = app["name"] as? String ?: continue
            // The name is the app's label, or its package when it has none.
            val candidates = listOfNotNull(app["package"] as? String, packageOfLabel(name), name)
            for (pkg in candidates) {
                val icon = try {
                    pm.getApplicationIcon(pkg)
                } catch (e: PackageManager.NameNotFoundException) {
                    continue
                }
                val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
                icon.setBounds(0, 0, size, size)
                icon.draw(Canvas(bitmap))
                val out = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                bitmap.recycle()
                icons[name] = out.toByteArray()
                break
            }
        }
        return icons
    }

    private fun hasUsageAccess(): Boolean {
        val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName
            )
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName
            )
        }
        if (mode == AppOpsManager.MODE_DEFAULT) {
            return context.checkCallingOrSelfPermission(android.Manifest.permission.PACKAGE_USAGE_STATS) ==
                PackageManager.PERMISSION_GRANTED
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    /** Bytes per app (uid) over [start, end) on Wi-Fi, mobile and Ethernet. */
    private fun querySummary(start: Long, end: Long): List<Map<String, Any?>> {
        val manager = context.getSystemService(Context.NETWORK_STATS_SERVICE) as NetworkStatsManager
        val totals = HashMap<Int, LongArray>()
        @Suppress("DEPRECATION")
        val types = intArrayOf(
            ConnectivityManager.TYPE_WIFI,
            ConnectivityManager.TYPE_MOBILE,
            ConnectivityManager.TYPE_ETHERNET,
        )
        for (type in types) {
            val stats = try {
                manager.querySummary(type, null, start, end)
            } catch (e: SecurityException) {
                throw e
            } catch (e: Exception) {
                null // network type not supported on this device
            } ?: continue
            val bucket = NetworkStats.Bucket()
            while (stats.hasNextBucket()) {
                stats.getNextBucket(bucket)
                val sums = totals.getOrPut(bucket.uid) { LongArray(2) }
                sums[0] += bucket.rxBytes
                sums[1] += bucket.txBytes
            }
            stats.close()
        }
        return totals.map { (uid, sums) ->
            val (pkg, name) = describe(uid)
            mapOf("uid" to uid, "package" to pkg, "name" to name, "rx" to sums[0], "tx" to sums[1])
        }
    }

    private fun describe(uid: Int): Pair<String?, String> = when (uid) {
        NetworkStats.Bucket.UID_REMOVED -> null to "Removed apps"
        NetworkStats.Bucket.UID_TETHERING -> null to "Hotspot & tethering"
        Process.SYSTEM_UID -> "android" to "Android system"
        0 -> null to "Android system (root)"
        else -> {
            val pm = context.packageManager
            val pkg = pm.getPackagesForUid(uid)?.firstOrNull()
            val label = pkg?.let {
                try {
                    pm.getApplicationLabel(pm.getApplicationInfo(it, 0)).toString()
                } catch (e: Exception) {
                    null
                }
            }
            pkg to (label ?: pkg ?: "App $uid")
        }
    }
}
