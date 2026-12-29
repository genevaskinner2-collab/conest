import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_photo_album.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_attachment.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer');
  }
  String change = '';
  final albums = <Map<String, Object?>>[];
  final bytes = <int, List<int>>{};
  final finishes = <Map<String, Object?>>[];
  final started = Completer<void>();
  Completer<void>? release;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getUser':
        return {
          '@type': 'user',
          'id': 2,
          'have_access': true,
          'type': {'@type': 'userTypeRegular'},
          'paid_message_star_count': change == 'paid' ? 1 : 0,
        };
      case 'getChat':
        return {
          ...chats[2]!,
          if (change == 'changed') 'title': 'New name',
          'permissions': {
            '@type': 'chatPermissions',
            'can_send_basic_messages': true,
            'can_send_photos': change != 'deny',
          },
        };
      case 'sendMessageAlbum':
        albums.add(request);
        final content = request['input_message_contents'] as List;
        if (change == 'timeout') throw TimeoutException('fixture');
        final messages = [
          for (int i = 0; i < content.length; i++)
            {
              ...FakeTdEngine.message(
                id: change == 'duplicate' ? 10 : 10 + i,
                chatId: change == 'other' && i == 0 ? 4 : 2,
                sender: 1,
                outgoing: true,
                content: {'@type': 'messagePhoto'},
              ),
              'media_album_id': change == 'split' && i == 1
                  ? '88'
                  : '-900000000000001',
              'sending_state': {
                '@type': change == 'partial' && i == 0
                    ? 'messageSendingStateFailed'
                    : 'messageSendingStatePending',
              },
            },
        ];
        for (int i = content.length - 1; i >= 0; i--) {
          final input = content[i]['photo']['photo'];
          emit({
            '@type': 'updateFileGenerationStart',
            'conversion': input['conversion'],
            'generation_id': '${i + 1}',
            'original_path': '/must/not/read',
            'destination_path': '/must/not/write',
          });
        }
        if (change == 'missing') messages.removeLast();
        return {'@type': 'messages', 'total_count': 0, 'messages': messages};
      case 'writeGeneratedFilePart':
        final id = int.parse(request['generation_id'] as String);
        final data = base64Decode(request['data'] as String);
        final target = bytes.putIfAbsent(id, () => []);
        expect(request['offset'], target.length);
        expect(data.length, lessThanOrEqualTo(32768));
        target.addAll(data);
        if (!started.isCompleted) started.complete();
        await release?.future;
        return {'@type': change == 'write' && id == 1 ? 'error' : 'ok'};
      case 'finishFileGeneration':
        finishes.add(request);
        return {'@type': 'ok'};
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
      identical(value, client) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback cb) => client.addListener(cb);
  @override
  void removeListener(VoidCallback cb) => client.removeListener(cb);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
  bool denySecond = false;
  final copies = <File>[];
  @override
  String outgoingFileName(String name) => 'clean-$name';
  @override
  Future<String?> withoutFileMetadata(
    String path,
    String name, {
    bool acceptPartial = false,
  }) async {
    if (denySecond && copies.length == 1) throw FileMetadataException(name);
    final copy = await File(path).copy('$path.cleaned');
    copies.add(copy);
    return copy.path;
  }
}

