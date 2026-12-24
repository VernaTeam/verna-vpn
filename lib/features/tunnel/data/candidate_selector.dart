import 'dart:convert';
import 'dart:math';

import '../../configs/domain/vpn_config.dart';

/// Turns the raw inventory into a short list worth trying on the device.
///
/// The API hands back whatever the bot has collected, ordered by `ping_ms`.
/// Handing that straight to the tunnel wastes most of the user's attempts, for
/// three measured reasons:
///
///  1. Only some protocols can run in-app at all. Xray parses vmess, vless,
///     trojan and ss; hysteria2, tuic and wireguard are not supported by the
///     core we embed, and tg_proxy/openvpn/npvt/dark never were.
///  2. `ping_ms` measures the CDN edge for CDN-fronted configs, so it stays
///     2-8ms even when the proxy behind it is dead. Ordering by it is a
///     de-facto "prefer CDN" filter, and over 60 real tunnel tests it halved
///     the success rate (23.3% vs 46.7%, z=2.68, p=0.007).
///  3. The inventory is full of duplicates -- a 2026-08-20 sample found 42% of
///     `ss` entries repeated the same server. Trying one dead host five times
///     burns five of the user's attempts on one failure.
class CandidateSelector {
  const CandidateSelector({this.random});

  /// Injectable for deterministic tests.
  final Random? random;

  /// Protocols the embedded Xray core can actually run.
  static const Set<VpnConfigType> runnableTypes = {
    VpnConfigType.vmess,
    VpnConfigType.vless,
    VpnConfigType.trojan,
    VpnConfigType.ss,
  };

  /// What the bot writes into `country_code` when the real server behind a CDN
  /// cannot be geolocated. It is a marker, not a place.
  static const String cdnMarker = 'CDN';

  /// Picks up to [limit] configs worth trying, best-first.
  ///
  /// [preferredCountry] narrows to one exit country when the user asked for
  /// one; when nothing matches it is ignored rather than returning an empty
  /// list, because a connection in the wrong country beats no connection.
  List<VpnConfig> select(
    List<VpnConfig> pool, {
    int limit = 25,
    String? preferredCountry,
  }) {
    final runnable = pool.where(_isRunnable).toList();

    // One config per server. Later duplicates of the same host:port add
    // nothing but delay.
    final seen = <String>{};
    final unique = <VpnConfig>[];
    for (final config in runnable) {
      final endpoint = _endpointOf(config);
      if (endpoint == null) continue;
      if (!seen.add(endpoint)) continue;
      unique.add(config);
    }

    final direct = <VpnConfig>[];
    final cdn = <VpnConfig>[];
    for (final config in unique) {
      if (config.countryCode.toUpperCase() == cdnMarker) {
        cdn.add(config);
      } else {
        direct.add(config);
      }
    }

    // Shuffle inside each group. The app cannot delete dead configs, so any
    // fixed order means every user retries the same head of the list: if it is
    // dead the whole app looks dead while hundreds of live configs go untried.
    // Random also spreads users over servers instead of hammering one.
    final rng = random ?? Random();
    direct.shuffle(rng);
    cdn.shuffle(rng);

    if (preferredCountry != null && preferredCountry.isNotEmpty) {
      final wanted = preferredCountry.toUpperCase();
      bool matches(VpnConfig c) => c.countryCode.toUpperCase() == wanted;
      final preferred = direct.where(matches).toList();
      final rest = direct.where((c) => !matches(c)).toList();
      direct
        ..clear()
        ..addAll(preferred)
        ..addAll(rest);
    }

    // CDN rows are not banned -- for some types they are most of the pool --
    // they are simply tried last.
    // Servers the bot measured dropping concurrent flows go after everything
    // else. Kept, not removed: a list of nothing but them still beats none.
    final ordered = [...direct, ...cdn];
    return [
      ...ordered.where((c) => !c.weakUnderLoad),
      ...ordered.where((c) => c.weakUnderLoad),
    ].take(limit).toList();
  }

