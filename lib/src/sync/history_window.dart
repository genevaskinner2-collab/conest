import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int);
typedef HistorySlot = ({Duration age, int attempt, bool eligible, bool issue});

enum HistoryTurn { wait, retry, cancel, issue }

/// One immutable decision for a single peer. No message content, contact,
/// handle or absolute timestamp crosses the boundary.
final class HistoryWindow {
  const HistoryWindow._(this._bits, this.length);
  static const capacity = 4;
  static const _maxUs = Duration.microsecondsPerDay;

  final int _bits;
  final int length;

  Duration? get wakeAfter {
    final us = _bits >> 8;
    return us == 0 ? null : Duration(microseconds: us);
  }

  HistoryTurn operator [](int index) {
    RangeError.checkValidIndex(index, this, 'index', length);
    return HistoryTurn.values[(_bits >> (index * 2)) & 3];
  }

  static final _native = _load();
  static bool get isNative => _native != null;

  static _Plan? _load() {
    const symbol = 'conest_history_window_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(symbol)) return null;
      final call = lib.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
      if (call(10, 165, 167, 13, 149) != 313 || call(10, 0, 5, 0, 0) != -1) {
        throw StateError('History window ABI mismatch.');
      }
      return call;
    }
    return null;
  }

  static HistoryWindow plan(Duration timeout, List<HistorySlot> slots) {
    final us = timeout.inMicroseconds;
    RangeError.checkValueInInterval(us, 1, _maxUs, 'timeout');
    RangeError.checkValueInInterval(slots.length, 0, capacity, 'slots');
    int word(int index) {
      if (index >= slots.length) return 0;
      final slot = slots[index];
      RangeError.checkValueInInterval(
        slot.attempt,
        1,
        slot.issue ? 1 : 3,
        'attempt',
      );
      // A local clock correction must never create a negative timer.
      return slot.age.inMicroseconds.clamp(0, us) << 4 |
          (slot.issue ? 8 : 0) |
          (slot.eligible ? 4 : 0) |
          slot.attempt;
    }

    final bits = (_native ?? _compat)(us, word(0), word(1), word(2), word(3));
    if (bits < 0 || bits >> 8 > us) {
      throw StateError('Invalid history window.');
    }
    return HistoryWindow._(bits, slots.length);
  }

  static int _compat(int us, int a, int b, int c, int d) {
    var wake = 0;
    var actions = 0;
    final words = [a, b, c, d];
    for (var i = 0; i < words.length; i++) {
      final word = words[i];
      if (word == 0) break;
      final left = us - (word >> 4);
      final HistoryTurn action;
      if (word & 4 == 0) {
        action = HistoryTurn.cancel;
      } else if (word & 8 != 0) {
        action = HistoryTurn.issue;
      } else if (left > 0) {
        if (wake == 0 || left < wake) wake = left;
        action = HistoryTurn.wait;
      } else {
        action = word & 3 == 3 ? HistoryTurn.cancel : HistoryTurn.retry;
      }
      actions |= action.index << (2 * i);
    }
    return (wake << 8) | actions;
  }
}

/// A position in the local contact and group lists. Only the next unread
/// position is durable. A live summary can be reused for a short burst.
final class HistoryDigestWindow {
  const HistoryDigestWindow._(this.start, this.slots, this.saved);

  final int start;
  final int slots;
  final bool saved;

  static final _native = _load();
  static bool get isNative => _native != null;

  static _Plan? _load() {
    const symbol = 'conest_history_digest_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(symbol)) return null;
      final call = lib.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
      if (call(1000, 0, 255, -1, 3) != (255 << 10 | 767) ||
          call(0, 0, 0, -2, 0) != -1) {
        throw StateError('History digest ABI mismatch.');
      }
      return call;
    }
    return null;
  }

  static HistoryDigestWindow plan({
    required int rows,
    required int current,
    required int resume,
    required Duration? age,
    required bool messages,
    required bool saved,
  }) {
    RangeError.checkValueInInterval(rows, 0, 0xffffffff, 'rows');
    RangeError.checkValueInInterval(current, 0, 0xffffffff, 'current');
    RangeError.checkValueInInterval(resume, 0, 0xffffffff, 'resume');
    final ms = age == null ? -1 : age.abs().inMilliseconds;
    final native = _native;
    if (native == null) {
      final candidate = ms >= 0 && ms < 20000 ? current : resume;
      return HistoryDigestWindow._(
        messages && candidate < rows ? candidate : 0,
        messages ? (saved ? 255 : 256) : 0,
        saved,
      );
    }
    final bits = native(
      rows,
      current,
      resume,
      ms,
      (messages ? 1 : 0) | (saved ? 2 : 0),
    );
    final start = bits >> 10;
    final slots = bits & 511;
    final reserved = (bits & 512) != 0;
    if (bits < 0 ||
        (start != 0 && start >= rows) ||
        slots > (saved ? 255 : 256) ||
        (!messages && (slots > 0 || start != 0)) ||
        reserved != saved) {
      throw StateError('Invalid history digest plan.');
    }
    return HistoryDigestWindow._(start, slots, reserved);
  }
}
