part of 'matrix_service.dart';

extension MatrixRoomMembers on MatrixClientService {
  bool get supportsRoomMembers => _roomMembers && sessionIncarnation != null;

  MatrixRoster openRoster(String id, Object membership) {
    final session = sessionIncarnation;
    final owner = userId;
    if (!supportsRoomMembers ||
        session == null ||
        owner == null ||
        !identical(membership, roomIncarnation(id)) ||
        room(id)?.invited != false) {
      throw StateError('Matrix room changed.');
    }
    return MatrixRoster._(this, id, owner, session, membership);
  }
}

final class MatrixRosterMember {
  MatrixRosterMember._(this.userId, Map row)
    : name = row['name'] as String?,
      creator = row['creator'] == true,
      power = row['power'] as int?;

  final String userId;
  final String? name;
  final bool creator;
  final int? power;
}

typedef MatrixRosterChat = ({String id, Object membership});

/// One open, local directory. Pagination stays on the user's original
/// membership event, even if a leave and rejoin fit into one sync.
final class MatrixRoster {
  MatrixRoster._(
    this.client,
    this.roomId,
    this.owner,
    this._session,
    this._membership,
  );
  final MatrixClientService client;
  final String roomId;
  final String owner;
  final Object _session;
  final Object _membership;
  String? _binding;
  List<MatrixRosterMember> _members = const [];
  List<MatrixRosterMember> get members => current ? _members : const [];
  bool _loading = false;
  bool partial = true;
  int known = 0;
  String? next;

  bool get current =>
      client.supportsRoomMembers &&
      client.userId == owner &&
      identical(client.sessionIncarnation, _session) &&
      identical(client.roomIncarnation(roomId), _membership) &&
      client.room(roomId)?.invited == false;

  Future<void> read({String query = '', String? after}) async {
    if (!current || _loading || after != null && _binding == null) {
      throw StateError('Matrix room changed.');
    }
    _loading = true;
    _members = const [];
    next = null;
    try {
      final result = await client._api.request('room_members', {
        'owner': owner,
        'roomId': roomId,
        'query': query,
        'after': ?after,
        'membership': ?_binding,
      });
      final event = result['membership'];
      final rows = result['rows'];
      final cursor = result['next'];
      final count = result['known'];
      if (!current ||
          result['roomId'] != roomId ||
          result['owner'] != owner ||
          event is! String ||
          event.isEmpty ||
          _binding != null && _binding != event ||
          rows is! List ||
          rows.length > 64 ||
          count is! int ||
          count < rows.length ||
          result['partial'] is! bool ||
          cursor != null &&
              (cursor is! String ||
                  !cursor.startsWith('@') ||
                  cursor == after)) {
        throw StateError('Matrix room changed.');
      }
      final values = <MatrixRosterMember>[];
      final ids = <String>{};
      for (final row in rows) {
        final id = row is Map ? row['userId'] : null;
        if (row is! Map ||
            id is! String ||
            !id.startsWith('@') ||
            !ids.add(id)) {
          throw StateError('Invalid Matrix member list.');
        }
        values.add(MatrixRosterMember._(id, row));
      }
      _binding = event;
      _members = List.unmodifiable(values);
      partial = result['partial'] == true;
      known = count;
      next = cursor as String?;
    } finally {
      _loading = false;
    }
  }

  bool _selected(MatrixRosterMember member) =>
      current && member.userId != owner && _members.contains(member);

  Future<({bool verified, bool crossSigning})> checkIdentity(
    MatrixRosterMember member,
  ) async {
    if (!_selected(member)) throw StateError('Matrix member changed.');
    final status = await client.userVerification(member.userId);
    if (!_selected(member)) throw StateError('Matrix member changed.');
    return status;
  }

  /// A roster lookup never creates a chat or selects between multiple DMs.
  /// The SDK checks both participants before starting the verification.
  MatrixRosterChat? privateChat(MatrixRosterMember member) {
    if (!_selected(member)) return null;
    MatrixRosterChat? result;
    for (final room in client.orderedRooms) {
      if (!room.encrypted || room.directPartner != member.userId) continue;
      final membership = client.roomIncarnation(room.roomId);
      if (membership == null || result != null) return null;
      result = (id: room.roomId, membership: membership);
    }
    return result;
  }

  bool chatCurrent(MatrixRosterMember member, MatrixRosterChat chat) {
    final room = client.room(chat.id);
    return _selected(member) &&
        room?.encrypted == true &&
        room?.directPartner == member.userId &&
        identical(chat.membership, client.roomIncarnation(chat.id));
  }

  Future<String> verify(
    MatrixRosterMember member,
    MatrixRosterChat chat,
  ) async {
    if (privateChat(member) != chat) throw StateError('Matrix chat changed.');
    final flow = await client.verifyUser(member.userId, roomId: chat.id);
    if (privateChat(member) != chat) throw StateError('Matrix chat changed.');
    return flow;
  }
}
