import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int32 Function(Pointer<Int64>, UintPtr, Int64, Pointer<Int64>);
typedef _Preview = int Function(Pointer<Int64>, int, int, Pointer<Int64>);

const _batch = 512;
const _fields = 6;
const _stride = 3;
const _missing = -0x8000000000000000;
final _native = _load();

_Preview? _load() {
  const name = 'conest_conversation_preview_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Preview>(name, isLeaf: true);
    final state = calloc<Int64>(_fields + 3 * _stride);
    try {
      final rows = state + _fields;
      rows.asTypedList(9).setAll(0, [1, 1, 5, 0, 0, 7, 1, 1, 6]);
      if (call(rows, 3, 5, state) != 1 ||
          state[0] != 3 ||
          state[1] != 1 ||
          state[2] != 1 ||
          state[3] != 1 ||
          state[4] != 3 ||
          state[5] != 7) {
        throw StateError('Conversation preview ABI mismatch.');
      }
    } finally {
      calloc.free(state);
    }
    return call;
  }
  return null;
}

/// Keys are microseconds for direct and legacy messages, Lamport counters
/// for ordered groups. Null arrival suppresses an outgoing or unwanted read.
enum ConversationOrder { direct, legacy, journal }

typedef ConversationFact = ({ConversationOrder order, int key, int? arrived});

typedef ConversationPreview = ({
  int? last,
  int unread,
  int? firstUnread,
  bool ready,
  bool tied,
});

/// Fold at most 512 facts per call, retaining only an ordinal summary. Null
/// requests the established comparator for old libraries, mixed journals
/// or equal group keys. Hidden rows prevent reuse of the unfiltered list.
ConversationPreview? projectConversation<T>(
  List<T> rows, {
  required int? readThrough,
  required ConversationFact? Function(T) facts,
}) {
  final project = _native;
  if (project == null || rows.isEmpty || rows.length > 0x7fffffff) return null;
  final capacity = rows.length.clamp(1, _batch);
  final state = calloc<Int64>(_fields + capacity * _stride);
  try {
    final input = state + _fields;
    final words = input.asTypedList(capacity * _stride);
    var count = 0;
    for (final row in rows) {
      final value = facts(row);
      final start = (count % capacity) * _stride;
      words[start] = value == null ? 0 : value.order.index + 1;
      words[start + 1] = value?.key ?? 0;
      words[start + 2] = value?.arrived ?? _missing;
      count++;
      if (count % capacity != 0 && count < rows.length) continue;
      final size = start ~/ _stride + 1;
      final status = project(input, size, readThrough ?? _missing, state);
      if (status == 0) return null;
      if (status != 1 || state[0] != count) {
        throw StateError('Invalid native conversation summary.');
      }
    }
    final last = state[1];
    final unread = state[3];
    final first = state[4];
    final flags = state[5];
    if (count != rows.length ||
        last < 0 ||
        last > count ||
        unread < 0 ||
        unread > count ||
        first < 0 ||
        first > count ||
        (unread == 0) != (first == 0) ||
        flags < 0 ||
        flags > 15) {
      throw StateError('Invalid native conversation bounds.');
    }
    return (
      last: last == 0 ? null : last - 1,
      unread: unread,
      firstUnread: first == 0 ? null : first - 1,
      ready: flags & 1 == 0,
      tied: flags & 2 != 0,
    );
  } finally {
    calloc.free(state);
  }
}
