import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Local write capability pinned to one account and owned directory.
/// Check the current grant and authenticated descriptor together.
abstract interface class OwnedPieceWriter {
  bool allows(String binding, int length, String digest);

  /// Publish one complete child relative to the pinned directory handle.
  /// Refuse links and replacement. After staging, call [authorize] once
  /// immediately before atomic publication without yielding. Abort on denial.
  /// Abort on cancellation and clean up only this attempt's staging file.
  /// Return true after durable creation, false on collision, throw otherwise.
  Future<bool> createExclusive(
    String binding,
    Uint8List sealed,
    Future<void> cancelled, {
    required bool Function() authorize,
  });
}

/// A collision or uncertain outcome requires a fresh authorized read after
/// restart. Neither grants ownership, deletion rights or permission to retry.
enum LocalCreation { skipped, created, conflict, uncertain }

/// Dormant, single-use write. The transfer owner cancels on expiry,
/// revocation or account change. No path or grant is persisted.
final class LocalPieceCreate {
  LocalPieceCreate(this._writer);

  final OwnedPieceWriter _writer;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  static Future<String> _digest(Uint8List bytes) =>
      Isolate.run(() => sha256.convert(bytes).toString());

  Future<LocalCreation> create(String binding, Uint8List sealed) async {
    if (_started || _stop.isCompleted) return LocalCreation.skipped;
    _started = true;
    if (binding.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(binding) ||
        sealed.isEmpty ||
        sealed.length > 4 * 1024 * 1024) {
      return LocalCreation.skipped;
    }

    final bytes = Uint8List.fromList(sealed).asUnmodifiableView();
    final digest = await _digest(bytes);
    bool authorized() =>
        !_stop.isCompleted &&
        _writer.allows(binding, bytes.length, digest) &&
        !_stop.isCompleted;

    var attempted = false;
    var pending = true;
    var approved = false;
    bool authorizePublish() {
      if (!pending) return false;
      pending = false;
      approved = authorized();
      return approved;
    }

    try {
      if (!authorized()) return LocalCreation.skipped;
      attempted = true;
      final created = await Future.any<bool?>([
        _writer.createExclusive(
          binding,
          bytes,
          _stop.future,
          authorize: authorizePublish,
        ),
        _stop.future.then((_) => null),
      ]);
      if (created == null || !approved || !authorized()) {
        return LocalCreation.uncertain;
      }
      return created ? LocalCreation.created : LocalCreation.conflict;
    } on Exception {
      // Storage exceptions can include private paths.
      return attempted ? LocalCreation.uncertain : LocalCreation.skipped;
    } finally {
      pending = false;
    }
  }
}
