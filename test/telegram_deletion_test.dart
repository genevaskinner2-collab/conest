import 'dart:async';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    for (final (id, type) in [
      (2, 'private'),
      (3, 'channel'),
      (4, 'group'),
      (5, 'secret'),
      (6, 'group'),
    ]) {
      final chat = addChat(
        id,
        'Test chat',
        type: type,
        messages: [
          FakeTdEngine.message(
            id: 42,
            chatId: id,
            text: 'Target',
            sender: 1,
            outgoing: true,
          ),
        ],
      );
      if (id == 6) {
        chat['type'] = {
          '@type': 'chatTypeSupergroup',
          'supergroup_id': 6,
          'is_channel': false,
        };
      }
    }
  }

  final properties = <String, dynamic>{
    '@type': 'messageProperties',
    'can_be_deleted_for_all_users': true,
    'can_be_deleted_only_for_self': true,
  };
  final checks = <Map<String, Object?>>[];
  Completer<void>? paused;
  Map<String, dynamic>? editResult;
  Iterable<Map<String, Object?>> get deletes =>
      requests.where((r) => r['@type'] == 'deleteMessages');

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'getMessageProperties') {
      checks.add(request);
      await paused?.future;
      return properties;
    }
    if (request['@type'] == 'editMessageText' && editResult != null) {
      requests.add(request);
      return editResult!;
    }
    return super.send(request, timeout: timeout);
  }
}

void main() {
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
    expect(client.chats.keys, containsAll([2, 3, 4, 5, 6]));
  });

  test(
    'M30 only exact edit permissions and an outgoing matching result count as success',
    () async {
      await client.openChat(2);
      Future<void> edit() => client.edit(2, 42, 'Updated');
      await expectLater(edit(), throwsStateError);
      for (final denied in [false, 'true', 1]) {
        engine.properties['can_be_edited'] = denied;
        await expectLater(edit(), throwsStateError);
      }
      await expectLater(client.edit(2, 42, ' '), throwsArgumentError);
      await expectLater(client.edit(2, 42, 'z' * 4097), throwsArgumentError);
      expect(
        engine.requests.where((r) => r['@type'] == 'editMessageText'),
        isEmpty,
      );
      engine.properties['can_be_edited'] = true;
      final good = FakeTdEngine.message(
        id: 42,
        chatId: 2,
        text: 'Updated',
        sender: 1,
        outgoing: true,
      );
      for (final invalid in [
        {'id': 41},
        {'chat_id': 3},
        {'is_outgoing': false},
        {
          'sending_state': {'@type': 'messageSendingStatePending'},
        },
        {
          'sender_id': {'@type': 'messageSenderUser', 'user_id': 3},
        },
        {
          'content': FakeTdEngine.message(
            id: 42,
            chatId: 2,
            text: 'Unchanged',
          )['content'],
        },
      ]) {
        engine.editResult = {...good, ...invalid};
        await expectLater(edit(), throwsStateError);
      }
      engine.editResult = good;
      await edit();
      expect(engine.checks.last, {
        '@type': 'getMessageProperties',
        'chat_id': 2,
        'message_id': 42,
      });
    },
  );

  for (final change in ['logout', 'covered', 'edited', 'protected']) {
    test(
      'M30 $change interrupts an outstanding edit and blocks simultaneous deletion',
      () async {
        await client.openChat(2);
        engine.properties['can_be_edited'] = true;
        engine.paused = Completer();
        var visible = true;
        final pending = client.edit(
          2,
          42,
          'Updated',
          stillCurrent: () => visible,
        );
        await expectLater(
          client.delete(2, 42, forEveryone: true),
          throwsStateError,
        );
        expect(engine.checks, hasLength(1));
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'covered':
            visible = false;
          case 'protected':
            engine.emit({
              '@type': 'updateChatHasProtectedContent',
              'chat_id': 2,
              'has_protected_content': true,
            });
          case 'edited':
            engine.emit({
              '@type': 'updateMessageEdited',
              'chat_id': 2,
              'message_id': 42,
              'edit_date': 1790000999,
            });
        }
        await Future<void>.delayed(Duration.zero);
        engine.paused!.complete();
        await expectLater(pending, throwsStateError);
        expect(engine.deletes, isEmpty);
        expect(
          engine.requests.where((r) => r['@type'] == 'editMessageText'),
          isEmpty,
        );
      },
    );
  }

  test(
    'M30 only private and basic group chats support self-only deletion',
    () async {
      for (final id in [3, 5, 6]) {
        await expectLater(
          client.delete(id, 42, forEveryone: false),
          throwsStateError,
        );
      }
      expect(engine.checks, isEmpty);
      expect(engine.deletes, isEmpty);
      for (final id in [2, 3, 4, 5, 6]) {
        final all = id != 2 && id != 4;
        await client.delete(id, 42, forEveryone: all);
        expect(engine.checks.last, {
          '@type': 'getMessageProperties',
          'chat_id': id,
          'message_id': 42,
        });
        expect(engine.deletes.last, {
          '@type': 'deleteMessages',
          'chat_id': id,
          'message_ids': [42],
          'revoke': all,
        });
      }
    },
  );

  test(
    'M30 malformed or denied deletion cannot change the approved scope',
    () async {
      for (final all in [true, false]) {
        final permission = all
            ? 'can_be_deleted_for_all_users'
            : 'can_be_deleted_only_for_self';
        engine.properties.remove(permission);
        await expectLater(
          client.delete(2, 42, forEveryone: all),
          throwsStateError,
        );
        for (final denied in [false, 1, 'true']) {
          engine.properties[permission] = denied;
          await expectLater(
            client.delete(2, 42, forEveryone: all),
            throwsStateError,
          );
        }
        engine.properties[permission] = true;
      }
      engine.properties['@type'] = 'ok';
      await expectLater(
        client.delete(2, 42, forEveryone: true),
        throwsStateError,
      );
      expect(engine.checks, hasLength(9));
      expect(engine.deletes, isEmpty);
    },
  );

  for (final change in ['logout', 'edited', 'covered']) {
    test(
      'M30 repeated deletion request and $change interrupt permission check',
      () async {
        await client.openChat(2);
        engine.paused = Completer();
        var visible = true;
        final pending = client.delete(
          2,
          42,
          forEveryone: true,
          stillCurrent: () => visible,
        );
        await expectLater(
          client.delete(2, 42, forEveryone: false),
          throwsStateError,
        );
        expect(engine.checks, hasLength(1));
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'edited':
            engine.emit({
              '@type': 'updateMessageEdited',
              'chat_id': 2,
              'message_id': 42,
              'edit_date': 1790000999,
            });
            await Future<void>.delayed(Duration.zero);
          case 'covered':
            visible = false;
        }
        engine.paused!.complete();
        await expectLater(pending, throwsStateError);
        expect(engine.deletes, isEmpty);
      },
    );
  }
}
