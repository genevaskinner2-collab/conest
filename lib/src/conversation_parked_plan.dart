import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum ParkedAction { retain, retire, senderFull, queueFull }

typedef _Native = Int32 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int);
typedef _QueueNative = Int32 Function(Pointer<Int64>, UintPtr, UintPtr);
typedef _Queue = int Function(Pointer<Int64>, int, int);
typedef _Api = ({_Plan plan, _Queue? queue});
const _batch = 512;
const _width = 4;
final _api = _load();

_Api? _load() {
  const name = 'conest_parked_admission_v1';
  const queueName = 'conest_conversation_parked_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (plan(65536, -1, 2, 196608, 2031616) != 0 ||
        plan(1, 86400000000, 0, 0, 0) != 1 ||
        plan(1, 0, 0, 262144, 2097152) != 2 ||
        plan(1, 0, 0, 0, 2097152) != 3 ||
        plan(1, 0, 0, 1, 0) != -1) {
      throw StateError('Parked admission ABI mismatch.');
    }
    final queue = library.providesSymbol(queueName)
        ? library.lookupFunction<_QueueNative, _Queue>(queueName, isLeaf: true)
        : null;
    if (queue != null) {
      final words = calloc<Int64>(10);
      try {
        words.asTypedList(10).setAll(2, [1, 65536, 0, 0, 1, 1, 0, 3]);
        if (queue(words, 2, 2) != 0 ||
            words[0] != 65536 ||
            words[1] != 65536 ||
            words[2] != 1 ||
            words[6] != 0 ||
            queue(words, 2, _batch + 1) != -1) {
          throw StateError('Parked queue ABI mismatch.');
        }
        words[2] = 0;
        if (queue(words, 2, 1) != 1) {
          throw StateError('Parked duplicate ABI mismatch.');
        }
      } finally {
        calloc.free(words);
      }
    }
    return (plan: plan, queue: queue);
  }
  return null;
}

bool get nativeParkedAdmissionAvailable => _api != null;
bool get nativeParkedQueueAvailable => _api?.queue != null;

/// All byte counts refer to the UTF-8 envelope on disk. A correction of
/// the local clock must not expire rows from the apparent future.
ParkedAction parkedAction(
  int bytes,
  Duration age,
  int replays, {
  int senderBytes = 0,
  int totalBytes = 0,
}) {
  final plan = _api?.plan;
  if (plan != null) {
    final code = plan(
      bytes,
      age.inMicroseconds,
      replays,
      senderBytes,
      totalBytes,
    );
    if (code < 0) throw StateError('Inconsistent queue totals.');
    return ParkedAction.values[code];
  }
  if (senderBytes < 0 ||
      senderBytes > 256 * 1024 ||
      senderBytes > totalBytes ||
      totalBytes > 2 * 1024 * 1024) {
    throw StateError('Inconsistent queue totals.');
  }
  if (bytes < 1 ||
      bytes > 64 * 1024 ||
      replays < 0 ||
      replays >= 3 ||
      age >= const Duration(hours: 24)) {
    return ParkedAction.retire;
  }
  if (senderBytes + bytes > 256 * 1024) return ParkedAction.senderFull;
  if (totalBytes + bytes > 2 * 1024 * 1024) return ParkedAction.queueFull;
  return ParkedAction.retain;
}

typedef ParkedFact = ({
  String sender,
  int bytes,
  Duration age,
  int replays,
  bool duplicate,
});

/// Return an oldest-first replacement, the original queue for a duplicate
/// lease or unchanged expiry, and null for a rejected incoming envelope.
/// Only per-call sender ordinals and numeric metadata leave the host.
List<T>? retainParked<T extends Object>(
  List<T> rows, {
  T? incoming,
  required ParkedFact Function(T) facts,
}) {
  final count = rows.length + (incoming == null ? 0 : 1);
  if (count == 0) return rows;
  final queue = _api?.queue;
  if (queue == null) return _legacy(rows, incoming, facts);
  final counters = incoming == null ? 0 : count + 1;
  final capacity = count.clamp(1, _batch);
  final buffer = calloc<Int64>(counters + capacity * _width);
  try {
    final data = (buffer + counters).asTypedList(capacity * _width);
    final slots = <String, int>{};
    final kept = <T>[];
    T at(int i) => incoming == null
        ? rows[i]
        : i == 0
        ? incoming
        : rows[rows.length - i];
    for (var start = 0; start < count; start += _batch) {
      final length = (count - start).clamp(1, _batch);
      for (var i = 0; i < length; i++) {
        final index = start + i;
        final fact = facts(at(index));
        final offset = i * _width;
        data[offset] = incoming == null || (index != 0 && fact.duplicate)
            ? 0
            : slots[fact.sender] ??= slots.length + 1;
        data[offset + 1] = fact.bytes;
        data[offset + 2] = fact.age.inMicroseconds;
        data[offset + 3] = fact.replays;
      }
      switch (queue(buffer, counters, length)) {
        case 0:
          break;
        case 1 when incoming != null:
          return rows;
        case 2 when incoming != null && start == 0:
          return null;
        default:
          throw StateError('Invalid parked queue decision.');
      }
      for (var i = 0; i < length; i++) {
        final bit = data[i * _width];
        if (bit == 1) {
          kept.add(at(start + i));
        } else if (bit != 0) {
          throw StateError('Invalid parked retention flag.');
        }
      }
    }
    if (incoming == null) return kept.length == rows.length ? rows : kept;
    return kept.reversed.toList(growable: false);
  } finally {
    calloc.free(buffer);
  }
}

// Compatible with libraries that can only decide one envelope at a time.
List<T>? _legacy<T extends Object>(
  List<T> rows,
  T? incoming,
  ParkedFact Function(T) facts,
) {
  bool valid(ParkedFact row) =>
      parkedAction(row.bytes, row.age, row.replays) == ParkedAction.retain;
  if (incoming == null) {
    final kept = [
      for (final row in rows)
        if (valid(facts(row))) row,
    ];
    return kept.length == rows.length ? rows : kept;
  }
  final first = facts(incoming);
  if (!valid(first)) return null;
  final kept = <T>[incoming];
  var total = first.bytes;
  final used = {first.sender: total};
  var full = false;
  for (final row in rows.reversed) {
    final fact = facts(row);
    if (fact.duplicate && valid(fact)) return rows;
    final sender = used[fact.sender] ?? 0;
    if (full || sender < 0) continue;
    final action = parkedAction(
      fact.bytes,
      fact.age,
      fact.replays,
      senderBytes: sender,
      totalBytes: total,
    );
    if (action == ParkedAction.queueFull) full = true;
    if (action == ParkedAction.senderFull) used[fact.sender] = -1;
    if (action != ParkedAction.retain) continue;
    used[fact.sender] = sender + fact.bytes;
    total += fact.bytes;
    kept.add(row);
  }
  return kept.reversed.toList(growable: false);
}
