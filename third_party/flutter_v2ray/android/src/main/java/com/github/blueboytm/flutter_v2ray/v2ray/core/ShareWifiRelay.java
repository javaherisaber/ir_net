package com.github.blueboytm.flutter_v2ray.v2ray.core;

import android.content.Context;
import android.net.LinkProperties;
import android.net.Network;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Log;

import com.github.blueboytm.flutter_v2ray.v2ray.utils.ShareWifiNetwork;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.util.Arrays;
import java.util.Collections;

/**
 * IRNet patch 6: a VPN shared from another IRNet over that device's own
 * hotspot (lib/v2ray/share). The hotspot has no internet, so Android routes
 * nothing through it by itself, and libv2ray gives Java no hook on Xray's
 * sockets. So the app marks the config (top-level "irnetShareWifi": the
 * WireGuard outbound's tag and the hotspot's name, password and security),
 * and this joins the hotspot (ShareWifiNetwork), points that outbound at a
 * loopback port, and carries its UDP to the sharing device and back over the
 * hotspot only. Works on every kernel and in both VPN modes.
 *
 * After a short drop it joins the hotspot again. The hotspot's name and
 * password change each time it starts, so once it's gone for good there is
 * nothing to retry: the VPN stops with a message ([Listener#onFailed]) and
 * the app doesn't reconnect.
 */
public final class ShareWifiRelay {
    static final String KEY = "irnetShareWifi";
    private static final String TAG = "IRNetShareRelay";

    /** Joining may wait for the user's "Connect" in Android's dialog. */
    private static final int JOIN_TIMEOUT_MS = 60_000;

    /** How long the hotspot may be away before the VPN gives up on it. */
    private static final int LOST_GRACE_MS = 30_000;

    public interface Listener {
        void onFailed(String message);
    }

    /** The outbound the relay stands in for, or null when [json] has none. */
    public static String relayedTag(String json) {
        try {
            JSONObject hint = new JSONObject(json).optJSONObject(KEY);
            return hint == null ? null : hint.optString("tag", null);
        } catch (JSONException e) {
            return null;
        }
    }

    /** A relay for [json]'s hint, or null for a config without one (or a broken one). */
    static ShareWifiRelay from(Context context, String json, Listener listener) {
        try {
            JSONObject config = new JSONObject(json);
            JSONObject hint = config.optJSONObject(KEY);
            if (hint == null) return null;
            String tag = hint.getString("tag");
            String endpoint = endpointOf(config, tag);
            int colon = endpoint == null ? -1 : endpoint.lastIndexOf(':');
            if (colon <= 0) throw new JSONException("No endpoint for " + tag);
            String host = endpoint.substring(0, colon).replace("[", "").replace("]", "");
            int port = Integer.parseInt(endpoint.substring(colon + 1));
            return new ShareWifiRelay(context, tag, hint.getString("ssid"), hint.optString("pass", ""),
                    hint.optString("security", "wpa2"), host, port, listener);
        } catch (JSONException | NumberFormatException | IOException e) {
            Log.e(TAG, "Bad share hotspot config", e);
            return null;
        }
    }

    private static JSONObject outboundOf(JSONObject config, String tag) {
        JSONArray outbounds = config.optJSONArray("outbounds");
        if (outbounds == null) return null;
        for (int i = 0; i < outbounds.length(); i++) {
            JSONObject o = outbounds.optJSONObject(i);
            if (o != null && tag.equals(o.optString("tag"))) return o;
        }
        return null;
    }

    private static JSONObject peerOf(JSONObject outbound) {
        JSONObject settings = outbound == null ? null : outbound.optJSONObject("settings");
        JSONArray peers = settings == null ? null : settings.optJSONArray("peers");
        return peers == null ? null : peers.optJSONObject(0);
    }

    private static String endpointOf(JSONObject config, String tag) {
        JSONObject peer = peerOf(outboundOf(config, tag));
        return peer == null ? null : peer.optString("endpoint", null);
    }

