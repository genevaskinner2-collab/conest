import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _PlanNative = Int64 Function(Uint64, Double, Double, Double, Double);
typedef _Plan = int Function(int, double, double, double, double);
typedef _HedgeNative =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Double, Int64);
typedef _Hedge = int Function(int, int, int, int, int, double, int);
typedef _Planner = ({_Plan refill, _Plan? choice, _Hedge? hedge});

/// One receive-window decision. No allocation of native state, transfer
/// identities, authorization data or block contents.
abstract final class BlockSchedule {
  static const _enabled = bool.fromEnvironment(
    'CONEST_BLOCK_SCHEDULE',
    defaultValue: true,
  );
  static final _native = _enabled ? _load() : null;
  static bool get isNative => _native != null;
  static bool get hasNativeChoice => _native?.choice != null;
  static bool get hasNativeHedge => _native?.hedge != null;

  static _Planner? _load() {
    const symbol = 'conest_block_schedule_v1';
    const choiceName = 'conest_block_choice_v1';
    const hedgeName = 'conest_block_hedge_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_PlanNative, _Plan>(
        symbol,
        isLeaf: true,
      );
      const header = (2 << 32) | (2 << 36) | (1 << 40);
      if (call(header | 0x8080, 1, 1, 0, 0) != 1 ||
          call(header, 1, 1, 0, 0) != (1 | 2 << 3 | 1 << 6 | 2 << 9) ||
          call(0, 1, 1, 0, 0) != -1) {
        throw StateError('Attachment scheduler ABI mismatch.');
      }
      final choice = library.providesSymbol(choiceName)
          ? library.lookupFunction<_PlanNative, _Plan>(choiceName, isLeaf: true)
          : null;
      final hedge = library.providesSymbol(hedgeName)
          ? library.lookupFunction<_HedgeNative, _Hedge>(
              hedgeName,
              isLeaf: true,
            )
          : null;
      if (choice != null &&
          (choice(header | 1 << 44, 1, 1, 0, 0) != 2 ||
              choice(header | 0x8081 | 1 << 44, 1, 1, 0, 0) != 0 ||
              choice(header | 4 << 44, 1, 1, 0, 0) != -1)) {
        throw StateError('Attachment source choice ABI mismatch.');
      }
      if (hedge != null &&
          (hedge(90, 0, 10, 0, 2, 0.1, 0) != 1 ||
              hedge(89, 0, 10, 0, 2, 0.1, 0) != 0 ||
              hedge(0, 0, 10, 1, 2, 0.1, 1) != 1 ||
              hedge(90, 0, 10, 2, 2, 0.1, 1) != 0)) {
        throw StateError('Attachment hedge ABI mismatch.');
      }
      return (refill: call, choice: choice, hedge: hedge);
    }
    return null;
  }

  /// One byte per current source (load and flags), then count, capacity
  /// and aggregate provider limit. The rates follow the same source order.
  static int refill(
    int rows,
    int count,
    int capacity,
    int providerLimit,
    double a,
    double b,
    double c,
    double d,
  ) {
    final native = _native;
    if (native == null) return -1;
    final flags = rows | count << 32 | capacity << 36 | providerLimit << 40;
    return native.refill(flags, a, b, c, d);
  }

  /// As for refill, but a live exclusion mask applies to just this index.
  static int choice(
    int rows,
    int count,
    int capacity,
    int providerLimit,
    int excluded,
    double a,
    double b,
    double c,
    double d,
  ) {
    final flags =
        rows |
        count << 32 |
        capacity << 36 |
        providerLimit << 40 |
        excluded << 44;
    return _native?.choice?.call(flags, a, b, c, d) ?? -1;
  }

  static bool mayHedge(
    int sent,
    int hedged,
    int bytes,
    int inFlight,
    int limit,
    double share,
    bool probing,
  ) {
    final native = _native?.hedge;
    if (native != null) {
      return native(
            sent,
            hedged,
            bytes,
            inFlight,
            limit,
            share,
            probing ? 1 : 0,
          ) ==
          1;
    }
    return bytes > 0 &&
        sent >= 0 &&
        hedged >= 0 &&
        inFlight >= 0 &&
        inFlight < limit &&
        share >= 0 &&
        share <= 1 &&
        (probing || hedged + bytes <= (sent + bytes) * share);
  }
}
