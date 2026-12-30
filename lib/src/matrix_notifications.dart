part of 'matrix_service.dart';

typedef _MatrixNotice = ({
  String token,
  Object session,
  Object membership,
  String room,
  MatrixTimelineItem item,
  int revision,
  int? alertRevision,
  int roomRequest,
});

/// A consumed tap can wait a frame for the route to open. Keep checking
/// the same alert and message even after retiring its one-use OS token.
final class MatrixNotificationTarget {
  MatrixNotificationTarget._(_MatrixNotifications owner, this._notice)
    : _owner = owner,
      _lifetime = owner._lifetime;

  final _MatrixNotifications _owner;
  final _MatrixNotice _notice;
  final Object _lifetime;

  String get roomId => _notice.room;
  Object get membership => _notice.membership;
  Object get session => _notice.session;

  MatrixTimelineItem? get currentItem =>
      identical(_lifetime, _owner._lifetime) && _owner._current(_notice)
      ? _notice.item
      : null;
}

/// In-memory tap destinations. No Matrix identifiers or previews leave
/// the service. A late platform response cannot resurrect a retired alert.
final class _MatrixNotifications {
  _MatrixNotifications(this.service);

  final MatrixClientService service;
  static const _capacity = 32;
  final _shown = <String, _MatrixNotice>{};
  Object _lifetime = Object();
  int _pending = 0;

  // Replies can overtake already queued sync frames. Keep the revision
  // floor local to the edited room. A lost write acknowledgement leaves
  // alerts blocked there until the stored preference is reviewed again.
  final _revisions = <String, int?>{};
  String? _editing;
  Object? _review;

  bool _accepts(String id, Object? value) {
    if (!service._roomAlerts) return true;
    if (value is! int || value < 0 || _editing == id) return false;
    return !_revisions.containsKey(id) ||
        (_revisions[id] != null && value >= _revisions[id]!);
  }

  bool _current(_MatrixNotice notice) =>
      service.notificationsEnabled &&
      identical(service._notices, this) &&
      _accepts(notice.room, notice.alertRevision) &&
      identical(service.sessionIncarnation, notice.session) &&
      identical(service.roomIncarnation(notice.room), notice.membership) &&
      identical(
        service.loadedTimeline(notice.room)?[notice.item.eventId],
        notice.item,
      ) &&
      notice.item.contentRevision == notice.revision;

  bool _valid(_MatrixNotice notice) =>
      _shown[notice.room]?.token == notice.token && _current(notice);

  void update(String roomId, Object? candidate) {
    final prior = _shown[roomId];
    if (prior != null && !_valid(prior)) _remove(prior);
    if (!service.notificationsEnabled ||
        !(service.notificationsAllowed?.call() ?? false) ||
        candidate is! Map ||
        !_accepts(roomId, candidate['alertRevision']) ||
        candidate['eventId'] is! String ||
        candidate['silent'] is! bool ||
        _pending >= _capacity) {
      return;
    }
    final session = service.sessionIncarnation;
    final membership = service.roomIncarnation(roomId);
    final room = service.room(roomId);
    final item = service.loadedTimeline(
      roomId,
    )?[candidate['eventId'] as String];
    if (session == null ||
        membership == null ||
        room == null ||
        room.invited ||
        item == null ||
        item.sender == service.userId ||
        item.edited ||
        item.kind == MatrixItemKind.redacted ||
        item.kind == MatrixItemKind.membership ||
        item.kind == MatrixItemKind.undecryptable ||
        item.kind == MatrixItemKind.unsupported ||
        identical(item, prior?.item)) {
      return;
    }
    if (prior != null) _remove(prior);
    if (_shown.length >= _capacity) _remove(_shown.values.first);
    final notice = (
      token: 'mx-notice-${_transactionId()}',
      session: session,
      membership: membership,
      room: roomId,
      item: item,
      revision: item.contentRevision,
      alertRevision: service._roomAlerts
          ? candidate['alertRevision'] as int
          : null,
      roomRequest: service._roomRequestSequence,
    );
    _shown[roomId] = notice;
    unawaited(
      _show(notice, candidate['silent'] as bool, room.directPartner == null),
    );
  }

  Future<void> _show(_MatrixNotice notice, bool silent, bool group) async {
    _pending++;
    try {
      await service.showNotification!(notice.token, silent, group);
      if (!_valid(notice) || !(service.notificationsAllowed?.call() ?? false)) {
        if (_shown[notice.room]?.token == notice.token) {
          _remove(notice);
        } else {
          await _dismiss(notice.token);
        }
      }
    } catch (_) {
      _remove(notice);
    } finally {
      _pending--;
    }
  }

  Future<void> _dismiss(String token) async {
    try {
      await service.dismissNotification!(token);
    } catch (_) {
      // The local token is already dead. Platform availability varies.
    }
  }

