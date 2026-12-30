import 'dart:async';
import 'dart:io';

import '../voice_message_service.dart';
import 'telegram_audio.dart';
import 'telegram_download.dart';

/// Own only playback started from this bubble. Some platform players keep
/// the play future open until pause or completion. Positive progress lets
/// the user pause without waiting for that future.
final class TelegramVoicePlayback {
  TelegramVoicePlayback(this._changed);

  static int _serial = 0;
  final _key = 'telegram-play-${++_serial}';
  final void Function() _changed;
  VoiceMessageService? _player;
  StreamSubscription<Duration>? _progress;
  Object? _turn;
  bool _busy = false;
  bool _playing = false;
  bool _reported = false;
  bool _seeking = false;
  int _duration = 0;
  int _elapsed = 0;

  bool get busy => _busy;
  bool get playing => _playing;
  int get elapsedSeconds => _player?.playingItemId == _key ? _elapsed : 0;

  /// Seeking produces position events. Only enable it once this same item
  /// has already played audibly, so a drag alone can never acknowledge it.
  Object? get seekToken {
    final player = _player;
    return _duration > 0 &&
            !_busy &&
            !_seeking &&
            _reported &&
            player != null &&
            player.playingItemId == _key &&
            !player.isRecording &&
            player.playbackError == null &&
            player.playbackVolume > 0
        ? _turn
        : null;
  }

  Future<void> seek(
    Object token,
    int seconds, {
    required bool Function() current,
  }) async {
    if (!current() ||
        !identical(token, seekToken) ||
        seconds < 0 ||
        seconds > _duration) {
      return;
    }
    _seeking = true;
    try {
      final pending = _player!.seekPlayback(Duration(seconds: seconds));
      _changed();
      await pending;
    } finally {
      if (identical(token, _turn)) {
        _seeking = false;
        _changed();
      }
    }
  }

  void stop() {
    _turn = null;
    _busy = false;
    _playing = false;
    _reported = false;
    _seeking = false;
    _elapsed = 0;
    _duration = 0;
    unawaited(_progress?.cancel());
    _progress = null;
    final service = _player;
    _player = null;
    if (service?.playingItemId == _key) {
      unawaited(service!.stopPlayback().catchError((Object _) {}));
    }
  }

  Future<void> toggle({
    required String root,
    required String path,
    required VoiceMessageService Function() service,
    required bool Function() current,
    required Future<void> Function() opened,
    bool music = false,
    int durationSeconds = 0,
  }) async {
    if (_busy || !current()) return;
    final turn = _turn = Object();
    final pausing = _playing;
    _seeking = false;
    _duration = durationSeconds;
    _busy = true;
    _changed();
    try {
      String? local;
      try {
        local = music
            ? await TelegramAudio.localPath(root, path)
            : await TelegramDownload.localPath(root, path);
      } on FileSystemException {
        // The music file can disappear between validation and header I/O.
        if (!pausing) rethrow;
      }
      if (_turn != turn) return;
      if (!current() || (pausing && local == null)) {
        // A player can keep an evicted file open. Stop only our own item.
        stop();
        _changed();
        return;
      }
      if (local == null) throw StateError('Attachment unavailable.');
      final player = _player = service();
      if (player.isRecording) return;
      if (pausing && (player.playingItemId != _key || !player.isPlaying)) {
        _playing = false;
        return;
      }
      unawaited(_progress?.cancel());
      _progress = player.playbackPositionStream.listen((position) {
        if (_turn != turn) return;
        if (!current()) {
          stop();
          _changed();
          return;
        }
        final owned = player.playingItemId == _key;
        final own = owned && player.isPlaying;
        final progressed = own && position > Duration.zero && !pausing;
        final wasReported = _reported;
        if (progressed &&
            !_reported &&
            player.playbackVolume > 0 &&
            player.playbackError == null) {
          _reported = true;
          unawaited(opened());
        }
        // Use the existing stream. Only redraw this control on a whole
        // second change, a playback transition or the first audible frame.
        final elapsed = owned && _duration > 0
            ? position.inSeconds.clamp(0, _duration)
            : 0;
        if (_playing != own ||
            (_busy && progressed) ||
            _elapsed != elapsed ||
            (_duration > 0 && wasReported != _reported)) {
          _elapsed = elapsed;
          _playing = own;
          if (progressed) _busy = false;
          _changed();
        }
      });
      await player.togglePlayback(local, itemId: _key);
      if (_turn == turn && !current()) {
        stop();
        _changed();
      } else if (_turn == null && player.playingItemId == _key) {
        // A late platform start can outlive cancellation before it claimed
        // the shared player. Never stop another bubble's playback.
        await player.stopPlayback();
      }
    } finally {
      if (_turn == turn) {
        _busy = false;
        _playing = _player?.playingItemId == _key && _player?.isPlaying == true;
        _changed();
      }
    }
  }
}
