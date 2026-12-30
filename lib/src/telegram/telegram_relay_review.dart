part of 'telegram_service.dart';

/// One review of pre-binding preferences. Present only current Telegram
/// chats that can be exported. Nothing is selected on the user's behalf.
final class TelegramRelayReview {
  TelegramRelayReview._(
    this._service,
    this._client,
    this._login,
    this._settings,
  ) : _chats = {
        for (final chat
            in _settings.chats.map((id) => _client.chats[id]).nonNulls)
          if (_eligible(chat)) chat: chat.title,
      };

  final TelegramService _service;
  final TelegramClient _client;
  final TelegramBridgeLogin _login;
  final TelegramBridgeSettings _settings;
  final Map<TgChat, String> _chats;
  bool _cancelled = false;

  static bool _eligible(TgChat chat) =>
      chat.id != 0 &&
      chat.id > -(1 << 53) &&
      chat.id < 1 << 53 &&
      chat.kind != TgChatKind.saved &&
      chat.supportsExport &&
      chat.orders.isNotEmpty &&
      chat.title.trim().isNotEmpty;

  bool get savedMessages => _settings.savedMessages;
  Iterable<TgChat> get chats => _chats.keys;

  bool get current =>
      !_cancelled &&
      identical(_settings, _service._pendingReview) &&
      _service._currentLogin(_client, _login) &&
      _service.bridgeAvailable &&
      _chats.entries.every((entry) {
        final chat = entry.key;
        return identical(_client.chats[chat.id], chat) &&
            _eligible(chat) &&
            chat.title == entry.value;
      });

  void cancel() => _cancelled = true;

  Future<bool> save({
    required bool saved,
    required Set<TgChat> selected,
  }) async {
    if (!current ||
        saved && !savedMessages ||
        !selected.every(_chats.containsKey)) {
      return false;
    }
    return _service._confirmRelay(
      this,
      TelegramBridgeSettings(
        savedMessages: saved,
        chats: {for (final chat in selected) chat.id},
      ),
    );
  }
}
