part of 'telegram_client.dart';

/// One reviewed post is bound to the displayed identity, chat and sender.
/// No payment, silent change of posting identity or automatic retry.
abstract base class _TelegramPostReview {
  _TelegramPostReview(this._client, this._chat, this._login, this._name)
    : title = _chat.title,
      account = _client.selfName;
  final TelegramClient _client;
  final TgChat _chat;
  final TelegramBridgeLogin _login;
  final Object _name;
  final String title;
  final String account;
  bool _used = false;
  bool get channel => _chat.kind == TgChatKind.channel;

  static bool groupAvailable(TgChat chat) =>
      chat.id < 0 &&
      chat.id >= -TelegramPolicy.maxUser &&
      chat.title.trim().isNotEmpty &&
      chat.canPost &&
      (chat.kind == TgChatKind.group ||
          chat.kind == TgChatKind.channel && chat.channelAdministrator) &&
      ((chat.basicGroupId > 0 &&
              chat.supergroupId == 0 &&
              chat.kind == TgChatKind.group) ||
          (chat.supergroupId > 0 && chat.basicGroupId == 0));

  static bool supports(TelegramClient client, TgChat chat) =>
      _TelegramPostReview.groupAvailable(chat) ||
      chat.id > 0 &&
          chat.id <= TelegramPolicy.maxUser &&
          chat.id == chat.userId &&
          chat.title.trim().isNotEmpty &&
          chat.canPost &&
          (chat.kind == TgChatKind.saved && chat.userId == client.selfUserId ||
              chat.kind == TgChatKind.private &&
                  chat.userId != client.selfUserId &&
                  !client.botUsers.contains(chat.userId));

  bool get current =>
      identical(_login, _client.bridgeLogin) &&
      identical(_name, _client.ownNameRevision) &&
      identical(_chat, _client.chats[_chat.id]) &&
      _chat.title == title &&
      _available;

  bool get _available;
  TgContentKind get _kind;
  bool get _rulesMatch;
  Map<String, Object?> get _options => {
    ..._client._sendOptions(false, null),
    'allow_paid_broadcast': false,
    'paid_message_star_count': 0,
  };

  Future<TelegramDelivery> _dispatch(bool Function() active);

  bool _sender(Object? sender) =>
      sender is Map &&
      (channel
          ? sender['@type'] == 'messageSenderChat' &&
                tdDecimalInt(sender['chat_id']) == _chat.id
          : sender['@type'] == 'messageSenderUser' &&
                tdDecimalInt(sender['user_id']) == _client.selfUserId);

  Future<bool> _recheck(bool Function() active) async {
    final send = _client.engine.send;

    if (_chat.kind == TgChatKind.private || _chat.kind == TgChatKind.saved) {
      if (_chat.kind == TgChatKind.private) {
        final user = await send({'@type': 'getUser', 'user_id': _chat.userId});
        final type = user['type'];
        if (!active() ||
            user['@type'] != 'user' ||
            tdDecimalInt(user['id']) != _chat.userId ||
            user['have_access'] != true ||
            tdDecimalInt(user['paid_message_star_count']) != 0 ||
            type is! Map ||
            type['@type'] != 'userTypeRegular') {
          return false;
        }
      }
      return _verifyChat(active);
    }
    final basic = _chat.basicGroupId != 0;
    final group = await send(
      basic
          ? {'@type': 'getBasicGroup', 'basic_group_id': _chat.basicGroupId}
          : {'@type': 'getSupergroup', 'supergroup_id': _chat.supergroupId},
    );
    if (!active()) return false;
    if (basic) {
      if (group['@type'] != 'basicGroup' ||
          tdDecimalInt(group['id']) != _chat.basicGroupId ||
          group['is_active'] != true ||
          tdDecimalInt(group['upgraded_to_supergroup_id']) != 0) {
        return false;
      }
    } else if (group['@type'] != 'supergroup' ||
        tdDecimalInt(group['id']) != _chat.supergroupId ||
        group['is_channel'] != channel ||
        group['is_forum'] != false ||
        group['is_broadcast_group'] != false ||
        group['is_direct_messages_group'] != false ||
        tdDecimalInt(group['paid_message_star_count']) != 0 ||
        channel &&
            (group['sign_messages'] != false ||
                group['show_message_sender'] != false)) {
      return false;
    }
    final status = group['status'];
    final role = TelegramRole.parse(status);
    if (status is! Map || role == TelegramRole.absent) return false;
    final rights = role == TelegramRole.owner ? status : status['rights'];
    if (!channel &&
        !basic &&
        role.administratorOrOwner &&
        (rights is! Map || rights['is_anonymous'] != false)) {
      return false;
    }

    return _verifyChat(
      active,
      role: role,
      permissions: status['permissions'],
      publisher: rights is Map && rights['can_post_messages'] == true,
    );
  }

  Future<bool> _verifyChat(
    bool Function() active, {
    TelegramRole? role,
    Object? permissions,
    bool publisher = false,
  }) async {
    final send = _client.engine.send;
    final raw = await send({'@type': 'getChat', 'chat_id': _chat.id});
    final sender = raw['message_sender_id'];
    final defaults = raw['permissions'];
    if (!active() ||
        raw['@type'] != 'chat' ||
        tdDecimalInt(raw['id']) != _chat.id ||
        raw['title'] != title ||
        raw['block_list'] != null ||
        sender != null && !_sender(sender) ||
        defaults is! Map ||
        defaults['@type'] != 'chatPermissions') {
      return false;
    }
    final fresh = TgChat.parse(raw, selfUserId: _client.selfUserId);
    if (fresh == null ||
        fresh.kind != _chat.kind ||
        fresh.userId != _chat.userId ||
        fresh.basicGroupId != _chat.basicGroupId ||
        fresh.supergroupId != _chat.supergroupId) {
      return false;
    }

    if (role != null) {
      fresh.applyRole(role.code, permissions, publisher: publisher);
    }
    return fresh.canPost && fresh.permits(_kind);
  }

  Future<TelegramDelivery> sendConfirmed({
    required bool Function() stillCurrent,
  }) async {
    final key = (_login, _chat.id);
    if (_used ||
        !current ||
        !stillCurrent() ||
        _client._reviewedPosts.containsKey(key)) {
      return TelegramDelivery.failed;
    }
    _client._reviewedPosts[key] = false;
    bool active() =>
        _client._reviewedPosts[key] == false && current && stillCurrent();
    _used = true;
    var dispatched = false;
    try {
      if (!await _recheck(active) || !active() || !_rulesMatch) {
        return TelegramDelivery.failed;
      }
      dispatched = true;
      return await _dispatch(active);
    } catch (error) {
      if (!dispatched ||
          error is TdError && const {400, 403, 429}.contains(error.code)) {
        return TelegramDelivery.failed;
      }
      return TelegramDelivery.invalid;
    } finally {
      _client._reviewedPosts.remove(key);
    }
  }
}

abstract base class _TelegramSinglePost extends _TelegramPostReview {
  _TelegramSinglePost(super.client, super.chat, super.login, super.name);

  Map<String, Object?> get _content;
  bool _matches(Map response);

  @override
  Future<TelegramDelivery> _dispatch(bool Function() active) async {
    final response = await _client.engine.send({
      '@type': 'sendMessage',
      'chat_id': _chat.id,
      'options': _options,
      'input_message_content': _content,
    });
    if (!active() || !_matches(response)) return TelegramDelivery.invalid;
    return TelegramDelivery.check(_chat.id, response);
  }
}
