import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'models.dart' show PendingForward;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Batch = int Function(int, int, int, int, int, int, int, int);
typedef _NativeOrder = Int32 Function(Pointer<Uint16>, UintPtr, UintPtr);
typedef _Order = int Function(Pointer<Uint16>, int, int);
typedef _Planner = ({_Batch batch, _Order? order});

/// Plan against one immutable queue snapshot. The broker still checks the
/// exact row, live consent and owner before each external handoff.
abstract final class ForwardingCore {
  static const _unknownAge = (1 << 40) - 1;
  static const _noAttempt = 1023;
  static final _native = _load();
  static bool get isNative => _native != null;

  static bool get isOrderNative => _native?.order != null;

  static _Planner? _load() {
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
      const symbol = 'conest_forward_order_v1';
      final order = library.providesSymbol(symbol)
          ? library.lookupFunction<_NativeOrder, _Order>(symbol, isLeaf: true)
          : null;
      if (order != null) {
        final probe = calloc<Uint16>(4);
        try {
          probe[2] = 1;
          probe[3] = 2;
          if (order(probe, 4, 1) != 4 ||
              probe[0] != 2 ||
              probe[1] != 3 ||
              probe[2] != 0 ||
              probe[3] != 1) {
            throw StateError('Forwarding order ABI mismatch');
          }
        } finally {
          calloc.free(probe);
        }
      }
      return (batch: batch, order: order);
    }
    return null;
  }

  /// One turn per consenting contact before a second turn for anyone.
  /// Only queue ordinals cross the boundary. A surviving cursor selects
  /// the first contact, never a later row ahead of its earlier messages.
  static List<PendingForward> roundRobin(
    List<PendingForward> due, {
    required String Function(PendingForward) ownerOf,
    PendingForward? resume,
  }) {
    final n = due.length;
    if (n < 2) return due;
    if (n > 500) throw RangeError.range(n, 0, 500);
    final owners = <String, int>{};
    final slots = Uint16List(n);
    var first = 0;
    for (var i = 0; i < n; i++) {
      final owner = ownerOf(due[i]);
      final ordinal = owners[owner] ??= owners.length;
      slots[i] = ordinal;
      if (identical(resume, due[i])) first = ordinal;
    }
    if (owners.length == 1 || (first == 0 && owners.length == n)) return due;
    final order = _native?.order;
    if (order == null) {
      final queues = List.generate(owners.length, (_) => <PendingForward>[]);
      for (var i = n - 1; i >= 0; i--) {
        queues[slots[i]].add(due[i]);
      }
      final turns = List.generate(
        owners.length,
        (i) => (first + i) % owners.length,
      );
      final result = <PendingForward>[];
      for (var i = 0; i < turns.length; i++) {
        final queue = queues[turns[i]];
        result.add(queue.removeLast());
        if (queue.isNotEmpty) turns.add(turns[i]);
      }
      return result;
    }
    final buffer = calloc<Uint16>(n);
    try {
      final indices = buffer.asTypedList(n)..setAll(0, slots);
      if (order(buffer, n, first) != n) {
        throw StateError('Invalid forwarding order');
      }
      final seen = Uint8List(n);
      final result = <PendingForward>[];
      for (final index in indices) {
        if (index >= n || seen[index] != 0) {
          throw StateError('Invalid forwarding index');
        }
        seen[index] = 1;
        result.add(due[index]);
      }
      return result;
    } finally {
      calloc.free(buffer);
    }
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

  /// A request can arrive before the next drain. Retain every held row,
  /// including future timestamps and the exact expiry boundary, but never
  /// count an expired row as either a duplicate or an occupied slot.
  static List<PendingForward> retainedForAdmission(
    List<PendingForward> entries,
    DateTime received,
  ) {
    if (entries.isEmpty || entries.length > 500) return entries;
    final expired = plan(entries, received).expired;
    return expired.isEmpty
        ? entries
        : entries.where((row) => !expired.contains(row)).toList();
  }

  static ({List<PendingForward> due, Set<PendingForward> expired}) plan(
    List<PendingForward> entries,
    DateTime now,
  ) {
    final due = <PendingForward>[];
    final expired = Set<PendingForward>.identity();
    final batch = _native?.batch;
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
