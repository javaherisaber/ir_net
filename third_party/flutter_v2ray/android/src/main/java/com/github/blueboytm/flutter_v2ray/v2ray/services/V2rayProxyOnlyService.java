package com.github.blueboytm.flutter_v2ray.v2ray.services;

import android.app.Service;
import android.content.Intent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.IntentFilter;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.util.Log;

import androidx.annotation.Nullable;

import com.github.blueboytm.flutter_v2ray.v2ray.V2rayConnectionCoordinator;
import com.github.blueboytm.flutter_v2ray.v2ray.V2raySession;
import com.github.blueboytm.flutter_v2ray.v2ray.core.V2rayCoreManager;
import com.github.blueboytm.flutter_v2ray.v2ray.interfaces.V2rayServicesListener;
import com.github.blueboytm.flutter_v2ray.v2ray.utils.AppConfigs;
import com.github.blueboytm.flutter_v2ray.v2ray.utils.V2rayConfig;


public class V2rayProxyOnlyService extends Service implements V2rayServicesListener {
    private V2rayDelayReceiver delayReceiver;
    private HandlerThread stopCommandThread;
    private BroadcastReceiver stopCommandReceiver;
    private volatile V2rayConfig v2rayConfig;
    /** IRNet patch 7: stopped, so a start still waiting for its turn must not run. */
    private volatile boolean stopped;


