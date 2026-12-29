import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum RetryKind { receipt, control, completion, sync }

enum RetryAction {
  hold,
  discard,
  wait,
  schedule,
  dispatchCompletion,
  send,
  rest,
}

typedef _RetryNative = Int32 Function(Uint8, Int64, Int64, Int64, Uint8);
typedef _Retry = int Function(int, int, int, int, int);

final _retry = _bind();

_Retry? _bind() {
  const name = 'conest_receipt_retry_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_RetryNative, _Retry>(
      name,
      isLeaf: true,
    );
    if (call(0, 29, -1, 1, 9) != RetryAction.rest.index ||
        call(0, 30, 0, 1, 1) != RetryAction.discard.index ||
        call(2, 1, 0, 1, 1) != RetryAction.dispatchCompletion.index ||
        call(3, 300, 1, 1, 0) != RetryAction.send.index ||
        call(3, 300, 1, 1, 7) != RetryAction.discard.index) {
      throw StateError('Pending receipt retry ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeRetryAvailable => _retry != null;

/// All rows still require a live peer and matching queue entry after a wait.
/// An expired synced event can be discarded even if its category is held.
RetryAction planRetry(
  RetryKind kind, {
  required int attempts,
  required Duration waited,
  required Duration delay,
  required bool force,
  bool expired = false,
  bool held = false,
  bool resting = false,
}) {
  if (attempts < 0 ||
      delay.isNegative ||
      (kind != RetryKind.sync && (expired || held)) ||
      (kind != RetryKind.receipt && resting)) {
    return RetryAction.hold;
  }
  final call = _retry;
  if (call != null) {
    final flags =
        (force ? 1 : 0) |
        (expired ? 2 : 0) |
        (held ? 4 : 0) |
        (resting ? 8 : 0);
    final code = call(
      kind.index,
      attempts,
      waited.inMicroseconds,
      delay.inMicroseconds,
      flags,
    );
    return RetryAction.values[code];
  }
  if (expired) return RetryAction.discard;
  if (held) return RetryAction.hold;
  if (kind != RetryKind.sync && attempts >= 30) {
    return kind == RetryKind.receipt ? RetryAction.discard : RetryAction.hold;
  }
  if (!force && waited < delay) return RetryAction.wait;
  return switch (kind) {
    RetryKind.receipt => resting ? RetryAction.rest : RetryAction.schedule,
    RetryKind.completion => RetryAction.dispatchCompletion,
    RetryKind.control || RetryKind.sync => RetryAction.send,
  };
}

enum ReceiptOutcome { accepted, failed, refused, attemptedRefusal }

typedef ReceiptFinish = ({
  bool restore,
  bool recover,
  bool wake,
  Duration rest,
});

typedef _SettleNative = Int64 Function(Uint8, Uint8, Int64, Int64);
typedef _Settle = int Function(int, int, int, int);
final _settle = _loadSettle();

_Settle? _loadSettle() {
  const name = 'conest_receipt_settle_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_SettleNative, _Settle>(
      name,
      isLeaf: true,
    );
    if (call(0, 3, 0, 60000000) != 6 ||
        call(2, 1, 0, 60000000) != 8000001 ||
        call(1, 0, 0, 60000000) != 0) {
      throw StateError('Receipt settlement ABI mismatch.');
    }
    return call;
  }
  return null;
}

/// A worker's refusal duration is local to this completion. A failed
/// recovery cannot extend a deadline or undo another worker's success.
ReceiptFinish finishReceipt(
  ReceiptOutcome outcome, {
  required bool sameFailure,
  required bool recovery,
  required Duration maximum,
  Duration? retryIn,
}) {
  final settle = _settle;
  if (settle != null) {
    final code = settle(
      outcome.index,
      (sameFailure ? 1 : 0) | (recovery ? 2 : 0),
      retryIn?.inMicroseconds ?? -0x8000000000000000,
      maximum.inMicroseconds,
    );
    if (code < 0 || code >> 3 > maximum.inMicroseconds) {
      throw StateError('Invalid native receipt settlement.');
    }
    return (
      restore: code & 1 != 0,
      recover: code & 2 != 0,
      wake: code & 4 != 0,
      rest: Duration(microseconds: code >> 3),
    );
  }
  final sent = outcome == ReceiptOutcome.accepted;
  final recover = sameFailure && sent;
  final retry = retryIn ?? const Duration(seconds: 5);
  return (
    restore: outcome == ReceiptOutcome.refused,
    recover: recover,
    wake: recover && recovery,
    rest: !sameFailure || recovery || sent
        ? Duration.zero
        : outcome == ReceiptOutcome.failed || retry > maximum
        ? maximum
        : retry < const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : retry,
  );
}

/// One queue copy per batch, independent of the number of receipts in its
/// envelope. Track identities across async sends, never a reusable key.
final class ReceiptBatch<T extends Object> {
  final _original = Map<T, T>.identity();
  final _covered = Set<T>.identity();

  List<T>? begin(
    List<T> queue,
    List<T> selected, {
    required T Function(T) attempt,
    bool Function(T)? covered,
  }) {
    if (_original.isNotEmpty) {
      throw StateError('Receipt batch already started.');
    }
    final wanted = Set<T>.identity()..addAll(selected);
    final next = <T>[];
    for (final item in queue) {
      if (wanted.remove(item)) continue;
      if (covered?.call(item) == true) _covered.add(item);
      next.add(item);
    }
    if (wanted.isNotEmpty) return null;
    for (final item in selected) {
      final updated = attempt(item);
      _original[updated] = item;
      next.add(updated);
    }
    return next;
  }

  /// Restore the allowance only on a refusal before transport. Keep the
  /// attempted timestamp for pacing. A read also retires the delivery it
  /// covered when the read started, never a later route's replacement.
  List<T>? finish(
    List<T> queue, {
    required bool sent,
    T Function(T original, T attempted)? refund,
    void Function(T)? removed,
  }) {
    if (!sent && refund == null) return null;
    List<T>? next;
    for (var index = 0; index < queue.length; index++) {
      final item = queue[index];
      final original = _original[item];
      if (original == null && !(sent && _covered.contains(item))) {
        next?.add(item);
        continue;
      }
      next ??= queue.sublist(0, index);
      if (sent) {
        removed?.call(item);
      } else {
        next.add(refund!(original!, item));
      }
    }
    return next;
  }
}
