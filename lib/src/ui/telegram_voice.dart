import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../feature_models.dart';
import '../voice_message_service.dart';
import '../telegram/telegram_voice_playback.dart';

/// The recorder is shared with other networks. Only a recording created by
/// this dialog may be played, sent, stopped, or discarded here.
class TelegramVoiceDialog extends StatefulWidget {
  const TelegramVoiceDialog({
    super.key,
    required this.service,
    required this.session,
    required this.destination,
    required this.current,
    required this.submit,
  });

  final VoiceMessageService service;
  final Listenable session;
  final String destination;
  final bool Function() current;
  final Future<void> Function(VoiceRecordingResult, bool Function()) submit;

  @override
  State<TelegramVoiceDialog> createState() => _TelegramVoiceDialogState();
}

class _TelegramVoiceDialogState extends State<TelegramVoiceDialog>
    with WidgetsBindingObserver {
  static int _serial = 0;
  final _key = 'telegram-voice-${++_serial}';
  bool _sending = false;
  bool _busy = false;
  bool _retired = false;
  bool _error = false;
  VoiceMessageService get _service => widget.service;
  bool get _mine => _service.previewDestinationKey == _key;
  bool get _current => mounted && !_retired && widget.current();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.addListener(_changed);
  }

  void _changed() {
    if (!mounted || _retired || widget.current()) return;
    _retired = true;
    _discard();
    if (ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
    } else {
      setState(() {});
    }
  }

  void _discard() {
    if (_mine) unawaited(_service.cancel().catchError((Object _) {}));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_mine && state != AppLifecycleState.resumed) {
      unawaited(_service.stopForInterruption().catchError((Object _) {}));
      if (_service.playingItemId == 'voice-preview') {
        unawaited(_service.stopPlayback().catchError((Object _) {}));
      }
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    _discard();
    super.dispose();
  }

  Future<void> _act(
    Future<void> Function() action, {
    bool sending = false,
  }) async {
    if (!_current || _busy || ModalRoute.of(context)?.isCurrent != true) return;
    setState(() {
      _error = false;
      _busy = true;
      _sending = sending;
    });
    try {
      await action();
    } catch (_) {
      if (_current) setState(() => _error = true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _sending = false;
        });
      }
    }
  }

  Future<void> _send() async {
    final preview = _service.preview;
    bool current() => _current && _mine && identical(preview, _service.preview);
    if (preview == null || !current()) return;
    await widget.submit(preview, current);
    if (!current()) return;
    // Generation is complete. TDLib now owns a separate local copy.
    try {
      await _service.completePreview();
    } finally {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    if (!_current) {
      return AlertDialog(
        title: Text(labels.telegramStaleTarget),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      );
    }
    return StreamBuilder<VoiceRecordingSnapshot>(
      stream: _service.recordingSnapshots,
      initialData: _service.recordingSnapshot,
      builder: (context, data) {
        final preview = _mine ? _service.preview : null;
        final recording = _mine && _service.isRecording;
        final occupied = !_mine && _service.previewDestinationKey != null;
        final elapsed = data.data?.elapsed.inSeconds ?? 0;
        return PopScope(
          canPop: !_sending,
          child: AlertDialog(
            scrollable: true,
            title: Text(labels.uiVoiceMessage999DEB),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.destination,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 12),
                if (occupied)
                  Text(labels.uiRecordingBelongsToAnotherConversation87E802)
                else if (preview != null)
                  Text(
                    labels.uiVoiceMessagePreviewValue8235CB(
                      _duration(preview.metadata.durationMs ~/ 1000),
                    ),
                  )
                else if (recording)
                  Text(
                    labels.uiRecordingValueValue111FF1('', _duration(elapsed)),
                  )
                else if (_mine &&
                    _service.state == VoiceRecordingState.starting)
                  Text(labels.uiPreparingMicrophone0BBF4A),
                if (_busy) const LinearProgressIndicator(),
                if (_error || (_mine && data.data?.error != null))
                  Text(
                    labels.uiUnavailable2C9C1F,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: _sending ? null : () => Navigator.pop(context),
                child: Text(
                  _mine
                      ? labels.deltaDiscardVoice
                      : MaterialLocalizations.of(context).cancelButtonLabel,
                ),
              ),
              if (preview != null) ...[
                IconButton(
                  tooltip: labels.uiPlayVoiceMessageB16684,
                  icon: const Icon(Icons.play_circle_outline),
                  onPressed: _busy ? null : () => _act(_service.playPreview),
                ),
                FilledButton(
                  key: const ValueKey('telegram-voice-send'),
                  onPressed: _busy ? null : () => _act(_send, sending: true),
                  child: Text(labels.deltaSendVoice),
                ),
              ] else if (!occupied)
                FilledButton.icon(
                  key: const ValueKey('telegram-voice-record'),
                  icon: Icon(
                    recording ? Icons.stop_circle_outlined : Icons.mic_none,
                  ),
                  onPressed: _busy
                      ? null
                      : () => _act(() async {
                          if (_mine && _service.isRecording) {
                            await _service.stop();
                          } else {
                            await _service.start(destinationKey: _key);
                          }
                        }),
                  label: Text(
                    recording
                        ? labels.uiStopRecordingEE0D9D
                        : labels.deltaRecordVoice,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

String _duration(int seconds) =>
    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

class TelegramVoicePlayButton extends StatefulWidget {
  const TelegramVoicePlayButton({
    super.key,
    required this.path,
    required this.root,
    this.music = false,
    this.durationSeconds = 0,
    required this.opened,
    required this.service,
    required this.current,
  });
  final String path;
  final String root;
  final bool music;
  final int durationSeconds;
  final Future<void> Function() opened;
  final VoiceMessageService Function() service;
  final bool Function() current;

  @override
  State<TelegramVoicePlayButton> createState() =>
      _TelegramVoicePlayButtonState();
}

class _TelegramVoicePlayButtonState extends State<TelegramVoicePlayButton>
    with WidgetsBindingObserver {
  Object? _drag;
  double? _preview;
  late final _playback = TelegramVoicePlayback(() {
    if (mounted) setState(() {});
  });

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(TelegramVoicePlayButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.root != widget.root ||
        oldWidget.durationSeconds != widget.durationSeconds ||
        oldWidget.music != widget.music) {
      _drag = null;
      _preview = null;
      _playback.stop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _drag = null;
      _preview = null;
      _playback.stop();
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _playback.stop();
    super.dispose();
  }

  bool _current(TelegramVoicePlayButton request) =>
      mounted &&
      request.path == widget.path &&
      request.root == widget.root &&
      request.durationSeconds == widget.durationSeconds &&
      request.music == widget.music &&
      request.current() &&
      widget.current();

  Future<void> _seek(
    TelegramVoicePlayButton request,
    Object token,
    double seconds,
  ) async {
    if (!mounted || !identical(token, _drag)) return;
    setState(() {
      _drag = null;
      _preview = null;
    });
    try {
      await _playback.seek(
        token,
        seconds.round(),
        current: () => _current(request),
      );
    } catch (_) {
      if (!mounted || !_current(request)) return;
      final labels = l10nOf(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            labels.uiPlaybackFailedValue1C0E1A(labels.uiUnavailable2C9C1F),
          ),
        ),
      );
    }
  }

  Future<void> _toggle() async {
    final request = widget;
    bool current() => _current(request);
    try {
      await _playback.toggle(
        root: request.root,
        path: request.path,
        service: request.service,
        music: request.music,
        durationSeconds: request.durationSeconds,
        current: current,
        opened: request.opened,
      );
    } catch (_) {
      if (mounted && current()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              request.music
                  ? l10nOf(context).uiPlaybackFailedValue1C0E1A(
                      l10nOf(context).uiUnavailable2C9C1F,
                    )
                  : l10nOf(context).uiVoiceMessageBytesAreNotF8339B,
            ),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final button = IconButton(
      tooltip: widget.music
          ? (_playback.playing
                ? labels.uiPause781961
                : labels.uiPlayPreview47BB44)
          : (_playback.playing
                ? labels.uiPauseVoiceMessageECD12D
                : labels.uiPlayVoiceMessageB16684),
      visualDensity: VisualDensity.compact,
      icon: Icon(
        _playback.playing
            ? Icons.pause_circle_outline
            : Icons.play_circle_outline,
        size: 20,
      ),
      onPressed: _playback.busy ? null : _toggle,
    );
    final request = widget;
    final duration = request.durationSeconds;
    if (duration <= 0) return button;
    final token = _playback.seekToken;
    final position =
        token != null && identical(token, _drag) && _preview != null
        ? _preview!
        : _playback.elapsedSeconds.toDouble();
    String label(double seconds) =>
        '${_duration(seconds.round())} / ${_duration(duration)}';
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 300),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              button,
              Expanded(
                child: Slider(
                  value: position,
                  max: duration.toDouble(),
                  semanticFormatterCallback: label,
                  onChanged: token == null
                      ? null
                      : (value) {
                          if (!_current(request) ||
                              !identical(token, _playback.seekToken)) {
                            return;
                          }
                          setState(() {
                            _drag = token;
                            _preview = value;
                          });
                        },
                  onChangeEnd: token == null
                      ? null
                      : (value) => _seek(request, token, value),
                ),
              ),
            ],
          ),
          Text(label(position), style: Theme.of(context).textTheme.labelSmall),
        ],
      ),
    );
  }
}
