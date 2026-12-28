import 'dart:ffi';
import 'dart:typed_data';

import '../native_library.dart';

typedef _Resources = int Function(int);
typedef _Scope = int Function(int, int);
typedef _NativePlan = ({_Resources resources, _Scope scope});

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
    return (resources: plan, scope: intersect);
  }
  return null;
}

/// One immutable resource decision per input combination. No device,
/// message or account identity is stored in this process-local table.
abstract final class SyncPolicyCore {
  static final _native = _bind();
  static bool get isNative => _native != null;
  static final _plans = Uint16List(512);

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
