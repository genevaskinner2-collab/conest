import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_models.dart';

typedef _Native =
    Int32 Function(Pointer<Int64>, Pointer<Uint8>, Size, Pointer<Uint32>);
typedef _Order =
    int Function(Pointer<Int64>, Pointer<Uint8>, int, Pointer<Uint32>);

typedef _NativeFilter =
    Int32 Function(Pointer<Uint8>, Size, Uint8, Pointer<Uint16>);
typedef _Filter = int Function(Pointer<Uint8>, int, int, Pointer<Uint16>);

enum TelegramDialogFilter {
  all(0),
  unread(1),
  direct(2),
  groups(3),
  channels(4),
  drafts(5),
  mentions(6),
  reactions(7);

  const TelegramDialogFilter(this._code);
  final int _code;
}

abstract final class TelegramDialogs {
  static final _order = _load();
  static bool get native => _order != null;

  static _Order? _load() {
    const symbol = 'conest_telegram_dialogs_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Order>(symbol, isLeaf: true);
  }

  static final _filter = _loadFilter();
  static bool get nativeFilter => _filter != null;
  static _Filter? _loadFilter() {
    const symbol = 'conest_telegram_dialog_filter_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_NativeFilter, _Filter>(symbol, isLeaf: true);
  }

  /// Keep the TDLib order of the current list. Passing no filter has
  /// no per-chat cost. Only the draft view consults composer presence.
  static List<TgChat> filter(
    List<TgChat> rows,
    TelegramDialogFilter choice,
    bool Function(TgChat) hasDraft,
  ) {
    if (rows.isEmpty || choice == TelegramDialogFilter.all) return rows;
    final n = rows.length;
    final select = _filter;
    if (select != null && n <= maxTelegramChats) {
      return using((arena) {
        final input = arena<Uint8>(n);
        for (var i = 0; i < n; i++) {
          final row = rows[i];
          final kind = switch (row.kind) {
            TgChatKind.other => 0,
            TgChatKind.private => 1,
            TgChatKind.group => 2,
            TgChatKind.channel => 3,
            TgChatKind.secret => 4,
            TgChatKind.saved => 5,
          };
          input[i] =
              kind |
              (row.unread > 0 ? 8 : 0) |
              (row.markedUnread ? 16 : 0) |
              (row.unreadMentions > 0 ? 32 : 0) |
              (row.unreadReactions > 0 ? 64 : 0) |
              (choice == TelegramDialogFilter.drafts && hasDraft(row)
                  ? 128
                  : 0);
        }
        final out = arena<Uint16>(n);
        final length = select(input, n, choice._code, out);
        if (length < 0 || length > n) return const <TgChat>[];
        var previous = -1;
        final result = <TgChat>[];
        for (var i = 0; i < length; i++) {
          final index = out[i];
          if (index <= previous || index >= n) return const <TgChat>[];
          result.add(rows[index]);
          previous = index;
        }
        return result;
      });
    }
    bool matches(TgChat row) => switch (choice) {
      TelegramDialogFilter.all => true,
      TelegramDialogFilter.unread =>
        row.unread > 0 ||
            row.markedUnread ||
            row.unreadMentions > 0 ||
            row.unreadReactions > 0,
      TelegramDialogFilter.direct =>
        row.kind == TgChatKind.private ||
            row.kind == TgChatKind.secret ||
            row.kind == TgChatKind.saved,
      TelegramDialogFilter.groups => row.kind == TgChatKind.group,
      TelegramDialogFilter.channels => row.kind == TgChatKind.channel,
      TelegramDialogFilter.drafts => hasDraft(row),
      TelegramDialogFilter.mentions => row.unreadMentions > 0,
      TelegramDialogFilter.reactions => row.unreadReactions > 0,
    };
    return rows.where(matches).toList(growable: false);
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
