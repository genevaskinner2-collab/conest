import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../app_locales.dart';
import '../telegram/telegram_video.dart';
import 'route_visibility.dart';

/// One local player per visible message route. Never give a protected video
/// to the system player, including after a decoder or startup failure.
class TelegramVideoScreen extends StatefulWidget {
  const TelegramVideoScreen({
    super.key,
    required this.session,
    required this.current,
    required this.prepare,
    required this.presented,
    this.circular = false,
  });

  // Linux uses the desktop viewer for exportable files. Loading its native
  // libmpv backend in process is disabled by the application.
  static bool get supported => Platform.isAndroid || Platform.isWindows;

  static Future<VideoPlayerController?> prepareLocal(
    String root,
    String path,
    bool Function() current,
  ) async {
    if (!supported) return null;
    final local = await TelegramVideo.download(root, path, current);
    if (local == null || !current()) return null;
    return VideoPlayerController.file(File(local));
  }

  final Listenable session;
  final bool Function() current;
  final Future<VideoPlayerController?> Function(bool Function() current)
  prepare;
  final Future<void> Function() presented;
  final bool circular;

  @override
  State<TelegramVideoScreen> createState() => _TelegramVideoScreenState();
}

class _TelegramVideoScreenState extends State<TelegramVideoScreen>
    with WidgetsBindingObserver {
  bool _retired = false;
  bool _failed = false;
  bool _started = false;
  bool _reported = false;
  final _playing = ValueNotifier(false);
  VideoPlayerController? _player;

  bool get _active => mounted && !_retired && widget.current();
  bool get _visible =>
      _active &&
      allContainingRoutesCurrent(context) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_visible) unawaited(_open());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_visible) _retire();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && !_retired && state != AppLifecycleState.resumed) {
      setState(_retire);
    }
  }

  void _changed() {
    if (mounted && !_retired && !widget.current()) setState(_retire);
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    _retire();
    _playing.dispose();
    super.dispose();
  }

  void _retire() {
    _retired = true;
    _release();
  }

  void _release() {
    final player = _player;
    _player = null;
    if (player == null) return;
    player.removeListener(_progress);
    unawaited(player.dispose().catchError((Object _) {}));
  }

  void _failure() {
    _release();
    if (!_active || _failed) return;
    setState(() => _failed = true);
  }

  Future<void> _open() async {
    try {
      final player = _player = await widget.prepare(() => _visible);
      if (player == null || !_visible) {
        _release();
        if (_visible) _failure();
        return;
      }
      await player.initialize().timeout(const Duration(seconds: 20));
      if (!identical(player, _player)) return;
      if (!_visible) {
        _release();
        return;
      }
      if (!player.value.isInitialized ||
          player.value.hasError ||
          player.value.duration <= Duration.zero ||
          player.value.size.isEmpty) {
        _failure();
        return;
      }
      player.addListener(_progress);
      setState(() => _started = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_visible && identical(player, _player)) unawaited(_toggle(player));
      });
    } catch (_) {
      _failure();
    }
  }

  void _progress() {
    final player = _player;
    if (player == null) return;
    final state = player.value;
    _playing.value = state.isPlaying;
    if (state.hasError) {
      // The controller can be notifying its listeners as an error arrives.
      scheduleMicrotask(_failure);
    } else if (!_reported &&
        state.isPlaying &&
        state.position > Duration.zero &&
        _visible) {
      _reported = true;
      unawaited(widget.presented());
    }
  }

  Future<void> _toggle(VideoPlayerController player) async {
    if (!_visible || !identical(player, _player)) return;
    try {
      if (player.value.isPlaying) {
        await player.pause();
      } else {
        await player.play();
      }
    } catch (_) {
      _failure();
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget frame(VideoPlayerController player) {
      final child = VideoPlayer(
        player,
        key: const ValueKey('telegram-video-frame'),
      );
      return AspectRatio(
        aspectRatio: widget.circular ? 1 : player.value.aspectRatio,
        child: widget.circular
            ? ClipOval(key: const ValueKey('telegram-video-note'), child: child)
            : child,
      );
    }

    final l10n = l10nOf(context);
    final player = _player;
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(l10n.autoMediaVideos),
      ),
      body: SafeArea(
        child: !_active
            ? const SizedBox.shrink()
            : _failed
            ? Center(
                child: Text(
                  l10n.uiCouldNotPlayThisVideoF7D318(l10n.uiUnavailable2C9C1F),
                ),
              )
            : !_started || player == null
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Expanded(child: Center(child: frame(player))),
                  Row(
                    children: [
                      ValueListenableBuilder<bool>(
                        valueListenable: _playing,
                        builder: (_, playing, _) => IconButton(
                          key: const ValueKey('telegram-video-toggle'),
                          tooltip: playing
                              ? l10n.uiPause781961
                              : l10n.uiResumeB3BD0B,
                          icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                          onPressed: () => _toggle(player),
                        ),
                      ),
                      Expanded(
                        child: VideoProgressIndicator(
                          player,
                          allowScrubbing: true,
                        ),
                      ),
                      const SizedBox(width: 16),
                    ],
                  ),
                ],
              ),
      ),
    );
  }
}
