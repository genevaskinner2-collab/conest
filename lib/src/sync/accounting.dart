import 'dart:ffi';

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

/// Bounded adapter for the Rust checkpoint reconciliation kernel. Old images
/// retain the explicit compatibility policy in the two ledger owners.
final class NativeAccounting {
  static final _Merge? _merge = _load();
  static bool get available => _merge != null;

  static List<int> reconcile(int kind, List<int> a, List<int> b) =>
      _call(_merge!, kind, a, b);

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

  static _Merge? _load() {
    const symbol = 'conest_sync_accounting_merge_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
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
      return merge;
    }
    return null;
  }
}
