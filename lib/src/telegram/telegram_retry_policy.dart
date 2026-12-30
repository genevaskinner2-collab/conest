import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';

typedef _Native = Uint8 Function(Pointer<Int64>, Size);
typedef _Check = int Function(Pointer<Int64>, int);

/// Compare a failed outgoing row with TDLib before retrying or discarding.
/// Message text, attachment names and paths stay local.
abstract final class TelegramRetryPolicy {
  static final _check = _load('conest_telegram_retry_v1');
  static final _identity = _load('conest_telegram_failed_row_v1');
  static bool get native => _check != null;
  static bool get nativeIdentity => _identity != null;

  static _Check? _load(String symbol) {
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Check>(symbol, isLeaf: true);
  }

  static bool matches(TgMessage shown, Map<String, dynamic> result) =>
      _matches(shown, result, retry: true);

  // Identity alone never grants either a resend or a deletion.
  static bool sameFailedRow(TgMessage shown, Map<String, dynamic> result) =>
      _matches(shown, result, retry: false);

  static bool _matches(
    TgMessage shown,
    Map<String, dynamic> result, {
    required bool retry,
  }) {
    final fresh = TgMessage.live(result, destination: shown.chatId);
    final state = result['sending_state'];
    final sender = result['sender_id'];
    if (fresh == null ||
        state is! Map ||
        state['@type'] != 'messageSendingStateFailed' ||
        sender is! Map ||
        sender['@type'] != 'messageSenderUser' &&
            sender['@type'] != 'messageSenderChat' ||
        tdDecimalInt(result['date']) == null ||
        result.containsKey('edit_date') &&
            tdDecimalInt(result['edit_date']) == null) {
      return false;
    }

    // Display rows suppress a foreign or unrecognized reply. Both actions must
    // still distinguish either one from an actual standalone message.
    final reply = result['reply_to'];
    var source = 0;
    if (reply != null) {
      if (reply is! Map ||
          reply['@type'] != 'messageReplyToMessage' ||
          (tdDecimalInt(reply['message_id']) ?? 0) <= 0) {
        return false;
      }
      if (reply.containsKey('chat_id')) {
        final chat = tdDecimalInt(reply['chat_id']);
        if (chat == null) return false;
        source = chat;
      }
    }
    final content = fresh.content;
    final ballot = shown.content.poll;
    if (content.kind != shown.content.kind ||
        !content.sameText(shown.content) ||
        content.file?.name != shown.content.file?.name ||
        ballot != null &&
            (content.poll == null || !ballot.sameBallot(content.poll!))) {
      return false;
    }

    final stars = tdDecimalInt(state['required_paid_message_star_count']) ?? -1;
    final conditions =
        (state['can_retry'] == true ? 1 : 0) |
        (state['need_another_sender'] == false ? 0 : 2) |
        (state['need_another_reply_quote'] == false ? 0 : 4) |
        (state['need_drop_reply'] == false ? 0 : 8) |
        (state['retry_after'] == 0 ? 0 : 16);
    final check = retry ? _check : _identity;
    if (check != null) {
      return using((arena) {
        final words = retry ? 21 : 19;
        final input = arena<Int64>(words);
        _write(input, shown);
        _write(input + 9, fresh);
        input[18] = source;
        if (retry) {
          input[19] = stars;
          input[20] = conditions;
        }
        return check(input, words) == 1;
      });
    }

    // Compatibility with a package from before the retry policy.
    final file = content.file;
    final size = shown.content.file?.size ?? 0;
    final bytes = file?.size ?? 0;
    final replyId = fresh.replyToId ?? 0;
    return (!retry || conditions == 1 && stars == 0) &&
        fresh.id == shown.id &&
        fresh.outgoing &&
        fresh.sendState == TgSendState.failed &&
        !fresh.scheduled &&
        _flags(fresh) == _flags(shown) &&
        fresh.senderId == shown.senderId &&
        fresh.senderId != 0 &&
        fresh.senderId > -(1 << 53) &&
        fresh.senderId < 1 << 53 &&
        (fresh.senderId > 0 || fresh.senderIsChat) &&
        fresh.date == shown.date &&
        fresh.editedAt == shown.editedAt &&
        _seconds(fresh.date) >= 0 &&
        _seconds(fresh.date) <= 0x7fffffff &&
        _seconds(fresh.editedAt) >= 0 &&
        _seconds(fresh.editedAt) <= 0x7fffffff &&
        fresh.replyToId == shown.replyToId &&
        replyId >= 0 &&
        replyId < 1 << 53 &&
        (source == 0 || source == shown.chatId && replyId > 0) &&
        file?.id == shown.content.file?.id &&
        (file == null || file.id > 0 && file.id <= 0x7fffffff) &&
        size >= 0 &&
        bytes >= 0 &&
        (size == 0 || size == bytes);
  }

  static int _seconds(DateTime? date) =>
      (date?.millisecondsSinceEpoch ?? 0) ~/ 1000;

  static int _flags(TgMessage row) =>
      (row.outgoing ? 1 : 0) |
      (row.sendState == TgSendState.failed ? 2 : 0) |
      (row.scheduled ? 4 : 0) |
      (row.selfDestruct ? 8 : 0) |
      (!row.canBeSaved ? 16 : 0) |
      (row.content.mediaSpoiler ? 32 : 0) |
      (row.content.secret ? 64 : 0) |
      (row.content.captionAboveMedia ? 128 : 0) |
      (row.senderIsChat ? 256 : 0);

  static void _write(Pointer<Int64> dest, TgMessage row) {
    dest[0] = row.chatId;
    dest[1] = row.id;
    dest[2] = row.senderId;
    dest[3] = _seconds(row.date);
    dest[4] = _seconds(row.editedAt);
    dest[5] = row.replyToId ?? 0;
    dest[6] = row.content.file?.id ?? 0;
    dest[7] = row.content.file?.size ?? 0;
    dest[8] = _flags(row);
  }
}
