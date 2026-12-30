import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _OrderNative = Int32 Function(Pointer<Int64>, Pointer<Uint32>, UintPtr);
typedef _OrderDart = int Function(Pointer<Int64>, Pointer<Uint32>, int);

typedef _TiesNative =
    Int32 Function(
      Pointer<Uint16>,
      UintPtr,
      Pointer<Uint32>,
      Pointer<Uint32>,
      UintPtr,
    );
typedef _TiesDart =
    int Function(Pointer<Uint16>, int, Pointer<Uint32>, Pointer<Uint32>, int);
typedef _Backend = ({_OrderDart order, _TiesDart? ties});

const _duplicate = 1 << 31;
const _maxIdUnits = 1 << 20;
const _excluded = -0x8000000000000000;
const _ties = 1 << 29;
final _native = _load();

_Backend? _load() {
  const symbol = 'conest_history_order_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_OrderNative, _OrderDart>(symbol);
    final timestamps = calloc<Int64>(4);
    final ordinals = calloc<Uint32>(4);
    try {
      timestamps.asTypedList(4).setAll(0, [1, _excluded, 5, 1]);
      if (call(timestamps, ordinals, 4) != (_ties | 3) ||
          ordinals[0] != 2 ||
          ordinals[1] != 0 ||
          ordinals[2] != 3) {
        throw StateError('History order ABI mismatch.');
      }
    } finally {
      calloc.free(ordinals);
      calloc.free(timestamps);
    }
    const ties = 'conest_history_ties_v1';
    if (!library.providesSymbol(ties)) return (order: call, ties: null);
    final resolve = library.lookupFunction<_TiesNative, _TiesDart>(ties);
    final probe = Uint32List.fromList([0, 1, 2]);
    final flags = Uint8List(3);
    _sortIds(resolve, ['a', 'b', 'a'], 3, probe, flags);
    if (probe[0] != 1 ||
        probe[1] != 0 ||
        probe[2] != 2 ||
        flags[0] != 0 ||
        flags[1] != 0 ||
        flags[2] != 2) {
      throw StateError('History tie ABI mismatch.');
    }
    return (order: call, ties: resolve);
  }
  return null;
}

// One bounded allocation per touched run. Both inputs and results use
// run-relative ordinals so appends never invalidate an already resolved run.
void _sortIds(
  _TiesDart resolve,
  List<String> ids,
  int length,
  Uint32List order,
  Uint8List flags,
) {
  final n = ids.length;
  final ends = calloc<Uint32>(2 * n + ((length + 1) >> 1));
  try {
    final positions = ends + n;
    final text = (positions + n).cast<Uint16>();
    final words = text.asTypedList(length);
    var offset = 0;
    for (var i = 0; i < n; i++) {
      final key = ids[i];
      for (var j = 0; j < key.length; j++) {
        words[offset++] = key.codeUnitAt(j);
      }
      ends[i] = offset;
    }
    if (resolve(text, length, ends, positions, n) != n ||
        (positions[0] & _duplicate) != 0) {
      throw StateError('Invalid native history run.');
    }
    // Validate the full permutation before modifying the cached order.
    for (var i = 0; i < n; i++) {
      final position = positions[i] & ~_duplicate;
      if (position >= n || ends[position] == 0xffffffff) {
        throw StateError('Invalid native history permutation.');
      }
      ends[position] = 0xffffffff;
    }
    final original = ends.asTypedList(n)..setAll(0, order);
    for (var i = 0; i < n; i++) {
      final value = positions[i];
      order[i] = original[value & ~_duplicate];
      flags[i] = (value & _duplicate) == 0 ? 0 : 2;
    }
  } finally {
    calloc.free(ends);
  }
}

final class _Projection<T extends Object> {
  _Projection(List<T> rows, this.order, this.floor, this.ties)
    : indexed = rows.length,
      owner = WeakReference(rows);

  final int indexed;
  WeakReference<List<T>> owner;
  final Uint32List order;
  final int? floor;
  // 1 joins this row to the next before sorting. 2 marks a resolved repeat.
  final Uint8List? ties;

  // Only an ordinal, never a peer, id or timestamp. Several peers may
  // consume the same source, so each request must prove its own cursor.
  int lookahead = 0;
}

