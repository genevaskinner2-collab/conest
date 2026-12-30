import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../app_locales.dart';
import 'route_visibility.dart';

/// One local player per visible message route. Never give a protected video
/// to the system player, including after a decoder or startup failure.
class ExternalVideoScreen extends StatefulWidget {
  const ExternalVideoScreen({
    super.key,
    required this.session,
    required this.current,
    required this.prepare,
    required this.keyPrefix,
    this.presented,
    this.circular = false,
    this.audio = false,
  }) : assert(!audio || !circular);

  // Linux uses the desktop viewer for exportable files. Loading its native
  // libmpv backend in process is disabled by the application.
  static bool get supported => Platform.isAndroid || Platform.isWindows;

  final Listenable session;
  final bool Function() current;
  final Future<VideoPlayerController?> Function(bool Function() current)
  prepare;
  final String keyPrefix;
  final Future<void> Function()? presented;
  final bool circular;
  final bool audio;

  @override
  State<ExternalVideoScreen> createState() => _ExternalVideoScreenState();
}

class _ExternalVideoScreenState extends State<ExternalVideoScreen>
    with WidgetsBindingObserver {
  bool _retired = false;
  bool _failed = false;
  bool _started = false;
  bool _reported = false;
  final _playing = ValueNotifier(false);
  final _seconds = ValueNotifier(0);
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
  void didUpdateWidget(ExternalVideoScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.session, oldWidget.session)) {
      oldWidget.session.removeListener(_changed);
      widget.session.addListener(_changed);
      _retire();
    } else if (!widget.current()) {
      _retire();
    }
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
    _seconds.dispose();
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
          !widget.audio && player.value.size.isEmpty) {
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
    // A parent room can be replaced without a client notification.
    // Stop this route's player before handling any more progress.
    if (!_active) {
      scheduleMicrotask(_changed);
      return;
    }
    final state = player.value;
    _playing.value = state.isPlaying;
    if (widget.audio) _seconds.value = state.position.inSeconds;
    if (state.hasError) {
      // The controller can be notifying its listeners as an error arrives.
      scheduleMicrotask(_failure);
    } else if (!_reported &&
        state.isPlaying &&
        state.position > Duration.zero &&
        _visible) {
      _reported = true;
      unawaited(widget.presented?.call());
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
      if (widget.audio) {
        String time(int seconds) =>
            '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
        final duration = time(player.value.duration.inSeconds);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.audiotrack_outlined, size: 48),
            const SizedBox(height: 12),
            ValueListenableBuilder<int>(
              valueListenable: _seconds,
              builder: (_, seconds, _) => Text(
                '${time(seconds)} / $duration',
                textDirection: TextDirection.ltr,
              ),
            ),
          ],
        );
      }
      final child = VideoPlayer(
        player,
        key: ValueKey('${widget.keyPrefix}-frame'),
      );
      return AspectRatio(
        aspectRatio: widget.circular ? 1 : player.value.aspectRatio,
        child: widget.circular
            ? ClipOval(key: ValueKey('${widget.keyPrefix}-note'), child: child)
            : child,
      );
    }

    final l10n = l10nOf(context);
    final player = _player;
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(widget.audio ? l10n.autoMediaMusic : l10n.autoMediaVideos),
      ),
      body: SafeArea(
        child: !_active
            ? const SizedBox.shrink()
            : _failed
            ? Center(
                child: Text(
                  widget.audio
                      ? l10n.uiPlaybackFailedValue1C0E1A(
                          l10n.uiUnavailable2C9C1F,
                        )
                      : l10n.uiCouldNotPlayThisVideoF7D318(
                          l10n.uiUnavailable2C9C1F,
                        ),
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
                          key: ValueKey('${widget.keyPrefix}-toggle'),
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
