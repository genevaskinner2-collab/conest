import 'dart:async';
import 'dart:collection';
import 'dart:convert';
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

  // Zero denotes Saved Messages. TDLib never assigns zero as a chat ID.
  int? _destination(Map<String, Object?> event, [Map<int, TgChat>? known]) {
    final id = tdDecimalInt(event['chat']);
    if (id == null || id == 0 || id <= -(1 << 53) || id >= 1 << 53) {
      return null;
    }
    final chat = known?[id];
    final saved = event['saved'] == true;
    if (chat != null &&
        (!chat.supportsExport || (chat.kind == TgChatKind.saved) != saved)) {
      return null;
    }
    if (saved) return savedMessages ? 0 : null;
    if (event.containsKey('saved') && event['saved'] != false) return null;
    return chats.contains(id) ? id : null;
  }

  bool Function()? _pendingChoice(int? id) {
    if (id == null) return null;
    if (id == 0) {
      final choice = _savedChoice ??= Object();
      return () => identical(choice, _savedChoice);
    }
    if (_choices.length >= maxChats && !_choices.containsKey(id)) return null;
    final choice = _choices[id] ??= Object();
    return () => identical(choice, _choices[id]) && chats.contains(id);
  }

  /// Older controls carried one bare row. New batches are indivisible and
  /// every destination needs a grant, including the last row in a batch.
  bool _delivery(
    Map<String, Object?> event, {
    Map<int, bool Function()>? capture,
    Map<int, TgChat>? known,
  }) {
    bool allowed(Object? row) {
      if (row is! Map<String, Object?> ||
          row.containsKey('items') ||
          row.containsKey('type') && row['type'] != 'tgx') {
        return false;
      }
      final id = _destination(row, known);
      if (id == null) return false;
      if (capture != null && !capture.containsKey(id)) {
        final grant = _pendingChoice(id);
        if (grant == null) return false;
        capture[id] = grant;
      }
      return true;
    }

    if (event['type'] != 'tgx') return false;
    if (!event.containsKey('items')) return allowed(event);
    final items = event['items'];
    return items is List &&
        items.isNotEmpty &&
        items.length <= TelegramBridgeBatcher.maxReceivedItems &&
        items.every(allowed);
  }

  bool allowsDelivery(Map<String, Object?> event, {Map<int, TgChat>? known}) =>
      _delivery(event, known: known);

  /// Capture only the affected choices while the envelope is being prepared.
  /// Turning one off and on cannot revive work from its previous grant.
  bool Function() guardDelivery(Map<String, Object?> event) {
    final choices = <int, bool Function()>{};
    final valid = _delivery(event, capture: choices);
    return () => valid && choices.values.every((current) => current());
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
  return {
    'type': 'tgx',
    'chat': '${chat.id}',
    'id': '${message.id}',
    'title': tdText(chatTitle, maxTelegramNameChars),
    'saved': chat.kind == TgChatKind.saved,
    'from': tdText(from, 100),
    'out': message.outgoing,
    'text': tdText(text, maxBridgeTextChars),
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

typedef _BridgeItem = ({
  Map<String, Object?> event,
  bool Function() allowed,
  int bytes,
});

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
  }) : _timer = timer ?? Timer.new {
    if (maxItems <= 0) throw RangeError.value(maxItems, 'maxItems');
    if (maxChars <= 0) throw RangeError.value(maxChars, 'maxChars');
  }

  /// Takes one `tgx` event with an `items` list.
  final void Function(Map<String, Object?> batch) send;
  final Duration delay;
  final int maxItems;

  /// Retain the original option name, counting the encoded UTF-8 bytes
  /// including the envelope and JSON escapes, not just displayed text.
  final int maxChars;

  /// Most items taken from one received batch.
  static const int maxReceivedItems = 50;
  final Timer Function(Duration, void Function()) _timer;

  static final _encoder = JsonUtf8Encoder();

  // Measure the exact string escaping used by Dart's JSON encoder without
  // allocating a second copy of every relayed message. A lone UTF-16
  // surrogate in malformed input is a six-byte JSON escape.
  static int _stringBytes(String value) {
    var bytes = value.length + 2;
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 32 && unit < 128) {
        if (unit == 34 || unit == 92) bytes++;
      } else if (unit < 32) {
        bytes += switch (unit) {
          8 || 9 || 10 || 12 || 13 => 1,
          _ => 5,
        };
      } else if (unit < 0x800) {
        bytes++;
      } else if (unit < 0xd800 || unit > 0xdfff) {
        bytes += 2;
      } else if (unit < 0xdc00 &&
          i + 1 < value.length &&
          value.codeUnitAt(i + 1) & 0xfc00 == 0xdc00) {
        bytes += 2;
        i++;
      } else {
        bytes += 5;
      }
    }
    return bytes;
  }

  static int _eventBytes(Map<String, Object?> event) {
    // Two braces, one colon per entry and commas between entries.
    var bytes = event.isEmpty ? 2 : 1;
    for (final entry in event.entries) {
      bytes += _stringBytes(entry.key) + 2;
      bytes += switch (entry.value) {
        String text => _stringBytes(text),
        true => 4,
        false => 5,
        final value => _encoder.convert(value).length,
      };
    }
    return bytes;
  }

  final _items = Queue<_BridgeItem>();
  int _bytes = 0;
  int _revision = 0;
  bool _flushing = false;
  Timer? _scheduled;

  int get pending => _items.length;
  int get _limit => maxItems.clamp(1, maxReceivedItems);
  bool get _due =>
      pending >= _limit ||
      _bytes + TelegramBridgePolicy._shell + pending - 1 >= maxChars;

  void _schedule() {
    if (_items.isEmpty || _scheduled != null || _flushing) return;
    late final Timer timer;
    timer = _timer(_due ? Duration.zero : delay, () {
      if (identical(timer, _scheduled)) flush();
    });
    _scheduled = timer;
  }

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
      _bytes -= item.bytes;
      _revision++;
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
    final choice = settings?._pendingChoice(settings._destination(event));
    if (settings != null && choice == null) return;
    // The wire fields are scalars. Measure the same immutable event that
    // will be handed off, once, even if a later withdrawal splits the burst.
    final frozen = Map<String, Object?>.unmodifiable(event);
    final size = _eventBytes(frozen);
    _items.add((
      event: frozen,
      allowed: () => (ownerCurrent?.call() ?? true) && (choice?.call() ?? true),
      bytes: size,
    ));
    _bytes += size;
    _revision++;
    if (_due) {
      flush();
    } else {
      _schedule();
    }
  }

  void flush() {
    if (_flushing || _items.isEmpty) return;
    _scheduled?.cancel();
    _scheduled = null;
    _flushing = true;
    try {
      final revision = _revision;
      final ends = TelegramBridgePolicy._batches(_items, _limit, maxChars);
      var count = 0;
      for (var mask = ends; mask != 0; mask >>= 1) {
        count++;
        if (mask.isEven) continue;
        final batch = <Map<String, Object?>>[];
        for (final item in _items.take(count)) {
          if (item.allowed()) batch.add(item.event);
          if (revision != _revision) return;
        }
        for (var i = 0; i < count; i++) {
          _bytes -= _items.removeFirst().bytes;
        }
        if (batch.isNotEmpty) send({'type': 'tgx', 'items': batch});
        // A synchronous handoff can revoke, replace or append work. Never
        // apply an old plan to that queue or recursively drain a new burst.
        if (revision != _revision) break;
        count = 0;
      }
    } finally {
      _flushing = false;
      _schedule();
    }
  }

  void dispose() {
    _scheduled?.cancel();
    _scheduled = null;
    _items.clear();
    _bytes = 0;
    _revision++;
  }
}
