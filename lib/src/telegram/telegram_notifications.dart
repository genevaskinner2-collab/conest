part of 'telegram_service.dart';

Map? _notificationRecord(Object? source, _Session session) {
  if (source is! Map) return null;
  if (session.original) return source;
  final others = source['localMods'];
  final record = others is Map ? others[session.id] : null;
  return record is Map ? record : null;
}

void _setNotificationActor(Map<String, Object?> record, int? actor) {
  if (actor == null) {
    record.remove('notificationActor');
  } else {
    record['notificationActor'] = actor;
  }
}

Map<String, Object?> _notificationSettings(
  Object? source,
  _Session session,
  int? actor,
) {
  Map<String, Object?> copy(Object? value) {
    if (value == null) return {};
    if (value is! Map<String, Object?>) throw const FormatException();
    return {...value};
  }

  final settings = copy(source);
  if (session.original) {
    _setNotificationActor(settings, actor);
  } else {
    final others = copy(settings['localMods']);
    final record = copy(others[session.id]);
    _setNotificationActor(record, actor);
    others[session.id] = record;
    settings['localMods'] = others;
  }
  return settings;
}

typedef _Notice = ({
  String token,
  TelegramBridgeLogin login,
  int group,
  int notification,
  int chat,
  int message,
});

/// One active notification per room, scoped to this TDLib engine. Nothing
/// in this table is serialized or included in a system notification.
final class _TelegramNotifications {
  _TelegramNotifications(this.service, this.client);

  final TelegramService service;
  final TelegramClient client;
  static const _capacity = 32;
  final _shown = <int, _Notice>{};
  TelegramNotices _replay = TelegramNotices();
  int _pending = 0;

  bool _eligible(TgChat? chat, int message) =>
      chat != null &&
      !chat.muted &&
      (chat.kind == TgChatKind.private ||
          chat.kind == TgChatKind.group ||
          chat.kind == TgChatKind.channel) &&
      (chat.currentInboxMarker ?? 0) < message &&
      _replay.allowed(chat.id, message);

  bool _current(_Notice notice) =>
      service._currentLogin(client, notice.login) &&
      service._deliverNotifications &&
      (service.notificationsAllowed?.call() ?? true) &&
      _eligible(client.chats[notice.chat], notice.message) &&
      _shown[notice.chat]?.token == notice.token;

  void update(Map<String, dynamic> update) {
    final login = client.bridgeLogin;
    if (login == null || !service._currentLogin(client, login)) return;
    final group = tdDecimalInt(update['notification_group_id']);
    if (group == null || group <= 0) return;
    // A changed notification can replace a message with an edit, reaction
    // or other payload. Retire our copy until TDLib announces a new one.
    if (update['@type'] == 'updateNotification') {
      final changed = update['notification'];
      if (changed is! Map) return;
      final id = tdDecimalInt(changed['id']);
      if (id == null) return;
      _replay.observe(group, 0, const [], [id]);
      for (final notice in _shown.values) {
        if (notice.group == group && notice.notification == id) {
          _remove(notice);
          break;
        }
      }
      return;
    }
    final id = tdDecimalInt(update['chat_id']);
    final chat = client.chats[id];
    if (id == null || id == 0 || chat == null) return;
    final prior = _shown[id];
    final removed = update['removed_notification_ids'];
    final total = tdDecimalInt(update['total_count']);
    final added = update['added_notifications'];
    final sameGroup = prior != null && prior.group == group;
    int number(Object? item) => item is Map && item['@type'] == 'notification'
        ? tdDecimalInt(item['id']) ?? 0
        : 0;
    final plan = _replay.observe(
      group,
      sameGroup ? prior.notification : 0,
      added is List ? added.map(number) : const [],
      removed is List
          ? removed.map((item) => tdDecimalInt(item) ?? 0)
          : const [],
    );
    if (sameGroup && (total == 0 || plan.retire)) _remove(prior);
    final index = plan.index;
    if (index == null || total == null || total <= 0 || added is! List) return;
    final selected = added[index] as Map;
    final latest = number(selected);
    if (!service._deliverNotifications ||
        !(service.notificationsAllowed?.call() ?? true) ||
        _pending >= _capacity) {
      return;
    }
    final kind = selected['type'];
    final silent = selected['is_silent'];
    if (kind is! Map ||
        kind['@type'] != 'notificationTypeNewMessage' ||
        silent is! bool) {
      return;
    }
    final raw = kind['message'];
    if (raw is! Map ||
        raw['@type'] != 'message' ||
        raw['is_outgoing'] != false ||
        tdDecimalInt(raw['chat_id']) != id ||
        raw['sending_state'] != null ||
        raw['scheduling_state'] != null) {
      return;
    }
    final message = tdDecimalInt(raw['id']);
    if (message == null || !_eligible(chat, message)) return;
    final row = TgMessage.parse(raw);
    if (row == null ||
        row.editedAt != null ||
        row.content.kind == TgContentKind.other ||
        client.mods.hidden(row)) {
      return;
    }
    if (prior != null) {
      if (prior.message >= message) return;
      _remove(prior);
    }
    if (_shown.length >= _capacity) _remove(_shown.values.first);
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    final notice = (
      token: 'tg-notice-$token',
      login: login,
      chat: id,
      group: group,
      notification: latest,
      message: message,
    );
    _shown[id] = notice;
    unawaited(_show(notice, silent, chat.kind != TgChatKind.private));
  }

  Future<void> _show(_Notice notice, bool silent, bool group) async {
    _pending++;
    try {
      await service.showNotification!(notice.token, silent, group);
      // Dismiss again if the platform finished showing it after a removal.
      if (!_current(notice)) {
        if (_shown[notice.chat]?.token == notice.token) {
          _remove(notice);
        } else {
          await _dismiss(notice.token);
        }
      }
    } catch (error) {
      _remove(notice);
      service.log?.call('Telegram notification failed (${error.runtimeType}).');
    } finally {
      _pending--;
    }
  }

  Future<void> _dismiss(String token) async {
    try {
      await service.dismissNotification!(token);
    } catch (error) {
      service.log?.call('Telegram dismissal failed (${error.runtimeType}).');
    }
  }

  void _remove(_Notice notice) {
    if (_shown[notice.chat]?.token != notice.token) return;
    _shown.remove(notice.chat);
    unawaited(_dismiss(notice.token));
  }

  void withdraw(int chat, int message) {
    _replay.withdraw(chat, message);
    final prior = _shown[chat];
    if (prior != null && prior.message == message) _remove(prior);
  }

  void recheck(int? chatId) {
    if (chatId == null) {
      dismissAll();
      _replay = TelegramNotices();
      return;
    }
    final prior = _shown[chatId];
    if (prior != null &&
        (!_current(prior) || client.chats[chatId]?.unread == 0)) {
      _remove(prior);
    }
  }

  void dismissAll() {
    for (final notice in _shown.values.toList()) {
      _remove(notice);
    }
  }

  ({TelegramClient client, int chatId, TelegramBridgeLogin login})? take(
    String token,
  ) {
    final row = _shown.values.where((n) => n.token == token).firstOrNull;
    if (row == null) return null;
    final valid = _current(row);
    _remove(row);
    return valid ? (client: client, chatId: row.chat, login: row.login) : null;
  }
}
