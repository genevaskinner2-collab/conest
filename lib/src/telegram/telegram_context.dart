part of 'telegram_client.dart';

/// Surrounding messages for a result, reply or inbox marker, separate from
/// the live read cursor. Going back retains the original query and page.
final class TelegramMessageContext {
  TelegramMessageContext._(
    this.history,
    this._source,
    this._standalone, {
    int? marker,
    (int, int, int)? day,
  }) : _marker = marker,
       _day = day,
       _login = history.client.bridgeLogin! {
    history._context = this;
    if (_standalone) client.addListener(_checkSource);
  }

  final TelegramEarlierHistory history;
  // A page lends this view its history. A reply or inbox marker owns it.
  final bool _standalone;
  final TelegramBridgeLogin _login;
  final TgMessage? _source;
  final int? _marker;
  final (int, int, int)? _day;
  bool _missingDate = false;
  bool get missingDate => current && _missingDate;
  bool get _inbox => _marker != null;
  TelegramClient get client => history.client;
  TgChat get chat => history.chat;
  VoidCallback? onRetired;
  late final media = TelegramHistoryMedia._(this);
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

  static bool canJumpToDate(TgChat chat) =>
      _supported(chat) &&
      chat.id != 0 &&
      chat.id >= -TelegramPolicy.maxUser &&
      chat.id <= TelegramPolicy.maxUser;

  /// Resolve the last message from the chosen local day. Keep a fixed
  /// cutoff across retries and never load a nearby day in its place.
  static TelegramMessageContext? fromDate(
    TelegramClient client,
    TgChat chat,
    DateTime selected,
  ) {
    if (client._earlier != null ||
        client.bridgeLogin == null ||
        !identical(client.chats[chat.id], chat) ||
        !canJumpToDate(chat)) {
      return null;
    }
    final day = selected.toLocal();
    final start = DateTime(day.year, day.month, day.day);
    final next = DateTime(day.year, day.month, day.day + 1);
    int seconds(DateTime time) => time.millisecondsSinceEpoch ~/ 1000;
    final from = seconds(start);
    final until = seconds(next);
    final through = TelegramPolicy.dateContext(
      from,
      until,
      seconds(DateTime.now()),
    );
    if (through <= 0) return null;
    final history = client._earlier = TelegramEarlierHistory._(
      client,
      chat,
      _latestBoundary(chat),
    );
    return TelegramMessageContext._(
      history,
      null,
      true,
      day: (from, until, through),
    );
  }

  static int _latestBoundary(TgChat chat, [int marker = 0]) {
    final latest = chat.lastMessage?.id;
    return latest != null && latest > marker && latest <= TelegramPolicy.maxUser
        ? latest + 1
        : TelegramPolicy.maxUser + 1;
  }

  static int? unreadMarker(TgChat chat) {
    final marker = chat.currentInboxMarker;
    if (!_supported(chat) ||
        chat.kind == TgChatKind.saved ||
        chat.unread <= 0 ||
        marker == null ||
        marker <= 0 ||
        marker > TelegramPolicy.maxUser) {
      return null;
    }
    return marker;
  }

  /// An explicit read-only jump. It may be arbitrarily far outside the
  /// opening pages. Never extend the live read window with marker history.
  static TelegramMessageContext? fromUnread(
    TelegramClient client,
    TgChat chat,
    int marker,
  ) {
    if (client._earlier != null ||
        client.bridgeLogin == null ||
        !identical(client.chats[chat.id], chat) ||
        unreadMarker(chat) != marker) {
      return null;
    }
    // An out-of-order delivery into this interval can move the first
    // unread message. Invalidate this lookup like any other old page.
    final boundary = _latestBoundary(chat, marker);
    final history = client._earlier = TelegramEarlierHistory._(
      client,
      chat,
      boundary,
    );
    return TelegramMessageContext._(history, null, true, marker: marker);
  }

  bool get current =>
      identical(history._context, this) &&
      identical(client.bridgeLogin, _login) &&
      history.current &&
      _supported(chat) &&
      (!_standalone ||
          _day != null ||
          (_inbox
              ? unreadMarker(chat) == _marker
              : client.hasCurrentTarget(_source!)));

  void _retireDocumentAccess() {
    if (_rows.any((row) => row.content.kind == TgContentKind.document)) {
      close();
    }
  }

  void _checkSource() {
    if (!current) close();
  }

  void close() {
    if (!identical(history._context, this)) return;
    history._context = null;
    if (_standalone) {
      client.removeListener(_checkSource);
      history.close();
    }
    _rows = const [];
    media._replace(_rows);
    media.dispose();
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
    if (!active() || client._earlierPending || history._busy || media.busy) {
      return false;
    }
    var expected = switch (towardsOlder) {
      true when older => _rows.last,
      false when newer => _rows.first,
      null when !_standalone => _source,
      _ => null,
    };
    if (expected == null && (towardsOlder != null || !_standalone)) {
      return false;
    }
    final firstUnread = _inbox && towardsOlder == null;
    client._earlierPending = true;
    try {
      final day = _day;
      if (day != null && towardsOlder == null) {
        _missingDate = false;
        final (from, until, through) = day;
        final Map<String, dynamic> answer;
        try {
          answer = await client.engine.send({
            '@type': 'getChatMessageByDate',
            'chat_id': chat.id,
            'date': through,
          });
        } on TdError catch (error) {
          if (error.code == 404 && active()) _missingDate = true;
          return false;
        }
        if (!active()) return false;
        final message = client._historyRow(answer, chat.id);
        final stamp = tdDecimalInt(answer['date']);
        if (message == null || stamp == null || stamp <= 0) return false;
        final accepted = TelegramPolicy.dateContext(
          from,
          until,
          through,
          stamp,
        );
        if (accepted == 0) _missingDate = true;
        if (accepted != through ||
            !available(chat, message) ||
            client.mods.hidden(message)) {
          return false;
        }
        expected = message;
      }
      final anchor = expected?.id ?? _source?.replyToId ?? _marker!;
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
          (firstUnread && row.outgoing ? 8 : 0) |
              (client.mods.hidden(row) ? 1 : 0) |
              (row.selfDestruct || row.content.secret ? 2 : 0) |
              (row.sendState != TgSendState.sent ||
                      row.content.kind == TgContentKind.deleted
                  ? 4
                  : 0),
        ));
      }
      final plan = TelegramPolicy.context(
        chat.id,
        anchor,
        keys,
        firstUnread: firstUnread,
      );
      if (plan == null || !active()) return false;
      final target = items[plan.at];
      if (expected != null &&
          (expected.senderId != target.senderId ||
              expected.outgoing != target.outgoing ||
              expected.editedAt != target.editedAt ||
              expected.date != target.date ||
              expected.content.kind != target.content.kind ||
              !expected.content.sameText(target.content))) {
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
        media._replace(_rows);
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      client._earlierPending = false;
    }
  }
}
