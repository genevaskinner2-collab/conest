import 'dart:convert';

import 'package:flutter/services.dart';

/// Bind the preview to one account session and one confirmed peer. Rotate
/// the session token on logout, even if the same account signs back in.
typedef ClipboardTarget = ({
  Object session,
  String accountId,
  String deviceId,
  String keyFingerprint,
});

enum ClipboardSendState {
  idle,
  reading,
  unavailable,
  empty,
  tooLarge,
  preview,
  cancelled,
  targetChanged,
  submitting,
  rejected,
  queued,
  unknown,
}

/// One explicit paste followed by at most one explicit send. No watcher,
/// persistence, automatic retry or delivery inference. Discard on dismissal.
class ManualClipboardSend {
  ManualClipboardSend({
    required ClipboardTarget target,
    required ClipboardTarget? Function() confirmedTarget,
    required Future<bool> Function(ClipboardTarget, String) enqueue,
    Future<String?> Function() readText = _readPlainText,
  }) : _target = target,
       _confirmedTarget = confirmedTarget,
       _enqueue = enqueue,
       _readText = readText;

  final ClipboardTarget _target;

  /// Resolve only a current, confirmed, sendable own device other than self.
  final ClipboardTarget? Function() _confirmedTarget;

  /// The adapter must recheck authorization at queue insertion. Return true
  /// only after accepting the exact preview for this single destination.
  final Future<bool> Function(ClipboardTarget, String) _enqueue;
  final Future<String?> Function() _readText;

  static Future<String?> _readPlainText() async =>
      (await Clipboard.getData(Clipboard.kTextPlain))?.text;

  ClipboardSendState _state = ClipboardSendState.idle;
  ClipboardSendState get state => _state;
  String? _preview;

  /// Recheck before displaying cached text. The host must still cancel and
  /// clear any rendered text on account or target changes, even between reads.
  String? get preview => _confirmedPreview(consume: false);

  static bool _hasUnpairedSurrogate(String value) =>
      value.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff);

  // UTF-8 replacement must never change a destination after confirmation.
  static bool _validField(String value) =>
      value.trim().isNotEmpty && !_hasUnpairedSurrogate(value);

  bool _stillConfirmed() {
    final current = _confirmedTarget();
    return current != null &&
        identical(current.session, _target.session) &&
        current == _target &&
        _validField(current.accountId) &&
        _validField(current.deviceId) &&
        _validField(current.keyFingerprint);
  }

  // Target resolution can synchronously dismiss the flow. Preserve that
  // decision even when the resolver returns a matching device.
  bool _confirmTarget() {
    final confirmed = _stillConfirmed();
    if (_state == ClipboardSendState.cancelled) return false;
    if (!confirmed) _state = ClipboardSendState.targetChanged;
    return confirmed;
  }

  /// Bound both the conversion work and the UTF-8 preview size. This is a
  /// local preview limit, independent of the eventual transport's limits.
  static const maxBytes = 64 * 1024;

  static bool _tooLarge(String text) =>
      text.length > maxBytes || utf8.encode(text).length > maxBytes;

  Future<void> paste() async {
    if (_state != ClipboardSendState.idle) return;
    _state = ClipboardSendState.reading;
    try {
      if (!_confirmTarget()) return;
      final text = await _readText();
      if (_state != ClipboardSendState.reading) return;
      if (!_confirmTarget()) return;
      if (text == null || text.isEmpty) {
        _state = ClipboardSendState.empty;
      } else if (_tooLarge(text)) {
        _state = ClipboardSendState.tooLarge;
      } else if (_hasUnpairedSurrogate(text)) {
        // UTF-8 would silently replace an unpaired surrogate on send.
        _state = ClipboardSendState.unavailable;
      } else if (text.trim().isEmpty) {
        _state = ClipboardSendState.empty;
      } else {
        _preview = text;
        _state = ClipboardSendState.preview;
      }
    } catch (_) {
      if (_state == ClipboardSendState.reading) {
        _state = ClipboardSendState.unavailable;
      }
    }
  }

  void cancel() {
    if (_state == ClipboardSendState.idle ||
        _state == ClipboardSendState.reading ||
        _state == ClipboardSendState.preview) {
      _preview = null;
      _state = ClipboardSendState.cancelled;
    }
  }

  String? _confirmedPreview({required bool consume}) {
    final text = _preview;
    if (_state != ClipboardSendState.preview || text == null) return null;
    // Hide the text during resolution so a nested read or send cannot use it.
    _preview = null;
    try {
      if (!_confirmTarget()) return null;
    } catch (_) {
      if (_state != ClipboardSendState.cancelled) {
        _state = ClipboardSendState.rejected;
      }
      return null;
    }
    if (!consume) _preview = text;
    return text;
  }

  Future<void> send() async {
    final text = _confirmedPreview(consume: true);
    if (text == null) return;
    _state = ClipboardSendState.submitting;
    try {
      final ok = await _enqueue(_target, text);
      _state = ok ? ClipboardSendState.queued : ClipboardSendState.rejected;
    } catch (_) {
      // The queue may already have accepted the send.
      _state = ClipboardSendState.unknown;
    }
  }
}
