part of 'matrix_service.dart';

extension MatrixPinnedHistory on MatrixClientService {
  bool get supportsRoomPins => _roomPins && sessionIncarnation != null;

  MatrixRoomPins openRoomPins(String id) {
    final session = sessionIncarnation;
    final owner = userId;
    final membership = roomIncarnation(id);
    if (!supportsRoomPins ||
        session == null ||
        owner == null ||
        membership == null ||
        room(id)?.invited != false) {
      throw StateError('Matrix room changed.');
    }
    final view = MatrixRoomPins._(this, id, owner, session, membership);
    _pinViews.add(view);
    return view;
  }

  void _invalidateRoomPins(Object? rooms) {
    if (_pinViews.isEmpty || rooms is! List) return;
    var changed = false;
    for (final view in _pinViews) {
      if (!rooms.contains(view._id)) continue;
      view._reset();
      changed = true;
    }
    if (changed) _notify();
  }
}

/// Reads the SDK's synced state only for the open filter. Never ask the
/// server to resolve a target, even if a pin names a missing event.
final class MatrixRoomPins {
  MatrixRoomPins._(
    this._client,
    this._id,
    this._owner,
    this._session,
    this._room,
  );
  final MatrixClientService _client;
  final String _id;
  final String _owner;
  final Object _session;
  final Object _room;
  Object _revision = Object();
  Object get revision => _revision;
  String? _binding;
  Future<Set<String>>? _read;

  bool get current =>
      _client._pinViews.contains(this) &&
      _client.supportsRoomPins &&
      identical(_session, _client.sessionIncarnation) &&
      identical(_room, _client.roomIncarnation(_id)) &&
      _client.room(_id)?.invited == false &&
      _owner == _client.userId;

  void close() {
    _client._pinViews.remove(this);
    _reset();
  }

  void _reset() {
    _read = null;
    _revision = Object();
  }

  Future<Set<String>> read() async {
    if (!current) throw StateError('Matrix room changed.');
    final version = _revision;
    try {
      final result = await (_read ??= _load(version));
      if (!current || !identical(version, _revision)) {
        throw StateError('Matrix pins changed.');
      }
      return result;
    } catch (_) {
      if (identical(version, _revision)) _read = null;
      rethrow;
    }
  }

  Future<Set<String>> _load(Object version) async {
    final result = await _client._api.request('room_pins', {
      'owner': _owner,
      'roomId': _id,
      'membership': ?_binding,
    });
    final event = result['membership'];
    final ids = result['ids'];
    if (!current ||
        !identical(version, _revision) ||
        result['owner'] != _owner ||
        result['roomId'] != _id ||
        !_valid(event) ||
        (_binding != null && _binding != event) ||
        ids is! List ||
        ids.length > 1024) {
      throw StateError('Matrix pins changed.');
    }
    final unique = <String>{};
    var length = 0;
    for (final id in ids) {
      if (id is! String || !_valid(id) || (length += id.length) > 65536) {
        throw StateError('Invalid Matrix pin.');
      }
      unique.add(id);
    }
    _binding = event as String;
    return Set.unmodifiable(unique);
  }

  static bool _valid(Object? id) =>
      id is String &&
      id.length >= 2 &&
      id.length <= 255 &&
      id.startsWith(r'$') &&
      id.trim() == id;
}
