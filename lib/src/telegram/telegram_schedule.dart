import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_client.dart';
import 'telegram_models.dart';
import 'telegram_native.dart';

typedef _Native = Int32 Function(Pointer<Int64>, Size, Int64, Pointer<Uint32>);
typedef _Schedule = int Function(Pointer<Int64>, int, int, Pointer<Uint32>);

enum TelegramScheduleResult { accepted, unavailable, unconfirmed }

enum TelegramScheduleAction { reschedule, sendNow, cancelSending }

final class TelegramScheduledMessage {
  TelegramScheduledMessage._(
    this.message,
    this._seconds,
    this._flags,
    this._plain,
  );
  final TgMessage message;
  final int _seconds;
  final int _flags;
  final bool _plain;
  DateTime? get time => _seconds == 0 ? null : tdDateTime(_seconds)!.toLocal();
  bool get repeats => _flags & 8 != 0;
  bool _editable = false;
  bool get editable => _editable;
  bool get canSendNow => editable && _plain;
  bool _consumed = false;

  bool _same(TelegramScheduledMessage fresh) =>
      fresh.editable &&
      fresh._seconds == _seconds &&
      fresh._flags == _flags &&
      fresh.message.id == message.id &&
      fresh.message.chatId == message.chatId &&
      fresh.message.senderId == message.senderId &&
      fresh.message.date == message.date &&
      fresh.message.editedAt == message.editedAt &&
      fresh.message.replyToId == message.replyToId &&
      fresh.message.content.sameText(message.content);
}

/// TDLib remains authoritative. No local send timer, message copies in the
/// live timeline, or automatic replays after an uncertain edit.
final class TelegramSchedule {
  TelegramSchedule(this.client, this.chat)
    : _login = client.bridgeLogin,
      _actor = client.selfUserId,
      _title = chat.title;
  final TelegramClient client;
  final TgChat chat;
  final TelegramBridgeLogin? _login;
  final int _actor;
  final String _title;
  List<TelegramScheduledMessage> _shown = const [];
  bool _busy = false;

  bool get current =>
      _login != null &&
      identical(client.bridgeLogin, _login) &&
      _actor > 0 &&
      client.selfUserId == _actor &&
      identical(client.chats[chat.id], chat) &&
      chat.title == _title &&
      chat.kind != TgChatKind.secret &&
      chat.kind != TgChatKind.other;
  static const _limit = 256;
  static final _native = _load();
  static bool get native => _native != null;

  static _Schedule? _load() {
    const symbol = 'conest_telegram_schedule_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Schedule>(symbol, isLeaf: true);
  }

  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  TelegramScheduledMessage _parse(Object? raw) {
    if (raw is! Map ||
        raw['@type'] != 'message' ||
        tdDecimalInt(raw['chat_id']) != chat.id ||
        tdDecimalInt(raw['id']) == null ||
        raw['is_outgoing'] != true ||
        raw['scheduling_state'] is! Map) {
      throw const FormatException();
    }
    final row = TgMessage.parse(raw);
    if (row == null || !row.scheduled) throw const FormatException();
    final schedule = raw['scheduling_state'] as Map;
    final fixed = schedule['@type'] == 'messageSchedulingStateSendAtDate';
    final online = schedule['@type'] == 'messageSchedulingStateSendWhenOnline';
    if (!fixed &&
        !online &&
        schedule['@type'] != 'messageSchedulingStateSendWhenVideoProcessed') {
      throw const FormatException();
    }
    final seconds = online ? 0 : tdDecimalInt(schedule['send_date']);
    if (seconds == null || (!online && seconds <= 0)) {
      throw const FormatException();
    }
    final sender = raw['sender_id'];
    final own =
        sender is Map &&
        sender['@type'] == 'messageSenderUser' &&
        tdDecimalInt(sender['user_id']) == _actor;
    final repeat = fixed && tdDecimalInt(schedule['repeat_period']) != 0;
    final grouped =
        raw['forward_info'] != null || tdDecimalInt(raw['media_album_id']) != 0;
    final managed =
        tdDecimalInt(raw['paid_message_star_count']) != 0 ||
        raw['suggested_post_info'] != null ||
        raw['import_info'] != null ||
        raw['is_channel_post'] == true ||
        raw['via_bot_user_id'] != 0 ||
        raw['sender_business_bot_user_id'] != 0 ||
        raw['guest_bot_caller_id'] != null ||
        raw['reply_markup'] != null ||
        row.selfDestruct;
    final plain =
        row.content.kind == TgContentKind.text &&
        row.content.text.isNotEmpty &&
        row.content.originalText.length <= 4096;
    final flags =
        (own ? 1 : 0) |
        (plain ? 2 : 0) |
        (fixed ? 4 : 0) |
        (repeat ? 8 : 0) |
        (grouped ? 16 : 0) |
        (managed ? 32 : 0) |
        (row.sendState == TgSendState.sent ? 0 : 64);
    // Send now and cancellation require a complete, visible payload.
    // Rescheduling an existing post keeps its original formatting and links.
    final content = raw['content'];
    final text = content is Map ? content['text'] : null;
    final entities = text is Map ? text['entities'] : null;
    final reviewable =
        plain &&
        raw['reply_to'] == null &&
        raw['sending_state'] == null &&
        content is Map &&
        content['@type'] == 'messageText' &&
        content['link_preview'] == null &&
        text is Map &&
        text['@type'] == 'formattedText' &&
        text['text'] == row.content.text &&
        (entities == null || entities is List && entities.isEmpty);
    return TelegramScheduledMessage._(row, seconds, flags, reviewable);
  }

