part of 'matrix_service.dart';

/// Deliberately excludes media keys, relations, paths, and actionable IDs.
typedef MatrixRecentMessage = ({
  String sender,
  DateTime timestamp,
  String body,
  bool edited,
  MatrixItemKind kind,
});

final class MatrixRecentSnapshot {
  MatrixRecentSnapshot._(this._current, this._rows, this.clearCache);
  final Future<void> Function() clearCache;
  final bool Function() _current;
  final List<MatrixRecentMessage> _rows;
  bool get current => _current();
  List<MatrixRecentMessage> get messages => current ? _rows : const [];
}

extension MatrixRecentHistory on MatrixClientService {
  bool get supportsRecentHistory =>
      _recentHistory && sessionIncarnation != null;

  /// A separate read-only projection. It never advances /messages, posts
  /// receipts or inserts stale events into live notification handling.
  Future<MatrixRecentSnapshot> recentHistory(
    String id,
    Object membership,
  ) async {
    final session = sessionIncarnation;
    final owner = userId;
    bool sameRoom() =>
        supportsRecentHistory &&
        identical(session, sessionIncarnation) &&
        userId == owner &&
        identical(membership, roomIncarnation(id)) &&
        room(id)?.invited == false;
    if (session == null || owner == null || !sameRoom()) {
      throw StateError('Matrix room changed.');
    }
    final ticket = Object();
    _openHistory = (roomId: id, ticket: ticket);
    bool current() => sameRoom() && identical(_openHistory?.ticket, ticket);
    final result = await _api.request('recent_history', {
      'owner': owner,
      'roomId': id,
    });
    final binding = result['membership'];
    final events = result['events'];
    if (!current() ||
        result['roomId'] != id ||
        result['owner'] != owner ||
        binding is! String ||
        binding.isEmpty ||
        events is! List ||
        events.length > 48) {
      throw StateError('Matrix history changed.');
    }
    final live = loadedTimeline(id);
    final recent = MatrixTimeline();
    for (final event in events) {
      if (event is! Map<String, dynamic> ||
          event['room_id'] != null && event['room_id'] != id ||
          event['event_id'] is! String) {
        throw StateError('Invalid Matrix history.');
      }
      if (event['type'] != 'm.room.redaction' &&
          live?.allowsCachedMessage(event['event_id'] as String) == false) {
        continue;
      }
      recent.appendAll([event]);
    }
    final rows = <MatrixRecentMessage>[];
    for (final row in recent.items.reversed) {
      if (row.kind == MatrixItemKind.membership ||
          row.kind == MatrixItemKind.unsupported) {
        continue;
      }
      final active = live?[row.eventId];
      if (active != null &&
          row.kind != MatrixItemKind.redacted &&
          (row.sender != active.sender ||
              row.timestamp != active.timestamp ||
              row.body != active.body)) {
        // The views disagree. Never recover the text of an obsolete edit.
        continue;
      }
      rows.add((
        sender: row.sender,
        timestamp: row.timestamp,
        body: row.fileName ?? row.body,
        edited: row.edited,
        kind: row.kind,
      ));
    }
    Future<void> clear() async {
      if (!current()) throw StateError('Matrix room changed.');
      _openHistory = null;
      final answer = await _api.request('clear_recent_history', {
        'owner': owner,
        'roomId': id,
        'membership': binding,
      });
      if (!sameRoom() || answer['cleared'] != id) {
        throw StateError('Could not confirm local cache removal.');
      }
    }

    return MatrixRecentSnapshot._(current, List.unmodifiable(rows), clear);
  }
}
