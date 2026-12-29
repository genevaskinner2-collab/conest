import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int64 Function(Pointer<Uint16>, UintPtr, Pointer<Uint32>, UintPtr, UintPtr);
typedef _Search = int Function(Pointer<Uint16>, int, Pointer<Uint32>, int, int);
const _maxTerms = 32;
const _maxQuery = 2048;
const _maxText = 16384;
const _maxRows = 63;
const _headers = _maxTerms + _maxRows;
final _native = _load();

_Search? _load() {
  const name = 'conest_conversation_search_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final search = library.lookupFunction<_Native, _Search>(name);
    final ends = calloc<Uint32>(8);
    final text = (ends + 5).cast<Uint16>();
    try {
      ends.asTypedList(5).setAll(0, [1, 2, 4, 5, 6]);
      text.asTypedList(6).setAll(0, [1, 2, 2, 1, 1, 2]);
      if (search(text, 6, ends, 2, 3) != 1 ||
          search(text, 5, ends, 2, 3) != -1) {
        throw StateError('Conversation search ABI mismatch.');
      }
    } finally {
      calloc.free(ends);
    }
    return search;
  }
  return null;
}

/// One local scan in display order. Terms use the dialog's existing Unicode
/// lowercasing. The caller retains messages and cancels work between batches.
/// Only one bounded scratch allocation is needed, independent of history size.
final class ConversationSearch {
  ConversationSearch(List<String> terms) : _terms = List.unmodifiable(terms) {
    if (terms.isEmpty || terms.length > _maxTerms) return;
    for (final term in terms) {
      _query += term.length;
      if (term.isEmpty || _query > _maxQuery) return;
    }
    if (_native == null) return;
    _ends = calloc<Uint32>(_headers + (_maxQuery + _maxText) ~/ 2);
    _text = (_ends + _headers).cast<Uint16>();
    _words = _text.asTypedList(_maxQuery + _maxText);
    for (var i = 0; i < terms.length; i++) {
      _append(terms[i], i);
    }
  }

  final List<String> _terms;
  Pointer<Uint32> _ends = nullptr;
  late final Pointer<Uint16> _text;
  late final Uint16List _words;
  int _query = 0;
  int _used = 0;
  int _count = 0;
  int _included = 0;

  bool get isNative => _ends != nullptr;
  bool get full =>
      _count == _maxRows || (isNative && _used - _query == _maxText);

  void _append(String value, int field) {
    for (var i = 0; i < value.length; i++) {
      _words[_used++] = value.codeUnitAt(i);
    }
    _ends[field] = _used;
  }

  /// A null input is a retained server hit that must be included exactly
  /// where it occurs locally, even if its displayed text has since changed.
  void add(String? value) {
    if (full) throw StateError('Consume the previous search batch first.');
    final text = value?.toLowerCase();
    if (isNative &&
        text != null &&
        text.length <= _maxText - (_used - _query)) {
      _append(text, _terms.length + _count);
    } else {
      // Legacy libraries and long queries or bodies keep the original match
      // semantics. Empty rows preserve their ordinals in the native mask.
      if (text == null || _terms.every(text.contains)) _included |= 1 << _count;
      if (isNative) _ends[_terms.length + _count] = _used;
    }
    _count++;
  }

  /// Bit i is the match result for the i-th input to this batch.
  int take() {
    var mask = _included;
    if (isNative && _used > _query) {
      final result = _native!(_text, _used, _ends, _terms.length, _count);
      if (result < 0 || (result >> _count) != 0) {
        throw StateError('Invalid native conversation search result.');
      }
      mask |= result;
    }
    _count = 0;
    _included = 0;
    _used = _query;
    return mask;
  }

  void dispose() {
    if (!isNative) return;
    calloc.free(_ends);
    _ends = nullptr;
  }
}

/// Match complete body or filename fields in descending timeline order.
/// Two matching fields on one row still contribute a single result, even if
/// the row straddles native batches. No allocation proportional to history.
List<T> searchTimeline<T>(
  List<T> timeline,
  String query, {
  required int limit,
  required String Function(T) body,
  required String? Function(T) fileName,
}) {
  final normalized = query.trim().toLowerCase();
  if (timeline.isEmpty || limit <= 0 || normalized.isEmpty) return <T>[];
  final search = ConversationSearch(normalized.split(RegExp(r'\s+')));
  try {
    final results = <T>[];
    final rows = <int>[];
    var lastMatch = -1;
    void flush() {
      var mask = search.take();
      for (var i = 0; mask != 0 && results.length < limit; i++, mask >>= 1) {
        if (mask.isOdd && rows[i] != lastMatch) {
          lastMatch = rows[i];
          results.add(timeline[lastMatch]);
        }
      }
      rows.clear();
    }

    void add(String value, int i) {
      if (value.isEmpty) return;
      rows.add(i);
      search.add(value);
      if (search.full) flush();
    }

    for (var i = timeline.length - 1; i >= 0 && results.length < limit; i--) {
      final row = timeline[i];
      add(body(row), i);
      if (lastMatch == i || results.length == limit) continue;
      final file = fileName(row);
      if (file != null) add(file, i);
    }
    if (rows.isNotEmpty) flush();
    return results;
  } finally {
    search.dispose();
  }
}
