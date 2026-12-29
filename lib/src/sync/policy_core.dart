import 'dart:ffi';
import 'dart:typed_data';

import '../native_library.dart';

typedef _Resources = int Function(int);
typedef _Scope = int Function(int, int);
typedef _Pace = int Function(int, int, int, int);
typedef _PaceNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _NativePlan = ({
  _Resources resources,
  _Scope scope,
  _Pace? pace,
  _Pace? consent,
  _Pace? preferences,
});

_NativePlan? _bind() {
  const resources = 'conest_sync_resources_v1';
  const scope = 'conest_sync_scope_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(resources) || !library.providesSymbol(scope)) {
      return null;
    }
    final plan = library.lookupFunction<Int32 Function(Uint32), _Resources>(
      resources,
      isLeaf: true,
    );
    final intersect = library
        .lookupFunction<Int64 Function(Int64, Int64), _Scope>(
          scope,
          isLeaf: true,
        );
    if (plan(69) != 0x871 ||
        plan(2) != 0x222 ||
        plan(3) != -1 ||
        intersect(0xff00ff07001e, 0x00ffffff5a07) != 0x0000ff070007 ||
        intersect(1, 0) != -1) {
      throw StateError('Sync policy ABI mismatch');
    }
    const timing = 'conest_sync_pace_v1';
    final pace = library.providesSymbol(timing)
        ? library.lookupFunction<_PaceNative, _Pace>(timing, isLeaf: true)
        : null;
    if (pace != null &&
        (pace(7, 1, 262144, 7) != 11 ||
            pace(11, 1, 262144, 7) != -1 ||
            pace(11, 1, 262144, -1) != 7)) {
      throw StateError('Sync pacing ABI mismatch');
    }
    const confirmation = 'conest_sync_consent_v1';
    final consent = library.providesSymbol(confirmation)
        ? library.lookupFunction<_PaceNative, _Pace>(confirmation, isLeaf: true)
        : null;
    if (consent != null &&
        (consent(0, 1, 2, 3) != 1 ||
            consent(2, 1, 2, 3) != 0 ||
            consent(0, 1, 3, 3) != 0 ||
            consent(0, 3, 1, 3) != 0)) {
      throw StateError('Sync consent ABI mismatch');
    }
    const prefs = 'conest_sync_preferences_v1';
    final preferences = library.providesSymbol(prefs)
        ? library.lookupFunction<_PaceNative, _Pace>(prefs, isLeaf: true)
        : null;
    if (preferences != null &&
        (preferences(0, 3, 7, 0) != -1 ||
            preferences(4, 0, 30, 0) != 0x1effffff00001e ||
            preferences(5, 0xffffff00001e, 7, 5) != 0x70a ||
            preferences(5, 0x07ffff000007, 30, 4) != 0x703 ||
            preferences(5, 0, 30, 7) != 0)) {
      throw StateError('Sync preferences ABI mismatch');
    }
    return (
      resources: plan,
      scope: intersect,
      pace: pace,
      consent: consent,
      preferences: preferences,
    );
  }
  return null;
}

/// One immutable resource decision per input combination. No device,
/// message or account identity is stored in this process-local table.
abstract final class SyncPolicyCore {
  static final _native = _bind();
  static bool get isNative => _native != null;
  static final _plans = Uint16List(512);

  static bool get hasNativeConsent => _native?.consent != null;

  static bool confirmed(int previous, int wall, int elapsed, int window) {
    final native = _native?.consent;
    if (native != null) return native(previous, wall, elapsed, window) == 1;
    return previous >= 0 &&
        previous <= wall &&
        wall < window &&
        elapsed >= 0 &&
        elapsed < window;
  }

  static bool get hasNativePacing => _native?.pace != null;

  /// Remaining work after a reservation or its most recent refund. The
  /// caller owns the clock, timer and reservation identity.
  static int? pacedMicros(
    int busy,
    int bytes,
    int rate,
    int maxWait, {
    bool refund = false,
  }) {
    const exact = (1 << 53) - 1;
    if (busy < 0 || bytes <= 0 || rate <= 0 || maxWait < 0) return null;
    final step = _native?.pace;
    if (step != null) {
      final result = step(busy, bytes, rate, refund ? -1 : maxWait);
      if (result == -1) return null;
      if (result < 0 ||
          result > exact ||
          (refund ? result > busy : result <= busy || busy > maxWait)) {
        throw StateError('Invalid sync pacing decision');
      }
      return result;
    }

    // Older builds lack the pacing entry point. Use integer arithmetic
    // even for a fractional microsecond or an unusually large input.
    if (busy > exact || (!refund && busy > maxWait)) return null;
    const us = Duration.microsecondsPerSecond;
    final int cost;
    if (bytes <= exact ~/ us) {
      cost = 1 + (bytes * us - 1) ~/ rate;
    } else {
      final scaled = BigInt.from(bytes) * BigInt.from(us);
      final rounded = BigInt.one + (scaled - BigInt.one) ~/ BigInt.from(rate);
      if (rounded > BigInt.from(exact)) return null;
      cost = rounded.toInt();
    }
    if (refund) return busy <= cost ? 0 : busy - cost;
    return cost > exact - busy ? null : busy + cost;
  }

