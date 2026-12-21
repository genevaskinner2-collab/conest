import 'dart:convert';
import 'dart:typed_data';

import '../../telegram/telegram_bot_api.dart';

typedef TelegramPieceId = ({int botId, int chatId, String binding});
typedef TelegramPost = ({TelegramPieceId piece, int messageId});

/// Bind each operation to one attempt. Confirmation must atomically replace
/// only its own pending entry and return false if the reservation changed.
/// Reconcile displaced sends separately without granting cleanup rights.
typedef TelegramPieceReservation = ({
  bool Function() current,
  void Function() rollback,
  bool Function(int messageId) confirm,
});

/// Trusted local state only. Persist confirmed sends per signed piece, never
/// reconstruct ownership from inbound updates or a peer's message ID.
abstract interface class TelegramPieceJournal {
  /// Atomically reserve before dispatch. Refuse pending, confirmed or
  /// completed pieces. Pending state must survive restart until reconciled
  /// and never grants deletion rights. Only record a matching reply.
  /// Rollback may release only this attempt's unsent reservation.
  TelegramPieceReservation? reserve(TelegramPieceId piece);

  TelegramPost? owned(TelegramPieceId piece);
  void forget(TelegramPost post);
  bool authenticatedCompletion(TelegramPieceId piece);
}

/// Disabled until the scheduler supplies a paced, account-pinned Bot API
/// and checks live transfer authority. One attempt per sealed frame.
/// Reconcile uncertain sends before constructing a new attempt.
final class TelegramPiece {
  TelegramPiece(this._api, this._journal, this._piece, this._allowed);

  final TelegramBotApi _api;
  final TelegramPieceJournal _journal;
  final TelegramPieceId _piece;
  final bool Function() _allowed;
  bool _submitted = false;
  bool _busy = false;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  bool get _active =>
      !_cancelled &&
      _piece.botId > 0 &&
      _piece.chatId != 0 &&
      _piece.binding.isNotEmpty &&
      _allowed() &&
      !_cancelled;

  // TelegramCarrierChannel accepts (2800 + 16) * 4 ~/ 3 + 8 characters.
  // Only complete base64 quartets fit, including the frame header.
  static const _maxFrameBytes = 3762 ~/ 4 * 3;

  /// A late successful send still needs an ownership record.
  Future<bool> send(Uint8List frame) async {
    if (_busy || _submitted || frame.isEmpty || frame.length > _maxFrameBytes) {
      return false;
    }
    // Guard both operations before the first permission or journal callback.
    _busy = true;
    try {
      if (!_active ||
          _journal.owned(_piece) != null ||
          _journal.authenticatedCompletion(_piece) ||
          _cancelled) {
        return false;
      }
      _submitted = true;
      final text = base64.encode(frame);
      final reservation = _journal.reserve(_piece);
      if (reservation == null) return false;
      var authorized = false;
      try {
        // Authorization may refresh completion after reservation.
        if (!_active ||
            _journal.authenticatedCompletion(_piece) ||
            !reservation.current() ||
            _cancelled) {
          return false;
        }
        authorized = true;
      } finally {
        if (!authorized) reservation.rollback();
      }

      // Once dispatched, keep ambiguous outcomes pending for reconciliation.
      final result = await _api.call('sendMessage', {
        'chat_id': _piece.chatId,
        'text': text,
        'disable_notification': true,
        'protect_content': true,
      });
      if (result
          case {
            'message_id': int id,
            'chat': {'id': int chat},
            'from': {'id': int bot, 'is_bot': true},
            'text': String echoed,
          }
          when id > 0 &&
              chat == _piece.chatId &&
              bot == _piece.botId &&
              echoed == text) {
        // Cancellation alone still permits recording a matching late reply.
        return reservation.confirm(id) && _active;
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  /// Cleanup is a separate paced operation. Preserve the journal on errors
  /// so a restart never guesses whether the server removed the message.
  Future<bool> cleanup() async {
    if (_busy) return false;
    // Permission and journal callbacks can reenter cleanup or cancel it.
    _busy = true;
    try {
      if (!_active || !_journal.authenticatedCompletion(_piece)) return false;
      final post = _journal.owned(_piece);
      if (post == null || post.piece != _piece || post.messageId <= 0) {
        return false;
      }
      // Permission callbacks can replace the post or revoke completion.
      // Never retarget this attempt to a newer message.
      if (!_active ||
          _journal.owned(_piece) != post ||
          !_journal.authenticatedCompletion(_piece) ||
          _cancelled) {
        return false;
      }
      final deleted = await _api.call('deleteMessage', {
        'chat_id': _piece.chatId,
        'message_id': post.messageId,
      });
      if (deleted != true) return false;
      if (_journal.owned(_piece) == post) _journal.forget(post);
      return true;
    } finally {
      _busy = false;
    }
  }
}
