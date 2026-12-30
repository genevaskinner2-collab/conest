import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'conversation_clock.dart' show ReadClock, adjustReadClock;
import 'conversation_mutation.dart' show HistoryChange;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Pointer<Int64>, UintPtr, Int64, Uint8);
typedef _Project = int Function(Pointer<Int64>, int, int, int);
const _missing = -0x8000000000000000;
const _batch = 512;
const _header = 3;
const _scan = 1024;
const _complete = 2048;
final _project = _loadImport();
bool get nativeHistoryImportAvailable => _project != null;

_Project? _loadImport() {
  const symbol = 'conest_conversation_import_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Project>(
      symbol,
      isLeaf: true,
    );
    final page = calloc<Int64>(6);
    try {
      page.asTypedList(6).setAll(0, [_missing, _missing, _missing, 9, 15, 15]);
      if (call(page, 3, 4, 0) != (_scan | 2) ||
          page[0] != 15 ||
          page[2] != 15 ||
          call(page, 3, 4, 1) != (_scan | 1) ||
          page[1] != 9 ||
          page[2] != 8 ||
          call(page, 3, 4, 2) != _complete ||
          call(nullptr, 1, 4, 0) != -1) {
        throw StateError('History import ABI mismatch.');
      }
    } finally {
      calloc.free(page);
    }
    return call;
  }
  return null;
}

typedef _Boundary = ({DateTime? read, DateTime? first});

/// One verified direct append. The owner has checked for collisions both
/// with the previous history and within the page. A cached unread boundary
/// belongs only to the exact immutable prefix, profile and read mark.
final class HistoryImport<T extends Object> {
  HistoryImport(
    List<T> before,
    List<T> page, {
    required Object owner,
    required bool immutable,
    HistoryImport<T>? previous,
  }) : _owner = owner,
       _page = WeakReference(page),
       _prefix = immutable || before.isEmpty ? before.length : -1,
       _prior =
           immutable &&
               previous != null &&
               identical(previous._owner, owner) &&
               identical(previous.rows, before)
           ? previous._boundary
           : null,
       rows = HistoryChange.appendBatch(before, page, immutable: immutable);

  final List<T> rows;
  final Object _owner;
  final int _prefix;
  final WeakReference<List<T>> _page;
  final _Boundary? _prior;
  _Boundary? _boundary;

  bool _exact(List<T> held, List<T> page, Object owner) {
    if (_prefix < 0 ||
        !identical(_owner, owner) ||
        !identical(held, rows) ||
        !identical(_page.target, page) ||
        _prefix + page.length != rows.length) {
      return false;
    }
    for (var i = 0; i < page.length; i++) {
      if (!identical(page[i], rows[_prefix + i])) return false;
    }
    return true;
  }

  /// A later arrival on this device must remain unread even if another
  /// device supplied newer history. A mixed or untrusted import excludes
  /// its IDs across the entire list, including any old duplicates.
  static DateTime? mark<T extends Object>(
    List<T> rows,
    List<T> page, {
    HistoryImport<T>? appended,
    required Object owner,
    required DateTime? read,
    required DateTime Function(T) arrival,
    required String Function(T) id,
    required bool Function(T) outbound,
    required bool Function(T) visible,
  }) {
    if (page.isEmpty) return null;
    final batch = appended != null && appended._exact(rows, page, owner)
        ? appended
        : null;
    final prior = batch?._prior;
    final known = prior != null && prior.read == read;
    final length = batch?._prefix ?? rows.length;
    DateTime? first = known ? prior.first : null;
    final project = _project;
    late final excluded = batch == null
        ? {for (final row in page) id(row)}
        : null;
    final int? previous = read?.microsecondsSinceEpoch;
    final DateTime newest;
    final DateTime? mark;
    if (project == null) {
      // Prior libraries expose the final cutoff operation only.
      var latest = arrival(page.first);
      for (var i = 1; i < page.length; i++) {
        final at = arrival(page[i]);
        if (at.isAfter(latest)) latest = at;
      }
      newest = latest;
      if (!known && (read == null || newest.isAfter(read))) {
        for (var i = 0; i < length; i++) {
          final row = rows[i];
          if (outbound(row)) continue;
          final at = arrival(row);
          if ((read != null && !at.isAfter(read)) ||
              (first != null && !at.isBefore(first)) ||
              (batch == null && at.isAfter(newest)) ||
              excluded?.contains(id(row)) == true ||
              !visible(row)) {
            continue;
          }
          first = at;
        }
      }
      mark = adjustReadClock(
        ReadClock.importHistory,
        read,
        newest,
        edge: first,
      );
    } else {
      final extent = known || length < page.length ? page.length : length;
      final capacity = extent.clamp(1, _batch);
      final buffer = calloc<Int64>(_header + capacity);
      try {
        final data = buffer.asTypedList(_header + capacity);
        data[0] = _missing;
        data[1] = first?.microsecondsSinceEpoch ?? _missing;
        data[2] = _missing;
        DateTime? latest;
        var status = 0;
        for (var start = 0; start < page.length; start += capacity) {
          final count = (page.length - start).clamp(1, capacity);
          for (var i = 0; i < count; i++) {
            data[_header + i] = arrival(page[start + i]).microsecondsSinceEpoch;
          }
          status = project(buffer, count, previous ?? _missing, known ? 2 : 0);
          final hit = _ordinal(status, count);
          if (hit != 0) latest = arrival(page[start + hit - 1]);
        }
        newest = latest!;
        for (
          var start = 0;
          start < length && status & _scan != 0;
          start += capacity
        ) {
          final count = (length - start).clamp(1, capacity);
          for (var i = 0; i < count; i++) {
            final row = rows[start + i];
            data[_header + i] = _missing;
            if (outbound(row)) continue;
            final at = arrival(row).microsecondsSinceEpoch;
            if (at <= (previous ?? _missing) ||
                (data[1] != _missing && at >= data[1]) ||
                (batch == null && at > data[0]) ||
                excluded?.contains(id(row)) == true ||
                !visible(row)) {
              continue;
            }
            data[_header + i] = at;
          }
          status = project(buffer, count, previous ?? _missing, 1);
          final hit = _ordinal(status, count);
          if (hit != 0) first = arrival(rows[start + hit - 1]);
        }
        if (data[0] != newest.microsecondsSinceEpoch ||
            data[1] != (first?.microsecondsSinceEpoch ?? _missing)) {
          throw StateError('History import timestamps changed.');
        }
        final stamp = data[2];
        mark = stamp == _missing
            ? null
            : stamp == data[0]
            ? newest
            : DateTime.fromMicrosecondsSinceEpoch(stamp, isUtc: first!.isUtc);
      } finally {
        calloc.free(buffer);
      }
    }
    if (batch != null && (known || read == null || newest.isAfter(read))) {
      // A cutoff below the newest import always stops one microsecond
      // before the prior unread minimum. Every still-unread imported row
      // is at or after that minimum, so the exact append preserves it.
      batch._boundary = (read: mark ?? read, first: first);
    }
    return mark;
  }

  static int _ordinal(int status, int count) {
    final hit = status & (_scan - 1);
    if (status < 0 || hit > count || (status & ~(_scan - 1)) > _complete) {
      throw StateError('Invalid history import position.');
    }
    return hit;
  }
}
