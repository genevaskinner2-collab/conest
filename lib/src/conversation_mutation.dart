import 'dart:collection';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

part 'conversation_ledger.dart';
part 'conversation_rewrite.dart';

enum HistoryMutation { idle, copyAppend, shareAppend, replace, remove }

enum HistoryArrival { supplied, existing, local }

typedef _Native = Int32 Function(Int64, Int64, Uint16);
typedef _Call = int Function(int, int, int);
final _native = _load();

_Call? _load() {
  const name = 'conest_history_write_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Call>(name, isLeaf: true);
    if (call(0, -1, 0) != 17 ||
        call(64, -1, 3) != 50 ||
        call(64, 0, 17) != 11 ||
        call(64, 0, 81) != 43 ||
        call(64, 64, 0) != -1) {
      throw StateError('History mutation ABI mismatch.');
    }
    return call;
  }
  return null;
}

final class HistoryChange {
  const HistoryChange._(this.action, this.arrival, this.mirror);

  final HistoryMutation action;
  final HistoryArrival arrival;
  final bool mirror;
  bool get appends =>
      action == HistoryMutation.shareAppend ||
      action == HistoryMutation.copyAppend;

  static HistoryChange plan(
    int length,
    int found, {
    bool immutable = false,
    bool outbound = false,
    bool suppliedArrival = false,
    bool previousArrival = false,
    bool group = false,
    bool bodyChanged = false,
    bool deletionChanged = false,
    bool editChanged = false,
    bool reactionsChanged = false,
    bool remove = false,
  }) {
    final native = _native;
    if (native != null) {
      final flags =
          (group ? 1 : 0) |
          (immutable ? 2 : 0) |
          (outbound ? 4 : 0) |
          (suppliedArrival ? 8 : 0) |
          (previousArrival ? 16 : 0) |
          (bodyChanged ? 32 : 0) |
          (deletionChanged ? 64 : 0) |
          (editChanged ? 128 : 0) |
          (reactionsChanged ? 256 : 0) |
          (remove ? 512 : 0);
      final result = native(length, found, flags);
      if (result < 0 || result > 63) {
        throw StateError('Invalid history position.');
      }
      return HistoryChange._(
        HistoryMutation.values[result & 7],
        HistoryArrival.values[(result >> 3) & 3],
        result & 32 != 0,
      );
    }
    if (length < 0 ||
        found < -1 ||
        found >= length ||
        (previousArrival && found < 0)) {
      throw StateError('Invalid history position.');
    }
    final exists = found >= 0;
    final action = remove
        ? (exists ? HistoryMutation.remove : HistoryMutation.idle)
        : exists
        ? HistoryMutation.replace
        : immutable && length >= 64
        ? HistoryMutation.shareAppend
        : HistoryMutation.copyAppend;
    final arrival = remove || outbound || suppliedArrival
        ? HistoryArrival.supplied
        : previousArrival
        ? HistoryArrival.existing
        : exists
        ? HistoryArrival.supplied
        : HistoryArrival.local;
    return HistoryChange._(
      action,
      arrival,
      !remove &&
          group &&
          (!exists ||
              bodyChanged ||
              deletionChanged ||
              editChanged ||
              reactionsChanged),
    );
  }

  /// For an owner-proved immutable history only. Patch the existing ordinal
  /// without moving the row to the end or retaining a replaced message.
  static List<T> replaceOrdinal<T extends Object>(
    List<T> rows,
    int index,
    T replacement,
  ) => _Pages<T>.replace(rows, index, replacement);

  /// The import owner has excluded every prior ID and all duplicate page
  /// entries. Always detach the incoming buffer. Only a verified immutable
  /// prefix may be reused after the request owner releases its page.
  static List<T> appendBatch<T extends Object>(
    List<T> rows,
    List<T> incoming, {
    required bool immutable,
  }) {
    if (incoming.isEmpty) return immutable ? rows : List<T>.unmodifiable(rows);
    final change = plan(rows.length, -1, immutable: immutable);
    if (change.action == HistoryMutation.shareAppend) {
      return _Pages<T>.appendBatch(rows, incoming);
    }
    return UnmodifiableListView<T>([...rows, ...incoming]);
  }