  static int? resources(int flags) {
    final native = _native;
    if (native == null) return null;
    final cached = _plans[flags];
    if (cached != 0) return cached - 1;
    final result = native.resources(flags);
    if (result < 0 || result > 0x888) {
      throw StateError('Invalid sync plan');
    }
    _plans[flags] = result + 1;
    return result;
  }

  static bool get hasNativePreferences => _native?.preferences != null;

  // Explicit category amounts are two bits each, in wire order. Presets
  // are selected only on a user action, never while decoding saved rows.
  static int preferences(int preset, int amounts, int days) {
    final native = _native?.preferences;
    if (native != null) {
      final result = native(preset, amounts, days, 0);
      if (result < 0 || !const {7, 30, 90}.contains(result >> 48)) {
        throw StateError('Invalid sync preference limits');
      }
      return result;
    }
    final window = days <= 18
        ? 7
        : days <= 60
        ? 30
        : 90;
    final values = switch (preset) {
      0 => amounts,
      1 => 0xa95,
      2 => 0x280,
      3 => 0,
      4 => 0xa81,
      _ => throw ArgumentError.value(preset),
    };
    var result = window << 48;
    for (var i = 0; i < 6; i++) {
      final limit = switch ((values >> (2 * i)) & 3) {
        0 => 0,
        1 => window,
        2 => 255,
        _ => throw ArgumentError.value(amounts),
      };
      result |= limit << (8 * i);
    }
    return result;
  }

  static int historyEdit(
    int limits,
    int days, {
    required bool custom,
    required bool all,
    required bool confirmed,
  }) {
    final native = _native?.preferences;
    if (native != null) {
      final result = native(
        5,
        limits,
        days,
        (custom ? 4 : 0) | (confirmed ? 2 : 0) | (all ? 1 : 0),
      );
      if (result == 0) return 0;
      if ((result & 7) < 1 ||
          (result & 7) > 4 ||
          (result & 240) != 0 ||
          !const {7, 30}.contains(result >> 8)) {
        throw StateError('Invalid history edit decision');
      }
      return result;
    }
    final was = limits & 255;
    final saved = limits >> 40;
    if (!custom ||
        (was != 7 && was != 30) ||
        (days != 7 && days != 30) ||
        (saved != 255 && saved != was)) {
      return 0;
    }
    for (var i = 1; i < 5; i++) {
      final item = (limits >> (8 * i)) & 255;
      if (item != 0 && item != 255) return 0;
    }
    final prior = saved == 255;
    final action = was == days && prior == all
        ? 1
        : days > was || (all && !prior)
        ? confirmed
              ? 4
              : 3
        : 2;
    return action | (prior && all ? 8 : 0) | (days < was ? days : was) << 8;
  }

  /// Each input byte is the retention limit for one category.
  static int intersect(int mine, int theirs) {
    final native = _native;
    if (native != null) {
      final result = native.scope(mine, theirs);
      if (result < 0) throw StateError('Invalid sync categories');
      return result;
    }
    var result = 0;
    for (var shift = 0; shift < 48; shift += 8) {
      final a = (mine >> shift) & 255;
      final b = (theirs >> shift) & 255;
      result |= (a < b ? a : b) << shift;
    }
    return result;
  }
}

/// A consent is never serialized. Dropping it also retires both clocks.
final class FastSyncConsent {
  FastSyncConsent(DateTime start) : _start = start.microsecondsSinceEpoch;

  final int _start;
  final _clock = Stopwatch()..start();
  int _previous = 0;

  bool current(DateTime now, Duration lifetime) {
    final age = now.microsecondsSinceEpoch - _start;
    final active = SyncPolicyCore.confirmed(
      _previous,
      age,
      _clock.elapsedMicroseconds,
      lifetime.inMicroseconds,
    );
    // An observed expiry, including a backwards adjustment, is final.
    _previous = active ? age : -1;
    return active;
  }
}
