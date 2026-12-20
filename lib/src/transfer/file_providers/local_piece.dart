import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Minted locally for one app-owned directory. A native implementation must
/// open only regular children relative to its pinned handle, refuse links,
/// reject trailing bytes and stop I/O on cancellation. No path fallback.
abstract interface class OwnedPieceDirectory {
  /// Match all three fields against the current authenticated descriptor.
  bool allows(String binding, int length, String digest);

  Future<Uint8List?> readExact(
    String binding,
    int length,
    Future<void> cancelled,
  );
}

/// Dormant, single-use read. The transfer owner authenticates the binding,
/// length and digest together and cancels on expiry or loss of authority.
/// Restart requires fresh authorization. No path or grant is persisted.
final class LocalPieceRead {
  LocalPieceRead(this._directory);

  final OwnedPieceDirectory _directory;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  static bool _validHex(String value) =>
      value.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  Future<Uint8List?> fetch({
    required String binding,
    required int length,
    required String digest,
  }) async {
    if (_started || _stop.isCompleted) return null;
    _started = true;
    if (!_validHex(binding) ||
        !_validHex(digest) ||
        length < 1 ||
        length > 4 * 1024 * 1024) {
      return null;
    }

    // A grant lookup can itself cancel the read on account change.
    bool authorized() =>
        !_stop.isCompleted &&
        _directory.allows(binding, length, digest) &&
        !_stop.isCompleted;

    try {
      if (!authorized()) return null;
      final data = await Future.any<Uint8List?>([
        _directory.readExact(binding, length, _stop.future),
        _stop.future.then((_) => null),
      ]);
      if (_stop.isCompleted || data == null || data.length != length) {
        return null;
      }
      final bytes = Uint8List.fromList(data);
      final verified = await _matches(bytes, digest);
      return verified && authorized() ? bytes : null;
    } on Exception {
      // Storage errors may include private paths.
      return null;
    }
  }

  static Future<bool> _matches(Uint8List bytes, String digest) =>
      Isolate.run(() => sha256.convert(bytes).toString() == digest);
}
