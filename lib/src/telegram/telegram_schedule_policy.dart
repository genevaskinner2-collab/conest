import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native = Uint8 Function(Pointer<Int64>, Size);
typedef _Decide = int Function(Pointer<Int64>, int);

enum TelegramScheduleAction {
  reschedule(1),
  sendNow(2),
  cancelSending(3);

  const TelegramScheduleAction(this._code);
  final int _code;
}

enum TelegramScheduleStep { reject, properties, reload, apply }

typedef TelegramScheduleRow = ({
  TgMessage message,
  int seconds,
  int flags,
  bool plain,
});

/// Reevaluate the same selection after each TDLib lookup. Message text,
/// entities and local account state remain in the adapter.
abstract final class TelegramSchedulePolicy {
  static final _decide = _load();
  static bool get native => _decide != null;

  static _Decide? _load() {
    const symbol = 'conest_telegram_schedule_action_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Decide>(symbol, isLeaf: true);
  }

  static TelegramScheduleStep next(
    TelegramScheduleAction action,
    TelegramScheduleRow selected, {
    required int actor,
    required int now,
    required int? target,
    required bool outsideHistory,
    Map<String, dynamic>? properties,
    TelegramScheduleRow? fresh,
  }) {
    const reject = TelegramScheduleStep.reject;
    if (properties != null && properties['@type'] != 'messageProperties' ||
        selected.flags & ~127 != 0 ||
        (fresh?.flags ?? 0) & ~127 != 0) {
      return reject;
    }
    final message = selected.message;
    final sameText =
        fresh != null && message.content.sameText(fresh.message.content);
    final edit = properties?['can_edit_scheduling_state'] == true;
    final delete = properties?['can_be_deleted_only_for_self'] == true;
    final noRevoke = properties?['can_be_deleted_for_all_users'] == false;
    final decide = _decide;
    if (decide != null) {
      return using((arena) {
        const words = 21;
        final input = arena<Int64>(words);
        void write(int at, TelegramScheduleRow row) {
          final item = row.message;
          input[at] = item.chatId;
          input[at + 1] = item.id;
          input[at + 2] = item.senderId;
          input[at + 3] = item.date.millisecondsSinceEpoch ~/ 1000;
          input[at + 4] = (item.editedAt?.millisecondsSinceEpoch ?? 0) ~/ 1000;
          input[at + 5] = item.replyToId ?? 0;
          input[at + 6] = row.seconds;
          input[at + 7] = row.flags | (row.plain ? 128 : 0);
        }

        write(0, selected);
        write(8, fresh ?? selected);
        input[16] = actor;
        input[17] = now;
        input[18] = action._code;
        input[19] = target ?? 0;
        input[20] =
            (outsideHistory ? 1 : 0) |
            (properties != null ? 2 : 0) |
            (edit ? 4 : 0) |
            (delete ? 8 : 0) |
            (noRevoke ? 16 : 0) |
            (fresh != null ? 32 : 0) |
            (sameText ? 64 : 0);
        return switch (decide(input, words)) {
          1 => TelegramScheduleStep.properties,
          2 => TelegramScheduleStep.reload,
          3 => TelegramScheduleStep.apply,
          _ => reject,
        };
      });
    }

    // Older native libraries and builds without the FFI component.
    const max = TelegramPolicy.maxUser;
    const last = 0x7fffffff;
    final created = message.date.millisecondsSinceEpoch ~/ 1000;
    final edited = (message.editedAt?.millisecondsSinceEpoch ?? 0) ~/ 1000;
    final reply = message.replyToId ?? 0;
    if (actor <= 0 ||
        actor > max ||
        actor != message.senderId ||
        message.chatId == 0 ||
        message.chatId < -max ||
        message.chatId > max ||
        message.id <= 0 ||
        message.id > max ||
        created < 0 ||
        created > last ||
        edited < 0 ||
        edited > last ||
        reply < 0 ||
        reply > max ||
        now <= 0 ||
        now > last ||
        selected.seconds <= now ||
        selected.seconds > last ||
        selected.flags != 7) {
      return reject;
    }
    final cancel = action == TelegramScheduleAction.cancelSending;
    if (action == TelegramScheduleAction.reschedule) {
      if (target == null ||
          target <= now ||
          target > last ||
          target > now + 365 * 86400 ||
          target == selected.seconds) {
        return reject;
      }
    } else if ((target ?? 0) != 0 ||
        !selected.plain ||
        reply != 0 ||
        cancel && !outsideHistory) {
      return reject;
    }
    if (properties == null) {
      return fresh == null ? TelegramScheduleStep.properties : reject;
    }
    if (cancel ? !delete || !noRevoke : !edit) return reject;
    if (fresh == null) return TelegramScheduleStep.reload;
    final row = fresh.message;
    return sameText &&
            fresh.flags == 7 &&
            (action == TelegramScheduleAction.reschedule || fresh.plain) &&
            fresh.seconds == selected.seconds &&
            row.id == message.id &&
            row.chatId == message.chatId &&
            row.senderId == message.senderId &&
            row.date == message.date &&
            row.editedAt == message.editedAt &&
            row.replyToId == message.replyToId
        ? TelegramScheduleStep.apply
        : reject;
  }
}