  bool _isRunnable(VpnConfig config) {
    if (!config.isText) return false;
    if (!runnableTypes.contains(config.type)) return false;
    final content = config.content;
    return content != null && content.contains('://');
  }

  /// The server a config dials, or null when the URI cannot be read.
  ///
  /// Used both to deduplicate and to reach the host directly for a cheap
  /// liveness check before the core is involved.
  static ({String host, int port})? endpointOf(VpnConfig config) {
    final combined = const CandidateSelector()._endpointOf(config);
    if (combined == null) return null;
    final colon = combined.lastIndexOf(':');
    final port = int.tryParse(combined.substring(colon + 1));
    if (colon <= 0 || port == null) return null;
    return (host: combined.substring(0, colon), port: port);
  }

  /// Ports Cloudflare proxies plain HTTP on.
  static const Set<int> _plainHttpPorts = {80, 8080, 8880, 2052, 2082, 2086, 2095};

  /// Whether this is vless with no transport security on a plain-HTTP port:
  /// in practice a websocket fronted by Cloudflare, with its Host header sent
  /// in the clear.
  ///
  /// The worst family the app tries. Phones in Iran, 2026-11-24 to 12-18:
  /// 5.6% alive over 142 tunnel attempts, against 23-32% for vless REALITY.
  /// Yet it was about 40% of vless attempts while only 12% of the pool,
  /// because [TunnelService]'s TCP sweep orders by handshake time and these
  /// shake hands with the nearest Cloudflare edge, not the server -- the
  /// same trap as `ping_ms` above, one step later. The server sorts the
  /// family last too (`transport_policy.py` in the config bot); this is the
  /// app's half, so the sweep cannot pull it back to the front.
  static bool isPlainHttpVless(VpnConfig config) {
    if (config.type != VpnConfigType.vless) return false;
    final endpoint = endpointOf(config);
    if (endpoint == null || !_plainHttpPorts.contains(endpoint.port)) {
      return false;
    }
    final uri = config.content ?? '';
    final query = uri.split('#').first.split('?');
    if (query.length < 2) return true; // no parameters: no security
    final Map<String, String> params;
    try {
      params = Uri.splitQueryString(query.sublist(1).join('?'));
    } on FormatException {
      return false; // unreadable: leave its place alone
    }
    final security = (params['security'] ?? '').toLowerCase();
    return security.isEmpty || security == 'none';
  }

  /// `host:port` for deduplication, or null when the URI cannot be read.
  ///
  /// Deliberately tolerant: a config we cannot parse here is simply not
  /// deduplicated, never dropped, because the core's own parser is the one
  /// that matters.
  String? _endpointOf(VpnConfig config) {
    final uri = config.content;
    if (uri == null) return null;
    final parts = uri.split('://');
    if (parts.length < 2) return null;
    final scheme = parts.first.toLowerCase();
    final rest = parts.sublist(1).join('://');

    try {
      if (scheme == 'vmess') {
        final blob = _padBase64(rest.split('#').first);
        final json = jsonDecode(utf8.decode(base64.decode(blob)));
        if (json is Map) return '${json['add']}:${json['port']}';
        return null;
      }

      var body = rest.split('#').first.split('?').first;
      if (scheme == 'ss' && !body.contains('@')) {
        // Fully base64-encoded ss:// form: method:pass@host:port
        body = utf8.decode(base64.decode(_padBase64(body)));
      }
      final hostPort = body.split('@').last.replaceAll(RegExp(r'/+$'), '');
      final colon = hostPort.lastIndexOf(':');
      if (colon <= 0) return null;
      final host = hostPort.substring(0, colon).replaceAll(RegExp(r'[\[\]]'), '');
      return '$host:${hostPort.substring(colon + 1)}';
    } catch (_) {
      return null;
    }
  }

  String _padBase64(String value) {
    final normalized = value.replaceAll('-', '+').replaceAll('_', '/');
    final remainder = normalized.length % 4;
    if (remainder == 0) return normalized;
    return normalized + '=' * (4 - remainder);
  }
}
