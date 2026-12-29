import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64, Uint8);
typedef _Outbox = int Function(int, int, int, int);

enum TelegramReceipt {
  hidden,
  sent,
  read;

  static final _native = _load();
  static bool get native => _native != null;
  static _Outbox? _load() {
    const symbol = 'conest_telegram_outbox_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Outbox>(symbol, isLeaf: true);
  }

  static int advance(int prior, int marker) =>
      _decide(prior, marker, 0, 0) >> 2;

  static TelegramReceipt forMessage(
    int marker,
    int id, {
    required bool direct,
    required bool outgoing,
    required bool sent,
    required bool scheduled,
    required bool selfDestruct,
    required bool deleted,
  }) {
    final flags =
        (direct ? 1 : 0) |
        (outgoing ? 2 : 0) |
        (sent ? 4 : 0) |
        (scheduled ? 8 : 0) |
        (selfDestruct ? 16 : 0) |
        (deleted ? 32 : 0);
    return switch (_decide(marker, 0, id, flags) & 3) {
      1 => TelegramReceipt.sent,
      2 => TelegramReceipt.read,
      _ => TelegramReceipt.hidden,
    };
  }

  static int _decide(int prior, int marker, int message, int flags) {
    final decide = _native;
    if (decide != null) return decide(prior, marker, message, flags);
    const max = 0x1fffffffffffff;
    final old = prior >= 0 && prior <= max ? prior : 0;
    final next = marker >= old && marker <= max ? marker : old;
    final status = flags != 7 || message <= 0 || message > max
        ? 0
        : message <= next
        ? 2
        : 1;
    return (next << 2) | status;
  }
}
