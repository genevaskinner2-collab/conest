import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_file_index.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

typedef _Page = ({
  List<Map<String, dynamic>> rows,
  Completer<void> started,
  Completer<void> release,
});

class _HeldHistory extends FakeTdEngine {
  _HeldHistory() : super(loggedIn: true);
  final held = <_Page>[];
  _Page? _next;
  int? _before;
  _Page pause(List<Map<String, dynamic>> rows, {int? before}) {
    final page = (
      rows: rows,
      started: Completer<void>(),
      release: Completer<void>(),
    );
    held.add(page);
    _before = before;
    _next = page;
    return page;
  }

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final page =
        request['@type'] == 'getChatHistory' &&
            (_before == null || request['from_message_id'] == _before)
        ? _next
        : null;
    if (page != null) _next = null;
    final result = await super.send(request, timeout: timeout);
    if (page == null) return result;
    page.started.complete();
    await page.release.future;
    return {'@type': 'messages', 'messages': page.rows};
  }
}

void main() {
  late _HeldHistory engine;
  late TelegramClient client;
  Future<void> drain() => Future<void>.delayed(Duration.zero);
  Map<String, dynamic> document(int id) => FakeTdEngine.message(
    chatId: 10,
    id: id,
    content: {
      '@type': 'messageDocument',
      'document': {
        'file_name': 'row-$id.pdf',
        'document': {'id': 77, 'size': 100, 'local': {}},
      },
    },
  );
  Map<String, dynamic> text(int id) =>
      FakeTdEngine.message(chatId: 10, id: id, text: 'row$id');
  void progress(int bytes) => engine.emit({
    '@type': 'updateFile',
    'file': {
      'id': 77,
      'size': 100,
      'local': {'is_downloading_active': true, 'downloaded_size': bytes},
    },
  });

  setUp(() async {
    engine = _HeldHistory()
      ..addChat(10, 'History', messages: [document(100), text(200)]);
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: 'db',
      filesDirectory: 'files',
      databaseKey: 'fixture',
    );
    addTearDown(() async {
      for (final page in engine.held) {
        if (!page.release.isCompleted) page.release.complete();
      }
      await client.close();
      client.dispose();
    });
    await client.start();
    await drain();
    await client.loadOlder(10);
    expect(client.messagesOf(10).map((r) => r.id), [100, 200]);
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramFileIndex.native, mode == '1');
  });

  test(
    'M30 unchanged progress still protects a pending history page',
    () async {
      progress(60);
      await drain();
      final held = engine.pause([document(100), text(50)]);
      final reading = client.loadOlder(10);
      await held.started.future.timeout(const Duration(seconds: 2));
      progress(60);
      await drain();
      held.release.complete();
      await reading;
      expect(client.messagesOf(10).map((row) => row.id), [50, 100, 200]);
      expect(client.visibleMessage(10, 100)!.content.file!.downloadedBytes, 60);
    },
  );

  test('M30 download progress does not starve an older history page', () async {
    final held = engine.pause([document(100), text(50)]);
    final reading = client.loadOlder(10);
    await held.started.future.timeout(const Duration(seconds: 2));
    progress(20);
    await drain();
    progress(60);
    await drain();
    held.release.complete();
    await reading;
    expect(client.messagesOf(10).map((r) => r.id), [50, 100, 200]);
    expect(client.visibleMessage(10, 100)!.content.file!.downloadedBytes, 60);
    expect(
      engine.requests.where((r) => r['@type'] == 'getChatHistory'),
      hasLength(2),
    );
  });

  for (final conflict in ['caption', 'replacement']) {
    test(
      'M30 progress rejects a held page with a conflicting $conflict',
      () async {
        final stale = document(100);
        if (conflict == 'caption') {
          (stale['content'] as Map)['caption'] = {'text': 'older caption'};
        } else {
          stale['content'] = text(100)['content'];
        }
        final held = engine.pause([stale, text(50)]);
        final reading = client.loadOlder(10);
        await held.started.future.timeout(const Duration(seconds: 2));
        progress(70);
        await drain();
        held.release.complete();
        await reading;
        expect(client.messagesOf(10).map((row) => row.id), [100, 200]);
        expect(
          client.visibleMessage(10, 100)!.content.file!.downloadedBytes,
          70,
        );
        final retry = engine.pause([document(100), text(50)]);
        final loading = client.loadOlder(10);
        await retry.started.future.timeout(const Duration(seconds: 2));
        retry.release.complete();
        await loading;
        expect(client.visibleMessage(10, 50), isNotNull);
      },
    );
  }

  for (final continuation in [false, true]) {
    test(
      'M30 unread lookup keeps download progress, continuation=$continuation',
      () async {
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': continuation ? 50 : 100,
          'unread_count': continuation ? 2 : 1,
        });
        await drain();
        final held = continuation
            ? engine.pause([document(100), document(50)], before: 100)
            : engine.pause([text(200), document(100)], before: 0);
        final opening = client.openChat(10, captureUnread: true);
        await held.started.future.timeout(const Duration(seconds: 2));
        progress(67);
        await drain();
        held.release.complete();
        expect(await opening, isTrue);
        expect(client.firstUnreadAnchor(10), continuation ? 100 : 200);
        for (final id in [if (continuation) 50, 100]) {
          expect(
            client.visibleMessage(10, id)!.content.file!.downloadedBytes,
            67,
          );
        }
        expect(
          engine.requests.where((r) => r['@type'] == 'viewMessages'),
          isEmpty,
        );
      },
    );
  }

  test(
    'M30 an opening page preserves newer file progress and row names',
    () async {
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': document(300),
        'positions': [],
      });
      await drain();
      final held = engine.pause([document(300), text(200), document(100)]);
      final reading = client.loadOpeningPage(
        10,
        captureUnread: false,
        stillCurrent: () => true,
      );
      await held.started.future.timeout(const Duration(seconds: 2));
      progress(70);
      await drain();
      held.release.complete();
      expect(await reading, isTrue);
      expect(client.messagesOf(10).map((r) => r.id), [100, 200, 300]);
      for (final id in [100, 300]) {
        final file = client.visibleMessage(10, id)!.content.file!;
        expect(file.name, 'row-$id.pdf');
        expect(file.downloadedBytes, 70);
      }
    },
  );

  for (final change in ['deletion', 'edit', 'login']) {
    test(
      'M30 file progress cannot override $change retirement of history',
      () async {
        final held = engine.pause([document(100), text(50)]);
        final reading = client.loadOlder(10);
        await held.started.future.timeout(const Duration(seconds: 2));
        progress(40);
        await drain();
        if (change == 'deletion') {
          engine.emit({
            '@type': 'updateDeleteMessages',
            'chat_id': 10,
            'message_ids': [50],
            'is_permanent': true,
            'from_cache': false,
          });
        } else if (change == 'edit') {
          engine.emit({
            '@type': 'updateMessageContent',
            'chat_id': 10,
            'message_id': 100,
            'new_content': {
              '@type': 'messageText',
              'text': {'text': 'changed'},
            },
          });
        } else {
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {
              '@type': 'authorizationStateWaitPhoneNumber',
            },
          });
        }
        await drain();
        held.release.complete();
        await reading;
        expect(client.visibleMessage(10, 50), isNull);
        if (change == 'edit') {
          expect(client.visibleMessage(10, 100)!.content.text, 'changed');
          expect(client.visibleMessage(10, 100)!.content.file, isNull);
        }
      },
    );
  }
}
