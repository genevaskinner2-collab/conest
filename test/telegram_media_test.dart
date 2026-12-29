import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_models.dart';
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

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'editMessageCaption') {
      requests.add(request);
      return history[2]!.first;
    }
    if (request['@type'] == 'sendMessage' && wrongChat) {
      requests.add(request);
      return FakeTdEngine.message(id: 1, chatId: 3, outgoing: true);
    }
    return super.send(request, timeout: timeout);
  }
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
