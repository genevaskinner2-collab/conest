import 'dart:ffi';

import '../native_library.dart';

enum ScheduledPayload { text, direct, saved, group }

enum ScheduledRow {
  absent,
  text,
  file,
  deliveredFile,
  manifest,
  stopped,
  conflict,
}

enum ScheduledTransfer { absent, preparing, queued, stopped, conflict }

enum ScheduledRecovery { waiting, restartPreparation, committed, blocked }

typedef _Resolve = int Function(int, int, int);
typedef _ResolveNative = Int32 Function(Uint32, Uint32, Uint32);

/// The controller checks local ownership before submitting evidence.
/// No file path, message, peer identifier or native allocation is needed.
abstract final class ScheduledHandoff {
  static final _native = _bind();
  static bool get isNative => _native != null;

  static _Resolve? _bind() {
    const symbol = 'conest_scheduled_recovery_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_ResolveNative, _Resolve>(
        symbol,
        isLeaf: true,
      );
      if (call(0, 0, 0) != 0 ||
          call(1, 2, 1) != 1 ||
          call(2, 3, 0) != 2 ||
          call(1, 5, 2) != 3 ||
          call(4, 0, 0) != -1) {
        throw StateError('Scheduled recovery ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static ScheduledRecovery resolve(
    ScheduledPayload payload,
    ScheduledRow row,
    ScheduledTransfer transfer,
  ) {
    final native = _native;
    if (native != null) {
      final verdict = native(payload.index, row.index, transfer.index);
      return verdict >= 0 && verdict < ScheduledRecovery.values.length
          ? ScheduledRecovery.values[verdict]
          : ScheduledRecovery.blocked;
    }

    // Older builds and installations without a native library.
    return switch ((payload, row, transfer)) {
      (_, ScheduledRow.absent, ScheduledTransfer.absent) =>
        ScheduledRecovery.waiting,
      (
        ScheduledPayload.direct,
        ScheduledRow.file,
        ScheduledTransfer.preparing,
      ) =>
        ScheduledRecovery.restartPreparation,
      (ScheduledPayload.text, ScheduledRow.text, ScheduledTransfer.absent) ||
      (
        ScheduledPayload.saved,
        ScheduledRow.deliveredFile,
        ScheduledTransfer.absent,
      ) ||
      (
        ScheduledPayload.group,
        ScheduledRow.manifest,
        ScheduledTransfer.absent,
      ) ||
      (
        ScheduledPayload.direct,
        ScheduledRow.file || ScheduledRow.deliveredFile,
        ScheduledTransfer.queued,
      ) => ScheduledRecovery.committed,
      _ => ScheduledRecovery.blocked,
    };
  }
}
