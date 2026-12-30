import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum AlbumRoute { local, saved, peer }

enum AlbumAction {
  invalid,
  skip,
  local,
  saved,
  peer,
  cancelPending,
  cancelActive,
}

typedef _Native = Int32 Function(Uint8, Uint8, Uint64, Uint8);
typedef _Call = int Function(int, int, int, int);
final _native = _load();
bool get nativeConversationAlbumAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_album_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 0, 15, 1) != 2 ||
        call(1, 0, 15, 1) != 3 ||
        call(2, 0, 15, 1) != 4 ||
        call(2, 1, 511 | (383 << 9), 2) != 53 ||
        call(2, 1, 0, 1) != 0 ||
        call(2, 1, 0, 8) != -1) {
      throw StateError('Album selection ABI mismatch.');
    }
    return call;
  }
  return null;
}

int albumClaim({
  required bool tag,
  required bool author,
  required bool original,
  required bool unique,
  required bool file,
  required bool outbound,
  required bool sender,
  required bool pending,
  required bool inFlight,
}) =>
    (tag ? 1 : 0) |
    (author ? 2 : 0) |
    (original ? 4 : 0) |
    (unique ? 8 : 0) |
    (file ? 16 : 0) |
    (outbound ? 32 : 0) |
    (sender ? 64 : 0) |
    (pending ? 128 : 0) |
    (inFlight ? 256 : 0);

/// Validate the entire selection before any write, including the final
/// partial page. A changed row after an await can be checked on its own.
List<AlbumAction>? albumActions(
  AlbumRoute route, {
  required bool cancel,
  required int length,
  required int Function(int) claim,
}) {
  if (length <= 0) return null;
  final actions = <AlbumAction>[];
  final call = _native;
  for (var base = 0; base < length; base += 7) {
    final count = length - base < 7 ? length - base : 7;
    var rows = 0;
    for (var i = 0; i < count; i++) {
      final row = claim(base + i);
      if (row < 0 || row > 511) return null;
      rows |= row << (i * 9);
    }
    final plan = call != null
        ? call(route.index, cancel ? 1 : 0, rows, count)
        : _legacyPlan(route, cancel, rows, count);
    if (plan <= 0 || plan >> (count * 3) != 0) return null;
    for (var i = 0; i < count; i++) {
      final step = (plan >> (i * 3)) & 7;
      if (step == 0 || step >= AlbumAction.values.length) return null;
      actions.add(AlbumAction.values[step]);
    }
  }
  return actions;
}

// Older libraries without album admission still honor the selection.
int _legacyPlan(AlbumRoute route, bool cancel, int rows, int count) {
  var plan = 0;
  for (var i = 0; i < count; i++) {
    final row = (rows >> (i * 9)) & 511;
    if (row & 15 != 15) return 0;
    final action = !cancel
        ? AlbumAction.local.index + route.index
        : route != AlbumRoute.peer || row & 368 != 368
        ? AlbumAction.skip.index
        : row & 128 != 0
        ? AlbumAction.cancelPending.index
        : AlbumAction.cancelActive.index;
    plan |= action << (i * 3);
  }
  return plan;
}
