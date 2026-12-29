import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native = Uint8 Function(Uint8);
typedef _Access = int Function(int);

extension type const TelegramContentAccess._(int _bits) {
  bool get copy => _bits & 1 != 0;
  bool get forward => _bits & 2 != 0;
  bool get external => _bits & 4 != 0;
  bool get fetch => _bits & 8 != 0;
  bool get bridge => _bits & 16 != 0;

  static final _native = _load();
  static bool get native => _native != null;

  static _Access? _load() {
    const symbol = 'conest_telegram_content_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Access>(symbol, isLeaf: true);
  }

  static TelegramContentAccess decide({
    required bool protectedChat,
    required bool protectedMessage,
    required bool selfDestruct,
    required bool privateOnly,
    required bool unsent,
    required bool scheduled,
    required bool deleted,
    required bool internalViewer,
  }) {
    final decide = _native;
    if (decide != null) {
      return TelegramContentAccess._(
        decide(
          (protectedChat ? 1 : 0) |
              (protectedMessage ? 2 : 0) |
              (selfDestruct ? 4 : 0) |
              (privateOnly ? 8 : 0) |
              (unsent ? 16 : 0) |
              (scheduled ? 32 : 0) |
              (deleted ? 64 : 0) |
              (internalViewer ? 128 : 0),
        ),
      );
    }
    if (selfDestruct || scheduled || deleted) {
      return const TelegramContentAccess._(0);
    }
    if (protectedChat || protectedMessage || privateOnly) {
      return TelegramContentAccess._(internalViewer ? 8 : 0);
    }
    return TelegramContentAccess._(unsent ? 13 : 31);
  }
}
