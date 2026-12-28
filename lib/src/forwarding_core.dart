import 'dart:ffi';
import 'dart:math';

import 'matrix_native.dart' show conestNativeLibraryCandidates;
import 'models.dart' show PendingForward;

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Batch = int Function(int, int, int, int, int, int, int, int);

/// Plan against one immutable queue snapshot. The broker still checks the
/// exact row, live consent and owner before each external handoff.
abstract final class ForwardingCore {
  static const _unknownAge = (1 << 40) - 1;
  static const _noAttempt = 1023;
  static final _native = _load();
  static bool get isNative => _native != null;

  static _Batch? _load() {
    const name = 'conest_forward_batch_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final batch = library.lookupFunction<_Native, _Batch>(name, isLeaf: true);
      if (batch(
            _noAttempt << 46,
            604800000001,
            _unknownAge,
            (30 << 46) | (1 << 40),
            0,
            -1,
            -1,
            -1,
          ) !=
          0x49) {
        throw StateError('Forwarding ABI mismatch');
      }
      return batch;
    }
    return null;
  }

  /// Pack only timer state. Keep microsecond precision on the seven-day
  /// boundary and floor the elapsed time at whole-second retry cutoffs.
  static int _pack(PendingForward entry, DateTime now) {
    final received = entry.receivedAt;
    final age = received.isAfter(now)
        ? _unknownAge
        : min(_unknownAge - 1, now.difference(received).inMicroseconds);
    final attempts = entry.attempts;
    final last = entry.lastAttemptAt;
    final elapsed = last == null
        ? _noAttempt
        : now.difference(last).inSeconds.clamp(0, _noAttempt - 1);
    return (age < 0 ? _unknownAge - 1 : age) |
        ((attempts < 0 ? 63 : min(63, attempts)) << 40) |
        (elapsed << 46);
  }

  /// Older-library compatibility. Invalid counters and future-dated rows
  /// remain parked until normal expiry.
  static int _compat(PendingForward entry, DateTime now) {
    if (entry.receivedAt.isAfter(now)) return 0;
    final age = now.difference(entry.receivedAt);
    if (age.isNegative || age > const Duration(days: 7)) return 2;
    final attempts = entry.attempts;
    if (attempts < 0 || attempts >= 40) return 0;
    final last = entry.lastAttemptAt;
    if (last == null) return 1;
    final wait = min(15 << min(attempts, 6), 600);
    return now.difference(last).inSeconds >= wait ? 1 : 0;
  }

  static ({List<PendingForward> due, Set<PendingForward> expired}) plan(
    List<PendingForward> entries,
    DateTime now,
  ) {
    final due = <PendingForward>[];
    final expired = Set<PendingForward>.identity();
    final batch = _native;
    final rows = batch == null ? const <int>[] : List<int>.filled(8, -1);
    for (var start = 0; start < entries.length; start += 8) {
      final count = min(entries.length - start, 8);
      var decisions = 0;
      if (batch != null) {
        for (var i = 0; i < count; i++) {
          rows[i] = _pack(entries[start + i], now);
        }
        rows.fillRange(count, 8, -1);
        decisions = batch(
          rows[0],
          rows[1],
          rows[2],
          rows[3],
          rows[4],
          rows[5],
          rows[6],
          rows[7],
        );
        if (decisions >> (2 * count) != 0) {
          throw StateError('Invalid forwarding decisions');
        }
      }
      for (var i = 0; i < count; i++) {
        final entry = entries[start + i];
        final code = batch == null
            ? _compat(entry, now)
            : (decisions >> (2 * i)) & 3;
        switch (code) {
          case 0:
            continue;
          case 1:
            due.add(entry);
          case 2:
            expired.add(entry);
          default:
            throw StateError('Invalid forwarding decision');
        }
      }
    }
    return (due: due, expired: expired);
  }
}
