import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:jamboplus/core/constants/app_strings.dart';
import 'package:jamboplus/models/channel_model.dart';
import 'package:jamboplus/models/player_policy.dart';
import 'package:jamboplus/models/playback_source.dart';
import 'package:jamboplus/providers/channel_provider.dart';
import 'package:jamboplus/providers/now_playing_provider.dart';
import 'package:jamboplus/providers/user_provider.dart';
import 'package:jamboplus/player/playback_http_headers.dart';
import 'package:jamboplus/screens/main_shell.dart';
import 'package:jamboplus/screens/player/player_theme.dart';
import 'package:jamboplus/widgets/player/native_stream_player.dart';
import 'package:jamboplus/widgets/player/player_chrome.dart';
import 'package:jamboplus/widgets/player/web_stream_player.dart';

/// Full-screen, landscape-by-default video player with auto-hiding controls,
/// green progress, a buffering animation, and an in-player live-channel
/// switcher that swaps streams without leaving the player.
class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key});

  static Future<void> open(BuildContext context) {
    unawaited(SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]));
    return Navigator.of(context).push(PageRouteBuilder<void>(
      opaque: true,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, _, _) => const PlayerScreen(),
    ));
  }

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> with WidgetsBindingObserver {
  bool _controls = true;
  bool _playing = false;
  bool _buffering = true;
  double _position = 0;
  double _duration = 0;
  String _lang = 'sw';
  String _quality = defaultPlayerQuality;
  List<String> _languages = const ['sw', 'en'];
  List<String> _qualities = const ['360p', '480p', '720p', '1080p', 'Auto'];
  String? _playerError;
  int _reloadToken = 0;
  bool _humanCheck = false;
  bool _isExiting = false;
  String _fitMode = 'kamili';
  bool _defaultsApplied = false;
  bool _isLocked = false;
  bool _isMuted = false;
  double _playbackSpeed = 1.0;
  double _zoomLevel = 1.0;
  bool _isFullscreen = false;
  bool _isPortrait = true;
  DateTime _lastPosUi = DateTime.fromMillisecondsSinceEpoch(0);
  final _streamController = WebStreamController();
  Timer? _hideTimer;
  Timer? _rebufferTimer;
  Timer? _surfaceTimer;
  Timer? _bufferSafetyTimer;
  String? _fallbackUrl;
  Future<void>? _orientationTask;
  bool _landscapeArmed = false;

  static const _langLabels = <String, String>{
    'sw': 'Kiswahili',
    'en': 'English',
  };

  static const _defaultLanguages = <String>['sw', 'en'];
  static const _defaultQualities = <String>['360p', '480p', '720p', '1080p', 'Auto'];

  Future<void> _runOrientation(Future<void> Function() action) {
    final previous = _orientationTask ?? Future<void>.value();
    final next = previous.catchError((_) {}).then((_) => action());
    _orientationTask = next;
    return next;
  }

  Future<void> _enterLandscapeMode() {
    if (_landscapeArmed || _isExiting) return Future<void>.value();
    _landscapeArmed = true;
    return _runOrientation(() async {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      if (!_isExiting) {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
    });
  }

  Future<void> _restorePortraitMode() {
    return _runOrientation(() async {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Color(0xFF00040C),
        systemNavigationBarIconBrightness: Brightness.light,
      ));
    });
  }

  Future<void> _toggleOrientation() async {
    final nextIsPortrait = !_isPortrait;
    setState(() => _isPortrait = nextIsPortrait);
    await _runOrientation(() async {
      if (nextIsPortrait) {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      } else {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
    });
    _scheduleHide();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_restorePortraitMode());
    _scheduleHide();
    _startBuffer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && !_isExiting) {
      unawaited(_streamController.play());
    }
  }

  @override
  void didChangeMetrics() {
    if (!mounted || _isExiting) return;
    _surfaceTimer?.cancel();
    _surfaceTimer = Timer(const Duration(milliseconds: 450), () {
      if (!mounted || _isExiting) return;
      unawaited(_streamController.play());
    });
  }

  void _startBuffer() {
    _rebufferTimer?.cancel();
    _bufferSafetyTimer?.cancel();
    _bufferSafetyTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) {
        setState(() {
          _buffering = false;
          _playing = true;
        });
      }
    });
    setState(() {
      _buffering = true;
      _playing = false;
      _humanCheck = false;
      _defaultsApplied = false;
      _position = 0;
      _duration = 0;
      _lang = 'sw';
      _quality = _startQuality();
      _qualities = _defaultQualities;
      _languages = _defaultLanguages;
      _playerError = null;
      _fitMode = 'kamili';
      _reloadToken++;
    });
  }

  List<String> _mergeQualities(List<String> fromStream) {
    final heights = <int>{};
    for (final q in [..._defaultQualities, ...fromStream]) {
      if (q == 'Auto') continue;
      final n = int.tryParse(q.replaceAll(RegExp(r'[^0-9]'), ''));
      if (n != null && n > 0) heights.add(n);
    }
    final sorted = heights.toList()..sort();
    return [...sorted.map((h) => '${h}p'), 'Auto'];
  }

  /// Quality the backend player policy starts this channel at (480p by default).
  String _startQuality() => ref.read(nowPlayingProvider)?.quality ?? defaultPlayerQuality;

  Future<void> _applySmartDefaults() async {
    if (_defaultsApplied) return;
    _defaultsApplied = true;
    final start = _startQuality();
    _quality = start;
    await _streamController.setQuality(start);
    await _streamController.setLanguage('sw');
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _controls = false);
    });
  }

  void _toggleControls() {
    setState(() => _controls = !_controls);
    if (_controls) _scheduleHide();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hideTimer?.cancel();
    _rebufferTimer?.cancel();
    _surfaceTimer?.cancel();
    _bufferSafetyTimer?.cancel();
    unawaited(_restorePortraitMode());
    super.dispose();
  }

  void _onPlaybackState({
    bool? playing,
    bool? buffering,
    double? position,
    double? duration,
  }) {
    if (!mounted) return;
    final isNowPlaying = playing == true || (position != null && position > 0);
    bool? nextBuffering = buffering;
    if (isNowPlaying || buffering == false) {
      _rebufferTimer?.cancel();
      _rebufferTimer = null;
      _bufferSafetyTimer?.cancel();
      nextBuffering = false;
    } else if (buffering == true && _playing && !_buffering) {
      _rebufferTimer ??= Timer(const Duration(milliseconds: 1500), () {
        if (!mounted) return;
        setState(() => _buffering = true);
      });
      nextBuffering = null;
    }

    final playChanged = (playing != null && playing != _playing) || (isNowPlaying && !_playing);
    final bufChanged = nextBuffering != null && nextBuffering != _buffering;
    final durChanged = duration != null && duration != _duration;
    final now = DateTime.now();
    final posDue = now.difference(_lastPosUi).inMilliseconds >= 800;
    final posChanged = position != null && posDue && (position - _position).abs() >= 0.5;

    if (!playChanged && !bufChanged && !durChanged && !posChanged && !_controls) {
      return;
    }
    if (posChanged) _lastPosUi = now;

    setState(() {
      if (playing != null) _playing = playing;
      if (isNowPlaying) _playing = true;
      if (nextBuffering != null) _buffering = nextBuffering;
      if (position != null && (posChanged || playChanged)) _position = position;
      if (duration != null) _duration = duration;
    });
  }

  void _onQualities(List<String> items) {
    if (!mounted) return;
    final merged = _mergeQualities(items);
    if (listEquals(merged, _qualities)) {
      _applySmartDefaults();
      return;
    }
    setState(() => _qualities = merged);
    _applySmartDefaults();
  }

  void _onLanguages(List<String> items) {
    if (!mounted) return;
    if (!listEquals(_languages, _defaultLanguages)) {
      setState(() => _languages = _defaultLanguages);
    }
    _applySmartDefaults();
  }

  void _onQualityChanged(String value) {
    if (!mounted || value.isEmpty || value == _quality) return;
    setState(() => _quality = value);
  }

  void _onLanguageChanged(String value) {
    if (!mounted) return;
    final code = value.toLowerCase().split('-').first;
    if ((code == 'sw' || code == 'en') && code != _lang) {
      setState(() => _lang = code);
    }
  }

  /// Engine for [s]: the backend/channel choice, unless native playback already failed once.
  String _engineFor(PlaybackSource s) => _fallbackUrl == s.url ? 'webview' : s.playerEngine;

  bool _isWebEmbedFor(PlaybackSource s) =>
      _engineFor(s) == 'webview' || isGatewayPlaybackUrl(s.url);

  bool _isNativeFor(PlaybackSource s) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    final engine = _engineFor(s);
    return engine == 'exoplayer' ||
        (!_isWebEmbedFor(s) &&
            (s.url.contains('.m3u8') ||
                s.url.contains('.mpd') ||
                s.url.contains('.mp4') ||
                s.url.contains('.ts')));
  }

  void _onPlayerError(String message) {
    if (!mounted) return;
    // Self-heal: if the native player cannot play it, try the WebView player
    // once before showing an error (backend can switch this off with
    // playerPolicy.autoFallback = false).
    final current = ref.read(nowPlayingProvider);
    if (current != null &&
        _fallbackUrl != current.url &&
        _isNativeFor(current) &&
        current.policy.raw['autoFallback'] != false) {
      setState(() {
        _fallbackUrl = current.url;
        _playerError = null;
        _buffering = true;
        _reloadToken++;
      });
      return;
    }
    _rebufferTimer?.cancel();
    setState(() {
      _humanCheck = false;
      _buffering = false;
      _playing = false;
      _playerError = message;
    });
  }

  String _fmt(double seconds) {
    if (!seconds.isFinite || seconds < 0) return '0:00';
    final s = seconds.floor();
    final hours = s ~/ 3600;
    final minutes = (s % 3600) ~/ 60;
    final secs = (s % 60).toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:${minutes.toString().padLeft(2, '0')}:$secs'
        : '$minutes:$secs';
  }

  Future<void> _exit() async {
    if (_isExiting) return;
    setState(() => _isExiting = true);
    _hideTimer?.cancel();
    _surfaceTimer?.cancel();
    // Drop the WebView before the orientation change so the decoder surface
    // is gone and the phone is not left stuck between landscape and portrait.
    await Future<void>.delayed(const Duration(milliseconds: 280));
    await _restorePortraitMode();
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _openSwitcher() async {
    await ChannelSwitcherSheet.show(context, onSwitched: () {
      _startBuffer();
    });
    _scheduleHide();
  }

  Future<void> _openLanguagePicker(PlaybackSource src) async {
    _hideTimer?.cancel();
    final picked = await LanguagePickerSheet.show(
      context,
      languages: _languages.isEmpty ? _defaultLanguages : _languages,
      selected: _lang,
    );
    if (!mounted) return;
    if (picked != null && picked != _lang) {
      setState(() => _lang = picked);
      await _streamController.setLanguage(picked);
    }
    _scheduleHide();
  }

  Future<void> _openQualityPicker() async {
    _hideTimer?.cancel();
    final picked = await QualityPickerSheet.show(
      context,
      qualities: _qualities.isEmpty ? _defaultQualities : _qualities,
      selected: _quality,
      defaultQuality: _startQuality(),
    );
    if (!mounted) return;
    if (picked != null && picked != _quality) {
      setState(() => _quality = picked);
      await _streamController.setQuality(picked);
      if (mounted) _scheduleHide();
    }
    _scheduleHide();
  }

  Widget _wrapLandscape(Widget child) {
    // Do not use RotatedBox around the WebView — remounting/transforming a
    // platform view causes blank video (audio-only) on Huawei. Landscape is
    // already forced via SystemChrome.
    return child;
  }

  @override
  Widget build(BuildContext context) {
    final src = ref.watch(nowPlayingProvider);

    if (src == null || _isExiting) {
      // Defensive: nothing to play.
      return const Scaffold(backgroundColor: PlayerColors.navyDeep);
    }

    final isWebEmbed = _isWebEmbedFor(src);
    final isNative = _isNativeFor(src);


    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_exit());
      },
      child: Scaffold(
        backgroundColor: PlayerColors.navyDeep,
        body: _wrapLandscape(
        Stack(
          fit: StackFit.expand,
          children: [
            Transform.scale(
              scale: _zoomLevel,
              alignment: Alignment.center,
              child: isNative
                  ? NativeStreamPlayer(
                      key: ValueKey('native|${src.channelId ?? src.title}|${src.url}|$_reloadToken'),
                      source: src,
                      controller: _streamController,
                      onState: _onPlaybackState,
                      onQualities: _onQualities,
                      onLanguages: _onLanguages,
                      onQualityChanged: _onQualityChanged,
                      onLanguageChanged: _onLanguageChanged,
                      onError: _onPlayerError,
                    )
                  : WebStreamPlayer(
                      key: ValueKey('web|${src.channelId ?? src.title}|${src.url}|$_reloadToken'),
                      source: src,
                      controller: _streamController,
                      onState: _onPlaybackState,
                      onQualities: _onQualities,
                      onLanguages: _onLanguages,
                      onQualityChanged: _onQualityChanged,
                      onLanguageChanged: _onLanguageChanged,
                      onHumanCheck: (needed) {
                        if (!mounted) return;
                        setState(() {
                          _humanCheck = needed;
                          if (needed) {
                            _controls = false;
                            _buffering = false;
                            _playerError = null;
                            _hideTimer?.cancel();
                          }
                        });
                      },
                      onError: _onPlayerError,
                      controlsVisible: _controls,
                      onToggleControls: _toggleControls,
                    ),
            ),

            if (isWebEmbed) ...[
              if (!_humanCheck && !_controls && _playerError == null)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () {
                      setState(() => _controls = true);
                      _scheduleHide();
                    },
                  ),
                ),
              if (_controls)
                SafeArea(
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      child: Row(
                        children: [
                          _circleBtn(Icons.chevron_left_rounded, _exit),
                          const Spacer(),
                          _circleBtn(
                            _isPortrait
                                ? Icons.screen_lock_landscape_rounded
                                : Icons.screen_lock_portrait_rounded,
                            _toggleOrientation,
                          ),
                          const SizedBox(width: 8),
                          _circleBtn(Icons.refresh_rounded, () {
                            setState(() => _reloadToken++);
                            _startBuffer();
                          }),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_playerError != null && !_humanCheck) _errorOverlay(),
            ] else ...[
              if (!_humanCheck && !_controls && _playerError == null && !_isLocked)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      setState(() => _controls = true);
                      _scheduleHide();
                    },
                  ),
                ),

              if (_isLocked && !_humanCheck && _playerError == null)
                Positioned(
                  top: MediaQuery.of(context).padding.top + 16,
                  left: 20,
                  child: GestureDetector(
                    onTap: _toggleLock,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xCC06122A),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: PlayerColors.green, width: 1.5),
                        boxShadow: [
                          BoxShadow(color: PlayerColors.green.withValues(alpha: 0.3), blurRadius: 10),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.lock_rounded, color: PlayerColors.green, size: 18),
                          const SizedBox(width: 8),
                          Text('Imefungwa · Gusa Kufungua', style: PlayerTheme.body(12, color: Colors.white, weight: FontWeight.w700)),
                        ],
                      ),
                    ),
                  ),
                ),

              if (_buffering && !_playing && _playerError == null && !_humanCheck)
                const IgnorePointer(
                  child: Center(
                    child: SizedBox(
                      width: 54,
                      height: 54,
                      child: CircularProgressIndicator(strokeWidth: 4, color: PlayerColors.green),
                    ),
                  ),
                ),

              if (_playerError != null && !_humanCheck) _errorOverlay(),

              if (_humanCheck)
                Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(16, MediaQuery.of(context).padding.top + 8, 16, 0),
                    child: _circleBtn(Icons.chevron_left_rounded, _exit),
                  ),
                )
              else if (_controls && !_isLocked)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleControls,
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF06122A).withValues(alpha: 0.55),
                    ),
                    child: Stack(
                      children: [
                        _topBar(src),
                        _centerTransport(),
                        _bottomBar(src),
                      ],
                    ),
                  ),
                ),
            ],
          ],
        ),
        ),
      ),
    );
  }

  void _seekRelative(double delta) {
    final next = (_position + delta).clamp(0.0, _duration > 0 ? _duration : 86400.0);
    setState(() => _position = next);
    _streamController.seek(next);
    _scheduleHide();
  }

  void _toggleMute() {
    setState(() => _isMuted = !_isMuted);
    _streamController.setMuted(_isMuted);
    _scheduleHide();
  }

  void _toggleSpeed() {
    final speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
    final idx = speeds.indexOf(_playbackSpeed);
    final next = speeds[(idx + 1) % speeds.length];
    setState(() => _playbackSpeed = next);
    _streamController.setPlaybackRate(next);
    _scheduleHide();
  }

  void _toggleLock() {
    setState(() {
      _isLocked = !_isLocked;
      if (_isLocked) _controls = false;
    });
  }

  void _cycleZoom() {
    final levels = [1.0, 1.25, 1.5, 2.0];
    final idx = levels.indexOf(_zoomLevel);
    final next = levels[(idx + 1) % levels.length];
    setState(() => _zoomLevel = next);
    final fit = next > 1.0 ? 'cover' : (_fitMode == 'tanua' ? 'fill' : 'contain');
    _streamController.setZoom(next, fit);
    _scheduleHide();
  }

  Future<void> _toggleFullscreen() async {
    setState(() => _isFullscreen = !_isFullscreen);
    await _streamController.toggleFullscreen(_isFullscreen);
    _scheduleHide();
  }

  void _switchChannelDelta(int delta) {
    final all = ref.read(channelsProvider).valueOrNull ?? const <ChannelModel>[];
    if (all.isEmpty) return;
    final currentId = ref.read(nowPlayingProvider)?.channelId;
    var idx = all.indexWhere((c) => c.id == currentId);
    if (idx == -1) idx = 0;
    final nextIdx = (idx + delta + all.length) % all.length;
    final nextChannel = all[nextIdx];
    if (ref.read(nowPlayingProvider.notifier).playChannel(nextChannel)) {
      _startBuffer();
    }
  }

  void _showStreamInfo(PlaybackSource src) {
    _hideTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: PlayerColors.bg,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.info_outline_rounded, color: PlayerColors.green, size: 24),
              const SizedBox(width: 10),
              Text('Taarifa ya Kituo & Player', style: PlayerTheme.heading(18)),
            ]),
            const SizedBox(height: 16),
            _infoRow('Jina la Kituo', src.title),
            _infoRow('Aina ya Player', 'ExoPlayer (Full Controls)'),
            _infoRow('Mfumo wa Mtiririko', src.url.startsWith('https') ? 'HTTPS (Salama)' : 'HTTP'),
            _infoRow('Cache ya Vipande', 'Vipande 15+ (Buffered & Cached)'),
            _infoRow('Hali ya Video', _playing ? 'Inacheza (Live)' : (_buffering ? 'Inapakia...' : 'Imesimama')),
            const SizedBox(height: 16),
            Center(
              child: ElevatedButton.icon(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.check_rounded, color: Colors.white),
                label: const Text('Funga', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(backgroundColor: PlayerColors.green),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: PlayerTheme.body(12, color: PlayerColors.textHint, weight: FontWeight.w600)),
          Text(value, style: PlayerTheme.body(12.5, color: Colors.white, weight: FontWeight.w700)),
        ],
      ),
    );
  }

  void _setFit(String mode) {
    if (_fitMode == mode) return;
    setState(() => _fitMode = mode);
    unawaited(_streamController.setFit(mode));
  }

  Widget _topBar(PlaybackSource src) {
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: EdgeInsets.fromLTRB(10, MediaQuery.of(context).padding.top + 6, 10, 0),
        child: Row(
          children: [
            _circleBtn(Icons.chevron_left_rounded, _exit),
            const SizedBox(width: 8),
            // Channel Logo / Link Icon inside player
            GestureDetector(
              onTap: () => _showStreamInfo(src),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: PlayerColors.section,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: PlayerColors.green.withValues(alpha: 0.4), width: 1.2),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: src.imageUrl != null && src.imageUrl!.isNotEmpty
                      ? CachedNetworkImage(
                          imageUrl: src.imageUrl!,
                          fit: BoxFit.cover,
                          errorWidget: (_, _, _) => const Icon(Icons.link_rounded, color: PlayerColors.green, size: 20),
                        )
                      : const Icon(Icons.link_rounded, color: PlayerColors.green, size: 20),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(src.title,
                            maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: PlayerTheme.body(14, color: Colors.white, weight: FontWeight.w700)),
                      ),
                      const SizedBox(width: 4),
                      const GreenBadge('● LIVE'),
                    ],
                  ),
                  Text(src.subtitle,
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: PlayerTheme.body(10.5, color: Colors.white.withValues(alpha: 0.6))),
                ],
              ),
            ),
            const SizedBox(width: 6),
            // Top ExoPlayer chrome action icons
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _circleBtn(Icons.info_outline_rounded, () => _showStreamInfo(src)),
                const SizedBox(width: 4),
                _circleBtn(_isPortrait ? Icons.screen_lock_landscape_rounded : Icons.screen_lock_portrait_rounded, _toggleOrientation),
                const SizedBox(width: 4),
                _circleBtn(Icons.zoom_in_rounded, _cycleZoom),
                const SizedBox(width: 4),
                _circleBtn(_isFullscreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded, _toggleFullscreen),
                const SizedBox(width: 4),
                _circleBtn(Icons.refresh_rounded, _startBuffer),
                const SizedBox(width: 4),
                _circleBtn(_isLocked ? Icons.lock_rounded : Icons.lock_open_rounded, _toggleLock),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _centerTransport() {
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Previous Channel
          GestureDetector(
            onTap: () => _switchChannelDelta(-1),
            child: Container(
              width: 48, height: 48,
              decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), shape: BoxShape.circle),
              child: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 28),
            ),
          ),
          const SizedBox(width: 18),
          // Rewind 10s
          GestureDetector(
            onTap: () => _seekRelative(-10),
            child: Container(
              width: 52, height: 52,
              decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), shape: BoxShape.circle),
              child: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 30),
            ),
          ),
          const SizedBox(width: 18),
          // Play / Pause
          GestureDetector(
            onTap: () async {
              if (_playing) {
                await _streamController.pause();
              } else {
                await _streamController.play();
              }
              _scheduleHide();
            },
            child: Container(
              width: 76, height: 76,
              decoration: BoxDecoration(
                color: PlayerColors.green,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(color: PlayerColors.green.withValues(alpha: 0.4), blurRadius: 16, spreadRadius: 2),
                ],
              ),
              child: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 44),
            ),
          ),
          const SizedBox(width: 18),
          // Forward 10s
          GestureDetector(
            onTap: () => _seekRelative(10),
            child: Container(
              width: 52, height: 52,
              decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), shape: BoxShape.circle),
              child: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 30),
            ),
          ),
          const SizedBox(width: 18),
          // Next Channel
          GestureDetector(
            onTap: () => _switchChannelDelta(1),
            child: Container(
              width: 48, height: 48,
              decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), shape: BoxShape.circle),
              child: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 28),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bottomBar(PlaybackSource src) {
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, MediaQuery.of(context).padding.bottom + 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(children: [
              // Bottom mini play/pause
              GestureDetector(
                onTap: () async {
                  if (_playing) {
                    await _streamController.pause();
                  } else {
                    await _streamController.play();
                  }
                  _scheduleHide();
                },
                child: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 26),
              ),
              const SizedBox(width: 14),
              // Next button
              GestureDetector(
                onTap: () => _switchChannelDelta(1),
                child: const Icon(Icons.skip_next_rounded, color: Colors.white70, size: 24),
              ),
              const SizedBox(width: 14),
              // Volume / Mute
              GestureDetector(
                onTap: _toggleMute,
                child: Icon(_isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                    color: _isMuted ? Colors.redAccent : Colors.white70, size: 22),
              ),
              if (!src.isChannel && _duration > 0 && !src.url.toLowerCase().contains('.m3u8')) ...[
                const SizedBox(width: 14),
                Text(_fmt(_position), style: PlayerTheme.body(11.5, color: Colors.white, weight: FontWeight.w700)),
                const SizedBox(width: 10),
                Expanded(
                  child: SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 5,
                      activeTrackColor: PlayerColors.green,
                      inactiveTrackColor: Colors.white.withValues(alpha: 0.22),
                      thumbColor: Colors.white,
                      overlayShape: SliderComponentShape.noOverlay,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                    ),
                    child: Slider(
                      value: _duration > 0 ? _position.clamp(0, _duration) : 0,
                      max: _duration > 0 ? _duration : 1,
                      onChanged: _duration > 0
                          ? (value) {
                              setState(() => _position = value);
                              _streamController.seek(value);
                            }
                          : null,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(_fmt(_duration), style: PlayerTheme.body(11.5, color: Colors.white.withValues(alpha: 0.6), weight: FontWeight.w700)),
              ],
            ]),
            const SizedBox(height: 10),
            // Tools row with all ExoPlayer icons
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                _tool(
                  _isPortrait ? Icons.screen_lock_landscape_rounded : Icons.screen_lock_portrait_rounded,
                  _isPortrait ? 'Mlalo' : 'Wima',
                  _toggleOrientation,
                ),
                _tool(
                  Icons.zoom_in_rounded,
                  'Zoom · ${_zoomLevel}x',
                  _cycleZoom,
                ),
                _tool(
                  Icons.fullscreen_rounded,
                  _isFullscreen ? 'Toka Kamili' : 'Full Screen',
                  _toggleFullscreen,
                ),
                _tool(
                  Icons.replay_10_rounded,
                  '-10s',
                  () => _seekRelative(-10),
                ),
                _tool(
                  Icons.forward_10_rounded,
                  '+10s',
                  () => _seekRelative(10),
                ),
                _tool(
                  Icons.speed_rounded,
                  '${_playbackSpeed}x',
                  _toggleSpeed,
                ),
                _tool(
                  Icons.translate_rounded,
                  'Lugha · ${_langLabels[_lang] ?? 'Kiswahili'}',
                  () => _openLanguagePicker(src),
                ),
                _tool(
                  Icons.high_quality_rounded,
                  'Ubora · $_quality',
                  _openQualityPicker,
                ),
                _tool(
                  Icons.fit_screen_rounded,
                  _fitMode == 'tanua' ? 'Tanua' : 'Kamili',
                  () => _setFit(_fitMode == 'tanua' ? 'kamili' : 'tanua'),
                ),
                _tool(
                  Icons.live_tv_rounded,
                  src.isChannel ? 'Badili Kituo' : 'Vituo',
                  _openSwitcher,
                  accent: true,
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tool(IconData icon, String label, VoidCallback onTap, {bool accent = false}) {
    return Padding(
      padding: const EdgeInsets.only(right: 9),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          decoration: BoxDecoration(
            color: accent ? PlayerColors.green : Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, color: Colors.white, size: 16),
            const SizedBox(width: 6),
            Text(label, style: PlayerTheme.body(11.5, color: Colors.white, weight: FontWeight.w700)),
          ]),
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 430),
        margin: const EdgeInsets.all(24),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: const Color(0xE61A2740),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded, color: Colors.white, size: 42),
            const SizedBox(height: 10),
            Text(
              'Video haikuweza kuchezwa',
              style: PlayerTheme.body(16, color: Colors.white, weight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            Text(
              _playerError ?? '',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: PlayerTheme.body(11.5, color: Colors.white70),
            ),
            const SizedBox(height: 14),
            TextButton.icon(
              onPressed: _startBuffer,
              icon: const Icon(Icons.refresh_rounded, color: PlayerColors.green),
              label: Text(
                'Jaribu tena',
                style: PlayerTheme.body(13, color: Colors.white, weight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _circleBtn(IconData icon, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 42, height: 42,
        decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(13)),
        child: Icon(icon, color: Colors.white, size: 22),
      ),
    );
  }
}

/// In-player live channel switcher (modern bottom sheet). Switches streams
/// instantly; premium ("Malipo") channels route to the payment screen when
/// the user is not subscribed.
class ChannelSwitcherSheet extends ConsumerStatefulWidget {
  final VoidCallback onSwitched;
  const ChannelSwitcherSheet({super.key, required this.onSwitched});

  static Future<void> show(BuildContext context, {required VoidCallback onSwitched}) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => ChannelSwitcherSheet(onSwitched: onSwitched),
    );
  }

  @override
  ConsumerState<ChannelSwitcherSheet> createState() => _ChannelSwitcherSheetState();
}

