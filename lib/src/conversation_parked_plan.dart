import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum ParkedAction { retain, retire, senderFull, queueFull }

typedef _Native = Int32 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int);
final _plan = _load();

_Plan? _load() {
  const name = 'conest_parked_admission_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (plan(65536, -1, 2, 196608, 2031616) != 0 ||
        plan(1, 86400000000, 0, 0, 0) != 1 ||
        plan(1, 0, 0, 262144, 2097152) != 2 ||
        plan(1, 0, 0, 0, 2097152) != 3 ||
        plan(1, 0, 0, 1, 0) != -1) {
      throw StateError('Parked admission ABI mismatch.');
    }
    return plan;
  }
  return null;
}

bool get nativeParkedAdmissionAvailable => _plan != null;

/// All byte counts refer to the UTF-8 envelope on disk. A correction of
/// the local clock must not expire rows from the apparent future.
ParkedAction parkedAction(
  int bytes,
  Duration age,
  int replays, {
  int senderBytes = 0,
  int totalBytes = 0,
}) {
  final plan = _plan;
  if (plan != null) {
    final code = plan(
      bytes,
      age.inMicroseconds,
      replays,
      senderBytes,
      totalBytes,
    );
    if (code < 0) throw StateError('Inconsistent queue totals.');
    return ParkedAction.values[code];
  }
  if (senderBytes < 0 ||
      senderBytes > 256 * 1024 ||
      senderBytes > totalBytes ||
      totalBytes > 2 * 1024 * 1024) {
    throw StateError('Inconsistent queue totals.');
  }
  if (bytes < 1 ||
      bytes > 64 * 1024 ||
      replays < 0 ||
      replays >= 3 ||
      age >= const Duration(hours: 24)) {
    return ParkedAction.retire;
  }
  if (senderBytes + bytes > 256 * 1024) return ParkedAction.senderFull;
  if (totalBytes + bytes > 2 * 1024 * 1024) return ParkedAction.queueFull;
  return ParkedAction.retain;
}
