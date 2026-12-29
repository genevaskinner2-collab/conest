part of 'matrix_service.dart';

typedef _MatrixNotice = ({
  String token,
  Object session,
  Object membership,
  String room,
  MatrixTimelineItem item,
  int revision,
  int roomRequest,
});

/// In-memory tap destinations. No Matrix identifiers or previews leave
/// the service. A late platform response cannot resurrect a retired alert.
final class _MatrixNotifications {
  _MatrixNotifications(this.service);

  final MatrixClientService service;
  static const _capacity = 32;
  final _shown = <String, _MatrixNotice>{};
  int _pending = 0;

  bool _valid(_MatrixNotice notice) =>
      service.notificationsEnabled &&
      identical(service.sessionIncarnation, notice.session) &&
      identical(service.roomIncarnation(notice.room), notice.membership) &&
      identical(
        service.loadedTimeline(notice.room)?[notice.item.eventId],
        notice.item,
      ) &&
      notice.item.contentRevision == notice.revision &&
      _shown[notice.room]?.token == notice.token;

  void update(String roomId, Object? candidate) {
    final prior = _shown[roomId];
    if (prior != null && !_valid(prior)) _remove(prior);
    if (!service.notificationsEnabled ||
        !(service.notificationsAllowed?.call() ?? false) ||
        candidate is! Map ||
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

  void refresh(int request) {
    if (_shown.isEmpty) return;
    for (final notice in _shown.values.toList(growable: false)) {
      if (!_valid(notice) ||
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
    for (final notice in _shown.values.toList(growable: false)) {
      _remove(notice);
    }
  }

  ({String roomId, Object membership, Object session})? take(String token) {
    final notice = _shown.values.where((row) => row.token == token).firstOrNull;
    if (notice == null) return null;
    // A user tap can bring the app to the foreground before this callback.
    final active = _valid(notice);
    _remove(notice);
    return active
        ? (
            roomId: notice.room,
            membership: notice.membership,
            session: notice.session,
          )
        : null;
  }
}
