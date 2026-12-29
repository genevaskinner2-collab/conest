part of 'telegram_client.dart';

/// The surrounding messages for one local result or reply, separate from
/// the live read cursor. Going back retains the original query and page.
final class TelegramMessageContext {
  TelegramMessageContext._(this.history, this._source, this._reply) {
    history._context = this;
    if (_reply) client.addListener(_checkSource);
  }

  final TelegramEarlierHistory history;
  final TgMessage _source;
  final bool _reply;
  TelegramClient get client => history.client;
  TgChat get chat => history.chat;
  VoidCallback? onRetired;
  List<TgMessage> _rows = const [];
  int _focus = 0;
  bool _before = true;
  bool _after = true;
  List<TgMessage> get rows => current ? _rows : const [];
  int get focus => _focus;
  bool get older => _before && _rows.length > _focus + 1;
  bool get newer => _after && _focus > 0;

  static bool _supported(TgChat chat) => switch (chat.kind) {
    TgChatKind.private || TgChatKind.saved || TgChatKind.group => true,
    TgChatKind.channel => chat.channelMember,
    TgChatKind.secret || TgChatKind.other => false,
  };

  static bool available(TgChat chat, TgMessage row) =>
      _supported(chat) &&
      row.chatId == chat.id &&
      row.id > 0 &&
      row.id <= TelegramPolicy.maxUser &&
      !row.scheduled &&
      !row.selfDestruct &&
      row.sendState == TgSendState.sent &&
      !row.content.secret &&
      row.content.kind != TgContentKind.deleted;

  static TelegramMessageContext? fromPage(
    TelegramEarlierHistory history,
    TgMessage source,
  ) {
    if (!history.current ||
        history.comments ||
        history._busy ||
        history._context != null ||
        !available(history.chat, source) ||
        !history._page.contains(source) ||
        history.client.mods.hidden(source)) {
      return null;
    }
    return TelegramMessageContext._(history, source, false);
  }

  static TelegramMessageContext? fromReply(
    TelegramClient client,
    TgChat chat,
    TgMessage source,
  ) {
    final id = source.replyToId;
    if (client._earlier != null ||
        client.bridgeLogin == null ||
        !available(chat, source) ||
        !identical(client.chats[chat.id], chat) ||
        id == null ||
        id <= 0 ||
        id >= source.id ||
        !client.hasCurrentTarget(source)) {
      return null;
    }
    final history = client._earlier = TelegramEarlierHistory._(
      client,
      chat,
      source.id,
    );
    return TelegramMessageContext._(history, source, true);
  }

  bool get current =>
      identical(history._context, this) &&
      history.current &&
      _supported(chat) &&
      (!_reply || client.hasCurrentTarget(_source));

  void _checkSource() {
    if (!current) close();
  }

  void close() {
    if (!identical(history._context, this)) return;
    history._context = null;
    if (_reply) {
      client.removeListener(_checkSource);
      history.close();
    }
    _rows = const [];
    final notify = onRetired;
    onRetired = null;
    notify?.call();
  }

  /// Page out from a visible edge, requiring TDLib to return the same
  /// edge row. The previous window survives an invalid or repeated reply.
  Future<bool> load({
    required bool Function() stillCurrent,
    bool? towardsOlder,
  }) async {
    bool active() => current && stillCurrent();
    if (!active() || client._earlierPending || history._busy) return false;
    final expected = switch (towardsOlder) {
      true when older => _rows.last,
      false when newer => _rows.first,
      null when !_reply => _source,
      _ => null,
    };
    if (expected == null && (towardsOlder != null || !_reply)) return false;
    final anchor = expected?.id ?? _source.replyToId!;
    client._earlierPending = true;
    try {
      final result = await client.engine.send({
        '@type': 'getChatHistory',
        'chat_id': chat.id,
        'from_message_id': anchor,
        'offset': -15,
        'limit': 31,
        'only_local': false,
      });
      if (!active()) return false;
      final raw = result['messages'];
      if (result['@type'] != 'messages' || raw is! List || raw.length > 31) {
        return false;
      }
      final items = <TgMessage>[];
      final keys = <(int, int, int)>[];
      for (final item in raw) {
        final row = client._historyRow(item, chat.id);
        if (row == null) return false;
        items.add(row);
        keys.add((
          row.chatId,
          row.id,
          (client.mods.hidden(row) ? 1 : 0) |
              (row.selfDestruct || row.content.secret ? 2 : 0) |
              (row.sendState != TgSendState.sent ||
                      row.content.kind == TgContentKind.deleted
                  ? 4
                  : 0),
        ));
      }
      final plan = TelegramPolicy.context(chat.id, anchor, keys);
      if (plan == null || !active()) return false;
      final target = items[plan.at];
      if (expected != null &&
          (expected.senderId != target.senderId ||
              expected.outgoing != target.outgoing ||
              expected.editedAt != target.editedAt ||
              expected.date != target.date ||
              expected.content.kind != target.content.kind ||
              expected.content.text != target.content.text)) {
        return false;
      }
      final next = <TgMessage>[
        for (final (i, row) in items.indexed)
          if (plan.visible & (1 << i) != 0) row,
      ];
      if (towardsOlder == true && next.last.id == anchor) {
        _before = false;
      } else if (towardsOlder == false && next.first.id == anchor) {
        _after = false;
      } else {
        _before = true;
        _after = true;
        _focus = next.indexOf(target);
        _rows = List.unmodifiable(next);
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      client._earlierPending = false;
    }
  }
}