/// Bounded, per-controller order for direct, Saved and group history pages.
/// Only immutable facts belong in [timestamp]. Null excludes a row from both
/// digests and pages. Membership, preferences, windows and cursors stay live.
final class HistoryOrder<T extends Object> {
  HistoryOrder({
    required this.timestamp,
    required this.id,
    this.enabled = const bool.fromEnvironment(
      'CONEST_HISTORY_ORDER',
      defaultValue: true,
    ),
  });

  final int? Function(T) timestamp;
  final String Function(T) id;
  final bool enabled;
  static const _minRows = 512;
  static const _maxRows = 100000;
  static const _maxSources = 8;
  static const _pageWithLookahead = 51;
  static const _maxPending = _pageWithLookahead;
  static bool get isNative => _native != null;
  static bool get hasNativeTies => _native?.ties != null;

  // Eight 100,000-entry arrays of at most five bytes per row. No per-row
  // timestamps, ids, bodies or strong conversation references survive a call.
  final _sources = <_Projection<T>>[];

  // Keep the most recent short page separate. A burst of small chats must
  // never evict a 100,000-row order. At most 511 ordinals and tie flags.
  _Projection<T>? _short;

  void clear() {
    _sources.clear();
    _short = null;
  }

  /// Only delivery state and route metadata changed. Identifiers, timing
  /// keys, filters and ordinals are identical even for pending appends.
  void receipted(List<T> previous, List<T> next) {
    if (previous.length != next.length) return;
    final short = _short;
    if (short != null && identical(short.owner.target, previous)) {
      short.owner = WeakReference(next);
      return;
    }
    for (final item in _sources) {
      if (identical(item.owner.target, previous)) {
        item.owner = WeakReference(next);
      }
    }
  }

  /// Transfer an existing order only when the controller has proved a pure
  /// append between immutable lists. Never call row getters during mutation.
  void appended(List<T> previous, List<T> next) {
    for (var i = _sources.length - 1; i >= 0; i--) {
      final item = _sources[i];
      if (!identical(item.owner.target, previous)) continue;
      if (next.length == previous.length + 1 &&
          next.length <= _maxRows &&
          next.length - item.indexed <= _maxPending) {
        item.owner = WeakReference(next);
      } else {
        _sources.removeAt(i);
      }
      return;
    }
  }

  // Check pending rows at selection time against the original floor. Only
  // strictly newer timestamps can precede the old order without merging
  // or invalidating an equal-time run. A miss takes the normal cold path.
  _Projection<T>? _extend(List<T> rows, _Projection<T> item) {
    final order = item.order;
    final ties = item.ties;
    final floor = item.floor;
    int? newest;
    if (order.isNotEmpty) {
      newest = timestamp(rows[order.first]);
      if (newest == null) return null;
    }
    final added = <int>[];
    for (var i = item.indexed; i < rows.length; i++) {
      final at = timestamp(rows[i]);
      if (at == null || (floor != null && at <= floor)) continue;
      if (at == _excluded || (newest != null && at <= newest)) return null;
      newest = at;
      added.add(i);
    }
    if (added.isEmpty) return _Projection(rows, order, floor, ties);

    // Keep spare slots before both views for subsequent appends. Their
    // prefixes start zeroed and neither buffer can exceed the row cap.
    final count = added.length;
    final length = order.length + count;
    final available = order.offsetInBytes ~/ Uint32List.bytesPerElement;
    final Uint32List result;
    final Uint8List? flags;
    if (available >= count) {
      final start = available - count;
      result = Uint32List.view(
        order.buffer,
        start * Uint32List.bytesPerElement,
        length,
      );
      flags = ties == null ? null : Uint8List.view(ties.buffer, start, length);
    } else {
      final spare = (_maxRows - rows.length).clamp(0, _maxPending);
      result = Uint32List.sublistView(Uint32List(spare + length), spare)
        ..setRange(count, length, order);
      flags = ties == null
          ? null
          : (Uint8List.sublistView(Uint8List(spare + length), spare)
              ..setRange(count, length, ties));
    }
    for (var i = 0; i < count; i++) {
      result[i] = added[count - 1 - i];
    }
    return _Projection(rows, result, floor, flags);
  }

