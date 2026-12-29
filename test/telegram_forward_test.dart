import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_dialogs.dart';
import 'package:conest/src/telegram/telegram_forward.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Source', messages: [FakeTdEngine.message(id: 42, chatId: 2)]);
    addChat(3, 'Colleague', userId: 3);
    addChat(-4, 'Group', type: 'group', order: 150);
    addChat(-5, 'Channel', type: 'channel');
  }
  bool permit = true;
  Completer<void>? wait;
  bool wrongRecipient = false;
  Iterable<Map<String, Object?>> get forwards =>
      requests.where((r) => r['@type'] == 'forwardMessages');

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getMessageProperties':
        requests.add(request);
        await wait?.future;
        return {'@type': 'messageProperties', 'can_be_forwarded': permit};
      case 'createPrivateChat':
        requests.add(request);
        return addChat(1, 'Me', userId: 1);
      case 'forwardMessages':
        requests.add(request);
        return {
          '@type': 'messages',
          'messages': [
            FakeTdEngine.message(
              id: 200,
              chatId: wrongRecipient ? -100 : request['chat_id'] as int,
              outgoing: true,
            ),
          ],
        };
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TelegramForward action;
  bool current() => true;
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
    action = TelegramForward.prepare(client, client.messagesOf(2).single)!;
  });

  test(
    'M30 native dialogs preserve ties and offer only writable destinations',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDialogs.native, mode == '1');
      final keys = [3, 0, -1, 7, 5, 9];
      expect(TelegramDialogs.order(keys), [5, 3, 4, 0, 1, 2]);
      final ties = List.generate(200, (i) => i % 5);
      expect(
        TelegramDialogs.order(ties),
        List.generate(200, (i) => i, growable: false)
          ..sort((a, b) => ties[b].compareTo(ties[a])),
      );
      expect(action.destinations().map((d) => d.id), [null, -4, 3]);
      client.chats[3]!.canPost = false;
      final targets = action.destinations();
      expect(targets.map((d) => d.id), [null, -4]);
      expect(
        await action.send(targets.last, stillCurrent: current),
        TelegramForwardState.sent,
      );
      final request = engine.forwards.single;
      expect(request['message_ids'], [42]);
      expect(request['from_chat_id'], 2);
      expect(request['chat_id'], -4);
      expect(request['send_copy'], isFalse);
      expect(request['remove_caption'], isFalse);
      expect(
        await action.send(targets.last, stillCurrent: current),
        TelegramForwardState.stale,
      );
      expect(engine.forwards, hasLength(1));
    },
  );

  test(
    'M30 native forward respects protected content before opening Saved',
    () async {
      engine.permit = false;
      final result = await action.send(
        action.destinations().first,
        stillCurrent: current,
      );
      expect(result, TelegramForwardState.denied);
      expect(
        engine.requests.where(
          (r) => [
            'sendMessage',
            'forwardMessages',
            'createPrivateChat',
            'downloadFile',
          ].contains(r['@type']),
        ),
        isEmpty,
      );
    },
  );

  test(
    'M30 saves to the active self dialog and checks the reply target',
    () async {
      engine.wrongRecipient = true;
      final result = await action.send(
        action.destinations().first,
        stillCurrent: current,
      );
      expect(result, TelegramForwardState.denied);
      expect(engine.forwards.single['chat_id'], 1);
      expect(client.chats[1]!.kind, TgChatKind.saved);
    },
  );

  for (final change in [
    'rename',
    'removed',
    'revoked',
    'replacement',
    'logout',
    'edit',
    'dismiss',
  ]) {
    test('M30 stops a pending forward after $change', () async {
      engine.wait = Completer();
      var visible = true;
      final choice = action.destinations().last;
      final pending = action.send(choice, stillCurrent: () => visible);
      switch (change) {
        case 'rename':
          client.chats[3]!.title = 'Other';
        case 'removed':
          client.chats[3]!.orders = {};
        case 'revoked':
          client.chats[3]!.canPost = false;
        case 'replacement':
          client.chats[3] = TgChat(
            id: 3,
            title: 'Colleague',
            kind: TgChatKind.private,
            userId: 3,
          );
        case 'logout':
          client.retireSession();
        case 'edit':
          engine.emit({
            '@type': 'updateMessageContent',
            'chat_id': 2,
            'message_id': 42,
            'new_content': {
              '@type': 'messageText',
              'text': {'text': 'Changed'},
            },
          });
          await Future<void>.delayed(Duration.zero);
        case 'dismiss':
          visible = false;
      }
      engine.wait!.complete();
      expect(await pending, TelegramForwardState.stale);
      expect(engine.forwards, isEmpty);
    });
  }
}
