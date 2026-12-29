part of 'telegram_client.dart';

/// Retry one server-held failed message by identity. No rebuilding from
/// displayed text, uploading a substitute file or changing the reply.
extension TelegramRetry on TelegramClient {
  Future<bool> retryFailed(
    TgMessage message, {
    required bool Function() stillCurrent,
  }) async {
    final login = bridgeLogin;
    final id = message.chatId;
    final chat = chats[id];
    if (login == null ||
        chat == null ||
        !message.outgoing ||
        message.scheduled ||
        message.id <= 0 ||
        message.sendState != TgSendState.failed ||
        message.content.kind == TgContentKind.deleted ||
        message.content.kind == TgContentKind.other) {
      return false;
    }
    final key = (login, id, message.id);
    bool active() =>
        stillCurrent() &&
        identical(bridgeLogin, login) &&
        identical(chats[id], chat) &&
        chat.permits(message.content.kind) &&
        hasCurrentTarget(message) &&
        visibleMessage(id, message.id)?.sendState == TgSendState.failed;
    if (!active() || !_retrying.add(key)) return false;
    try {
      final draft = draftOf(id);
      // A newer revision, even with identical text, remains in the composer.
      final recovered = draft?._failedId == message.id ? draft : null;
      if (recovered?.submitting == true) return false;
      final result = await engine.send({
        '@type': 'getMessage',
        'chat_id': id,
        'message_id': message.id,
      });
      if (!active() || !_matchesRetry(message, result)) return false;
      return await _sendMessage(id, recovered, {
        '@type': 'resendMessages',
        'chat_id': id,
        'message_ids': [message.id],
        'paid_message_star_count': 0,
      });
    } finally {
      _retrying.remove(key);
    }
  }

  static bool _matchesRetry(TgMessage shown, Map<String, dynamic> result) {
    if (result['@type'] != 'message' ||
        tdDecimalInt(result['id']) != shown.id ||
        tdDecimalInt(result['chat_id']) != shown.chatId) {
      return false;
    }
    final state = result['sending_state'];
    if (state is! Map ||
        state['@type'] != 'messageSendingStateFailed' ||
        state['can_retry'] != true ||
        state['need_another_sender'] != false ||
        state['need_another_reply_quote'] != false ||
        state['need_drop_reply'] != false ||
        tdDecimalInt(state['required_paid_message_star_count']) != 0 ||
        state['retry_after'] != 0) {
      return false;
    }
    final row = TgMessage.parse(result);
    return row != null &&
        row.outgoing &&
        !row.scheduled &&
        row.senderId == shown.senderId &&
        row.date == shown.date &&
        row.editedAt == shown.editedAt &&
        row.replyToId == shown.replyToId &&
        row.content.kind == shown.content.kind &&
        row.content.text == shown.content.text &&
        row.content.file?.id == shown.content.file?.id;
  }
}