  _Projection<T>? _projection(
    List<T> rows,
    int? oldest, {
    required bool cachedOnly,
  }) {
    for (var i = _sources.length - 1; i >= 0; i--) {
      final item = _sources[i];
      final source = item.owner.target;
      if (source == null) {
        _sources.removeAt(i);
      } else if (identical(source, rows)) {
        // A wider permission or an earlier clock needs the older rows too.
        final floor = item.floor;
        if (floor != null && (oldest == null || oldest < floor)) {
          if (cachedOnly) return null;
          _sources.removeAt(i);
          break;
        }
        if (item.indexed != rows.length) {
          _sources.removeAt(i);
          final next = _extend(rows, item);
          if (next == null) break;
          return _remember(next);
        }
        if (i != _sources.length - 1) _sources.add(_sources.removeAt(i));
        return item;
      }
    }
    if (cachedOnly) return null;
    return _remember(_build(rows, oldest));
  }

  _Projection<T> _remember(_Projection<T> item) {
    if (_sources.length == _maxSources) _sources.removeAt(0);
    _sources.add(item);
    return item;
  }

  _Projection<T>? _shortPage(List<T> rows, int? oldest, int? before) {
    if (!hasNativeTies) return null;
    final held = _short;
    if (held != null && identical(held.owner.target, rows)) {
      final floor = held.floor;
      if (floor == null || (oldest != null && oldest >= floor)) return held;
    }
    // A cold continuation may need only the last few rows. A sparse
    // source may need no order at all. In either case keep the bounded
    // scan, which still checks every interior row regardless of its order.
    if (before != null) return null;
    bool eligible(T row) {
      final at = timestamp(row);
      return at != null && (oldest == null || at > oldest);
    }

    if (!eligible(rows.first) && !eligible(rows.last)) return null;
    final built = _build(rows, oldest);
    if (built.order.length >= _pageWithLookahead) _short = built;
    return built;
  }

  // Only an equal-time run touched by a page or its cursor needs ids.
  // Resolve the entire run once, even when the cursor lands in its middle.
  // String.compareTo preserves UTF-16 order. For duplicate (time, id) keys
  // the original first occurrence wins.
  void _resolve(List<T> rows, _Projection<T> index, int position) {
    final ties = index.ties;
    if (ties == null) return;
    final order = index.order;
    var start = position;
    while (start > 0 && ties[start - 1] == 1) {
      start--;
    }
    var end = position + 1;
    while (ties[end - 1] == 1) {
      end++;
    }
    if (end > start + 1) {
      final run = Uint32List.sublistView(order, start, end);
      final resolve = _native?.ties;
      if (resolve != null) {
        final ids = <String>[];
        var units = 0;
        for (final ordinal in run) {
          final key = id(rows[ordinal]);
          units += key.length;
          if (units > _maxIdUnits) break;
          ids.add(key);
        }
        if (units <= _maxIdUnits) {
          _sortIds(
            resolve,
            ids,
            units,
            run,
            Uint8List.sublistView(ties, start, end),
          );
          return;
        }
      }
      // An older library or an oversized id run still uses UTF-16 ordering.
      run.sort((left, right) {
        final byId = id(rows[right]).compareTo(id(rows[left]));
        return byId != 0 ? byId : left.compareTo(right);
      });
      ties[start] = 0;
      for (var i = start + 1; i < end; i++) {
        ties[i] = id(rows[order[i]]) == id(rows[order[i - 1]]) ? 2 : 0;
      }
    }
  }

