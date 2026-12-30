import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'conversation_preview.dart' show ConversationOrder;
import 'conversation_receipts.dart' show ReceiptState;
import 'conversation_retry_plan.dart' show textRetryDue;
import 'conversation_timeline.dart'
    show HistoryTimeline, nativeTimelineAvailable;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _WaitingNative = Int32 Function(Pointer<Uint16>, UintPtr, Uint8);
typedef _Waiting = int Function(Pointer<Uint16>, int, int);
typedef _DueNative = Int32 Function(Pointer<Int64>, UintPtr, Uint8);
typedef _Due = int Function(Pointer<Int64>, int, int);
typedef _Calls = ({_Waiting waiting, _Due due});

const _batch = 512;
final _calls = _load();
bool get nativeTextRetryIndexAvailable => _calls != null;

_Calls? _load() {
  const waiting = 'conest_conversation_text_retry_v1';
  const due = 'conest_conversation_text_due_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(waiting) || !library.providesSymbol(due)) {
      return null;
    }
    final calls = (
      waiting: library.lookupFunction<_WaitingNative, _Waiting>(
        waiting,
        isLeaf: true,
      ),
      due: library.lookupFunction<_DueNative, _Due>(due, isLeaf: true),
    );
    final rows = malloc<Int64>(9);
    try {
      final words = rows.cast<Uint16>();
      words.asTypedList(6).setAll(0, [11, 8, 24, 9, 40, 2]);
      if (calls.waiting(words, 6, 0) != 2 ||
          words[0] != 1 ||
          words[1] != 3 ||
          calls.waiting(nullptr, 1, 0) != -1) {
        throw StateError('Text candidate ABI mismatch.');
      }
      rows.asTypedList(9).setAll(0, [
        0,
        0,
        4999999,
        9,
        1,
        8000000,
        2,
        1,
        15000000,
      ]);
      if (calls.due(rows, 3, 0) != 2 ||
          rows[0] != 1 ||
          rows[3] != 2 ||
          calls.due(nullptr, 1, 0) != -1) {
        throw StateError('Text deadline ABI mismatch.');
      }
    } finally {
      malloc.free(rows);
    }
    return calls;
  }
  return null;
}

/// Stored with an immutable conversation. Keep references only to waiting
/// rows and their remaining recipient keys. Membership and deadlines are
/// deliberately absent because both can change between polls.
final class TextRetryIndex<T extends Object> extends UnmodifiableListView<T> {
  TextRetryIndex._(super.rows, this._targets);
  TextRetryIndex.empty() : this._(const [], null);
  final Map<T, List<String>>? _targets;
  Iterable<String> targets(T row) => _targets?[row] ?? const [];
}

/// The low five bits of [facts] are the delivery counter facts. Bit 5
/// marks a separate transfer. Group slots use the individual receipt state.
TextRetryIndex<T> indexTextRetries<T extends Object, S>(
  List<T> source, {
  required bool group,
  required int Function(T) facts,
  required Map<String, S> Function(T) recipients,
  required ReceiptState Function(S) receipt,
  required bool Function(T) visible,
  required int Function(T) stamp,
  required List<T> Function() timeline,
}) {
  if (source.isEmpty) return TextRetryIndex<T>.empty();
  final call = _calls?.waiting;
  final capacity = group ? _batch : source.length.clamp(1, _batch);
  final buffer = call == null
      ? nullptr.cast<Uint16>()
      : malloc<Uint16>(capacity);
  final words = call == null
      ? Uint16List(capacity)
      : buffer.asTypedList(capacity);
  final pending = <T>[];
  Map<T, List<String>>? targets;
  int select(int length) {
    if (call != null) {
      final count = call(buffer, length, group ? 1 : 0);
      if (count < 0 || count > length) {
        throw StateError('Invalid text retry count.');
      }
      return count;
    }
    // Older images know only the scalar deadline policy.
    var count = 0;
    for (var i = 0; i < length; i++) {
      final word = words[i];
      if (word & 40 == 8 && (group || word & 16 == 0) && word & 7 <= 2) {
        words[count++] = i;
      }
    }
    return count;
  }

  try {
    if (!group) {
      for (var start = 0; start < source.length; start += capacity) {
        final size = (source.length - start).clamp(1, capacity);
        for (var i = 0; i < size; i++) {
          words[i] = facts(source[start + i]);
        }
        final count = select(size);
        for (var i = 0; i < count; i++) {
          final slot = words[i];
          if (slot >= size || (i > 0 && slot <= words[i - 1])) {
            throw StateError('Invalid text row ordinal.');
          }
          final row = source[start + slot];
          if (visible(row)) pending.add(row);
        }
      }
    } else {
      // One bounded page can span several small groups of recipients or
      // part of a large message. Only numeric facts leave the isolate.
      final positions = Uint32List(capacity);
      final devices = List<String>.filled(capacity, '');
      var position = -1;
      List<String>? waiting;
      var used = 0;
      void flush() {
        final count = select(used);
        for (var i = 0; i < count; i++) {
          final slot = words[i];
          if (slot >= used || (i > 0 && slot <= words[i - 1])) {
            throw StateError('Invalid text recipient ordinal.');
          }
          if (positions[slot] != position) {
            position = positions[slot];
            final row = source[position];
            waiting = null;
            if (visible(row)) {
              pending.add(row);
              (targets ??= Map<T, List<String>>.identity())[row] = waiting = [];
            }
          }
          waiting?.add(devices[slot]);
        }
        used = 0;
      }

      for (var i = 0; i < source.length; i++) {
        final row = source[i];
        final flags = facts(row) & ~7;
        for (final entry in recipients(row).entries) {
          words[used] = flags | receipt(entry.value).index;
          devices[used] = entry.key;
          positions[used++] = i;
          if (used == capacity) flush();
        }
      }
      if (used != 0) flush();
    }
  } finally {
    if (call != null) malloc.free(buffer);
  }
  if (pending.isEmpty) return TextRetryIndex<T>.empty();
  if (pending.length == 1) return TextRetryIndex._(pending, targets);
  if (!group) {
    final order = HistoryTimeline.strictOrder<T>(
      pending,
      (row) =>
          (order: ConversationOrder.direct, key: stamp(row), arrived: null),
    );
    if (order != null) {
      return TextRetryIndex._([for (final i in order) pending[i]], null);
    }
    if (!nativeTimelineAvailable) {
      // Older libraries lack the timeline pass. Avoid sorting an entire
      // settled history for just a few distinct pending timestamps.
      final stamps = <int>{};
      if (pending.every((row) => stamps.add(stamp(row)))) {
        pending.sort((a, b) => stamp(a).compareTo(stamp(b)));
        return TextRetryIndex._(pending, null);
      }
    }
  }
  // Equal direct timestamps and mixed group journals depend on the exact
  // comparator over the entire visible history, including settled rows.
  final contains =
      targets?.containsKey ?? (Set<T>.identity()..addAll(pending)).contains;
  return TextRetryIndex._(
    timeline().where(contains).toList(growable: false),
    targets,
  );
}

