import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'provider.dart';
import 'provider_coordinator.dart';

/// Fresh local grant pinned to an account and an owned storage capability.
/// Recheck exact authenticated descriptor, recipient, membership, retention,
/// current incarnation and local policy. A binding is only a child name.
abstract interface class PieceGrant {
  int nowMs();
  bool allows(ProviderDescriptor descriptor);
}

/// Neither a conflict nor an uncertain outcome authorizes a retry or delete.
enum PieceCreation { skipped, created, conflict, uncertain }

/// Single-use lifetime for dormant storage operations. Owners must cancel
/// synchronously on revocation, session change or disposal.
final class PieceAttempt {
  PieceAttempt(this._grant);

  final PieceGrant _grant;
  final _stop = Completer<void>();
  Timer? _timer;
  bool _started = false;

  Future<void> get cancelled => _stop.future;

  bool start(ProviderDescriptor descriptor) {
    if (_started || _stop.isCompleted) return false;
    _started = true;
    final int remaining;
    try {
      remaining = descriptor.expiresAtMs - _grant.nowMs();
    } on Exception {
      return false;
    }
    final window = ProviderCoordinator.plan(
      sealedBytes: descriptor.length,
      remainingMs: remaining,
    );
    if (window == null || _stop.isCompleted) return false;
    _timer = Timer(Duration(milliseconds: window.timeoutMs), cancel);
    return true;
  }

  bool current(ProviderDescriptor descriptor) {
    try {
      return !_stop.isCompleted &&
          _grant.allows(descriptor) &&
          _grant.nowMs() < descriptor.expiresAtMs &&
          !_stop.isCompleted;
    } on Exception {
      // A late chunk or grant callback may run outside the port's Future.
      return false;
    }
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    if (!_stop.isCompleted) _stop.complete();
  }

  Future<T?> wait<T>(Future<T> work) =>
      Future.any<T?>([work, cancelled.then((_) => null)]);

  static String _digest(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> digest(Uint8List bytes) => bytes.length <= 64 * 1024
      ? Future.value(_digest(bytes))
      : Isolate.run(() => _digest(bytes));

  /// Stage an immutable verified copy. The port must consume the one-use
  /// grant immediately before the final side effect, without yielding.
  Future<PieceCreation> publish(
    ProviderDescriptor descriptor,
    Uint8List sealed,
    Future<bool?> Function(Uint8List bytes, bool Function() authorize) create,
  ) async {
    if (!start(descriptor)) return PieceCreation.skipped;
    var attempted = false;
    var pending = true;
    var approved = false;
    bool authorize() {
      if (!pending) return false;
      pending = false;
      return approved = current(descriptor);
    }

    try {
      if (sealed.length != descriptor.length) return PieceCreation.skipped;
      final bytes = Uint8List.fromList(sealed).asUnmodifiableView();
      if (await digest(bytes) != descriptor.digest || !current(descriptor)) {
        return PieceCreation.skipped;
      }
      attempted = true;
      final created = await wait(create(bytes, authorize));
      if (created == null || !approved || !current(descriptor)) {
        return PieceCreation.uncertain;
      }
      return created ? PieceCreation.created : PieceCreation.conflict;
    } on Exception {
      return attempted ? PieceCreation.uncertain : PieceCreation.skipped;
    } finally {
      pending = false;
      cancel();
    }
  }
}
