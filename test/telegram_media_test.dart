import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_rules.dart';
import 'package:conest/src/telegram/telegram_search.dart';
import 'package:conest/src/telegram/telegram_video.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      2,
      'Dialog',
      messages: [
        FakeTdEngine.message(
          id: 8,
          chatId: 2,
          sender: 1,
          outgoing: true,
          content: {
            '@type': 'messagePhoto',
            'show_caption_above_media': true,
            'caption': {'text': 'Original'},
            'photo': {
              'sizes': [
                {
                  'photo': {'id': 42, 'size': 3000},
                },
              ],
            },
          },
        ),
      ],
    );
  }

  bool wrongChat = false;
  Completer<void>? permission;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'getMessageProperties' && permission != null) {
      await permission!.future;
    }
    if (request['@type'] == 'editMessageCaption') {
      requests.add(request);
      final original = history[2]!.first;
      return {
        ...original,
        'content': {
          ...original['content'] as Map,
          'caption': request['caption'],
          'show_caption_above_media': request['show_caption_above_media'],
        },
      };
    }
    if (request['@type'] == 'sendMessage' && wrongChat) {
      requests.add(request);
      return FakeTdEngine.message(id: 1, chatId: 3, outgoing: true);
    }
    return super.send(request, timeout: timeout);
  }
}

List<int> _box(String tag, List<int> data, {bool extended = false}) {
  final header = ByteData(extended ? 16 : 8);
  header.setUint32(0, extended ? 1 : data.length + 8);
  if (extended) header.setUint64(8, data.length + 16);
  final bytes = header.buffer.asUint8List();
  bytes.setRange(4, 8, tag.codeUnits);
  return [...bytes, ...data];
}

final _ftyp = _box('ftyp', [...'mp42'.codeUnits, 0, 0, 0, 0]);
final _mdat = _box('mdat', [0, 0, 0, 1]);

List<int> _movie({
  bool rotate = false,
  bool extended = false,
  bool audio = false,
  bool duplicate = false,
  int scale = 1000,
  int ticks = 2050,
  int width = 720,
  bool enabled = true,
}) {
  final time = ByteData(extended ? 112 : 100);
  if (extended) {
    time.setUint8(0, 1);
    time.setUint32(20, scale);
    time.setUint64(24, ticks);
  } else {
    time.setUint32(12, scale);
    time.setUint32(16, ticks);
  }
  final header = ByteData(extended ? 96 : 84);
  final at = extended ? 52 : 40;
  header.setUint8(0, extended ? 1 : 0);
  header.setUint8(3, enabled ? 1 : 0);
  if (rotate) {
    header.setInt32(at + 4, 65536);
    header.setInt32(at + 12, -65536);
  } else {
    header.setInt32(at, 65536);
    header.setInt32(at + 16, 65536);
  }
  header.setUint32(at + 32, 1 << 30);
  header.setUint16(at + 36, width);
  header.setUint16(at + 40, 1280);
  final handler = _box('hdlr', [
    ...List.filled(8, 0),
    ...(audio ? 'soun' : 'vide').codeUnits,
  ]);
  final track = _box('trak', [
    ..._box('tkhd', header.buffer.asUint8List()),
    ..._box('mdia', handler),
  ]);
  return _box('moov', [
    ..._box('mvhd', time.buffer.asUint8List(), extended: extended),
    ...track,
    if (duplicate) ...track,
  ], extended: extended);
}

Future<File> _video(List<int> data) async {
  final dir = await Directory.systemTemp.createTemp('tg-video-');
  addTearDown(() => dir.delete(recursive: true));
  return File('${dir.path}/clip.mp4').writeAsBytes(data);
}

