import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../telegram/telegram_bot_api.dart';

/// The owner authenticates the binding, recipient bot, sender and sealed
/// frame metadata together. A username alone never authenticates a peer.
typedef TelegramExpectedPiece = ({
  String binding,
  int recipientBot,
  String sender,
  int length,
  String digest,
});

/// Dormant, one-shot match for a decoded TelegramCarrierChannel frame.
/// Pin each instance to the issuing account session. Cancel on logout or
/// expiry. On restart create a fresh match only for a still-pending piece.
/// No polling, update offsets, receipt persistence or deletion authority.
final class TelegramPieceReceive {
  TelegramPieceReceive(this._expected, this._allows);

  final TelegramExpectedPiece _expected;
  final bool Function(TelegramExpectedPiece) _allows;
  bool _consumed = false;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  static bool _validHex(String value) =>
      value.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  /// Supply the bot ID from the receiving channel, never the incoming post.
  /// Unrelated frames leave the pending match intact.
  Uint8List? accept(int botId, String sender, Uint8List frame) {
    final ref = _expected;
    if (_consumed ||
        _cancelled ||
        botId <= 0 ||
        botId != ref.recipientBot ||
        sender.length > 34 ||
        sender != ref.sender ||
        !isValidTelegramBotUsername(sender) ||
        frame.isEmpty ||
        frame.length > 2820 ||
        frame.length != ref.length ||
        !_validHex(ref.binding) ||
        !_validHex(ref.digest)) {
      return null;
    }
    final bytes = Uint8List.fromList(frame);
    if (sha256.convert(bytes).toString() != ref.digest) return null;

    // Consume the match before calling out so reentrant or duplicate
    // delivery cannot succeed. A denied grant permanently ends this attempt.
    _consumed = true;
    if (!_allows(ref) || _cancelled) return null;
    return bytes;
  }
}
