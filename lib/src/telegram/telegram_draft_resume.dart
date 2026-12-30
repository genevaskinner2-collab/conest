import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native = Uint8 Function(Pointer<Int64>, Size);
typedef _Check = int Function(Pointer<Int64>, int);
typedef TelegramDraftScope = ({int actor, int chat, int kind, int peer});

/// Numeric composer admission. The secret session binding and text stay
/// with the running client, outside the ABI and all persistence paths.
abstract final class TelegramDraftResume {
  static final _check = _load();
  static bool get native => _check != null;
  static _Check? _load() {
    const symbol = 'conest_telegram_draft_resume_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Check>(symbol, isLeaf: true);
  }

  static TelegramDraftScope scope(int actor, TgChat chat) {
    final (kind, peer) = switch (chat.kind) {
      TgChatKind.private => (1, chat.userId),
      TgChatKind.saved => (2, chat.userId),
      TgChatKind.group when chat.basicGroupId > 0 && chat.supergroupId == 0 => (
        3,
        chat.basicGroupId,
      ),
      TgChatKind.group when chat.basicGroupId == 0 => (4, chat.supergroupId),
      TgChatKind.channel => (5, chat.supergroupId),
      _ => (0, 0),
    };
    return (actor: actor, chat: chat.id, kind: kind, peer: peer);
  }

  static bool accept(
    TelegramDraftScope origin,
    TelegramDraftScope current,
    int units, {
    required bool sameSession,
    required bool writable,
    required bool reply,
    required bool attempted,
  }) {
    final check = _check;
    if (check != null) {
      return using((arena) {
        final input = arena<Int64>(10);
        input.asTypedList(10).setAll(0, [
          origin.actor,
          origin.chat,
          origin.kind,
          origin.peer,
          current.actor,
          current.chat,
          current.kind,
          current.peer,
          units,
          (sameSession ? 1 : 0) |
              (writable ? 2 : 0) |
              (reply ? 4 : 0) |
              (attempted ? 8 : 0),
        ]);
        return check(input, 10) == 1;
      });
    }
    const max = TelegramPolicy.maxUser;
    return sameSession &&
        writable &&
        !reply &&
        !attempted &&
        origin == current &&
        units > 0 &&
        units <= maxTelegramTextChars &&
        origin.actor > 0 &&
        origin.actor <= max &&
        origin.chat != 0 &&
        origin.chat >= -max &&
        origin.chat <= max &&
        origin.peer > 0 &&
        origin.peer <= max &&
        switch (origin.kind) {
          1 => origin.peer != origin.actor,
          2 => origin.peer == origin.actor,
          3 || 4 || 5 => true,
          _ => false,
        };
  }
}
