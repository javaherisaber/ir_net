import 'leak_item.dart';

/// How a service's answers are read. Each rule knows what its services send
/// when they refuse where you appear to be (checked in December 2026 from an
/// Iranian line and from a German VPN exit).
enum ProbeRule {
  /// Google's front end. Sanctioned countries get a bare "403. That's an
  /// error." HTML page; everyone else gets the page, a sign-in redirect, or
  /// the API's own JSON error.
  google,

  /// A web app behind Cloudflare (claude.ai, chatgpt.com). Regions it doesn't
  /// serve are redirected to an "unavailable in your region" page or refused;
  /// a 403 that Cloudflare marks as a bot challenge still means the region
  /// was accepted.
  webApp,

  /// An API that wants a key (api.anthropic.com, api.openai.com): 401 without
  /// one, 403 from regions it doesn't serve ("Request not allowed",
  /// "unsupported_country_region_territory").
  keyedApi,
}

/// One address a service is checked at.
class ServiceProbe {
  const ServiceProbe(this.url, this.rule, {this.method = 'GET'});

  final String url;
  final ProbeRule rule;

  /// HEAD for pages, so nothing is downloaded; GET for APIs, whose short
  /// answer says more.
  final String method;

  String get host => Uri.parse(url).host;
}

/// A well-known service that refuses some countries, Iran among them, so its
/// answer shows whether its traffic leaks past the VPN.
class KnownService {
  const KnownService({
    required this.id,
    required this.name,
    required this.url,
    required this.probes,
    this.traceUrl,
    String? shortName,
  }) : _shortName = shortName;

  final String id;
  final String name;
  final String? _shortName;

  /// Names the service in sentences ("Google refuses…").
  String get shortName => _shortName ?? name;

  /// Opened from the service's row.
  final String url;
  final List<ServiceProbe> probes;

  /// Cloudflare's /cdn-cgi/trace on the service's own host: the address and
  /// country the service sees you from.
  final String? traceUrl;

  static const gemini = KnownService(
    id: 'gemini',
    name: 'Gemini',
    url: 'https://gemini.google.com',
    probes: [
      ServiceProbe('https://gemini.google.com/', ProbeRule.google, method: 'HEAD'),
      ServiceProbe('https://generativelanguage.googleapis.com/v1beta/models', ProbeRule.google),
    ],
  );

  static const claude = KnownService(
    id: 'claude',
    name: 'Claude',
    url: 'https://claude.ai',
    probes: [
      ServiceProbe('https://claude.ai/', ProbeRule.webApp, method: 'HEAD'),
      ServiceProbe('https://api.anthropic.com/v1/models', ProbeRule.keyedApi),
    ],
    traceUrl: 'https://claude.ai/cdn-cgi/trace',
  );

  static const chatgpt = KnownService(
    id: 'chatgpt',
    name: 'ChatGPT',
    url: 'https://chatgpt.com',
    probes: [
      ServiceProbe('https://chatgpt.com/', ProbeRule.webApp, method: 'HEAD'),
      ServiceProbe('https://api.openai.com/v1/models', ProbeRule.keyedApi),
    ],
    traceUrl: 'https://chatgpt.com/cdn-cgi/trace',
  );

  /// Firebase's console and APIs, Google Cloud's console and Android's
  /// developer site: Google refuses all of them from Iran.
  static const google = KnownService(
    id: 'google',
    name: 'Firebase & Google services',
    shortName: 'Google',
    url: 'https://console.firebase.google.com',
    probes: [
      ServiceProbe('https://console.firebase.google.com/', ProbeRule.google, method: 'HEAD'),
      ServiceProbe('https://firebase.googleapis.com/v1beta1/projects', ProbeRule.google),
      ServiceProbe('https://console.cloud.google.com/', ProbeRule.google, method: 'HEAD'),
      ServiceProbe('https://developer.android.com/', ProbeRule.google, method: 'HEAD'),
    ],
  );

  static const all = [gemini, claude, chatgpt, google];
}

enum ServiceState { checking, available, blocked, unreachable }

/// What one of a service's addresses answered.
class ProbeResult {
  const ProbeResult(this.probe, this.state, {this.ms, this.failure});

  final ServiceProbe probe;

  /// [ServiceState.available], [ServiceState.blocked] or
  /// [ServiceState.unreachable].
  final ServiceState state;

  /// How long the answer took.
  final int? ms;

  /// Why it isn't available.
  final LeakFailure? failure;
}

/// The address and country a service behind Cloudflare sees you from.
class SeenFrom {
  const SeenFrom(this.ip, this.countryCode);

  final String ip;

  /// Two letters, as Cloudflare gives them ("XX" when it doesn't know).
  final String countryCode;

  bool get isIran => countryCode == 'IR';

  /// From the "key=value" lines of /cdn-cgi/trace.
  static SeenFrom? parseTrace(String body) {
    final fields = <String, String>{};
    for (final line in body.split('\n')) {
      final eq = line.indexOf('=');
      if (eq > 0) fields[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
    }
    final ip = fields['ip'], loc = fields['loc'];
    if (ip == null || ip.isEmpty || loc == null || loc.length != 2) return null;
    return SeenFrom(ip, loc.toUpperCase());
  }
}

/// The last check of a [KnownService].
class ServiceStatus {
  const ServiceStatus(this.service, {this.probes = const [], this.seen, this.checkedAt, this.refreshing = false});

  final KnownService service;

  /// Empty until the first check finishes.
  final List<ProbeResult> probes;
  final SeenFrom? seen;
  final DateTime? checkedAt;

  /// A new check is running; [state] is still the last one's.
  final bool refreshing;

  ServiceState get state {
    if (probes.isEmpty) return ServiceState.checking;
    if (seen?.isIran == true || probes.any((p) => p.state == ServiceState.blocked)) return ServiceState.blocked;
    if (probes.any((p) => p.state == ServiceState.unreachable)) return ServiceState.unreachable;
    return ServiceState.available;
  }

  /// Whether the service shows a leak: it refuses you or can't be reached.
  bool get failed => state == ServiceState.blocked || state == ServiceState.unreachable;

  /// Why it isn't available: being seen from Iran says the most, then a
  /// refusal, then an address that couldn't be reached.
  LeakFailure? get failure {
    final seen = this.seen;
    if (seen != null && seen.isIran) return LeakFailure.seenFromIran(service.shortName, seen.ip);
    for (final state in const [ServiceState.blocked, ServiceState.unreachable]) {
      for (final p in probes) {
        if (p.state == state && p.failure != null) return p.failure;
      }
    }
    return null;
  }

  ProbeResult? resultFor(ServiceProbe probe) {
    for (final p in probes) {
      if (p.probe.url == probe.url) return p;
    }
    return null;
  }

  ServiceStatus copyWith({bool? refreshing}) => ServiceStatus(service,
      probes: probes, seen: seen, checkedAt: checkedAt, refreshing: refreshing ?? this.refreshing);
}
