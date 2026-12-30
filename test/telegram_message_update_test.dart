import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_message_update.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

void main() {
  setUpAll(() {
    final mode =
        Platform.environment['CONEST_TELEGRAM_MESSAGE_UPDATE_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramMessageUpdate.native, mode == '1');
  });

  late TelegramClient client;
  late FakeTdEngine engine;
  late List<(int, int)> relayed;
  Future<void> drain() => Future<void>.delayed(Duration.zero);

  Map<String, dynamic> row(
    int id, {
    int chat = 10,
    String text = 'message',
    bool outgoing = true,
    bool pending = false,
  }) => {
    ...FakeTdEngine.message(
      id: id,
      chatId: chat,
      sender: outgoing ? 1 : 2,
      outgoing: outgoing,
      text: text,
    ),
    if (pending) 'sending_state': {'@type': 'messageSendingStatePending'},
  };

  void update(
    Map<String, dynamic> message, {
    Object old = 900,
    Object? chat,
    bool failed = false,
  }) => engine.emit({
    '@type': failed ? 'updateMessageSendFailed' : 'updateMessageSendSucceeded',
    'old_message_id': old,
    'chat_id': ?chat,
    'message': message,
  });

  void add(Map<String, dynamic> message) =>
      engine.emit({'@type': 'updateNewMessage', 'message': message});

  setUp(() async {
    engine = FakeTdEngine(loggedIn: true)
      ..addChat(10, 'Main')
      ..addChat(11, 'Other');
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: 'db',
      filesDirectory: 'files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
    relayed = [];
    client.onLiveMessage = (message, chat) =>
        relayed.add((chat.id, message.id));
    await client.start();
    await drain();
    expect(client.bridgeLogin, isNotNull);
  });

  test(
    'M30 same-ID completions publish once and scheduled sends stay separate',
    () async {
      add(row(900, pending: true));
      update(row(900));
      update(row(900));
      update({
        ...row(901),
        'scheduling_state': {'@type': 'messageSchedulingStateSendWhenOnline'},
      }, old: 902);
      await drain();
      expect(client.messagesOf(10).single.sendState, TgSendState.sent);
      expect(client.chats[10]!.lastMessage?.id, 900);
      expect(relayed, [(10, 900)]);
    },
  );

  test('M30 send confirmations cannot cross a new login challenge', () async {
    add(row(900, pending: true));
    await drain();
    final chat = client.chats[10]!;
    final pending = chat.lastMessage;
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateWaitCode'},
    });
    update(row(123));
    await drain();
    expect(chat.lastMessage, same(pending));
    expect(relayed, isEmpty);
    expect(client.bridgeLogin, isNull);
  });

  test(
    'M30 live messages cannot alias another chat or a pending send',
    () async {
      add(row(21, pending: true));
      await drain();
      final pending = client.visibleMessage(10, 21)!;
      for (final item in [
        {...row(22), 'chat_id': '010'},
        {...row(23), 'id': '0x15'},
        {...row(24), '@type': 'chat'},
        {...row(25), 'is_outgoing': 'false'},
        {...row(26), 'sending_state': false},
        {...row(27), 'scheduling_state': false},
        {...row(28), 'content': null},
        {
          ...row(29),
          'sending_state': {'@type': 'unknown'},
        },
        row(1 << 53),
        row(0),
      ]) {
        add(item);
      }
      await drain();
      expect(relayed, isEmpty);
      expect(client.messagesOf(10), [pending]);
      expect(client.chats[10]!.lastMessage, same(pending));
      add({...row(30, outgoing: false), 'id': '30', 'chat_id': '10'});
      await drain();
      expect(relayed, [(10, 30)]);
    },
  );

  test(
    'M30 a live row received during a login challenge stays retired',
    () async {
      add(row(1));
      await drain();
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitCode'},
      });
      add(row(2));
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await drain();
      expect(client.bridgeLogin, isNotNull);
      expect(client.messagesOf(10).map((m) => m.id), [1]);
      expect(client.chats[10]!.lastMessage?.id, 1);
      expect(relayed, [(10, 1)]);
    },
  );

  test(
    'M30 live chat aliases cannot replace the selected Telegram target',
    () async {
      final current = client.chats[10]!;
      engine.emit({
        '@type': 'updateNewChat',
        'chat': {...engine.chats[10]!, 'id': '010', 'title': 'Alias'},
      });
      for (final type in ['updateChatTitle', 'updateChatReadInbox']) {
        engine.emit({
          '@type': type,
          'chat_id': '0xa',
          'title': 'Alias',
          'unread_count': 11,
        });
      }
      await drain();
      expect(client.chats[10], same(current));
      expect(current.title, 'Main');
      expect(current.unread, 0);
      add(row(23, outgoing: false));
      await drain();
      expect(relayed, [(10, 23)]);
    },
  );

  test('M30 a chat snapshot cannot install another dialog preview', () {
    final snapshot = engine.addChat(12, 'Target', messages: [row(3, chat: 11)]);
    final chat = TgChat.parse(snapshot, selfUserId: 1)!;
    expect(chat.lastMessage, isNull);
    snapshot['last_message'] = row(3, chat: 12);
    expect(TgChat.parse(snapshot, selfUserId: 1)!.lastMessage?.id, 3);
  });

  test(
    'M30 bad preview updates keep the live row and explicit clear works',
    () async {
      add(row(21));
      await drain();
      final chat = client.chats[10]!;
      final original = chat.lastMessage;
      void preview(Object? message) => engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': message,
      });
      for (final item in [
        row(22, chat: 11),
        {...row(22), 'chat_id': '010'},
        {...row(22), 'id': '0x16'},
        row(1 << 53),
        {...row(22), '@type': 'chat'},
      ]) {
        preview(item);
        await drain();
        expect(chat.lastMessage, same(original));
      }
      preview(null);
      await drain();
      expect(chat.lastMessage, isNull);
    },
  );

  for (final failed in [false, true]) {
    test(
      'M30 a crossed send update cannot consume a local row, failed=$failed',
      () async {
        add(row(900, pending: true));
        await drain();
        final original = client.visibleMessage(10, 900)!;
        update(row(123, chat: 11), chat: 10, failed: failed);
        update(row(123), chat: 11, failed: failed);
        update(row(123, outgoing: false), failed: failed);
        update(row(123), old: '0900', failed: failed);
        update({...row(123), '@type': 'chat'}, failed: failed);
        update({
          ...row(123),
          'sending_state': {'@type': 'unknown'},
        }, failed: failed);
        update(row(1 << 53), failed: failed);
        await drain();
        expect(client.visibleMessage(10, 900), same(original));
        expect(client.chats[10]!.lastMessage, same(original));
        expect(client.messagesOf(10), hasLength(1));
        expect(client.messagesOf(11), isEmpty);
        expect(relayed, isEmpty);
      },
    );
  }

  test(
    'M30 delayed send success preserves a newer edit and relays once',
    () async {
      add(row(900, pending: true));
      update(row(123));
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 123,
        'new_content': row(123, text: 'new text')['content'],
      });
      await drain();
      final edited = client.visibleMessage(10, 123)!;
      expect(edited.content.text, 'new text');
      update(row(123));
      await drain();
      expect(client.visibleMessage(10, 123), same(edited));
      expect(client.chats[10]!.lastMessage, same(edited));
      expect(relayed, [(10, 123)]);
    },
  );

  test('M30 unrelated final IDs never replace an incoming message', () async {
    add(row(123, outgoing: false));
    add(row(900, pending: true));
    await drain();
    final received = client.visibleMessage(10, 123)!;
    update(row(123));
    update(row(123), old: 123, failed: true);
    await drain();
    expect(client.visibleMessage(10, 123), same(received));
    expect(client.visibleMessage(10, 900)?.sendState, TgSendState.sending);
    expect(relayed, [(10, 123)]);
  });

  test(
    'M30 reissued sends keep the original incoming row and reject late failures',
    () async {
      add(row(123, outgoing: false));
      update(row(124), old: 123);
      await drain();
      final sent = client.visibleMessage(10, 124)!;
      update(row(124), old: 124, failed: true);
      await drain();
      expect(client.visibleMessage(10, 123)?.outgoing, isFalse);
      expect(client.visibleMessage(10, 124), same(sent));
      expect(sent.sendState, TgSendState.sent);
      expect(relayed, [(10, 123), (10, 124)]);
    },
  );

  test('M30 duplicate confirmation removes the temporary row once', () async {
    add(row(900, pending: true));
    add(row(123, text: 'already final'));
    update(row(123));
    await drain();
    expect(client.messagesOf(10).single.content.text, 'already final');
    expect(client.chats[10]!.lastMessage, same(client.visibleMessage(10, 123)));
    expect(relayed, [(10, 123)]);
  });

  test('M30 a matching failure only retires the pending send once', () async {
    add(row(900, pending: true));
    update(row(900), failed: true);
    await drain();
    final failed = client.visibleMessage(10, 900)!;
    expect(failed.sendState, TgSendState.failed);
    update(row(900), failed: true);
    await drain();
    expect(client.visibleMessage(10, 900), same(failed));
    expect(client.chats[10]!.lastMessage, same(failed));
    expect(relayed, isEmpty);
  });
}