void main() {
  test('M30 album policy requires bounded complete membership', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPhotoAlbum.native, mode == '1');
    const slot = (300, 32, 12, 0, 0, 0);
    for (final n in [0, 1, 2, 10, 11]) {
      expect(
        TelegramPhotoAlbum.check(List.filled(n, slot), response: false),
        n >= 2 && n <= 10 ? TelegramDelivery.pending : TelegramDelivery.invalid,
      );
    }
    for (final invalid in [
      (0, 10, 10, 0, 0, 0),
      (10 * 1024 * 1024 + 1, 10, 10, 0, 0, 0),
      (1, 0, 10, 0, 0, 0),
      (1, 10, 10001, 0, 0, 0),
      (1, 10, 10, 1, 0, 0),
    ]) {
      expect(
        TelegramPhotoAlbum.check([slot, invalid], response: false),
        TelegramDelivery.invalid,
      );
    }
    expect(
      TelegramPhotoAlbum.check([
        (22, 33, 44, 55, 66, 3),
        (22, 33, 44, 56, 66, 3),
      ], response: true),
      TelegramDelivery.sent,
    );
  });

  group('M30 staged Telegram photo albums', () {
    late Directory temporary;
    late _Engine engine;
    late TelegramClient client;
    late _Owner owner;
    late List<File> files;
    final bytes = [List.filled(70000, 77), List.filled(40321, 88)];
    bool active() => true;
    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('tg-album-');
      addTearDown(() => temporary.delete(recursive: true));
      files = [
        for (final (i, data) in bytes.indexed)
          await File('${temporary.path}/$i.jpg').writeAsBytes(data),
      ];
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fixture',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      owner = _Owner(client);
      await client.start();
      await Future<void>.delayed(Duration.zero);
    });
    Future<TelegramDelivery?> run({bool alter = false}) async {
      TelegramDelivery? result;
      await withTelegramPhotoAlbum(
        controller: owner,
        selected: [
          for (final (i, file) in files.indexed)
            (path: file.path, name: '$i.jpg'),
        ],
        current: active,
        consent: (_, _) async => false,
        dimensions: (_) async => (width: 30, height: 40),
        submit: (photos) async {
          expect(owner.copies.every((file) => file.existsSync()), isTrue);
          final item = TelegramAlbumReview.prepare(
            client,
            client.chats[2]!,
            photos,
          )!;
          expect(item.names, ['clean-0.jpg', 'clean-1.jpg']);
          if (alter) await owner.copies.last.writeAsString('changed');
          result = await item.sendConfirmed(stillCurrent: active);
          expect(
            await item.sendConfirmed(stillCurrent: active),
            TelegramDelivery.failed,
          );
        },
      );
      return result;
    }

    Future<void> clean() async {
      for (final copy in owner.copies) {
        expect(await copy.exists(), isFalse);
      }
      for (final (i, file) in files.indexed) {
        expect(await file.readAsBytes(), bytes[i]);
      }
    }

    test(
      'out-of-order generation uses only the selected handles and keeps drafts',
      () async {
        final draft = client.saveDraft(client.bridgeLogin!, 2, 'My draft');
        expect(await run(), TelegramDelivery.pending);
        final request = engine.albums.single;
        expect(request['chat_id'], 2);
        expect(request['reply_to'], isNull);
        expect((request['options'] as Map)['paid_message_star_count'], 0);
        final slots = request['input_message_contents'] as List;
        expect(slots, hasLength(2));
        final tokens = <String>{};
        for (final (i, slot) in slots.indexed) {
          expect(slot['@type'], 'inputMessagePhoto');
          expect(slot['caption']['text'], '');
          expect(slot['show_caption_above_media'], false);
          final input = slot['photo']['photo'];
          expect(input['@type'], 'inputFileGenerated');
          expect(input['original_path'], 'clean-$i.jpg');
          expect(tokens.add(input['conversion'] as String), isTrue);
          expect(engine.bytes[i + 1], bytes[i]);
        }
        expect(engine.finishes, hasLength(2));
        expect(engine.finishes.every((r) => r['error'] == null), isTrue);
        expect(client.draftOf(2), same(draft));
        await clean();
      },
    );

    test(
      'denial of the second photo releases the earlier clean copy',
      () async {
        owner.denySecond = true;
        expect(await run(), isNull);
        expect(owner.copies, hasLength(1));
        expect(engine.albums, isEmpty);
        await clean();
      },
    );

    for (final change in [
      'changed',
      'deny',
      'paid',
      'alter',
      'missing',
      'other',
      'split',
      'duplicate',
      'partial',
      'write',
      'timeout',
    ]) {
      test('no automatic retry after $change', () async {
        engine.change = change;
        final blocked = const {
          'changed',
          'deny',
          'paid',
          'alter',
        }.contains(change);
        expect(
          await run(alter: change == 'alter'),
          blocked ? TelegramDelivery.failed : TelegramDelivery.invalid,
        );
        expect(engine.albums.length, blocked ? 0 : 1);
        await clean();
      });
    }
    for (final event in ['stop', 'logout', 'revoke']) {
      test(
        'stopped generation with pending writes on $event releases both copies',
        () async {
          engine.release = Completer<void>();
          final pending = run();
          await engine.started.future;
          switch (event) {
            case 'logout':
              client.retireSession();
            case 'stop':
              engine.emit({
                '@type': 'updateFileGenerationStop',
                'generation_id': '1',
              });
            case 'revoke':
              engine.emit({
                '@type': 'updateChatPermissions',
                'chat_id': 2,
                'permissions': {'can_send_photos': false},
              });
          }
          expect(await pending, TelegramDelivery.invalid);
          engine.release!.complete();
          await Future<void>.delayed(Duration.zero);
          expect(engine.albums, hasLength(1));
          await clean();
        },
      );
    }

    testWidgets('a retired photo picker cannot attach to a new login', (
      tester,
    ) async {
      const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
      final gate = Completer<Object?>();
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        request,
      ) {
        calls.add(request);
        return gate.future;
      });
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: owner, chatId: 2),
        ),
      );
      await tester.pumpAndSettle();
      Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
      await tester.tap(key('send-options'));
      await tester.pumpAndSettle();
      await tester.tap(key('send-album'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'image');
      expect(calls.single.arguments['allowMultipleSelection'], true);
      client.retireSession();
      gate.complete([
        for (final file in files)
          {'path': file.path, 'name': file.uri.pathSegments.last, 'size': 10},
      ]);
      await tester.pumpAndSettle();
      expect(owner.copies, isEmpty);
      expect(engine.albums, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
