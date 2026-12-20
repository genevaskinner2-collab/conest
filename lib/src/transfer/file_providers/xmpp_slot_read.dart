import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// One disabled read of an XEP-0363 GET URL. The transfer owner must pin
/// the exact slot URL, length and digest to an authenticated offer and
/// cancel on expiry or revocation. Never accept a chat link as authority.
final class XmppSlotRead {
  XmppSlotRead(this._newClient, {required this.allows});

  /// Check current account policy and the authenticated offer together.
  /// Called synchronously on each chunk. Keep this check in memory.
  /// Match the full URL including its query. HTTPS alone is insufficient.
  final bool Function(Uri slot, int length, String digest) allows;

  /// A fresh, dedicated client without cookies or upload credentials.
  final HttpClient Function() _newClient;
  HttpClient? _client;
  bool _started = false;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    _close();
  }

  void _close() {
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  /// Restart with a new reader and fresh authorization. Partial bytes and
  /// signed URLs never enter checkpoints or error messages.
  Future<Uint8List?> fetch(
    Uri slot, {
    required int length,
    required int advertisedLimit,
    required String digest,
  }) async {
    if (_started || _cancelled) return null;
    _started = true;
    if (slot.scheme != 'https' ||
        slot.host.isEmpty ||
        slot.userInfo.isNotEmpty ||
        slot.hasFragment ||
        length < 1 ||
        length > advertisedLimit ||
        length > 4 * 1024 * 1024 ||
        digest.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      return null;
    }

    bool authorized() =>
        !_cancelled && allows(slot, length, digest) && !_cancelled;

    const timeout = Duration(seconds: 20);
    try {
      if (!authorized()) return null;
      final client = _client = _newClient();
      if (_cancelled) return null;
      client.autoUncompress = false;
      if (!authorized()) return null;
      final request = await client.getUrl(slot).timeout(timeout);
      if (_cancelled) return null;
      request.followRedirects = false;
      if (!authorized()) return null;
      final response = await request.close().timeout(timeout);
      if (!authorized() || response.statusCode != HttpStatus.ok) return null;
      final size = response.contentLength;
      if (size != -1 && size != length) return null;

      final bytes = Uint8List(length);
      var offset = 0;
      await for (final chunk in response.timeout(timeout)) {
        if (!authorized() || chunk.length > length - offset) return null;
        bytes.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
      }
      if (!authorized() || offset != length) return null;
      _close();
      final hash = length <= 64 * 1024
          ? _hash(bytes)
          : await _backgroundHash(bytes);
      return hash == digest && authorized() ? bytes : null;
    } on Exception {
      return null;
    } finally {
      _close();
    }
  }

  static String _hash(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> _backgroundHash(Uint8List bytes) =>
      Isolate.run(() => _hash(bytes));
}
