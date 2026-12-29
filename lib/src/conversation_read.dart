import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int32 Function(
      Pointer<Int64>,
      UintPtr,
      Pointer<Int64>,
      UintPtr,
      Int64,
      Int64,
      Int64,
    );
typedef _Call =
    int Function(Pointer<Int64>, int, Pointer<Int64>, int, int, int, int);
const _header = 6;
const _lane = 3;
const _batch = 512;
const _senders = 256;
const _missing = -0x8000000000000000;
final _native = _load();

_Call? _load() {
  const name = 'conest_history_read_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Call>(name, isLeaf: true);
    final words = calloc<Int64>(17);
    try {
      final rows = words + 9;
      rows.asTypedList(8).setAll(0, [10, 11, 0, 3, 5, 15, 0, 1]);
      if (call(rows, 2, words, 9, _missing, 14, 10) != 1 ||
          words[0] != 2 ||
          words[4] != 1 ||
          words[5] != 14 ||
          words[6] != 5 ||
          words[7] != 10 ||
          words[8] != 1 ||
          call(rows, 1, words, 9, _missing, 14, 10) != 0) {
        throw StateError('History read ABI mismatch.');
      }
    } finally {
      calloc.free(words);
    }
    return call;
  }
  return null;
}

typedef ReadFact = ({
  int key,
  int? arrival,
  String sender,
  bool journal,
  bool target,
});
typedef ReadSelection<T> = ({int? mark, T? through, Map<String, T> newest});

/// Each row is visited once. No message content, sender IDs or message IDs
/// cross the native boundary. Null requests full legacy ordering when the
/// main time or Lamport key is insufficient to order this exact history.
ReadSelection<T>? selectRead<T extends Object>(
  List<T> rows, {
  required int? previous,
  required int now,
  required int? throughKey,
  required ReadFact Function(T) facts,
}) {
  final call = _native;
  if (call == null ||
      rows.isEmpty ||
      rows.length > 0x7fffffff ||
      throughKey == _missing) {
    return null;
  }
  final batch = rows.length.clamp(1, _batch);
  final capacity = rows.length.clamp(1, _senders);
  final size = _header + _lane * capacity;
  final state = calloc<Int64>(size + batch * 4);
  try {
    final input = state + size;
    final words = input.asTypedList(batch * 4);
    final slots = <String, int>{};
    var count = 0;
    for (final row in rows) {
      final fact = facts(row);
      if (fact.key == _missing) return null;
      final start = (count % batch) * 4;
      words[start] = fact.key;
      words[start + 1] = fact.arrival ?? _missing;
      words[start + 2] = fact.arrival == null
          ? 0
          : (slots[fact.sender] ??= slots.length);
      if (slots.length > capacity) return null;
      words[start + 3] = (fact.journal ? 1 : 0) | (fact.target ? 2 : 0);
      count++;
      if (count % batch != 0 && count < rows.length) continue;
      final status = call(
        input,
        start ~/ 4 + 1,
        state,
        size,
        previous ?? _missing,
        now,
        throughKey ?? _missing,
      );
      if (status == 0) return null;
      if (status != 1 || state[0] != count) {
        throw StateError('Invalid history read projection.');
      }
    }
    if (count != rows.length || state[2] != (throughKey == null ? 0 : 1)) {
      return null;
    }
    final mark = state[5];
    if (mark == _missing || (previous != null && previous >= mark)) {
      return (mark: null, through: null, newest: <String, T>{});
    }
    final last = state[4];
    if (mark > now || last < 0 || last > count) {
      throw StateError('Invalid history read cutoff.');
    }
    final byFirst = <int, MapEntry<String, T>>{};
    for (final entry in slots.entries) {
      final pos = _header + entry.value * _lane;
      final index = state[pos + 2];
      if (index == 0) continue;
      if (index < 0 || index > count) {
        throw StateError('Invalid sender ordinal.');
      }
      final first = state[pos];
      if (byFirst.containsKey(first)) return null;
      byFirst[first] = MapEntry(entry.key, rows[index - 1]);
    }
    final firsts = byFirst.keys.toList()..sort();
    return (
      mark: mark,
      through: last == 0 ? null : rows[last - 1],
      newest: Map<String, T>.fromEntries(firsts.map((key) => byFirst[key]!)),
    );
  } finally {
    calloc.free(state);
  }
}

enum ReadBoundary { ignore, dismiss, mark }

typedef _BoundaryNative = Int32 Function(Uint8);
typedef _Boundary = int Function(int);
final _boundary = _loadBoundary();

_Boundary? _loadBoundary() {
  const name = 'conest_history_read_boundary_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_BoundaryNative, _Boundary>(
      name,
      isLeaf: true,
    );
    if (call(7) != 0 || call(51) != 1 || call(15) != 2 || call(64) != -1) {
      throw StateError('History read boundary ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeReadBoundaryAvailable => _boundary != null;

ReadBoundary readBoundary({
  required bool inbound,
  required bool visible,
  required bool held,
  required bool sameRevision,
  required bool empty,
  required bool localNotice,
}) {
  final call = _boundary;
  if (call != null) {
    final flags =
        (inbound ? 1 : 0) |
        (visible ? 2 : 0) |
        (held ? 4 : 0) |
        (sameRevision ? 8 : 0) |
        (empty ? 16 : 0) |
        (localNotice ? 32 : 0);
    return ReadBoundary.values[call(flags)];
  }
  if (!inbound || !visible) return ReadBoundary.ignore;
  if (empty && !held && !sameRevision && localNotice) {
    return ReadBoundary.dismiss;
  }
  if (!empty && held && sameRevision) return ReadBoundary.mark;
  return ReadBoundary.ignore;
}