  /// Patch one immutable snapshot with one page table and at most one
  /// private copy of each touched page, including its partial tail.
  static List<T> replaceOrdinals<T extends Object>(
    List<T> rows,
    Map<int, T> changes,
  ) {
    if (changes.isEmpty) return rows;
    if (changes.length == 1) {
      final entry = changes.entries.single;
      return replaceOrdinal(rows, entry.key, entry.value);
    }
    return _Pages<T>.replaceMany(rows, changes.keys, (i) => changes[i]!);
  }

  /// A whole read boundary can cover thousands of rows. Apply the
  /// selected ordinals directly to private pages, retaining no second
  /// map of the replacement messages.
  static List<T> replaceSlots<T extends Object>(
    List<T> rows,
    List<int> slots,
    T Function(int) update,
  ) {
    if (slots.isEmpty) return rows;
    if (slots.length == 1) {
      final i = RangeError.checkValidIndex(slots.single, rows);
      return replaceOrdinal(rows, i, update(i));
    }
    if (slots.length == rows.length) {
      var index = 0;
      while (index < slots.length && slots[index] == index) {
        index++;
      }
      if (index == slots.length) {
        // Nothing can be shared. Fill the replacement pages directly
        // instead of copying every old page and overwriting it.
        return _Pages<T>._generate(rows.length, update);
      }
    }
    return _Pages<T>.replaceMany(rows, slots, update);
  }

  /// Materialize one complete immutable snapshot without changing its
  /// source. A trusted append may share a prefix. Rewrites drop all
  /// duplicate IDs, including those after the first indexed hit. Only the
  /// immutable owner can supply [indexedFirst] and a complete [unique] proof.
  List<T> apply<T extends Object>(
    List<T> rows,
    bool Function(T) matches, {
    T? insert,
    int? indexedFirst,
    bool unique = false,
  }) {
    switch (action) {
      case HistoryMutation.idle:
        return rows;
      case HistoryMutation.copyAppend:
        return [...rows, insert!];
      case HistoryMutation.shareAppend:
        return _Pages<T>.append(rows, insert!);
      case HistoryMutation.replace:
      case HistoryMutation.remove:
        final call = _rewrite;
        if (call != null && indexedFirst != null && rows.length <= 0x7fffffff) {
          return _rewriteHistory(
            call,
            rows,
            indexedFirst,
            matches,
            action == HistoryMutation.replace ? insert! : null,
            unique,
          );
        }
        return [
          for (final row in rows)
            if (!matches(row)) row,
          if (action == HistoryMutation.replace) insert!,
        ];
    }
  }
}

/// Persistent pages avoid retaining any later message in earlier
/// snapshots. A pure append copies at most one short tail. A page
/// boundary copies the page references once without copying the rows.
final class _Pages<T> extends ListBase<T> {
  _Pages._(this._prefix, this._pages, this._tail, this._length);
  static const _shift = 7;
  static const _size = 1 << _shift;
  final List<T> _prefix;
  final List<List<T>> _pages;
  final List<T> _tail;
  final int _length;

  factory _Pages.append(List<T> before, T item) {
    if (before is! _Pages<T>) {
      return _Pages._(before, <List<T>>[], [item], before.length + 1);
    }
    if (before._tail.length == _size) {
      return _Pages._(
        before._prefix,
        [...before._pages, before._tail],
        [item],
        before.length + 1,
      );
    }
    final tail = List<T>.filled(before._tail.length + 1, item, growable: false);
    tail.setRange(0, before._tail.length, before._tail);
    return _Pages._(before._prefix, before._pages, tail, before.length + 1);
  }

