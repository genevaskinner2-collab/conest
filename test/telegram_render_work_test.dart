import 'dart:collection';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_mods.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Body extends TgContent {
  _Body(String body) : super(TgContentKind.text, text: body);

  int reads = 0;
  @override
  String get text {
    reads++;
    return super.text;
  }
}

class _Orders extends MapView<String, int> {
  _Orders(int key) : super({'main': key});

  int reads = 0;
  @override
  int? operator [](Object? key) {
    reads++;
    return super[key];
  }
}

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);

  int actor = 1;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final answer = await super.send(request, timeout: timeout);
    if (request['@type'] == 'getMe') answer['id'] = actor;
    return answer;
  }
}

void main() {
  test('M30 no word filter skips incoming bodies until a rule needs one', () {
    final body = _Body('ТЕСТ' * (maxTelegramTextChars ~/ 4));
    final incoming = TgMessage(
      chatId: 10,
      id: 1,
      date: DateTime.utc(2026),
      outgoing: false,
      content: body,
    );
    final words = <String>[];
    final mods = TelegramMods(hiddenWords: words);
    for (var i = 0; i < maxTelegramMessagesPerChat; i++) {
      expect(mods.hidden(incoming), isFalse);
    }
    expect(body.reads, 0);
    words.add('тест');
    expect(mods.hidden(incoming), isTrue);
    expect(body.reads, 1);
    words.clear();
    expect(
      mods.install(
        '{"id":"send","name":"Send","permissions":["editOutgoing"]}',
      ),
      isTrue,
    );
    expect(mods.hidden(incoming), isFalse);
    expect(body.reads, 1);
    expect(
      mods.install(
        '{"id":"read","name":"Read","permissions":["readMessages"],'
        '"rules":[{"do":"hide","contains":"тест"}]}',
      ),
      isTrue,
    );
    expect(mods.hidden(incoming), isTrue);
    expect(body.reads, 2);
    mods.remove('read');
    expect(mods.hidden(incoming), isFalse);
    expect(body.reads, 2);
  });

  group('M30 chat list order', () {
    late _Engine engine;
    late TelegramClient client;
    setUp(() async {
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseDirectory: 'db',
        filesDirectory: 'files',
        databaseKey: 'fixture',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      expect(client.bridgeLogin, isNotNull);
    });

    TgChat row(int id, Map<String, int> orders) => TgChat(
      id: id,
      title: 'Row $id',
      kind: TgChatKind.private,
      orders: orders,
    );

    List<TgChat> reference(String list) => [
      for (final chat in client.chats.values)
        if (chat.orders.containsKey(list)) chat,
    ]..sort((a, b) => b.orders[list]!.compareTo(a.orders[list]!));

    TgChat parsed(int id, int order) => TgChat.parse({
      '@type': 'chat',
      'id': id,
      'title': 'Dialog $id',
      'type': {'@type': 'chatTypePrivate', 'user_id': id},
      'positions': [
        {
          'list': {'@type': 'chatListMain'},
          'order': '$order',
        },
      ],
    }, selfUserId: 1)!;

    test(
      'TDLib order snapshots invalidate on public map and list changes',
      () async {
        final one = parsed(10, 4);
        final two = parsed(20, 7);
        final three = parsed(30, 7);
        client.chats.addAll({10: one, 20: two, 30: three});
        final rows = client.chatList();
        expect(rows, reference('main'));
        rows.clear();
        expect(client.chatList(), reference('main'));
        expect(client.hasArchivedChats, isFalse);
        one.orders['main'] = 9;
        expect(client.chatList().first, same(one));
        expect(client.hasArchivedChats, isFalse);
        two.orders.addAll({'archive': 1, 'folder:7': 14});
        expect(client.hasArchivedChats, isTrue);
        expect(client.chatList('archive'), [two]);
        two.orders.remove('archive');
        expect(client.hasArchivedChats, isFalse);
        expect(client.chatList('archive'), isEmpty);
        expect(client.chatList('folder:7'), [two]);
        two.orders.clear();
        expect(client.chatList('folder:7'), isEmpty);
        expect(client.chatList(), [one, three]);
        engine.emit({
          '@type': 'updateChatLastMessage',
          'chat_id': 30,
          'last_message': FakeTdEngine.message(id: 55, chatId: 30),
          'positions': [
            {
              'list': {'@type': 'chatListMain'},
              'order': '12',
            },
            {
              'list': {'@type': 'chatListArchive'},
              'order': '8',
            },
          ],
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.chatList(), [three, one]);
        expect(client.chatList().first.lastMessage!.id, 55);
        expect(client.hasArchivedChats, isTrue);
        final next = parsed(30, 12);
        client.chats[30] = next;
        expect(client.hasArchivedChats, isFalse);
        three.orders['main'] = 20;
        expect(client.chatList(), [next, one]);
        client.chats.remove(30);
        expect(client.chatList(), [one]);
        final external = {'main': 10};
        one.orders = external;
        expect(client.chatList(), [one]);
        external.clear();
        expect(client.chatList(), isEmpty);
        external['archive'] = 4;
        expect(client.hasArchivedChats, isTrue);
        expect(client.chatList('archive'), [one]);
      },
    );

    test(
      'borrowed rows and reused IDs cannot retain a previous dialog',
      () async {
        final prior = parsed(10, 4);
        final second = parsed(20, 7);
        client.chats.addAll({10: prior, 20: second});
        final other = TgDialogStore()..addAll(client.chats);
        List<int> sorted(List<int> _) => [1, 0];
        expect(other.ordered('main', sorted), [second, prior]);
        expect(client.chatList(), [second, prior]);
        prior.orders.remove('main');
        expect(other.ordered('main', sorted), [second]);
        expect(client.chatList(), [second]);
        engine.actor = 99;
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.selfUserId, 99);
        expect(client.chatList(), isEmpty);
        final current = parsed(20, 7);
        client.chats[20] = current;
        second.orders['archive'] = 88;
        expect(client.hasArchivedChats, isFalse);
        expect(client.chatList(), [current]);
      },
    );

    test(
      'one key read per row on a full list and after file progress',
      () async {
        final keys = List.generate(
          maxTelegramChats,
          (i) => _Orders((i * 17) % 97 + 1),
        );
        for (var i = 0; i < keys.length; i++) {
          client.chats[i + 10] = row(i + 10, keys[i]);
        }
        final first = client.chatList();
        expect(keys.every((order) => order.reads == 1), isTrue);
        engine.emit({
          '@type': 'updateFile',
          'file': {'id': 42, 'size': 100},
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.files.containsKey(42), isTrue);
        final again = client.chatList();
        expect(keys.every((order) => order.reads == 2), isTrue);
        expect(again, reference('main'));
        expect(first, again);
        first.clear();
        expect(again, hasLength(maxTelegramChats));
        expect(client.chatList(), again);
      },
    );

    test(
      'rechecks positions, ties, prefixes, membership and replacement rows',
      () async {
        for (var i = 10; i < 80; i++) {
          client.chats[i] = row(i, {'main': i % 4 + 1, 'folder:7': 80 - i});
        }
        expect(client.chatList(), reference('main'));
        final replacement = row(46, Map.of(client.chats[46]!.orders));
        client.chats[46] = replacement;
        expect(client.chatList(), reference('main'));
        expect(client.chatList(), contains(same(replacement)));
        client.chats[76]!.orders['main'] = 999;
        expect(client.chatList().first, same(client.chats[76]));
        client.chats.remove(79);
        expect(client.chatList(), reference('main'));
        client.chats[78]!.orders.remove('main');
        client.chats[80] = row(80, {'main': 3});
        expect(client.chatList(), reference('main'));
        expect(client.chatList('folder:7'), reference('folder:7'));
        expect(client.chatList('archive'), isEmpty);
        engine.emit({
          '@type': 'updateChatPosition',
          'chat_id': 32,
          'position': {
            'list': {'@type': 'chatListMain'},
            'order': '3000',
          },
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.chatList().first, same(client.chats[32]));
        expect(client.chatList(), reference('main'));
      },
    );

    test(
      'reused IDs and identical positions never return the prior login',
      () async {
        for (final id in [10, 20]) {
          client.chats[id] = row(id, {'main': id});
        }
        final old = client.chatList();
        engine.actor = 8;
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.selfUserId, 8);
        expect(client.chatList(), isEmpty);
        for (final id in [10, 20]) {
          client.chats[id] = row(id, {'main': id});
        }
        expect(client.chatList(), reference('main'));
        expect(client.chatList().any(old.contains), isFalse);
      },
    );
  });
}