  List<int> _order(List<TelegramScheduledMessage> rows) {
    final n = rows.length;
    final now = _now;
    final order = _native;
    if (n == 0) return const [];
    if (order != null) {
      return using((arena) {
        final input = arena<Int64>(3 * n);
        final output = arena<Uint32>(n);
        for (var i = 0; i < n; i++) {
          final row = rows[i];
          input[3 * i] = row.message.id;
          input[3 * i + 1] = row._seconds;
          input[3 * i + 2] = row._flags;
        }
        if (order(input, n, now, output) != n) throw const FormatException();
        return List<int>.generate(n, (i) => output[i], growable: false);
      });
    }
    final seen = <int>{};
    final result = <int>[];
    for (var i = 0; i < n; i++) {
      final row = rows[i], id = row.message.id;
      if (id <= 0 ||
          id > 0x1fffffffffffff ||
          !seen.add(id) ||
          row._seconds > 0x7fffffff ||
          now <= 0 ||
          now > 0x7fffffff) {
        throw const FormatException();
      }
      result.add(i | (row._seconds > now && row._flags == 7 ? 0x10000 : 0));
    }
    return result..sort((a, b) {
      final first = rows[a & 0xffff], last = rows[b & 0xffff];
      if (first._seconds == last._seconds) {
        return first.message.id.compareTo(last.message.id);
      }
      if (first._seconds == 0) return 1;
      if (last._seconds == 0) return -1;
      return first._seconds.compareTo(last._seconds);
    });
  }

  Future<List<TelegramScheduledMessage>> _fetch() async {
    final result = await client.engine.send({
      '@type': 'getChatScheduledMessages',
      'chat_id': chat.id,
    });
    final raw = result['messages'];
    if (!current ||
        result['@type'] != 'messages' ||
        raw is! List ||
        raw.length > _limit) {
      throw const FormatException();
    }
    final rows = raw.map(_parse).toList(growable: false);
    final visible = <TelegramScheduledMessage>[];
    for (final slot in _order(rows)) {
      final row = rows[slot & 0xffff];
      if (client.mods.hidden(row.message)) continue;
      row._editable = (slot & 0x10000) != 0;
      visible.add(row);
    }
    return List.unmodifiable(visible);
  }

  Future<List<TelegramScheduledMessage>> load() async {
    if (!current || _busy) throw StateError('Schedule unavailable.');
    _busy = true;
    _shown = const [];
    try {
      return _shown = await _fetch();
    } finally {
      _busy = false;
    }
  }