void main() {
  test('M30 send results require exact outgoing chat and pending local ID', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramDelivery.native, mode == '1');
    final message = FakeTdEngine.message(id: 17, chatId: -7, outgoing: true);
    expect(TelegramDelivery.check(-7, message), TelegramDelivery.sent);
    message['sending_state'] = {'@type': 'messageSendingStatePending'};
    expect(
      TelegramDelivery.check(-7, message, earlyFailures: {18: true}),
      TelegramDelivery.pending,
    );
    expect(
      TelegramDelivery.check(-7, message, earlyFailures: {17: false}),
      TelegramDelivery.sent,
    );
    expect(
      TelegramDelivery.check(-7, message, earlyFailures: {17: true}),
      TelegramDelivery.failed,
    );
    for (final change in [
      {'chat_id': 7},
      {'id': -1},
      {'id': '0x11'},
      {'is_outgoing': false},
      {
        'sending_state': {'@type': 'future_send_state'},
      },
    ]) {
      expect(
        TelegramDelivery.check(-7, {...message, ...change}),
        TelegramDelivery.invalid,
      );
    }
  });

  group('M30 Telegram media', () {
    late _Engine engine;
    late TelegramClient client;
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
      await client.loadOlder(2);
    });

    group('M30 outgoing rules', () {
      const source = '''{
        "id":"caption","name":"Caption","permissions":["editOutgoing","commands"],
        "rules":[
          {"do":"block","contains":"private:"},
          {"do":"replace","from":"typo","to":"correct"},
          {"do":"command","name":"hello","insert":"Good morning"}
        ]
      }''';

      test('caption checks use the selected backend', () {
        final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
        if (mode != null) expect(TelegramRules.native, mode == '1');
      });

      for (final photo in [false, true]) {
        test(
          'blocked captions preserve drafts before upload (photo=$photo)',
          () async {
            expect(client.mods.install(source), isTrue);
            final draft = client.saveDraft(
              client.bridgeLogin!,
              2,
              'Private: draft',
            )!;
            final before = engine.requests.length;
            await expectLater(
              client.sendFile(
                2,
                '/synthetic/file',
                photo: photo ? (width: 100, height: 100) : null,
                caption: draft.text,
                draft: draft,
              ),
              throwsStateError,
            );
            expect(engine.requests, hasLength(before));
            expect(client.draftOf(2), same(draft));
            expect(draft.submitting, isFalse);
          },
        );
      }

      test(
        'blocked caption edits do not ask for permission or prevent removal',
        () async {
          expect(client.mods.install(source), isTrue);
          final before = engine.requests.length;
          await expectLater(
            client.edit(2, 8, 'Private: text'),
            throwsStateError,
          );
          expect(engine.requests, hasLength(before));
          await client.edit(2, 8, '');
          expect((engine.requests.last['caption'] as Map)['text'], '');
        },
      );

      test('a new rule can still stop a pending caption edit', () async {
        final held = engine.permission = Completer<void>();
        final pending = client.edit(2, 8, 'private: draft');
        expect(client.mods.install(source), isTrue);
        held.complete();
        await expectLater(pending, throwsStateError);
        expect(
          engine.requests.where((r) => r['@type'] == 'editMessageCaption'),
          isEmpty,
        );
      });

      test('caption replacements apply once to uploads and edits', () async {
        expect(client.mods.install(source), isTrue);
        await client.edit(2, 8, 'my typo');
        final edit = engine.requests.singleWhere(
          (r) => r['@type'] == 'editMessageCaption',
        );
        expect((edit['caption'] as Map)['text'], 'my correct');
        expect(edit['show_caption_above_media'], isTrue);
        await client.sendFile(2, '/synthetic/file', caption: 'typo');
        final send = engine.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        final content = send['input_message_content'] as Map;
        expect((content['caption'] as Map)['text'], 'correct');
      });

      for (final bot in [true, false]) {
        test('caption commands respect bot status (bot=$bot)', () async {
          expect(client.mods.install(source), isTrue);
          if (bot) client.botUsers.add(client.chats[2]!.userId);
          await client.sendFile(
            2,
            '/synthetic/file',
            caption: '/hello friends',
          );
          final send = engine.requests.singleWhere(
            (r) => r['@type'] == 'sendMessage',
          );
          final content = send['input_message_content'] as Map;
          expect(
            (content['caption'] as Map)['text'],
            bot ? '/hello friends' : 'Good morning friends',
          );
        });
      }

      test('a new replacement cannot change the approved upload', () async {
        final draft = client.saveDraft(client.bridgeLogin!, 2, 'typo')!;
        await expectLater(
          client.sendFile(
            2,
            '/synthetic/file',
            draft: draft,
            caption: draft.text,
            stillCurrent: () => client.mods.install(source),
          ),
          throwsA(isA<TelegramFilterBlocked>()),
        );
        expect(
          engine.requests.where((r) => r['@type'] == 'sendMessage'),
          isEmpty,
        );
        expect(client.draftOf(2), same(draft));
        expect(draft.submitting, isFalse);
      });

      test('a changed caption after picker review cannot be sent', () async {
        final approved = client.filteredEditOrCaption(client.chats[2]!, 'typo');
        expect(client.mods.install(source), isTrue);
        await expectLater(
          client.sendFile(
            2,
            '/synthetic/file',
            caption: 'typo',
            reviewedCaption: approved,
          ),
          throwsA(isA<TelegramFilterBlocked>()),
        );
        expect(
          engine.requests.where((r) => r['@type'] == 'sendMessage'),
          isEmpty,
        );
      });

      test(
        'empty captions stay empty even when a plugin is installed',
        () async {
          expect(client.mods.install(source), isTrue);
          await client.sendFile(2, '/synthetic/file');
          final request = engine.requests.singleWhere(
            (r) => r['@type'] == 'sendMessage',
          );
          final content = request['input_message_content'] as Map;
          expect((content['caption'] as Map)['text'], '');
        },
      );
    });

    test(
      'photo sends use a nested inputPhoto, preserve caption and reply',
      () async {
        await client.sendFile(
          2,
          '/synthetic/a.jpg',
          photo: (width: 480, height: 240),
          caption: 'Bird',
          replyTo: 8,
        );
        final send = engine.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        final content = send['input_message_content'] as Map;
        expect((send['reply_to'] as Map)['message_id'], 8);
        expect(content['@type'], 'inputMessagePhoto');
        expect(content.containsKey('document'), isFalse);
        expect((content['caption'] as Map)['text'], 'Bird');
        expect(content['photo'], {
          '@type': 'inputPhoto',
          'photo': {'@type': 'inputFileLocal', 'path': '/synthetic/a.jpg'},
          'added_sticker_file_ids': [],
          'width': 480,
          'height': 240,
        });
        await Future<void>.delayed(Duration.zero);
      },
    );

    test(
      'MP4 preserves display rotation, duration, caption and reply',
      () async {
        final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
        if (mode != null) expect(TelegramVideo.native, mode == '1');
        final file = await _video([
          ..._ftyp,
          ..._movie(extended: true, rotate: true),
          ..._mdat,
        ]);
        final video = await TelegramVideo.inspect(file.path);
        await client.sendFile(
          2,
          file.path,
          video: video,
          caption: 'Clip',
          replyTo: 8,
        );
        final send = engine.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        expect((send['reply_to'] as Map)['message_id'], 8);
        final content = send['input_message_content'] as Map;
        expect(content['@type'], 'inputMessageVideo');
        expect(content['video'], {
          '@type': 'inputVideo',
          'video': {'@type': 'inputFileLocal', 'path': file.path},
          'start_timestamp': 0,
          'duration': 3,
          'width': 1280,
          'height': 720,
          'supports_streaming': true,
          'added_sticker_file_ids': [],
        });
        expect((content['caption'] as Map)['text'], 'Clip');
        expect(content.containsKey('document'), isFalse);
        await expectLater(
          client.sendFile(2, 'other.mp4', video: video),
          throwsArgumentError,
        );
        await expectLater(
          client.sendFile(
            2,
            file.path,
            video: video,
            photo: (width: 8, height: 8),
          ),
          throwsArgumentError,
        );
        expect(
          engine.requests.where((r) => r['@type'] == 'sendMessage'),
          hasLength(1),
        );
      },
    );

    test(
      'MP4 handles a trailing movie header and rejects invalid boxes',
      () async {
        final file = await _video([..._ftyp, ..._mdat, ..._movie()]);
        final info = await TelegramVideo.inspect(file.path);
        expect(
          (info.width, info.height, info.seconds, info.streamable),
          (720, 1280, 3, false),
        );
        final movie = _movie();
        for (final content in [
          _movie(scale: 0),
          _movie(ticks: 0),
          _movie(ticks: 0xffffffff),
          _movie(audio: true),
          _movie(duplicate: true),
          _movie(enabled: false),
          _movie(width: 30000),
          movie.sublist(0, movie.length - 1),
          [...movie, ...movie],
          [...movie, ..._box('moof', [])],
          _box('moov', [0, 0, 0, 1, 1, 2, 3, 4, ...List.filled(8, 255)]),
          [...movie, ...List.filled(256, _box('free', [])).expand((x) => x)],
        ]) {
          await file.writeAsBytes([..._ftyp, ..._mdat, ...content]);
          await expectLater(
            TelegramVideo.inspect(file.path),
            throwsFormatException,
          );
        }
      },
    );

    const videoNote = {
      '@type': 'messageVideoNote',
      'is_viewed': false,
      'is_secret': false,
      'video_note': {
        '@type': 'videoNote',
        'video': {
          'id': 64,
          'size': 3000,
          'local': {
            'is_downloading_completed': true,
            'path': '/fixtures/video-note.mp4',
          },
        },
      },
    };

    test('video notes hide secret, unknown and expiring files', () {
      for (final secret in [true, null, 'false', 0]) {
        final content = TgContent.parse({...videoNote, 'is_secret': secret});
        expect(content.file, isNull);
        expect(content.secret, isTrue);
      }
      final target = TgMessage.parse({
        ...FakeTdEngine.message(id: 9, chatId: 2, content: videoNote),
        'self_destruct_type': {'@type': 'messageSelfDestructTypeImmediately'},
      })!;
      expect(target.content.file, isNull);
      expect(
        target.copyWith(content: TgContent.parse(videoNote)).content.file,
        isNull,
      );
    });

    test('video notes use local playback and exact viewed updates', () async {
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 9, chatId: 2, content: videoNote),
      });
      await Future<void>.delayed(Duration.zero);
      final chat = client.chats[2]!..hasProtectedContent = true;
      final target = client.visibleMessage(2, 9)!;
      expect(target.content.kind, TgContentKind.videoNote);
      expect(target.content.file?.id, 64);
      expect(target.content.viewed, isFalse);
      expect(target.content.supportsCaption, isFalse);
      expect(chat.access(target).fetch, isFalse);
      final access = chat.access(target, videoViewer: true);
      expect(access.fetch, isTrue);
      expect(access.external, isFalse);
      expect(access.forward, isFalse);
      final found = <TgMessage>[];
      TelegramSearch.append(
        found,
        client.messagesOf(2),
        '',
        TelegramSearchFilter.videos,
      );
      expect(found.single.id, 9);
      final opened = engine.requests.where(
        (r) => r['@type'] == 'openMessageContent',
      );
      expect(opened, isEmpty);
      await client.videoOpened(target);
      expect(opened.single, {
        '@type': 'openMessageContent',
        'chat_id': 2,
        'message_id': 9,
      });
      engine.emit({
        '@type': 'updateMessageContentOpened',
        'chat_id': 2,
        'message_id': 9,
      });
      await Future<void>.delayed(Duration.zero);
      final updated = client.visibleMessage(2, 9)!;
      expect(updated.content.viewed, isTrue);
      expect(updated.content.listened, isNull);
      expect(client.hasCurrentTarget(target), isTrue);
      await client.videoOpened(target);
      await client.videoOpened(updated);
      expect(opened, hasLength(1));
    });

    test('secret and self-destructing videos expose no download', () {
      final ordinary = {
        '@type': 'messageVideo',
        'video': {
          'file_name': 'clip.mp4',
          'video': {'id': 2, 'size': 200},
        },
      };
      final content = TgContent.parse(ordinary);
      expect(content.file?.id, 2);
      expect(TgContent.parse({...ordinary, 'is_secret': true}).file, isNull);
      final target = TgMessage.parse({
        ...FakeTdEngine.message(id: 42, chatId: 10, content: ordinary),
        'self_destruct_type': {'@type': 'messageSelfDestructTypeImmediately'},
      })!;
      expect(target.content.file, isNull);
      expect(target.copyWith(content: content).content.file, isNull);
    });

    test(
      'M30 videos require a valid MP4 in the active files directory',
      () async {
        final file = await _video([..._ftyp, ..._mdat, ..._movie()]);
        final foreign = await _video([..._ftyp, ..._mdat, ..._movie()]);
        final root = file.parent.path;
        expect(
          await TelegramVideo.download(root, file.path, () => true),
          await file.resolveSymbolicLinks(),
        );
        expect(
          await TelegramVideo.download(root, foreign.path, () => true),
          isNull,
        );
        var turns = 0;
        expect(
          await TelegramVideo.download(root, file.path, () => ++turns < 3),
          isNull,
        );
        expect(turns, 3);
        await file.writeAsBytes(_ftyp);
        expect(
          await TelegramVideo.download(root, file.path, () => true),
          isNull,
        );
      },
    );

    test(
      'M30 protected video has a local-only path with an internal viewer',
      () async {
        engine.emit({
          '@type': 'updateMessageContent',
          'chat_id': 2,
          'message_id': 8,
          'new_content': {
            '@type': 'messageVideo',
            'video': {
              'file_name': 'clip.mp4',
              'video': {
                'id': 42,
                'size': 3000,
                'local': {
                  'is_downloading_completed': true,
                  'path': '/fixtures/clip.mp4',
                },
              },
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
        final chat = client.chats[2]!..hasProtectedContent = true;
        final row = client.messagesOf(2).single;
        expect(chat.access(row).fetch, isFalse);
        final internal = chat.access(row, videoViewer: true);
        expect(internal.fetch, isTrue);
        expect(internal.external, isFalse);
        expect(internal.forward, isFalse);
        expect(internal.copy, isFalse);
        await client.videoOpened(row);
        final opened = engine.requests.where(
          (r) => r['@type'] == 'openMessageContent',
        );
        expect(opened.single['message_id'], 8);
        await client.logOut();
        await client.videoOpened(row);
        expect(opened.length, 1);
      },
    );

    test('photo open receipts require a current downloaded message', () async {
      Iterable<Map<String, Object?>> opened() =>
          engine.requests.where((r) => r['@type'] == 'openMessageContent');
      await client.photoOpened(client.messagesOf(2).single);
      expect(opened(), isEmpty);
      engine.emit({
        '@type': 'updateFile',
        'file': {
          'id': 42,
          'size': 3000,
          'local': {
            'is_downloading_completed': true,
            'path': '/fixtures/image.jpg',
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      final row = client.messagesOf(2).single;
      expect(opened(), isEmpty);
      await client.photoOpened(row);
      expect(opened().single, {
        '@type': 'openMessageContent',
        'chat_id': 2,
        'message_id': 8,
      });
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 2,
        'message_ids': [8],
        'is_permanent': true,
        'from_cache': false,
      });
      await Future<void>.delayed(Duration.zero);
      await client.photoOpened(row);
      expect(opened().length, 1);
    });

    test(
      'caption edits retain layout across progress updates and allow removal',
      () async {
        final original = client.messagesOf(2).single;
        expect(original.content.kind, TgContentKind.photo);
        expect(original.content.supportsCaption, isTrue);
        engine.emit({
          '@type': 'updateFile',
          'file': {
            'id': 42,
            'size': 3000,
            'local': {'is_downloading_active': true},
          },
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.hasCurrentTarget(original), isTrue);
        await client.edit(2, 8, '');
        final edit = engine.requests.singleWhere(
          (r) => r['@type'] == 'editMessageCaption',
        );
        expect(edit['show_caption_above_media'], isTrue);
        expect((edit['caption'] as Map)['text'], '');
        expect(edit['message_id'], 8);
        expect(edit['chat_id'], 2);
      },
    );
    test(
      'invalid geometry never sends and mismatched admission retains draft',
      () async {
        await expectLater(
          client.sendFile(2, '/synthetic/a.jpg', photo: (width: 0, height: 42)),
          throwsArgumentError,
        );
        expect(
          engine.requests.where((r) => r['@type'] == 'sendMessage'),
          isEmpty,
        );
        final draft = client.saveDraft(client.bridgeLogin!, 2, 'Original')!;
        engine.wrongChat = true;
        await expectLater(
          client.sendFile(
            2,
            '/synthetic/a.jpg',
            photo: (width: 240, height: 42),
            caption: 'Original',
            draft: draft,
          ),
          throwsStateError,
        );
        expect(client.draftOf(2), same(draft));
        expect(draft.submitting, isFalse);
      },
    );
  });
}
