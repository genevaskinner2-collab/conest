import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/storage_capacity.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:conest/src/ui/telegram_photo.dart';
import 'package:conest/src/ui/telegram_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _path = '/example/db/file.jpg';
Map<String, dynamic> _file({String? path, int size = 512, int id = 8}) => {
  '@type': 'file',
  'id': id,
  'size': size,
  'local': {
    'is_downloading_active': false,
    'is_downloading_completed': path != null,
    'path': ?path,
  },
};

Map<String, dynamic> _media({
  String? path,
  String kind = 'Photo',
  String name = 'report.pdf',
  int bytes = 512,
  int file = 8,
  String caption = 'Old photo',
  bool secret = false,
  bool spoiler = false,
  bool listened = false,
}) {
  final data = _file(path: path, size: bytes, id: file);
  return FakeTdEngine.message(
    id: 40,
    chatId: 10,
    content: {
      '@type': 'message$kind',
      'caption': {'@type': 'formattedText', 'text': caption},
      'is_secret': secret,
      'has_spoiler': spoiler,
      if (kind == 'Document') 'document': {'document': data, 'file_name': name},
      if (kind == 'Photo')
        'photo': {
          'sizes': [
            {'width': 100, 'height': 100, 'photo': data},
          ],
        },
      if (kind == 'VoiceNote') ...{
        'voice_note': {'voice': data},
        'is_listened': listened,
      },
      if (kind == 'Audio') 'audio': {'audio': data, 'file_name': 'clip.mp3'},
      if (kind == 'Video') 'video': {'video': data, 'file_name': 'clip.mp4'},
      if (kind == 'VideoNote') ...{
        'video_note': {'video': data},
        'is_viewed': false,
      },
    },
  );
}

Map<String, dynamic> _document({
  String name = 'report.pdf',
  String? path,
  int bytes = 512,
}) =>
    _media(kind: 'Document', path: path, bytes: bytes, name: name)
      ..['can_be_saved'] = true;

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'History',
      messages: [
        FakeTdEngine.message(
          id: 500,
          chatId: 10,
          text: 'Reply',
          replyTo: {
            '@type': 'messageReplyToMessage',
            'chat_id': 10,
            'message_id': 40,
          },
        ),
      ],
    );
  }
  Map<String, dynamic> row = _media();
  Map<String, dynamic> chat = {
    '@type': 'chat',
    'id': 10,
    'has_protected_content': false,
  };
  Completer<void>? release;
  final downloads = <Completer<Map<String, dynamic>>>[];
  final lookup = Completer<void>();
  int count(String type) => requests.where((r) => r['@type'] == type).length;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChatHistory' when request['offset'] == -15:
        requests.add(request);
        return {
          '@type': 'messages',
          'messages': [row],
        };
      case 'getChat':
        requests.add(request);
        return chat;
      case 'cancelDownloadFile':
        requests.add(request);
        return {'@type': 'ok'};
      case 'getMessage':
        requests.add(request);
        if (!lookup.isCompleted) lookup.complete();
        await release?.future;
        return row;
      case 'downloadFile':
        requests.add(request);
        if (request['file_id'] == 19) {
          final reply = Completer<Map<String, dynamic>>();
          downloads.add(reply);
          return reply.future;
        }
        if (row['content']['@type'] == 'messageDocument') {
          return _file()..['local'] = {'is_downloading_active': true};
        }
        row = _media(path: _path);
        final data = _file(path: _path);
        emit({'@type': 'updateFile', 'file': data});
        return data;
    }
    return super.send(request, timeout: timeout);
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  bool ownsClient(TelegramClient value) =>
      identical(client, value) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
}

