import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _channel = -1005;
const _linked = -1012;
const _root = 12;
const _post = 22;
const _replies = {
  '@type': 'messageInteractionInfo',
  'reply_info': {'@type': 'messageReplyInfo', 'reply_count': 3},
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      _channel,
      'News',
      type: 'channel',
      messages: [
        {
          ...FakeTdEngine.message(
            id: _post,
            chatId: _channel,
            text: 'News post',
          ),
          'is_channel_post': true,
          'interaction_info': _replies,
        },
      ],
    )['type'] = {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 5,
      'is_channel': true,
    };
  }
  bool allowed = true;
  int original = _post;
  int topic = _root;
  int linked = _linked;
  bool member = true;
  String change = '';
  String outcome = 'sent';
  Completer<void>? release;
  final started = Completer<void>();
  Map<String, dynamic> get group => {
    '@type': 'supergroup',
    'id': 5,
    'is_channel': true,
    'status': {
      '@type': member ? 'chatMemberStatusMember' : 'chatMemberStatusLeft',
    },
  };
  Map<String, dynamic> get root => {
    ...FakeTdEngine.message(id: _root, chatId: _linked, text: 'Forwarded post'),
    'forward_info': {
      '@type': 'messageForwardInfo',
      'origin': {
        '@type': 'messageOriginChannel',
        'chat_id': _channel,
        'message_id': original,
      },
    },
  };
  Map<String, dynamic> row(int id) => {
    ...FakeTdEngine.message(id: id, chatId: linked, text: 'Comment $id'),
    'topic_id': {'@type': 'messageTopicThread', 'message_thread_id': topic},
  };
  int count(String type) => requests.where((r) => r['@type'] == type).length;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final type = request['@type'];
    if (type == 'getSupergroup') {
      if (request['supergroup_id'] == 5) return group;
      return {
        '@type': 'supergroup',
        'id': 12,
        'is_channel': false,
        'is_forum': false,
        'is_broadcast_group': false,
        'is_direct_messages_group': false,
        'paid_message_star_count': change == 'price' ? 1 : 0,
        'status': change == 'anonymous'
            ? {
                '@type': 'chatMemberStatusCreator',
                'is_member': true,
                'is_anonymous': true,
              }
            : {
                '@type': change == 'role'
                    ? 'chatMemberStatusLeft'
                    : 'chatMemberStatusMember',
              },
      };
    }
    if (type == 'getChat' && request['chat_id'] == _linked) {
      return {
        '@type': 'chat',
        'id': _linked,
        'title': change == 'title' ? 'New discussion' : 'News discussion',
        'type': {
          '@type': 'chatTypeSupergroup',
          'supergroup_id': 12,
          'is_channel': false,
        },
        'permissions': {
          '@type': 'chatPermissions',
          'can_send_basic_messages': true,
        },
        if (change == 'sender')
          'message_sender_id': {
            '@type': 'messageSenderChat',
            'chat_id': _channel,
          },
      };
    }
    if (type == 'getMessageProperties' &&
        request['chat_id'] == _linked &&
        request['message_id'] == _root) {
      return {
        '@type': 'messageProperties',
        'can_be_replied': change != 'permissions',
      };
    }
    if (type == 'sendMessage') {
      requests.add(request);
      final message = {
        ...FakeTdEngine.message(
          id: 123,
          chatId: _linked,
          text: 'My reply',
          outgoing: true,
          sender: selfId,
          replyTo: {
            '@type': 'messageReplyToMessage',
            'chat_id': _linked,
            'message_id': _root,
          },
        ),
        'topic_id': {
          '@type': 'messageTopicThread',
          'message_thread_id': outcome == 'misdirected' ? 99 : _root,
        },
      };
      if (outcome == 'sent' || outcome == 'misdirected') return message;
      emit({
        '@type': outcome == 'earlyFailure'
            ? 'updateMessageSendFailed'
            : 'updateMessageSendSucceeded',
        'old_message_id': 123,
        'message': {...message, 'id': 54},
      });
      await Future<void>.delayed(Duration.zero);
      return {
        ...message,
        'sending_state': {'@type': 'messageSendingStatePending'},
      };
    }
    if (type != 'getMessageProperties' &&
        type != 'getMessageThread' &&
        type != 'getMessageThreadHistory') {
      return super.send(request, timeout: timeout);
    }
    requests.add(request);
    if (request['chat_id'] != _channel || request['message_id'] != _post) {
      throw StateError('Expected channel post');
    }
    if (type == 'getMessageProperties') {
      return {'@type': 'messageProperties', 'can_get_message_thread': allowed};
    }
    if (type == 'getMessageThread') {
      return {
        '@type': 'messageThreadInfo',
        'chat_id': _linked,
        'message_thread_id': _root,
        'messages': [root],
      };
    }
    if (!started.isCompleted) started.complete();
    await release?.future;
    return {
      '@type': 'messages',
      'messages': request['from_message_id'] == 0
          ? [row(15), row(14)]
          : [row(14), row(13), root],
    };
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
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
  late _Engine engine;
  late TelegramClient client;
  bool active() => true;
  Future<TelegramEarlierHistory> comments() async {
    expect(await client.openChat(_channel), isTrue);
    final chat = client.chats[_channel]!;
    await client.refreshChannelRole(chat);
    final source = client.messagesOf(_channel).single;
    return client.comments(chat, source)!;
  }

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
  });

  test(
    'M30 discussion pages use the linked group cursor without opening or reading it',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPolicy.nativeDiscussion, mode == '1');
      final page = await comments();
      expect(await page.load(stillCurrent: active), isTrue);
      expect(page.visibleRows.map((row) => row.id), [15, 14]);
      expect(await page.load(stillCurrent: active), isTrue);
      expect(page.visibleRows.map((row) => row.id), [13]);
      expect(page.canContinue, isFalse);
      expect(client.messagesOf(_linked), isEmpty);
      expect(client.messagesOf(_channel).single.id, _post);
      expect(engine.count('getMessageProperties'), 2);
      expect(engine.count('getMessageThread'), 1);
      expect(engine.count('openChat'), 1);
      expect(engine.count('viewMessages'), 0);
      expect(
        engine.requests
            .where((r) => r['@type'] == 'getMessageThreadHistory')
            .map((r) => r['from_message_id']),
        [0, 14],
      );
    },
  );

  for (final mismatch in ['denied', 'origin', 'topic', 'group']) {
    test(
      'M30 comments reject $mismatch without publishing a partial response',
      () async {
        final page = await comments();
        switch (mismatch) {
          case 'denied':
            engine.allowed = false;
          case 'origin':
            engine.original++;
          case 'topic':
            engine.topic++;
          case 'group':
            engine.linked--;
        }
        expect(await page.load(stillCurrent: active), isFalse);
        expect(page.visibleRows, isEmpty);
        expect(engine.count('getMessageThread'), mismatch == 'denied' ? 0 : 1);
        expect(
          engine.count('getMessageThreadHistory'),
          ['origin', 'denied'].contains(mismatch) ? 0 : 1,
        );
      },
    );
  }

  for (final change in [
    'logout',
    'departure',
    'delete',
    'unlink',
    'withdrawn',
  ]) {
    test('M30 a pending discussion response retires on $change', () async {
      final page = await comments();
      engine.release = Completer<void>();
      final pending = page.load(stillCurrent: active);
      await engine.started.future;
      switch (change) {
        case 'logout':
          await client.logOut();
        case 'departure':
          engine.member = false;
          engine.emit({
            '@type': 'updateSupergroup',
            'supergroup': engine.group,
          });
        case 'delete':
          engine.emit({
            '@type': 'updateDeleteMessages',
            'chat_id': _linked,
            'message_ids': [15],
            'is_permanent': true,
          });
        case 'unlink':
          engine.emit({
            '@type': 'updateSupergroupFullInfo',
            'supergroup_id': 5,
            'supergroup_full_info': {'linked_chat_id': 0},
          });
        case 'withdrawn':
          engine.emit({
            '@type': 'updateMessageInteractionInfo',
            'chat_id': _channel,
            'message_id': _post,
            'interaction_info': null,
          });
      }
      await Future<void>.delayed(Duration.zero);
      engine.release!.complete();
      expect(await pending, isFalse);
      expect(page.current, isFalse);
      expect(page.visibleRows, isEmpty);
      expect(engine.count('viewMessages'), 0);
    });
  }

  for (final change in [
    'price',
    'role',
    'anonymous',
    'sender',
    'title',
    'relinked',
    'permissions',
    'permissionUpdate',
  ]) {
    test('M30 comment review is stale after $change changes', () async {
      final page = await comments();
      expect(await page.load(stillCurrent: active), isTrue);
      final item = (await page.reviewComment(
        'My reply',
        stillCurrent: active,
      ))!;
      engine.change = change;
      if (change == 'relinked') engine.original++;
      if (change == 'permissionUpdate') {
        engine.emit({
          '@type': 'updateChatPermissions',
          'chat_id': _linked,
          'permissions': {'can_send_basic_messages': false},
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(
        await item.sendConfirmed(stillCurrent: active),
        TelegramDelivery.failed,
      );
      expect(engine.count('sendMessage'), 0);
      expect(engine.count('joinChat'), 0);
    });
  }

  for (final (outcome, result) in [
    ('sent', TelegramDelivery.sent),
    ('earlySuccess', TelegramDelivery.sent),
    ('earlyFailure', TelegramDelivery.failed),
    ('misdirected', TelegramDelivery.invalid),
  ]) {
    test(
      'M30 comment admission matches the reviewed linked group and root $outcome',
      () async {
        final page = await comments();
        expect(await page.load(stillCurrent: active), isTrue);
        final prior = (await page.reviewComment('Old', stillCurrent: active))!;
        final item = (await page.reviewComment(
          'My reply',
          stillCurrent: active,
        ))!;
        expect(prior.current, isFalse);
        engine.outcome = outcome;
        expect(await item.sendConfirmed(stillCurrent: active), result);
        expect(
          await item.sendConfirmed(stillCurrent: active),
          TelegramDelivery.failed,
        );
        final request = engine.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        expect(request['chat_id'], _linked);
        expect(request['reply_to'], {
          '@type': 'inputMessageReplyToMessage',
          'message_id': _root,
        });
        expect(request['topic_id'], {
          '@type': 'messageTopicThread',
          'message_thread_id': _root,
        });
        expect((request['options'] as Map)['paid_message_star_count'], 0);
        expect(page.canComposeComment, result != TelegramDelivery.invalid);
      },
    );
  }

  testWidgets('M30 channel comments open from a reader-only post', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramChatScreen(controller: _Owner(client), chatId: _channel),
      ),
    );
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('telegram-comments-22'));
    expect(find.text('Comments · 3'), findsOneWidget);
    final before = engine.count('viewMessages');
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(find.text('Comment 15'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('telegram-earlier-next')));
    await tester.pumpAndSettle();
    expect(find.text('Comment 13'), findsOneWidget);
    expect(find.text('Forwarded post'), findsNothing);
    expect(engine.count('viewMessages'), before);
    final field = find.byKey(const ValueKey('telegram-comment-field'));
    final review = find.byKey(const ValueKey('telegram-comment-review'));
    await tester.enterText(field, 'My reply');
    await tester.tap(review);
    await tester.pumpAndSettle();
    expect(find.textContaining('News discussion'), findsOneWidget);
    expect(find.textContaining('Me Self'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('telegram-comment-cancel')));
    await tester.pumpAndSettle();
    expect(engine.count('sendMessage'), 0);
    expect(tester.widget<TextField>(field).controller!.text, 'My reply');
    await tester.tap(review);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('telegram-comment-confirm')));
    await tester.pumpAndSettle();
    expect(engine.count('sendMessage'), 1);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