  void _remove(_MatrixNotice notice) {
    if (_shown[notice.room]?.token != notice.token) return;
    _shown.remove(notice.room);
    unawaited(_dismiss(notice.token));
  }

  void refresh(int request, {bool checkUnread = true}) {
    _revisions.removeWhere((id, _) => service.room(id)?.invited != false);
    if (_shown.isEmpty) return;
    for (final notice in _shown.values.toList(growable: false)) {
      if (!_valid(notice) ||
          checkUnread &&
              request > notice.roomRequest &&
              service.room(notice.room)?.unread == 0) {
        _remove(notice);
      }
    }
  }

  void read(String roomId, String eventId) {
    final notice = _shown[roomId];
    if (notice == null) return;
    if (eventId == notice.item.eventId ||
        service
                .loadedTimeline(roomId)
                ?.lastVisible(showMembership: true)
                ?.eventId ==
            eventId) {
      _remove(notice);
    }
  }

  void retire() {
    _lifetime = Object();
    for (final notice in _shown.values.toList(growable: false)) {
      _remove(notice);
    }
  }

  MatrixNotificationTarget? take(String token) {
    final notice = _shown.values.where((row) => row.token == token).firstOrNull;
    if (notice == null) return null;
    // A user tap can bring the app to the foreground before this callback.
    final target = _valid(notice)
        ? MatrixNotificationTarget._(this, notice)
        : null;
    _remove(notice);
    return target;
  }
}

enum MatrixRoomAlertMode { matrix, highlights, silent, muted }

/// The displayed setting is bound to the exact local login and SDK
/// membership event. A stale dialog cannot change a newly joined room.
final class MatrixRoomAlerts {
  MatrixRoomAlerts._(this.mode, this._save);
  final MatrixRoomAlertMode mode;
  final Future<void> Function(MatrixRoomAlertMode) _save;
  bool _used = false;

  Future<void> save(MatrixRoomAlertMode choice) {
    if (_used || choice == mode) {
      return Future.error(StateError('Review the Matrix room alert setting.'));
    }
    _used = true;
    return _save(choice);
  }
}

extension RoomAlertSettings on MatrixClientService {
  bool get supportsRoomAlerts =>
      _roomAlerts &&
      supportsNotifications &&
      sessionIncarnation != null &&
      _notices != null;

  Future<MatrixRoomAlerts> reviewRoomAlerts(
    String id,
    Object membership,
  ) async {
    final session = sessionIncarnation;
    final owner = userId;
    final notices = _notices;
    bool current() =>
        supportsRoomAlerts &&
        identical(_notices, notices) &&
        identical(sessionIncarnation, session) &&
        identical(roomIncarnation(id), membership) &&
        userId == owner &&
        room(id)?.invited == false;
    if (owner == null ||
        notices == null ||
        !current() ||
        notices._editing != null) {
      throw StateError('Matrix room changed.');
    }
    final ticket = notices._review = Object();
    final params = {'roomId': id, 'owner': owner};
    final result = await _api.request('room_alerts', params);
    final mode = MatrixRoomAlertMode.values
        .where((m) => m.name == result['mode'])
        .firstOrNull;
    final revision = result['revision'];
    final binding = result['membership'];
    if (!current() ||
        notices._editing != null ||
        !identical(ticket, notices._review) ||
        result['roomId'] != id ||
        result['owner'] != owner ||
        mode == null ||
        revision is! int ||
        revision < (notices._revisions[id] ?? 0) ||
        binding is! String ||
        !binding.startsWith(r'$') ||
        binding.length < 2) {
      throw StateError('Matrix room alert setting changed.');
    }
    notices._revisions[id] = revision;
    return MatrixRoomAlerts._(mode, (choice) async {
      if (!current() ||
          notices._editing != null ||
          !identical(ticket, notices._review) ||
          notices._revisions[id] != revision) {
        throw StateError('Matrix room alert setting changed.');
      }
      notices._review = null;
      notices._editing = id;
      notices._revisions[id] = null;
      final prior = notices._shown[id];
      if (prior != null) notices._remove(prior);
      try {
        final response = await _api.request('set_room_alerts', {
          ...params,
          'membership': binding,
          'revision': revision,
          'expected': mode.name,
          'choice': choice.name,
        });
        final next = response['revision'];
        if (!current() ||
            response['roomId'] != id ||
            response['owner'] != owner ||
            response['membership'] != binding ||
            response['mode'] != choice.name ||
            next is! int ||
            next <= revision) {
          throw StateError('Matrix room alert setting was not confirmed.');
        }
        notices._revisions[id] = next;
      } finally {
        notices._editing = null;
      }
    });
  }
}
