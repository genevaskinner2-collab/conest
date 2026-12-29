import 'telegram_client.dart';
import 'telegram_dialogs.dart';
import 'telegram_models.dart';

/// Frozen label and target shown by the confirmation dialog. Replacing a
/// chat, moving to another account, or renaming the target retires the choice.
final class TelegramDestination {
  TelegramDestination._(this._owner, TgChat? chat)
    : _chat = chat,
      title = chat?.title ?? '';

  final TelegramForward _owner;
  final TgChat? _chat;
  final String title;
  int? get id => _chat?.id;
  TgChatKind get kind => _chat?.kind ?? TgChatKind.saved;
  bool get current {
    final chat = _chat;
    return _owner.current &&
        (chat == null ||
            (identical(_owner.client.chats[chat.id], chat) &&
                chat.title == title &&
                chat.orders.values.any((order) => order > 0) &&
                chat.canPost));
  }
}

enum TelegramForwardState { stale, denied, queued, sent }

/// One explicit native Telegram forward. TDLib retains protected content,
/// attachment identity, attribution and the distinction between local queue
/// admission and a confirmed send. No fallback copies or downloads.
final class TelegramForward {
  TelegramForward._(this.client, this.source, this._login, this._origin);

  final TelegramClient client;
  final TgMessage source;
  final TelegramBridgeLogin _login;
  final TgChat _origin;
  bool _submitted = false;

  static TelegramForward? prepare(TelegramClient client, TgMessage source) {
    final login = client.bridgeLogin;
    final origin = client.chats[source.chatId];
    if (login == null ||
        origin == null ||
        origin.kind == TgChatKind.secret ||
        origin.kind == TgChatKind.other ||
        source.id <= 0 ||
        source.sendState != TgSendState.sent ||
        source.scheduled ||
        source.content.kind == TgContentKind.deleted ||
        !client.hasCurrentTarget(source)) {
      return null;
    }
    return TelegramForward._(client, source, login, origin);
  }

  bool get current =>
      identical(client.bridgeLogin, _login) &&
      identical(client.chats[source.chatId], _origin) &&
      client.hasCurrentTarget(source);

  List<TelegramDestination> destinations() {
    if (!current || _submitted) return const [];
    return [
      if (_origin.kind != TgChatKind.saved) TelegramDestination._(this, null),
      for (final chat in TelegramDialogs.targets(
        client.chats.values,
        source.chatId,
      ))
        TelegramDestination._(this, chat),
    ];
  }

  Future<TelegramForwardState> send(
    TelegramDestination choice, {
    required bool Function() stillCurrent,
  }) async {
    bool active() =>
        choice.current && identical(choice._owner, this) && stillCurrent();
    if (_submitted || !active()) return TelegramForwardState.stale;
    _submitted = true;
    final properties = await client.engine.send({
      '@type': 'getMessageProperties',
      'chat_id': source.chatId,
      'message_id': source.id,
    });
    if (!active()) return TelegramForwardState.stale;
    if (properties['@type'] != 'messageProperties' ||
        properties['can_be_forwarded'] != true) {
      return TelegramForwardState.denied;
    }
    var target = choice._chat;
    if (target == null) {
      final lookup = TelegramDirectory(client);
      try {
        target = await lookup.select(null, stillCurrent: active);
      } finally {
        lookup.close();
      }
      if (target?.kind != TgChatKind.saved ||
          target?.userId != client.selfUserId) {
        return TelegramForwardState.stale;
      }
    }
    if (target == null ||
        !active() ||
        !target.canPost ||
        !identical(client.chats[target.id], target) ||
        target.id == source.chatId) {
      return TelegramForwardState.stale;
    }
    final result = await client.engine.send({
      '@type': 'forwardMessages',
      'chat_id': target.id,
      'from_chat_id': source.chatId,
      'message_ids': [source.id],
      'options': {'@type': 'messageSendOptions'},
      'send_copy': false,
      'remove_caption': false,
    });
    if (!identical(client.bridgeLogin, _login) || !stillCurrent()) {
      return TelegramForwardState.stale;
    }
    final rows = result['messages'];
    final row = rows is List ? rows.singleOrNull : null;
    if (result['@type'] != 'messages' ||
        row is! Map ||
        row['@type'] != 'message' ||
        tdDecimalInt(row['chat_id']) != target.id ||
        (tdDecimalInt(row['id']) ?? 0) <= 0 ||
        row['is_outgoing'] != true) {
      return TelegramForwardState.denied;
    }
    final state = row['sending_state'];
    if (state == null) return TelegramForwardState.sent;
    return state is Map && state['@type'] == 'messageSendingStatePending'
        ? TelegramForwardState.queued
        : TelegramForwardState.denied;
  }
}
