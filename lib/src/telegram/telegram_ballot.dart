part of 'telegram_client.dart';

/// One locally reviewed Telegram poll. A poll can also be forwarded into
/// other chats, so concurrent votes are guarded by login and poll ID.
final class TelegramBallot {
  TelegramBallot._(
    this.client,
    this.chat,
    this._login,
    this._source,
    this._poll,
  ) : _title = chat.title;

  final TelegramClient client;
  final TgChat chat;
  final TelegramBridgeLogin _login;
  final TgMessage _source;
  final String _title;
  final TelegramPoll _poll;
  bool _submitted = false;

  static TelegramBallot? open(
    TelegramClient client,
    TgChat chat,
    TgMessage row,
  ) {
    final login = client.bridgeLogin;
    final poll = row.content.poll;
    if (login == null ||
        poll == null ||
        row.id <= 0 ||
        row.chatId != chat.id ||
        chat.kind == TgChatKind.secret ||
        chat.kind == TgChatKind.other ||
        !client.hasCurrentTarget(row)) {
      return null;
    }
    final ballot = TelegramBallot._(client, chat, login, row, poll);
    return ballot.current == null ? null : ballot;
  }

  TelegramPoll? _matching(TgMessage? row) {
    final poll = row?.content.poll;
    if (row == null ||
        poll == null ||
        row.chatId != chat.id ||
        row.id != _source.id ||
        row.senderId != _source.senderId ||
        row.outgoing != _source.outgoing ||
        row.editedAt != _source.editedAt ||
        row.selfDestruct ||
        row.scheduled ||
        row.sendState != TgSendState.sent ||
        !_poll.sameBallot(poll)) {
      return null;
    }
    return poll;
  }

  TelegramPoll? get current {
    if (!identical(_login, client.bridgeLogin) ||
        !identical(client.chats[chat.id], chat) ||
        chat.title != _title) {
      return null;
    }
    return _matching(client.visibleMessage(chat.id, _source.id));
  }

  Future<TelegramDelivery> submit(
    int index, {
    required bool Function() stillCurrent,
  }) async {
    bool active() => stillCurrent() && current?.answerable == true;
    final vote = (_login, _poll.id);
    final target = (_login, chat.id, _source.id);
    if (_submitted ||
        !_poll.answerable ||
        !_poll.options.any((item) => item.index == index) ||
        !active() ||
        client._changing.contains(target) ||
        !client._answering.add(vote)) {
      return TelegramDelivery.failed;
    }
    client._changing.add(target);
    try {
      final raw = await client.engine.send({
        '@type': 'getMessage',
        'chat_id': chat.id,
        'message_id': _source.id,
      });
      if (!active() ||
          raw['@type'] != 'message' ||
          raw['is_outgoing'] != _source.outgoing ||
          _matching(TgMessage.parse(raw))?.answerable != true) {
        return TelegramDelivery.failed;
      }
      // Once dispatched, a timeout is ambiguous. Never automatically retry.
      _submitted = true;
      final response = await client.engine.send({
        '@type': 'setPollAnswer',
        'chat_id': chat.id,
        'message_id': _source.id,
        'option_ids': [index],
      });
      return response['@type'] == 'ok' && identical(client.bridgeLogin, _login)
          ? TelegramDelivery.sent
          : TelegramDelivery.pending;
    } catch (error) {
      if (error is TdError && const {400, 403, 429}.contains(error.code)) {
        _submitted = false;
        return TelegramDelivery.failed;
      }
      return _submitted ? TelegramDelivery.pending : TelegramDelivery.failed;
    } finally {
      client._changing.remove(target);
      client._answering.remove(vote);
    }
  }
}
