package com.buildtoapp.ir_net

import android.annotation.SuppressLint
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors

/**
 * Logs in to Kerio Control the moment Wi-Fi connects, from inside the app
 * process (it runs with [IpMonitor], so whenever the notification is up).
 *
 * The Dart side can't do this in the background: it only runs while the UI
 * is alive, and its requests follow the default network, which stays on
 * mobile data for as long as Kerio keeps the Wi-Fi without internet. Here
 * the login is sent on the Wi-Fi network itself.
 *
 * Everything runs on the main thread except the login.
 */
@SuppressLint("StaticFieldLeak") // holds the application context only
object KerioAutoLogin {
    private const val TAG = "IRNetKerio"

    /** Where the Dart side keeps its settings (shared_preferences). */
    private const val PREFS = "FlutterSharedPreferences"
    private const val KEY_ADDRESS = "flutter.kerioIP"
    private const val KEY_USERNAME = "flutter.kerioUsername"
    private const val KEY_PASSWORD = "flutter.kerioPassword"
    private const val KEY_AUTO = "flutter.kerioAutoLogin"

    private const val SETTLE_MS = 500L
    private val RETRY_MS = longArrayOf(3_000L, 10_000L, 30_000L)

    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val login = KerioLogin()

    private var app: Context? = null
    private var callback: ConnectivityManager.NetworkCallback? = null

    /** The connected Wi-Fi network, and the login waiting to run on it. */
    private var wifi: Network? = null
    private var pending: Runnable? = null

    fun start(context: Context) {
        if (app != null) return
        val ctx = context.applicationContext
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return
        app = ctx
        val watcher = object : ConnectivityManager.NetworkCallback() {
            // Also reports a Wi-Fi that is already connected, on registration.
            override fun onAvailable(network: Network) {
                main.post { onWifi(network) }
            }

            override fun onLost(network: Network) {
                main.post { onWifiLost(network) }
            }
        }
        try {
            // Every Wi-Fi network, not only the default one.
            cm.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                    .build(),
                watcher,
            )
            callback = watcher
        } catch (e: Exception) {
            Log.w(TAG, "Couldn't watch Wi-Fi", e)
        }
    }

    fun stop() {
        val ctx = app ?: return
        callback?.let {
            try {
                ctx.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(it)
            } catch (_: Exception) {
            }
        }
        callback = null
        cancelPending()
        wifi = null
        app = null
    }

    private fun onWifi(network: Network) {
        if (app == null || network == wifi) return
        wifi = network
        schedule(network, attempt = 0, delayMs = SETTLE_MS)
    }

    private fun onWifiLost(network: Network) {
        if (network != wifi) return
        wifi = null
        cancelPending()
    }

    private fun schedule(network: Network, attempt: Int, delayMs: Long) {
        cancelPending()
        val run = Runnable {
            pending = null
            attempt(network, attempt)
        }
        pending = run
        main.postDelayed(run, delayMs)
    }

    private fun cancelPending() {
        pending?.let { main.removeCallbacks(it) }
        pending = null
    }

    private fun attempt(network: Network, attempt: Int) {
        val ctx = app ?: return
        if (network != wifi) return
        executor.execute {
            // Read each time: the account may have been saved since Wi-Fi connected.
            val account = account(ctx) ?: return@execute
            val preferLan = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getBoolean("flutter.kerioPreferLan", true)
            val outcome = if (preferLan) {
                login.preferLan(account, endpoint = {
                    InetSocketAddress(network.getByName(account.host.removeSurrounding("[", "]")), account.port)
                }) { network.socketFactory.createSocket() }
            } else {
                // Preserve the original background Wi-Fi login behavior.
                login.run(account) { socketOn(network) }
            }
            main.post { finish(network, attempt, outcome) }
        }
    }

    private fun finish(network: Network, attempt: Int, outcome: KerioLoginOutcome) {
        val ctx = app ?: return
        if (network != wifi) return
        when (outcome) {
            KerioLoginOutcome.LoggedIn -> {
                Log.i(TAG, "Logged in to Kerio")
                revalidate(ctx, network)
            }
            KerioLoginOutcome.Rejected -> Log.i(TAG, "Kerio turned the login down")
            is KerioLoginOutcome.Unreachable -> {
                Log.i(TAG, "Kerio login failed: ${outcome.reason}")
                // The gateway may need a moment after Wi-Fi connects.
                if (attempt < RETRY_MS.size) schedule(network, attempt + 1, RETRY_MS[attempt])
            }
        }
    }

    /**
     * A socket on the Wi-Fi network, whichever network is the default. In
     * Xray TUN mode IRNet is inside its own VPN, which Android doesn't let
     * an app step around: the login then takes the default route.
     */
    private fun socketOn(network: Network): Socket = try {
        network.socketFactory.createSocket()
    } catch (e: Exception) {
        Socket()
    }

    /**
     * Android found no internet on this Wi-Fi before the login and would
     * keep using mobile data until its next check: ask it to look again.
     */
    private fun revalidate(ctx: Context, network: Network) {
        try {
            val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return
            val validated = cm.getNetworkCapabilities(network)
                ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
            if (!validated) cm.reportNetworkConnectivity(network, true)
        } catch (e: Exception) {
            Log.w(TAG, "Couldn't ask for a Wi-Fi re-check", e)
        }
    }

    /** The saved account, or null when Kerio isn't set up or auto login is off. */
    private fun account(ctx: Context): KerioAccount? = try {
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_AUTO, true)) {
            null
        } else {
            KerioAccount.parse(
                prefs.getString(KEY_ADDRESS, null),
                prefs.getString(KEY_USERNAME, null),
                prefs.getString(KEY_PASSWORD, null),
            )
        }
    } catch (e: Exception) {
        null
    }
}
