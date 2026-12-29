part of 'telegram_client.dart';

typedef TelegramAlbumPhoto = ({
  TelegramUploadInput upload,
  int width,
  int height,
});

Map<String, Object?> _photoInput(
  Map<String, Object?> source,
  int width,
  int height,
) => {
  '@type': 'inputMessagePhoto',
  'photo': {
    '@type': 'inputPhoto',
    'photo': source,
    'width': width,
    'height': height,
    'added_sticker_file_ids': const <int>[],
  },
  'show_caption_above_media': false,
  'has_spoiler': false,
};

/// An independent album does not consume any text, captions or reply drafts.
final class TelegramAlbumReview extends _TelegramPostReview {
  TelegramAlbumReview._(
    super.client,
    super.chat,
    super.login,
    super.name,
    this._photos,
  );
  final List<TelegramAlbumPhoto> _photos;
  List<String> get names => [for (final photo in _photos) photo.upload.name];

  static bool available(TelegramClient client, TgChat chat) =>
      _TelegramPostReview.supports(client, chat) &&
      chat.permits(TgContentKind.photo);

  static TelegramAlbumReview? prepare(
    TelegramClient client,
    TgChat chat,
    List<TelegramAlbumPhoto> photos,
  ) {
    final login = client.bridgeLogin;
    final name = client.ownNameRevision;
    if (login == null ||
        name == null ||
        client.selfName.trim().isEmpty ||
        !identical(client.chats[chat.id], chat) ||
        !available(client, chat) ||
        photos.length < 2 ||
        photos.length > 10 ||
        photos.map((photo) => photo.upload.path).toSet().length !=
            photos.length) {
      return null;
    }
    final item = TelegramAlbumReview._(
      client,
      chat,
      login,
      name,
      List.unmodifiable(photos),
    );
    return item._rulesMatch ? item : null;
  }

  @override
  bool get _available => available(_client, _chat);
  @override
  TgContentKind get _kind => TgContentKind.photo;
  @override
  bool get _rulesMatch =>
      TelegramPhotoAlbum.check([
        for (final photo in _photos)
          (photo.upload.snapshot.size, photo.width, photo.height, 0, 0, 0),
      ], response: false) ==
      TelegramDelivery.pending;

  TelegramDelivery _result(Map<String, dynamic> response) {
    final messages = response['messages'];
    // total_count is approximate. Every actual slot must be present.
    if (response['@type'] != 'messages' ||
        messages is! List ||
        messages.length != _photos.length) {
      return TelegramDelivery.invalid;
    }
    final slots = <TelegramPhotoSlot>[];
    for (final (i, row) in messages.indexed) {
      if (row is! Map ||
          !_sender(row['sender_id']) ||
          row['scheduling_state'] != null ||
          row['content'] is! Map ||
          row['content']['@type'] != 'messagePhoto') {
        return TelegramDelivery.invalid;
      }
      final photo = _photos[i];
      slots.add((
        photo.upload.snapshot.size,
        photo.width,
        photo.height,
        tdDecimalInt(row['id']) ?? 0,
        tdDecimalInt(row['media_album_id']) ?? 0,
        TelegramDelivery.check(_chat.id, row).index,
      ));
    }
    return TelegramPhotoAlbum.check(slots, response: true);
  }

  @override
  Future<TelegramDelivery> _dispatch(bool Function() active) async {
    var submitted = false;
    try {
      final status = await _client._uploads.album(
        files: [for (final photo in _photos) photo.upload],
        chatId: _chat.id,
        current: active,
        submit: (sources) async {
          if (!active()) return TelegramDelivery.failed;
          submitted = true;
          final result = await _client.engine.send({
            '@type': 'sendMessageAlbum',
            'chat_id': _chat.id,
            'options': _options,
            'input_message_contents': [
              for (final (i, photo) in _photos.indexed)
                {
                  ..._photoInput(sources[i], photo.width, photo.height),
                  'caption': {'@type': 'formattedText', 'text': ''},
                },
            ],
          });
          return active() ? _result(result) : TelegramDelivery.invalid;
        },
      );
      return active() ? status : TelegramDelivery.invalid;
    } catch (_) {
      // A partial response, stopped generation, or transport failure after
      // dispatch cannot safely be retried as a second album.
      return submitted ? TelegramDelivery.invalid : TelegramDelivery.failed;
    }
  }
}
