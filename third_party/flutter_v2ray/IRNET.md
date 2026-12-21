# flutter_v2ray 2.0.0, patched for IRNet

The Dart (`lib/`) and Android (`android/`) parts of
[flutter_v2ray 2.0.0](https://pub.dev/packages/flutter_v2ray/versions/2.0.0)
(MIT, see `LICENSE`), copied unchanged except for the patches below. The
example app, docs and Gradle wrapper are left out.

## Patches

1. **UDP inside the VPN** (`V2rayVPNService.runTun2socks`): tun2socks runs with
   `--socks5-udp` instead of `--enable-udprelay`.
   `--enable-udprelay` sends UDP datagrams straight to the SOCKS port. Xray
   stopped listening for UDP there in v26.9 (its SOCKS inbound is TCP-only and
   opens a port per UDP ASSOCIATE instead), so with the cores this plugin uses
   (v26.10.17, IRNet pins v26.11.9) every UDP packet was dropped. The VPN
   looked connected and TCP worked, but DNS lookups timed out, so most apps
   had no internet. `--socks5-udp` does a real UDP ASSOCIATE.

2. **Xray TUN mode for cloned apps** (`V2rayConfig.XRAY_TUN`,
   `V2rayVPNService.startXrayTun`, `AppProcessFinder`,
   `V2rayCoreManager.startCore(config, json, tunFd)` / `restartLoop`).
   Samsung puts its cloned apps (Dual Messenger, user 95) in a VPN only when
   the VPN has no allowed or disallowed app list (its
   `Vpn.createUserAndRestrictedProfilesRanges`), and the plugin always
   excluded the host app (and IRNet its bypass list). When the config has an
   Xray `tun` inbound:
   - the VPN is built without any app list, and Xray reads it directly
     (`startLoop(config, tunFd)`, no tun2socks);
   - Xray's own connections are bound to the physical interface (every
     outbound's `sockopt.interface`, filled in at start; the tun inbound's
     `autoOutboundsInterface` needs netlink, which Android refuses to apps),
     which keeps them out of the tunnel; when the network changes the core
     restarts bound to the new interface, keeping the VPN up;
   - a `ProcessFinder` answers each connection's app id (uid without the
     user), for IRNet's per-app bypass rule.
   IRNet only builds such configs on phones with a clone profile, Android 12+
   and Linux 5.7+ (unprivileged SO_BINDTODEVICE).