void main() {
  test('M30 download admission leaves space for every outstanding file', () {
    final mode =
        Platform.environment['CONEST_TELEGRAM_BUDGET_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPolicy.nativeBudget, mode == '1');
    bool fits(
      int free,
      List<TgFile> rows, {
      int total = 1024 << 20,
      bool reserve = true,
    }) => TelegramPolicy.downloadFits(
      const TgFile(id: 3, size: 20),
      rows,
      free: free,
      total: total,
      reserve: reserve,
    );
    const floor = 128 << 20;
    const rows = [
      TgFile(id: 1, size: 200, downloadedBytes: 150),
      TgFile(id: 2, size: 50),
    ];
    expect(fits(floor + 119, rows), isFalse);
    expect(fits(floor + 120, rows), isTrue);
    expect(fits(floor + 19, const [], reserve: false), isFalse);
    expect(fits(floor + 20, const [], reserve: false), isTrue);
    expect(fits(2 * floor + 20, const [], total: 20 * floor + 1), isFalse);
    expect(fits(2 * floor + 21, const [], total: 20 * floor + 1), isTrue);
    expect(fits(0x7fffffffffffffff, const []), isFalse);
    expect(fits(1 << 63, const []), isFalse);
    for (final invalid in const [
      TgFile(id: 3, size: 10),
      TgFile(id: 1, size: 0),
      TgFile(id: 1, size: -1),
      TgFile(id: 1, size: 2, downloadedBytes: -1),
      TgFile(id: 1, size: 2, downloadedBytes: 3),
      TgFile(id: 1, size: 0x7fffffffffffffff),
    ]) {
      expect(fits(floor + 100, [invalid]), isFalse);
    }
    expect(fits(floor + 100, List.filled(2000, rows.first)), isFalse);
  });

  test(
    'M30 numeric history slot policy rejects mismatches and invalid sizes',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) {
        expect(TelegramPolicy.nativeHistoryMedia, mode == '1');
        expect(TelegramPolicy.nativeHistoryAudio, mode == '1');
        expect(TelegramPolicy.nativeHistoryDocument, mode == '1');
      }
      TgMessage row(Map<String, dynamic> json) => TgMessage.parse(json)!;
      final expected = row(_media());
      expect(
        TelegramPolicy.historyMedia(expected, row(_media(path: _path))),
        isTrue,
      );
      for (final changed in [
        _media(file: 9),
        _media(bytes: 513),
        _media(caption: 'Changed'),
        _media(kind: 'Video'),
        _media()..['chat_id'] = 11,
        _media()..['id'] = 41,
        _media()..['is_outgoing'] = true,
        _media()..['edit_date'] = 1790000010,
        _media()..['sender_id'] = {'@type': 'messageSenderUser', 'user_id': 3},
      ]) {
        expect(TelegramPolicy.historyMedia(expected, row(changed)), isFalse);
      }
      for (final size in [0, 512 << 20, (512 << 20) + 1]) {
        final doc = row(_document(bytes: size));
        expect(
          TelegramPolicy.historyMedia(doc, doc.copyWith()),
          size == 512 << 20,
        );
      }
      final doc = row(_document());
      final implicit = row(_document()..remove('can_be_saved'));
      expect(implicit.canBeSaved, isTrue);
      expect(implicit.copyWith().saveGranted, isFalse);
      expect(TelegramPolicy.historyMedia(doc, implicit), isFalse);
      expect(TelegramPolicy.historyMedia(implicit, implicit), isFalse);
      for (final (kind, mib) in [('VoiceNote', 64), ('Audio', 256)]) {
        final limit = mib * 1024 * 1024;
        for (final size in [0, limit, limit + 1]) {
          final track = row(_media(kind: kind, bytes: size));
          expect(TelegramPolicy.historyMedia(track, track), size == limit);
        }
      }
      for (final size in [0, -1, 256 * 1024 * 1024, 256 * 1024 * 1024 + 1]) {
        final video = row(_media(kind: 'Video', bytes: size));
        expect(
          TelegramPolicy.historyMedia(video, video),
          size == 256 * 1024 * 1024,
        );
      }
    },
  );

  group('M30 independent history media', () {
    late _Engine engine;
    late TelegramClient client;
    bool active() => true;
    setUp(() async {
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fixture',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      await client.loadOlder(10);
    });

    Future<TelegramMessageContext> open() async {
      final context = TelegramMessageContext.fromReply(
        client,
        client.chats[10]!,
        client.visibleMessage(10, 500)!,
      )!;
      expect(await context.load(stillCurrent: active), isTrue);
      return context;
    }

    Future<TgMessage?> select(
      TelegramMessageContext view, {
      bool Function()? visible,
      StorageCapacityProvider? capacity,
    }) {
      final row = view.rows.single;
      final file = view.media.fileFor(row, video: true, audio: true)!;
      return view.media.select(
        row,
        file,
        video: true,
        audio: true,
        capacity: capacity ?? defaultStorageCapacityProvider,
        stillCurrent: visible ?? active,
      );
    }

    const large = TgFile(id: 19, size: 128 << 20);
    Future<StorageCapacity?> tight(String _) async =>
        const StorageCapacity(freeBytes: 256 << 20, totalBytes: 1024 << 20);
    Map<String, dynamic> progress({int bytes = 0}) => _file(
      id: large.id,
      size: large.size,
    )..['local'] = {'is_downloading_active': true, 'downloaded_size': bytes};
    void update(Map<String, dynamic> data) =>
        engine.emit({'@type': 'updateFile', 'file': data});
    Future<void> drain() => Future<void>.delayed(Duration.zero);

    test('new active files displace idle records at the cache limit', () async {
      engine.row = _document();
      final view = await open();
      for (var id = 100; id < 2100; id++) {
        update(_file(id: id));
      }
      update(progress());
      await drain();
      expect(client.files, hasLength(2000));
      expect(client.activeDownloads.single.id, large.id);
      expect(client.files[large.id], same(client.activeDownloads.single));
      expect(await select(view, capacity: tight), isNull);
      expect(engine.count('downloadFile'), 0);
      update(_file(id: large.id, size: large.size));
      await drain();
      expect(client.activeDownloads, isEmpty);
      expect(await select(view, capacity: tight), isNotNull);
      expect(engine.count('downloadFile'), 1);
    });

    test(
      'a held live download reserves space until TDLib rejects it',
      () async {
        engine.row = _document();
        final view = await open();
        final held = client.download(large);
        final failure = expectLater(held, throwsStateError);
        final blocked = await select(view, capacity: tight);
        engine.downloads.single.completeError(StateError('rejected'));
        await failure;
        expect(blocked, isNull);
        expect(engine.count('downloadFile'), 1);
        expect(await select(view, capacity: tight), isNotNull);
        expect(engine.count('downloadFile'), 2);
      },
    );

    test('a download reply alone accounts for its remaining bytes', () async {
      engine.row = _document();
      final view = await open();
      final held = client.download(large);
      engine.downloads.single.complete(progress());
      await held;
      expect(client.activeDownloads.single.id, large.id);
      expect(await select(view, capacity: tight), isNull);
      update(progress(bytes: 512));
      await drain();
      expect(await select(view, capacity: tight), isNotNull);
      expect(client.activeDownloads.map((file) => file.id), [19, 8]);
    });

    test('an active update takes over a reservation only once', () async {
      engine.row = _document();
      final view = await open();
      final held = client.download(large);
      update(progress(bytes: 512));
      await drain();
      expect(await select(view, capacity: tight), isNotNull);
      engine.downloads.single.complete(progress(bytes: 1));
      await held;
      expect(client.files[large.id]?.downloadedBytes, 512);
      expect(engine.count('downloadFile'), 2);
    });

    test('a stop and retry retire the first pending reply', () async {
      final held = client.download(large);
      update(progress(bytes: 90));
      update(_file(id: large.id, size: large.size));
      await drain();
      expect(client.activeDownloads, isEmpty);
      final retry = client.download(large);
      engine.downloads.first.complete(progress(bytes: 123));
      await held;
      expect(client.activeDownloads, isEmpty);
      expect(engine.downloads, hasLength(2));
      engine.downloads.last.complete(progress(bytes: 10));
      await retry;
      expect(client.activeDownloads.single.downloadedBytes, 10);
    });

    test(
      'a second tap cannot issue a competing range for a held file',
      () async {
        final held = client.download(large);
        final duplicate = client.download(large);
        for (final answer in engine.downloads) {
          answer.complete(progress());
        }
        await Future.wait([held, duplicate]);
        final retry = client.download(large);
        if (!engine.downloads.last.isCompleted) {
          engine.downloads.last.complete(progress());
        }
        await retry;
        expect(engine.count('downloadFile'), 1);
      },
    );

    test(
      'a retired answer cannot charge a new login with reused IDs',
      () async {
        final held = client.download(large);
        final previous = client.bridgeLogin;
        for (final state in [
          'authorizationStateWaitPhoneNumber',
          'authorizationStateReady',
        ]) {
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': state},
          });
          await drain();
        }
        expect(client.bridgeLogin, isNotNull);
        expect(client.bridgeLogin, isNot(same(previous)));
        final fresh = client.download(large);
        engine.downloads.first.complete(progress(bytes: 99));
        await held;
        expect(client.files, isEmpty);
        engine.downloads.last.complete(progress(bytes: 2));
        await fresh;
        expect(client.activeDownloads.single.downloadedBytes, 2);
      },
    );

    test(
      'only an explicit download requests bytes, presentation needs a fresh second tap',
      () async {
        final view = await open();
        expect(engine.count('downloadFile'), 0);
        final downloaded = await select(view);
        await Future<void>.delayed(Duration.zero);
        expect(downloaded, isNotNull);
        expect(view.media.presenting(downloaded!), isFalse);
        final request = engine.requests.singleWhere(
          (r) => r['@type'] == 'downloadFile',
        );
        expect(request['file_id'], 8);
        expect(request['limit'], 512);
        expect(request['synchronous'], isFalse);
        expect(view.media.fileFor(view.rows.single, video: false)?.path, _path);
        expect(client.visibleMessage(10, 40), isNull);
        expect(engine.count('openMessageContent'), 0);
        final opened = (await select(view))!;
        expect(view.media.presenting(opened), isTrue);
        expect(engine.count('getMessage'), 2);
        expect(engine.count('downloadFile'), 1);
        expect(engine.count('openMessageContent'), 0);
        await view.media.presented(opened);
        await view.media.presented(opened);
        expect(engine.count('openMessageContent'), 1);
        expect(engine.count('viewMessages'), 0);
        engine.emit({'@type': 'updateFile', 'file': _file(path: 'other')});
        await Future<void>.delayed(Duration.zero);
        expect(view.media.presenting(opened), isFalse);
        expect(client.messagesOf(10).map((m) => m.id), [500]);
      },
    );

    test(
      'a video note requires an internal viewer and stays bound to its login',
      () async {
        engine.row = _media(kind: 'VideoNote', path: _path)
          ..['can_be_saved'] = false;
        final view = await open();
        expect(view.media.fileFor(view.rows.single, video: false), isNull);
        final selected = (await select(view))!;
        expect(view.media.presenting(selected), isTrue);
        client.retireSession();
        expect(view.media.presenting(selected), isFalse);
        await view.media.presented(selected);
        expect(engine.count('openMessageContent'), 0);
      },
    );

    for (final (outgoing, listened) in [
      (true, false),
      (false, true),
      (false, false),
    ]) {
      test(
        'voice receipts follow progress for outgoing=$outgoing listened=$listened',
        () async {
          engine.row =
              _media(kind: 'VoiceNote', path: _path, listened: listened)
                ..['is_outgoing'] = outgoing
                ..['can_be_saved'] = false;
          final view = await open();
          final selected = (await select(view))!;
          expect(engine.count('openMessageContent'), 0);
          await view.media.presented(selected);
          await view.media.presented(selected);
          expect(
            engine.count('openMessageContent'),
            outgoing || listened ? 0 : 1,
          );
          expect(engine.count('viewMessages'), 0);
          expect(engine.count('downloadFile'), 0);
        },
      );
    }

    test(
      'only an explicit bounded document can be stopped from this page',
      () async {
        engine.row = _document();
        final view = await open();
        final row = view.rows.single;
        final original = view.media.fileFor(row, video: false)!;
        expect(
          await select(
            view,
            capacity: (root) async {
              expect(root, client.filesDirectory);
              return const StorageCapacity(
                freeBytes: 512 << 20,
                totalBytes: 1024 << 20,
              );
            },
          ),
          isNotNull,
        );
        final activeFile = view.media.fileFor(row, video: false)!;
        expect(activeFile.downloading, isTrue);
        expect(engine.count('downloadFile'), 1);
        expect(
          await view.media.stop(row, original, stillCurrent: active),
          isFalse,
        );
        expect(
          await view.media.stop(row, activeFile, stillCurrent: () => false),
          isFalse,
        );
        expect(
          await view.media.stop(row, activeFile, stillCurrent: active),
          isTrue,
        );
        final stop = engine.requests.singleWhere(
          (r) => r['@type'] == 'cancelDownloadFile',
        );
        expect(stop['file_id'], 8);
        expect(stop['only_if_pending'], isFalse);
        client.retireSession();
        expect(
          await view.media.stop(row, activeFile, stillCurrent: active),
          isFalse,
        );
        expect(engine.count('cancelDownloadFile'), 1);
      },
    );

    test(
      'unknown, reserved and already committed space cannot fund a download',
      () async {
        engine.row = _document();
        final view = await open();
        for (final sample in [
          null,
          const StorageCapacity(freeBytes: 128 << 20, totalBytes: 256 << 20),
          const StorageCapacity(freeBytes: 256 << 20, totalBytes: 4096 << 20),
        ]) {
          expect(await select(view, capacity: (_) async => sample), isNull);
        }
        client.files[19] = const TgFile(
          id: 19,
          downloading: true,
          size: 128 << 20,
        );
        expect(
          await select(
            view,
            capacity: (_) async => const StorageCapacity(
              freeBytes: 256 << 20,
              totalBytes: 1024 << 20,
            ),
          ),
          isNull,
        );
        expect(engine.count('downloadFile'), 0);
      },
    );

    test(
      'an interrupted probe cannot download after reauthorization',
      () async {
        engine.row = _document();
        final view = await open();
        expect(
          await select(
            view,
            capacity: (_) async {
              client.retireSession();
              return const StorageCapacity(
                freeBytes: 512 << 20,
                totalBytes: 1024 << 20,
              );
            },
          ),
          isNull,
        );
        expect(engine.count('downloadFile'), 0);
      },
    );

    test(
      'two save grants still require the same unprotected chat and document',
      () async {
        engine.row = _document(path: _path);
        final view = await open();
        for (final bad in [
          {'@type': 'chat', 'id': 10, 'has_protected_content': true},
          {'@type': 'chat', 'id': 10},
          {'@type': 'chat', 'id': 11, 'has_protected_content': false},
          {'@type': 'error', 'id': 10, 'has_protected_content': false},
        ]) {
          engine.chat = bad;
          expect(await select(view), isNull);
        }
        engine.chat = {
          '@type': 'chat',
          'id': 10,
          'has_protected_content': false,
        };
        for (final bad in [
          _document(path: _path)..remove('can_be_saved'),
          _document(path: _path)..['can_be_saved'] = false,
          _document(path: _path, name: 'renamed.pdf'),
        ]) {
          engine.row = bad;
          expect(await select(view), isNull);
        }
        engine.row = _document(path: _path);
        final selected = (await select(view))!;
        expect(view.media.presenting(selected), isTrue);
        await view.media.presented(selected);
        expect(engine.count('openMessageContent'), 0);
        engine.emit({
          '@type': 'updateChatHasProtectedContent',
          'chat_id': 10,
          'has_protected_content': true,
        });
        engine.emit({
          '@type': 'updateChatHasProtectedContent',
          'chat_id': 10,
          'has_protected_content': false,
        });
        await Future<void>.delayed(Duration.zero);
        expect(view.media.presenting(selected), isFalse);
        expect(view.current, isFalse);
      },
    );

    test(
      'legacy, protected and misleading document names cannot be handed off',
      () async {
        for (final bad in [
          _document()..remove('can_be_saved'),
          _document()..['can_be_saved'] = false,
          _document(name: 'run.exe'),
          _document(name: '../report.pdf'),
          _document(name: 'name\u202e.pdf'),
          _document(name: 'report.pdf\n'),
        ]) {
          engine.row = bad;
          final view = await open();
          expect(view.media.fileFor(view.rows.single, video: false), isNull);
          view.close();
        }
      },
    );

    testWidgets(
      'a downloaded document requires confirmation before fresh authorization',
      (tester) async {
        engine.row = _document(path: _path);
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
          ),
        );
        await tester.pumpAndSettle();
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        await tester.tap(key('reply-context-500'));
        await tester.pumpAndSettle();
        final before = engine.count('getMessage');
        await tester.tap(key('context-file-40'));
        await tester.pumpAndSettle();
        expect(find.text('report.pdf'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
        expect(engine.count('getMessage'), before);
        await tester.tap(key('context-file-40'));
        await tester.pumpAndSettle();
        engine.row['can_be_saved'] = false;
        await tester.tap(key('history-external-confirm'));
        await tester.pumpAndSettle();
        expect(engine.count('getMessage'), before + 1);
        expect(engine.count('downloadFile'), 0);
        expect(engine.count('openMessageContent'), 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test('music requires a supported player and a current login', () async {
      engine.row = _media(kind: 'Audio', path: _path)..['can_be_saved'] = false;
      final view = await open();
      expect(view.media.fileFor(view.rows.single, video: true), isNull);
      final selected = (await select(view))!;
      expect(view.media.presenting(selected), isTrue);
      client.retireSession();
      expect(view.media.presenting(selected), isFalse);
      await view.media.presented(selected);
      expect(engine.count('openMessageContent'), 0);
    });

    test('a presentation cannot outlive an edit to uncached history', () async {
      engine.row = _media(path: _path);
      final view = await open();
      final selected = (await select(view))!;
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 40,
        'edit_date': 1790000100,
      });
      await Future<void>.delayed(Duration.zero);
      expect(view.media.presenting(selected), isFalse);
      await view.media.presented(selected);
      expect(engine.count('openMessageContent'), 0);
    });

    for (final change in [
      'logout',
      'dismiss',
      'covered',
      'hidden',
      'expired',
      'spoiler',
      'replaced',
      'secret',
      'deleted',
    ]) {
      test('a pending lookup cannot fetch after $change', () async {
        final view = await open();
        engine.release = Completer<void>();
        var visible = true;
        final pending = select(view, visible: () => visible);
        await engine.lookup.future;
        expect(await select(view), isNull);
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'dismiss':
            view.close();
          case 'covered':
            visible = false;
          case 'hidden':
            client.mods.hiddenWords = ['old'];
          case 'expired':
            engine.row = _media()
              ..['self_destruct_type'] = {
                '@type': 'messageSelfDestructTypeTimer',
              };
          case 'spoiler':
            engine.row = _media(spoiler: true);
          case 'replaced':
            engine.row = _media(file: 9);
          case 'secret':
            engine.row = _media(secret: true);
          case 'deleted':
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': 10,
              'message_ids': [40],
              'is_permanent': true,
            });
            await Future<void>.delayed(Duration.zero);
        }
        engine.release!.complete();
        expect(await pending, isNull);
        expect(engine.count('getMessage'), 1);
        expect(engine.count('downloadFile'), 0);
        expect(engine.count('openMessageContent'), 0);
        expect(engine.count('viewMessages'), 0);
      });
    }

    testWidgets('a historical voice note waits for play and retires on edit', (
      tester,
    ) async {
      engine.row = _media(kind: 'VoiceNote', path: _path);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
        ),
      );
      await tester.pumpAndSettle();
      final reads = engine.count('viewMessages');
      Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
      await tester.tap(key('reply-context-500'));
      await tester.pumpAndSettle();
      expect(find.byType(TelegramVoicePlayButton), findsNothing);
      await tester.tap(key('context-file-40'));
      await tester.pumpAndSettle();
      expect(find.byType(TelegramVoicePlayButton), findsOneWidget);
      expect(engine.count('openMessageContent'), 0);
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 40,
        'edit_date': 1790000100,
      });
      await tester.pumpAndSettle();
      expect(find.byType(TelegramVoicePlayButton), findsNothing);
      expect(engine.count('openMessageContent'), 0);
      expect(engine.count('viewMessages'), reads);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a distant reply loads only on tap and never opens while downloading',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
          ),
        );
        await tester.pumpAndSettle();
        final reads = engine.count('viewMessages');
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        await tester.tap(key('reply-context-500'));
        await tester.pumpAndSettle();
        final media = key('context-file-40');
        expect(engine.count('downloadFile'), 0);
        await tester.tap(media);
        await tester.pumpAndSettle();
        expect(engine.count('downloadFile'), 1);
        expect(find.byType(TelegramPhotoScreen), findsNothing);
        expect(engine.count('openMessageContent'), 0);
        await tester.tap(media);
        await tester.pumpAndSettle();
        expect(find.byType(TelegramPhotoScreen), findsOneWidget);
        // The fixture root is intentionally invalid, so no frame was decoded.
        expect(engine.count('openMessageContent'), 0);
        expect(engine.count('viewMessages'), reads);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
