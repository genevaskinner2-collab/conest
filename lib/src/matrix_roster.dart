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
  MatrixRosterMember._(this.userId, this._event, Map row)
    : name = row['name'] as String?,
      creator = row['creator'] == true,
      power = row['power'] as int?;

  final String userId;
  final String? _event;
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
  bool _inviteAllowed = false;
  bool _inviting = false;
  Object _invitation = Object();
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
    if (!current ||
        _loading ||
        _inviting ||
        after != null && _binding == null) {
      throw StateError('Matrix room changed.');
    }
    _loading = true;
    _inviteAllowed = false;
    _invitation = Object();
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
        final event = result['openDirect'] == 1 ? row['memberEvent'] : null;
        values.add(
          MatrixRosterMember._(
            id,
            event is String && event.startsWith(r'$') && event.length > 1
                ? event
                : null,
            row,
          ),
        );
      }
      _binding = event;
      _inviteAllowed = result['inviteMember'] == 1;
      _members = List.unmodifiable(values);
      partial = result['partial'] == true;
      known = count;
      next = cursor as String?;
    } finally {
      _loading = false;
    }
  }

  /// Only advertise invitations when this roster read confirmed the
  /// caller's invite power in a joined, non-direct room.
  bool get canInvite {
    final room = client.room(roomId);
    return _inviteAllowed &&
        current &&
        room != null &&
        !room.direct &&
        room.directTargets.isEmpty;
  }

  Future<MatrixInvitation> reviewInvite(String userId) async {
    final user = userId.trim();
    if (!canInvite ||
        _inviting ||
        user == owner ||
        !user.startsWith('@') ||
        user.length > 255 ||
        _members.any((row) => row.userId == user)) {
      throw StateError('Cannot invite that Matrix user.');
    }
    final turn = _invitation = Object();
    final request = <String, String>{
      'owner': owner,
      'roomId': roomId,
      'membership': _binding!,
      'userId': user,
    };
    _inviting = true;
    try {
      final result = await client._api.request('review_invite', request);
      final history = result['history'];
      if (!canInvite ||
          !identical(turn, _invitation) ||
          request.entries.any((e) => result[e.key] != e.value) ||
          result['encrypted'] != client.room(roomId)?.encrypted ||
          !const {
            'joined',
            'invited',
            'shared',
            'world_readable',
          }.contains(history)) {
        throw StateError('Matrix invitation changed.');
      }
      return MatrixInvitation._(this, turn, request, Map.unmodifiable(result));
    } finally {
      _inviting = false;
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

  bool canOpen(MatrixRosterMember member, MatrixRosterChat chat) =>
      member._event != null && chat.id != roomId && chatCurrent(member, chat);

  Future<MatrixRosterDestination> openDirect(
    MatrixRosterMember member,
    MatrixRosterChat chat,
  ) async {
    bool current() => canOpen(member, chat) && privateChat(member) == chat;
    if (!current()) throw StateError('Matrix chat changed.');
    final result = await client._api.request('open_roster_chat', {
      'owner': owner,
      'roomId': roomId,
      'membership': _binding,
      'userId': member.userId,
      'memberEvent': member._event,
      'chatId': chat.id,
    });
    if (!current() ||
        result['roomId'] != roomId ||
        result['owner'] != owner ||
        result['userId'] != member.userId ||
        result['chatId'] != chat.id) {
      throw StateError('Matrix chat changed.');
    }
    return MatrixRosterDestination._(_session, chat, member.userId);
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

/// The server may have accepted an invite even if its reply was lost.
/// Each confirmation permits exactly one send from this roster.
final class MatrixInvitation {
  MatrixInvitation._(this._roster, this._turn, this._request, this._review);
  final MatrixRoster _roster;
  final Object _turn;
  final Map<String, String> _request;
  final Map<String, dynamic> _review;

  String get userId => _request['userId']!;
  String get history => _review['history'] as String;
  bool get encrypted => _review['encrypted'] == true;
  bool get current =>
      identical(_turn, _roster._invitation) &&
      _roster.canInvite &&
      _roster.client.room(_roster.roomId)?.encrypted == encrypted;

  Future<void> send() async {
    if (!current || _roster._inviting) {
      throw StateError('Matrix invitation changed.');
    }
    _roster._invitation = Object();
    _roster._inviting = true;
    try {
      final result = await _roster.client._api.request('invite_member', {
        ..._request,
        'review': _review,
      });
      if (!_roster.current ||
          result['owner'] != _roster.owner ||
          result['roomId'] != _roster.roomId ||
          result['userId'] != userId ||
          result['invited'] != true) {
        throw StateError('Matrix invitation unconfirmed.');
      }
    } finally {
      _roster._inviting = false;
    }
  }
}

/// Keep the route bound to the reviewed encrypted pair, even while the
/// room summary or the active account changes during navigation.
final class MatrixRosterDestination {
  MatrixRosterDestination._(this._session, this._chat, this._userId);
  final Object _session;
  final MatrixRosterChat _chat;
  final String _userId;
  String get roomId => _chat.id;

  bool current(MatrixClientService client) {
    final room = client.room(roomId);
    return identical(_session, client.sessionIncarnation) &&
        identical(_chat.membership, client.roomIncarnation(roomId)) &&
        room?.encrypted == true &&
        room?.directPartner == _userId;
  }
}
