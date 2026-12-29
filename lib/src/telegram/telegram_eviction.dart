import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';

typedef _Native = Int32 Function(Pointer<Int64>, Size);
typedef _Eviction = int Function(Pointer<Int64>, int);

/// Select a single victim in insertion order without sorting the full
/// dialog list. Drafts are local-only and cannot be reloaded from TDLib.
abstract final class TelegramEviction {
  static final _native = _load();
  static bool get native => _native != null;

  static _Eviction? _load() {
    const symbol = 'conest_telegram_eviction_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Eviction>(symbol, isLeaf: true);
  }

  static int choose(
    Map<int, TgChat> chats, {
    required Map<int, Object> drafts,
    required Set<int> active,
  }) {
    final n = chats.length;
    final select = _native;
    int flags(int id) =>
        (drafts.containsKey(id) ? 1 : 0) | (active.contains(id) ? 2 : 0);
    if (n == 0) throw StateError('Empty Telegram cache.');
    if (select != null && n <= maxTelegramChats) {
      return using((arena) {
        final pointer = arena<Int64>(3 * n);
        final rows = pointer.asTypedList(3 * n);
        var at = 0;
        for (final chat in chats.values) {
          rows[at++] = chat.id;
          rows[at++] = chat.orders['main'] ?? 0;
          rows[at++] = flags(chat.id);
        }
        final victim = select(pointer, n);
        if (victim < 0 || victim >= n) {
          throw StateError('Invalid Telegram eviction.');
        }
        return rows[3 * victim];
      });
    }
    int priority(int flags) => ((flags & 1) << 1) | (flags >> 1);
    var lowest = 4;
    var oldest = 0;
    var choice = 0;
    for (final chat in chats.values) {
      final rank = priority(flags(chat.id));
      final order = chat.orders['main'] ?? 0;
      if (rank < lowest || (rank == lowest && order < oldest)) {
        choice = chat.id;
        oldest = order;
        lowest = rank;
      }
    }
    return choice;
  }
}
