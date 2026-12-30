import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'conversation_preview.dart' show ConversationFact;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Pointer<Int64>, Pointer<Uint32>, UintPtr);
typedef _Timeline = int Function(Pointer<Int64>, Pointer<Uint32>, int);
final _timeline = _load();

_Timeline? _load() {
  const name = 'conest_history_timeline_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Timeline>(name);
    final facts = calloc<Int64>(8);
    try {
      final order = (facts + 6).cast<Uint32>();
      facts.asTypedList(6).setAll(0, [1, 0, 0, 1, 1, -1]);
      if (call(facts, order, 3) != 2 || order[0] != 2 || order[1] != 0) {
        throw StateError('Timeline ordinal ABI mismatch.');
      }
      facts[5] = 0;
      if (call(facts, order, 3) != -2 || call(facts, order, 0) != -1) {
        throw StateError('Timeline comparison ABI mismatch.');
      }
    } finally {
      calloc.free(facts);
    }
    return call;
  }
  return null;
}

bool get nativeTimelineAvailable => _timeline != null;

final class _HistoryView<T> extends ListBase<T> {
  _HistoryView(this.rows, this.positions);

  final List<T> rows;
  final Uint32List positions;

  @override
  int get length => positions.length;
  @override
  T operator [](int index) => rows[positions[index]];
  @override
  set length(int value) => throw UnsupportedError('Immutable timeline.');
  @override
  void operator []=(int index, T value) =>
      throw UnsupportedError('Immutable timeline.');
}

final class _Index<T extends Object> {
  _Index(List<T> rows, this.group, this.positions)
    : source = WeakReference(rows);
  final WeakReference<List<T>> source;
  final bool group;
  final Uint32List positions;

  List<T> view(List<T> rows) =>
      UnmodifiableListView(_HistoryView(rows, positions));
}

/// A profile keeps at most eight weakly held histories and 512 KiB of
/// ordinal arrays. Views keep their source alive only while a panel uses
/// them. No callback, contact or message is owned by this cache.
final class HistoryTimeline<T extends Object> {
  static const _largest = 100000;
  static const _entries = 131072;
  static const _histories = 8;
  final _indexes = <_Index<T>>[];

  /// The controller changed delivery metadata without changing ordinals,
  /// filters or ordering keys. Open views still own their old backing list.
  void receipted(List<T> before, List<T> next) {
    if (before.length != next.length) return;
    for (var i = 0; i < _indexes.length; i++) {
      final old = _indexes[i];
      if (identical(old.source.target, before)) {
        _indexes[i] = _Index(next, old.group, old.positions);
      }
    }
  }

  List<T>? view(
    List<T> rows, {
    required bool immutable,
    required bool group,
    required ConversationFact? Function(T) facts,
    required Comparator<T> compare,
  }) {
    if (!immutable || rows.isEmpty || rows.length > _largest) return null;
    var retained = 0;
    for (var i = _indexes.length - 1; i >= 0; i--) {
      final entry = _indexes[i];
      final source = entry.source.target;
      if (source == null) {
        _indexes.removeAt(i);
      } else if (identical(source, rows) && entry.group == group) {
        if (i != _indexes.length - 1) _indexes.add(_indexes.removeAt(i));
        return entry.view(rows);
      } else {
        retained += entry.positions.length;
      }
    }
    final positions = _build(rows, facts, compare);
    while (_indexes.length >= _histories ||
        retained + positions.length > _entries) {
      retained -= _indexes.removeAt(0).positions.length;
    }
    final entry = _Index(rows, group, positions);
    _indexes.add(entry);
    return entry.view(rows);
  }

  Uint32List _build(
    List<T> rows,
    ConversationFact? Function(T) facts,
    Comparator<T> compare,
  ) {
    final order = strictOrder(rows, facts);
    if (order != null) return order;
    // The deployed sort is unstable on equal keys. Start from exactly
    // the same filtered input and use the application's full comparator.
    final visible = [
      for (var i = 0; i < rows.length; i++)
        if (facts(rows[i]) != null) i,
    ]..sort((a, b) => compare(rows[a], rows[b]));
    return Uint32List.fromList(visible);
  }

  /// A subset can reuse the native order only if its keys are distinct.
  /// On a tie the caller must sort the entire visible timeline first.
  static Uint32List? strictOrder<T>(
    List<T> rows,
    ConversationFact? Function(T) facts,
  ) {
    final native = _timeline;
    final n = rows.length;
    if (native != null && n > 0 && n <= _largest) {
      final buffer = calloc<Int64>(2 * n + ((n + 1) >> 1));
      try {
        final data = buffer.asTypedList(n * 2);
        final positions = (buffer + n * 2).cast<Uint32>();
        var visible = 0;
        for (var i = 0; i < n; i++) {
          final row = facts(rows[i]);
          if (row == null) continue;
          data[i * 2] = row.order.index + 1;
          data[i * 2 + 1] = row.key;
          visible++;
        }
        final size = native(buffer, positions, n);
        if (size == visible) {
          final order = positions.asTypedList(size);
          // Strict ascending keys prove distinct positions. A matching
          // count proves coverage without a second per-row bitmap.
          int? last;
          int? mode;
          for (final index in order) {
            if (index >= n ||
                data[index * 2] == 0 ||
                (mode != null && data[index * 2] != mode) ||
                (last != null && data[index * 2 + 1] <= last)) {
              throw StateError('Invalid native timeline order.');
            }
            mode = data[index * 2];
            last = data[index * 2 + 1];
          }
          return Uint32List.fromList(order);
        }
        if (size != -2) throw StateError('Invalid native timeline count.');
      } finally {
        calloc.free(buffer);
      }
    }
    return null;
  }
}
