import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_list_actions.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_unread.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer');
  }

  final edits = <Map<String, Object?>>[];
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'addChatToList' ||
        request['@type'] == 'toggleChatIsPinned') {
      edits.add(request);
      return {'@type': 'ok'};
    }
    return super.send(request, timeout: timeout);
  }
}

void main() {
  test('M30 first incoming requires exact descending marker', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramUnread.native, mode == '1');
    TgMessage row(int id, {bool outgoing = false}) => TgMessage.parse(
      FakeTdEngine.message(id: id, chatId: 2, outgoing: outgoing),
    )!;
    final rows = [row(9), row(8), row(7, outgoing: true), row(5)];
    expect(TelegramUnread.plan(5, rows).index, 1);
    expect(TelegramUnread.plan(6, rows), TelegramUnread.missing);
    expect(TelegramUnread.plan(4, rows), TelegramUnread.older);
    expect(TelegramUnread.plan(9, rows), TelegramUnread.noIncoming);
    expect(TelegramUnread.plan(5, [...rows, row(5)]), TelegramUnread.invalid);
  });

  group('M30 list actions', () {
    late _Engine engine;
    late TelegramClient client;
    late TgChat chat;
    setUp(() async {
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fake',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      chat = client.chats[2]!;
    });

    bool current() => true;
    TelegramListActions action([String list = 'main']) =>
        TelegramListActions.prepare(client, chat, list)!;

    test('archive and restore wait for server position updates', () async {
      final archive = action();
      expect(
        await archive.apply(TelegramListAction.move, stillCurrent: current),
        isTrue,
      );
      expect(
        await archive.apply(TelegramListAction.move, stillCurrent: current),
        isFalse,
      );
      expect(engine.edits.single, {
        '@type': 'addChatToList',
        'chat_id': 2,
        'chat_list': {'@type': 'chatListArchive'},
      });
      expect(chat.orders.containsKey('main'), isTrue);
      for (final list in ['main', 'archive']) {
        engine.emit({
          '@type': 'updateChatPosition',
          'chat_id': 2,
          'position': {
            'list': TgChat.listJson(list),
            'order': list == 'main' ? 0 : 91,
            'is_pinned': true,
          },
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(chat.pinned, isFalse);
      expect(chat.pinnedIn('archive'), isTrue);
      expect(
        await action(
          'archive',
        ).apply(TelegramListAction.move, stillCurrent: current),
        isTrue,
      );
      expect(engine.edits.last['chat_list'], {'@type': 'chatListMain'});
    });

    test(
      'folder pin uses the right list and never follows a replacement',
      () async {
        final folder = TgFolder(17, 'Projects');
        client.folders = [folder];
        chat.applyPosition({
          'list': TgChat.listJson(folder.key, folder: folder),
          'order': 9,
          'is_pinned': true,
        });
        expect(chat.pinned, isFalse);
        expect(
          await action(
            folder.key,
          ).apply(TelegramListAction.togglePin, stillCurrent: current),
          isTrue,
        );
        expect(engine.edits.single, {
          '@type': 'toggleChatIsPinned',
          'chat_id': 2,
          'chat_list': {'@type': 'chatListFolder', 'chat_folder_id': 17},
          'is_pinned': false,
        });
        final stale = action(folder.key);
        client.folders = [TgFolder(17, 'Different')];
        expect(
          await stale.apply(
            TelegramListAction.togglePin,
            stillCurrent: current,
          ),
          isFalse,
        );
        expect(engine.edits, hasLength(1));
      },
    );

    test('retired or changed rows cannot mutate another login', () async {
      final pinned = action();
      chat.pinned = true;
      expect(
        await pinned.apply(TelegramListAction.togglePin, stillCurrent: current),
        isFalse,
      );
      final stale = action();
      client.retireSession();
      expect(
        await stale.apply(TelegramListAction.move, stillCurrent: current),
        isFalse,
      );
      expect(engine.edits, isEmpty);
    });
  });
}
