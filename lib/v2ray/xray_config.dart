import 'dart:convert';

import 'models.dart';
import 'routing_rules.dart';
import 'share/share_config.dart';
import 'share_link.dart';

/// Credentials for the local HTTP inbound (Android, where the proxy is
/// reachable by every app on the device).
typedef ProxyAuth = ({String user, String pass});

/// Desktop Tunnel mode: a running tunnel is changed by starting the next one
/// beside it, in the other slot (its own adapter, address and routes), and
/// stopping the old one once the new one has the traffic. Stopping first would
/// leave every app outside the VPN until the new tunnel is up.
enum TunnelSlot {
  first,
  second;

  TunnelSlot get other => this == first ? second : first;
}

/// Which of this device's own IPv6 addresses a WireGuard outbound gets, when
/// it has an IPv4 one as well (see [XrayConfigBuilder._wireGuard]).
enum WireGuardIpv6 {
  all,

  /// Not the private ones (fc00::/7): many installers hand those out whether
  /// or not the server has IPv6, and systems prefer IPv4 to them.
  notPrivate,
  none,
}

/// Builds Xray-core JSON configs from [V2rayProfile]s. Field names follow
/// Xray v26 (infra/conf): RAW/XHTTP naming, no allowInsecure, REALITY
/// "publicKey"/"shortId".
class XrayConfigBuilder {
  XrayConfigBuilder._();

  /// Private, loopback, link-local and multicast ranges: what "bypass LAN"
  /// sends directly.
  static const lanCidrs = [
    '10.0.0.0/8',
    '172.16.0.0/12',
    '192.168.0.0/16',
    '127.0.0.0/8',
    '169.254.0.0/16',
    '224.0.0.0/4',
    '255.255.255.255/32',
    '::1/128',
    'fc00::/7',
    'fe80::/10',
    'ff00::/8',
  ];

  /// Local-only names (mDNS, home routers).
  static const lanDomains = [
    'full:localhost',
    'domain:localhost',
    'domain:local',
    'domain:lan',
    'domain:home.arpa',
  ];

  /// Host patterns for OS proxy bypass lists (Windows/macOS/GNOME syntax
  /// differs slightly; each platform adapts these).
  static const lanBypassHosts = [
    'localhost',
    '127.0.0.1',
    '::1',
    '*.local',
    '10.*',
    '172.16.*',
    '172.17.*',
    '172.18.*',
    '172.19.*',
    '172.20.*',
    '172.21.*',
    '172.22.*',
    '172.23.*',
    '172.24.*',
    '172.25.*',
    '172.26.*',
    '172.27.*',
    '172.28.*',
    '172.29.*',
    '172.30.*',
    '172.31.*',
    '192.168.*',
    '169.254.*',
  ];

  static const dnsServers = ['1.1.1.1', '8.8.8.8'];

  static const _fingerprints = {
    'chrome', 'firefox', 'safari', 'ios', 'android', 'edge', '360', 'qq', //
    'random', 'randomized', 'randomizednoalpn',
  };

  static const _xhttpModes = {'auto', 'packet-up', 'stream-up', 'stream-one'};

  // ───────────────────────────── outbound ─────────────────────────────

  /// The proxy outbound for [p]. Throws [StateError] when the config isn't usable.
  /// [endpointHost] replaces a WireGuard server's name;
  /// [wireGuardIpv6]: see [_wireGuard].
  static Map<String, dynamic> outbound(V2rayProfile p,
      {String tag = 'proxy', String? endpointHost, WireGuardIpv6 wireGuardIpv6 = WireGuardIpv6.all}) {
    if (p.problem != null) throw StateError(p.problem!);
    final Map<String, dynamic> settings;
    switch (p.protocol) {
      case V2rayProtocol.wireguard:
        return _wireGuard(p, tag, endpointHost ?? p.address, wireGuardIpv6);
      case V2rayProtocol.vless:
        settings = {
          'vnext': [
            {
              'address': p.address,
              'port': p.port,
              'users': [
                {
                  'id': p.credential,
                  'encryption': p.encryption.isEmpty ? 'none' : p.encryption,
                  if (p.flow.isNotEmpty) 'flow': p.flow,
                  'level': 8,
                }
              ],
            }
          ],
        };
      case V2rayProtocol.vmess:
        settings = {
          'vnext': [
            {
              'address': p.address,
              'port': p.port,
              'users': [
                {
                  'id': p.credential,
                  'security': p.encryption.isEmpty ? 'auto' : p.encryption,
                  'level': 8,
                }
              ],
            }
          ],
        };
      case V2rayProtocol.trojan:
        settings = {
          'servers': [
            {'address': p.address, 'port': p.port, 'password': p.credential, 'level': 8}
          ],
        };
    }
    return {
      'tag': tag,
      'protocol': p.protocol.name,
      'settings': settings,
      'streamSettings': streamSettings(p),
    };
  }