/// One synchronous pass. A batch retains at most 256 candidate references.
/// Only selected targets survive the pass and travel to the send workers.
final class TextRetryPass<T extends Object> {
  TextRetryPass._(this._force, this._handedOff, this._selected);
  final bool _force;
  final bool Function(T) _handedOff;
  final void Function(T) _selected;
  bool _closed = false;
  bool _selecting = false;
  Pointer<Int64>? _buffer;
  late final _data = (_buffer = malloc<Int64>(
    3 * _batch,
  )).asTypedList(3 * _batch);
  late final _items = <T>[];

  static void collect<T extends Object>({
    required bool force,
    required bool Function(T) handedOff,
    required void Function(TextRetryPass<T>) visit,
    required void Function(T) selected,
  }) {
    final pass = TextRetryPass<T>._(force, handedOff, selected);
    try {
      visit(pass);
      if (pass._buffer != null) pass._flush();
    } finally {
      pass._closed = true;
      final buffer = pass._buffer;
      if (buffer != null) {
        pass._items.clear();
        malloc.free(buffer);
      }
    }
  }

  void add(
    T item,
    ReceiptState state, {
    required int attempts,
    required int elapsedUs,
  }) {
    if (_closed || _selecting) throw StateError('Inactive text retry pass.');
    if (attempts < 0) return;
    if (_calls == null) {
      if (textRetryDue(
        state,
        attempts: attempts,
        elapsed: Duration(microseconds: elapsedUs),
        handedOff: () => _evidence(item),
        force: _force,
      )) {
        _emit(item);
      }
      return;
    }
    // Let the same native policy compare both possible route outcomes.
    // Only the differing decisions require a live route-ledger lookup.
    final i = _items.length * 6;
    _data[i] = state.index;
    _data[i + 3] = state.index | 8;
    _data[i + 1] = _data[i + 4] = attempts;
    _data[i + 2] = _data[i + 5] = elapsedUs;
    _items.add(item);
    if (_items.length * 2 == _batch) _flush();
  }

  bool _evidence(T item) {
    _selecting = true;
    try {
      return _handedOff(item);
    } finally {
      _selecting = false;
    }
  }

  void _emit(T item) {
    _selecting = true;
    try {
      _selected(item);
    } finally {
      _selecting = false;
    }
  }

  void _flush() {
    if (_items.isEmpty) return;
    final size = _items.length * 2;
    final count = _calls!.due(_buffer!, size, _force ? 1 : 0);
    if (count < 0 || count > size) {
      throw StateError('Invalid text deadline count.');
    }
    var previous = -1;
    for (var i = 0; i < count; i++) {
      final ordinal = _data[i * 3];
      final slot = ordinal >> 1;
      if (slot <= previous || slot >= _items.length) {
        throw StateError('Invalid text deadline ordinal.');
      }
      previous = slot;
      if (ordinal.isOdd) {
        if (!_evidence(_items[slot])) continue;
      } else if (++i >= count || _data[i * 3] != ordinal + 1) {
        throw StateError('Inconsistent text handoff decision.');
      }
      _emit(_items[slot]);
    }
    _items.clear();
  }
}
