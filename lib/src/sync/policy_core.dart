import 'dart:ffi';
import 'dart:typed_data';

import '../native_library.dart';

typedef _Resources = int Function(int);
typedef _Scope = int Function(int, int);
typedef _Pace = int Function(int, int, int, int);
typedef _PaceNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _NativePlan = ({_Resources resources, _Scope scope, _Pace? pace});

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
    return (resources: plan, scope: intersect, pace: pace);
  }
  return null;
}

/// One immutable resource decision per input combination. No device,
/// message or account identity is stored in this process-local table.
abstract final class SyncPolicyCore {
  static final _native = _bind();
  static bool get isNative => _native != null;
  static final _plans = Uint16List(512);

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