  /// With an IPv6 address of its own, Xray's WireGuard looks a site's name up
  /// itself and tries its IPv6 addresses first. When the server has no IPv6
  /// they get no answer, and the connection waits about 20 s before it tries
  /// IPv4. So with both kinds of address, names are looked up before they get
  /// that far, IPv4 first, with the config's "dns" section, which it needs
  /// then. For names that skip this lookup, [ipv6] says which of the IPv6
  /// addresses to leave out. (None is of use when the peer takes no IPv6.)
  static Map<String, dynamic> _wireGuard(V2rayProfile p, String tag, String host, WireGuardIpv6 ipv6) {
    final wg = p.wireguard!;
    bool isIpv6(String address) => address.contains(':');
    bool peerTakes({required bool ipv6}) =>
        wg.allowedIPs.isEmpty || wg.allowedIPs.any((range) => isIpv6(range) == ipv6);
    // Otherwise IPv6 is all there is, DNS servers included.
    final hasIpv4 = peerTakes(ipv6: false) && !wg.addresses.every(isIpv6);
    final private = RegExp(r'^f[cd][0-9a-f]{2}:', caseSensitive: false);
    bool keep(String address) =>
        !isIpv6(address) ||
        !hasIpv4 ||
        peerTakes(ipv6: true) &&
            switch (ipv6) {
              WireGuardIpv6.all => true,
              WireGuardIpv6.notPrivate => !private.hasMatch(address),
              WireGuardIpv6.none => false,
            };
    final addresses = wg.addresses.where(keep).toList();
    return {
      'tag': tag,
      'protocol': 'wireguard',
      if (hasIpv4 && addresses.any(isIpv6)) 'targetStrategy': 'UseIPv4v6',
      'settings': {
        'secretKey': p.credential,
        'address': addresses,
        'peers': [
          {
            'publicKey': wg.publicKey,
            if (wg.preSharedKey.isNotEmpty) 'preSharedKey': wg.preSharedKey,
            'endpoint': host.contains(':') ? '[$host]:${p.port}' : '$host:${p.port}',
            if (wg.keepAlive > 0) 'keepAlive': wg.keepAlive,
            if (wg.allowedIPs.isNotEmpty) 'allowedIPs': wg.allowedIPs,
          }
        ],
        if (wg.mtu != null) 'mtu': wg.mtu,
        if (wg.reserved.length == 3) 'reserved': wg.reserved,
        // Userspace WireGuard only: never a kernel interface of its own next
        // to IRNet's TUN (Xray would make one where it has the rights).
        'noKernelTun': true,
      },
    };
  }

  static Map<String, dynamic> streamSettings(V2rayProfile p) {
    final s = p.stream;
    final out = <String, dynamic>{'network': s.network, 'security': s.security};
    final path = s.path.isEmpty ? '/' : s.path;
    switch (s.network) {
      case 'raw':
        if (s.headerType == 'http') {
          out['rawSettings'] = {
            'header': {
              'type': 'http',
              'request': {
                'version': '1.1',
                'method': 'GET',
                'path': _list(s.path).isEmpty ? ['/'] : _list(s.path),
                'headers': {
                  if (_list(s.host).isNotEmpty) 'Host': _list(s.host),
                  'User-Agent': [
                    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
                  ],
                  'Accept-Encoding': ['gzip, deflate'],
                  'Connection': ['keep-alive'],
                  'Pragma': ['no-cache'],
                },
              },
            },
          };
        }
      case 'ws':
        out['wsSettings'] = {'path': path, if (s.host.isNotEmpty) 'host': _list(s.host).first};
      case 'httpupgrade':
        out['httpupgradeSettings'] = {'path': path, if (s.host.isNotEmpty) 'host': _list(s.host).first};
      case 'xhttp':
        final extra = _jsonObject(s.extra);
        out['xhttpSettings'] = {
          'path': path,
          if (s.host.isNotEmpty) 'host': _list(s.host).first,
          if (_xhttpModes.contains(s.mode)) 'mode': s.mode,
          if (extra != null) 'extra': extra,
        };
      case 'grpc':
        out['grpcSettings'] = {
          'serviceName': s.serviceName,
          if (s.authority.isNotEmpty) 'authority': s.authority,
          'multiMode': s.mode.toLowerCase() == 'multi',
        };
      case 'kcp':
        out['kcpSettings'] = <String, dynamic>{};
    }

    final fp = s.fingerprint.toLowerCase();
    final validFp = _fingerprints.contains(fp) || (fp.startsWith('hello') && fp != 'hellogolang');
    if (s.security == 'tls') {
      final serverName = s.sni.isNotEmpty
          ? s.sni
          : (_list(s.host).isNotEmpty && ShareLinkParser.parseIpv4(_list(s.host).first) == null
              ? _list(s.host).first
              : '');
      out['tlsSettings'] = {
        if (serverName.isNotEmpty) 'serverName': serverName,
        if (s.alpn.isNotEmpty) 'alpn': s.alpn,
        if (validFp) 'fingerprint': fp,
        if (s.pinnedPeerCertSha256.isNotEmpty) 'pinnedPeerCertSha256': s.pinnedPeerCertSha256,
        if (s.verifyPeerCertByName.isNotEmpty) 'verifyPeerCertByName': s.verifyPeerCertByName,
        if (s.echConfigList.isNotEmpty) 'echConfigList': s.echConfigList,
      };
    } else if (s.security == 'reality') {
      out['realitySettings'] = {
        if (s.sni.isNotEmpty) 'serverName': s.sni,
        'fingerprint': validFp ? fp : 'chrome',
        'publicKey': s.publicKey,
        'shortId': s.shortId,
        if (s.spiderX.isNotEmpty) 'spiderX': s.spiderX.startsWith('/') ? s.spiderX : '/${s.spiderX}',
        if (s.mldsa65Verify.isNotEmpty) 'mldsa65Verify': s.mldsa65Verify,
      };
    }
    return out;
  }

