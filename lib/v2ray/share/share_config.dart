import '../share_link.dart';
import 'share_models.dart';

export 'share_models.dart' show ShareEntry;

/// Xray config pieces for sharing a VPN, and the configs connected devices
/// get. Field names were checked against Xray v26 (`xray run -test`).
class ShareConfig {
  ShareConfig._();

  /// The WireGuard server inbound.
  static const inboundTag = 'share';

  /// The VPN core's SOCKS entry for shared traffic.
  static const entryTag = 'share-in';

  /// The WireGuard server shared devices connect to. It answers nothing to
  /// a device without a paired key, so it listens on every address: the
  /// hotspot's can change and appear after sharing starts. No sniffing, so
  /// the block rule below always sees the real address.
  static Map<String, dynamic> wireGuardInbound(ShareServerSpec s) => {
        'tag': inboundTag,
        'listen': '0.0.0.0',
        'port': s.port,
        'protocol': 'wireguard',
        'settings': {
          'secretKey': s.privateKey,
          'mtu': ShareNet.mtu,
          // Apps can't make kernel TUN devices on Android; keep every
          // platform on the same (gVisor) stack.
          'noKernelTun': true,
          'peers': [
            for (final d in s.peers)
              {
                'publicKey': d.publicKey,
                'allowedIPs': ['${d.address}/32'],
              }
          ],
        },
      };

  /// In IRNet's VPN core: where the share core hands shared traffic over.
  /// Loopback and password-protected, so only the share core uses it (and
  /// the desktop admin helpers accept it).
  static Map<String, dynamic> entryInbound(ShareEntry e) => {
        'tag': entryTag,
        'listen': '127.0.0.1',
        'port': e.port,
        'protocol': 'socks',
        'settings': {
          'auth': 'password',
          'accounts': [
            {'user': e.user, 'pass': e.pass}
          ],
          'udp': true,
        },
      };

  /// Routing for traffic arriving on [inbound]: never this device's own
  /// networks; everything else straight to the VPN server, skipping this
  /// device's own rules (the connected device already applied its own:
  /// apps, LAN, Iranian sites).
  static List<Map<String, dynamic>> rules(String inbound, {required bool balanced, String? outboundTag}) => [
        {
          'inboundTag': [inbound],
          'ip': ShareNet.blockedCidrs,
          'outboundTag': 'block',
        },
        {
          'inboundTag': [inbound],
          if (outboundTag != null)
            'outboundTag': outboundTag
          else if (balanced)
            'balancerTag': 'auto'
          else
            'outboundTag': 'proxy',
        },
      ];

  /// The share core: a WireGuard server whose traffic leaves through
  /// [entry] (IRNet's VPN core), or with [direct], through this device's
  /// connection as it is (another VPN app's tunnel, or the plain line), or
  /// with neither, nowhere: devices stay connected but get no traffic
  /// through, rather than leaking past the VPN.
  static Map<String, dynamic> shareCore(ShareServerSpec s, {ShareEntry? entry, bool direct = false}) => {
        'log': {'loglevel': 'warning', 'access': 'none'},
        'inbounds': [wireGuardInbound(s)],
        'outbounds': [
          if (entry != null)
            {
              'tag': 'out',
              'protocol': 'socks',
              'settings': {
                'servers': [
                  {
                    'address': '127.0.0.1',
                    'port': entry.port,
                    'users': [
                      {'user': entry.user, 'pass': entry.pass}
                    ],
                  }
                ],
              },
            }
          else if (direct)
            {'tag': 'out', 'protocol': 'freedom'}
          else
            {'tag': 'out', 'protocol': 'blackhole'},
          {'tag': 'block', 'protocol': 'blackhole'},
        ],
        'routing': {
          'domainStrategy': 'AsIs',
          'rules': rules(inboundTag, balanced: false, outboundTag: 'out'),
        },
      };

  /// The share core for while IRNet's VPN is on and while it's off: the
  /// VPN gets shared traffic whenever it's up; while it's down [route]
  /// decides between this device's connection and nothing.
  static ({Map<String, dynamic> vpnOn, Map<String, dynamic> vpnOff}) cores(
    ShareServerSpec s, {
    required ShareRoute route,
    required ShareEntry entry,
  }) =>
      (
        vpnOn: shareCore(s, entry: entry),
        vpnOff: shareCore(s, direct: route == ShareRoute.device),
      );

  /// `irnetshare` / `irnethotspot`: what marks a wireguard:// link as a
  /// share (read by ShareLinkParser into WireGuardOptions.share).
  static const linkHostParam = 'irnetshare';
  static const linkHotspotParam = 'irnethotspot';

