part of 'telegram_client.dart';

/// A contact or an exact public username result. The directory validates
/// object identity again on selection. A row is never a transferable login.
final class TelegramPeer {
  const TelegramPeer._(this.name, this.userId, [this._chat]);

  final String name;
  final int userId;
  final TgChat? _chat;
  TgChatKind get kind => _chat?.kind ?? TgChatKind.private;
}

/// One short-lived picker for one verified TDLib login. Opening an entry
/// only creates or retrieves a dialog. Joining and messaging are separate.
final class TelegramDirectory {
  TelegramDirectory(this._client) : _login = _client._requireLogin();

  final TelegramClient _client;
  final TelegramBridgeLogin _login;
  int _revision = 0;
  bool _closed = false;
  bool _busy = false;
  List<int> _users = const [];
  int _offset = 0;
  bool _more = false;
  final _peers = <TelegramPeer>[];

  bool get current => !_closed && identical(_client.bridgeLogin, _login);
  List<TelegramPeer> get peers =>
      current ? List<TelegramPeer>.unmodifiable(_peers) : const [];
  bool get hasMore => current && _more;

  void reset() {
    _revision++;
    _peers.clear();
    _users = const [];
    _offset = 0;
    _more = false;
    _busy = false;
  }

  void close() {
    _closed = true;
    reset();
  }

  /// A bare name searches Telegram contacts only. Never publish a partial
  /// name as a public search while someone is typing in the picker.
  Future<bool> search(
    String input, {
    required bool Function() stillCurrent,
  }) async {
    if (!current || !stillCurrent()) return false;
    reset();
    final revision = _revision;
    bool active() => current && revision == _revision && stillCurrent();
    final query = input.trim();
    if (query.length > maxTelegramNameChars || query.contains('\u0000')) {
      return false;
    }
    _busy = true;
    try {
      if (query.startsWith('@')) {
        final handle = query.substring(1);
        if (!RegExp(r'^[A-Za-z0-9_]{1,32}$').hasMatch(handle)) return false;
        final response = await _client.engine.send({
          '@type': 'searchPublicChat',
          'username': handle,
        });
        if (!active()) return false;
        final chat = _parseChat(response);
        if (chat == null || chat.title.trim().isEmpty) return false;
        _peers.add(TelegramPeer._(chat.title, chat.userId, chat));
        return true;
      }
      final response = await _client.engine.send({
        '@type': 'searchContacts',
        'query': query,
        'limit': TelegramPolicy.contacts,
      });
      if (!active()) return false;
      final ids = response['user_ids'];
      if (response['@type'] != 'users' ||
          ids is! List ||
          ids.length > TelegramPolicy.contacts) {
        return false;
      }
      _users = [for (final id in ids) tdDecimalInt(id) ?? 0];
      return await _page(active);
    } finally {
      if (_revision == revision) _busy = false;
    }
  }

  Future<bool> next({required bool Function() stillCurrent}) async {
    if (!hasMore || _busy || !stillCurrent()) return false;
    final revision = _revision;
    _busy = true;
    try {
      return await _page(
        () => current && revision == _revision && stillCurrent(),
      );
    } finally {
      if (_revision == revision) _busy = false;
    }
  }

  Future<bool> _page(bool Function() active) async {
    final ids = _users;
    final plan = TelegramPolicy.directory(_login._actor, _offset, ids);
    final rows = <TelegramPeer>[];
    // TDLib normally delivered updateUser before its reply. Resolve missing
    // names from the local TDLib cache in small groups, with no background
    // continuation after navigation, logout or a replaced search.
    for (var start = 0; start < plan.positions.length; start += 4) {
      if (!active()) return false;
      final names = await Future.wait([
        for (final at in plan.positions.skip(start).take(4)) _contact(ids[at]),
      ]);
      if (!active()) return false;
      rows.addAll(names.whereType<TelegramPeer>());
    }
    if (!active()) return false;
    _peers.addAll(rows);
    _more = plan.more;
    _offset += plan.positions.length;
    return true;
  }

  Future<TelegramPeer?> _contact(int id) async {
    final name = _client.nameOf(id);
    if (name.trim().isNotEmpty) return TelegramPeer._(name, id);
    final user = await _client.engine.send({'@type': 'getUser', 'user_id': id});
    if (user['@type'] != 'user' || tdDecimalInt(user['id']) != id) return null;
    final type = user['type'];
    if (type is Map && type['@type'] == 'userTypeDeleted') return null;
    final title = [
      tdText(user['first_name'], 100),
      tdText(user['last_name'], 100),
    ].join(' ').trim();
    return title.isEmpty ? null : TelegramPeer._(title, id);
  }

  TgChat? _parseChat(Map<String, dynamic> response) {
    final id = tdDecimalInt(response['id']);
    if (response['@type'] != 'chat' || id == null || id == 0) return null;
    final chat = TgChat.parse(response, selfUserId: _login._actor);
    final type = response['type'];
    if (chat == null || type is! Map) return null;
    return switch (chat.kind) {
      TgChatKind.saved || TgChatKind.private =>
        id > 0 &&
                id <= TelegramPolicy.maxUser &&
                tdDecimalInt(type['user_id']) == id
            ? chat
            : null,
      TgChatKind.channel || TgChatKind.group => id < 0 ? chat : null,
      _ => null,
    };
  }

  /// Null selects this login's Saved Messages. Never resolve a username
  /// again when a result is tapped. It could have changed hands.
  Future<TgChat?> select(
    TelegramPeer? peer, {
    required bool Function() stillCurrent,
  }) async {
    if (!current ||
        _busy ||
        !stillCurrent() ||
        (peer != null && !_peers.contains(peer))) {
      return null;
    }
    final revision = _revision;
    bool active() => current && revision == _revision && stillCurrent();
    _busy = true;
    try {
      var proposed = peer?._chat;
      if (proposed == null) {
        final user = peer?.userId ?? _login._actor;
        final response = await _client.engine.send({
          '@type': 'createPrivateChat',
          'user_id': user,
          'force': false,
        });
        if (!active()) return null;
        proposed = _parseChat(response);
        if (proposed == null || proposed.userId != user) return null;
      }
      if (!active()) return null;
      // updateNewChat and a read/permission update may already have arrived.
      // Never overwrite that newer projection with a lookup reply.
      if (!_client.chats.containsKey(proposed.id)) _client._storeChat(proposed);
      if (!active()) return null;
      final chat = _client.chats[proposed.id];
      return chat != null &&
              chat.kind == proposed.kind &&
              chat.userId == proposed.userId
          ? chat
          : null;
    } finally {
      if (_revision == revision) _busy = false;
    }
  }
}
