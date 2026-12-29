part of 'matrix_service.dart';

/// One visible composer, never restored or saved. The SDK owns the
/// server timeout. Only fresh user input can renew a typing notice.
final class MatrixTypingSession {
  MatrixTypingSession._(
    this._service,
    this._current,
    this._request,
    this._refresh,
  );

  final MatrixClientService _service;
  final bool Function() _current;
  final Map<String, String> _request;
  final Duration _refresh;
  final _clock = Stopwatch()..start();
  Duration _next = Duration.zero;
  bool _active = false;
  bool _pending = false;
  bool _closed = false;

  /// Coalesce locally between SDK refreshes. The caller only supplies
  /// whether there is input, never a draft, selection or message body.
  Future<bool>? edited(bool hasInput) {
    if (!hasInput) {
      stop();
      return null;
    }
    if (_closed || _pending || _clock.elapsed < _next || !_current()) {
      return null;
    }
    _active = true;
    _next = _clock.elapsed + _refresh;
    return _send(true);
  }

  Future<bool> _send(bool value) async {
    _pending = true;
    try {
      final result = await _service._api.request('share_typing', {
        ..._request,
        'typing': value,
      }, const Duration(seconds: 3));
      return _current() && result['typing'] == value;
    } catch (_) {
      // The room remains usable if typing fails or is unsupported.
      return false;
    } finally {
      _pending = false;
      // A stop while starting must arrive after the start. Never queue
      // another start behind a response or retry it in the background.
      if (value && !_active && _current()) _send(false).ignore();
    }
  }

  void stop() {
    if (!_active) return;
    _active = false;
    if (!_pending && _current()) _send(false).ignore();
  }

  void close() {
    _closed = true;
    stop();
    _clock.stop();
  }
}

extension MatrixTypingSharing on MatrixClientService {
  bool get supportsTypingShare => _shareTyping && sessionIncarnation != null;

  Future<MatrixTypingSession> shareTyping(String id, Object membership) async {
    final session = sessionIncarnation;
    final owner = userId;
    bool current() =>
        supportsTypingShare &&
        identical(session, sessionIncarnation) &&
        userId == owner &&
        identical(membership, roomIncarnation(id)) &&
        room(id)?.invited == false;
    if (owner == null || !current()) throw StateError('Matrix room changed.');
    final request = {'roomId': id, 'owner': owner};
    final result = await _api.request('review_typing', request);
    final binding = result['membership'];
    final interval = result['refreshAfterMs'];
    if (!current() ||
        result['roomId'] != id ||
        result['owner'] != owner ||
        binding is! String ||
        !binding.startsWith(r'$') ||
        binding.length < 2 ||
        interval is! int ||
        interval < 3000 ||
        interval >= 4000) {
      throw StateError('Matrix typing membership changed.');
    }
    return MatrixTypingSession._(this, current, {
      ...request,
      'membership': binding,
    }, Duration(milliseconds: interval));
  }
}