class _ChannelSwitcherSheetState extends ConsumerState<ChannelSwitcherSheet> {
  String _cat = AppStrings.zote;
  static const _cats = <(String, String, IconData)>[
    (AppStrings.zote, 'Zote', Icons.grid_view_rounded),
    (AppStrings.bure, 'Bure', Icons.live_tv_rounded),
    (AppStrings.mpira, 'Mpira', Icons.sports_soccer_rounded),
    (AppStrings.tamthilia, 'Tamthilia', Icons.theater_comedy_rounded),
    (AppStrings.habari, 'Habari', Icons.newspaper_rounded),
    (AppStrings.katuni, 'Katuni', Icons.animation_rounded),
    (AppStrings.trending, 'Trending', Icons.trending_up_rounded),
  ];

  @override
  Widget build(BuildContext context) {
    final channels = ref.watch(filteredHomeChannelsProvider);
    // Prefer full channel list for switcher.
    final allAsync = ref.watch(channelsProvider);
    final all = allAsync.maybeWhen(data: (c) => c, orElse: () => channels);
    final src = ref.watch(nowPlayingProvider);
    final user = ref.watch(userProvider);
    ChannelModel? current;
    if (src?.channelId != null) {
      for (final c in all) {
        if (c.id == src!.channelId) {
          current = c;
          break;
        }
      }
    }
    final list = all.where((c) => _cat == AppStrings.zote || c.category == _cat).toList();

    return Container(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.78),
      padding: const EdgeInsets.only(top: 10, bottom: 16),
      decoration: const BoxDecoration(
        color: PlayerColors.bg,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 42, height: 5, margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(color: PlayerColors.navyMid.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(3))),
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Badili Kituo', style: PlayerTheme.heading(19)),
                  Text('${all.length} vituo vya moja kwa moja',
                      style: PlayerTheme.body(11, color: PlayerColors.textHint, weight: FontWeight.w700)),
                ]),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                decoration: BoxDecoration(color: PlayerColors.green.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(11)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const PulseDot(size: 7),
                  const SizedBox(width: 6),
                  Text('LIVE', style: PlayerTheme.body(11, color: PlayerColors.green, weight: FontWeight.w800)),
                ]),
              ),
            ]),
          ),

          // Now playing preview.
          if (current != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: PlayerColors.section, borderRadius: BorderRadius.circular(20)),
                child: Row(children: [
                  _preview(current),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('UNATAZAMA SASA', style: PlayerTheme.body(10, color: PlayerColors.green, weight: FontWeight.w800)),
                      const SizedBox(height: 2),
                      Text(current.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: PlayerTheme.body(15, color: PlayerColors.textPrimary, weight: FontWeight.w800)),
                      Row(children: [
                        const Icon(Icons.tv_rounded, size: 14, color: PlayerColors.textHint),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(current.description.isNotEmpty ? current.description : current.category,
                              maxLines: 1, overflow: TextOverflow.ellipsis, style: PlayerTheme.body(11.5, color: PlayerColors.textHint)),
                        ),
                      ]),
                    ]),
                  ),
                ]),
              ),
            ),

          // Category chips.
          SizedBox(
            height: 38,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: _cats.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final cat = _cats[i];
                final active = cat.$1 == _cat;
                final color = active ? Colors.white : PlayerColors.textSecondary;
                return GestureDetector(
                  onTap: () => setState(() => _cat = cat.$1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: active ? PlayerColors.navy : PlayerColors.section,
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(cat.$3, size: 15, color: color),
                        const SizedBox(width: 5),
                        Text(
                          cat.$2,
                          style: PlayerTheme.body(12, color: color, weight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),

          Flexible(
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              shrinkWrap: true,
              itemCount: list.length,
              separatorBuilder: (_, _) => const SizedBox(height: 9),
              itemBuilder: (_, i) => _channelRow(context, list[i], src?.channelId, user.hasActiveSubscription),
            ),
          ),
        ],
      ),
    );
  }

  Widget _preview(ChannelModel c) {
    return SizedBox(
      width: 96,
      height: 58,
      child: Stack(
        children: [
          ChannelArt(
            channel: c,
            width: 96,
            height: 58,
            borderRadius: BorderRadius.circular(14),
          ),
          const Positioned(top: 6, left: 6, child: GreenBadge('● LIVE')),
          const Positioned(bottom: 6, right: 7, child: Equalizer(color: Colors.white, height: 13)),
        ],
      ),
    );
  }

  Widget _channelRow(BuildContext context, ChannelModel c, String? nowId, bool subscribed) {
    final current = nowId == c.id;
    final locked = c.isPremium && !subscribed;
    return GestureDetector(
      onTap: () {
        if (locked) {
          Navigator.of(context).pop();
          openPaymentScreen(context);
          return;
        }
        if (ref.read(nowPlayingProvider.notifier).playChannel(c)) {
          Navigator.of(context).pop();
          widget.onSwitched();
        }
      },
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: current ? PlayerColors.green.withValues(alpha: 0.07) : PlayerColors.section,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: current ? PlayerColors.green.withValues(alpha: 0.35) : Colors.transparent, width: 1.5),
        ),
        child: Row(children: [
          SizedBox(
            width: 78,
            height: 52,
            child: ChannelArt(
              channel: c,
              width: 78,
              height: 52,
              borderRadius: BorderRadius.circular(13),
            ),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Flexible(
                  child: Text(c.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: PlayerTheme.body(14.5, color: PlayerColors.textPrimary, weight: FontWeight.w700)),
                ),
                if (c.isPremium) ...[const SizedBox(width: 7), const PremiumChannelBadge()],
              ]),
              const SizedBox(height: 2),
              Text(c.description.isNotEmpty ? c.description : c.category, maxLines: 1, overflow: TextOverflow.ellipsis, style: PlayerTheme.body(11.5, color: PlayerColors.textHint)),
            ]),
          ),
          const SizedBox(width: 8),
          if (current)
            const Equalizer(height: 16)
          else if (locked)
            Container(
              width: 34, height: 34,
              decoration: BoxDecoration(color: PlayerColors.navy, borderRadius: BorderRadius.circular(11)),
              child: const Icon(Icons.lock_rounded, color: Colors.white, size: 16),
            )
          else
            Container(
              width: 34, height: 34,
              decoration: BoxDecoration(color: PlayerColors.section, borderRadius: BorderRadius.circular(11), boxShadow: PlayerColors.shadow(blur: 16, y: 8, opacity: 0.3)),
              child: const Icon(Icons.play_arrow_rounded, color: PlayerColors.green, size: 20),
            ),
        ]),
      ),
    );
  }
}

