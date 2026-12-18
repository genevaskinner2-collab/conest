import 'dart:math';
import 'dart:typed_data';

import 'storage.dart';

/// One vault key for one temporary session. Inject only into a vault with
/// its own disposable path. Never use this for the persistent profile.
///
/// The session owner must drain pending work before clearing the key and
/// remove its own files separately. Clearing cannot erase copies already
/// handed to callers or sent to an isolate.
final class TemporaryVaultKey implements VaultKeyProvider {
  Uint8List? _bytes;
  bool _closed = false;

  @override
  Future<List<int>> readOrCreateKey() async {
    if (_closed) throw StateError('Temporary vault closed');
    // No await between checking the lifetime and returning a private copy.
    final key = _bytes ??= _generate();
    return Uint8List.fromList(key);
  }

  static Uint8List _generate() {
    final random = Random.secure();
    final bytes = Uint8List(32);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
    return bytes;
  }

  /// Terminal even if nothing was written. A late save must not silently
  /// generate another key for a session that the user has left.
  @override
  Future<void> clear() async {
    _closed = true;
    final bytes = _bytes;
    _bytes = null;
    if (bytes != null) bytes.fillRange(0, bytes.length, 0);
  }
}
