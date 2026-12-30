import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'conversation_read.dart' show ReadSelection;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef OrderedReadFact = ({int created, int? arrival, String sender});
typedef _Native =
    Int32 Function(Pointer<Int64>, UintPtr, Int64, Int64, Int64, Uint8);
typedef _Call = int Function(Pointer<Int64>, int, int, int, int, int);
const _missing = -0x8000000000000000;
const _batch = 512;
const _width = 3;
const _header = 2;
final _call = _load();
bool get nativeOrderedReadAvailable => _call != null;

final class _Sender {
  _Sender(this.id);
  final String id;
  int first = -1;
  int latest = -1;
}

_Call? _load() {
  const symbol = 'conest_conversation_ordered_read_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    final page = malloc<Int64>(11);
    try {
      page.asTypedList(11).setAll(0, [_missing, 0, 7, 3, 0, 8, 4, 1, 7, 5, 0]);
      if (call(page, 3, 0, 9, 8, 1) != 2 ||
          page[0] != 5 ||
          page[1] != 3 ||
          page[2] != 2 ||
          page[5] != 1 ||
          call(nullptr, 1, 0, 9, 8, 1) != -1) {
        throw StateError('Ordered read ABI mismatch.');
      }
    } finally {
      malloc.free(page);
    }
    return call;
  }
  return null;
}

/// Read the exact visible prefix after resolving timeline ties. If another
/// device sent only a timestamp, the local watermark is independent of
/// storage order and that device already owns the peer receipts.
ReadSelection<T> selectOrderedRead<T extends Object>(
  List<T> rows, {
  required int length,
  required int? previous,
  required int now,
  required int? throughAt,
  required bool unrestricted,
  required bool receipts,
  required OrderedReadFact Function(T) facts,
}) {
  RangeError.checkValueInInterval(length, 0, rows.length, 'length');
  if (unrestricted && throughAt != null) {
    throw ArgumentError('An unrestricted read has no timestamp cutoff.');
  }
  final newest = <String, T>{};
  T? last;
  int? mark = unrestricted ? now : null;
  final call = _call;
  if (length == 0 ||
      unrestricted && !receipts ||
      (previous != null && previous >= now)) {
    return (
      mark: previous != null && previous >= now ? null : mark,
      newest: newest,
      through: null,
    );
  }
  if (call == null) {
    // Older images know only the unordered primary-key projection.
    for (var i = 0; i < length; i++) {
      final row = rows[i];
      final fact = facts(row);
      final arrival = fact.arrival;
      if (arrival == null ||
          (previous != null && arrival <= previous) ||
          (throughAt != null && fact.created > throughAt)) {
        continue;
      }
      if (receipts) {
        newest[fact.sender] = row;
        last = row;
      }
      if (mark == null || arrival > mark) mark = arrival;
    }
    if (mark != null && mark > now) mark = now;
  } else {
    final capacity = length.clamp(1, _batch);
    final words = _header + _width * capacity;
    final page = malloc<Int64>(words);
    try {
      final data = page.asTypedList(words);
      data[0] = mark ?? _missing;
      data[1] = 0;
      final slots = <String, _Sender>{};
      final order = <_Sender>[];
      final senders = receipts ? List<_Sender?>.filled(capacity, null) : null;
      for (var start = 0; start < length; start += capacity) {
        final size = (length - start).clamp(1, capacity);
        for (var i = 0; i < size; i++) {
          final fact = facts(rows[start + i]);
          final index = _header + _width * i;
          data[index] = fact.created;
          data[index + 1] = fact.arrival ?? _missing;
          if (senders == null || fact.arrival == null) {
            data[index + 2] = 0;
          } else {
            final sender = slots[fact.sender] ??= _Sender(fact.sender);
            senders[i] = sender;
            if (sender.first < start) sender.first = start + i;
            data[index + 2] = sender.first - start;
          }
        }
        final prior = data[0];
        final count = call(
          page,
          size,
          previous ?? _missing,
          now,
          throughAt ?? _missing,
          receipts ? 1 : 0,
        );
        final through = data[1];
        if (count < 0 ||
            count > size ||
            count > slots.length ||
            data[0] < prior ||
            data[0] > now ||
            through < 0 ||
            through > size ||
            (count == 0) != (through == 0)) {
          throw StateError('Invalid ordered read page.');
        }
        if (through != 0) last = rows[start + through - 1];
        for (var i = 0; i < count; i++) {
          final ordinal = data[_header + _width * i];
          if (ordinal < 0 || ordinal >= through) {
            throw StateError('Invalid ordered read sender.');
          }
          final sender = senders![ordinal]!;
          if (sender.latest < 0) order.add(sender);
          sender.latest = start + ordinal;
        }
        // Reuse a sender across pages. A large historical roster drains
        // periodically to bound temporary references. Replacing an existing
        // map value retains the sender's first eligible insertion order.
        if (slots.length >= 4096 || start + size == length) {
          for (final sender in order) {
            newest[sender.id] = rows[sender.latest];
          }
          slots.clear();
          order.clear();
        }
      }
      mark = data[0] == _missing ? null : data[0];
    } finally {
      malloc.free(page);
    }
  }
  return (mark: mark, newest: newest, through: last);
}