  // ───────────────────────────── full configs ─────────────────────────────

  /// Probe target for Auto's health checks (and delay tests).
  static const probeUrl = 'https://www.gstatic.com/generate_204';

  /// Whether the fragment mask can apply: it splits a TLS ClientHello sent
  /// over TCP, so TLS/REALITY configs on TCP-based transports.
  static bool fragmentApplies(V2rayProfile p) =>
      p.protocol != V2rayProtocol.wireguard &&
      const {'tls', 'reality'}.contains(p.stream.security) &&
      p.stream.network != 'kcp';

  /// The proxy outbounds: one tagged "proxy", or for Auto ([profiles] has
  /// several) "proxy-N" each, which a least-ping balancer picks from using
  /// the observatory's probes, moving off a server as soon as it fails.
  ///
  /// ownDns: whether Xray's own lookups have a part in reaching sites, so
  /// that they must go where browsing goes, whatever the rules say about the
  /// DNS servers' addresses ([_rules]). Besides Auto, that's a WireGuard
  /// server's names (see [_wireGuard]). In Auto those aren't looked up ahead:
  /// it would be done through the server in use, and once that one is dead,
  /// no probe of another could find its site. There a WireGuard server looks
  /// names up itself, and only has IPv4 for that.
  ///
  /// [hosts]: the addresses of servers given by name, looked up beforehand,
  /// where the core can't look them up itself. [wireGuardHosts]: only the
  /// WireGuard servers', where it can look up the others'.
  static ({List<Map<String, dynamic>> outbounds, bool balanced, bool ownDns}) _proxies(
    List<V2rayProfile> profiles, {
    FragmentOptions? fragment,
    Map<String, List<String>> hosts = const {},
    Map<String, List<String>> wireGuardHosts = const {},
    WireGuardIpv6 wireGuardIpv6 = WireGuardIpv6.all,
  }) {
    final balanced = profiles.length > 1;
    final outbounds = <Map<String, dynamic>>[];
    for (var i = 0; i < profiles.length; i++) {
      final p = profiles[i];
      // WireGuard's endpoint would be looked up through the VPN, so through
      // itself when it's the only server: give it the pinned address (IPv4
      // first).
      final pinned = hosts[p.address] ?? wireGuardHosts[p.address] ?? const <String>[];
      final pinnedHost = pinned.where((a) => !a.contains(':')).followedBy(pinned).firstOrNull;
      final out = outbound(p,
          tag: balanced ? 'proxy-$i' : 'proxy',
          endpointHost: p.protocol == V2rayProtocol.wireguard ? pinnedHost : null,
          wireGuardIpv6: balanced ? WireGuardIpv6.none : wireGuardIpv6);
      final stream = out['streamSettings'];
      if (stream is Map<String, dynamic>) {
        if (hosts.isNotEmpty) stream['sockopt'] = pinnedSockopt;
        if (fragment != null && fragmentApplies(p)) {
          stream['finalmask'] = {
            'tcp': [
              {
                'type': 'fragment',
                'settings': {'packets': fragment.packets, 'length': fragment.length, 'delay': fragment.delay},
              }
            ],
          };
        }
      }
      outbounds.add(out);
    }
    return (
      outbounds: outbounds,
      balanced: balanced,
      ownDns: balanced || outbounds.any((o) => o.containsKey('targetStrategy')),
    );
  }

  /// [onlyApps]: "only these apps use the VPN": after the direct rules
  /// (LAN, Iranian sites, pass-through), those apps go to the VPN and every
  /// other connection arriving on [appInbounds] goes direct.
  ///
  /// [ipv6ByName]: what comes from [appInbounds] over IPv6 takes [_byName]
  /// first, whether it goes to the VPN or, as the user's own line often has
  /// no IPv6 either, direct.
  static List<Map<String, dynamic>> _rules({
    List<Map<String, dynamic>> lead = const [],
    required bool bypassLan,
    required CompiledRules rules,
    required List<String> bypassApps,
    required bool balanced,
    required bool ownDns,
    List<String> onlyApps = const [],
    List<String> appInbounds = const [],
    bool ipv6ByName = false,
  }) {
    // IP rules see a site's IPv4 addresses only once the router has looked its
    // name up, which it does when no rule matched ([_routing]): not in Auto
    // or with [onlyApps], where one always does.
    final looksUp = rules.ips.isNotEmpty && !balanced && onlyApps.isEmpty;
    List<Map<String, dynamic>> direct(Map<String, dynamic> rule) => [
          if (ipv6ByName)
            {
              ...rule,
              'inboundTag': appInbounds,
              'network': 'tcp',
              // Internet addresses: a local device's name means nothing to
              // the DNS used here.
              if (rule.containsKey('ip')) 'source': ['::/0'] else 'ip': ['2000::/3'],
              'outboundTag': 'direct-by-name',
            },
          {...rule, 'outboundTag': 'direct'},
        ];
    return [
      ...lead,
      // Xray's own DNS lookups go where browsing goes.
      if (ownDns) {'inboundTag': ['dns-internal'], if (balanced) 'balancerTag': 'auto' else 'outboundTag': 'proxy'},
      if (ipv6ByName) {'inboundTag': ['tun-direct-by-name'], 'outboundTag': 'direct'},
      if (bypassApps.isNotEmpty) ...direct({'process': bypassApps}),
      if (bypassLan) {'ip': lanCidrs, 'outboundTag': 'direct'},
      if (bypassLan) {'domain': lanDomains, 'outboundTag': 'direct'},
      if (rules.domains.isNotEmpty) ...direct({'domain': rules.domains}),
      if (rules.ips.isNotEmpty) ...direct({'ip': rules.ips}),
      if (ipv6ByName)
        {
          'inboundTag': appInbounds,
          'network': 'tcp',
          // Matching the IPv6 address itself would keep the router from
          // looking the name up, so this matches what it finds.
          if (looksUp) ...{
            'source': ['::/0'],
            'ip': ['0.0.0.0/0'],
          } else
            'ip': ['::/0'],
          if (onlyApps.isNotEmpty) 'process': onlyApps,
          'outboundTag': 'by-name',
        },
      if (onlyApps.isNotEmpty) {'process': onlyApps, if (balanced) 'balancerTag': 'auto' else 'outboundTag': 'proxy'},
      if (onlyApps.isNotEmpty && appInbounds.isNotEmpty) ...direct({'inboundTag': appInbounds}),
      if (balanced) {'network': 'tcp,udp', 'balancerTag': 'auto'},
    ];
  }