  int _after(
    List<T> rows,
    _Projection<T> index,
    int low,
    int before,
    String key,
  ) {
    final order = index.order;
    var high = order.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      final time = timestamp(rows[order[middle]])!;
      if (time == before) _resolve(rows, index, middle);
      if (time > before ||
          (time == before && id(rows[order[middle]]).compareTo(key) >= 0)) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  _Projection<T> _build(List<T> rows, int? oldest) {
    final n = rows.length;
    final times = calloc<Int64>(n);
    final ordinals = calloc<Uint32>(n);
    try {
      final values = times.asTypedList(n);
      var eligible = 0;
      for (var i = 0; i < n; i++) {
        final at = timestamp(rows[i]);
        if (at == null || (oldest != null && at <= oldest)) {
          values[i] = _excluded;
        } else {
          eligible++;
          values[i] = at;
        }
      }
      final reply = _native!.order(times, ordinals, n);
      if ((reply & ~_ties) != eligible) {
        throw StateError('Invalid native history projection.');
      }
      final order = Uint32List.fromList(ordinals.asTypedList(eligible));
      Uint8List? ties;
      if ((reply & _ties) != 0) {
        ties = Uint8List(eligible);
        for (var i = 1; i < eligible; i++) {
          if (values[order[i - 1]] == values[order[i]]) ties[i - 1] = 1;
        }
      }
      return _Projection(rows, order, oldest, ties);
    } finally {
      calloc.free(ordinals);
      calloc.free(times);
    }
  }

  /// One chronological join for distinct timestamps. Equal-key sort is
  /// unstable on the host. Reproduce the deployed order for each successive
  /// absorbed chat when a tie exists, including a duplicate-only addition.
  List<T> join(List<T> rows, List<int> cuts) {
    if (cuts.isEmpty || cuts.last != rows.length) {
      throw ArgumentError.value(cuts, 'cuts');
    }
    if (enabled &&
        rows.length >= _minRows &&
        rows.length <= _maxRows &&
        isNative) {
      final result = _build(rows, null);
      if (result.order.length != rows.length) {
        throw StateError('A conversation join cannot exclude rows.');
      }
      if (result.ties == null) {
        return List<T>.generate(
          rows.length,
          (i) => rows[result.order[rows.length - 1 - i]],
          growable: false,
        );
      }
    }
    int compare(T a, T b) => timestamp(a)!.compareTo(timestamp(b)!);
    if (cuts.length == 1) return rows..sort(compare);
    final joined = <T>[];
    for (final end in cuts) {
      joined.addAll(rows.getRange(joined.length, end));
      joined.sort(compare);
    }
    return joined;
  }

  /// Newest eligible rows strictly older than the cursor and strictly
  /// newer than [oldest]. The page caller requests one extra row to decide
  /// whether to continue. Digests truncate before deduplicating ids.
  /// [cachedOnly] lets a digest try an existing order before scanning for
  /// overflow. A miss leaves a narrower projection available to other pages.
  /// Null selects the caller's existing compatibility path.
  List<T>? select(
    List<T> rows, {
    required bool immutable,
    required int limit,
    required bool distinct,
    int? oldest,
    int? before,
    String beforeId = '',
    bool cachedOnly = false,
  }) {
    if (!enabled ||
        !immutable ||
        (cachedOnly && _sources.isEmpty) ||
        (rows.length < _minRows &&
            (cachedOnly ||
                !distinct ||
                limit != _pageWithLookahead ||
                rows.length <= limit)) ||
        rows.length > _maxRows ||
        limit <= 0 ||
        limit > 512 ||
        !isNative) {
      return null;
    }
    final index = rows.length < _minRows
        ? _shortPage(rows, oldest, before)
        : _projection(rows, oldest, cachedOnly: cachedOnly);
    if (index == null) return null;
    final order = index.order;
    var low = 0;
    if (before != null) {
      final next = index.lookahead;
      if (next != 0) {
        final last = rows[order[next - 1]];
        if (timestamp(last) == before && id(last) == beforeId) {
          low = next;
        }
      }
      // Partial pages, concurrent readers and delayed retries can all
      // supply a different cursor. Seek the exact exclusive boundary.
      if (low == 0) low = _after(rows, index, 0, before, beforeId);
    }
    final page = <T>[];
    for (var i = low; i < order.length && page.length < limit; i++) {
      final time = timestamp(rows[order[i]])!;
      if (oldest != null && time <= oldest) break;
      _resolve(rows, index, i);
      final row = rows[order[i]];
      if (distinct && index.ties?[i] == 2) {
        // A malformed snapshot can contain thousands of the same key.
        // Skip the entire run, retaining the original first occurrence.
        i = _after(rows, index, i + 1, time, id(row)) - 1;
        continue;
      }
      page.add(row);
      // The final distinct candidate is the caller's lookahead. Its
      // predecessor is guaranteed to have the previous distinct key.
      if (distinct && page.length == limit && limit > 1) index.lookahead = i;
    }
    return page;
  }
}
