import 'dart:convert';
import 'dart:typed_data';

import '../../discord/discord_api.dart';

typedef DiscordPieceId = ({
  String bot,
  String channel,
  String recipient,
  String binding,
});

/// Trusted local state keyed by the signed piece and both bot identities.
/// Reserve atomically before posting. Uncertain sends require reconciliation
/// across restarts. Never derive ownership from incoming chat messages.
abstract interface class DiscordPieceJournal {
  bool reserve(DiscordPieceId piece);
  void confirm(DiscordPieceId piece, String message);
  String? owned(DiscordPieceId piece);
  bool authenticatedCompletion(DiscordPieceId piece);

  /// Clear only the matching post and retain the completion marker.
  void removed(DiscordPieceId piece, String message);
}

/// Disabled until the scheduler supplies a paced, account-pinned API and
/// live authorization for the exact sealed frame and destination.
final class DiscordPiece {
  DiscordPiece(this._api, this._journal, this._id, this._allowed);

  final DiscordApi _api;
  final DiscordPieceJournal _journal;
  final DiscordPieceId _id;
  final bool Function() _allowed;
  bool _cancelled = false;
  bool _busy = false;

  void cancel() => _cancelled = true;

  bool get _active =>
      !_cancelled &&
      isDiscordId(_id.bot) &&
      isDiscordId(_id.channel) &&
      isDiscordId(_id.recipient) &&
      _id.bot != _id.recipient &&
      _id.binding.isNotEmpty &&
      _allowed();

  String get _path => '/channels/${_id.channel}/messages';

  Future<bool> send(Uint8List frame) async {
    if (_busy || !_active || frame.isEmpty || frame.length > 1500) return false;
    final text = '<@${_id.recipient}> ${base64.encode(frame)}';
    if (text.length > 2000 ||
        _journal.authenticatedCompletion(_id) ||
        !_journal.reserve(_id)) {
      return false;
    }
    _busy = true;
    try {
      final result = await _api.call(
        'POST',
        _path,
        body: {
          'content': text,
          'allowed_mentions': {
            'parse': <String>[],
            'users': [_id.recipient],
          },
          'flags': 4096,
        },
      );
      // Webhook posts can look like bot messages. Never record one as
      // owned, even when its author, destination and content all match.
      if (result is Map && result['webhook_id'] != null) return false;
      if (result
          case {
            'id': String message,
            'channel_id': String channel,
            'author': {'id': String bot, 'bot': true},
            'content': String content,
          }
          when isDiscordId(message) &&
              channel == _id.channel &&
              bot == _id.bot &&
              content == text) {
        // Even a late acknowledgement must remain available for cleanup.
        _journal.confirm(_id, message);
        return _active;
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<bool> cleanup() async {
    if (_busy || !_active || !_journal.authenticatedCompletion(_id)) {
      return false;
    }
    final message = _journal.owned(_id);
    if (message == null || !isDiscordId(message)) return false;
    _busy = true;
    try {
      // DiscordApi throws for non-2xx responses. Preserve ownership on error.
      await _api.call('DELETE', '$_path/$message');
      _journal.removed(_id, message);
      return true;
    } finally {
      _busy = false;
    }
  }
}
