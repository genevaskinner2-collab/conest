import 'dart:async';
import 'dart:collection';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_models.dart';

part 'telegram_bridge_policy.dart';

/// Which Telegram chats this device relays to the account's other devices
/// (M30 bridge): Saved Messages and chats the user chose. Only message
/// text goes, never the login session, the database key or any file.
class TelegramBridgeSettings {
  TelegramBridgeSettings({bool savedMessages = false, Set<int>? chats})
    : _savedMessages = savedMessages,
      chats = chats ?? <int>{};

  static const int maxChats = 50;

  bool _savedMessages;
  bool get savedMessages => _savedMessages;
  set savedMessages(bool value) {
    if (!value) _savedChoice = null;
    _savedMessages = value;
  }

  // At most one grant per enabled chat plus Saved. Disabling a choice
  // retires only that grant, even if re-enabled before the batch flushes.
  Object? _savedChoice;
  final _choices = <int, Object>{};

  bool Function()? _pendingChoice(Map<String, Object?> event) {
    if (event['saved'] == true) {
      if (!savedMessages) return null;
      final choice = _savedChoice ??= Object();
      return () => identical(choice, _savedChoice);
    }
    final id = tdDecimalInt(event['chat']);
    if (id == null || !chats.contains(id)) return null;
    if (_choices.length >= maxChats && !_choices.containsKey(id)) return null;
    final choice = _choices[id] ??= Object();
    return () => identical(choice, _choices[id]) && chats.contains(id);
  }

  final Set<int> chats;

  // A menu that has stayed open through two opposing choices is stale
  // even when the displayed checkmark matches the final setting.
  Object _chatRevision = Object();
  Object get chatRevision => _chatRevision;

  bool get any => savedMessages || chats.isNotEmpty;

  bool relays(TgChat chat) =>
      chat.kind == TgChatKind.saved ? savedMessages : chats.contains(chat.id);

  /// Adds or removes [chatId]; false when the limit is reached.
  bool setChat(int chatId, bool on) {
    if (!on) {
      _choices.remove(chatId);
      if (chats.remove(chatId)) _chatRevision = Object();
      return true;
    }
    if (chats.length >= maxChats && !chats.contains(chatId)) return false;
    if (chats.add(chatId)) _chatRevision = Object();
    return true;
  }

  Map<String, Object?> toJson() => {
    'saved': savedMessages,
    'chats': chats.toList(),
  };

  static TelegramBridgeSettings fromJson(Object? json) {
    final settings = TelegramBridgeSettings();
    if (json is! Map) return settings;
    settings.savedMessages = json['saved'] == true;
    final chats = json['chats'];
    if (chats is List) {
      for (final id in chats.take(maxChats)) {
        if (id is int) settings.chats.add(id);
      }
    }
    return settings;
  }
}

const int maxBridgeTextChars = 4000;

/// The event relayed to other devices for a live message in a relayed chat,
/// or null when it is not to be relayed.
Map<String, Object?>? bridgeEventFor({
  required TgMessage message,
  required TgChat chat,
  required String chatTitle,
  required String from,
  required TelegramBridgeSettings settings,
}) {
  if (!settings.relays(chat) ||
      !chat.access(message).bridge ||
      chat.id == 0 ||
      message.id <= 0) {
    return null;
  }
  final content = message.content;
  // A poll belongs to the Telegram dialog. In particular, never turn a
  // Telegram answer or its results into a synchronized Conest poll.
  var text = content.kind == TgContentKind.poll ? '[poll]' : content.text;
  if (text.isEmpty) {
    // Files and other content are not relayed: a note says so.
    text = switch (content.kind) {
      TgContentKind.text => '',
      _ => '[${content.kind.name}]',
    };
  }
  if (text.isEmpty) return null;
  if (text.length > maxBridgeTextChars) {
    text = text.substring(0, maxBridgeTextChars);
  }
  return {
    'type': 'tgx',
    'chat': '${chat.id}',
    'id': '${message.id}',
    'title': chatTitle.length > maxTelegramNameChars
        ? chatTitle.substring(0, maxTelegramNameChars)
        : chatTitle,
    'saved': chat.kind == TgChatKind.saved,
    'from': from.length > 100 ? from.substring(0, 100) : from,
    'out': message.outgoing,
    'text': text,
    'at': message.date.toUtc().toIso8601String(),
  };
}

/// A relayed message on a device that has no Telegram access of its own.
class BridgedMessage {
  const BridgedMessage({
    required this.id,
    required this.from,
    required this.text,
    required this.at,
    required this.outgoing,
  });

  final String id;
  final String from;
  final String text;
  final DateTime at;
  final bool outgoing;

  // Telegram timestamps have second precision. The message id breaks
  // ties deterministically even across deliveries from multiple devices.
  static int _compare(BridgedMessage a, BridgedMessage b) {
    final time = a.at.compareTo(b.at);
    if (time != 0) return time;
    final length = a.id.length.compareTo(b.id.length);
    return length == 0 ? a.id.compareTo(b.id) : length;
  }
}