  Future<bool> reschedule(
    TelegramScheduledMessage selected,
    DateTime when, {
    required bool Function() stillCurrent,
  }) async =>
      await _change(
        selected,
        TelegramScheduleAction.reschedule,
        when.millisecondsSinceEpoch ~/ 1000,
        stillCurrent,
      ) ==
      TelegramScheduleResult.accepted;

  /// Release the selected scheduled message in place. Never recreate the
  /// message or retry after TDLib accepted a request without a known reply.
  Future<TelegramScheduleResult> sendNow(
    TelegramScheduledMessage selected, {
    required bool Function() stillCurrent,
  }) => _change(selected, TelegramScheduleAction.sendNow, null, stillCurrent);

  bool canCancelSending(TelegramScheduledMessage row) =>
      current &&
      chat.canPost &&
      chat.kind != TgChatKind.channel &&
      row.message.chatId == chat.id &&
      row.editable &&
      row._plain &&
      row._seconds > _now &&
      client.separateFromHistory(chat, row.message.id);

  /// Cancel only the selected future server schedule. TDLib distinguishes
  /// scheduled IDs from delivered IDs. Never revoke, send or recreate a row.
  Future<TelegramScheduleResult> cancelSending(
    TelegramScheduledMessage selected, {
    required bool Function() stillCurrent,
  }) => _change(
    selected,
    TelegramScheduleAction.cancelSending,
    null,
    stillCurrent,
  );

  Future<TelegramScheduleResult> _change(
    TelegramScheduledMessage selected,
    TelegramScheduleAction action,
    int? seconds,
    bool Function() stillCurrent,
  ) async {
    final cancel = action == TelegramScheduleAction.cancelSending;
    bool eligible(TelegramScheduledMessage row, int now) => switch (action) {
      TelegramScheduleAction.cancelSending => canCancelSending(row),
      TelegramScheduleAction.sendNow => row.canSendNow,
      TelegramScheduleAction.reschedule =>
        seconds != null &&
            seconds > now &&
            seconds <= 0x7fffffff &&
            seconds <= now + 365 * 86400 &&
            seconds != row._seconds,
    };
    bool valid() {
      final now = _now;
      return current &&
          chat.canPost &&
          stillCurrent() &&
          selected._seconds > now &&
          eligible(selected, now) &&
          !client.mods.hidden(selected.message);
    }

    if (_busy ||
        selected._consumed ||
        !selected.editable ||
        !_shown.contains(selected) ||
        !valid()) {
      return TelegramScheduleResult.unavailable;
    }
    _busy = true;
    selected._consumed = true;
    try {
      final id = selected.message.id;
      final properties = await client.engine.send({
        '@type': 'getMessageProperties',
        'chat_id': chat.id,
        'message_id': id,
      });
      if (!valid() ||
          properties['@type'] != 'messageProperties' ||
          (cancel
              ? properties['can_be_deleted_only_for_self'] != true ||
                    properties['can_be_deleted_for_all_users'] != false
              : properties['can_edit_scheduling_state'] != true)) {
        return TelegramScheduleResult.unavailable;
      }
      final fresh = await _fetch();
      if (!valid() ||
          !fresh.any((row) => selected._same(row) && eligible(row, _now))) {
        return TelegramScheduleResult.unavailable;
      }
      try {
        final reply = await client.engine.send(
          cancel
              ? {
                  '@type': 'deleteMessages',
                  'chat_id': chat.id,
                  'message_ids': [id],
                  'revoke': false,
                }
              : {
                  '@type': 'editMessageSchedulingState',
                  'chat_id': chat.id,
                  'message_id': id,
                  'scheduling_state': seconds == null
                      ? null
                      : {
                          '@type': 'messageSchedulingStateSendAtDate',
                          'send_date': seconds,
                          'repeat_period': 0,
                        },
                },
        );
        return current && reply['@type'] == 'ok'
            ? TelegramScheduleResult.accepted
            : TelegramScheduleResult.unconfirmed;
      } catch (_) {
        if (seconds != null) rethrow;
        return TelegramScheduleResult.unconfirmed;
      }
    } catch (_) {
      // No deletion was dispatched if either preflight lookup failed.
      if (cancel) return TelegramScheduleResult.unavailable;
      rethrow;
    } finally {
      _busy = false;
    }
  }
}
