import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:jamboplus/core/theme/app_colors.dart';
import 'package:jamboplus/models/app_config_model.dart';
import 'package:jamboplus/models/player_policy.dart';
import 'package:jamboplus/models/channel_model.dart';
import 'package:jamboplus/player/embed_api_resolver.dart';
import 'package:jamboplus/player/playback_http_headers.dart';

/// DRM protection applied to a channel stream.
enum ChannelDrm { none, widevine, clearkey }

ChannelDrm channelDrmFromString(String? value) {
  final v = (value ?? 'none').trim().toLowerCase();
  return switch (v) {
    'widevine' => ChannelDrm.widevine,
    'clearkey' || 'clear_key' => ChannelDrm.clearkey,
    _ => ChannelDrm.none,
  };
}

/// What is currently loaded into the player.
class PlaybackSource {
  final String title;
  final String subtitle;
  final List<Color> gradient;
  final bool isChannel;
  final String? channelId;
  final String? imageUrl;
  final String url;
  final ChannelDrm drm;
  final String clearKey;
  final String licenseUrl;
  final Map<String, String> headers;
  final String playerEngine;

  /// Backend player tuning in force when this source was built.
  final PlayerPolicy policy;

  /// Starting quality (480p by default, set from the backend).
  final String quality;

  const PlaybackSource({
    required this.title,
    required this.subtitle,
    required this.gradient,
    required this.isChannel,
    this.channelId,
    this.imageUrl,
    this.url = '',
    this.drm = ChannelDrm.none,
    this.clearKey = '',
    this.licenseUrl = '',
    this.headers = const {},
    this.playerEngine = 'exoplayer',
    this.policy = PlayerPolicy.fallback,
    this.quality = defaultPlayerQuality,
  });

  PlaybackSource copyWith({
    String? title,
    String? subtitle,
    List<Color>? gradient,
    bool? isChannel,
    String? channelId,
    String? imageUrl,
    String? url,
    ChannelDrm? drm,
    String? clearKey,
    String? licenseUrl,
    Map<String, String>? headers,
    String? playerEngine,
    PlayerPolicy? policy,
    String? quality,
  }) {
    return PlaybackSource(
      title: title ?? this.title,
      subtitle: subtitle ?? this.subtitle,
      gradient: gradient ?? this.gradient,
      isChannel: isChannel ?? this.isChannel,
      channelId: channelId ?? this.channelId,
      imageUrl: imageUrl ?? this.imageUrl,
      url: url ?? this.url,
      drm: drm ?? this.drm,
      clearKey: clearKey ?? this.clearKey,
      licenseUrl: licenseUrl ?? this.licenseUrl,
      headers: headers ?? this.headers,
      playerEngine: playerEngine ?? this.playerEngine,
      policy: policy ?? this.policy,
      quality: quality ?? this.quality,
    );
  }

  factory PlaybackSource.fromChannel(ChannelModel c, {AppConfigModel? config}) {
    final policy = config?.playerPolicy ?? PlayerPolicy.fallback;
    final parsed = parseInlineHeaders(c.streamUrl);
    // Backend can rewrite stream URLs (domain moved, token path changed, ...).
    final cleanUrl = policy.rewriteUrl(parsed.url);
    // Lowest priority first: backend global + host rules, then the channel's own.
    final fromApi = <String, String>{
      ...policy.headersForUrl(cleanUrl),
      ...parsed.inlineHeaders,
    };
    if (!fromApi.keys.any((k) => k.toLowerCase() == 'user-agent') &&
        policy.raw['userAgent'] is String &&
        (policy.raw['userAgent'] as String).trim().isNotEmpty) {
      fromApi['User-Agent'] = policy.userAgent;
    }
    if (policy.appPackage.isNotEmpty && _looksLikeGateway(cleanUrl)) {
      for (final name in const [
        'X-Requested-With',
        'x-package-id',
        'x-app-package',
        'X-Package-Name',
      ]) {
        fromApi.putIfAbsent(name, () => policy.appPackage);
      }
    }
    var origin = c.streamOrigin.trim();
    var referer = c.streamReferer.trim();
    var userAgent = c.streamUserAgent.trim();

    // Fallback if backend stores custom headers inside drmLicenseUrl JSON
    if (c.drmLicenseUrl.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(c.drmLicenseUrl.trim());
        if (decoded is Map) {
          if (referer.isEmpty) {
            referer = decoded['ref']?.toString() ?? decoded['referer']?.toString() ?? '';
          }
          if (origin.isEmpty) {
            origin = decoded['orig']?.toString() ?? decoded['origin']?.toString() ?? '';
          }
          if (userAgent.isEmpty) {
            userAgent = decoded['ua']?.toString() ?? decoded['userAgent']?.toString() ?? '';
          }
        }
      } catch (_) {}
    }