class BridgedChat {
  BridgedChat({
    required this.id,
    required this.title,
    this.saved = false,
    List<BridgedMessage>? messages,
    int unread = 0,
  }) : messages = messages ?? [] {
    this.unread = unread;
  }

  final String id;
  String title;
  bool saved;
  final List<BridgedMessage> messages;
  final _unread = <String>{};
  bool _outOfOrder = false;
  int get unread => _unread.length;

  // Legacy saves contain the count alone. Only retained incoming rows
  // can be unread. A local read clears all of them at once.
  set unread(int count) {
    _unread.clear();
    _outOfOrder = false;
    if (count <= 0) return;
    for (final row in messages.reversed) {
      if (!row.outgoing) _unread.add(row.id);
      if (_unread.length == count) break;
    }
  }

  bool _insert(BridgedMessage row) {
    final full = messages.length >= TelegramBridgeInbox.maxMessagesPerChat;
    if (full && BridgedMessage._compare(row, messages.first) <= 0) return false;
    if (messages.any((m) => m.id == row.id)) return false;
    var low = 0;
    var high = messages.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (BridgedMessage._compare(messages[mid], row) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (!row.outgoing) {
      _unread.add(row.id);
      if (low < messages.length) _outOfOrder = true;
    }
    messages.insert(low, row);
    if (full) _unread.remove(messages.removeAt(0).id);
    return true;
  }
}

/// Messages relayed from the account's other devices, kept bounded and
/// read-only: this device cannot answer through Telegram (it has no
/// session), and nothing it holds can be used to sign in.
class TelegramBridgeInbox {
  TelegramBridgeInbox({Map<String, BridgedChat>? chats}) : chats = chats ?? {};

  static const int maxChats = 100;
  static const int maxMessagesPerChat = 200;

  final Map<String, BridgedChat> chats;

  static final _chatKey = RegExp(r'^-?\d{1,20}$');
  static final _messageKey = RegExp(r'^\d{1,20}$');

  /// Takes a `tgx` [event]; true if it changed anything.
  bool accept(Map<String, dynamic> event) => acceptBatch([event]);

  /// Apply the bounded envelope in original order within each chat. A
  /// newly admitted chat reserves its slot in arrival order across chats.
  bool acceptBatch(Iterable<Object?> items) {
    final groups = <BridgedChat, List<_BridgeDelivery>>{};
    for (final item in items.take(TelegramBridgeBatcher.maxReceivedItems)) {
      if (item is! Map<String, dynamic>) continue;
      final chatId = item['chat'];
      final id = item['id'];
      final text = item['text'];
      final raw = item['at'];
      if (chatId is! String ||
          !_chatKey.hasMatch(chatId) ||
          id is! String ||
          !_messageKey.hasMatch(id) ||
          text is! String ||
          text.isEmpty ||
          text.length > maxBridgeTextChars ||
          raw is! String) {
        continue;
      }
      final at = DateTime.tryParse(raw);
      if (at == null) continue;
      var chat = chats[chatId];
      if (chat == null) {
        if (chats.length >= maxChats) continue;
        chat = chats[chatId] = BridgedChat(id: chatId, title: '');
      }
      final now = DateTime.now().toUtc();
      (groups[chat] ??= []).add((
        message: BridgedMessage(
          id: id,
          from: tdText(item['from'], 100),
          text: text,
          at: at.isAfter(now) ? now : at.toUtc(),
          outgoing: item['out'] == true,
        ),
        title: tdText(item['title'], maxTelegramNameChars),
        saved: item['saved'] == true,
      ));
    }
    var changed = false;
    for (final entry in groups.entries) {
      final chat = entry.key;
      final native = TelegramBridgePolicy._merge(chat, entry.value);
      if (native != null) {
        changed |= native;
        continue;
      }
      for (final item in entry.value) {
        if (!chat._insert(item.message)) continue;
        changed = true;
        if (chat.messages.last.id == item.message.id) {
          if (item.title.isNotEmpty) chat.title = item.title;
          chat.saved = item.saved;
        }
      }
    }
    return changed;
  }

  Map<String, Object?> toJson() => {
    'chats': [
      for (final chat in chats.values)
        {
          'id': chat.id,
          'title': chat.title,
          'saved': chat.saved,
          'unread': chat.unread,
          if (chat._outOfOrder && chat.unread > 0)
            'unreadIds': chat._unread.toList(),
          'messages': [
            for (final m in chat.messages)
              {
                'id': m.id,
                'from': m.from,
                'text': m.text,
                'at': m.at.toIso8601String(),
                'out': m.outgoing,
              },
          ],
        },
    ],
  };

