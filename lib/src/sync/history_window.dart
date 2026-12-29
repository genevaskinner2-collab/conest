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

typedef _CursorNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _Cursor = int Function(int, int, int, int);
typedef _WaitNative = Int64 Function(Int64, Int64);
typedef _Wait = int Function(int, int);
typedef _LateNative =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Late = int Function(int, int, int, int, int, int, int);

/// An authenticated, already matched request can reserve one timer. Only
/// a newly negotiated generation may replace a timer that's still pending.
final class HistoryWait {
  const HistoryWait._(this.delay, this.replace);
  final Duration delay;
  final bool replace;
  static final _native = _bind();
  static bool get isNative => _native != null;

  static ({_Wait wait, _Late late})? _bind() {
    const schedule = 'conest_history_wait_v1';
    const admission = 'conest_history_late_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(schedule) && !lib.providesSymbol(admission)) {
        return null;
      }
      if (!lib.providesSymbol(schedule) || !lib.providesSymbol(admission)) {
        throw StateError('Incomplete history wait ABI');
      }
      final wait = lib.lookupFunction<_WaitNative, _Wait>(
        schedule,
        isLeaf: true,
      );
      final late = lib.lookupFunction<_LateNative, _Late>(
        admission,
        isLeaf: true,
      );
      if (wait(0, 1) != 20 ||
          wait(4000, 6) != 7201 ||
          wait(90, 15) != 0 ||
          late(0, 0, 1, -1, 0, 0, 0) != 1 ||
          late(1, 0, 1, -1, 0, 0, 0) != 0 ||
          late(0, 0, 1, 1, 1, 500, 1) != 0 ||
          late(0, 0, 1, 1, 1, 500, 3) != 1) {
        throw StateError('History wait ABI mismatch');
      }
      return (wait: wait, late: late);
    }
    return null;
  }

  static final _cursor = _bindCursor();
  static bool get cursorNative => _cursor != null;

  static _Cursor? _bindCursor() {
    const symbol = 'conest_history_cursor_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(symbol)) return null;
      final call = lib.lookupFunction<_CursorNative, _Cursor>(
        symbol,
        isLeaf: true,
      );
      if (call(2, 2, 500, 1) != 3 ||
          call(2, 2, 500, 0) != 0 ||
          call(1, 3, 0, 0) != 0 ||
          call(1, 0, 0, 2) != 0) {
        throw StateError('History cursor ABI mismatch');
      }
      return call;
    }
    return null;
  }

  /// Reserve an existing attempt for a matched continuation. A null result
  /// keeps the ordinary timeout and leaves its retry budget untouched.
  static int? cursorRetry({
    required int attempt,
    required int held,
    required int taken,
    required bool saved,
    required bool dirty,
  }) {
    final native = _cursor;
    if (native == null) {
      if (attempt < 1 ||
          attempt >= 3 ||
          held < 0 ||
          held >= HistoryWindow.capacity - 1 ||
          taken < 0 ||
          taken >= (saved ? 5000 : 500) ||
          dirty) {
        return null;
      }
      return attempt + 1;
    }
    final next = native(
      attempt,
      held,
      taken,
      (saved ? 1 : 0) | (dirty ? 2 : 0),
    );
    if (next == 0) return null;
    if (next < 2 || next > 3 || next != attempt + 1) {
      throw StateError('Invalid history cursor retry');
    }
    return next;
  }

  static HistoryWait? plan({
    required int seconds,
    required bool capacity,
    required bool occupied,
    required bool tagged,
    required bool scheduled,
  }) {
    final native = _native;
    if (native == null) {
      if (tagged && scheduled || (occupied ? !tagged : !capacity)) return null;
      return HistoryWait._(
        Duration(seconds: seconds.clamp(10, 3600)),
        occupied,
      );
    }
    final bits = native.wait(
      seconds,
      (capacity ? 1 : 0) |
          (occupied ? 2 : 0) |
          (tagged ? 4 : 0) |
          (scheduled ? 8 : 0),
    );
    if (bits == 0) return null;
    final delay = bits >> 1;
    if (delay < 10 || delay > 3600 || bits.isOdd != occupied) {
      throw StateError('Invalid history wait plan');
    }
    return HistoryWait._(Duration(seconds: delay), bits.isOdd);
  }

  /// With no page, check the handoff's lifetime alone. Once the first
  /// matching page arrives its permission is consumed even on a refusal.
  static bool accepts({
    required Duration age,
    required Duration elapsed,
    required Duration ttl,
    int? rows,
    int pageLimit = 50,
    int taken = 0,
    bool saved = false,
    bool terminal = false,
  }) {
    if ((rows != null && rows < 0) || pageLimit < 0 || taken < 0) return false;
    final native = _native;
    if (native == null) {
      if (age.isNegative ||
          elapsed.isNegative ||
          age >= ttl ||
          elapsed >= ttl) {
        return false;
      }
      return rows == null ||
          (terminal &&
              rows > 0 &&
              rows <= 50 &&
              rows <= pageLimit &&
              taken <= (saved ? 5000 : 500) - rows);
    }
    return native.late(
          age.inMicroseconds,
          elapsed.inMicroseconds,
          ttl.inMicroseconds,
          rows ?? -1,
          pageLimit,
          taken,
          (terminal ? 1 : 0) | (saved ? 2 : 0),
        ) ==
        1;
  }
}
