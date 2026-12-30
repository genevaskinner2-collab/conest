part of 'telegram_client.dart';

/// Retry one server-held failed message by identity. No rebuilding from
/// displayed text, uploading a substitute file or changing the reply.
extension TelegramRetry on TelegramClient {
  bool canDiscardFailed(TgMessage message) {
    final login = bridgeLogin;
    final chat = chats[message.chatId];
    if (login == null ||
        chat == null ||
        message.senderIsChat ||
        message.senderId != login._actor ||
        !chat.supportsDiscard(message)) {
      return false;
    }
    final current = visibleMessage(chat.id, message.id);
    final draft = _drafts[chat.id];
    return current != null &&
        !current.senderIsChat &&
        chat.supportsDiscard(current) &&
        hasCurrentTarget(message) &&
        !(draft != null && draft._failedId == message.id && draft.submitting);
  }

  /// Remove only the reviewed failed attempt. TDLib owns the final update.
  Future<void> discardFailed(
    TgMessage message, {
    required bool Function() stillCurrent,
  }) async {
    if (!canDiscardFailed(message)) {
      throw StateError('Telegram message changed.');
    }
    await _changeRemote(
      chats[message.chatId]!,
      message,
      change: _MessageChange.discard,
      current: () => canDiscardFailed(message) && stillCurrent(),
      submit: () => _deleteMessage(message, forEveryone: false),
    );
  }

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
    if (!active() || !_changing.add(key)) return false;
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
      if (!active() || !TelegramRetryPolicy.matches(message, result)) {
        return false;
      }
      return await _sendMessage(id, recovered, {
        '@type': 'resendMessages',
        'chat_id': id,
        'message_ids': [message.id],
        'paid_message_star_count': 0,
      });
    } finally {
      _changing.remove(key);
    }
  }
}
