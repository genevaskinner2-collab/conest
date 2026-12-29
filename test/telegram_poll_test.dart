import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_poll.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _chat = -1005;
const _message = 35;
Map<String, dynamic> _option(
  String label, [
  Map<String, dynamic> change = const {},
]) => {
  '@type': 'pollOption',
  'id': 'id-$label',
  'text': {'@type': 'formattedText', 'text': label},
  'is_chosen': false,
  'is_being_chosen': false,
  'vote_percentage': label == 'Yes' ? 85 : 15,
  ...change,
};
Map<String, dynamic> _content([Map<String, dynamic> change = const {}]) => {
  '@type': 'messagePoll',
  'description': {'@type': 'formattedText', 'text': 'This weekend'},
  'poll': {
    '@type': 'poll',
    'id': '1234567890987654321',
    'question': {'@type': 'formattedText', 'text': 'Meet up?'},
    'options': [_option('Yes'), _option('No')],
    'option_order': [1, 0],
    'country_codes': [],
    'members_only': false,
    'allows_multiple_answers': false,
    'can_get_voters': false,
    'can_see_results': false,
    'is_anonymous': true,
    'type': {'@type': 'pollTypeRegular'},
    'is_closed': false,
    'close_date': 0,
    ...change,
  },
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(_chat, 'News', type: 'channel', messages: [row])['type'] = {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 5,
      'is_channel': true,
    };
  }
  Map<String, dynamic> row = FakeTdEngine.message(
    id: _message,
    chatId: _chat,
    content: _content(),
  );
  final lookup = Completer<void>();
  Completer<void>? release;
  Object? failure;
  Iterable<Map<String, Object?>> get votes =>
      requests.where((r) => r['@type'] == 'setPollAnswer');

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getSupergroup':
        return {
          '@type': 'supergroup',
          'id': 5,
          'is_channel': true,
          'status': {'@type': 'chatMemberStatusMember'},
        };
      case 'getMessage':
        requests.add(request);
        if (!lookup.isCompleted) lookup.complete();
        await release?.future;
        return row;
      case 'setPollAnswer':
        requests.add(request);
        if (failure case final error?) throw error;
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
    'M30 poll order uses original wire indexes and hides undisclosed results',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPoll.native, mode == '1');
      final content = TgContent.parse(_content());
      expect(content.kind, TgContentKind.poll);
      expect(content.text, 'Meet up?\nThis weekend\nNo\nYes');
      final poll = content.poll!;
      expect(poll.id, 1234567890987654321);
      expect(poll.answerable, isTrue);
      expect(poll.options.map((o) => o.index), [1, 0]);
      expect(poll.options.map((o) => o.percentage), [null, null]);
      final results = TgContent.parse(
        _content({'can_see_results': true}),
      ).poll!;
      expect(results.options.map((o) => o.percentage), [15, 85]);
      expect(poll.sameBallot(results), isTrue);
      for (final order in [
        [0],
        [1, 1],
        [0, 2],
        [0, -1],
        [0, '1'],
        [1, 0, 2],
      ]) {
        expect(TgContent.parse(_content({'option_order': order})).poll, isNull);
      }
      expect(
        TgContent.parse(
          _content({'options': List.filled(65, _option('Yes'))}),
        ).poll,
        isNull,
      );
    },
  );

  test('M30 restricted polls and unsupported answers remain read-only', () {
    for (final fields in <Map<String, dynamic>>[
      {'is_anonymous': false},
      {'can_get_voters': true},
      {'allows_multiple_answers': true},
      {
        'type': {'@type': 'pollTypeQuiz'},
      },
      {'is_closed': true},
      {'close_date': 1},
      {
        'vote_restriction_reason': {'@type': 'unknown'},
      },
      {
        'country_codes': ['XX'],
      },
      {'members_only': true},
      for (final field in <Map<String, dynamic>>[
        {'is_chosen': true},
        {'is_being_chosen': true},
        {'id': ''},
        {
          'media': {'@type': 'pollMediaLink'},
        },
      ])
        {
          'options': [_option('Yes', field), _option('No')],
        },
    ]) {
      expect(
        TgContent.parse(_content(fields)).poll!.answerable,
        isFalse,
        reason: fields.toString(),
      );
    }
  });

  group('M30 Telegram poll', () {
    late _Engine engine;
    late TelegramClient client;
    bool active() => true;
    TelegramBallot open() => TelegramBallot.open(
      client,
      client.chats[_chat]!,
      client.visibleMessage(_chat, _message)!,
    )!;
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
      await client.loadOlder(_chat);
    });

    test(
      'an in-flight vote excludes a duplicate and never replays on timeout',
      () async {
        engine.release = Completer<void>();
        engine.failure = const TdError(0, 'fixture timed out');
        final ballot = open();
        final first = ballot.submit(1, stillCurrent: active);
        await engine.lookup.future;
        expect(
          await open().submit(0, stillCurrent: active),
          TelegramDelivery.failed,
        );
        engine.release!.complete();
        expect(await first, TelegramDelivery.pending);
        expect(
          await ballot.submit(1, stillCurrent: active),
          TelegramDelivery.failed,
        );
        expect(engine.votes, hasLength(1));
      },
    );

    for (final change in [
      'logout',
      'dismiss',
      'public',
      'order',
      'closed',
      'option',
      'id',
      'actor',
      'chosen',
    ]) {
      test('fresh lookup rejects $change', () async {
        engine.release = Completer<void>();
        var visible = true;
        final result = open().submit(0, stillCurrent: () => visible);
        await engine.lookup.future;
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'dismiss':
            visible = false;
          case 'public':
            engine.row['content'] = _content({'is_anonymous': false});
          case 'order':
            engine.row['content'] = _content({
              'option_order': [0, 1],
            });
          case 'closed':
            engine.row['content'] = _content({'is_closed': true});
          case 'option':
            engine.row['content'] = _content({
              'options': [_option('Later'), _option('No')],
            });
          case 'id':
            engine.row['id'] = _message + 1;
          case 'actor':
            engine.row['sender_id'] = {
              '@type': 'messageSenderUser',
              'user_id': 77,
            };
          case 'chosen':
            engine.row['content'] = _content({
              'options': [
                _option('Yes', {'is_chosen': true}),
                _option('No'),
              ],
            });
        }
        engine.release!.complete();
        expect(await result, TelegramDelivery.failed);
        expect(engine.votes, isEmpty);
      });
    }

    testWidgets(
      'a channel reader reviews the ordered options before submitting',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(controller: _Owner(client), chatId: _chat),
          ),
        );
        await tester.pumpAndSettle();
        Finder control(String key) => find.byKey(ValueKey('telegram-$key'));
        final open = control('poll-35');
        final confirm = control('poll-confirm');
        final first = control('option-1');
        final second = control('option-0');
        expect(client.chats[_chat]!.canPost, isFalse);
        await tester.tap(open);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(first).dy,
          lessThan(tester.getTopLeft(second).dy),
        );
        expect(find.text('85%'), findsNothing);
        expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
        await tester.tap(second);
        await tester.pumpAndSettle();
        final stale = tester.widget<FilledButton>(confirm).onPressed!;
        await tester.tap(control('poll-close'));
        await tester.pumpAndSettle();
        stale();
        expect(engine.votes, isEmpty);
        await tester.tap(open);
        await tester.pumpAndSettle();
        await tester.tap(first);
        await tester.pumpAndSettle();
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(engine.votes.single, {
          '@type': 'setPollAnswer',
          'chat_id': _chat,
          'message_id': _message,
          'option_ids': [1],
        });
        expect(confirm, findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
