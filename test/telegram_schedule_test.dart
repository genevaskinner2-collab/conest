import 'dart:async';
import 'dart:io';
import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_schedule.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:conest/src/ui/telegram_schedule.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

final _now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
Map<String, dynamic> _row(
  int id, {
  int? seconds,
  String text = 'Reminder',
  int repeat = 0,
}) => {
  ...FakeTdEngine.message(
    id: id,
    chatId: 2,
    text: text,
    sender: 1,
    outgoing: true,
  ),
  'sender_business_bot_user_id': 0,
  'via_bot_user_id': 0,
  'media_album_id': '0',
  'paid_message_star_count': 0,
  'scheduling_state': {
    '@type': 'messageSchedulingStateSendAtDate',
    'send_date': seconds ?? _now + 3600,
    'repeat_period': repeat,
  },
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer', messages: [FakeTdEngine.message(id: 3, chatId: 2)]);
  }
  List<Map<String, dynamic>> scheduled = [_row(7)];
  bool allowed = true;
  bool? canDelete = true;
  bool? canRevoke = false;
  bool uncertain = false;
  Completer<void>? wait;
  final edits = <Map<String, Object?>>[];
  final cancellations = <Map<String, Object?>>[];
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChatScheduledMessages':
        requests.add(request);
        return {
          '@type': 'messages',
          'messages': scheduled,
          'total_count': scheduled.length,
        };
      case 'getMessageProperties':
        requests.add(request);
        await wait?.future;
        return {
          '@type': 'messageProperties',
          'can_edit_scheduling_state': allowed,
          'can_be_deleted_only_for_self': ?canDelete,
          'can_be_deleted_for_all_users': ?canRevoke,
        };
      case 'deleteMessages':
        requests.add(request);
        cancellations.add(request);
        if (uncertain) throw TimeoutException('Private diagnostic');
        final id = (request['message_ids'] as List).single;
        scheduled.removeWhere((row) => row['id'] == id);
        return {'@type': 'ok'};
      case 'editMessageSchedulingState':
        edits.add(request);
        if (uncertain) throw TimeoutException('Private diagnostic');
        if (request['scheduling_state'] == null) {
          scheduled.removeWhere((row) => row['id'] == request['message_id']);
        }
        return {'@type': 'ok'};
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  final bridge = TelegramBridgeSettings();
  @override
  bool get bridgeAvailable => false;
  @override
  bool ownsClient(TelegramClient value) =>
      identical(value, client) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
  @override
  Null get identity => null;
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TelegramSchedule schedule;
  final later = DateTime.fromMillisecondsSinceEpoch((_now + 7200) * 1000);
  bool current() => true;
  Future<void> start() async {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramSchedule.native, mode == '1');
    final actions =
        Platform.environment['CONEST_TELEGRAM_SCHEDULE_ACTION_NATIVE'];
    if (actions != null) expect(TelegramSchedule.nativeActions, actions == '1');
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
  }

  group('M30 scheduled messages', () {
    setUp(() async {
      await start();
      await Future<void>.delayed(Duration.zero);
      await client.loadOlder(2);
      schedule = TelegramSchedule(client, client.chats[2]!);
    });

    test(
      'only standalone future texts are eligible, independent of chat history',
      () async {
        engine.scheduled = [
          {
            ..._row(1),
            'scheduling_state': {
              '@type': 'messageSchedulingStateSendWhenOnline',
            },
          },
          _row(2),
          _row(3, seconds: _now + 100),
          _row(4, repeat: 86400),
          {..._row(5), 'media_album_id': '22'},
          {..._row(6), 'forward_info': {}},
          {..._row(7), 'paid_message_star_count': 5},
          _row(8, seconds: _now - 10),
          {
            ..._row(9),
            'sender_id': {'@type': 'messageSenderUser', 'user_id': 3},
          },
        ];
        final rows = await schedule.load();
        expect(rows.map((r) => r.message.id), [8, 3, 2, 4, 5, 6, 7, 9, 1]);
        expect(rows.where((r) => r.editable).map((r) => r.message.id), [3, 2]);
        engine.emit({'@type': 'updateNewMessage', 'message': _row(20)});
        await Future<void>.delayed(Duration.zero);
        expect(client.messagesOf(2).single.id, 3);
        expect(client.chats[2]!.lastMessage?.id, 3);
        for (final row in rows.where((r) => !r.editable)) {
          expect(
            await schedule.reschedule(row, later, stillCurrent: current),
            isFalse,
          );
        }
        expect(engine.edits, isEmpty);
      },
    );

    test(
      'exact recheck authorizes one reschedule and never republishes',
      () async {
        final row = (await schedule.load()).single;
        expect(
          await schedule.reschedule(row, later, stillCurrent: current),
          isTrue,
        );
        expect(
          await schedule.reschedule(row, later, stillCurrent: current),
          isFalse,
        );
        expect(engine.edits.single, {
          '@type': 'editMessageSchedulingState',
          'chat_id': 2,
          'message_id': 7,
          'scheduling_state': {
            '@type': 'messageSchedulingStateSendAtDate',
            'send_date': _now + 7200,
            'repeat_period': 0,
          },
        });
        expect(
          engine.requests.where(
            (r) => [
              'sendMessage',
              'viewMessages',
              'deleteMessages',
            ].contains(r['@type']),
          ),
          isEmpty,
        );
      },
    );

    for (final change in ['created', 'edited', 'sender', 'date range']) {
      test('M30 schedule policy rechecks full $change identity', () async {
        final id = (1 << 43) + 7;
        engine.scheduled = [_row(id)];
        if (change == 'date range') engine.scheduled.single['date'] = 1 << 32;
        final selected = (await schedule.load()).single;
        final before = engine.requests.length;
        switch (change) {
          case 'created':
            engine.scheduled.single['date'] = 1790000001;
          case 'edited':
            engine.scheduled.single['edit_date'] = 1790000001;
          case 'sender':
            engine.scheduled.single['sender_id'] = {
              '@type': 'messageSenderUser',
              'user_id': (1 << 36) + 1,
            };
        }
        expect(
          await schedule.sendNow(selected, stillCurrent: current),
          TelegramScheduleResult.unavailable,
        );
        expect(
          engine.requests.skip(before).map((r) => r['@type']),
          change == 'date range'
              ? <String>[]
              : ['getMessageProperties', 'getChatScheduledMessages'],
        );
        expect(engine.edits, isEmpty);
      });
    }

    test('M30 schedule policy preserves formatted rescheduling', () async {
      final row = _row((1 << 43) + 7);
      (row['content'] as Map)['link_preview'] = {
        'url': 'https://example.invalid',
      };
      engine.scheduled = [row];
      final selected = (await schedule.load()).single;
      expect(selected.canSendNow, isFalse);
      expect(schedule.canCancelSending(selected), isFalse);
      expect(
        await schedule.reschedule(selected, later, stillCurrent: current),
        isTrue,
      );
      expect(engine.edits.single['message_id'], (1 << 43) + 7);
    });

    test(
      'Send now excludes messages with content outside the review',
      () async {
        final sample = _row(1);
        final text = sample['content'] as Map;
        engine.scheduled = [
          sample,
          {
            ..._row(2),
            'reply_to': {'@type': 'messageReplyToMessage', 'message_id': 9},
          },
          {
            ..._row(3),
            'content': {
              ...text,
              'link_preview': {'url': 'https://example.invalid'},
            },
          },
          {
            ..._row(4),
            'content': {
              ...text,
              'text': {
                ...text['text'] as Map,
                'entities': [
                  {
                    'offset': 0,
                    'length': 8,
                    'type': {'@type': 'textEntityTypeSpoiler'},
                  },
                ],
              },
            },
          },
          _row(5, repeat: 86400),
          {..._row(6), 'paid_message_star_count': 7},
          {..._row(7), 'media_album_id': 4},
          {
            ..._row(8),
            'sender_id': {'@type': 'messageSenderUser', 'user_id': 5},
          },
          _row(9, seconds: _now - 20),
        ];
        final rows = await schedule.load();
        expect(rows.where((row) => row.canSendNow).single.message.id, 1);
        expect(rows.where(schedule.canCancelSending).single.message.id, 1);
        for (final row in rows.where((row) => !row.canSendNow)) {
          expect(
            await schedule.cancelSending(row, stillCurrent: current),
            TelegramScheduleResult.unavailable,
          );
          expect(
            await schedule.sendNow(row, stillCurrent: current),
            TelegramScheduleResult.unavailable,
          );
        }
        expect(engine.edits, isEmpty);
        expect(engine.cancellations, isEmpty);
      },
    );

    test(
      'Cancel sending preserves other scheduled and live messages',
      () async {
        engine.scheduled = [_row(7), _row(8, text: 'Different')];
        final row = (await schedule.load()).first;
        final draft = client.saveDraft(client.bridgeLogin!, 2, 'Unrelated');
        engine.allowed = false;
        final start = engine.requests.length;
        final wait = engine.wait = Completer<void>();
        final pending = schedule.cancelSending(row, stillCurrent: current);
        expect(
          await schedule.sendNow(row, stillCurrent: current),
          TelegramScheduleResult.unavailable,
        );
        expect(
          await schedule.reschedule(row, later, stillCurrent: current),
          isFalse,
        );
        wait.complete();
        expect(await pending, TelegramScheduleResult.accepted);
        expect(
          await schedule.cancelSending(row, stillCurrent: current),
          TelegramScheduleResult.unavailable,
        );
        expect(engine.requests.skip(start), [
          {'@type': 'getMessageProperties', 'chat_id': 2, 'message_id': 7},
          {'@type': 'getChatScheduledMessages', 'chat_id': 2},
          {
            '@type': 'deleteMessages',
            'chat_id': 2,
            'message_ids': [7],
            'revoke': false,
          },
        ]);
        expect(engine.scheduled.single['id'], 8);
        expect(client.messagesOf(2).single.id, 3);
        expect(client.draftOf(2), same(draft));
        expect(engine.edits, isEmpty);
      },
    );

    for (final event in [
      'permission',
      'unknown permission',
      'everyone',
      'unknown everyone',
      'sent',
      'already sent',
      'hidden live row',
      'retired',
      'covered',
      'role',
      'foreign sender',
      'foreign chat',
      'rescheduled',
      'edited',
      'repeat',
      'expired',
      'removed',
      'duplicate',
    ]) {
      test('Cancel sending rechecks $event and consumes the review', () async {
        final row = (await schedule.load()).single;
        var visible = true;
        final wait = engine.wait = Completer<void>();
        final pending = schedule.cancelSending(
          row,
          stillCurrent: () => visible,
        );
        switch (event) {
          case 'permission':
            engine.canDelete = false;
          case 'unknown permission':
            engine.canDelete = null;
          case 'everyone':
            engine.canRevoke = true;
          case 'unknown everyone':
            engine.canRevoke = null;
          case 'sent':
            engine.scheduled.single.remove('scheduling_state');
          case 'already sent':
          case 'hidden live row':
            engine.emit({
              '@type': 'updateNewMessage',
              'message': FakeTdEngine.message(
                id: 7,
                chatId: 2,
                text: 'Hidden live',
              ),
            });
            if (event == 'hidden live row') {
              client.mods.hiddenWords = ['hidden live'];
              engine.emit({
                '@type': 'updateNewMessage',
                'message': FakeTdEngine.message(id: 8, chatId: 2),
              });
            }
            await Future<void>.delayed(Duration.zero);
            expect(
              client.chats[2]!.lastMessage!.id,
              event == 'hidden live row' ? 8 : 7,
            );
            if (event == 'hidden live row') {
              expect(client.visibleMessage(2, 7), isNull);
            }
          case 'retired':
            client.retireSession();
          case 'covered':
            visible = false;
          case 'role':
            client.chats[2]!.canPost = false;
          case 'foreign sender':
            engine.scheduled.single['sender_id'] = {
              '@type': 'messageSenderUser',
              'user_id': 2,
            };
          case 'foreign chat':
            engine.scheduled.single['chat_id'] = 3;
          case 'rescheduled':
            engine.scheduled = [_row(7, seconds: _now + 7200)];
          case 'edited':
            engine.scheduled = [_row(7, text: 'Changed')];
          case 'repeat':
            engine.scheduled = [_row(7, repeat: 86400)];
          case 'expired':
            engine.scheduled = [_row(7, seconds: _now - 1)];
          case 'removed':
            engine.scheduled = [];
          case 'duplicate':
            engine.scheduled = [_row(7), _row(7)];
        }
        wait.complete();
        expect(await pending, TelegramScheduleResult.unavailable);
        engine.scheduled = [_row(7)];
        engine.canDelete = true;
        engine.canRevoke = false;
        visible = true;
        expect(
          await schedule.cancelSending(row, stillCurrent: current),
          TelegramScheduleResult.unavailable,
        );
        expect(engine.edits, isEmpty);
        expect(engine.cancellations, isEmpty);
      });
    }

    for (final event in [
      'permission',
      'role',
      'text',
      'reply',
      'schedule',
      'retired',
      'covered',
      'removed',
    ]) {
      test(
        'Send now rechecks $event and consumes the review exactly once',
        () async {
          final row = (await schedule.load()).single;
          var visible = true;
          final wait = engine.wait = Completer<void>();
          final pending = schedule.sendNow(row, stillCurrent: () => visible);
          switch (event) {
            case 'permission':
              engine.allowed = false;
            case 'role':
              client.chats[2]!.canPost = false;
            case 'text':
              engine.scheduled = [_row(7, text: 'Replacement')];
            case 'reply':
              engine.scheduled = [
                {
                  ..._row(7),
                  'reply_to': {
                    '@type': 'messageReplyToMessage',
                    'chat_id': 3,
                    'message_id': 99,
                  },
                },
              ];
            case 'schedule':
              engine.scheduled = [_row(7, seconds: _now + 7200)];
            case 'retired':
              client.retireSession();
            case 'covered':
              visible = false;
            case 'removed':
              engine.scheduled = [];
          }
          wait.complete();
          expect(await pending, TelegramScheduleResult.unavailable);
          engine.scheduled = [_row(7)];
          engine.allowed = true;
          expect(
            await schedule.sendNow(row, stillCurrent: current),
            TelegramScheduleResult.unavailable,
          );
          expect(engine.edits, isEmpty);
        },
      );
    }

    for (final event in [
      'role',
      'content',
      'time',
      'account',
      'covered',
      'denied',
    ]) {
      test('reschedule abandoned on $event change', () async {
        final row = (await schedule.load()).single;
        engine.wait = Completer();
        var visible = true;
        final pending = schedule.reschedule(
          row,
          later,
          stillCurrent: () => visible,
        );
        switch (event) {
          case 'role':
            client.chats[2]!.canPost = false;
          case 'content':
            engine.scheduled = [_row(7, text: 'Replacement')];
          case 'time':
            engine.scheduled = [_row(7, seconds: _now + 1800)];
          case 'account':
            client.retireSession();
          case 'covered':
            visible = false;
          case 'denied':
            engine.allowed = false;
        }
        engine.wait!.complete();
        expect(await pending, isFalse);
        expect(engine.edits, isEmpty);
      });
    }
    test(
      'rejects duplicate IDs, foreign chats and ambiguous schedule states',
      () async {
        for (final rows in [
          [_row(2), _row(2)],
          [
            {..._row(2), 'chat_id': 3},
          ],
          [
            {..._row(3), 'scheduling_state': null},
          ],
        ]) {
          engine.scheduled = rows;
          await expectLater(schedule.load(), throwsFormatException);
        }
      },
    );
  });

  group('M30 scheduled Send now', () {
    Finder key(String value) => find.byKey(ValueKey('telegram-$value'));
    final now = key('scheduled-send-now-7');
    final confirm = key('confirm-send-now');
    final composer = key('composer');
    final cancel = key('scheduled-cancel-7');
    final confirmCancel = key('confirm-cancel-scheduled');
    Future<void> open(WidgetTester tester, {bool canary = true}) async {
      await start();
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            controller: _Owner(client),
            chatId: 2,
            canaryFeatures: canary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(composer, 'Keep my draft');
      await tester.tap(key('chat-menu'));
      await tester.pumpAndSettle();
      await tester.tap(key('schedule-list'));
      await tester.pumpAndSettle();
      expect(find.text('Reminder'), findsOneWidget);
      expect(find.byTooltip('Reschedule'), findsOneWidget);
    }

    testWidgets('only a renewed explicit review releases the selected text', (
      tester,
    ) async {
      await open(tester);
      expect(now, findsOneWidget);
      await tester.tap(now);
      await tester.pumpAndSettle();
      expect(find.text('Peer'), findsOneWidget);
      expect(find.text('Reminder'), findsOneWidget);
      final stale = tester.widget<FilledButton>(confirm).onPressed!;
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(now);
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(engine.edits, isEmpty);
      final action = tester.widget<FilledButton>(confirm).onPressed!;
      action();
      action();
      await tester.pumpAndSettle();
      expect(engine.edits.single, {
        '@type': 'editMessageSchedulingState',
        'chat_id': 2,
        'message_id': 7,
        'scheduling_state': null,
      });
      expect(find.text('No scheduled messages'), findsOneWidget);
      expect(
        engine.requests.where(
          (r) => const {
            'sendMessage',
            'deleteMessages',
            'resendMessages',
          }.contains(r['@type']),
        ),
        isEmpty,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(composer).controller!.text,
        'Keep my draft',
      );
    });

    testWidgets('unknown delivery never replays or exposes the diagnostic', (
      tester,
    ) async {
      await open(tester);
      engine.uncertain = true;
      expect(now, findsOneWidget);
      await tester.tap(now);
      await tester.pumpAndSettle();
      final action = tester.widget<FilledButton>(confirm).onPressed!;
      action();
      await tester.pumpAndSettle();
      action();
      await tester.pumpAndSettle();
      expect(engine.edits, hasLength(1));
      expect(find.textContaining('Private diagnostic'), findsNothing);
      expect(find.textContaining('Delivery is unconfirmed'), findsOneWidget);
      expect(find.text('Reminder'), findsOneWidget);
    });

    testWidgets('regular schedule remains reschedule-only', (tester) async {
      await open(tester, canary: false);
      expect(now, findsNothing);
      expect(cancel, findsNothing);
      expect(engine.edits, isEmpty);
    });

    testWidgets(
      'Cancel sending requires fresh review and preserves the draft',
      (tester) async {
        await open(tester);
        expect(cancel, findsOneWidget);
        final before = engine.requests.length;
        await tester.tap(cancel);
        await tester.pumpAndSettle();
        expect(find.text('Peer'), findsOneWidget);
        expect(find.text('Reminder'), findsOneWidget);
        expect(confirm, findsNothing);
        final stale = tester.widget<FilledButton>(confirmCancel).onPressed!;
        await tester.tap(find.text('Back'));
        await tester.pumpAndSettle();
        await tester.tap(cancel);
        await tester.pumpAndSettle();
        stale();
        await tester.pumpAndSettle();
        expect(engine.cancellations, isEmpty);
        final action = tester.widget<FilledButton>(confirmCancel).onPressed!;
        action();
        action();
        await tester.pumpAndSettle();
        expect(engine.cancellations.single, {
          '@type': 'deleteMessages',
          'chat_id': 2,
          'message_ids': [7],
          'revoke': false,
        });
        expect(engine.edits, isEmpty);
        expect(find.text('No scheduled messages'), findsOneWidget);
        expect(engine.requests.skip(before).map((r) => r['@type']), [
          'getMessageProperties',
          'getChatScheduledMessages',
          'deleteMessages',
          'getChatScheduledMessages',
        ]);
        expect(client.messagesOf(2).single.id, 3);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(composer).controller!.text,
          'Keep my draft',
        );
      },
    );

    testWidgets('Cancel sending never replays an uncertain deletion', (
      tester,
    ) async {
      await open(tester);
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      engine.uncertain = true;
      expect(cancel, findsOneWidget);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      final action = tester.widget<FilledButton>(confirmCancel).onPressed!;
      action();
      await tester.pumpAndSettle();
      action();
      await tester.pumpAndSettle();
      expect(engine.cancellations, hasLength(1));
      expect(engine.edits, isEmpty);
      expect(find.textContaining('Private diagnostic'), findsNothing);
      expect(
        find.textContaining('Couldn’t confirm the result.'),
        findsOneWidget,
      );
      expect(find.text('Reminder'), findsOneWidget);
    });
  });

  testWidgets('M30 scheduled messages retire with the login', (tester) async {
    await start();
    await tester.pump();
    schedule = TelegramSchedule(client, client.chats[2]!);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramScheduleScreen(
          schedule: schedule,
          session: client,
          current: current,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Reminder'), findsOneWidget);
    expect(find.byIcon(Icons.edit_calendar_outlined), findsOneWidget);
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateClosed'},
    });
    await tester.pumpAndSettle();
    expect(find.text('Reminder'), findsNothing);
    expect(find.byIcon(Icons.edit_calendar_outlined), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
