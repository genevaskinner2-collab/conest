import 'dart:convert';
import 'dart:typed_data';

import '../../discord/discord_api.dart';

typedef DiscordPieceId = ({
  String bot,
  String channel,
  String recipient,
  String binding,
});

/// Each operation is bound to the exact reservation.
/// Confirm must atomically replace only its own pending entry and return
/// false on mismatch. Reconcile displaced sends separately in the journal.
typedef DiscordPieceReservation = ({
  bool Function() current,
  void Function() rollback,
  bool Function(String message) confirm,
});

/// Trusted local state keyed by the signed piece and both bot identities.
/// Reserve atomically before posting. Uncertain sends require reconciliation
/// across restarts. Never derive ownership from incoming chat messages.
abstract interface class DiscordPieceJournal {
  /// Refuse pending, confirmed or completed pieces by returning null.
  /// The rollback may release only this attempt's unsent reservation.
  DiscordPieceReservation? reserve(DiscordPieceId piece);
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

  // Match the install preview's unsigned 64-bit IDs. Reject aliases rather
  // than normalizing them into a different journal key or DELETE target.
  static bool _validId(String id) =>
      isDiscordId(id) &&
      !id.startsWith('0') &&
      BigInt.parse(id).bitLength <= 64;

  bool get _active =>
      !_cancelled &&
      _validId(_id.bot) &&
      _validId(_id.channel) &&
      _validId(_id.recipient) &&
      _id.bot != _id.recipient &&
      _id.binding.isNotEmpty &&
      _allowed() &&
      !_cancelled;

  String get _path => '/channels/${_id.channel}/messages';

  Future<bool> send(Uint8List frame) async {
    if (_busy || frame.isEmpty || frame.length > 1500) return false;
    _busy = true;
    try {
      if (!_active) return false;
      final text = '<@${_id.recipient}> ${base64.encode(frame)}';
      if (text.length > 2000 || _journal.authenticatedCompletion(_id)) {
        return false;
      }
      final reservation = _journal.reserve(_id);
      if (reservation == null) return false;
      var authorized = false;
      try {
        // Authorization may refresh the journal after reservation.
        if (!_active ||
            _journal.authenticatedCompletion(_id) ||
            !reservation.current() ||
            _cancelled) {
          return false;
        }
        authorized = true;
      } finally {
        if (!authorized) reservation.rollback();
      }

      // Once dispatched, an error cannot prove that no post was created.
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
          when _validId(message) &&
              channel == _id.channel &&
              bot == _id.bot &&
              content == text) {
        // Cancellation alone does not invalidate a pending ownership record.
        return reservation.confirm(message) && _active;
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<bool> cleanup() async {
    if (_busy) return false;
    _busy = true;
    try {
      if (!_active || !_journal.authenticatedCompletion(_id)) return false;
      final message = _journal.owned(_id);
      if (message == null || !_validId(message) || !_active) return false;
      // Permission checks can invalidate the original journal snapshot.
      // Require the same post and current completion before dispatch.
      if (_journal.owned(_id) != message ||
          !_journal.authenticatedCompletion(_id) ||
          _cancelled) {
        return false;
      }
      // DiscordApi throws for non-2xx responses. Preserve ownership on error.
      await _api.call('DELETE', '$_path/$message');
      _journal.removed(_id, message);
      return true;
    } finally {
      _busy = false;
    }
  }
}
