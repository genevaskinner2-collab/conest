import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native =
    Uint8 Function(Uint8, Int64, Int64, Int64, Int64, Uint8, Uint8);
typedef _Plan = int Function(int, int, int, int, int, int, int);

enum TelegramUpdateKind { preview, success, failure }

enum TelegramFinalCopy { absent, sent, conflict }

/// A TDLib send can finish before its request returns. Treat a matching
/// pending copy, its preview and an existing final row independently.
extension type const TelegramMessageUpdate._(int _bits) {
  bool get accepted => _bits & 1 != 0;
  bool get changeCached => _bits & 2 != 0;
  bool get changePreview => _bits & 4 != 0;
  bool get publish => _bits & 8 != 0;

  static final _native = _load();
  static bool get native => _native != null;

  static _Plan? _load() {
    const symbol = 'conest_telegram_message_update_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
  }

  static TelegramMessageUpdate decide({
    required TelegramUpdateKind kind,
    required int destination,
    required int chat,
    required int id,
    required bool outgoing,
    required Object? sendingState,
    required bool scheduled,
    int localId = 0,
    bool cached = false,
    bool preview = false,
    TelegramFinalCopy existing = TelegramFinalCopy.absent,
  }) {
    final state = switch (sendingState) {
      null => outgoing ? 1 : 0,
      {'@type': 'messageSendingStatePending'} when outgoing => 2,
      {'@type': 'messageSendingStateFailed'} when outgoing => 3,
      _ => 4,
    };
    final plan = _native;
    if (plan != null) {
      return TelegramMessageUpdate._(
        plan(
          kind.index,
          destination,
          chat,
          id,
          localId,
          state,
          (cached ? 1 : 0) |
              (preview ? 2 : 0) |
              (existing.index << 2) |
              (scheduled ? 16 : 0),
        ),
      );
    }

    // Older native libraries use the same event rules locally.
    const reject = TelegramMessageUpdate._(0);
    const accept = TelegramMessageUpdate._(1);
    const max = (1 << 53) - 1;
    if (chat != destination ||
        chat == 0 ||
        chat < -max ||
        chat > max ||
        id <= 0 ||
        id > max ||
        state > 3) {
      return reject;
    }
    if (kind == TelegramUpdateKind.preview) {
      return localId == 0 &&
              !cached &&
              !preview &&
              existing == TelegramFinalCopy.absent &&
              !scheduled
          ? accept
          : reject;
    }
    final success = kind == TelegramUpdateKind.success;
    if (localId <= 0 ||
        localId > max ||
        (state != 1 && (success || state != 3)) ||
        (success && existing == TelegramFinalCopy.conflict)) {
      return reject;
    }
    if (scheduled) return accept;
    return TelegramMessageUpdate._(
      1 |
          (cached ? 2 : 0) |
          (preview ? 4 : 0) |
          (success && existing == TelegramFinalCopy.absent ? 8 : 0),
    );
  }
}
