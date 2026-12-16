package com.github.blueboytm.flutter_v2ray.v2ray.utils;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiConfiguration;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiNetworkSpecifier;
import android.os.Build;
import android.os.Handler;
import android.util.Log;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.ArrayList;
import java.util.List;

/**
 * IRNet patch 6: joins the hotspot another IRNet turns on to share its VPN
 * (lib/v2ray/share). That hotspot has no internet of its own, so Android
 * never makes it the default network: whatever talks to the sharing device
 * binds to the network this reports, in the app (pairing) and in the VPN
 * process (ShareWifiRelay).
 *
 * Android 10 and later: a WifiNetworkSpecifier request. Android asks the
 * user once ("Connect to device?") and remembers the answer for this app,
 * and the network lives while its request does. One request at a time: given
 * a second (the app's, then the VPN's), Android 16 serves both with the one
 * connection, ends it when the first is released, and forgets the other. It
 * also connects once per request, so a drop needs a new one ([rejoin]).
 *
 * Android 9 and older: a network saved for the app and switched to, which
 * [release] removes again (unless told to keep it for the VPN).
 */
public final class ShareWifiNetwork {
    private static final String TAG = "IRNetShareWifi";

    /** Why the hotspot couldn't be joined (onFailed). */
    public static final String WIFI_OFF = "wifi_off";
    public static final String UNAVAILABLE = "unavailable";
    public static final String ERROR = "error";

    public interface Callback {
        /** The hotspot is joined (again): reach the sharing device through [network]. */
        void onAvailable(Network network, LinkProperties link);

        /** The hotspot went away: ask for it again with [rejoin], or let it go. */
        void onLost(Network network);

        /** It couldn't be joined (declined, not found, Wi-Fi off); nothing follows. */
        void onFailed(String reason);
    }

    private final Context context;
    private final String ssid;
    private final String pass;
    private final String security;
    private final List<InetAddress> targets;
    private final Callback callback;
    private final Handler handler;

    private ConnectivityManager.NetworkCallback networkCallback;
    private int savedNetworkId = -1;
    private Network current;
    private boolean released;
    private boolean failed;

    private final Runnable timeout = () -> {
        if (current == null) fail(UNAVAILABLE);
    };

    /**
     * [security]: "wpa2" (WPA3 transition hotspots too), "wpa3" or "open".
     * [targets]: the sharing device's addresses, which tell its network
     * apart on Android 9 and older. Callbacks run on [handler].
     */
    public ShareWifiNetwork(Context context, String ssid, String pass, String security, List<String> targets,
                            Handler handler, Callback callback) {
        this.context = context.getApplicationContext();
        this.ssid = ssid;
        this.pass = pass == null ? "" : pass;
        this.security = security == null ? "wpa2" : security;
        this.targets = new ArrayList<>();
        for (String t : targets) {
            try {
                // Literal IPs only: never a DNS lookup.
                if (t != null && t.matches("\\d{1,3}(\\.\\d{1,3}){3}")) this.targets.add(InetAddress.getByName(t));
            } catch (Exception ignored) {
            }
        }
        this.handler = handler;
        this.callback = callback;
    }

