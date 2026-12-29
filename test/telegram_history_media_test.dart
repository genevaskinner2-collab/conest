import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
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
  Completer<void>? release;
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
      case 'getMessage':
        requests.add(request);
        if (!lookup.isCompleted) lookup.complete();
        await release?.future;
        return row;
      case 'downloadFile':
        requests.add(request);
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
  test(
    'M30 numeric history slot policy rejects mismatches and invalid sizes',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) {
        expect(TelegramPolicy.nativeHistoryMedia, mode == '1');
        expect(TelegramPolicy.nativeHistoryAudio, mode == '1');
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
    }) {
      final row = view.rows.single;
      final file = view.media.fileFor(row, video: true, audio: true)!;
      return view.media.select(
        row,
        file,
        video: true,
        audio: true,
        stillCurrent: visible ?? active,
      );
    }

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