    // Fill the missing half so one filled field is enough.
    if (origin.isEmpty && referer.isNotEmpty) {
      final r = Uri.tryParse(referer);
      if (r != null && r.hasScheme && r.host.isNotEmpty) origin = '${r.scheme}://${r.authority}';
    }
    if (referer.isEmpty && origin.isNotEmpty) {
      referer = origin.endsWith('/') ? origin : '$origin/';
    }
    if (origin.isNotEmpty) fromApi['Origin'] = origin;
    if (referer.isNotEmpty) fromApi['Referer'] = referer;
    if (userAgent.isNotEmpty) fromApi['User-Agent'] = userAgent;
    return PlaybackSource(
      title: c.name,
      subtitle: c.description.isNotEmpty ? c.description : c.category,
      gradient: const [AppColors.primaryIndigo, AppColors.primaryCyan],
      isChannel: true,
      channelId: c.id,
      imageUrl: c.image,
      url: cleanUrl,
      drm: channelDrmFromString(c.drmType),
      clearKey: c.drmClearKey,
      licenseUrl: c.drmLicenseUrl.trim().startsWith('{') ? '' : c.drmLicenseUrl,
      headers: mergePlaybackHeaders(cleanUrl, fromApi.isEmpty ? null : fromApi),
      playerEngine: policy.engineForUrl(cleanUrl) ?? c.playerEngine.trim().toLowerCase(),
      policy: policy,
      quality: policy.playerQualityForUrl(cleanUrl),
    );
  }
}

bool _looksLikeGateway(String url) {
  final lower = url.toLowerCase();
  return lower.contains('.php') ||
      lower.contains('.html') ||
      lower.contains('.htm') ||
      lower.contains('/embed/') ||
      lower.contains('/gateway/') ||
      lower.contains('/player/') ||
      lower.contains('/play/');
}

/// Resolves gateway/embed URLs the same way Washa does (page warm + API + DRM).
/// On Android the native player also resolves; this helps Flutter/WebView fallback.
Future<PlaybackSource> preparePlaybackSource(PlaybackSource source) async {
  if (source.playerEngine == 'webview') return source;
  if (!EmbedApiResolver.isGatewayUrl(source.url)) return source;
  final resolved = await EmbedApiResolver.resolve(source.url);
  if (resolved == null) return source;
  // The resolved stream may live on another host: apply the backend rules for it too.
  final resolvedUrl = source.policy.rewriteUrl(resolved.streamUrl);
  final merged = <String, String>{
    ...source.headers,
    ...source.policy.headersForUrl(resolvedUrl),
    ...resolved.headers,
  };
  final drm = resolved.clearKey.isNotEmpty
      ? ChannelDrm.clearkey
      : (resolved.licenseUrl.isNotEmpty ? ChannelDrm.widevine : source.drm);
  return source.copyWith(
    url: resolvedUrl,
    quality: source.policy.playerQualityForUrl(resolvedUrl),
    licenseUrl:
        resolved.licenseUrl.isNotEmpty ? resolved.licenseUrl : source.licenseUrl,
    drm: drm,
    clearKey: resolved.clearKey.isNotEmpty ? resolved.clearKey : source.clearKey,
    headers: mergePlaybackHeaders(resolvedUrl, merged),
  );
}