  factory _Pages.appendBatch(List<T> before, List<T> incoming) {
    final base = before is _Pages<T> ? before : null;
    final prefix = base?._prefix ?? before;
    var pages = base?._pages ?? <List<T>>[];
    final rest = base?._tail ?? <T>[];
    final count = rest.length + incoming.length;
    final length = before.length + incoming.length;
    List<T> mixed(int size) {
      if (size == rest.length) return rest;
      final page = List<T>.filled(size, incoming.first);
      page.setRange(0, rest.length, rest);
      page.setRange(rest.length, size, incoming);
      return page;
    }

    if (count <= _size) return _Pages._(prefix, pages, mixed(count), length);
    pages = [...pages, mixed(_size)];
    var start = _size - rest.length;
    while (start + _size < incoming.length) {
      pages.add(incoming.sublist(start, start + _size));
      start += _size;
    }
    return _Pages._(prefix, pages, incoming.sublist(start), length);
  }

  factory _Pages._materialize(List<T> before) {
    final pages = <List<T>>[];
    var offset = 0;
    while (offset + _size < before.length) {
      pages.add(before.sublist(offset, offset + _size));
      offset += _size;
    }
    return _Pages._(<T>[], pages, before.sublist(offset), before.length);
  }

  factory _Pages._generate(int length, T Function(int) update) {
    final pages = <List<T>>[];
    var offset = 0;
    List<T> page(int count) =>
        List<T>.generate(count, (i) => update(offset + i), growable: false);
    while (offset + _size < length) {
      pages.add(page(_size));
      offset += _size;
    }
    return _Pages._(<T>[], pages, page(length - offset), length);
  }

  factory _Pages.replaceMany(
    List<T> before,
    Iterable<int> slots,
    T Function(int) update,
  ) {
    final share =
        before is _Pages<T> &&
        !slots.any((index) => index < before._prefix.length);
    final base = share ? before : _Pages<T>._materialize(before);
    var pages = base._pages;
    var tail = base._tail;
    for (final index in slots) {
      RangeError.checkValidIndex(index, before);
      final offset = index - base._prefix.length;
      final page = offset >> _shift;
      if (page == pages.length) {
        if (share && identical(tail, base._tail)) {
          tail = List<T>.of(tail, growable: false);
        }
        tail[offset & (_size - 1)] = update(index);
      } else {
        if (share && identical(pages, base._pages)) {
          pages = List<List<T>>.of(pages, growable: false);
        }
        if (share && identical(pages[page], base._pages[page])) {
          pages[page] = List<T>.of(pages[page], growable: false);
        }
        pages[page][offset & (_size - 1)] = update(index);
      }
    }
    return _Pages._(base._prefix, pages, tail, base.length);
  }

  factory _Pages.replace(List<T> before, int index, T replacement) {
    RangeError.checkValidIndex(index, before);
    if (before is! _Pages<T> || index < before._prefix.length) {
      // The first edit to a decoded prefix pays for paging it once. Later
      // edits copy only the page table and a single affected 128-row page.
      final base = _Pages<T>._materialize(before);
      final slot = index >> _shift;
      final page = slot < base._pages.length ? base._pages[slot] : base._tail;
      page[index & (_size - 1)] = replacement;
      return base;
    }
    final offset = index - before._prefix.length;
    final page = offset >> _shift;
    var pages = before._pages;
    var tail = before._tail;
    if (page == pages.length) {
      tail = List<T>.of(tail, growable: false);
      tail[offset & (_size - 1)] = replacement;
    } else {
      pages = List<List<T>>.of(pages, growable: false);
      final changed = List<T>.of(pages[page], growable: false);
      changed[offset & (_size - 1)] = replacement;
      pages[page] = changed;
    }
    return _Pages._(before._prefix, pages, tail, before.length);
  }

  @override
  int get length => _length;

  @override
  T operator [](int index) {
    RangeError.checkValidIndex(index, this);
    final offset = index - _prefix.length;
    if (offset < 0) return _prefix[index];
    final page = offset >> _shift;
    return (page == _pages.length ? _tail : _pages[page])[offset & (_size - 1)];
  }

  @override
  set length(int value) => throw UnsupportedError('Immutable history.');

  @override
  void operator []=(int index, T value) =>
      throw UnsupportedError('Immutable history.');
}