  static Map<String, dynamic> _routing(List<Map<String, dynamic>> rules, CompiledRules compiled, bool balanced) => {
        // IP rules (geoip:ir, CIDRs) only see IPs. With them, names that no
        // domain rule matched are resolved so e.g. an Iranian site's IP still
        // goes direct; without them, skip the lookup.
        'domainStrategy': compiled.ips.isEmpty ? 'AsIs' : 'IPIfNonMatch',
        'rules': rules,
        if (balanced)
          'balancers': [
            {
              'tag': 'auto',
              'selector': ['proxy-'],
              'strategy': {'type': 'leastPing'},
              'fallbackTag': 'proxy-0',
            }
          ],
      };

  static const _observatory = {
    'subjectSelector': ['proxy-'],
    'probeURL': probeUrl,
    'probeInterval': '1m',
    'enableConcurrency': true,
  };

  /// Config for an actual connection: a SOCKS and an HTTP inbound on
  /// [listen], the proxy (or for Auto, [balanced]'s configs behind a
  /// balancer), and direct rules for apps, LAN and exclusions.
  ///
  /// [shareEntry]: the loopback entry the separate share core hands shared
  /// devices' traffic to, which goes straight to the VPN (see
  /// [ShareConfig.rules]). [onlyApps]: desktop "only these apps" (process
  /// names or paths). [wireGuardHosts]: the addresses of the WireGuard
  /// servers given by name (see [_proxies]). The others' names stay with the
  /// system, which also finds out which of their addresses works.
  static Map<String, dynamic> connection(
    V2rayProfile p, {
    required int socksPort,
    required int httpPort,
    bool bypassLan = true,
    CompiledRules rules = CompiledRules.empty,
    ProxyAuth? httpAuth,
    String listen = '127.0.0.1',
    String logLevel = 'warning',
    List<V2rayProfile> balanced = const [],
    FragmentOptions? fragment,
    List<String> bypassApps = const [],
    List<String> onlyApps = const [],
    ShareEntry? shareEntry,
    Map<String, List<String>> wireGuardHosts = const {},
  }) {
    const sniffing = {
      'enabled': true,
      'destOverride': ['http', 'tls', 'quic'],
      'routeOnly': true,
    };
    final proxies =
        _proxies(balanced.length > 1 ? balanced : [p], fragment: fragment, wireGuardHosts: wireGuardHosts);
    return {
      // Auto reads the access log to show which config is in use; otherwise
      // skip it (in Tunnel mode it would log every connection on the system).
      'log': {'loglevel': logLevel, if (!proxies.balanced) 'access': 'none'},
      'inbounds': [
        {
          'tag': 'socks',
          'listen': listen,
          'port': socksPort,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true},
          'sniffing': sniffing,
        },
        {
          'tag': 'http',
          'listen': listen,
          'port': httpPort,
          'protocol': 'http',
          'settings': {
            if (httpAuth != null)
              'accounts': [
                {'user': httpAuth.user, 'pass': httpAuth.pass}
              ],
          },
          'sniffing': sniffing,
        },
        if (shareEntry != null) ShareConfig.entryInbound(shareEntry),
      ],
      'outbounds': [
        ...proxies.outbounds,
        {'tag': 'direct', 'protocol': 'freedom'},
        {'tag': 'block', 'protocol': 'blackhole'},
      ],
      'routing': _routing(
        _rules(
          lead: [
            if (shareEntry != null) ...ShareConfig.rules(ShareConfig.entryTag, balanced: proxies.balanced),
          ],
          bypassLan: bypassLan,
          rules: rules,
          bypassApps: bypassApps,
          balanced: proxies.balanced,
          ownDns: proxies.ownDns,
          onlyApps: onlyApps,
          appInbounds: const ['socks', 'http'],
        ),
        rules,
        proxies.balanced,
      ),
      if (proxies.balanced) 'observatory': _observatory,
      'dns': {
        'servers': dnsServers,
        if (proxies.ownDns) 'tag': 'dns-internal',
      },
    };
  }

  /// Tunnel mode on desktop: Xray's TUN inbound routes the whole system
  /// through itself (`autoSystemRoutingTable`), keeping its own sockets on
  /// the physical interface (`autoOutboundsInterface`, "auto" by default).
  /// The system's DNS queries reaching the TUN on port 53 are answered by
  /// Xray's DNS, which asks [dnsServers] through the VPN.
  ///
  /// [hosts] pins the servers' names to addresses looked up before the
  /// tunnel came up, so resolving them never needs the tunnel itself. An
  /// HTTP inbound on [httpPort] tells IRNet the core is up (and serves its
  /// health checks). It has no tag: Xray starts inbounds with a tag first, in
  /// any order, and those without one after them, so once it answers, the
  /// TUN has its routes and it's safe to stop the tunnel before it.
  ///
  /// [slot]: a running tunnel is changed by starting the next one beside it
  /// in the other slot, see [TunnelSlot].
  ///
  /// [os] is windows, macos or linux. On Windows the TUN adapter carries
  /// the DNS servers and WFP filters keep DNS from leaking past it; on Linux
  /// with systemd-resolved ([linuxResolved]) the resolver is pointed at the
  /// TUN; on macOS the helper script sets the services' DNS servers.
  ///
  /// Many servers have no IPv6, and an app can't tell: the TUN itself accepts
  /// its IPv6 connection, so it never falls back to IPv4, and every site with
  /// an IPv6 address stays unreachable behind a VPN that looks connected. So
  /// the tunnel's DNS gives out no IPv6 addresses. Apps that look names up
  /// themselves (browsers with "secure DNS") still get them:
  /// - On Windows the TUN takes no IPv6 route ([tunRoutes]) and the WFP
  ///   filters keep IPv6 from leaving beside it ([windowsLeakFilters]).
  /// - macOS and Linux have no such filters, so there IPv6 stays in the TUN,
  ///   and what opens a site goes to the server by name ([_byName]).
  ///
  /// Only the names in [serverNames], the servers saved when the tunnel
  /// starts, keep their IPv6 addresses: IRNet looks its other servers up
  /// through the tunnel, to test or switch to them, and some have nothing
  /// else. (One of those that is added later needs a disconnect first.)
  static Map<String, dynamic> tunnel(
    V2rayProfile p, {
    required int httpPort,
    required String os,
    bool bypassLan = true,
    CompiledRules rules = CompiledRules.empty,
    Map<String, List<String>> hosts = const {},
    bool linuxResolved = false,
    List<V2rayProfile> balanced = const [],
    FragmentOptions? fragment,
    List<String> bypassApps = const [],
    List<String> onlyApps = const [],
    ShareEntry? shareEntry,
    TunnelSlot slot = TunnelSlot.first,
    List<String> serverNames = const [],
  }) {
    // Where system DNS can't be captured, let the proxy see the sniffed
    // name rather than an address a poisoned resolver may have handed out.
    final dnsCaptured = os != 'linux' || linuxResolved;
    // Without captured DNS everything goes by name already.
    final ipv6ByName = os != 'windows' && dnsCaptured;
    // Xray looks up no name that comes back from [_byName], so those reach
    // WireGuard as they are.
    final proxies = _proxies(balanced.length > 1 ? balanced : [p],
        fragment: fragment, hosts: hosts, wireGuardIpv6: WireGuardIpv6.notPrivate);
    final routing = _rules(
      lead: [
        if (shareEntry != null) ...ShareConfig.rules(ShareConfig.entryTag, balanced: proxies.balanced),
        {
          'inboundTag': ['tun'],
          'port': 53,
          'outboundTag': 'dns-out',
        },
      ],
      bypassLan: bypassLan,
      rules: rules,
      bypassApps: bypassApps,
      balanced: proxies.balanced,
      ownDns: proxies.ownDns,
      onlyApps: onlyApps,
      appInbounds: const ['tun'],
      ipv6ByName: ipv6ByName,
    );
    return {
      // No "access" key: the privileged helpers refuse log paths outright.
      'log': {'loglevel': 'warning'},
      'inbounds': [
        {
          'tag': 'tun',
          'port': 0,
          'protocol': 'tun',
          'settings': {
            if (os == 'windows') 'name': slot == TunnelSlot.first ? 'IRNet' : 'IRNet 2',
            if (os == 'linux') 'name': slot == TunnelSlot.first ? 'irnet0' : 'irnet1',
            'mtu': 1500,
            'gateway': slot == TunnelSlot.first ? tunGateway : tunGateway2,
            'autoSystemRoutingTable': tunRoutes(os, slot),
            if (os == 'windows') 'dns': tunDnsServers,
            if (os == 'windows') 'autoSystemWfpBlockLeak': windowsLeakFilters,
            if (os == 'linux' && linuxResolved) 'autoSystemDnsToGateway': true,
          },
          'sniffing': {
            'enabled': true,
            'destOverride': ['http', 'tls', 'quic'],
            'routeOnly': dnsCaptured,
          },
        },
        {
          'listen': '127.0.0.1',
          'port': httpPort,
          'protocol': 'http',
          'settings': <String, dynamic>{},
        },
        // Loopback and password-protected, so the admin helpers accept it.
        if (shareEntry != null) ShareConfig.entryInbound(shareEntry),
      ],
      'outbounds': [
        ...proxies.outbounds,
        {
          'tag': 'direct',
          'protocol': 'freedom',
          // Names of pass-through sites resolve through Xray's DNS (via the
          // VPN), not the system's, which would loop back into the TUN.
          // (freedom's own domainStrategy/targetStrategy are deprecated.)
          'streamSettings': {
            'sockopt': {'domainStrategy': 'UseIP'},
          },
        },
        {'tag': 'block', 'protocol': 'blackhole'},
        {'tag': 'dns-out', 'protocol': 'dns'},
        if (ipv6ByName) ...[_byName('by-name'), _byName('direct-by-name')],
      ],
      'routing': _routing(routing, rules, proxies.balanced),
      if (proxies.balanced) 'observatory': _observatory,
      'dns': {
        // Per server, not for all of "dns": that would hide the pinned
        // address of a VPN server that only has an IPv6 one as well.
        'servers': [
          if (serverNames.isNotEmpty)
            for (final s in dnsServers)
              {
                'address': s,
                'queryStrategy': 'UseIP',
                'domains': [for (final n in serverNames) 'full:${n.toLowerCase()}'],
                // For these names only, and these names need no more: each
                // server that doesn't answer takes 4 s of the 8 s that
                // IRNet's lookups have.
                'skipFallback': true,
                if (s == dnsServers.last) 'finalQuery': true,
              },
          for (final s in dnsServers) {'address': s, 'queryStrategy': 'UseIPv4'}
        ],
        if (proxies.ownDns) 'tag': 'dns-internal',
        if (hosts.isNotEmpty) 'hosts': hosts,
      },
    };
  }

  /// Reads the site's name from an app's IPv6 connection (TLS, HTTP) and
  /// routes it again under that name, from the inbound "tun-[tag]". To the
  /// VPN, the server then looks the name up and connects by whatever it has;
  /// direct, the tunnel's DNS does, which gives out IPv4 (so a site that only
  /// has IPv6 fails there). Without a name it goes on to the IPv6 address.
  ///
  /// The name wins over the address: over IPv6, a connection that names
  /// another site than the one it's for (fake-TLS and HTTP proxies) goes to
  /// the site it names.
  ///
  /// TCP only: answers to a UDP packet (QUIC) sent by name can come from the
  /// site's IPv4 address, which the app didn't ask. Browsers then use TCP.
  static Map<String, dynamic> _byName(String tag) => {
        'tag': tag,
        'protocol': 'loopback',
        'settings': {
          'inboundTag': 'tun-$tag',
          'sniffing': {
            'enabled': true,
            'destOverride': ['http', 'tls'],
            'routeOnly': false,
          },
        },
      };

  /// Android Tunnel mode on phones with cloned apps (Samsung Dual Messenger):
  /// Xray reads the VPN interface itself instead of tun2socks, so the VPN can
  /// exclude no app. Samsung puts its clones (another user) in a VPN only
  /// when the VPN has no app list at all, and IRNet would otherwise exclude
  /// itself plus the bypass list.
  ///
  /// So nothing is excluded by package:
  /// - Xray's own connections leave by the physical interface: every
  ///   outbound's sockopt "interface", which the VPN service sets to the
  ///   current network's ([unboundInterface] until then binds to nothing:
  ///   no connection rather than one looping through the tunnel).
  /// - The servers' names are pinned ([hosts]), so reaching them never needs
  ///   DNS through the tunnel.
  /// - Bypassed apps go direct by app id ([bypassAppIds]: the uid without
  ///   its user, so a clone matches too), their DNS included.
  /// The SOCKS and HTTP inbounds stay for IRNet's own requests and probes.
  static Map<String, dynamic> androidTunnel(
    V2rayProfile p, {
    required int socksPort,
    required int httpPort,
    ProxyAuth? httpAuth,
    bool bypassLan = true,
    CompiledRules rules = CompiledRules.empty,
    Map<String, List<String>> hosts = const {},
    List<V2rayProfile> balanced = const [],
    FragmentOptions? fragment,
    List<String> bypassAppIds = const [],
    List<String> onlyAppIds = const [],
    ShareEntry? shareEntry,
  }) {
    const sniffing = {
      'enabled': true,
      'destOverride': ['http', 'tls', 'quic'],
      'routeOnly': true,
    };
    final proxies = _proxies(balanced.length > 1 ? balanced : [p], fragment: fragment, hosts: hosts);
    final routing = _rules(
      lead: [
        if (shareEntry != null) ...ShareConfig.rules(ShareConfig.entryTag, balanced: proxies.balanced),
        // Before the DNS rule: a bypassed app's lookups go direct too. Only
        // the tunnel's connections have an app to look up.
        if (bypassAppIds.isNotEmpty)
          {
            'inboundTag': ['tun'],
            'process': bypassAppIds,
            'outboundTag': 'direct',
          },
        {
          'inboundTag': ['tun'],
          'port': 53,
          'outboundTag': 'dns-out',
        },
      ],
      bypassLan: bypassLan,
      rules: rules,
      bypassApps: const [],
      balanced: proxies.balanced,
      ownDns: proxies.ownDns,
      onlyApps: onlyAppIds,
      appInbounds: const ['tun'],
    );
    return {
      // No access log: it would list every connection on the phone.
      'log': {'loglevel': 'warning', 'access': 'none'},
      'inbounds': [
        {
          'tag': 'tun',
          'port': 0,
          'protocol': 'tun',
          'settings': {'name': 'xray0', 'mtu': 1500},
          'sniffing': sniffing,
        },
        {
          'tag': 'socks',
          'listen': '127.0.0.1',
          'port': socksPort,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true},
          'sniffing': sniffing,
        },
        {
          'tag': 'http',
          'listen': '127.0.0.1',
          'port': httpPort,
          'protocol': 'http',
          'settings': {
            if (httpAuth != null)
              'accounts': [
                {'user': httpAuth.user, 'pass': httpAuth.pass}
              ],
          },
          'sniffing': sniffing,
        },
        if (shareEntry != null) ShareConfig.entryInbound(shareEntry),
      ],
      'outbounds': [
        for (final o in proxies.outbounds) _unbound(o),
        _unbound({
          'tag': 'direct',
          'protocol': 'freedom',
          // Names resolve through Xray's DNS rather than the system's, which
          // would go through the tunnel and back.
          'streamSettings': {
            'sockopt': {'domainStrategy': 'UseIP'},
          },
        }),
        {'tag': 'block', 'protocol': 'blackhole'},
        // It forwards some queries itself.
        _unbound({'tag': 'dns-out', 'protocol': 'dns'}),
      ],
      'routing': _routing(routing, rules, proxies.balanced),
      if (proxies.balanced) 'observatory': _observatory,
      'dns': {
        'servers': dnsServers,
        if (proxies.ownDns) 'tag': 'dns-internal',
        if (hosts.isNotEmpty) 'hosts': hosts,
      },
    };
  }

  /// Interface name that binds to nothing (flutter_v2ray's NO_INTERFACE),
  /// until the VPN service sets the real one.
  static const unboundInterface = 'irnet-unbound';

  static Map<String, dynamic> _unbound(Map<String, dynamic> out) {
    final stream = Map<String, dynamic>.of((out['streamSettings'] as Map<String, dynamic>?) ?? const {});
    stream['sockopt'] = {...?(stream['sockopt'] as Map<String, dynamic>?), 'interface': unboundInterface};
    return {...out, 'streamSettings': stream};
  }

  /// How the core connects to a server whose addresses were looked up
  /// beforehand. By itself Xray picks one of them at random, also an IPv6 one
  /// on a line without IPv6: with two of each, 1 connection in 20 failed. So
  /// it tries them in turn, IPv4 first, the next one after 250 ms or as soon
  /// as one fails, and keeps the first that connects.
  static const pinnedSockopt = <String, dynamic>{
    'domainStrategy': 'UseIP',
    'happyEyeballs': {'tryDelayMs': 250},
  };

  /// The TUN's point-to-point network (Xray's own macOS/FreeBSD default).
  static const tunGateway = ['169.254.10.1/30'];

  /// The same for [TunnelSlot.second].
  static const tunGateway2 = ['169.254.10.5/30'];

  /// The routes that bring everything into the TUN. Two tunnels that overlap
  /// must not share one (the second would fail to add it), and the one with
  /// the smaller networks gets the traffic. Either set covers everything (on
  /// Windows all of IPv4, see [windowsLeakFilters]), so no packet finds
  /// another way out whichever of them stops.
  ///
  /// Xray picks the interface for its own connections from the default
  /// routes. Linux tunnels have none in either slot, so that a new core
  /// never connects through the tunnel it replaces; macOS cores split the
  /// default route by themselves. Windows keeps a real default route in the
  /// first slot, which is what makes it report the tunnel as online.
  static List<String> tunRoutes(String os, TunnelSlot slot) {
    const halves = ['0.0.0.0/1', '128.0.0.0/1', '::/1', '8000::/1'];
    final first = slot == TunnelSlot.first;
    return switch (os) {
      'linux' => first
          ? halves
          : const [
              '0.0.0.0/2', '64.0.0.0/2', '128.0.0.0/2', '192.0.0.0/2', //
              '::/2', '4000::/2', '8000::/2', 'c000::/2',
            ],
      // Xray turns a macOS default route into 1.0.0.0/8, 2.0.0.0/7, 4.0.0.0/6
      // and so on; these are the halves of those.
      'macos' when !first => const [
          '1.0.0.0/9', '1.128.0.0/9', '2.0.0.0/8', '3.0.0.0/8', '4.0.0.0/7', '6.0.0.0/7', //
          '8.0.0.0/6', '12.0.0.0/6', '16.0.0.0/5', '24.0.0.0/5', '32.0.0.0/4', '48.0.0.0/4',
          '64.0.0.0/3', '96.0.0.0/3', '128.0.0.0/2', '192.0.0.0/2',
          '100::/9', '180::/9', '200::/8', '300::/8', '400::/7', '600::/7', //
          '800::/6', 'c00::/6', '1000::/5', '1800::/5', '2000::/4', '3000::/4',
          '4000::/3', '6000::/3', '8000::/2', 'c000::/2',
        ],
      'windows' => first ? const ['0.0.0.0/0'] : const ['0.0.0.0/1', '128.0.0.0/1'],
      _ => const ['0.0.0.0/0', '::/0'],
    };
  }

  /// What the Windows tunnel's WFP filters keep from leaving beside it: DNS,
  /// and all IPv6, which has no route into it, except on the local network
  /// (printers, file shares). Apps get an error at once and use IPv4.
  static const windowsLeakFilters = ['dns', '[::/0]:allexceptlan'];

  /// System DNS servers while tunnelled; they sit behind the TUN's routes, so
  /// their queries reach Xray's DNS rather than the network.
  static const tunDnsServers = ['1.1.1.1', '8.8.8.8'];

  /// One core instance that tests many configs at once: an HTTP inbound per
  /// config on its own port, each routed to that config's outbound.
  /// [bindInterface]: in Tunnel mode, the physical interface the test
  /// connections must leave by, or they'd go through the VPN first.
  /// [hosts]: as for [tunnel], the addresses to use for servers given by name.
  static Map<String, dynamic> tester(List<({V2rayProfile profile, int port})> entries,
      {String? bindInterface, Map<String, List<String>> hosts = const {}}) {
    Map<String, dynamic> bound(Map<String, dynamic> out) {
      final pinned = hosts.isNotEmpty && out['protocol'] != 'wireguard';
      if (bindInterface == null && !pinned) return out;
      final stream = (out['streamSettings'] as Map<String, dynamic>?) ?? <String, dynamic>{};
      stream['sockopt'] = {
        ...?(stream['sockopt'] as Map<String, dynamic>?),
        if (pinned) ...pinnedSockopt,
        if (bindInterface != null) 'interface': bindInterface,
      };
      return {...out, 'streamSettings': stream};
    }

    return {
      'log': {'loglevel': 'warning'},
      if (hosts.isNotEmpty) 'dns': {'hosts': hosts},
      'inbounds': [
        for (var i = 0; i < entries.length; i++)
          {
            'tag': 'in$i',
            'listen': '127.0.0.1',
            'port': entries[i].port,
            'protocol': 'http',
            'settings': <String, dynamic>{},
          },
      ],
      'outbounds': [
        // A test opens one site by name, which a connection reaches over
        // IPv4 too, and there is no DNS here to look it up with.
        for (var i = 0; i < entries.length; i++)
          bound(outbound(entries[i].profile, tag: 'out$i', wireGuardIpv6: WireGuardIpv6.none)),
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      'routing': {
        'domainStrategy': 'AsIs',
        'rules': [
          for (var i = 0; i < entries.length; i++)
            {
              'inboundTag': ['in$i'],
              'outboundTag': 'out$i',
            },
        ],
      },
    };
  }

  static String encode(Map<String, dynamic> config, {bool pretty = false}) =>
      pretty ? const JsonEncoder.withIndent('  ').convert(config) : jsonEncode(config);

  // ───────────────────────────── Android routes ─────────────────────────────

  /// IPv4 routes covering everything except [excluded] CIDRs (and plain
  /// IPs). Android's VpnService takes routes to include, not to skip.
  static List<String> ipv4RoutesExcluding(Iterable<String> excluded) {
    const total = 4294967296; // 2^32
    final ranges = <List<int>>[];
    for (final e in excluded) {
      final slash = e.indexOf('/');
      final ip = ShareLinkParser.parseIpv4(slash < 0 ? e : e.substring(0, slash));
      if (ip == null) continue;
      final bits = slash < 0 ? 32 : int.tryParse(e.substring(slash + 1));
      if (bits == null || bits < 0 || bits > 32) continue;
      final size = _pow2(32 - bits);
      final start = ip - ip % size;
      ranges.add([start, start + size - 1]);
    }
    ranges.sort((a, b) => a[0].compareTo(b[0]));
    final routes = <String>[];
    var next = 0;
    for (final r in ranges) {
      if (r[0] > next) routes.addAll(_cidrsBetween(next, r[0] - 1));
      if (r[1] + 1 > next) next = r[1] + 1;
    }
    if (next < total) routes.addAll(_cidrsBetween(next, total - 1));
    return routes;
  }

  static List<String> _cidrsBetween(int start, int end) {
    final out = <String>[];
    while (start <= end) {
      var size = 1;
      // Grow the block while it stays aligned and inside the gap.
      while (start % (size * 2) == 0 && start + size * 2 - 1 <= end && size < 4294967296) {
        size *= 2;
      }
      var bits = 32;
      for (var s = size; s > 1; s ~/= 2) {
        bits--;
      }
      out.add('${_ipv4String(start)}/$bits');
      start += size;
    }
    return out;
  }

  static int _pow2(int n) {
    var v = 1;
    for (var i = 0; i < n; i++) {
      v *= 2;
    }
    return v;
  }

  static String _ipv4String(int v) =>
      '${v ~/ 16777216}.${(v ~/ 65536) % 256}.${(v ~/ 256) % 256}.${v % 256}';

  static List<String> _list(String s) =>
      s.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();

  static Map<String, dynamic>? _jsonObject(String s) {
    if (s.trim().isEmpty) return null;
    try {
      final v = jsonDecode(s);
      return v is Map ? v.cast<String, dynamic>() : null;
    } on FormatException {
      return null;
    }
  }
}