    /** Joins, or waits for, the hotspot; onFailed after [timeoutMs] without it. Call on the handler's thread. */
    public void start(int timeoutMs) {
        ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
        WifiManager wifi = (WifiManager) context.getSystemService(Context.WIFI_SERVICE);
        if (cm == null || wifi == null) {
            fail(ERROR);
            return;
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                requestSpecific(cm, wifi, timeoutMs);
            } else {
                joinSaved(cm, wifi, timeoutMs);
            }
        } catch (RuntimeException e) {
            // A missing permission, or too many requests.
            Log.w(TAG, "Couldn't join " + ssid, e);
            fail(ERROR);
        }
    }

    /**
     * Looks for the hotspot again after [Callback#onLost] (Wi-Fi switched off
     * and on, a moment out of range), once Wi-Fi is on. onAvailable follows,
     * or onFailed after [timeoutMs]. Call on the handler's thread.
     */
    public void rejoin(int timeoutMs) {
        if (released || failed || current != null) return;
        ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
        WifiManager wifi = (WifiManager) context.getSystemService(Context.WIFI_SERVICE);
        if (cm == null || wifi == null) {
            fail(ERROR);
            return;
        }
        // Never turned on from here: the user may have just turned it off.
        if (!wifi.isWifiEnabled()) {
            handler.postDelayed(() -> rejoin(timeoutMs), 1_000);
            return;
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                unregister(cm);
                requestSpecific(cm, wifi, timeoutMs);
            } else {
                // Saved, so the phone returns to it by itself; sooner this way.
                save(wifi);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Couldn't look for " + ssid + " again", e);
            fail(ERROR);
        }
    }

    public static boolean isWifiOn(Context context) {
        WifiManager wifi = (WifiManager) context.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        return wifi != null && wifi.isWifiEnabled();
    }

    private void unregister(ConnectivityManager cm) {
        ConnectivityManager.NetworkCallback cb = networkCallback;
        networkCallback = null;
        if (cb == null || cm == null) return;
        try {
            cm.unregisterNetworkCallback(cb);
        } catch (RuntimeException ignored) {
        }
    }

    private void requestSpecific(ConnectivityManager cm, WifiManager wifi, int timeoutMs) {
        if (!wifi.isWifiEnabled()) {
            fail(WIFI_OFF);
            return;
        }
        WifiNetworkSpecifier.Builder specifier = new WifiNetworkSpecifier.Builder().setSsid(ssid);
        if ("wpa3".equals(security)) {
            specifier.setWpa3Passphrase(pass);
        } else if (!"open".equals(security)) {
            specifier.setWpa2Passphrase(pass);
        }
        NetworkRequest request = new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specifier.build())
                .build();
        networkCallback = new ConnectivityManager.NetworkCallback() {
            /** Unless a newer request has replaced this one ([rejoin]). */
            private void post(Runnable task) {
                handler.post(() -> {
                    if (networkCallback == this) task.run();
                });
            }

            @Override
            public void onAvailable(Network network) {
                post(() -> available(network, cm.getLinkProperties(network)));
            }

            @Override
            public void onLinkPropertiesChanged(Network network, LinkProperties link) {
                post(() -> {
                    if (network.equals(current)) return;
                    available(network, link);
                });
            }

            @Override
            public void onLost(Network network) {
                post(() -> lost(network));
            }

            @Override
            public void onUnavailable() {
                post(() -> fail(UNAVAILABLE));
            }
        };
        cm.requestNetwork(request, networkCallback, handler, timeoutMs);
    }

    @SuppressWarnings("deprecation")
    private void joinSaved(ConnectivityManager cm, WifiManager wifi, int timeoutMs) {
        NetworkRequest request = new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build();
        networkCallback = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(Network network) {
                handler.post(() -> {
                    LinkProperties link = cm.getLinkProperties(network);
                    if (reaches(link)) available(network, link);
                });
            }

            @Override
            public void onLinkPropertiesChanged(Network network, LinkProperties link) {
                handler.post(() -> {
                    if (!network.equals(current) && reaches(link)) available(network, link);
                });
            }

            @Override
            public void onLost(Network network) {
                handler.post(() -> lost(network));
            }
        };
        cm.registerNetworkCallback(request, networkCallback, handler);
        handler.postDelayed(timeout, timeoutMs);
        // Already on it (joined by hand, say).
        for (Network n : cm.getAllNetworks()) {
            NetworkCapabilities caps = cm.getNetworkCapabilities(n);
            if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue;
            LinkProperties link = cm.getLinkProperties(n);
            if (reaches(link)) available(n, link);
        }
        if (wifi.isWifiEnabled()) {
            save(wifi);
        } else if (wifi.setWifiEnabled(true)) {
            // Saved only once Wi-Fi is up, or the phone may pick its usual Wi-Fi after.
            final long until = android.os.SystemClock.elapsedRealtime() + 15_000;
            handler.post(new Runnable() {
                @Override
                public void run() {
                    if (released || failed) return;
                    if (wifi.isWifiEnabled()) {
                        save(wifi);
                    } else if (android.os.SystemClock.elapsedRealtime() < until) {
                        handler.postDelayed(this, 500);
                    } else {
                        fail(WIFI_OFF);
                    }
                }
            });
        } else {
            fail(WIFI_OFF);
        }
    }

    /**
     * Saves the hotspot for this app and switches to it. A second save
     * (pairing, then the VPN) gets the same network back. One the user saved
     * can't be changed by an app, but the phone may already be on it.
     */
    @SuppressWarnings("deprecation")
    private void save(WifiManager wifi) {
        WifiConfiguration config = new WifiConfiguration();
        config.SSID = quoted(ssid);
        if ("open".equals(security)) {
            config.allowedKeyManagement.set(WifiConfiguration.KeyMgmt.NONE);
        } else {
            config.preSharedKey = quoted(pass);
            config.allowedKeyManagement.set(WifiConfiguration.KeyMgmt.WPA_PSK);
        }
        int id = wifi.addNetwork(config);
        if (id != -1) {
            savedNetworkId = id;
            // Not again while on it: a switch to the network it's on is a no-op, but be safe.
            if (current == null) {
                if (!wifi.enableNetwork(id, true)) Log.w(TAG, "Couldn't switch to " + ssid);
                wifi.reconnect();
            }
        } else {
            Log.w(TAG, "Couldn't save " + ssid + "; waiting for the phone to be on it");
        }
    }

    /** Whether [link] is on the sharing device's subnet. */
    private boolean reaches(LinkProperties link) {
        for (InetAddress t : targets) {
            if (onLink(link, t)) return true;
        }
        return false;
    }

    /** Whether [target] is on one of [link]'s subnets. */
    public static boolean onLink(LinkProperties link, InetAddress target) {
        if (link == null || !(target instanceof Inet4Address)) return false;
        for (LinkAddress la : link.getLinkAddresses()) {
            InetAddress a = la.getAddress();
            if (a instanceof Inet4Address && samePrefix(a.getAddress(), target.getAddress(), la.getPrefixLength())) {
                return true;
            }
        }
        return false;
    }

    static boolean samePrefix(byte[] a, byte[] b, int bits) {
        if (a.length != b.length || bits <= 0) return false;
        for (int i = 0; i < a.length && bits > 0; i++, bits -= 8) {
            int mask = bits >= 8 ? 0xff : (0xff << (8 - bits)) & 0xff;
            if ((a[i] & mask) != (b[i] & mask)) return false;
        }
        return true;
    }

    private static String quoted(String s) {
        return "\"" + s + "\"";
    }

    private void available(Network network, LinkProperties link) {
        if (released || failed || network.equals(current)) return;
        current = network;
        handler.removeCallbacks(timeout);
        callback.onAvailable(network, link);
    }

    private void lost(Network network) {
        if (released || failed || !network.equals(current)) return;
        current = null;
        callback.onLost(network);
    }

    private void fail(String reason) {
        if (released || failed) return;
        failed = true;
        handler.removeCallbacks(timeout);
        callback.onFailed(reason);
    }

    /**
     * Lets the hotspot go. [forget]: on Android 9 and older, also remove the
     * network saved for it, so the phone goes back to its usual Wi-Fi; the
     * app keeps it after pairing for the VPN, which removes it when it stops.
     */
    @SuppressWarnings("deprecation")
    public void release(boolean forget) {
        released = true;
        handler.removeCallbacks(timeout);
        unregister(context.getSystemService(ConnectivityManager.class));
        if (forget && savedNetworkId != -1) {
            try {
                WifiManager wifi = (WifiManager) context.getSystemService(Context.WIFI_SERVICE);
                if (wifi != null) wifi.removeNetwork(savedNetworkId);
            } catch (RuntimeException e) {
                Log.w(TAG, "Couldn't remove " + ssid, e);
            }
        }
        savedNetworkId = -1;
    }

    /** The gateway of [link] (on a hotspot, the sharing device), or null. */
    public static InetAddress gateway(LinkProperties link) {
        if (link == null) return null;
        for (android.net.RouteInfo r : link.getRoutes()) {
            InetAddress g = r.getGateway();
            if (r.isDefaultRoute() && g instanceof Inet4Address && !g.isAnyLocalAddress()) return g;
        }
        return null;
    }
}
