import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_positions.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

Map<String, dynamic> _position(Object list, Object order, {bool pin = false}) =>
    {
      '@type': 'chatPosition',
      'list': switch (list) {
        'main' => {'@type': 'chatListMain'},
        'archive' => {'@type': 'chatListArchive'},
        _ => {'@type': 'chatListFolder', 'chat_folder_id': list},
      },
      'order': order,
      'is_pinned': pin,
    };

void main() {
  late FakeTdEngine engine;
  late TelegramClient client;
  late TgChat chat;
  Future<void> drain() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    final mode =
        Platform.environment['CONEST_TELEGRAM_POSITIONS_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPositions.native, mode == '1');
    engine = FakeTdEngine(loggedIn: true);
    final first = engine.addChat(10, 'First');
    first['positions'] = [
      _position('main', '100', pin: true),
      _position(7, '90', pin: true),
    ];
    engine.addChat(11, 'Second', order: 70);
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: 'db',
      filesDirectory: 'files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
    await client.start();
    await drain();
    chat = client.chats[10]!;
    expect(chat.orders, {'main': 100, 'folder:7': 90});
    expect(chat.pinnedIn('folder:7'), isTrue);
    expect(client.chatList().first, same(chat));
    expect(client.hasArchivedChats, isFalse);
  });

  void draft(List<Object?> positions) => engine.emit({
    '@type': 'updateChatDraftMessage',
    'chat_id': 10,
    'positions': positions,
    'draft_message': {
      '@type': 'draftMessage',
      'input_message_text': {
        '@type': 'inputMessageText',
        'text': {'@type': 'formattedText', 'text': 'older remote draft'},
      },
    },
  });
  void delta(Map<String, dynamic> position) => engine.emit({
    '@type': 'updateChatPosition',
    'chat_id': 10,
    'position': position,
  });

  test(
    'M30 pins and list membership follow draft positions without changing local text',
    () async {
      final local = client.saveDraft(client.bridgeLogin!, 10, 'local text');
      expect(local?.text, 'local text');
      draft([_position('archive', '9223372036854775807', pin: true)]);
      await drain();
      expect(chat.orders, {'archive': 9223372036854775807});
      expect(chat.pinned, isFalse);
      expect(chat.pinnedIn('folder:7'), isFalse);
      expect(chat.pinnedIn('archive'), isTrue);
      expect(client.hasArchivedChats, isTrue);
      expect(client.chatList('archive'), [chat]);
      expect(client.chatList('folder:7'), isEmpty);
      expect(client.chatList(), [client.chats[11]]);
      expect(client.draftOf(10), same(local));
      draft([]);
      await drain();
      expect(chat.orders, isEmpty);
      expect(chat.pinnedIn('archive'), isFalse);
      expect(client.hasArchivedChats, isFalse);
      expect(client.draftOf(10), same(local));
    },
  );

  test(
    'M30 last-message positions replace omitted lists and preserve missing fields',
    () async {
      void update(int id, [List<Object?>? rows]) => engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': FakeTdEngine.message(id: id, chatId: 10),
        'positions': ?rows,
      });
      update(10, [_position(7, '58')]);
      await drain();
      expect(chat.orders, {'folder:7': 58});
      expect(chat.pinnedIn('folder:7'), isFalse);
      expect(chat.pinned, isFalse);
      update(11);
      await drain();
      expect(chat.orders, {'folder:7': 58});
      expect(chat.lastMessage?.id, 11);
      update(12, []);
      await drain();
      expect(chat.orders, isEmpty);
      expect(chat.lastMessage?.id, 12);
    },
  );

  test(
    'M30 a single position changes only that list and identical repeats stay quiet',
    () async {
      var changed = 0;
      client.addListener(() => changed++);
      delta(_position(7, '90', pin: true));
      delta(_position(7, 90));
      delta(_position(7, 90));
      await drain();
      expect(changed, 1);
      expect(chat.orders, {'main': 100, 'folder:7': 90});
      expect(chat.pinned, isTrue);
      expect(chat.pinnedIn('folder:7'), isFalse);
      delta(_position(7, 0, pin: true));
      await drain();
      expect(chat.orders, {'main': 100});
      expect(changed, 2);
    },
  );

  test(
    'M30 malformed position updates cannot partially change orders or pins',
    () async {
      for (final invalid in [
        _position('main', '0x64'),
        _position('07', '10'),
        _position(0, 5),
        _position(0x80000000, 5),
        _position('main', 0)..remove('order'),
        _position(7, 4)..['is_pinned'] = 'true',
      ]) {
        delta(invalid);
        draft([_position('archive', 40), invalid]);
      }
      draft([_position(9, 10), _position(9, 11)]);
      draft([for (var i = 1; i <= 67; i++) _position(i, 10)]);
      await drain();
      expect(chat.orders, {'main': 100, 'folder:7': 90});
      expect(chat.pinned, isTrue);
      expect(chat.pinnedIn('folder:7'), isTrue);
      expect(client.hasArchivedChats, isFalse);
    },
  );

  test('M30 a full folder snapshot remains bounded through changes', () async {
    draft([
      _position('archive', 1),
      _position('main', 1),
      for (var id = 1; id <= 64; id++) _position(id, id, pin: true),
    ]);
    await drain();
    expect(chat.orders, hasLength(66));
    expect(chat.pinnedIn('folder:64'), isTrue);
    delta(_position(65, 400));
    await drain();
    expect(chat.orders, hasLength(66));
    expect(chat.orders.containsKey('folder:65'), isFalse);
    draft([for (var id = 65; id <= 128; id++) _position(id, id)]);
    await drain();
    expect(chat.orders, hasLength(64));
    expect(chat.pinnedIn('folder:64'), isFalse);
    expect(client.hasArchivedChats, isFalse);
    expect(client.chatList('folder:128'), [chat]);
  });

  test(
    'M30 TDLib folder names use formatted text and retain legacy labels',
    () async {
      engine.emit({
        '@type': 'updateChatFolders',
        'chat_folders': [
          {
            '@type': 'chatFolderInfo',
            'id': 7,
            'name': {
              '@type': 'chatFolderName',
              'text': {
                '@type': 'formattedText',
                'text': 'Project 🧭',
                'entities': [],
              },
              'animate_custom_emoji': false,
            },
          },
          {'@type': 'chatFolderInfo', 'id': 8, 'title': 'Earlier client'},
          {'@type': 'chatFolderInfo', 'id': '07', 'title': 'alias'},
          {'@type': 'chatFolderInfo', 'id': 7, 'title': 'duplicate'},
          {'@type': 'chatFolderInfo', 'id': 0, 'title': 'zero'},
        ],
      });
      await drain();
      expect(client.folders.map((row) => row.title), [
        'Project 🧭',
        'Earlier client',
      ]);
      expect(client.folders.map((row) => row.key), ['folder:7', 'folder:8']);
    },
  );
}