3. **Revoked VPN** (`V2rayVPNService.onRevoke`, `V2rayCoreManager.stopRevoked`):
   when Android takes the VPN away (another VPN app starts, or the user turns
   it off in the system's VPN settings), the status broadcasts carry
   `REVOKED`. IRNet reconnects a VPN that stopped by itself, never giving up,
   but not one the user turned off outside the app.

4. **Only these apps** (`startV2Ray(allowedApps:)`, `V2rayConfig.ALLOWED_APPS`,
   `V2rayVPNService.buildTun`): when the list isn't empty the VPN is built
   with `addAllowedApplication` for those apps only, and no disallowed list
   (Android refuses both at once; the host app isn't allowed, so it stays
   out as before). Xray TUN mode ignores it: IRNet routes by app id there.

5. **The local proxy's SOCKS port** (`Utilities.parseV2rayJsonFile`): the
   first SOCKS inbound without a password is the one tun2socks connects to.
   Upstream took the last SOCKS inbound, and IRNet's configs end with VPN
   sharing's password-protected entry (lib/v2ray/share), which tun2socks
   can't use.

6. **A share over the sharing phone's own hotspot** (`ShareWifiNetwork`,
   `ShareWifiRelay`, `V2rayCoreManager.startShareRelay` / `stopError`,
   `V2rayVPNService.withOutboundInterface`). A sharing phone runs Android's
   local-only hotspot, which has no internet, so Android never routes
   anything through it by itself. A config with a top-level
   `"irnetShareWifi": {tag, ssid, pass, security}` (set by
   `ShareConfig.markHotspotRelay`) makes the VPN's process:
   - join that hotspot: a `WifiNetworkSpecifier` request on Android 10 and
     later (Android may ask the user once), a saved network on 9 and older,
     removed again when the VPN stops;
   - run a UDP relay on 127.0.0.1 whose socket to the sharing phone is bound
     to that hotspot (`Network.bindSocket`), and point the outbound with
     that tag at the relay. libv2ray has no per-socket hook, and
     SO_BINDTODEVICE needs Linux 5.7;
   - remove the key before Xray reads the config, and take any
     `sockopt.interface` off that outbound: loopback isn't reached through
     an interface, so bound to one, each of its packets failed with "no such
     device" (the VPN was on and no app had internet).
   One request at a time: the app joins the hotspot for pairing, and on
   Android 16 a second request (the VPN's) shares that connection, which
   ends with the first one's release while the second is forgotten. So the
   app lets go first (`LanShare.handOverWifi`), and the VPN then joins by
   itself; Android doesn't ask again for a hotspot it was allowed to join.
   Android also connects only once per request: after a drop (Wi-Fi off and
   on, out of range) the relay asks again (`ShareWifiNetwork.rejoin`), and
   keeps Xray's latest packet to send once it's back.
   Until the hotspot is joined for the first time nothing gets through, so
   the status broadcast says `JOINING` beside its "connected": the app, the
   tile and the IP notification count that as still connecting.
   When the hotspot can't be joined (60 s) or stays gone (30 s), the VPN
   stops, and the status broadcast carries `STOP_ERROR` with why. IRNet
   doesn't reconnect such a VPN: the hotspot comes back with a new name and
   password, and retrying would only bring up Android's search for it.
   The log (`IRNetShareRelay`) says when the hotspot is joined, and when the
   first packet goes out and the first answer comes back.

7. **Sessions** (`V2raySession`, `V2rayConnectionCoordinator`,
   `V2rayCoreManager.STOPPED` / `CORE_LOCK` / `beginSession` / `endSession`,
   `isStopped` / `stopUpTo` in both services). IRNet switches configs with a
   stop and a start a few ms apart, and the app and the VPN are two
   processes that talk by intents and broadcasts, which come late, overtake
   each other or get lost. Each start now has an id, the time it was asked
   for. It comes back in every status broadcast (`SESSION`), and a stop
   carries the last id it ends. What went wrong before:
   - the old session's last "disconnected" was read as the new one's. The
     plugin then answered every `getConnectedServerDelay` with -1 at once,
     without asking the VPN, so IRNet said "The VPN isn't answering" and
     reconnected a VPN that worked;
   - `stop()`'s late fallback (`stopService` after 1.2 s) ended the session
     started since (Proxy mode);
   - a restarted app process had never asked for the VPN that was still
     running, so every check failed until the next connect. It now adopts a
     session that reports "connected";
   - the new service found the old core still running and started none, or
     had its own stopped by the old service. The core's starts, restarts and
     stops now take turns, and a service only stops its own;
   - a stop that came while the VPN was starting found nothing to close yet.
     The VPN then came up with nothing behind it, and no later stop took it
     down. The interface, tun2socks and the network callback are now made
     under the lock the stop takes, right after asking whether it has come.
     A stop that gets there before its start, or is lost because the VPN's
     process is only just starting, ends that session too.
   Not covered: a second *start* while the first one's process is only just
   being created. Android kills a service that is stopped before it has shown
   its notification, and the second start then waits 25 s for a reply. IRNet
   never does that: `V2rayBloc` queues its connects, and each waits for the
   VPN's first report.

8. **New settings without a gap** (`startV2Ray(session:, replace:)`,
   `V2rayConnectionCoordinator.replace`, `V2rayVPNService.replace`,
   `V2rayCoreManager.stopLoopForReplacement` / `startReplacement` /
   `onReplaced`): upstream stops the VPN before starting it with another
   config, and for those seconds every app's traffic leaves with the phone's
   own address. With `replace`, a running VPN takes the config over in place:
   - only the core and tun2socks stop; the VPN interface stays and catches
     the traffic, which waits;
   - `buildTun` establishes the new interface (with the new app lists and
     routes) before it closes the old one;
   - when the new config doesn't start, the previous one runs again.

   The status broadcasts carry `REQUEST` (IRNet's id for the start or change
   they are about, `startV2Ray(session:)`) and `REFUSED` (the one that
   didn't start), so IRNet can tell the old config's reports from the new
   one's. Without a running VPN the service answers DISCONNECTED for that
   request, and IRNet starts it normally.
   A change keeps the running VPN's session (patch 7): `replace` carries
   the session the app follows, which the VPN goes on reporting, so its
   reports aren't taken for an old session's. The core's stop and start
   take turns with the others (`CORE_LOCK`), and go through the hotspot
   relay (patch 6): it starts for a config that has one and closes for one
   that hasn't. IRNet still stops and starts the VPN to switch to a share
   over a hotspot, which needs a minute to join.

## Updating

When moving to a newer flutter_v2ray, copy its `lib/`, `android/` (minus
`gradlew*` and `gradle/`), `pubspec.yaml`, `CHANGELOG.md` and `LICENSE` here,
then re-apply the patches above (search for "IRNet patch").

Also check what the app relies on without a patch. A killed VPN process
reports nothing, so the app's watchdog (`VpnProcess.kt`, `AndroidVpnEngine`)
looks for it by its process name `:RunSoLibV2RayDaemon`. The watchdog also
relies on the process not killing itself after a stop: it tells a kill from
a stop by the process's importance when it ended (a foreground service when
killed, cached when it had stopped first).
