import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum LiveGroupAction { reject, acknowledge, attachOrder, append, appendOrdered }

typedef _Native = Int32 Function(Int64, Int64, Int64, Int64, Uint8);
typedef _Call = int Function(int, int, int, int, int);
final _native = _load();

_Call? _load() {
  const symbol = 'conest_group_projection_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(2, 1, 0, 0, 0) != 0 ||
        call(1, 1, 0, 0, 3) != 1 ||
        call(1, 1, 0, 0, 1) != 2 ||
        call(1, 1, 0, 1025, 0) != 3 ||
        call(1, 2, 0, 1024, 0) != 4 ||
        call(1, 1, 0, 0, 16) != -1) {
      throw StateError('Live group projection ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeGroupProjectionAvailable => _native != null;

LiveGroupAction planLiveGroupCopy({
  required int version,
  required int currentVersion,
  required int verifiedLamport,
  int? claim,
  bool known = false,
  bool hasOrder = false,
  bool conflict = false,
  bool deleted = false,
}) {
  final native = _native;
  if (native != null) {
    final flags =
        (known ? 1 : 0) |
        (hasOrder ? 2 : 0) |
        (conflict ? 4 : 0) |
        (deleted ? 8 : 0);
    final order = claim == null || claim < 0 ? -1 : claim;
    return LiveGroupAction.values[native(
      version,
      currentVersion,
      verifiedLamport,
      order,
      flags,
    )];
  }
  if (version < 0 ||
      version > currentVersion ||
      verifiedLamport < 0 ||
      conflict ||
      deleted ||
      (!known && hasOrder)) {
    return LiveGroupAction.reject;
  }
  final ordered =
      claim != null && claim >= 0 && claim - verifiedLamport <= 1024;
  if (known) {
    return ordered && !hasOrder
        ? LiveGroupAction.attachOrder
        : LiveGroupAction.acknowledge;
  }
  return ordered ? LiveGroupAction.appendOrdered : LiveGroupAction.append;
}

/// The newest signed order belongs to a specific immutable history. A
/// local claim never increases the limit for the next incoming copy.
final class VerifiedGroupOrder<T extends Object> {
  VerifiedGroupOrder(this._verifiedPosition);
  final int Function(T) _verifiedPosition;
  final _maxima = Expando<int>();

  int latest(List<T> rows, {required bool immutable}) {
    if (immutable) {
      final known = _maxima[rows];
      if (known != null) return known;
    }
    var latest = 0;
    for (final row in rows) {
      final position = _verifiedPosition(row);
      if (position > latest) latest = position;
    }
    if (immutable) _maxima[rows] = latest;
    return latest;
  }

  /// Call only for a proven append or remove-then-append of one row.
  /// A removed maximum or duplicate cleanup forces a fresh calculation.
  void upserted(List<T> before, List<T> next, int found) {
    if (next.isEmpty ||
        found < -1 ||
        found >= before.length ||
        next.length != before.length + (found < 0 ? 1 : 0)) {
      return;
    }
    final old = _maxima[before];
    if (old == null) return;
    final added = _verifiedPosition(next.last);
    if (added >= old) {
      _maxima[next] = added;
    } else if (found < 0 || _verifiedPosition(before[found]) < old) {
      _maxima[next] = old;
    }
  }
}
