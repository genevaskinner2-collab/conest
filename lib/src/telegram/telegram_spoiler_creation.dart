part of 'telegram_client.dart';

/// The ordinary composer and draft contain no copy of hidden sections.
/// A filter may reject this message, but a rewrite could change the hidden
/// boundaries or make text visible, so it requires a new composition.
final class TelegramSpoilerReview extends _TelegramSinglePost {
  TelegramSpoilerReview._(
    super.client,
    super.chat,
    super.login,
    super.name,
    this._spoilers,
  );
  final TelegramSpoilers _spoilers;
  String get preview => _spoilers.masked;

  static bool available(TelegramClient client, TgChat chat) =>
      _TelegramPostReview.supports(client, chat);

  static TelegramSpoilerReview? prepare(
    TelegramClient client,
    TgChat chat,
    List<String> sections,
  ) {
    final login = client.bridgeLogin;
    final name = client.ownNameRevision;
    if (login == null ||
        name == null ||
        client.selfName.trim().isEmpty ||
        !identical(client.chats[chat.id], chat) ||
        !available(client, chat)) {
      return null;
    }
    final spoilers = TelegramSpoilers.compose(sections);
    if (spoilers == null ||
        client.mods.outgoing(spoilers.original) != spoilers.original) {
      return null;
    }
    return TelegramSpoilerReview._(client, chat, login, name, spoilers);
  }

  @override
  bool get _available => available(_client, _chat);
  @override
  TgContentKind get _kind => TgContentKind.text;
  @override
  bool get _rulesMatch =>
      _client.mods.outgoing(_spoilers.original) == _spoilers.original;

  @override
  Map<String, Object?> get _content => {
    '@type': 'inputMessageText',
    'text': _spoilers.formatted,
    'link_preview_options': TelegramSpoilers.noPreview,
    'clear_draft': false,
  };

  @override
  bool _matches(Map response) {
    final body = response['content'];
    if (!_sender(response['sender_id']) ||
        response['scheduling_state'] != null ||
        body is! Map ||
        body['@type'] != 'messageText' ||
        body['link_preview'] != null) {
      return false;
    }
    final text = body['text'];
    return text is Map &&
        text['@type'] == 'formattedText' &&
        text['text'] == _spoilers.original &&
        _spoilers.matchesEntities(text['entities']);
  }
}
