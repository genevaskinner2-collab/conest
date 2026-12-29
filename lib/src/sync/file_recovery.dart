import 'dart:ffi';

import '../native_library.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Step = int Function(int, int, int, int, int);

/// A verified bitmap is a reason to hash the file, never proof that it is
/// safe to publish. The caller retains the file handles and owner identity.
enum FileRecovery {
  partial,
  verify,
  hold,
  queue,
  restart,
  promote,
  publish;

  static final _native = _bind();
  static bool get isNative => _native != null;

  static _Step? _bind() {
    const symbol = 'conest_sync_file_recovery_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final step = library.lookupFunction<_Native, _Step>(symbol, isLeaf: true);
      if (step(12, 72, 0, 3, 2) != partial.index ||
          step(12, 72, 0, 3, 3) != verify.index ||
          step(117, 0, 0, 0, 0) != queue.index ||
          step(18, 72, 72, 0, 0) != hold.index ||
          step(22, 72, 71, 0, 0) != restart.index ||
          step(22, 72, 72, 0, 0) != promote.index ||
          step(30, 72, 72, 0, 0) != publish.index ||
          step(3, 0, 0, 0, 0) != -1) {
        throw StateError('File recovery ABI mismatch');
      }
      return step;
    }
    return null;
  }

  static FileRecovery restore({
    required int size,
    required int recorded,
    required int total,
    required int received,
    required bool bound,
    required bool sequential,
  }) {
    final native = _native;
    if (native != null) {
      final flags = (bound ? 4 : 0) | (sequential ? 8 : 0);
      return switch (native(flags, size, recorded, total, received)) {
        0 => partial,
        1 => verify,
        4 => restart,
        _ => throw StateError('Invalid file recovery action'),
      };
    }
    if (received >= 0 && received < total) return partial;
    return bound &&
            sequential &&
            size > 0 &&
            total > 0 &&
            received == total &&
            (recorded == 0 || recorded == size)
        ? verify
        : restart;
  }

  static FileRecovery schedule({
    required bool current,
    required bool paused,
    required bool active,
    required bool resumed,
    required bool allowed,
  }) {
    final native = _native;
    if (native != null) {
      final flags =
          1 |
          (current ? 4 : 0) |
          (paused ? 8 : 0) |
          (active ? 16 : 0) |
          (resumed ? 32 : 0) |
          (allowed ? 64 : 0);
      return switch (native(flags, 0, 0, 0, 0)) {
        2 => hold,
        3 => queue,
        _ => throw StateError('Invalid file recovery schedule'),
      };
    }
    return current && !paused && (!active || resumed) && allowed ? queue : hold;
  }

  static FileRecovery finish({
    required int size,
    required int read,
    required bool current,
    required bool cached,
    required bool matches,
  }) {
    final native = _native;
    if (native != null) {
      final flags =
          2 | (current ? 4 : 0) | (cached ? 8 : 0) | (matches ? 16 : 0);
      return switch (native(flags, size, read, 0, 0)) {
        2 => hold,
        4 => restart,
        5 => promote,
        6 => publish,
        _ => throw StateError('Invalid file recovery verification'),
      };
    }
    if (!current) return hold;
    if (size <= 0 || read != size || !matches) return restart;
    return cached ? publish : promote;
  }
}
