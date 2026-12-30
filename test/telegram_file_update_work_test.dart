import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_file_index.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

void main() {
  late FakeTdEngine engine;
  late TelegramClient client;

  Future<void> drain() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    engine = FakeTdEngine(loggedIn: true)
      ..addChat(10, 'First')
      ..addChat(11, 'Second');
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
    expect(client.bridgeLogin, isNotNull);
  });

  Map<String, dynamic> document(int file, String name) => {
    '@type': 'messageDocument',
    'document': {
      'file_name': name,
      'document': {'id': file, 'size': 100, 'local': {}},
    },
  };

  void add(int chat, int id, [int? file]) => engine.emit({
    '@type': 'updateNewMessage',
    'message': FakeTdEngine.message(
      chatId: chat,
      id: id,
      content: file == null ? null : document(file, '$chat-$id.pdf'),
    ),
  });

  void edit(int chat, int id, int file) => engine.emit({
    '@type': 'updateMessageContent',
    'chat_id': chat,
    'message_id': id,
    'new_content': document(file, 'revised.pdf'),
  });

  void progress(int file, int bytes) => engine.emit({
    '@type': 'updateFile',
    'file': {
      'id': file,
      'size': 100,
      'local': {'is_downloading_active': true, 'downloaded_size': bytes},
    },
  });

  TgFile? row(int chat, int id) =>
      client.visibleMessage(chat, id)?.content.file;

  test(
    'M30 unchanged file updates keep live rows and controls stable',
    () async {
      for (var id = 1; id <= 128; id++) {
        add(10, id, 77);
      }
      progress(77, 20);
      await drain();
      final visible = client.messagesOf(10);
      final transfer = client.files[77]!;
      var changes = 0;
      client.addListener(() => changes++);
      for (var i = 0; i < 40; i++) {
        progress(77, 20);
      }
      await drain();
      expect(changes, 0);
      expect(client.files[77], same(transfer));
      for (final prior in visible) {
        expect(client.visibleMessage(10, prior.id), same(prior));
      }
      progress(77, 21);
      await drain();
      expect(changes, 1);
      expect(client.files[77], isNot(same(transfer)));
      expect(row(10, 128)?.downloadedBytes, 21);
      expect(
        client.chats[10]!.lastMessage,
        same(client.visibleMessage(10, 128)),
      );
    },
  );

  test('M30 repeated file progress still repairs a late reference', () async {
    add(10, 1, 77);
    progress(77, 45);
    await drain();
    final initial = client.visibleMessage(10, 1)!;
    add(11, 3, 77);
    edit(11, 3, 77);
    await drain();
    var changes = 0;
    client.addListener(() => changes++);
    progress(77, 45);
    await drain();
    expect(changes, 1);
    expect(row(11, 3)?.downloadedBytes, 45);
    expect(row(11, 3)?.name, 'revised.pdf');
    expect(client.visibleMessage(10, 1), same(initial));
    expect(client.chats[11]!.lastMessage, same(client.visibleMessage(11, 3)));
  });

  test(
    'M30 shared file revisions survive uncached progress and split on edits',
    () async {
      for (var id = 1; id <= maxTelegramMessagesPerChat; id++) {
        add(10, id, 77);
      }
      await drain();
      final visible = client.messagesOf(10);
      final revisions = visible.map((row) => row.content.revision).toSet();
      expect(revisions, hasLength(maxTelegramMessagesPerChat));
      var changes = 0;
      client.addListener(() => changes++);
      for (var bytes = 1; bytes <= 8; bytes++) {
        progress(77, bytes);
        progress(77, bytes);
      }
      await drain();
      expect(changes, 8);
      expect(client.cachedFileRowsForTesting(77), isNull);
      for (final prior in visible) {
        final current = client.visibleMessage(10, prior.id)!;
        expect(current.content.revision, same(prior.content.revision));
        expect(current.content.file!.downloadedBytes, 8);
      }
      edit(10, 2, 77);
      progress(77, 9);
      await drain();
      expect(
        revisions.contains(client.visibleMessage(10, 2)!.content.revision),
        isFalse,
      );
      expect(row(10, 2)?.name, 'revised.pdf');
      expect(row(10, 2)?.downloadedBytes, 9);
    },
  );

  test(
    'M30 noncanonical file aliases cannot replace a live download',
    () async {
      add(10, 2, 77);
      progress(77, 20);
      await drain();
      final initial = client.visibleMessage(10, 2)!;
      for (final id in ['077', '0x4d', '77 ', '+77']) {
        engine.emit({
          '@type': 'updateFile',
          'file': {
            '@type': 'file',
            'id': id,
            'size': 100,
            'local': {
              'is_downloading_completed': true,
              'path': '/fixture/other',
            },
          },
        });
      }
      await drain();
      expect(client.activeDownloads.single.downloadedBytes, 20);
      expect(client.visibleMessage(10, 2), same(initial));
      expect(row(10, 2)?.path, isNull);
      expect(TgFile.parse({'id': '0x4d'}), isNull);
      expect(TgFile.parse({'id': 0}), isNull);
      expect(TgFile.parse({'id': -1}), isNull);
      expect(TgFile.parse({'id': '77'})?.id, 77);
    },
  );

  test(
    'M30 an uncached file skips unrelated windows and exact checks reject collisions',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramFileIndex.native, mode == '1');
      for (var i = 1; i <= 128; i++) {
        add(10, i, 77);
        add(11, i, 99);
      }
      progress(88, 10);
      await drain();
      final indexed = TelegramFileIndex.native;
      expect(client.allocatedFileIndexForTesting, indexed);
      expect(client.fileRowsScannedForTesting, indexed ? 0 : 256);
      progress(77, 20);
      await drain();
      expect(client.fileRowsScannedForTesting, indexed ? 128 : 256);
      expect(row(10, 1)?.downloadedBytes, 20);
      expect(row(10, 128)?.downloadedBytes, 20);
      expect(row(11, 1)?.downloadedBytes, 0);
      progress(77, 30);
      await drain();
      expect(client.fileRowsScannedForTesting, 0);
      progress(77 + (1 << 32), 40);
      await drain();
      expect(row(10, 128)?.downloadedBytes, 30);
      expect(client.cachedFileRowsForTesting(77 + (1 << 32)), 0);
      client.retireSession();
      expect(client.allocatedFileIndexForTesting, isFalse);
    },
  );

  test(
    'M30 replacing a history window updates native file membership',
    () async {
      engine.history[10]!.add(
        FakeTdEngine.message(
          chatId: 10,
          id: 100,
          content: document(51, 'from-history.pdf'),
        ),
      );
      await client.loadOlder(10);
      progress(51, 25);
      await drain();
      expect(row(10, 100)?.downloadedBytes, 25);
      edit(10, 100, 52);
      progress(51, 35);
      progress(52, 45);
      await drain();
      expect(row(10, 100)?.id, 52);
      expect(row(10, 100)?.downloadedBytes, 45);
      expect(client.cachedFileRowsForTesting(51), 0);
      expect(client.cachedFileRowsForTesting(52), 1);
      expect(client.allocatedFileIndexForTesting, TelegramFileIndex.native);
      await client.close();
      expect(client.allocatedFileIndexForTesting, isFalse);
    },
  );

  test(
    'M30 same-account sign-in cannot reuse earlier file IDs or paths',
    () async {
      add(10, 1, 77);
      add(11, 1);
      engine.emit({
        '@type': 'updateFile',
        'file': {
          'id': 77,
          'size': 100,
          'local': {
            'is_downloading_completed': true,
            'path': '/fixture/old.pdf',
          },
        },
      });
      await drain();
      expect(row(10, 1)?.path, '/fixture/old.pdf');
      final first = client.bridgeLogin;
      for (final type in [
        'authorizationStateWaitPhoneNumber',
        'authorizationStateReady',
      ]) {
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': type},
        });
        await drain();
        expect(client.files, isEmpty);
        expect(client.allocatedFileIndexForTesting, isFalse);
      }
      expect(client.bridgeLogin, isNotNull);
      expect(client.bridgeLogin, isNot(same(first)));
      expect(client.visibleMessage(10, 1), isNull);
      expect(client.chats[10]!.lastMessage?.content.file, isNull);
      expect(client.visibleMessage(11, 1), isNotNull);
      add(11, 2, 77);
      progress(77, 65);
      await drain();
      expect(row(11, 2)?.downloadedBytes, 65);
      expect(row(11, 2)?.path, isNull);
      expect(client.cachedFileRowsForTesting(77), 1);
    },
  );

  test(
    'M30 a rejected index mutation forces full scans until login retirement',
    () {
      final index = TelegramFileIndex();
      addTearDown(index.clear);
      index.change(10, null, 77);
      if (TelegramFileIndex.native) expect(index.lookup(77), [10]);
      index.change(10, 88, null);
      expect(index.lookup(77), isNull);
      expect(index.allocated, isFalse);
      index.clear();
      index.change(20, null, 77);
      if (TelegramFileIndex.native) expect(index.lookup(77), [20]);
      index.clear();
      index.clear();
      expect(index.allocated, isFalse);
    },
  );

  test('M30 live traffic preserves file lookups and progress order', () async {
    add(10, 4, 77);
    add(11, 4, 77);
    progress(77, 10);
    progress(88, 10);
    await drain();
    final first = client.files[77];
    final notices = <int?>[];
    client.addListener(() => notices.add(client.files[77]?.downloadedBytes));

    add(10, 5);
    add(11, 5, 99);
    add(11, 4, 77);
    edit(10, 4, 77);
    engine.emit({
      '@type': 'updateMessageInteractionInfo',
      'chat_id': 10,
      'message_id': 4,
      'interaction_info': {'reactions': []},
    });
    await drain();
    expect(client.cachedFileRowsForTesting(77), 2);
    expect(client.cachedFileRowsForTesting(88), 0);
    progress(77, 20);
    progress(77, 30);
    await drain();
    expect(notices, [10, 10, 10, 10, 10, 20, 30]);
    expect(client.files[77], isNot(same(first)));
    expect(row(10, 4)?.name, 'revised.pdf');
    expect(row(11, 4)?.name, '11-4.pdf');
    expect(row(10, 4)?.downloadedBytes, 30);
    expect(row(11, 4)?.downloadedBytes, 30);
    expect(row(11, 5)?.downloadedBytes, 0);
  });

  test('M30 shifted file rows stay indexed in a full window', () async {
    for (var i = 1; i <= maxTelegramMessagesPerChat; i++) {
      add(10, i, i == 5 || i == 20 ? 77 : null);
    }
    add(11, 5, 77);
    for (var id = 77; id <= 84; id++) {
      progress(id, 10);
    }
    await drain();
    add(10, maxTelegramMessagesPerChat + 1);
    add(11, 2, 99);
    await drain();
    expect(client.cachedFileRowsForTesting(77), 3);
    progress(77, 20);
    await drain();
    expect(row(10, 5)?.downloadedBytes, 20);
    expect(row(10, 20)?.downloadedBytes, 20);
    expect(row(11, 5)?.downloadedBytes, 20);
    expect(row(11, 2)?.downloadedBytes, 0);

    // Rebuilding the index on a shift would have moved 77 to the end of
    // the FIFO. A ninth lookup must still evict it, leaving 78 in place.
    progress(85, 10);
    await drain();
    expect(client.cachedFileRowsForTesting(77), isNull);
    expect(client.cachedFileRowsForTesting(78), 0);
  });

  test(
    'M30 changing file membership updates empty and duplicate matches',
    () async {
      add(10, 4, 77);
      add(11, 4, 77);
      add(11, 9, 99);
      progress(77, 10);
      progress(88, 10);
      progress(99, 10);
      await drain();
      expect(client.cachedFileRowsForTesting(88), 0);
      edit(10, 4, 88);
      progress(77, 20);
      progress(88, 30);
      await drain();
      expect(client.cachedFileRowsForTesting(77), 1);
      expect(client.cachedFileRowsForTesting(88), 1);
      expect(client.cachedFileRowsForTesting(99), 1);
      expect(row(10, 4)?.downloadedBytes, 30);
      expect(row(11, 4)?.downloadedBytes, 20);

      add(11, 4, 88);
      add(10, 5, 88);
      progress(88, 40);
      progress(77, 50);
      await drain();
      expect(client.cachedFileRowsForTesting(77), 0);
      expect(client.cachedFileRowsForTesting(88), 3);
      expect(row(10, 4)?.downloadedBytes, 40);
      expect(row(11, 4)?.downloadedBytes, 40);
      expect(row(10, 5)?.downloadedBytes, 40);
      client.retireSession();
      progress(88, 60);
      await drain();
      expect(client.cachedFileRowsForTesting(88), isNull);
      expect(client.files, isEmpty);
      expect(client.messagesOf(11), isEmpty);
    },
  );
}
