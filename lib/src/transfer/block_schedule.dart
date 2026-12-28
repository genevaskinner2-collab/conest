import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _PlanNative = Int64 Function(Uint64, Double, Double, Double, Double);
typedef _Plan = int Function(int, double, double, double, double);

/// One receive-window decision. No allocation of native state, transfer
/// identities, authorization data or block contents.
abstract final class BlockSchedule {
  static const _enabled = bool.fromEnvironment(
    'CONEST_BLOCK_SCHEDULE',
    defaultValue: true,
  );
  static final _native = _enabled ? _load() : null;
  static bool get isNative => _native != null;

  static _Plan? _load() {
    const symbol = 'conest_block_schedule_v1';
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
      return call;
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
    return native(flags, a, b, c, d);
  }
}
