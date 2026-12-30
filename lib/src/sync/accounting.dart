import 'dart:ffi';
import 'dart:math' show max;

import 'package:ffi/ffi.dart' show calloc;

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    IntPtr Function(
      Uint8,
      Pointer<Int64>,
      UintPtr,
      Pointer<Int64>,
      UintPtr,
      Pointer<Int64>,
      UintPtr,
    );
typedef _Merge =
    int Function(
      int,
      Pointer<Int64>,
      int,
      Pointer<Int64>,
      int,
      Pointer<Int64>,
      int,
    );

typedef _NativePlan =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int, int, int);
typedef _Kernel = ({_Merge merge, _Plan? recover, _Plan? settle});

enum AccountingRecovery { legacy, matched, advanced, holdMetered }

/// Bounded adapter for the Rust checkpoint reconciliation kernel. Old images
/// retain the explicit compatibility policy in the two ledger owners.
final class NativeAccounting {
  static final _Kernel? _kernel = _load();
  static bool get available => _kernel != null;
  static bool get supportsRecovery => _kernel?.recover != null;

  static AccountingRecovery recover(
    int primary,
    int primaryDay,
    int checkpoint,
    int checkpointDay,
    int receipt,
    int receiptDay,
    int matches,
  ) {
    final plan = _kernel?.recover;
    if (plan != null) {
      final code = plan(
        primary,
        primaryDay,
        checkpoint,
        checkpointDay,
        receipt,
        receiptDay,
        matches,
      );
      if (code < 0 || code >= AccountingRecovery.values.length) {
        return AccountingRecovery.holdMetered;
      }
      return AccountingRecovery.values[code];
    }
    // Older images have the merge kernel only. Never treat a missing
    // receipt as an old-format vault once any enrollment evidence exists.
    bool valid(int generation, int day) => generation == 0
        ? day == -1
        : generation > 0 &&
              generation <= 0x1fffffffffffff &&
              day >= 0 &&
              day <= 100000000;
    if (matches < 0 ||
        matches > 15 ||
        !valid(primary, primaryDay) ||
        !valid(checkpoint, checkpointDay) ||
        !valid(receipt, receiptDay)) {
      return AccountingRecovery.holdMetered;
    }
    if (primary == 0 && checkpoint == 0 && receipt == 0) {
      return AccountingRecovery.legacy;
    }
    if (checkpoint == 0 ||
        checkpoint != receipt ||
        checkpointDay != receiptDay ||
        matches & 12 != 12) {
      return AccountingRecovery.holdMetered;
    }
    if (primary == 0) return AccountingRecovery.matched;
    if (matches & 1 == 0 || primary > checkpoint) {
      return AccountingRecovery.holdMetered;
    }
    if (primary < checkpoint) return AccountingRecovery.advanced;
    return primaryDay == checkpointDay && matches & 2 != 0
        ? AccountingRecovery.matched
        : AccountingRecovery.holdMetered;
  }

  static int settle(
    int flags,
    int ticket,
    int generation,
    int spent,
    int covered,
    int durable,
    int bytes,
  ) {
    final plan = _kernel?.settle;
    if (plan != null) {
      return plan(flags, ticket, generation, spent, covered, durable, bytes);
    }
    if (flags < 0 || flags > 7 || ticket < 0 || generation < 0) return -2;
    if (flags & 3 != 0 || ticket != generation) return -1;
    if (covered < 1 ||
        covered > 1 << 30 ||
        durable < 0 ||
        durable > covered ||
        spent < 1 ||
        spent > covered ||
        bytes < 1 ||
        bytes > spent) {
      return -2;
    }
    if (flags & 4 == 0) return spent << 32 | covered;
    final remaining = spent - bytes;
    return remaining << 32 | max(remaining, durable);
  }

  static List<int> reconcile(int kind, List<int> a, List<int> b) =>
      _call(_kernel!.merge, kind, a, b);

  static List<int> _call(_Merge merge, int kind, List<int> a, List<int> b) {
    final capacity = kind == 0 ? 258 : 15105;
    if (a.isEmpty || b.isEmpty || a.length > capacity || b.length > capacity) {
      return const [];
    }
    final left = calloc<Int64>(a.length);
    final right = calloc<Int64>(b.length);
    final output = calloc<Int64>(capacity);
    try {
      left.asTypedList(a.length).setAll(0, a);
      right.asTypedList(b.length).setAll(0, b);
      final n = merge(kind, left, a.length, right, b.length, output, capacity);
      if (n == -2) return const [];
      if (n < (kind == 0 ? 2 : 1) || n > capacity) {
        throw StateError('Invalid accounting reconciliation result.');
      }
      return output.asTypedList(n).toList(growable: false);
    } finally {
      calloc.free(left);
      calloc.free(right);
      calloc.free(output);
    }
  }

  static _Kernel? _load() {
    const symbol = 'conest_sync_accounting_merge_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      const recoveryName = 'conest_sync_accounting_recover_v1';
      const settleName = 'conest_sync_quota_settle_v1';
      final hasMerge = library.providesSymbol(symbol);
      final hasRecovery = library.providesSymbol(recoveryName);
      if (hasRecovery != library.providesSymbol(settleName) ||
          (hasRecovery && !hasMerge)) {
        throw StateError('Incomplete accounting recovery ABI.');
      }
      if (!hasMerge) return null;
      final merge = library.lookupFunction<_Native, _Merge>(
        symbol,
        isLeaf: true,
      );
      if (merge(2, nullptr, 0, nullptr, 0, nullptr, 0) != -2) {
        throw StateError('Accounting reconciliation ABI mismatch.');
      }
      final quota = _call(merge, 0, [20, 0], [21, 0]);
      final service = _call(merge, 1, [0], [0]);
      if (quota.length != 2 ||
          quota[0] != 21 ||
          quota[1] != 0 ||
          service.length != 1 ||
          service[0] != 0) {
        throw StateError('Accounting reconciliation ABI mismatch.');
      }
      if (!hasRecovery) {
        return (merge: merge, recover: null, settle: null);
      }
      final recover = library.lookupFunction<_NativePlan, _Plan>(
        recoveryName,
        isLeaf: true,
      );
      final settle = library.lookupFunction<_NativePlan, _Plan>(
        settleName,
        isLeaf: true,
      );
      if (recover(0, -1, 0, -1, 0, -1, 0) != 0 ||
          recover(0, -1, 3, 5, 3, 5, 12) != 1 ||
          recover(2, 5, 3, 5, 3, 5, 13) != 2 ||
          recover(3, 5, 3, 5, 3, 6, 15) != 3 ||
          settle(4, 1, 1, 3, 7, 1, 2) != (1 << 32 | 1) ||
          settle(5, 1, 1, 1, 7, 1, 2) != -1 ||
          settle(4, 1, 1, 1, 7, 1, 2) != -2) {
        throw StateError('Accounting recovery ABI mismatch.');
      }
      return (merge: merge, recover: recover, settle: settle);
    }
    return null;
  }
}
