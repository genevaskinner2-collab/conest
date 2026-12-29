import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum DirectDeletion { ignore, remember, remove, withdraw, retire }

typedef _Native = Int32 Function(Uint8);
typedef _Plan = int Function(int);
final _plan = _load();

_Plan? _load() {
  const name = 'conest_direct_deletion_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (call(13) != 0 ||
        call(5) != 1 ||
        call(29) != 2 ||
        call(61) != 3 ||
        call(62) != 4 ||
        call(128) != -1) {
      throw StateError('Direct deletion ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeDirectDeletionAvailable => _plan != null;

DirectDeletion planDirectDeletion({
  required bool active,
  required bool retiring,
  required bool senderBound,
  required bool present,
  required bool matching,
  required bool sameRecord,
  required bool linked,
}) {
  final native = _plan;
  if (native != null) {
    final flags =
        (active ? 1 : 0) |
        (retiring ? 2 : 0) |
        (senderBound ? 4 : 0) |
        (present ? 8 : 0) |
        (matching ? 16 : 0) |
        (sameRecord ? 32 : 0) |
        (linked ? 64 : 0);
    return DirectDeletion.values[native(flags)];
  }
  if (!senderBound || active == retiring) return DirectDeletion.ignore;
  if (!present) return active ? DirectDeletion.remember : DirectDeletion.ignore;
  if (!matching) return DirectDeletion.ignore;
  if (retiring) {
    return sameRecord ? DirectDeletion.retire : DirectDeletion.ignore;
  }
  return sameRecord && !linked
      ? DirectDeletion.withdraw
      : DirectDeletion.remove;
}
