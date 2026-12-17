package com.github.blueboytm.flutter_v2ray.v2ray;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import com.github.blueboytm.flutter_v2ray.v2ray.services.V2rayProxyOnlyService;
import com.github.blueboytm.flutter_v2ray.v2ray.services.V2rayVPNService;
import com.github.blueboytm.flutter_v2ray.v2ray.utils.AppConfigs;
import com.github.blueboytm.flutter_v2ray.v2ray.utils.V2rayConfig;

/**
 * Coordinates session transitions in the Flutter process. Android services run
 * in a separate process; their onDestroy() must finish before the next core
 * can start. Commands are serialized on the main looper and duplicate starts
 * are ignored.
 */
public final class V2rayConnectionCoordinator {
    public static final String ACTION_DAEMON_STOPPED =
            "com.github.blueboytm.flutter_v2ray.DAEMON_STOPPED";
    public static final String ACTION_STOP_DAEMON =
            "com.github.blueboytm.flutter_v2ray.STOP_DAEMON";
    public static final String EXTRA_DAEMON = "DAEMON";
    /**
     * IRNet patch 7: in a status report, the V2raySession it's about; in a
     * stop, the last one it ends.
     */
    public static final String EXTRA_SESSION = "SESSION";
    public static final String DAEMON_VPN = "VPN";
    public static final String DAEMON_PROXY = "PROXY";

    private static final String TAG = "V2RAY_SESSION";
    private static final Handler HANDLER = new Handler(Looper.getMainLooper());
    private static final long STOP_TIMEOUT_MS = 25000L;

    /** IRNet patch 7: the session asked for, told apart from older ones. */
    private static final V2raySession SESSION = new V2raySession();
    /** IRNet patch 7: counts starts and stops, for a stop's late fallback. */
    private static int commands;
    private static String requestedSignature;
    private static volatile AppConfigs.V2RAY_CONNECTION_MODES requestedMode;
    private static boolean awaitingVpn;
    private static boolean awaitingProxy;
    private static BroadcastReceiver stoppedReceiver;
    private static Context receiverContext;
    private static Runnable pendingStart;
    private static Runnable stopTimeout;

    private V2rayConnectionCoordinator() {}

    public static boolean isRequestedRunning() {
        return SESSION.isRunning();
    }

