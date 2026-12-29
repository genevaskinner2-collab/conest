part of 'matrix_service.dart';

final _random = Random.secure();
String _transactionId() => List.generate(
  16,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

/// One editor for a joined Matrix room. Writes follow edits in order and
/// commit only against the revision this view loaded. A read that finishes
/// after typing started cannot overwrite the user's current text.
final class MatrixRoomDraft {
  MatrixRoomDraft._(
    this._client,
    this._roomId,
    this._membership,
    this._onProblem,
  );

  final MatrixClientService _client;
  final String _roomId;
  final Object _membership;
  final void Function(bool) _onProblem;
  Timer? _timer;
  String? _memberEvent;
  String? _saved;
  String? _transaction;
  String _text = '';
  bool _dirty = false;
  bool _closed = false;
  bool _problem = false;
  late final Future<String?> initial = _client._draftTurn(_open);

  bool get _current =>
      _client.sessionIncarnation != null &&
      identical(_membership, _client.roomIncarnation(_roomId));

  void _report(bool problem) {
    if (_closed || !_current || _problem == problem) return;
    _problem = problem;
    _onProblem(problem);
  }

  Future<String?> _open() async {
    if (!_current) return null;
    try {
      final result = await _client._api.request('draft_read', {
        'roomId': _roomId,
      });
      if (!_current) return null;
      final event = result['membership'] as String;
      final revision = result['revision'] as String?;
      final text = result['body'] as String?;
      if (event.isEmpty || (revision == null) != (text == null)) {
        throw const FormatException();
      }
      _memberEvent = event;
      _saved = revision;
      if (_dirty || _closed) return null;
      _text = text ?? '';
      _transaction = revision;
      return text;
    } catch (_) {
      _report(true);
      return null;
    }
  }

  String? _retryId(String body) =>
      !_closed && _current && _text.trim() == body ? _transaction : null;

  void replace(String text) {
    if (_closed || !_current || _text == text) return;
    _text = text;
    _transaction = text.isEmpty ? null : _transactionId();
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 450), flush);
  }

  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    if (!_dirty || !_current) return Future.value();
    return _client._draftTurn(() async {
      if (!_current || !_dirty || _memberEvent == null) return;
      final revision = _transaction;
      _dirty = false;
      try {
        await _client._api.request('draft_write', {
          'roomId': _roomId,
          'membership': _memberEvent,
          'expected': ?_saved,
          'revision': ?revision,
          'body': _text,
        });
        _saved = revision;
        _report(false);
      } catch (_) {
        _dirty = true;
        _report(true);
      }
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(flush());
  }
}
