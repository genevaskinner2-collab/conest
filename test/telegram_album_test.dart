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
  Completer<void>? captionGate;
  Object? captionLimit = '1024';

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getOption' when request['name'] == 'message_caption_length_max':
        requests.add(request);
        await captionGate?.future;
        return {'@type': 'optionValueInteger', 'value': captionLimit};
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
                content: {
                  '@type': 'messagePhoto',
                  'caption':
                      (change == 'differentCaption' && i == 0 ||
                          change == 'repeatCaption' && i == 1)
                      ? {'@type': 'formattedText', 'text': 'Unexpected'}
                      : content[i]['caption'],
                },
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
    const plugin = '''
    {"id":"album","name":"Album","permissions":["editOutgoing"],"rules":[
      {"do":"block","contains":"private:"},
      {"do":"replace","from":"typo","to":"correct"}]}
    ''';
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
    Future<TelegramDelivery?> run({
      bool alter = false,
      String? caption,
      void Function()? beforeConfirm,
    }) async {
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
          final base = TelegramAlbumReview.prepare(
            client,
            client.chats[2]!,
            photos,
          )!;
          final item = caption == null
              ? base
              : (await base.reviewCaption(caption, stillCurrent: active))!;
          if (caption != null) {
            expect(
              await base.sendConfirmed(stillCurrent: active),
              TelegramDelivery.failed,
            );
          }
          expect(item.names, ['clean-0.jpg', 'clean-1.jpg']);
          if (alter) await owner.copies.last.writeAsString('changed');
          beforeConfirm?.call();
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

    Finder albumControl(String key) => find.byKey(ValueKey('telegram-$key'));

    void expectCaption(String caption) {
      final slots = engine.albums.single['input_message_contents'] as List;
      expect(slots, hasLength(2));
      expect(slots.first['caption'], {
        '@type': 'formattedText',
        'text': caption,
      });
      expect(slots.last['caption'], {'@type': 'formattedText', 'text': ''});
      expect(
        slots.every((slot) => slot['show_caption_above_media'] == false),
        isTrue,
      );
    }

    Future<void> waitFor(WidgetTester tester, bool Function() ready) async {
      // Real local files and the engine's image decoder complete outside the
      // widget clock. Let them make progress without advancing a slow upload.
      for (var i = 0; i < 80 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(ready(), isTrue);
      await tester.pumpAndSettle();
    }

    Future<void> pickAlbum(WidgetTester tester, {required bool canary}) async {
      final pixel = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
        '+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      for (final file in files) {
        file.writeAsBytesSync(pixel);
      }
      const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => [
          for (final file in files)
            {
              'path': file.path,
              'name': file.uri.pathSegments.last,
              'size': pixel.length,
            },
        ],
      );
      client.saveDraft(client.bridgeLogin!, 2, 'Independent draft');
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            controller: owner,
            chatId: 2,
            canaryFeatures: canary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(albumControl('send-options'));
      await tester.pumpAndSettle();
      await tester.tap(albumControl('send-album'));
      await tester.pumpAndSettle();
      await waitFor(
        tester,
        () => albumControl('album-confirm').evaluate().isNotEmpty,
      );
      expect(albumControl('album-confirm'), findsOneWidget);
      expect(owner.copies, hasLength(2));
    }

    for (final canary in [false, true]) {
      testWidgets('M30 album caption review and cancel (canary=$canary)', (
        tester,
      ) async {
        await pickAlbum(tester, canary: canary);
        final caption = albumControl('album-caption');
        expect(caption, canary ? findsOneWidget : findsNothing);
        if (canary) {
          expect(tester.widget<TextField>(caption).controller!.text, isEmpty);
          await tester.enterText(caption, 'Album text');
          await tester.pumpAndSettle();
          expect(albumControl('album-confirm'), findsNothing);
          await tester.tap(albumControl('album-review'));
          await tester.pumpAndSettle();
          expect(find.text('Album text'), findsOneWidget);
          expect(albumControl('album-confirm'), findsOneWidget);
        }
        await tester.tap(
          find.text(
            AppLocalizations.of(
              tester.element(albumControl('album-confirm')),
            ).actionCancel,
          ),
        );
        await tester.pumpAndSettle();
        await waitFor(
          tester,
          () => owner.copies.every((file) => !file.existsSync()),
        );
        expect(client.draftOf(2)!.text, 'Independent draft');
        expect(engine.albums, isEmpty);
        expect(owner.copies.every((file) => !file.existsSync()), isTrue);
      });
    }

    testWidgets('M30 album caption review filters, edits and sends once', (
      tester,
    ) async {
      await pickAlbum(tester, canary: true);
      expect(client.mods.install(plugin), isTrue);
      final caption = albumControl('album-caption');
      final review = albumControl('album-review');
      final confirm = albumControl('album-confirm');
      final preview = albumControl('album-preview');
      final retainedSend = tester.widget<FilledButton>(confirm).onPressed!;
      await tester.enterText(caption, 'private: text');
      await tester.pumpAndSettle();
      retainedSend();
      await tester.tap(review);
      await tester.pumpAndSettle();
      expect(find.text('A message filter blocked this draft.'), findsOneWidget);
      expect(confirm, findsNothing);
      expect(
        engine.requests.where((r) => r['name'] == 'message_caption_length_max'),
        isEmpty,
      );
      await tester.enterText(caption, 'typo');
      await tester.pumpAndSettle();
      final retainedReview = tester.widget<FilledButton>(review).onPressed!;
      await tester.tap(review);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(preview).data, 'correct');
      retainedReview();
      await tester.pumpAndSettle();
      expect(engine.albums, isEmpty);
      await tester.tap(albumControl('album-edit'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(caption).controller!.text, 'typo');
      await tester.enterText(caption, 'typo again');
      await tester.pumpAndSettle();
      await tester.tap(review);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(preview).data, 'correct again');
      await tester.tap(confirm);
      await tester.pump();
      await waitFor(
        tester,
        () => owner.copies.every((file) => !file.existsSync()),
      );
      expectCaption('correct again');
      expect(engine.finishes, hasLength(2));
      expect(client.draftOf(2)!.text, 'Independent draft');
    });

    testWidgets('M30 album caption validates the filtered account limit', (
      tester,
    ) async {
      await pickAlbum(tester, canary: true);
      expect(client.mods.install(plugin), isTrue);
      final caption = albumControl('album-caption');
      final review = albumControl('album-review');
      await tester.enterText(caption, 'typo');
      await tester.pumpAndSettle();
      for (final invalid in ['01', 0, null]) {
        engine.captionLimit = invalid;
        await tester.tap(review);
        await tester.pumpAndSettle();
        expect(albumControl('album-confirm'), findsNothing);
        expect(tester.widget<TextField>(caption).controller!.text, 'typo');
      }
      engine.captionLimit = '2';
      await tester.tap(review);
      await tester.pumpAndSettle();
      expect(find.text('Caption · 7 / 2'), findsOneWidget);
      expect(albumControl('album-confirm'), findsNothing);
      await tester.enterText(caption, 'ok');
      await tester.pumpAndSettle();
      await tester.tap(review);
      await tester.pumpAndSettle();
      expect(albumControl('album-confirm'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await waitFor(
        tester,
        () => owner.copies.every((file) => !file.existsSync()),
      );
      expect(client.draftOf(2)!.text, 'Independent draft');
      expect(engine.albums, isEmpty);
    });

    for (final retire in [false, true]) {
      testWidgets('M30 album caption ignores late review (logout=$retire)', (
        tester,
      ) async {
        await pickAlbum(tester, canary: true);
        engine.captionGate = Completer<void>();
        await tester.enterText(albumControl('album-caption'), 'Old caption');
        await tester.pumpAndSettle();
        await tester.tap(albumControl('album-review'));
        await tester.pump();
        expect(
          engine.requests.where(
            (r) => r['name'] == 'message_caption_length_max',
          ),
          hasLength(1),
        );
        if (retire) {
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': 'authorizationStateClosed'},
          });
          await tester.pump();
          expect(client.bridgeLogin, isNull);
        } else {
          await tester.binding.handlePopRoute();
        }
        engine.captionGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text('Old caption'), findsNothing);
        expect(albumControl('album-confirm'), findsNothing);
        if (retire) await tester.binding.handlePopRoute();
        await waitFor(
          tester,
          () => owner.copies.every((file) => !file.existsSync()),
        );
        expect(engine.albums, isEmpty);
        if (!retire) expect(client.draftOf(2)!.text, 'Independent draft');
      });
    }

    test('M30 album caption counts supplementary characters once', () async {
      engine.captionLimit = '1';
      expect(await run(caption: ' 🌙 '), TelegramDelivery.pending);
      expectCaption('🌙');
      await clean();
    });

    test('M30 album caption rechecks outgoing rules at confirmation', () async {
      final draft = client.saveDraft(client.bridgeLogin!, 2, 'My draft');
      expect(
        await run(
          caption: 'typo',
          beforeConfirm: () => expect(client.mods.install(plugin), isTrue),
        ),
        TelegramDelivery.failed,
      );
      expect(engine.albums, isEmpty);
      expect(engine.bytes, isEmpty);
      expect(client.draftOf(2), same(draft));
      await clean();
    });

    for (final change in ['differentCaption', 'repeatCaption']) {
      test('M30 album caption rejects $change without resend', () async {
        engine.change = change;
        expect(await run(caption: 'Reviewed'), TelegramDelivery.invalid);
        expectCaption('Reviewed');
        await clean();
      });
    }

    test(
      'out-of-order generation uses only the selected handles and keeps drafts',
      () async {
        final draft = client.saveDraft(client.bridgeLogin!, 2, 'My draft');
        expect(await run(), TelegramDelivery.pending);
        expect(
          engine.requests.where(
            (r) => r['name'] == 'message_caption_length_max',
          ),
          isEmpty,
        );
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
