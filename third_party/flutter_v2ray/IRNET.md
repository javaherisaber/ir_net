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

6. **New settings without a gap** (`startV2Ray(session:, replace:)`,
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

   The status broadcasts carry `SESSION` (the start they are about) and
   `REFUSED` (the session that didn't start), so IRNet can tell the old
   config's reports from the new one's. Without a running VPN the service
   answers DISCONNECTED for that session, and IRNet starts it normally.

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
