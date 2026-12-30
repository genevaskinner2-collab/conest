import 'dart:async';

import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

TgChat chat(int id, {String type = 'private'}) => TgChat.parse({
  'id': id,
  'title': 'T$id',
  'type': type == 'saved'
      ? {'@type': 'chatTypePrivate', 'user_id': 1}
      : {'@type': 'chatTypePrivate', 'user_id': 2},
}, selfUserId: 1)!;

TgMessage message(int id, int chatId, {String text = 'hi', bool out = false}) =>
    TgMessage.parse(
      FakeTdEngine.message(id: id, chatId: chatId, text: text, outgoing: out),
    )!;

void main() {
  batcherTests();
  test('only chosen chats and Saved Messages are relayed', () {
    final settings = TelegramBridgeSettings(chats: {10});
    Map<String, Object?>? event(TgChat c, TgMessage m) => bridgeEventFor(
      message: m,
      chat: c,
      chatTitle: c.title,
      from: 'Bob',
      settings: settings,
    );
    expect(event(chat(10), message(1, 10)), isNotNull);
    expect(event(chat(11), message(1, 11)), isNull);
    expect(event(chat(1, type: 'saved'), message(1, 1)), isNull);
    settings.savedMessages = true;
    expect(event(chat(1, type: 'saved'), message(1, 1)), isNotNull);
  });

  test('the event carries text and names, nothing secret or large', () {
    final settings = TelegramBridgeSettings(chats: {10});
    final e = bridgeEventFor(
      message: message(5, 10, text: 'a' * 9000),
      chat: chat(10),
      chatTitle: 'Chat',
      from: 'Bob',
      settings: settings,
    )!;
    expect(e.keys.toSet(), {
      'type',
      'chat',
      'id',
      'title',
      'saved',
      'from',
      'out',
      'text',
      'at',
    });
    expect((e['text'] as String).length, maxBridgeTextChars);
    // A file is announced, not sent.
    final file = TgMessage.parse(
      FakeTdEngine.message(
        id: 6,
        chatId: 10,
        content: {
          '@type': 'messageDocument',
          'document': {
            'file_name': 'secret.pdf',
            'document': {
              'id': 1,
              'size': 5,
              'local': {'path': '/x/secret.pdf'},
            },
          },
        },
      ),
    )!;
    final f = bridgeEventFor(
      message: file,
      chat: chat(10),
      chatTitle: 'Chat',
      from: 'Bob',
      settings: settings,
    )!;
    expect(f['text'], '[document]');
    expect(f.toString(), isNot(contains('/x/secret.pdf')));
    // A deleted message is not relayed.
    final deleted = message(7, 10).copyWith(content: TgContent.deleted);
    expect(
      bridgeEventFor(
        message: deleted,
        chat: chat(10),
        chatTitle: 'Chat',
        from: 'Bob',
        settings: settings,
      ),
      isNull,
    );
  });

  test('M30 Telegram text limits keep complete UTF-16 characters', () {
    expect(tdText('x🪶y', 2), 'x');
    expect(tdText('x🪶y', 3), 'x🪶');
    expect(tdText('🪶', 1), isEmpty);
    expect(tdText('🪶', 2), '🪶');
    expect(tdText('🪶', 0), isEmpty);
    expect(tdText('abc', 2), 'ab');
    expect(tdText(null, 2), isEmpty);
  });

  test('M30 a linked Telegram device reads intact clipped names and text', () {
    final title = 't' * (maxTelegramNameChars - 1);
    final text = 'm' * (maxBridgeTextChars - 1);
    final sender = 's' * 99;
    final envelope = bridgeEventFor(
      message: message(5, 10, text: '$text🪶'),
      chat: chat(10),
      chatTitle: '$title🪶',
      from: '$sender🪶',
      settings: TelegramBridgeSettings(chats: {10}),
    )!;
    final inbox = TelegramBridgeInbox();
    expect(inbox.accept(envelope), isTrue);
    final received = inbox.chats['10']!;
    expect(received.title, title);
    expect(received.messages.single.from, sender);
    expect(received.messages.single.text, text);
  });

  test('M30 a spoiler crossing a Telegram text limit stays hidden', () {
    final prefix = 'm' * (maxTelegramTextChars - 1);
    final content = TgContent.parse({
      '@type': 'messageText',
      'text': {
        'text': '$prefix🪶',
        'entities': [
          {
            'offset': prefix.length,
            'length': 2,
            'type': {'@type': 'textEntityTypeSpoiler'},
          },
        ],
      },
    });
    expect(content.text, '•••');
    final original = content.spoilers!.original;
    expect(original.length, prefix.length);
    expect(original, prefix);
  });

  test('the inbox takes valid events once and stays bounded', () {
    final inbox = TelegramBridgeInbox();
    Map<String, dynamic> event(String chat, String id, {String text = 'x'}) => {
      'type': 'tgx',
      'chat': chat,
      'id': id,
      'title': 'T',
      'from': 'B',
      'out': false,
      'text': text,
      'at': DateTime.now().toUtc().toIso8601String(),
    };
    expect(inbox.accept(event('10', '1')), isTrue);
    expect(inbox.accept(event('10', '1')), isFalse);
    expect(inbox.chats['10']!.unread, 1);
    expect(inbox.accept(event('abc', '2')), isFalse);
    expect(inbox.accept(event('10', 'x')), isFalse);
    expect(inbox.accept(event('10', '3', text: '')), isFalse);
    expect(
      inbox.accept(event('10', '4', text: 'a' * (maxBridgeTextChars + 1))),
      isFalse,
    );
    for (var i = 0; i < TelegramBridgeInbox.maxMessagesPerChat + 20; i++) {
      inbox.accept(event('10', '${100 + i}'));
    }
    expect(
      inbox.chats['10']!.messages.length,
      TelegramBridgeInbox.maxMessagesPerChat,
    );
    for (var c = 0; c < TelegramBridgeInbox.maxChats + 10; c++) {
      inbox.accept(event('${1000 + c}', '1'));
    }
    expect(inbox.chats.length, TelegramBridgeInbox.maxChats);
    // A time from the future is pulled back to now.
    final future = event('9', '1')
      ..['at'] = DateTime.now()
          .toUtc()
          .add(const Duration(days: 30))
          .toIso8601String();
    final fresh = TelegramBridgeInbox()..accept(future);
    expect(
      fresh.chats['9']!.messages.single.at.isAfter(
        DateTime.now().toUtc().add(const Duration(minutes: 1)),
      ),
      isFalse,
    );
  });

  test('settings and inbox survive saving', () {
    final settings = TelegramBridgeSettings(savedMessages: true, chats: {5, 6});
    final loaded = TelegramBridgeSettings.fromJson(settings.toJson());
    expect(loaded.savedMessages, isTrue);
    expect(loaded.chats, {5, 6});
    for (var i = 0; i < TelegramBridgeSettings.maxChats; i++) {
      expect(
        settings.setChat(100 + i, true),
        i < TelegramBridgeSettings.maxChats - 2,
      );
    }
    final inbox = TelegramBridgeInbox();
    inbox.accept({
      'chat': '10',
      'id': '1',
      'text': 'kept',
      'at': DateTime.now().toUtc().toIso8601String(),
      'saved': true,
    });
    final again = TelegramBridgeInbox.fromJson(inbox.toJson());
    expect(again.chats['10']!.messages.single.text, 'kept');
    expect(again.chats['10']!.saved, isTrue);
  });
}

