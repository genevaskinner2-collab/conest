part of 'telegram_client.dart';

/// The screen can display a destination without holding the invitation URL
/// or retaining TDLib's list of members and other preview data.
final class TelegramInviteReview {
  const TelegramInviteReview._(
    this.title,
    this.members,
    this._chat,
    this._flags,
    this._grant,
  );

  final String title;
  final int members;
  final int _chat;
  final int _flags;
  final int _grant;
  bool get channel => _flags & 3 == 3;
  bool get approval => _flags & 8 != 0;
  bool get isPublic => _flags & 4 != 0;

  static TelegramInviteReview? _parse(Map<String, dynamic> data) {
    final status = data['verification_status'];
    final name = data['title'];
    final chat = tdDecimalInt(data['chat_id']);
    final grant = tdDecimalInt(data['accessible_for']);
    final members = tdDecimalInt(data['member_count']);
    final public = data['is_public'];
    final approval = data['creates_join_request'];
    final kind = switch (data['type']) {
      {'@type': 'inviteLinkChatTypeBasicGroup'} => 1,
      {'@type': 'inviteLinkChatTypeSupergroup'} => 2,
      {'@type': 'inviteLinkChatTypeChannel'} => 3,
      _ => 0,
    };
    if (data['@type'] != 'chatInviteLinkInfo' ||
        kind == 0 ||
        name is! String ||
        name.length > maxTelegramNameChars ||
        name.trim().isEmpty ||
        name.contains(
          RegExp(r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]'),
        ) ||
        chat == null ||
        grant == null ||
        members == null ||
        members < 0 ||
        members > 0x7fffffff ||
        public is! bool ||
        approval is! bool) {
      return null;
    }
    var flags = kind | (public ? 4 : 0) | (approval ? 8 : 0);
    if (data['subscription_info'] != null) flags |= 32;
    if (status != null) {
      if (status is! Map ||
          status['@type'] != 'verificationStatus' ||
          status['is_scam'] != false ||
          status['is_fake'] != false ||
          status['is_verified'] is! bool) {
        flags |= 64;
      } else if (status['is_verified'] == true) {
        flags |= 16;
      }
    }
    return TelegramInviteReview._(name, members, chat, flags, grant);
  }

  int _check(
    TelegramInviteReview fresh,
    int elapsedMs, {
    int event = 0,
    int result = 0,
  }) {
    if (title != fresh.title) return 0;
    return TelegramInvites.review(
      chat: _chat,
      flags: _flags,
      grant: _grant,
      fresh: fresh._chat,
      rights: fresh._flags,
      remaining: fresh._grant,
      elapsedMs: elapsedMs,
      event: event,
      result: result,
    );
  }

  bool _matches(TgChat chat) =>
      chat.title == title &&
      switch (_flags & 3) {
        1 => chat.kind == TgChatKind.group && chat.basicGroupId > 0,
        2 => chat.kind == TgChatKind.group && chat.supergroupId > 0,
        3 => chat.kind == TgChatKind.channel && chat.supergroupId > 0,
        _ => false,
      };
}

/// One manually entered link and one confirmation, local to this login.
/// No automatic link handling, join retry, approval bot or paid subscription.
final class TelegramInvitation {
  TelegramInvitation(this._client) : _login = _client._requireLogin();

  final TelegramClient _client;
  final TelegramBridgeLogin _login;
  final _elapsed = Stopwatch();
  String? _link;
  TelegramInviteReview? _review;
  bool _busy = false;
  bool _closed = false;
  bool _consumed = false;

  bool get current => !_closed && identical(_client.bridgeLogin, _login);
  bool get submitted => _consumed;
  static final _pattern = RegExp(
    r'^https://t\.me/(?:\+|joinchat/)[A-Za-z0-9_-]{8,128}$',
  );

  void close() {
    _closed = true;
    _elapsed.stop();
    _link = null;
    _review = null;
  }

  Future<TelegramInviteReview?> _check(String url) async {
    final answer = await _client.engine.send({
      '@type': 'checkChatInviteLink',
      'invite_link': url,
    });
    return TelegramInviteReview._parse(answer);
  }

  Future<TelegramInviteReview?> review(
    String input, {
    required bool Function() stillCurrent,
  }) async {
    bool active() => current && stillCurrent();
    if (_consumed || _busy || !active()) return null;
    _link = null;
    _review = null;
    if (input.length > 160) return null;
    final url = input.trim();
    if (!_pattern.hasMatch(url)) return null;
    _busy = true;
    _elapsed
      ..reset()
      ..start();
    try {
      final shown = await _check(url);
      if (!active() ||
          shown == null ||
          shown._check(shown, _elapsed.elapsedMilliseconds) != 1) {
        return null;
      }
      _link = url;
      return _review = shown;
    } catch (_) {
      // A provider error may echo a private link.
      return null;
    } finally {
      _busy = false;
    }
  }

  /// A requested join never opens the destination. After a successful join
  /// use getChat to validate the assigned ID, type and title before opening.
  Future<({bool requested, TgChat? chat})?> joinConfirmed(
    TelegramInviteReview shown, {
    required bool Function() stillCurrent,
  }) async {
    final url = _link;
    bool active() => current && stillCurrent();
    if (_busy ||
        _consumed ||
        !active() ||
        url == null ||
        !identical(shown, _review)) {
      return null;
    }
    _review = null;
    _link = null;
    _busy = true;
    try {
      if (shown._check(shown, _elapsed.elapsedMilliseconds) != 1) return null;
      final fresh = await _check(url);
      final elapsed = _elapsed.elapsedMilliseconds;
      if (!active() || fresh == null || shown._check(fresh, elapsed) != 1) {
        return null;
      }
      _consumed = true;
      final answer = await _client.engine.send({
        '@type': 'joinChatByInviteLink',
        'invite_link': url,
      });
      if (!active()) return null;
      if (answer['@type'] == 'chatJoinResultRequestSent' &&
          shown._check(fresh, elapsed, event: 2) == 3) {
        return (requested: true, chat: null);
      }
      final id = tdDecimalInt(answer['chat_id']);
      if (answer['@type'] != 'chatJoinResultSuccess' ||
          id == null ||
          shown._check(fresh, elapsed, event: 1, result: id) != 2) {
        return null;
      }
      final data = await _client.engine.send({
        '@type': 'getChat',
        'chat_id': id,
      });
      if (!active() ||
          data['@type'] != 'chat' ||
          tdDecimalInt(data['id']) != id ||
          data['title'] != shown.title) {
        return null;
      }
      final row = TgChat.parse(data, selfUserId: _login._actor);
      if (row == null || !shown._matches(row)) return null;
      if (!_client.chats.containsKey(id)) _client._storeChat(row);
      final live = _client.chats[id];
      if (!active() ||
          live == null ||
          !shown._matches(live) ||
          live.basicGroupId != row.basicGroupId ||
          live.supergroupId != row.supergroupId) {
        return null;
      }
      return (requested: false, chat: live);
    } catch (_) {
      // An uncertain join consumes the confirmation. The chat list remains
      // authoritative if a live update arrives after a timeout.
      return null;
    } finally {
      _busy = false;
    }
  }
}