  static TelegramBridgeInbox fromJson(Object? json) {
    final inbox = TelegramBridgeInbox();
    if (json is! Map || json['chats'] is! List) return inbox;
    for (final raw in (json['chats'] as List).take(maxChats)) {
      if (raw is! Map || raw['id'] is! String || raw['messages'] is! List) {
        continue;
      }
      final chat = BridgedChat(
        id: raw['id'] as String,
        title: tdText(raw['title'], maxTelegramNameChars),
        saved: raw['saved'] == true,
      );
      for (final m in (raw['messages'] as List).take(maxMessagesPerChat)) {
        if (m is! Map || m['id'] is! String || m['text'] is! String) continue;
        final at = DateTime.tryParse('${m['at']}');
        if (at == null) continue;
        chat.messages.add(
          BridgedMessage(
            id: m['id'] as String,
            from: tdText(m['from'], 100),
            text: tdText(m['text'], maxBridgeTextChars),
            at: at.toUtc(),
            outgoing: m['out'] == true,
          ),
        );
      }
      final unreadIds = raw['unreadIds'];
      final pending = unreadIds is List
          ? unreadIds.take(maxMessagesPerChat).toSet()
          : null;
      final count = raw['unread'];
      final legacy = count is int && count > 0 ? count : 0;
      final merged = TelegramBridgePolicy._merge(
        chat,
        const [],
        restoredIds: pending,
        legacyUnread: pending == null ? legacy : null,
      );
      if (merged == null) {
        final ids = <String>{};
        chat.messages.removeWhere((m) => !ids.add(m.id));
        chat.messages.sort(BridgedMessage._compare);
        if (pending != null) {
          chat._outOfOrder = true;
          for (final row in chat.messages) {
            if (!row.outgoing && pending.contains(row.id)) {
              chat._unread.add(row.id);
            }
          }
        } else {
          chat.unread = legacy;
        }
      }
      inbox.chats[chat.id] = chat;
    }
    return inbox;
  }
}

/// Gathers relayed messages and sends them to the other devices in batches:
/// one sync envelope for a burst, not one per message. A batch is sent
/// after [delay], or at once when it reaches [maxItems] or [maxChars].
///
/// Waiting messages live only in memory: if the app is killed within
/// [delay] (4 s) of a message, that message is not relayed. The bridge is a
/// convenience copy, not a sync of history.
class TelegramBridgeBatcher {
  TelegramBridgeBatcher({
    required this.send,
    this.delay = const Duration(seconds: 4),
    this.maxItems = 20,
    this.maxChars = 32 * 1024,
    Timer Function(Duration, void Function())? timer,
  }) : _timer = timer ?? Timer.new;

  /// Takes one `tgx` event with an `items` list.
  final void Function(Map<String, Object?> batch) send;
  final Duration delay;
  final int maxItems;
  final int maxChars;

  /// Most items taken from one received batch.
  static const int maxReceivedItems = 50;
  final Timer Function(Duration, void Function()) _timer;

  final _items =
      Queue<({Map<String, Object?> event, bool Function() allowed})>();
  int _chars = 0;
  Timer? _scheduled;

  int get pending => _items.length;

  /// Withdraw an edited or permanently deleted row before handoff.
  void withdraw(int chatId, int messageId) =>
      _withdraw('$chatId', '$messageId');
  void withdrawChat(int chatId) => _withdraw('$chatId', null);

  void _withdraw(String chat, String? id) {
    if (_items.isEmpty) return;
    _items.removeWhere((item) {
      final event = item.event;
      if (event['chat'] != chat || (id != null && event['id'] != id)) {
        return false;
      }
      _chars -= (event['text'] as String? ?? '').length + 300;
      return true;
    });
    if (_items.isEmpty) {
      _scheduled?.cancel();
      _scheduled = null;
    }
  }

  void add(
    Map<String, Object?> event, {
    TelegramBridgeSettings? settings,
    bool Function()? ownerCurrent,
  }) {
    final choice = settings?._pendingChoice(event);
    if (settings != null && choice == null) return;
    final size = (event['text'] as String? ?? '').length + 300;
    // The production event has scalar fields. Freeze the selected chat,
    // message and text with the grant until the next handoff.
    _items.add((
      event: settings == null ? event : Map.unmodifiable(event),
      allowed: () => (ownerCurrent?.call() ?? true) && (choice?.call() ?? true),
    ));
    _chars += size;
    if (_items.length >= maxItems || _chars >= maxChars) {
      flush();
    } else {
      _scheduled ??= _timer(delay, flush);
    }
  }

  void flush() {
    _scheduled?.cancel();
    _scheduled = null;
    while (_items.isNotEmpty) {
      final batch = <Map<String, Object?>>[];
      var chars = 0;
      var taken = 0;
      while (_items.isNotEmpty &&
          taken < maxItems &&
          (taken == 0 ||
              chars + _items.first.event.toString().length < maxChars)) {
        final item = _items.removeFirst();
        // Keep the original batch boundaries and ordering even on opt-out.
        taken++;
        chars += item.event.toString().length;
        if (item.allowed()) batch.add(item.event);
      }
      if (batch.isNotEmpty) send({'type': 'tgx', 'items': batch});
    }
    _chars = 0;
  }

  void dispose() {
    _scheduled?.cancel();
    _scheduled = null;
    _items.clear();
    _chars = 0;
  }
}
