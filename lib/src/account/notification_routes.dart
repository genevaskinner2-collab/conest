import 'dart:convert';
import 'dart:math';

typedef NotificationRoute = ({
  String accountId,
  String chat,
  String? throughMessageId,
});

/// A consumed action, held locally until the runtime is ready to act.
/// The target is for validation only. Never dispatch by account ID alone.
final class NotificationDispatch {
  NotificationDispatch._(this._issuer, this._target, this._action);

  final NotificationSession _issuer;
  final NotificationRoute _target;
  final String _action;
  bool _used = false;

  NotificationRoute? get target => !_used && _issuer._current ? _target : null;

  /// Call at the final synchronous handoff, after any waits and permission
  /// checks. The runtime must use its own session and never re-resolve by ID.
  bool dispatchIfCurrent(
    NotificationSession session,
    void Function(NotificationRoute target, String action) dispatch,
  ) {
    if (!identical(session, _issuer) || target == null) return false;
    _used = true;
    dispatch(_target, _action);
    return true;
  }
}

typedef _Entry = ({NotificationRoute target, bool canReply, bool canMarkRead});

// UTF-8 would silently replace an isolated surrogate with U+FFFD. Reject
// that alias before replacing a session or evicting an existing route.
bool _hasUnpairedSurrogate(String id) =>
    id.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff);

/// In-memory routes shared by the local account runtimes. Only the opaque
/// ID crosses the platform boundary. Never reconstruct routes after restart.
final class NotificationRoutes {
  static const maxPending = 512;

  final _random = Random.secure();
  final _sessions = <String, NotificationSession>{};
  final _pending = <String, _Entry>{};
  final _latest = <(String, String), String>{};

  /// Called by the runtime on login, never on a foreground account switch.
  NotificationSession attach(String accountId) {
    if (accountId.trim().isEmpty || _hasUnpairedSurrogate(accountId)) {
      throw ArgumentError('Invalid account');
    }
    _sessions[accountId]?.close();
    return _sessions[accountId] = NotificationSession._(this, accountId);
  }

  /// Only offered actions consume the ID. Retain the handle through dispatch.
  NotificationDispatch? takeIfCurrent(String id, String action) {
    if (id.length != 22) return null;
    final entry = _pending[id];
    if (entry == null) return null;
    final allowed = switch (action) {
      'open' => true,
      'reply' => entry.canReply,
      'markRead' => entry.canMarkRead,
      _ => false,
    };
    if (!allowed) return null;
    _remove(id);
    final issuer = _sessions[entry.target.accountId];
    if (issuer == null) return null;
    return NotificationDispatch._(issuer, entry.target, action);
  }

  void _remove(String id) {
    final entry = _pending.remove(id);
    if (entry != null) {
      _latest.remove((entry.target.accountId, entry.target.chat));
    }
  }

  String _issue(_Entry entry) {
    final key = (entry.target.accountId, entry.target.chat);
    final old = _latest[key];
    if (old != null) _remove(old);
    if (_pending.length >= maxPending) _remove(_pending.keys.first);
    String id;
    do {
      final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
      id = base64Url.encode(bytes).substring(0, 22);
    } while (_pending.containsKey(id));
    _pending[id] = entry;
    _latest[key] = id;
    return id;
  }
}

/// One login. A late callback from a replaced runtime cannot issue new
/// notifications or invalidate the replacement's notifications.
final class NotificationSession {
  NotificationSession._(this._routes, this._accountId);

  final NotificationRoutes _routes;
  final String _accountId;

  bool get _current => identical(_routes._sessions[_accountId], this);

  String issue(
    String chat, {
    String? throughMessageId,
    bool canReply = false,
    bool canMarkRead = false,
  }) {
    if (!_current) throw StateError('Notification session closed');
    if (chat.trim().isEmpty || _hasUnpairedSurrogate(chat)) {
      throw ArgumentError('Invalid chat');
    }
    if (throughMessageId != null && _hasUnpairedSurrogate(throughMessageId)) {
      throw ArgumentError('Invalid read boundary');
    }
    if (canMarkRead && (throughMessageId?.trim().isEmpty ?? true)) {
      throw ArgumentError('Missing read boundary');
    }
    return _routes._issue((
      target: (
        accountId: _accountId,
        chat: chat,
        throughMessageId: throughMessageId,
      ),
      canReply: canReply,
      canMarkRead: canMarkRead,
    ));
  }

  /// Call for a dismissed notification or a failed platform show.
  void dismiss(String id) {
    if (_current && _routes._pending[id]?.target.accountId == _accountId) {
      _routes._remove(id);
    }
  }

  /// Revoke before signing out or removing the account.
  void close() {
    if (!_current) return;
    _routes._sessions.remove(_accountId);
    final ids = _routes._pending.entries
        .where((entry) => entry.value.target.accountId == _accountId)
        .map((entry) => entry.key)
        .toList();
    for (final id in ids) {
      _routes._remove(id);
    }
  }
}
