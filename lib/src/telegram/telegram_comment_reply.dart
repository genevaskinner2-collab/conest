part of 'telegram_client.dart';

/// One reviewed reply to the forwarded root in an existing discussion
/// group. The linked group can have different membership, sending identity,
/// pricing and permissions from the channel. Never join or change senders.
final class TelegramCommentReply {
  TelegramCommentReply._(
    this._page,
    this._thread,
    this._input,
    this.text,
    this.group,
    this._authority,
    this._nameRevision,
  ) : account = _page.client.selfName;

  final TelegramEarlierHistory _page;
  final _TelegramDiscussion _thread;
  final String _input;
  final String text;
  final String group;
  final String account;
  final Object _authority;
  final Object _nameRevision;
  bool _used = false;
  final _early = <int, TelegramDelivery>{};
  final _result = Completer<TelegramDelivery>();
  int? _pending;

  bool get current =>
      !_used &&
      _page.canComposeComment &&
      identical(_authority, _thread._authority) &&
      identical(_nameRevision, _page.client.ownNameRevision);

  static Future<TelegramCommentReply?> _prepare(
    TelegramEarlierHistory page,
    String input,
    bool Function() current,
  ) async {
    final client = page.client;
    final thread = page._discussion;
    final name = client.ownNameRevision;
    if (thread == null ||
        name == null ||
        !page.canComposeComment ||
        !current() ||
        input.trim().isEmpty ||
        input.length > 4096) {
      return null;
    }
    final outgoing = client.mods.outgoing(input.trim(), botChat: false);
    if (outgoing == null || outgoing.trim().isEmpty || outgoing.length > 4096) {
      return null;
    }
    // Only the most recent review can authorize this composer.
    final authority = thread._authority = Object();
    bool valid() =>
        page.canComposeComment &&
        current() &&
        identical(authority, thread._authority) &&
        identical(name, client.ownNameRevision);
    final title = await _target(page, thread, valid);
    if (title == null || !valid()) return null;
    return TelegramCommentReply._(
      page,
      thread,
      input,
      outgoing,
      title,
      authority,
      name,
    );
  }

  static Future<String?> _target(
    TelegramEarlierHistory page,
    _TelegramDiscussion thread,
    bool Function() current,
  ) async {
    final client = page.client;
    final send = client.engine.send;
    try {
      final chat = await send({'@type': 'getChat', 'chat_id': thread._chat});
      if (!current() ||
          chat['@type'] != 'chat' ||
          tdDecimalInt(chat['id']) != thread._chat ||
          chat['block_list'] != null) {
        return null;
      }
      final sender = chat['message_sender_id'];
      if (sender != null &&
          (sender is! Map ||
              sender['@type'] != 'messageSenderUser' ||
              tdDecimalInt(sender['user_id']) != client.selfUserId)) {
        return null;
      }
      final permissions = chat['permissions'];
      if (permissions is! Map || permissions['@type'] != 'chatPermissions') {
        return null;
      }
      final target = TgChat.parse(chat, selfUserId: client.selfUserId);
      if (target == null ||
          target.kind != TgChatKind.group ||
          target.title.trim().isEmpty ||
          target.supergroupId <= 0 ||
          thread._group != 0 && target.supergroupId != thread._group) {
        return null;
      }
      thread._group = target.supergroupId;
      final group = await send({
        '@type': 'getSupergroup',
        'supergroup_id': thread._group,
      });
      if (!current() ||
          group['@type'] != 'supergroup' ||
          tdDecimalInt(group['id']) != thread._group ||
          group['is_channel'] != false ||
          group['is_forum'] != false ||
          group['is_broadcast_group'] != false ||
          group['is_direct_messages_group'] != false ||
          tdDecimalInt(group['paid_message_star_count']) != 0) {
        return null;
      }
      final status = group['status'];
      final role = TelegramRole.parse(status);
      // A member's null message_sender_id means the sender can't be changed.
      // Administrators must additionally prove they aren't anonymous.
      if (status is! Map || role == TelegramRole.absent) return null;
      if (role.administratorOrOwner) {
        final rights = role == TelegramRole.owner ? status : status['rights'];
        if (rights is! Map || rights['is_anonymous'] != false) return null;
      }
      target.applyRole(role.code, status['permissions'], publisher: false);
      if (!target.canPost) return null;
      final props = await send({
        '@type': 'getMessageProperties',
        'chat_id': thread._chat,
        'message_id': thread._root,
      });
      if (!current() ||
          props['@type'] != 'messageProperties' ||
          props['can_be_replied'] != true) {
        return null;
      }
      return target.title;
    } catch (_) {
      return null;
    }
  }

