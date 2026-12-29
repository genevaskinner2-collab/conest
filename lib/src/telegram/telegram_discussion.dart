part of 'telegram_client.dart';

/// The source is a channel post, while every displayed reply belongs to
/// a distinct supergroup. Neither its rows nor its read markers are merged
/// with the channel or a locally open group.
final class _TelegramDiscussion {
  _TelegramDiscussion(this.post);
  final TgMessage post;
  int _chat = 0;
  int _root = 0;
  bool _ready = false;
  bool _uncertain = false;
  int _group = 0;
  Object _authority = Object();
  TelegramCommentReply? _submitting;

  bool valid(TelegramClient client, TgChat channel) =>
      channel.kind == TgChatKind.channel &&
      channel.channelMember &&
      post.chatId == channel.id &&
      post.id > 0 &&
      post.id <= TelegramPolicy.maxUser &&
      !post.selfDestruct &&
      !post.scheduled &&
      post.sendState == TgSendState.sent &&
      post.replyCount >= 0 &&
      client.hasCurrentTarget(post) &&
      (client.visibleMessage(channel.id, post.id)?.replyCount ?? -1) >= 0;

  bool invalidated(TgChat channel, Map update) {
    switch (update['@type']) {
      case 'updateMessageSendSucceeded':
      case 'updateMessageSendFailed':
        _submitting?._observe(update);
      case 'updateChatTitle':
      case 'updateChatPermissions':
      case 'updateChatMessageSender':
        if (_chat != 0 && tdDecimalInt(update['chat_id']) == _chat) {
          _authority = Object();
        }
      case 'updateSupergroup':
        final data = update['supergroup'];
        if (_group != 0 && data is Map && tdDecimalInt(data['id']) == _group) {
          _authority = Object();
        }
      case 'updateSupergroupFullInfo':
        if (tdDecimalInt(update['supergroup_id']) != channel.supergroupId) {
          return false;
        }
        final group = update['supergroup_full_info'];
        return group is! Map ||
            _chat == 0 ||
            tdDecimalInt(group['linked_chat_id']) != _chat;
      case 'updateDeleteMessages':
      case 'updateMessageEdited':
      case 'updateMessageContent':
        return _chat != 0 && tdDecimalInt(update['chat_id']) == _chat;
    }
    return false;
  }

  bool _isRoot(Map item, int chat, int root) {
    final forward = item['forward_info'];
    final origin = forward is Map ? forward['origin'] : null;
    return item['@type'] == 'message' &&
        tdDecimalInt(item['id']) == root &&
        tdDecimalInt(item['chat_id']) == chat &&
        origin is Map &&
        origin['@type'] == 'messageOriginChannel' &&
        tdDecimalInt(origin['chat_id']) == post.chatId &&
        tdDecimalInt(origin['message_id']) == post.id;
  }

  bool _bind(Map info) {
    final chat = tdDecimalInt(info['chat_id']);
    final root = tdDecimalInt(info['message_thread_id']);
    final messages = info['messages'];
    if (info['@type'] != 'messageThreadInfo' ||
        chat == null ||
        chat >= 0 ||
        chat < -TelegramPolicy.maxUser ||
        chat == post.chatId ||
        root == null ||
        root <= 0 ||
        root > TelegramPolicy.maxUser ||
        messages is! List ||
        messages.isEmpty ||
        messages.length > 10 ||
        !messages.any((m) => m is Map && _isRoot(m, chat, root))) {
      return false;
    }
    _chat = chat;
    _root = root;
    return true;
  }

  int _topic(Map message, int id) {
    final topic = message['topic_id'];
    if (topic != null) {
      return topic is Map && topic['@type'] == 'messageTopicThread'
          ? tdDecimalInt(topic['message_thread_id']) ?? -1
          : -1;
    }
    if (id == _root) return 0;
    final reply = message['reply_to'];
    if (reply is! Map ||
        reply['@type'] != 'messageReplyToMessage' ||
        tdDecimalInt(reply['chat_id']) != _chat) {
      return -1;
    }
    return tdDecimalInt(reply['message_id']) ?? -1;
  }

  Future<bool> load(
    TelegramEarlierHistory page,
    bool Function() stillCurrent,
  ) async {
    bool active() => page.current && stillCurrent();
    final engine = page.client.engine;
    final source = {'chat_id': post.chatId, 'message_id': post.id};
    final allowed = await engine.send({
      '@type': 'getMessageProperties',
      ...source,
    });
    if (!active()) return false;
    if (allowed['@type'] != 'messageProperties' ||
        allowed['can_get_message_thread'] != true) {
      page.close();
      return false;
    }
    if (_chat == 0) {
      final info = await engine.send({'@type': 'getMessageThread', ...source});
      if (!active() || !_bind(info)) return false;
    }
    final answer = await engine.send({
      '@type': 'getMessageThreadHistory',
      ...source,
      'from_message_id': page._before,
      'offset': 0,
      'limit': 50,
    });
    if (!active()) return false;
    final raw = answer['messages'];
    if (answer['@type'] != 'messages' || raw is! List || raw.length > 50) {
      return false;
    }
    final rows = <TgMessage>[];
    final ids = <(int, int, int)>[];
    for (final item in raw) {
      if (item is! Map || item['sending_state'] != null) return false;
      final id = tdDecimalInt(item['id']);
      final chat = tdDecimalInt(item['chat_id']);
      if (id == null ||
          chat == null ||
          id == _root && !_isRoot(item, _chat, _root)) {
        return false;
      }
      ids.add((chat, id, _topic(item, id)));
    }
    final cursor = TelegramPolicy.discussion(_chat, _root, page._before, ids);
    if (cursor == null) return false;
    for (var index = cursor.skip ? 1 : 0; index < raw.length; index++) {
      if (ids[index].$2 == _root) break;
      final row = page.client._historyRow(raw[index], _chat);
      if (row == null || row.selfDestruct) return false;
      rows.add(row);
    }
    if (!active()) return false;
    if (rows.isNotEmpty) page._page = rows;
    _ready = true;
    page._before = cursor.next;
    page._stopped = cursor.next == 0;
    return true;
  }
}
