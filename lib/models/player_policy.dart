import 'dart:convert';

/// Browser-like User-Agent used when the backend does not send one.
const defaultPlayerUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

/// Quality every channel starts at when the backend does not say otherwise.
const defaultPlayerQuality = '480p';

/// Player tuning served by the backend (`config.playerPolicy` in bootstrap).
///
/// The full JSON is handed to the native player untouched, so new tuning fields
/// work without an app update. Only the few values Flutter itself needs are
/// parsed here, each with a safe fallback for old servers.
class PlayerPolicy {
  const PlayerPolicy([this.raw = const {}]);

  /// Used before the first bootstrap arrives, or against an old server.
  static const fallback = PlayerPolicy();

  final Map<String, dynamic> raw;

  factory PlayerPolicy.fromJson(Object? json) {
    if (json is Map) {
      return PlayerPolicy(Map<String, dynamic>.from(json));
    }
    return fallback;
  }

  Map<String, dynamic> toJson() => raw;

  /// JSON for the native player (empty string when there is nothing to send).
  String get nativeJson => raw.isEmpty ? '' : jsonEncode(raw);

  String get defaultQuality => normalizeQuality(raw['defaultQuality']) ?? defaultPlayerQuality;

  String get userAgent {
    final value = raw['userAgent'];
    if (value is String && value.trim().isNotEmpty) return value.trim();
    return defaultPlayerUserAgent;
  }

  Map<String, String> get headers => _stringMap(raw['headers']);

  List<Map<String, dynamic>> get _hostRules => _ruleList(raw['hostRules']);

  List<Map<String, dynamic>> get _urlRewrites => _ruleList(raw['urlRewrites']);

  /// Applies the backend `urlRewrites` (regex find/replace) to a stream URL.
  String rewriteUrl(String url) {
    var out = url;
    for (final rule in _urlRewrites) {
      final find = rule['find'];
      if (find is! String || find.isEmpty) continue;
      final flags = (rule['flags'] as String? ?? '').toLowerCase();
      try {
        final regex = RegExp(
          find,
          caseSensitive: !flags.contains('i'),
          multiLine: flags.contains('m'),
          dotAll: flags.contains('s'),
        );
        final replace = rule['replace'] as String? ?? '';
        String expand(Match m) => replace.replaceAllMapped(
              RegExp(r'\$(\d{1,2})'),
              (ref) {
                final i = int.parse(ref.group(1)!);
                return i <= m.groupCount ? (m.group(i) ?? '') : '';
              },
            );
        out = flags.contains('g')
            ? out.replaceAllMapped(regex, expand)
            : out.replaceFirstMapped(regex, expand);
      } catch (_) {
        // A bad rule must never stop playback.
      }
    }
    return out;
  }

  /// Backend header rules for [url]: global `headers`, then matching `hostRules`.
  Map<String, String> headersForUrl(String url) {
    final out = <String, String>{...headers};
    for (final rule in _matchingRules(url)) {
      out.addAll(_stringMap(rule['headers']));
    }
    return out;
  }

  /// Quality a host rule asks for, or [defaultQuality].
  String qualityForUrl(String url) {
    var quality = defaultQuality;
    for (final rule in _matchingRules(url)) {
      final q = normalizeQuality(rule['quality']);
      if (q != null) quality = q;
    }
    return quality;
  }

  /// Engine a host rule forces (exoplayer or webview), or null to keep the channel's own.
  String? engineForUrl(String url) {
    String? engine;
    for (final rule in _matchingRules(url)) {
      final value = (rule['engine'] as String? ?? '').trim().toLowerCase();
      if (value == 'exoplayer' || value == 'webview') engine = value;
    }
    return engine;
  }

  /// JS the backend wants run in the gateway WebView once the page has loaded.
  String get webViewScript {
    final value = raw['webViewScript'];
    return value is String ? value.trim() : '';
  }

  /// Package marker gateways expect in X-Requested-With, when the backend sets one.
  String get appPackage {
    final value = raw['appPackage'];
    return value is String ? value.trim() : '';
  }

  /// Quality in the form the players use (480p / Auto).
  String playerQualityForUrl(String url) {
    final q = qualityForUrl(url);
    return q == 'auto' ? 'Auto' : q;
  }
  Iterable<Map<String, dynamic>> _matchingRules(String url) sync* {
    final lowerUrl = url.toLowerCase();
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    for (final rule in _hostRules) {
      final match = (rule['match'] as String? ?? '').trim().toLowerCase();
      if (match.isEmpty) continue;
      if (host == match || host.endsWith('.$match') || lowerUrl.contains(match)) {
        yield rule;
      }
    }
  }

  /// `480p`, `720`, `Auto` → canonical form, or null when unusable.
  static String? normalizeQuality(Object? value) {
    if (value is! String) return null;
    final text = value.trim().toLowerCase();
    if (text == 'auto') return 'auto';
    final digits = text.replaceAll(RegExp(r'[^0-9]'), '');
    const allowed = {'240', '360', '480', '720', '1080'};
    return allowed.contains(digits) ? '${digits}p' : null;
  }

  static Map<String, String> _stringMap(Object? value) {
    final out = <String, String>{};
    if (value is Map) {
      value.forEach((k, v) {
        final name = k.toString().trim();
        final text = v?.toString().trim() ?? '';
        if (name.isNotEmpty && text.isNotEmpty) out[name] = text;
      });
    }
    return out;
  }

  static List<Map<String, dynamic>> _ruleList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }
}