    @Override
    public void onCreate() {
        super.onCreate();
        stopCommandThread = new HandlerThread("V2Ray_ProxyControl");
        stopCommandThread.start();
        stopCommandReceiver = new BroadcastReceiver() {
            @Override public void onReceive(Context context, Intent intent) {
                if (intent == null || !"PROXY_ONLY".equals(intent.getStringExtra("MODE"))) return;
                Log.i("V2RAY_PROXY_SERVICE", "Received direct STOP command in daemon process");
                stopUpTo(intent.getLongExtra(V2rayConnectionCoordinator.EXTRA_SESSION, V2raySession.NONE));
            }
        };
        IntentFilter stopFilter = new IntentFilter(
                com.github.blueboytm.flutter_v2ray.v2ray.V2rayConnectionCoordinator.ACTION_STOP_DAEMON);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(stopCommandReceiver, stopFilter, null,
                    new Handler(stopCommandThread.getLooper()), Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(stopCommandReceiver, stopFilter, null,
                    new Handler(stopCommandThread.getLooper()));
        }
        delayReceiver = new V2rayDelayReceiver(AppConfigs.V2RAY_CONNECTION_MODES.PROXY_ONLY);
        IntentFilter delayFilter = new IntentFilter(
                com.github.blueboytm.flutter_v2ray.v2ray.V2rayController.ACTION_DELAY_REQUEST);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(delayReceiver, delayFilter, android.content.Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(delayReceiver, delayFilter);
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        // Android may recreate a killed service with a null Intent. There is no
        // recoverable configuration in that case, so do not restart the daemon.
        if (intent == null) {
            Log.w("V2RAY_PROXY_SERVICE", "Ignoring service restart with null Intent");
            stopSelfResult(startId);
            return START_NOT_STICKY;
        }
        AppConfigs.V2RAY_SERVICE_COMMANDS startCommand =
                (AppConfigs.V2RAY_SERVICE_COMMANDS) intent.getSerializableExtra("COMMAND");
        if (startCommand == null) {
            Log.w("V2RAY_PROXY_SERVICE", "Ignoring missing service command");
            stopSelfResult(startId);
            return START_NOT_STICKY;
        }
        if (startCommand == AppConfigs.V2RAY_SERVICE_COMMANDS.START_SERVICE) {
            final V2rayConfig configToStart = (V2rayConfig) intent.getSerializableExtra("V2RAY_CONFIG");
            if (configToStart == null) {
                Log.e("V2RAY_PROXY_SERVICE", "Missing V2Ray configuration");
                stopSelfResult(startId);
                return START_NOT_STICKY;
            }
            // A foreground service MUST call startForeground() promptly,
            // before any potentially blocking native Xray initialization.
            try {
                V2rayCoreManager.showNotification(this, configToStart);
            } catch (RuntimeException e) {
                Log.e("V2RAY_PROXY_SERVICE", "Foreground promotion failed", e);
                stopSelfResult(startId);
                return START_NOT_STICKY;
            }
            // IRNet patch 7: as in V2rayVPNService.
            synchronized (this) {
                v2rayConfig = configToStart;
                stopped = false;
                if (isStopped(configToStart)) {
                    Log.i("V2RAY_PROXY_SERVICE", "Stopped before its start got here");
                    stopProxy();
                    return START_NOT_STICKY;
                }
            }
            // Never block the Android main thread in CoreController.startLoop().
            new Thread(() -> {
                synchronized (V2rayCoreManager.CORE_LOCK) {
                    if (isStopped(configToStart)) {
                        Log.i("V2RAY_PROXY_SERVICE", "Stopped again before it started");
                        return;
                    }
                    try {
                        V2rayCoreManager manager = V2rayCoreManager.getInstance();
                        manager.beginSession(V2rayProxyOnlyService.this, configToStart.SESSION);
                        if (!manager.isV2rayCoreRunning() &&
                                !manager.startCore(configToStart)) {
                            Log.e("V2RAY_PROXY_SERVICE", "Native core failed to start");
                            stopProxy();
                        }
                    } catch (Exception e) {
                        Log.e("V2RAY_PROXY_SERVICE", "Native core start failed", e);
                        stopProxy();
                    }
                }
            }, "V2Ray_CoreStartup").start();
        } else if (startCommand.equals(AppConfigs.V2RAY_SERVICE_COMMANDS.STOP_SERVICE)) {
            stopProxy();
            AppConfigs.V2RAY_CONFIG = null;
        } else if (startCommand.equals(AppConfigs.V2RAY_SERVICE_COMMANDS.MEASURE_DELAY)) {
            new Thread(() -> {
                String url = intent.getStringExtra("DELAY_URL");
                Log.i("V2RAY_DELAY", "Proxy service measure delay url=" + url);
                Intent sendB = new Intent("CONNECTED_V2RAY_SERVER_DELAY");
                sendB.setPackage(getPackageName());
                sendB.putExtra("DELAY", String.valueOf(V2rayCoreManager.getInstance().getConnectedV2rayServerDelay(url)));
                sendBroadcast(sendB);
            }, "MEASURE_CONNECTED_V2RAY_SERVER_DELAY").start();
        } else {
            Log.w("V2RAY_PROXY_SERVICE", "Unknown service command: " + startCommand);
            return START_NOT_STICKY;
        }
        return START_NOT_STICKY;
    }


    /** IRNet patch 7: as in V2rayVPNService. */
    private synchronized void stopUpTo(long session) {
        V2rayCoreManager.STOPPED.stop(session);
        V2rayConfig config = v2rayConfig;
        if (config == null || !V2rayCoreManager.STOPPED.isOver(config.SESSION)) {
            Log.i("V2RAY_PROXY_SERVICE", "Not a stop for the session here");
            return;
        }
        stopProxy();
    }

    private boolean isStopped(V2rayConfig config) {
        return stopped || config != v2rayConfig || V2rayCoreManager.STOPPED.isOver(config.SESSION);
    }

    private synchronized void stopProxy() {
        if (stopped) return;
        stopped = true;
        stopForeground(true);
        stopSelf();
        // Shutdown of Go's native loop can block behind an in-flight delay
        // request. Keep Android's service main thread responsive.
        new Thread(() -> {
            try {
                V2rayCoreManager.getInstance().endSession(V2rayProxyOnlyService.this);
            } catch (Exception e) {
                Log.e("V2RAY_PROXY_SERVICE", "Native core stop failed", e);
            } finally {
                Log.i("V2RAY_PROXY_SERVICE", "Proxy cleanup finished; reporting daemon stopped");
                V2rayConnectionCoordinator.notifyDaemonStopped(
                        getApplicationContext(), V2rayConnectionCoordinator.DAEMON_PROXY);
            }
        }, "V2Ray_ProxyShutdown").start();
    }

    @Override
    public void onDestroy() {
        stopProxy();
        if (delayReceiver != null) {
            unregisterReceiver(delayReceiver);
            delayReceiver = null;
        }
        if (stopCommandReceiver != null) {
            unregisterReceiver(stopCommandReceiver);
            stopCommandReceiver = null;
        }
        if (stopCommandThread != null) {
            stopCommandThread.quitSafely();
            stopCommandThread = null;
        }
        super.onDestroy();
    }

    @Nullable
    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public boolean onProtect(int socket) {
        return true;
    }

    @Override
    public Service getService() {
        return this;
    }

    @Override
    public void startService() {
        //ignore
    }

    @Override
    public void stopService() {
        stopProxy();
    }
}
