import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_models.dart';

typedef _Native = Int32 Function(Int64, Pointer<Int64>, Pointer<Uint8>, Size);
typedef _Unread = int Function(int, Pointer<Int64>, Pointer<Uint8>, int);

/// One latest page and at most one continuation, both in TDLib order.
final class TelegramUnread {
  const TelegramUnread._(this._decision);
  static const invalid = TelegramUnread._(-1);
  static const older = TelegramUnread._(-2);
  static const missing = TelegramUnread._(-3);
  static const noIncoming = TelegramUnread._(-4);

  final int _decision;
  bool get foundMarker => _decision >= 0 || _decision == -4;
  int? get index => _decision >= 0 ? _decision : null;

  static final _native = _load();
  static bool get native => _native != null;
  static _Unread? _load() {
    const symbol = 'conest_telegram_unread_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Unread>(symbol, isLeaf: true);
  }

  static TelegramUnread plan(int marker, List<TgMessage> rows) {
    final n = rows.length;
    if (n == 0 || n > 100 || marker <= 0) return invalid;
    final decide = _native;
    if (decide != null) {
      return using((arena) {
        final ids = arena<Int64>(n);
        final outgoing = arena<Uint8>(n);
        for (var i = 0; i < n; i++) {
          ids[i] = rows[i].id;
          outgoing[i] = rows[i].outgoing ? 1 : 0;
        }
        final raw = decide(marker, ids, outgoing, n);
        return switch (raw) {
          -2 => older,
          -3 => missing,
          -4 => noIncoming,
          _ => raw >= 0 && raw < n ? TelegramUnread._(raw) : invalid,
        };
      });
    }
    if (rows.last.id <= 0) return invalid;
    for (var i = 1; i < n; i++) {
      if (rows[i].id >= rows[i - 1].id) return invalid;
    }
    if (rows.last.id > marker) return older;
    final at = rows.indexWhere((row) => row.id == marker);
    if (at < 0) return missing;
    for (var i = at - 1; i >= 0; i--) {
      if (!rows[i].outgoing) return TelegramUnread._(i);
    }
    return noIncoming;
  }
}