/// Audio language picker — Kiswahili / English when tracks are available.
class LanguagePickerSheet extends StatelessWidget {
  final List<String> languages;
  final String selected;
  const LanguagePickerSheet({super.key, required this.languages, required this.selected});

  static const _labels = <String, String>{
    'sw': 'Kiswahili',
    'en': 'English',
  };

  static Future<String?> show(
    BuildContext context, {
    required List<String> languages,
    required String selected,
    String defaultQuality = defaultPlayerQuality,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => LanguagePickerSheet(languages: languages, selected: selected),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;
    return SafeArea(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(20, 10, 20, 16 + MediaQuery.paddingOf(context).bottom),
            decoration: const BoxDecoration(
              color: PlayerColors.bg,
              borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 42,
                      height: 5,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(color: PlayerColors.navyMid.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(3)),
                    ),
                  ),
                  Text('Badili Lugha', style: PlayerTheme.heading(19)),
                  const SizedBox(height: 4),
                  Text('Kiswahili au English pekee', style: PlayerTheme.body(12, color: PlayerColors.textHint, weight: FontWeight.w600)),
                  const SizedBox(height: 16),
                  ...languages.map((code) {
                    final active = code == selected;
                    final label = _labels[code] ?? code.toUpperCase();
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => Navigator.of(context).pop(code),
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                            decoration: BoxDecoration(
                              color: active ? PlayerColors.green.withValues(alpha: 0.10) : PlayerColors.section,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: active ? PlayerColors.green.withValues(alpha: 0.45) : Colors.transparent,
                                width: 1.5,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.translate_rounded,
                                  color: active ? PlayerColors.green : PlayerColors.navy,
                                  size: 22,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    label,
                                    style: PlayerTheme.body(15, color: PlayerColors.textPrimary, weight: FontWeight.w700),
                                  ),
                                ),
                                if (active)
                                  const Icon(Icons.check_circle_rounded, color: PlayerColors.green, size: 22)
                                else
                                  Icon(Icons.circle_outlined, color: PlayerColors.textHint.withValues(alpha: 0.5), size: 22),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Stream quality picker — values come from the loaded manifest.
class QualityPickerSheet extends StatelessWidget {
  final List<String> qualities;
  final String selected;
  final String defaultQuality;
  const QualityPickerSheet({
    super.key,
    required this.qualities,
    required this.selected,
    this.defaultQuality = defaultPlayerQuality,
  });

  static Future<String?> show(
    BuildContext context, {
    required List<String> qualities,
    required String selected,
    String defaultQuality = defaultPlayerQuality,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => QualityPickerSheet(
        qualities: qualities,
        selected: selected,
        defaultQuality: defaultQuality,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;
    return SafeArea(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(20, 10, 20, 16 + MediaQuery.paddingOf(context).bottom),
            decoration: const BoxDecoration(
              color: PlayerColors.bg,
              borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 42,
                      height: 5,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(color: PlayerColors.navyMid.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(3)),
                    ),
                  ),
                  Text('Badili Ubora', style: PlayerTheme.heading(19)),
                  const SizedBox(height: 4),
                  Text(
                    '${defaultQuality == 'Auto' ? 'Auto' : defaultQuality} ndiyo chaguo-msingi. Inacheza bila kuruka ubora. Badilisha tu ukitaka.',
                    style: PlayerTheme.body(12, color: PlayerColors.textHint, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: 16),
                  ...qualities.map((q) {
                    final active = q == selected;
                    final isDefault = q == defaultQuality;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => Navigator.of(context).pop(q),
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                            decoration: BoxDecoration(
                              color: active ? PlayerColors.green.withValues(alpha: 0.10) : PlayerColors.section,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: active ? PlayerColors.green.withValues(alpha: 0.45) : Colors.transparent,
                                width: 1.5,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.high_quality_rounded,
                                  color: active ? PlayerColors.green : PlayerColors.navy,
                                  size: 22,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Text(
                                        q,
                                        style: PlayerTheme.body(15, color: PlayerColors.textPrimary, weight: FontWeight.w700),
                                      ),
                                      if (isDefault) ...[
                                        const SizedBox(width: 8),
                                        Text(
                                          'chaguo-msingi',
                                          style: PlayerTheme.body(11, color: PlayerColors.textHint, weight: FontWeight.w600),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (active)
                                  const Icon(Icons.check_circle_rounded, color: PlayerColors.green, size: 22)
                                else
                                  Icon(Icons.circle_outlined, color: PlayerColors.textHint.withValues(alpha: 0.5), size: 22),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
