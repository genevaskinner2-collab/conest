import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_poll.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _question = 'When?';
const _choices = 'Today\nTomorrow';
const _filter = '''{
  "id":"review","name":"Review","permissions":["editOutgoing"],
  "rules":[{"do":"replace","from":"today","to":"Friday"}]
}''';
const _basic = -4;
const _group = -1005;
const _channel = -1006;
const _allowed = {
  '@type': 'chatPermissions',
  'can_send_basic_messages': true,
  'can_send_polls': true,
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(11, 'Direct');
    for (final id in [_basic, _group, _channel]) {
      final row = addChat(id, id == _channel ? 'News' : 'Project');
      row['type'] = id == _basic
          ? {'@type': 'chatTypeBasicGroup', 'basic_group_id': 4}
          : {
              '@type': 'chatTypeSupergroup',
              'supergroup_id': id == _group ? 5 : 6,
              'is_channel': id == _channel,
            };
      row['permissions'] = _allowed;
    }
  }
  String change = '';
  Completer<void>? release;
  final started = Completer<void>();
  Iterable<Map<String, Object?>> get sends =>
      requests.where((r) => r['@type'] == 'sendMessage');

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getOption' when request['name'] == 'poll_answer_count_max':
        requests.add(request);
        return {
          '@type': 'optionValueInteger',
          'value': change == 'limit' ? '1' : '12',
        };
      case 'getBasicGroup':
        requests.add(request);
        return {
          '@type': 'basicGroup',
          'id': 4,
          'is_active': true,
          'upgraded_to_supergroup_id': change == 'upgrade' ? 7 : 0,
          'status': {'@type': 'chatMemberStatusMember'},
        };
      case 'getSupergroup':
        requests.add(request);
        final id = request['supergroup_id'];
        return {
          '@type': 'supergroup',
          'id': id,
          'is_channel': id == 6,
          'is_direct_messages_group': change == 'inbox',
          'is_broadcast_group': false,
          'is_forum': change == 'forum',
          'paid_message_star_count': change == 'stars' ? 1 : 0,
          'sign_messages': change == 'sign',
          'show_message_sender': false,
          'status': switch (change) {
            'left' => {'@type': 'chatMemberStatusLeft'},
            'restricted' => {
              '@type': 'chatMemberStatusRestricted',
              'is_member': true,
              'permissions': {..._allowed, 'can_send_polls': false},
            },
            _ =>
              id == 6
                  ? {
                      '@type': 'chatMemberStatusAdministrator',
                      'rights': {
                        '@type': 'chatAdministratorRights',
                        'can_post_messages': change != 'revoke',
                      },
                    }
                  : {'@type': 'chatMemberStatusMember'},
          },
        };
      case 'getChat':
        requests.add(request);
        if (!started.isCompleted) started.complete();
        await release?.future;
        final row = chats[request['chat_id']]!;
        return {
          ...row,
          if (change == 'title') 'title': 'Changed',
          if (change == 'sender')
            'message_sender_id': {'@type': 'messageSenderUser', 'user_id': 77},
          if (change == 'permission')
            'permissions': {..._allowed, 'can_send_polls': false},
        };
      case 'sendMessage':
        requests.add(request);
        if (change == 'timeout') throw const TdError(0, 'fixture');
        final body = request['input_message_content'] as Map;
        final id = request['chat_id'] as int;
        return {
          ...FakeTdEngine.message(
            id: 123,
            chatId: id,
            outgoing: true,
            sender: 1,
            content: {
              '@type': 'messagePoll',
              'poll': {
                '@type': 'poll',
                'question': body['question'],
                'is_anonymous': change != 'public',
                'allows_multiple_answers': false,
                'type': {'@type': 'pollTypeRegular'},
                'options': [
                  for (final row in body['options'] as List)
                    {'@type': 'pollOption', 'text': row['text']},
                ],
              },
            },
          ),
          if (id == _channel)
            'sender_id': {'@type': 'messageSenderChat', 'chat_id': id},
          if (change == 'pending')
            'sending_state': {'@type': 'messageSendingStatePending'},
        };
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
  test('M30 poll input checks emoji lengths and bounded, distinct answers', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPoll.nativeCreate, mode == '1');
    expect(TelegramPoll.validInput(['🪶' * 255, '🌙' * 100, 'B']), isTrue);
    expect(TelegramPoll.validInput(['Q', 'A', 'B'], limit: 1), isFalse);
    for (final invalid in [
      ['Q', 'A'],
      ['Q', 'A', 'A'],
      ['Q', 'A', ''],
      ['Q', 'A', '\u2009'],
      ['Q', 'A', 'B\nC'],
      ['Q', 'A', String.fromCharCode(0xd800)],
      ['🪶' * 256, 'A', 'B'],
      ['Q', '🌙' * 101, 'B'],
      ['Q', for (var i = 0; i < 11; i++) '$i'],
    ]) {
      expect(TelegramPoll.validInput(invalid), isFalse);
    }
  });

  group('M30 Telegram poll creation', () {
    late _Engine engine;
    late TelegramClient client;
    bool active() => true;
    TelegramPollReview? review([int id = _group]) => TelegramPollReview.prepare(
      client,
      client.chats[id]!,
      _question,
      _choices,
    );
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
      await client.refreshGroupRole(client.chats[_channel]!);
    });

    test('direct dialogs and duplicate answers cannot be reviewed', () {
      expect(review(11), isNull);
      final chat = client.chats[_group]!;
      expect(
        TelegramPollReview.prepare(client, chat, _question, 'A\n A '),
        isNull,
      );
      expect(client.mods.install(_filter), isTrue);
      expect(
        TelegramPollReview.prepare(client, chat, _question, 'Today\nFriday'),
        isNull,
      );
      expect(engine.sends, isEmpty);
    });

    for (final id in [_basic, _group, _channel]) {
      test(
        'explicit review posts one filtered anonymous poll to $id without clearing drafts',
        () async {
          final original = client.saveDraft(client.bridgeLogin!, id, 'Keep');
          expect(original, isNotNull);
          expect(client.mods.install(_filter), isTrue);
          final item = review(id)!;
          expect(item.fields, ['When?', 'Friday', 'Tomorrow']);
          expect(engine.sends, isEmpty);
          expect(
            await item.sendConfirmed(stillCurrent: active),
            TelegramDelivery.sent,
          );
          expect(
            await item.sendConfirmed(stillCurrent: active),
            TelegramDelivery.failed,
          );
          final request = engine.sends.single;
          expect(request['chat_id'], id);
          expect(request.containsKey('reply_to'), isFalse);
          expect((request['options'] as Map)['paid_message_star_count'], 0);
          final body = request['input_message_content'] as Map;
          expect(body['@type'], 'inputMessagePoll');
          expect(body['is_anonymous'], isTrue);
          expect(body['allows_multiple_answers'], isFalse);
          expect(body['allows_revoting'], isFalse);
          expect(body['shuffle_options'], isFalse);
          expect(body['type'], {
            '@type': 'inputPollTypeRegular',
            'allow_adding_options': false,
          });
          expect(body['options'], [
            for (final text in ['Friday', 'Tomorrow'])
              {
                '@type': 'inputPollOption',
                'text': {'@type': 'formattedText', 'text': text},
              },
          ]);
          expect(client.draftOf(id), same(original));
        },
      );
    }

    for (final change in [
      'permission',
      'limit',
      'upgrade',
      'stars',
      'forum',
      'inbox',
      'left',
      'restricted',
      'sender',
      'title',
      'sign',
      'revoke',
    ]) {
      test('fresh lookup refuses $change', () async {
        final id = switch (change) {
          'upgrade' => _basic,
          'sign' || 'revoke' => _channel,
          _ => _group,
        };
        final item = review(id)!;
        engine.change = change;
        expect(
          await item.sendConfirmed(stillCurrent: active),
          TelegramDelivery.failed,
        );
        expect(engine.sends, isEmpty);
      });
    }
    for (final change in [
      'dismiss',
      'logout',
      'filter',
      'permission',
      'differentSender',
      'block',
      'groupChange',
    ]) {
      test('no concurrent or late submit after $change', () async {
        final item = review()!;
        engine.release = Completer<void>();
        var visible = true;
        final pending = item.sendConfirmed(stillCurrent: () => visible);
        await engine.started.future;
        expect(
          await review()!.sendConfirmed(stillCurrent: active),
          TelegramDelivery.failed,
        );
        switch (change) {
          case 'dismiss':
            visible = false;
          case 'logout':
            client.retireSession();
          case 'filter':
            expect(client.mods.install(_filter), isTrue);
          case 'differentSender':
            engine.emit({
              '@type': 'updateChatMessageSender',
              'chat_id': _group,
              'message_sender_id': {
                '@type': 'messageSenderChat',
                'chat_id': _channel,
              },
            });
            await Future<void>.delayed(Duration.zero);
          case 'block':
            engine.emit({
              '@type': 'updateChatBlockList',
              'chat_id': _group,
              'block_list': {'@type': 'blockListMain'},
            });
            await Future<void>.delayed(Duration.zero);
          case 'groupChange':
            engine.emit({
              '@type': 'updateSupergroup',
              'supergroup': {
                '@type': 'supergroup',
                'id': 5,
                'is_channel': false,
                'status': {'@type': 'chatMemberStatusMember'},
                'paid_message_star_count': 1,
              },
            });
            await Future<void>.delayed(Duration.zero);
          case 'permission':
            engine.emit({
              '@type': 'updateChatPermissions',
              'chat_id': _group,
              'permissions': {..._allowed, 'can_send_polls': false},
            });
            await Future<void>.delayed(Duration.zero);
        }
        engine.release!.complete();
        expect(await pending, TelegramDelivery.failed);
        expect(engine.sends, isEmpty);
      });
    }
    for (final change in ['timeout', 'pending', 'public']) {
      test('ambiguous $change consumes the confirmation', () async {
        final item = review()!;
        engine.change = change;
        expect(
          await item.sendConfirmed(stillCurrent: active),
          change == 'pending'
              ? TelegramDelivery.pending
              : TelegramDelivery.invalid,
        );
        expect(
          await item.sendConfirmed(stillCurrent: active),
          TelegramDelivery.failed,
        );
        expect(engine.sends, hasLength(1));
      });
    }

    testWidgets(
      'a group poll shows filtered options before a separate confirmation',
      (tester) async {
        client.saveDraft(client.bridgeLogin!, _group, 'My draft');
        expect(client.mods.install(_filter), isTrue);
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(
              controller: _Owner(client),
              chatId: _group,
            ),
          ),
        );
        await tester.pumpAndSettle();
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        await tester.tap(key('send-options'));
        await tester.pumpAndSettle();
        await tester.tap(key('new-poll'));
        await tester.pumpAndSettle();
        await tester.enterText(key('poll-question'), _question);
        await tester.enterText(key('poll-options'), _choices);
        await tester.tap(key('poll-review'));
        await tester.pumpAndSettle();
        expect(find.text('• Friday'), findsOneWidget);
        expect(find.text('• Tomorrow'), findsOneWidget);
        expect(engine.sends, isEmpty);
        await tester.tap(key('poll-publish'));
        await tester.pumpAndSettle();
        expect(engine.sends, hasLength(1));
        expect(find.text('My draft'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
