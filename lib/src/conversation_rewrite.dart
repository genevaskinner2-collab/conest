part of 'conversation_mutation.dart';

typedef _RewriteNative =
    Int32 Function(
      Pointer<Uint64>,
      UintPtr,
      UintPtr,
      UintPtr,
      UintPtr,
      UintPtr,
      Uint8,
    );
typedef _Rewrite = int Function(Pointer<Uint64>, int, int, int, int, int, int);
const _rewriteHeader = 3;
const _rewriteBatch = 512;
final _rewrite = _loadRewrite();
bool get nativeHistoryRewriteAvailable => _rewrite != null;

_Rewrite? _loadRewrite() {
  const symbol = 'conest_conversation_rewrite_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_RewriteNative, _Rewrite>(
      symbol,
      isLeaf: true,
    );
    final page = calloc<Uint64>(7);
    try {
      page[4] = 1;
      if (call(page, 4, 137, 132, 3, 133, 0) != 3 ||
          page[0] != 131 ||
          page[1] != (131 << 32 | 1) ||
          page[2] != (133 << 32 | 1) ||
          page[3] != (135 << 32 | 2) ||
          call(nullptr, 0, 1, 0, 0, 1, 1) != -1) {
        throw StateError('History rewrite ABI mismatch.');
      }
    } finally {
      calloc.free(page);
    }
    return call;
  }
  return null;
}

/// Only an owner-proved immutable list reaches this path. All shared
/// backing lists end before the first removed row. A detached page table
/// keeps later branches independent, including when removing the final row.
List<T> _rewriteHistory<T extends Object>(
  _Rewrite call,
  List<T> rows,
  int first,
  bool Function(T) matches,
  T? insert,
  bool unique,
) {
  RangeError.checkValidIndex(first, rows);
  if (!matches(rows[first])) throw StateError('History position changed.');
  final total = rows.length;
  final base = rows is _Pages<T> ? rows : null;
  final prefixLength = base?._prefix.length ?? total;
  if (insert != null && first == total - 1 && first >= prefixLength) {
    return _Pages<T>.replace(rows, first, insert);
  }
  final result = _RewritePages<T>(rows, base, prefixLength);
  var cursor = first + 1;
  final capacity = unique ? 0 : (total - cursor).clamp(0, _rewriteBatch);
  final buffer = calloc<Uint64>(_rewriteHeader + capacity);
  try {
    final data = buffer.asTypedList(_rewriteHeader + capacity);
    do {
      final size = (total - cursor).clamp(0, capacity);
      for (var i = 0; i < size; i++) {
        data[_rewriteHeader + i] = matches(rows[cursor + i]) ? 1 : 0;
      }
      final count = call(
        buffer,
        size,
        total,
        first,
        prefixLength,
        cursor,
        unique ? 1 : 0,
      );
      if (count < 0 || count > size + 2) {
        throw StateError('Invalid history copy count.');
      }
      final shared = data[0];
      if (cursor == first + 1 && shared != 0) {
        if (base == null ||
            shared < prefixLength ||
            shared > first ||
            (shared - prefixLength) % _Pages._size != 0) {
          throw StateError('Invalid shared history prefix.');
        }
        result.prefix = base._prefix;
        result.pages.addAll(
          base._pages.take((shared - prefixLength) ~/ _Pages._size),
        );
      }
      final limit = unique ? total : cursor + size;
      var previous = cursor == first + 1 ? shared : cursor;
      for (var i = 1; i <= count; i++) {
        final word = data[i];
        final start = word >> 32;
        final end = start + (word & 0xffffffff);
        if (start < previous ||
            end <= start ||
            end > limit ||
            (start <= first && end > first)) {
          throw StateError('Invalid history copy span.');
        }
        result.copy(start, end);
        previous = end;
      }
      cursor = limit;
    } while (cursor < total);
  } finally {
    calloc.free(buffer);
  }
  return result.finish(insert);
}

final class _RewritePages<T extends Object> {
  _RewritePages(this.rows, this.base, this.prefixLength);
  final List<T> rows;
  final _Pages<T>? base;
  final int prefixLength;
  List<T> prefix = const [];
  final pages = <List<T>>[];
  List<T> tail = const [];
  var used = 0;

  // Use bulk copies between backing pages. After a deletion even a long
  // contiguous run can straddle two source pages at every destination.
  void copy(int start, int end) {
    final base = this.base;
    while (start < end) {
      final List<T> source;
      final int offset;
      if (base == null) {
        source = rows;
        offset = start;
      } else if (start < prefixLength) {
        source = base._prefix;
        offset = start;
      } else {
        final page = (start - prefixLength) >> _Pages._shift;
        source = page == base._pages.length ? base._tail : base._pages[page];
        offset = (start - prefixLength) & (_Pages._size - 1);
      }
      final count = (end - start)
          .clamp(0, source.length - offset)
          .clamp(0, _Pages._size - used);
      if (used == 0) tail = List<T>.filled(_Pages._size, source[offset]);
      tail.setRange(used, used + count, source, offset);
      used += count;
      start += count;
      if (used == _Pages._size) {
        pages.add(tail);
        used = 0;
      }
    }
  }

  _Pages<T> finish(T? insert) {
    final rest = used == 0 ? <T>[] : tail.sublist(0, used);
    if (insert != null) rest.add(insert);
    return _Pages<T>._(
      prefix,
      pages,
      rest,
      prefix.length + _Pages._size * pages.length + rest.length,
    );
  }
}
