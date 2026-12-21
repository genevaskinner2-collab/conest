import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../discord/discord_api.dart';

/// The transfer owner authenticates the entire reference together.
typedef DiscordPieceRef = ({
  String sender,
  String recipient,
  String channel,
  String message,
  int length,
  String digest,
});

/// Dormant single-message read. Use a dedicated, paced API pinned to the
/// recipient bot. Cancel on expiry or revocation and reacquire authorization
/// on restart. A verified frame conveys no deletion rights.
final class DiscordPieceRead {
  DiscordPieceRead(this._open, this._allows);

  final DiscordApi Function() _open;
  final bool Function(DiscordPieceRef) _allows;
  final _stop = Completer<void>();
  DiscordApi? _api;
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
    final api = _api;
    _api = null;
    api?.close();
  }

  // Reject aliases before comparing bot identities or building the GET path.
  static bool _validId(String id) =>
      isDiscordId(id) &&
      !id.startsWith('0') &&
      BigInt.parse(id).bitLength <= 64;

  bool _authorized(DiscordPieceRef ref) => _allows(ref) && !_stop.isCompleted;

  Future<Uint8List?> fetch(DiscordPieceRef ref) async {
    if (_started || _stop.isCompleted) return null;
    _started = true;
    if (!_validId(ref.sender) ||
        !_validId(ref.recipient) ||
        !_validId(ref.channel) ||
        !_validId(ref.message) ||
        ref.sender == ref.recipient ||
        ref.length < 1 ||
        ref.length > 1500 ||
        ref.digest.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(ref.digest)) {
      return null;
    }
    final prefix = '<@${ref.recipient}> ';
    final size = prefix.length + ((ref.length + 2) ~/ 3) * 4;
    if (size > 2000 || !_authorized(ref)) return null;

    try {
      final api = _api = _open();
      // Opening the client can invalidate the account binding. Cancellation
      // can also happen inside the owner's permission check.
      if (_stop.isCompleted || !_authorized(ref)) return null;
      final result = await Future.any<Object?>([
        api.call('GET', '/channels/${ref.channel}/messages/${ref.message}'),
        _stop.future.then((_) => null),
      ]);
      if (_stop.isCompleted || result is! Map || result['webhook_id'] != null) {
        return null;
      }
      if (result case {
        'id': String id,
        'channel_id': String channel,
        'author': {'id': String sender, 'bot': true},
        'content': String content,
      }) {
        if (id != ref.message ||
            channel != ref.channel ||
            sender != ref.sender ||
            content.length != size ||
            !content.startsWith(prefix)) {
          return null;
        }
        final encoded = content.substring(prefix.length);
        final bytes = base64.decode(encoded);
        if (bytes.length == ref.length &&
            base64.encode(bytes) == encoded &&
            sha256.convert(bytes).toString() == ref.digest &&
            _authorized(ref)) {
          return bytes;
        }
      }
      return null;
    } on FormatException {
      return null;
    } on DiscordException {
      if (_stop.isCompleted) return null;
      rethrow;
    } finally {
      cancel();
    }
  }
}
