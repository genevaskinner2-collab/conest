import 'dart:async';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);

  int actor = 1;
  Completer<void>? hold;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final answer = await super.send(request, timeout: timeout);
    if (request['@type'] != 'getMe') return answer;
    final current = actor;
    await hold?.future;
    return {...answer, 'id': current};
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late List<(int, int)> relayed;

  Future<void> drain() => Future<void>.delayed(Duration.zero);

  Future<void> start(_Engine source) async {
    engine = source;
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: 'db',
      filesDirectory: 'files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
    relayed = [];
    client.onLiveMessage = (row, chat) => relayed.add((chat.id, row.id));
    await client.start();
    await drain();
  }

  setUp(() async {
    await start(_Engine()..addChat(10, 'Known'));
    expect(client.bridgeLogin, isNotNull);
    expect(client.chats.keys, [10]);
  });

  void add(int chat, int id, {int? file, bool pending = false}) {
    engine.emit({
      '@type': 'updateNewMessage',
      'message': {
        ...FakeTdEngine.message(
          chatId: chat,
          id: id,
          outgoing: pending,
          content: file == null
              ? null
              : {
                  '@type': 'messageDocument',
                  'document': {
                    'file_name': 'row.pdf',
                    'document': {'id': file, 'size': 100, 'local': {}},
                  },
                },
        ),
        if (pending) 'sending_state': {'@type': 'messageSendingStatePending'},
      },
    });
  }

  void success(int chat, int id) => engine.emit({
    '@type': 'updateMessageSendSucceeded',
    'old_message_id': 900,
    'message': FakeTdEngine.message(id: id, chatId: chat, outgoing: true),
  });

  void progress(int file) => engine.emit({
    '@type': 'updateFile',
    'file': {
      'id': file,
      'local': {'is_downloading_active': true, 'downloaded_size': 20},
    },
  });

  void publish(int chat, int newest) => engine.emit({
    '@type': 'updateNewChat',
    'chat': engine.addChat(
      chat,
      'Thread',
      messages: [FakeTdEngine.message(id: newest, chatId: chat)],
    ),
  });

  test(
    'M30 orphan FIFO preserves known rows, files and a failing outbox',
    () async {
      add(10, 1, file: 77);
      add(20, 1, file: 88);
      for (var chat = 21; chat <= 27; chat++) {
        add(chat, 1);
      }
      progress(77);
      progress(88);
      await drain();
      expect(client.cachedFileRowsForTesting(88), 1);
      final login = client.bridgeLogin!;
      final draft = client.saveDraft(login, 10, 'keep this')!;
      engine.failSends = true;
      expect(await client.sendText(10, draft.text, draft: draft), isTrue);
      expect(client.draftOf(10), isNull);

      // Updating an old window must not consume another FIFO entry.
      add(20, 2);
      success(28, 1);
      await drain();
      expect(client.messagesOf(20), isEmpty);
      for (var chat = 21; chat <= 28; chat++) {
        expect(client.messagesOf(chat).single.id, 1);
      }
      expect(client.cachedFileRowsForTesting(88), isNull);
      expect(client.cachedFileRowsForTesting(77), 1);
      expect(client.visibleMessage(10, 1)?.content.file?.downloadedBytes, 20);
      expect(client.messagesOf(10).last.sendState, TgSendState.failed);
      expect(client.draftOf(10), same(draft));
      expect(client.chats.keys, [10]);
      expect(relayed, [(10, 1)]);
    },
  );

  test(
    'M30 orphan rows promote in order without replaying or reading a gap',
    () async {
      final requests = engine.requests.length;
      for (var id = 55; id >= 1; id--) {
        add(20, id);
      }
      add(20, 900, pending: true);
      success(20, 56);
      await drain();
      final expected = List.generate(50, (i) => i + 7);
      expect(client.messagesOf(20).map((row) => row.id), expected);
      publish(20, 57);
      for (var chat = 21; chat <= 32; chat++) {
        add(chat, 1);
      }
      await drain();
      expect(client.messagesOf(20).map((row) => row.id), expected);
      expect(client.readTarget(20), isNull);
      await client.markRead(20);
      expect(engine.requests, hasLength(requests));
      expect(relayed, isEmpty);
      expect(await client.openChat(20), isTrue);
      expect(client.readTarget(20)?.id, 57);
      add(20, 58);
      await drain();
      expect(client.messagesOf(20), hasLength(52));
      expect(relayed, [(20, 58)]);
    },
  );

  test(
    'M30 late rows for an evicted chat cannot crowd out known history',
    () async {
      add(10, 1);
      await drain();
      for (var id = 101; id < 100 + maxTelegramChats; id++) {
        client.chats[id] = TgChat(
          id: id,
          title: 'Cached',
          kind: TgChatKind.private,
          orders: const {'main': 1000},
        );
      }
      publish(100, 1);
      add(101, 2);
      add(10, 3);
      await drain();
      expect(client.chats.containsKey(10), isFalse);
      expect(client.messagesOf(10).single.id, 3);
      for (var id = 20; id < 28; id++) {
        add(id, 4);
      }
      await drain();
      expect(client.chats, hasLength(maxTelegramChats));
      expect(client.messagesOf(10), isEmpty);
      expect(client.messagesOf(101).single.id, 2);
      expect(relayed, [(10, 1), (101, 2)]);
    },
  );

  void ready() => engine.emit({
    '@type': 'updateAuthorizationState',
    'authorization_state': {'@type': 'authorizationStateReady'},
  });

  test(
    'M30 an orphan success cannot become a relay during notification',
    () async {
      client.addListener(() {
        if (client.messagesOf(20).isNotEmpty) {
          client.chats[20] = TgChat(
            id: 20,
            title: 'Late',
            kind: TgChatKind.private,
          );
        }
      });
      success(20, 1);
      await drain();
      expect(client.chats.containsKey(20), isTrue);
      expect(relayed, isEmpty);
    },
  );

  test(
    'M30 a superseded first login cannot donate unconfirmed orphan rows',
    () async {
      final old = Completer<void>();
      await start(_Engine()..hold = old);
      expect(client.bridgeLogin, isNull);
      add(20, 1);
      publish(20, 1);
      add(21, 2);
      await drain();
      expect(client.chats.containsKey(20), isTrue);
      engine.actor = 2;
      // The next actor starts with an empty server list.
      engine.chats.clear();
      engine.history.clear();
      engine.hold = null;
      ready();
      await drain();
      old.complete();
      await drain();
      expect(client.selfUserId, 2);
      expect(client.chats.containsKey(20), isFalse);
      expect(client.messagesOf(20), isEmpty);
      expect(client.messagesOf(21), isEmpty);
      expect(relayed, isEmpty);
    },
  );

  test(
    'M30 pre-ready rows follow the confirmed actor and retire with it',
    () async {
      add(20, 1);
      publish(20, 1);
      await drain();
      final known = client.chats[20]!;
      engine.hold = Completer<void>();
      ready();
      await drain();
      expect(client.bridgeLogin, isNull);
      add(21, 2);
      success(22, 3);
      await drain();
      expect(client.messagesOf(21), isEmpty);
      engine.hold!.complete();
      await drain();
      expect(client.bridgeLogin, isNotNull);
      expect(client.chats[20], same(known));
      expect(client.messagesOf(20).single.id, 1);
      expect(client.messagesOf(21).single.id, 2);
      expect(client.messagesOf(22).single.id, 3);

      engine.actor = 2;
      ready();
      await drain();
      expect(client.selfUserId, 2);
      expect(client.messagesOf(20), isEmpty);
      expect(client.messagesOf(21), isEmpty);
      expect(client.messagesOf(22), isEmpty);
      add(20, 9);
      await drain();
      expect(client.messagesOf(20).single.id, 9);
      client.retireSession();
      add(20, 10);
      await drain();
      expect(client.messagesOf(20), isEmpty);
      expect(relayed, isEmpty);
    },
  );

  test('M30 getMe confirms an early Saved Messages snapshot once', () async {
    final held = Completer<void>();
    await start(_Engine()..hold = held);
    expect(client.bridgeLogin, isNull);
    // TDLib can deliver the snapshot before getMe and never send it again.
    final snapshot = engine.addChat(1, '', userId: 1, unread: 2);
    engine.chats.clear();
    engine.emit({'@type': 'updateNewChat', 'chat': snapshot});
    add(1, 21);
    await drain();
    expect(client.chatList(), isEmpty);
    expect(relayed, isEmpty);
    held.complete();
    await drain();
    final saved = client.chats[1]!;
    expect(saved.kind, TgChatKind.saved);
    expect(saved.title, 'Saved Messages');
    expect(saved.unread, 2);
    expect(saved.lastMessage?.id, 21);
    expect(client.messagesOf(1).single.id, 21);
    expect(TelegramBridgeSettings(chats: {1}).relays(saved), isFalse);
    expect(TelegramBridgeSettings(savedMessages: true).relays(saved), isTrue);
    add(1, 22);
    await drain();
    expect(relayed, [(1, 22)]);
  });
}
