import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Fresh local grant pinned to one account and owned HTTPS collection.
/// Authenticate all three fields together against the current transfer.
abstract interface class DavReadGrant {
  bool allows(String binding, int length, String digest);

  /// GET one direct child, refusing redirects, retries and compression.
  /// Supply bounded chunks in order until [accept] returns false or the
  /// request is cancelled. Return the status only after the body ends.
  Future<int> getPiece(
    String binding,
    bool Function(Uint8List) accept,
    Future<void> cancelled,
  );
}

/// Read-only check after a lost PUT response or a precondition conflict.
/// A match says nothing about ownership or delivery. A failed check never
/// proves absence. Neither result authorizes a write or deletion.
final class DavReconciliation {
  DavReconciliation(this._grant);

  final DavReadGrant _grant;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  static bool _valid(String value) =>
      value.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  static Future<String> _hash(Uint8List bytes) =>
      Isolate.run(() => sha256.convert(bytes).toString());

  /// Cancel on expiry, revocation or timeout. Restart with a fresh grant.
  Future<bool> matches(String binding, int length, String digest) async {
    if (_started ||
        _stop.isCompleted ||
        !_valid(binding) ||
        !_valid(digest) ||
        length < 1 ||
        length > 4 * 1024 * 1024) {
      return false;
    }
    _started = true;
    // A grant lookup can itself trigger cancellation on account change.
    bool authorized() {
      try {
        return !_stop.isCompleted &&
            _grant.allows(binding, length, digest) &&
            !_stop.isCompleted;
      } on Exception {
        // Chunk callbacks can run outside the GET future.
        return false;
      }
    }

    try {
      if (!authorized()) return false;
      final bytes = Uint8List(length);
      var offset = 0;
      var reading = true;
      bool accept(Uint8List chunk) {
        if (!reading || _stop.isCompleted) return false;
        if (chunk.isEmpty || chunk.length > length - offset || !authorized()) {
          cancel();
          return false;
        }
        bytes.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
        return true;
      }

      final status = await Future.any<int?>([
        _grant.getPiece(binding, accept, _stop.future),
        _stop.future.then((_) => null),
      ]);
      reading = false;
      if (_stop.isCompleted || status != 200 || offset != length) return false;
      return await _hash(bytes) == digest && authorized();
    } on Exception {
      return false;
    } finally {
      cancel();
    }
  }
}
