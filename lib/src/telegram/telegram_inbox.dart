import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native = Int32 Function(Int64, Int64, Uint8, Int64, Int64);
typedef _Inbox = int Function(int, int, int, int, int);

enum TelegramInboxChange {
  ignore,
  countOnly,
  withMarker;

  static final _native = _load();
  static bool get native => _native != null;

  static _Inbox? _load() {
    const symbol = 'conest_telegram_inbox_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Inbox>(symbol, isLeaf: true);
  }

  static TelegramInboxChange decide(
    int prior,
    int? floor,
    bool current,
    int next,
    int? marker,
  ) {
    final decide = _native;
    if (decide != null) {
      final output = decide(
        prior,
        floor ?? -1,
        current ? 1 : 0,
        next,
        marker ?? -1,
      );
      return switch (output) {
        1 => countOnly,
        2 => withMarker,
        _ => ignore,
      };
    }
    if (next < 0) return ignore;
    if (marker == null) return current || prior != next ? countOnly : ignore;
    if (marker < (floor ?? 0) ||
        (current && marker == floor && prior == next)) {
      return ignore;
    }
    return withMarker;
  }
}
