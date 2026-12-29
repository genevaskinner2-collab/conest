import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Pointer<Int64>, Uint8, Int64, Int64, Uint8);
typedef _Call = int Function(Pointer<Int64>, int, int, int, int);
typedef _Reader = ({String chat, String device, bool group});

const _limit = 8;
const _slots = 2 * _limit;
final _native = _load();

_Call? _load() {
  const name = 'conest_read_through_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Call>(name, isLeaf: true);
    final pairs = calloc<Int64>(_slots);
    try {
      if (call(pairs, 0, 100, -2, 1) != 1 ||
          call(pairs, 1, 80, 0, 1) != 2 ||
          call(pairs, 2, 90, -1, 0) != 0 ||
          call(pairs, 2, 80, 0, 0) != 1 ||
          call(pairs, _limit + 1, 0, 0, 1) != -1) {
        throw StateError('Read receipt ABI mismatch.');
      }
    } finally {
      calloc.free(pairs);
    }
    return call;
  }
  return null;
}

/// Delivery and read timestamps are comparable only on the same device.
/// Keep complete observations, keyed independently of ID punctuation.
final class ReadThrough {
  final _byReader = <_Reader, _Observations>{};

  void clear() => _byReader.clear();

  void note(
    String chat,
    String device,
    DateTime through,
    DateTime signed, {
    bool group = false,
  }) {
    final key = (chat: chat, device: device, group: group);
    final points = _byReader.remove(key) ?? _Observations();
    points.apply(through, signed, insert: true);
    _byReader[key] = points;
    if (_byReader.length > 1024) _byReader.remove(_byReader.keys.first);
  }

  bool covers(
    String chat,
    String device,
    DateTime created,
    DateTime arrived, {
    bool group = false,
  }) =>
      _byReader[(chat: chat, device: device, group: group)]?.apply(
        created,
        arrived,
        insert: false,
      ) ??
      false;
}

final class _Observations {
  final _rows = Int64List(_slots);
  int _count = 0;

  bool apply(DateTime message, DateTime receipt, {required bool insert}) {
    final created = message.microsecondsSinceEpoch;
    final sent = receipt.microsecondsSinceEpoch;
    final native = _native;
    if (native != null) {
      final ptr = calloc<Int64>(_slots);
      try {
        final words = ptr.asTypedList(_slots);
        words.setRange(0, _count * 2, _rows);
        final result = native(ptr, _count, created, sent, insert ? 1 : 0);
        if (!insert && (result == 0 || result == 1)) return result == 1;
        if (!insert || result < 1 || result > _limit) {
          throw StateError('Invalid read receipt result.');
        }
        _count = result;
        _rows.setRange(0, result * 2, words);
        return true;
      } finally {
        calloc.free(ptr);
      }
    }

    // Compatibility for devices whose native library predates paired reads.
    for (var i = 0; i < _count * 2; i += 2) {
      if (_rows[i] >= created && _rows[i + 1] >= sent) return true;
    }
    if (!insert) return false;
    var kept = 0;
    for (var i = 0; i < _count * 2; i += 2) {
      if (_rows[i] > created || _rows[i + 1] > sent) {
        _rows[kept++] = _rows[i];
        _rows[kept++] = _rows[i + 1];
      }
    }
    if (kept == _slots) {
      kept -= 2;
      _rows.setRange(0, kept, _rows, 2);
    }
    _rows[kept] = created;
    _rows[kept + 1] = sent;
    _count = kept ~/ 2 + 1;
    return true;
  }
}
