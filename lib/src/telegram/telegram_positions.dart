import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';

typedef _Native =
    Int32 Function(Pointer<Int64>, Size, Size, Uint8, Pointer<Uint8>);
typedef _Plan = int Function(Pointer<Int64>, int, int, int, Pointer<Uint8>);

/// Archive = -1, main = 0, positive identifiers name a folder.
typedef TelegramPosition = ({int list, int order, bool pinned});

abstract final class TelegramPositions {
  static const maxFolders = 64;
  static const maxLists = maxFolders + 2;
  static final _plan = _load();
  static bool get native => _plan != null;

  static _Plan? _load() {
    const symbol = 'conest_telegram_positions_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
  }

  /// Input contains existing positions followed by one complete replacement
  /// or a single delta. Earlier indices remove rows, later ones publish them.
  /// A malformed snapshot never grants permission to drop omitted lists.
  static List<int>? changes(
    List<TelegramPosition> rows,
    int prior, {
    required bool replace,
  }) {
    final count = rows.length;
    final next = count - prior;
    if (prior < 0 ||
        prior > maxLists ||
        next < 0 ||
        next > maxLists ||
        !replace && next != 1) {
      return null;
    }
    if (count == 0) return const [];
    final plan = _plan;
    if (plan != null) {
      return using((arena) {
        final input = arena<Int64>(3 * count);
        final out = arena<Uint8>(count);
        for (var i = 0; i < count; i++) {
          final row = rows[i];
          input[i * 3] = row.list;
          input[i * 3 + 1] = row.order;
          input[i * 3 + 2] = row.pinned ? 1 : 0;
        }
        final size = plan(input, prior, next, replace ? 1 : 0, out);
        if (size < 0 || size > count) return null;
        if (size == 0) return const <int>[];
        final indices = List<int>.filled(size, 0);
        for (var i = 0; i < size; i++) {
          final index = out[i];
          if (index >= count ||
              i > 0 && index <= indices[i - 1] ||
              index >= prior && rows[index].order == 0) {
            return null;
          }
          indices[i] = index;
        }
        return indices;
      });
    }

    // Older packages have no native position planner.
    final before = <int, TelegramPosition>{};
    final after = <int, TelegramPosition>{};
    for (var i = 0; i < count; i++) {
      final row = rows[i];
      final side = i < prior ? before : after;
      if (row.list < -1 ||
          row.list > 0x7fffffff ||
          side.containsKey(row.list)) {
        return null;
      }
      side[row.list] = row;
    }
    final changed = <int>[];
    for (var i = 0; i < prior; i++) {
      final row = after[rows[i].list];
      if (row == null ? replace : row.order == 0) changed.add(i);
    }
    for (var i = prior; i < count; i++) {
      final row = rows[i];
      if (row.order == 0) continue;
      final old = before[row.list];
      if (!replace && prior == maxLists && old == null) return null;
      if (old != row) changed.add(i);
    }
    return changed;
  }
}