  void _finish(TelegramDelivery result) {
    if (!_result.isCompleted) _result.complete(result);
  }

  bool _matches(Map message) {
    final sender = message['sender_id'];
    final reply = message['reply_to'];
    return message['@type'] == 'message' &&
        tdDecimalInt(message['chat_id']) == _thread._chat &&
        message['is_outgoing'] == true &&
        sender is Map &&
        sender['@type'] == 'messageSenderUser' &&
        tdDecimalInt(sender['user_id']) == _page._actor &&
        reply is Map &&
        reply['@type'] == 'messageReplyToMessage' &&
        tdDecimalInt(reply['chat_id']) == _thread._chat &&
        tdDecimalInt(reply['message_id']) == _thread._root &&
        _thread._topic(message, 0) == _thread._root;
  }

  void _observe(Map event) {
    final id = tdDecimalInt(event['old_message_id']);
    final message = event['message'];
    if (id == null || id <= 0 || message is! Map || !_matches(message)) return;
    final result = event['@type'] == 'updateMessageSendFailed'
        ? TelegramDelivery.failed
        : TelegramDelivery.check(_thread._chat, message);
    if (_pending == null) {
      if (_early.length < 16) _early[id] = result;
    } else if (_pending == id) {
      _finish(result);
    }
  }

  Future<TelegramDelivery> sendConfirmed({
    required bool Function() stillCurrent,
  }) async {
    if (!current || !stillCurrent()) return TelegramDelivery.failed;
    _used = true;
    final client = _page.client;
    bool active() =>
        _page.current &&
        stillCurrent() &&
        identical(_thread._authority, _authority) &&
        identical(_nameRevision, client.ownNameRevision);
    _thread._submitting = this;
    var submitted = false;
    try {
      // A linked group can change while the confirmation is visible.
      final source = {'chat_id': _page.chat.id, 'message_id': _thread.post.id};
      final props = await client.engine.send({
        '@type': 'getMessageProperties',
        ...source,
      });
      if (!active() ||
          props['@type'] != 'messageProperties' ||
          props['can_get_message_thread'] != true) {
        return TelegramDelivery.failed;
      }
      final info = await client.engine.send({
        '@type': 'getMessageThread',
        ...source,
      });
      if (!active() ||
          tdDecimalInt(info['chat_id']) != _thread._chat ||
          tdDecimalInt(info['message_thread_id']) != _thread._root ||
          !_thread._bind(info)) {
        return TelegramDelivery.failed;
      }
      final title = await _target(_page, _thread, active);
      if (!active() ||
          title != group ||
          client.mods.outgoing(_input.trim(), botChat: false) != text) {
        return TelegramDelivery.failed;
      }
      submitted = true;
      final response = await client.engine.send({
        '@type': 'sendMessage',
        'chat_id': _thread._chat,
        'topic_id': {
          '@type': 'messageTopicThread',
          'message_thread_id': _thread._root,
        },
        'reply_to': {
          '@type': 'inputMessageReplyToMessage',
          'message_id': _thread._root,
        },
        'options': {
          ...client._sendOptions(false, null),
          'allow_paid_broadcast': false,
          'paid_message_star_count': 0,
        },
        'input_message_content': {
          '@type': 'inputMessageText',
          'text': {'@type': 'formattedText', 'text': text},
        },
      });
      var result = _matches(response)
          ? TelegramDelivery.check(_thread._chat, response)
          : TelegramDelivery.invalid;
      if (result == TelegramDelivery.pending) {
        _pending = tdDecimalInt(response['id']);
        result =
            _early[_pending] ??
            await _result.future.timeout(
              const Duration(seconds: 20),
              onTimeout: () => TelegramDelivery.pending,
            );
      }
      _thread._uncertain =
          result == TelegramDelivery.invalid ||
          result == TelegramDelivery.pending;
      return result;
    } catch (_) {
      _thread._uncertain = submitted;
      return submitted ? TelegramDelivery.invalid : TelegramDelivery.failed;
    } finally {
      _thread._submitting = null;
      _early.clear();
    }
  }
}
