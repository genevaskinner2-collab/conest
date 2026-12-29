import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../native_library.dart';
import 'telegram_models.dart';

typedef _Native =
    Int32 Function(Pointer<Int64>, Pointer<Uint8>, Size, Pointer<Uint32>);
typedef _Order =
    int Function(Pointer<Int64>, Pointer<Uint8>, int, Pointer<Uint32>);

abstract final class TelegramDialogs {
  static final _order = _load();
  static bool get native => _order != null;

  static _Order? _load() {
    const symbol = 'conest_telegram_dialogs_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      return library.lookupFunction<_Native, _Order>(symbol, isLeaf: true);
    }
    return null;
  }

  /// Send numeric list positions once per changed permutation. Exact ties
  /// use the original Dart ordering to preserve existing scroll positions.
  static List<int> order(List<int> keys) => _select(keys, null);

  static List<TgChat> targets(Iterable<TgChat> chats, int origin) {
    final rows = chats.toList(growable: false);
    final keys = <int>[];
    final flags = <int>[];
    for (final row in rows) {
      final kind = switch (row.kind) {
        TgChatKind.private => 1,
        TgChatKind.group => 2,
        _ => 0,
      };
      keys.add(
        row.orders['main'] ??
            row.orders['archive'] ??
            row.orders.values.firstOrNull ??
            0,
      );
      flags.add(
        kind |
            (row.canPost ? 8 : 0) |
            (row.id == origin || row.id == 0 ? 16 : 0),
      );
    }
    return [for (final index in _select(keys, flags)) rows[index]];
  }

  static List<int> _select(List<int> keys, List<int>? flags) {
    final n = keys.length;
    final order = _order;
    if (n == 0) return const [];
    if (order != null && n <= maxTelegramChats) {
      final result = using((arena) {
        final input = arena<Int64>(n);
        input.asTypedList(n).setAll(0, keys);
        final mask = flags == null ? nullptr.cast<Uint8>() : arena<Uint8>(n);
        if (flags != null) mask.asTypedList(n).setAll(0, flags);
        final out = arena<Uint32>(n);
        final raw = order(input, mask, n, out);
        final length = raw & 0xffff;
        if (raw < 0 ||
            raw > 0x10000 + n ||
            length > n ||
            (flags == null && length != n)) {
          throw StateError('Invalid Telegram dialog order');
        }
        if (flags == null && raw & 0x10000 != 0) return null;
        return List<int>.generate(length, (i) {
          final index = out[i];
          if (index >= n) throw StateError('Invalid Telegram dialog index');
          return index;
        }, growable: false);
      });
      if (result != null) return result;
    }
    if (flags == null) {
      return List.generate(n, (i) => i, growable: false)
        ..sort((a, b) => keys[b].compareTo(keys[a]));
    }
    return [
      for (var i = 0; i < n; i++)
        if (keys[i] > 0 && (flags[i] == 9 || flags[i] == 10)) i,
    ]..sort((a, b) {
      final cmp = keys[b].compareTo(keys[a]);
      return cmp == 0 ? a.compareTo(b) : cmp;
    });
  }
}