  /// The sharing device's own hotspot a share was paired over (ShareWifi).
  static const linkWifiParam = 'irnetwifi';
  static const linkWifiPassParam = 'irnetwifipass';
  static const linkWifiSecurityParam = 'irnetwifisec';

  /// The comment a QR config carries for IRNet ("# IRNet share = <id> [hotspot]");
  /// WireGuard apps skip comments.
  static const confMarker = 'IRNet share';

  /// The config a device pairs into, as a link IRNet stores like any other.
  static String clientLink({
    required String privateKey,
    required String hostId,
    required String hostName,
    required String address,
    required String endpointHost,
    required int port,
    required bool hotspot,
    ShareWifi? wifi,
  }) {
    final host = endpointHost.contains(':') ? '[$endpointHost]' : endpointHost;
    final query = {
      'publickey': hostId,
      'address': '$address/32',
      'mtu': '${ShareNet.mtu}',
      'keepalive': '${ShareNet.keepAlive}',
      linkHostParam: hostId,
      if (hotspot) linkHotspotParam: '1',
      if (wifi != null) ...{
        linkWifiParam: wifi.ssid,
        if (wifi.pass.isNotEmpty) linkWifiPassParam: wifi.pass,
        if (wifi.security != 'wpa2') linkWifiSecurityParam: wifi.security,
      },
    }.entries.map((e) => '${e.key}=${Uri.encodeComponent(e.value)}').join('&');
    return 'wireguard://${Uri.encodeComponent(privateKey)}@$host:$port?$query'
        '#${Uri.encodeComponent(shareName(hostName))}';
  }

  /// The same config as a standard WireGuard file, for the WireGuard apps'
  /// QR scanners (iPhone, or any device without IRNet).
  static String clientConf({
    required String privateKey,
    required String hostId,
    required String hostName,
    required String address,
    required String endpointHost,
    required int port,
    required bool hotspot,
  }) {
    final host = endpointHost.contains(':') ? '[$endpointHost]' : endpointHost;
    return [
      '[Interface]',
      '# Name = ${shareName(hostName)}',
      'PrivateKey = $privateKey',
      'Address = $address/32',
      'DNS = ${ShareNet.dns.join(', ')}',
      'MTU = ${ShareNet.mtu}',
      '',
      '[Peer]',
      'PublicKey = $hostId',
      'AllowedIPs = 0.0.0.0/0, ::/0',
      'Endpoint = $host:$port',
      'PersistentKeepalive = ${ShareNet.keepAlive}',
      '# $confMarker = $hostId${hotspot ? ' hotspot' : ''}',
      '',
    ].join('\n');
  }

  static String shareName(String hostName) => 'Shared from ${hostName.trim().isEmpty ? 'another device' : hostName.trim()}';

  /// The top-level key that marks an Android VPN config for a share over the
  /// sharing device's own hotspot (flutter_v2ray patch 6, ShareWifiRelay).
  static const hotspotRelayKey = 'irnetShareWifi';

  /// Marks [config] (Android) so the VPN joins [share]'s hotspot and sends
  /// the WireGuard outbound for [hostId] over it only: the hotspot has no
  /// internet, so Android wouldn't route anything through it by itself.
  /// Returns whether an outbound was found.
  static bool markHotspotRelay(Map<String, dynamic> config, {required String hostId, required ShareWifi wifi}) {
    final outbounds = config['outbounds'];
    if (outbounds is! List) return false;
    for (final o in outbounds) {
      if (o is! Map || o['protocol'] != 'wireguard') continue;
      final peers = (o['settings'] as Map?)?['peers'];
      if (peers is! List || peers.isEmpty || (peers.first as Map?)?['publicKey'] != hostId) continue;
      final tag = o['tag'];
      if (tag is! String || tag.isEmpty) continue;
      // The relay is on loopback, which no interface reaches. Xray TUN
      // mode's config binds every outbound to a placeholder until the VPN
      // service sets the network's, and it never does for this one: left
      // on, Xray sends the share nothing.
      final sockopt = (o['streamSettings'] as Map?)?['sockopt'];
      if (sockopt is Map && sockopt.containsKey('interface')) sockopt.remove('interface');
      config[hotspotRelayKey] = {
        'tag': tag,
        'ssid': wifi.ssid,
        'pass': wifi.pass,
        'security': wifi.security,
      };
      return true;
    }
    return false;
  }

  /// Whether [link] is a share's config (for the UI).
  static bool isShareLink(String link) => link.startsWith('wireguard://') && link.contains('$linkHostParam=');

  /// Re-exported for callers that only import this file.
  static bool isWireGuardKey(String key) => ShareLinkParser.isWireGuardKey(key);
}
