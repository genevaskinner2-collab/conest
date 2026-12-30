part of 'telegram_client.dart';

typedef TelegramAlbumPhoto = ({
  TelegramUploadInput upload,
  int width,
  int height,
});

final class TelegramAlbumCaptionTooLong implements Exception {
  const TelegramAlbumCaptionTooLong(this.length, this.limit);
  final int length;
  final int limit;
}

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

/// The album has its own caption. The chat's composer is never imported or
/// consumed by reviewing or sending an album.
final class TelegramAlbumReview extends _TelegramPostReview {
  TelegramAlbumReview._(
    super.client,
    super.chat,
    super.login,
    super.name,
    this._photos,
    this._input,
    this.caption,
  );
  final List<TelegramAlbumPhoto> _photos;
  final String _input;
  final String caption;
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
      '',
      '',
    );
    return item._rulesMatch ? item : null;
  }

  /// Only a deliberate review may replace the displayed caption. Keep the
  /// original editable while TDLib checks the current account's limit.
  Future<TelegramAlbumReview?> reviewCaption(
    String draft, {
    required bool Function() stillCurrent,
  }) async {
    bool active() => !_used && current && stillCurrent();
    if (!active() || draft.length > 4096) return null;
    final input = draft.trim();
    final outgoing = _client.filteredEditOrCaption(_chat, input);
    if (outgoing.isNotEmpty) {
      final option = await _client.engine.send({
        '@type': 'getOption',
        'name': 'message_caption_length_max',
      });
      final limit = tdDecimalInt(option['value']);
      if (!active() ||
          option['@type'] != 'optionValueInteger' ||
          limit == null ||
          limit <= 0) {
        return null;
      }
      final length = outgoing.runes.length;
      if (length > limit) throw TelegramAlbumCaptionTooLong(length, limit);
      if (_client.filteredEditOrCaption(_chat, input) != outgoing) {
        throw TelegramFilterBlocked();
      }
    }
    if (!active()) return null;
    _used = true;
    return TelegramAlbumReview._(
      _client,
      _chat,
      _login,
      _name,
      _photos,
      input,
      outgoing,
    );
  }

  bool get _captionCurrent {
    try {
      return _client.filteredEditOrCaption(_chat, _input) == caption;
    } on TelegramFilterBlocked {
      return false;
    }
  }

  @override
  bool get _available => available(_client, _chat);
  @override
  TgContentKind get _kind => TgContentKind.photo;
  @override
  bool get _rulesMatch =>
      _captionCurrent &&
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
      if (caption.isNotEmpty) {
        final value = row['content']['caption'];
        if (value is! Map ||
            value['@type'] != 'formattedText' ||
            value['text'] != (i == 0 ? caption : '')) {
          return TelegramDelivery.invalid;
        }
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
          // Staging the file handles can yield after the permission check.
          if (!active() || !_captionCurrent) return TelegramDelivery.failed;
          submitted = true;
          final result = await _client.engine.send({
            '@type': 'sendMessageAlbum',
            'chat_id': _chat.id,
            'options': _options,
            'input_message_contents': [
              for (final (i, photo) in _photos.indexed)
                {
                  ..._photoInput(sources[i], photo.width, photo.height),
                  'caption': {
                    '@type': 'formattedText',
                    'text': i == 0 ? caption : '',
                  },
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