    public static void start(Context context, V2rayConfig config,
                             AppConfigs.V2RAY_CONNECTION_MODES mode,
                             String signature) {
        final Context appContext = context.getApplicationContext();
        HANDLER.post(() -> {
            if (SESSION.isRunning() && mode == requestedMode &&
                    signature.equals(requestedSignature)) {
                Log.i(TAG, "Duplicate connect ignored for " + mode);
                return;
            }
            commands++;
            final long session = SESSION.start(SystemClock.elapsedRealtimeNanos());
            config.SESSION = session;
            requestedMode = mode;
            requestedSignature = signature;
            Log.i(TAG, "Starting transition to " + mode);

            // Do not use a stale, broadcast-backed connected state to decide
            // which daemon is active. Stop both possible daemon services.
            stopBothAndThen(appContext, () -> {
                if (!SESSION.isCurrent(session)) return;
                AppConfigs.V2RAY_CONNECTION_MODE = mode;
                AppConfigs.V2RAY_CONFIG = config;
                Intent startIntent = new Intent(appContext,
                        mode == AppConfigs.V2RAY_CONNECTION_MODES.VPN_TUN
                                ? V2rayVPNService.class : V2rayProxyOnlyService.class);
                startIntent.putExtra("COMMAND", AppConfigs.V2RAY_SERVICE_COMMANDS.START_SERVICE);
                startIntent.putExtra("V2RAY_CONFIG", config);
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        appContext.startForegroundService(startIntent);
                    } else {
                        appContext.startService(startIntent);
                    }
                    Log.i(TAG, "Start request dispatched for " + mode);
                } catch (RuntimeException e) {
                    Log.e(TAG, "Unable to start service for " + mode, e);
                    SESSION.stop(session);
                    requestedSignature = null;
                    AppConfigs.V2RAY_CONFIG = null;
                    AppConfigs.V2RAY_STATE = AppConfigs.V2RAY_STATES.V2RAY_DISCONNECTED;
                }
            });
        });
    }

    /**
     * IRNet patch 8: gives [config] to the VPN that is running, which switches
     * to it without going down (V2rayVPNService.replace). start() would stop
     * it first, and every app would be outside the VPN until the new one is
     * up. Without a running VPN the service answers DISCONNECTED for this
     * config's request, and the caller starts it the normal way.
     *
     * No new session (patch 7): the VPN goes on with the one it runs, and a
     * new one would make its reports look old. The config carries the session
     * followed here, for the service's DISCONNECTED when it has none to keep.
     */
    public static void replace(Context context, V2rayConfig config) {
        final Context appContext = context.getApplicationContext();
        HANDLER.post(() -> {
            clearStopWait();
            config.SESSION = SESSION.current();
            requestedMode = AppConfigs.V2RAY_CONNECTION_MODES.VPN_TUN;
            // The VPN may turn it down, or be gone: a start() with the same
            // config that follows is not a duplicate.
            requestedSignature = null;
            AppConfigs.V2RAY_CONNECTION_MODE = requestedMode;
            AppConfigs.V2RAY_CONFIG = config;
            Intent intent = new Intent(appContext, V2rayVPNService.class);
            intent.putExtra("COMMAND", AppConfigs.V2RAY_SERVICE_COMMANDS.START_SERVICE);
            intent.putExtra("V2RAY_CONFIG", config);
            intent.putExtra(V2rayVPNService.EXTRA_REPLACE, true);
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    appContext.startForegroundService(intent);
                } else {
                    appContext.startService(intent);
                }
                Log.i(TAG, "Replacement dispatched to the running VPN");
            } catch (RuntimeException e) {
                // The VPN goes on with its config; the caller times out.
                Log.e(TAG, "Unable to reach the running VPN", e);
            }
        });
    }

    public static void stop(Context context) {
        final Context appContext = context.getApplicationContext();
        HANDLER.post(() -> {
            final int command = ++commands;
            SESSION.stop(SystemClock.elapsedRealtimeNanos());
            requestedSignature = null;
            requestedMode = null;
            pendingStart = null;
            clearStopWait();
            AppConfigs.V2RAY_CONFIG = null;
            AppConfigs.V2RAY_STATE = AppConfigs.V2RAY_STATES.V2RAY_DISCONNECTED;
            Log.i(TAG, "Stopping both daemon services");
            // Show the disconnect immediately in Flutter; the native Go
            // shutdown can still be cleaning up an in-flight delay request.
            Intent disconnected = new Intent("V2RAY_CONNECTION_INFO");
            disconnected.setPackage(appContext.getPackageName());
            disconnected.putExtra("STATE", AppConfigs.V2RAY_STATES.V2RAY_DISCONNECTED);
            disconnected.putExtra("DURATION", "00:00:00");
            disconnected.putExtra("UPLOAD_SPEED", 0L);
            disconnected.putExtra("DOWNLOAD_SPEED", 0L);
            disconnected.putExtra("UPLOAD_TRAFFIC", 0L);
            disconnected.putExtra("DOWNLOAD_TRAFFIC", 0L);
            appContext.sendBroadcast(disconnected);
            // stopService() alone can wait indefinitely for onDestroy() if
            // the daemon main thread is blocked in a native call.
            // Send a direct command to receivers bound to dedicated HandlerThreads.
            requestDirectStop(appContext);
            HANDLER.postDelayed(() -> {
                // IRNet patch 7: not once anything was started since. It
                // would stop that one (a start stops what ran itself).
                if (command == commands) {
                    Log.i(TAG, "Stop fallback: stopService for both daemons");
                    appContext.stopService(new Intent(appContext, V2rayVPNService.class));
                    appContext.stopService(new Intent(appContext, V2rayProxyOnlyService.class));
                }
            }, 1200L);
        });
    }

    private static void requestDirectStop(Context context) {
        for (String mode : new String[]{"VPN_TUN", "PROXY_ONLY"}) {
            Intent request = new Intent(ACTION_STOP_DAEMON);
            request.setPackage(context.getPackageName());
            request.putExtra("MODE", mode);
            // IRNet patch 7: not the session asked for next, which this
            // would end too if its start overtook it.
            request.putExtra(EXTRA_SESSION, SESSION.over());
            context.sendBroadcast(request);
        }
    }

    /**
     * IRNet patch 7: whether a V2RAY_CONNECTION_INFO broadcast is about the
     * VPN as it is now, not a late one from the session before.
     */
    public static boolean acceptsStatus(Intent status) {
        return SESSION.accepts(status.getLongExtra(EXTRA_SESSION, V2raySession.NONE),
                status.getSerializableExtra("STATE") == AppConfigs.V2RAY_STATES.V2RAY_DISCONNECTED);
    }

    /**
     * IRNet patch 7: a broadcast [acceptsStatus] turned down. A stopped
     * session that says it's connected never got the stop (the VPN's process
     * was only just starting), so it's told again: nothing else would end it.
     */
    static void onOldStatus(Context context, AppConfigs.V2RAY_STATES state, Intent status) {
        if (state != AppConfigs.V2RAY_STATES.V2RAY_CONNECTED
                || !SESSION.isOver(status.getLongExtra(EXTRA_SESSION, V2raySession.NONE))) return;
        Log.i(TAG, "A stopped session says it's connected; stopping it again");
        requestDirectStop(context.getApplicationContext());
    }

    /** Follows an accepted status broadcast (main thread, like every command here). */
    static void onStatus(AppConfigs.V2RAY_STATES state, Intent status) {
        // IRNet patch 7: by session id, so only this session's own end
        // counts as its end, whenever it arrives.
        if (!SESSION.follow(status.getLongExtra(EXTRA_SESSION, V2raySession.NONE),
                state == AppConfigs.V2RAY_STATES.V2RAY_CONNECTED,
                state == AppConfigs.V2RAY_STATES.V2RAY_DISCONNECTED)) return;
        requestedSignature = null;
        if (!SESSION.isRunning()) {
            Log.i(TAG, "The VPN stopped");
            return;
        }
        // The app's process is new, but the VPN's kept running.
        requestedMode = AppConfigs.V2RAY_CONNECTION_MODES.PROXY_ONLY.name()
                .equals(status.getStringExtra("SERVICE_MODE"))
                ? AppConfigs.V2RAY_CONNECTION_MODES.PROXY_ONLY
                : AppConfigs.V2RAY_CONNECTION_MODES.VPN_TUN;
        AppConfigs.V2RAY_CONNECTION_MODE = requestedMode;
        Log.i(TAG, "Found the VPN running in " + requestedMode);
    }

    private static void stopBothAndThen(Context context, Runnable startAction) {
        clearStopWait();
        pendingStart = startAction;
        receiverContext = context;
        stoppedReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ignored, Intent intent) {
                if (intent == null) return;
                String daemon = intent.getStringExtra(EXTRA_DAEMON);
                if (DAEMON_VPN.equals(daemon)) awaitingVpn = false;
                if (DAEMON_PROXY.equals(daemon)) awaitingProxy = false;
                completeStopWaitIfReady();
            }
        };
        IntentFilter filter = new IntentFilter(ACTION_DAEMON_STOPPED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(stoppedReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            context.registerReceiver(stoppedReceiver, filter);
        }

        // Both services share a daemon process. Wait for onDestroy() signals so
        // an old core's cleanup cannot tear down the replacement core.
        requestDirectStop(context);
        awaitingVpn = context.stopService(new Intent(context, V2rayVPNService.class));
        awaitingProxy = context.stopService(new Intent(context, V2rayProxyOnlyService.class));
        Log.i(TAG, "Awaiting service teardown: vpn=" + awaitingVpn +
                ", proxy=" + awaitingProxy);
        if (!awaitingVpn && !awaitingProxy) {
            completeStopWaitIfReady();
        } else {
            stopTimeout = () -> {
                Log.w(TAG, "Daemon stop acknowledgement timeout; checking service state");
                boolean vpnStillRunning =
                        context.stopService(new Intent(context, V2rayVPNService.class));
                boolean proxyStillRunning =
                        context.stopService(new Intent(context, V2rayProxyOnlyService.class));
                if (vpnStillRunning || proxyStillRunning) {
                    // Never launch a new core on top of a daemon that has not
                    // completed teardown; doing so can leave the VPN stuck.
                    Log.e(TAG, "Daemon still running after stop timeout; canceling start");
                    SESSION.stop(SystemClock.elapsedRealtimeNanos());
                    requestedMode = null;
                    requestedSignature = null;
                    AppConfigs.V2RAY_CONFIG = null;
                    clearStopWait();
                    return;
                }
                awaitingVpn = false;
                awaitingProxy = false;
                completeStopWaitIfReady();
            };
            HANDLER.postDelayed(stopTimeout, STOP_TIMEOUT_MS);
        }
    }

    private static void completeStopWaitIfReady() {
        if (awaitingVpn || awaitingProxy) return;
        Runnable continuation = pendingStart;
        clearStopWait();
        if (continuation != null) continuation.run();
    }

    private static void clearStopWait() {
        if (stopTimeout != null) HANDLER.removeCallbacks(stopTimeout);
        stopTimeout = null;
        if (stoppedReceiver != null && receiverContext != null) {
            try {
                receiverContext.unregisterReceiver(stoppedReceiver);
            } catch (IllegalArgumentException ignored) {
                // The receiver was already unregistered.
            }
        }
        stoppedReceiver = null;
        receiverContext = null;
        pendingStart = null;
        awaitingVpn = false;
        awaitingProxy = false;
    }

    public static void notifyDaemonStopped(Context context, String daemon) {
        Intent intent = new Intent(ACTION_DAEMON_STOPPED);
        intent.setPackage(context.getPackageName());
        intent.putExtra(EXTRA_DAEMON, daemon);
        context.sendBroadcast(intent);
    }
}