    private final Context context;
    private final String tag;
    private final String ssid;
    private final String pass;
    private final String security;
    private final String host;
    private final int port;
    private final Listener listener;
    private final DatagramSocket local;
    private final HandlerThread thread;
    private final Handler handler;

    private ShareWifiNetwork network;
    private volatile DatagramSocket remote;
    private volatile SocketAddress xray;
    private volatile boolean closed;
    private volatile boolean joined;
    private boolean failed;

    /** Xray's latest packet while the hotspot isn't joined: WireGuard repeats its first only every 5 s. */
    private volatile byte[] held;

    // For the log: whether a packet went each way since the last join, and
    // when each direction last logged an error (at most one per 10 s).
    private volatile boolean sentAny;
    private volatile boolean heardAny;
    private long upErrorAt;
    private long downErrorAt;

    private final Runnable gone;

    private ShareWifiRelay(Context context, String tag, String ssid, String pass, String security, String host,
                           int port, Listener listener) throws IOException {
        this.context = context.getApplicationContext();
        this.tag = tag;
        this.ssid = ssid;
        this.pass = pass;
        this.security = security;
        this.host = host;
        this.port = port;
        this.listener = listener;
        local = new DatagramSocket(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0));
        thread = new HandlerThread("IRNetShareWifi");
        thread.start();
        handler = new Handler(thread.getLooper());
        gone = () -> fail(!ShareWifiNetwork.isWifiOn(this.context));
    }

    /**
     * [json] for Xray: the outbound sent to this relay, unbound from any
     * interface, and the hint taken out.
     */
    String rewrite(String json) {
        try {
            JSONObject config = new JSONObject(json);
            config.remove(KEY);
            JSONObject outbound = outboundOf(config, tag);
            JSONObject peer = peerOf(outbound);
            if (peer != null) peer.put("endpoint", "127.0.0.1:" + local.getLocalPort());
            // No interface reaches loopback. Bound to one (the app's Xray TUN
            // config binds every outbound to "irnet-unbound" until the VPN
            // service sets the network's), Xray fails each send with "no
            // such device" and the share never gets a packet.
            JSONObject stream = outbound == null ? null : outbound.optJSONObject("streamSettings");
            JSONObject sockopt = stream == null ? null : stream.optJSONObject("sockopt");
            if (sockopt != null) sockopt.remove("interface");
            return config.toString();
        } catch (JSONException e) {
            Log.e(TAG, "Couldn't point the share at the relay", e);
            return json;
        }
    }

    /** Whether it has been on the hotspot yet: until then nothing gets through the VPN. */
    boolean joined() {
        return joined;
    }

    void start() {
        Log.i(TAG, "Relaying the share at " + host + ":" + port + " over " + ssid);
        new Thread(this::up, "IRNetShareRelayUp").start();
        handler.post(() -> {
            network = new ShareWifiNetwork(context, ssid, pass, security, Collections.singletonList(host), handler,
                    new ShareWifiNetwork.Callback() {
                        @Override
                        public void onAvailable(Network n, LinkProperties link) {
                            handler.removeCallbacks(gone);
                            bind(n, link);
                        }

                        @Override
                        public void onLost(Network n) {
                            Log.w(TAG, ssid + " went away; looking for it again");
                            DatagramSocket r = remote;
                            remote = null;
                            if (r != null) r.close();
                            handler.postDelayed(gone, LOST_GRACE_MS);
                            network.rejoin(LOST_GRACE_MS);
                        }

                        @Override
                        public void onFailed(String reason) {
                            Log.w(TAG, "Couldn't join " + ssid + ": " + reason);
                            fail(ShareWifiNetwork.WIFI_OFF.equals(reason));
                        }
                    });
            network.start(JOIN_TIMEOUT_MS);
        });
    }

    /** Sends to the sharing device over [n] from now on. */
    private void bind(Network n, LinkProperties link) {
        if (closed) return;
        try {
            InetAddress target = InetAddress.getByName(host);
            // The sharing device is the hotspot's router: if its address
            // changed since pairing, the router is where it is now.
            if (link != null && !ShareWifiNetwork.onLink(link, target)) {
                InetAddress gateway = ShareWifiNetwork.gateway(link);
                if (gateway != null) target = gateway;
            }
            DatagramSocket r = new DatagramSocket();
            n.bindSocket(r);
            r.connect(new InetSocketAddress(target, port));
            DatagramSocket old = remote;
            sentAny = false;
            heardAny = false;
            remote = r;
            joined = true;
            if (old != null) old.close();
            Log.i(TAG, "Joined " + ssid + "; relaying to " + target.getHostAddress() + ":" + port);
            new Thread(() -> down(r), "IRNetShareRelayDown").start();
            byte[] first = held;
            held = null;
            if (first != null) send(r, first, first.length);
        } catch (IOException | RuntimeException e) {
            Log.e(TAG, "Couldn't use " + ssid, e);
            handler.postDelayed(gone, LOST_GRACE_MS);
        }
    }

    /** Xray → the sharing device. */
    private void up() {
        byte[] buffer = new byte[65535];
        DatagramPacket packet = new DatagramPacket(buffer, buffer.length);
        while (!closed) {
            try {
                packet.setLength(buffer.length);
                local.receive(packet);
            } catch (IOException e) {
                if (closed || local.isClosed()) return;
                continue;
            }
            xray = packet.getSocketAddress();
            DatagramSocket r = remote;
            if (r == null) {
                held = Arrays.copyOf(buffer, packet.getLength()); // sent once joined ([bind])
            } else {
                send(r, buffer, packet.getLength());
            }
        }
    }

    private void send(DatagramSocket r, byte[] data, int length) {
        try {
            r.send(new DatagramPacket(data, length));
            if (!sentAny) {
                sentAny = true;
                Log.i(TAG, "Sending to the sharing device");
            }
        } catch (IOException e) {
            if (closed || remote != r) return;
            long now = SystemClock.elapsedRealtime();
            if (upErrorAt == 0 || now - upErrorAt >= 10_000) {
                upErrorAt = now;
                Log.w(TAG, "Couldn't send to the sharing device: " + e);
            }
        }
    }

    /** The sharing device → Xray, until [r] is replaced or closed. */
    private void down(DatagramSocket r) {
        byte[] buffer = new byte[65535];
        DatagramPacket packet = new DatagramPacket(buffer, buffer.length);
        while (!closed && remote == r) {
            try {
                packet.setLength(buffer.length);
                r.receive(packet);
                SocketAddress to = xray;
                if (to == null) continue;
                local.send(new DatagramPacket(buffer, packet.getLength(), to));
                if (!heardAny) {
                    heardAny = true;
                    Log.i(TAG, "The sharing device answers");
                }
            } catch (IOException e) {
                if (closed || remote != r || r.isClosed()) return;
                long now = SystemClock.elapsedRealtime();
                if (downErrorAt == 0 || now - downErrorAt >= 10_000) {
                    downErrorAt = now;
                    Log.w(TAG, "Couldn't hear from the sharing device: " + e);
                }
            }
        }
    }

    private void fail(boolean wifiOff) {
        if (failed || closed) return;
        failed = true;
        String message = wifiOff
                ? "Wi-Fi is off. Turn it on to reach the sharing device's hotspot."
                : "Can't reach the sharing device's hotspot “" + ssid + "”. If sharing is still on "
                + "there, scan its code again.";
        listener.onFailed(message);
    }

    void close() {
        if (closed) return;
        closed = true;
        local.close();
        DatagramSocket r = remote;
        remote = null;
        if (r != null) r.close();
        handler.post(() -> {
            handler.removeCallbacksAndMessages(null);
            if (network != null) network.release(true);
            network = null;
            thread.quitSafely();
        });
    }
}