class _FakeTimer implements Timer {
  _FakeTimer(this.callback);
  final void Function() callback;
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => 0;
}

void batcherTests() {
  group('the batcher', () {
    late List<Map<String, Object?>> sent;
    late List<_FakeTimer> timers;
    TelegramBridgeBatcher make({int maxItems = 20}) => TelegramBridgeBatcher(
      send: sent.add,
      maxItems: maxItems,
      timer: (_, callback) {
        final timer = _FakeTimer(callback);
        timers.add(timer);
        return timer;
      },
    );

    Map<String, Object?> event(int i, {int size = 5}) => {
      'type': 'tgx',
      'chat': '10',
      'id': '$i',
      'text': 'x' * size,
    };

    setUp(() {
      sent = [];
      timers = [];
    });

    test('a burst becomes one envelope, sent when the timer fires', () {
      final batcher = make();
      for (var i = 0; i < 5; i++) {
        batcher.add(event(i));
      }
      expect(sent, isEmpty);
      expect(timers, hasLength(1));
      timers.single.callback();
      expect(sent, hasLength(1));
      expect((sent.single['items'] as List).length, 5);
      expect(sent.single['type'], 'tgx');
      expect(batcher.pending, 0);
    });

    test('timer checks the original grant and frozen event at handoff', () {
      final settings = TelegramBridgeSettings(chats: {10, 11});
      final batcher = make();
      batcher.add(event(1), settings: settings);
      final chosen = {...event(2), 'chat': '11'};
      batcher.add(chosen, settings: settings);
      chosen['chat'] = '10';
      settings.setChat(10, false);
      settings.setChat(10, true);
      settings.setChat(11, true);
      batcher.add(event(3), settings: settings);
      expect(timers.length, 1);
      expect(batcher.pending, 3);
      timers.single.callback();
      expect(batcher.pending, 0);
      expect(sent.single['items'], [
        {...event(2), 'chat': '11'},
        event(3),
      ]);
      expect(settings.toJson(), {
        'saved': false,
        'chats': [11, 10],
      });
    });

    test('repeated opt-outs free all grant slots', () {
      final settings = TelegramBridgeSettings();
      final batcher = make();
      for (var i = 1; i < TelegramBridgeSettings.maxChats * 2; i++) {
        expect(settings.setChat(i, true), isTrue);
        batcher.add({...event(i), 'chat': '$i'}, settings: settings);
        settings.setChat(i, false);
        batcher.flush();
      }
      expect(sent, isEmpty);
      expect(settings.setChat(10, true), isTrue);
      batcher.add(event(1), settings: settings);
      batcher.flush();
      expect(sent.single['items'], [event(1)]);
    });

    test('a full batch goes at once, in bounded pieces', () {
      final batcher = make(maxItems: 3);
      for (var i = 0; i < 7; i++) {
        batcher.add(event(i));
      }
      expect(sent.length, 2);
      expect((sent.first['items'] as List).length, 3);
      batcher.flush();
      expect(sent.length, 3);
      expect(sent.every((b) => (b['items'] as List).length <= 3), isTrue);
    });

    test('big texts flush early', () {
      final batcher = make();
      batcher.add(event(1, size: 40 * 1024));
      expect(sent, hasLength(1));
    });

    test('dispose drops what is waiting', () {
      final batcher = make();
      batcher.add(event(1));
      batcher.dispose();
      expect(timers.single.cancelled, isTrue);
      expect(batcher.pending, 0);
    });
  });
}
