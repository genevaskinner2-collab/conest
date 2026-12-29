import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_invites.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _link = 'https://t.me/+Fixture_Synthetic123';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);
  final preview = <String, dynamic>{
    '@type': 'chatInviteLinkInfo',
    'chat_id': 0,
    'accessible_for': 0,
    'type': {'@type': 'inviteLinkChatTypeChannel'},
    'title': 'Book club',
    'member_count': 123,
    'creates_join_request': false,
    'is_public': false,
  };
  final answer = <String, dynamic>{
    '@type': 'chatJoinResultSuccess',
    'chat_id': -15,
  };
  final room = <String, dynamic>{
    '@type': 'chat',
    'id': -15,
    'title': 'Book club',
    'type': {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 41,
      'is_channel': true,
    },
  };
  Completer<void>? release;
  Completer<void>? submitting;
  bool uncertain = false;

  int count(String type) => requests.where((r) => r['@type'] == type).length;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'checkChatInviteLink':
        requests.add(request);
        await release?.future;
        return preview;
      case 'joinChatByInviteLink':
        requests.add(request);
        await submitting?.future;
        if (uncertain) throw StateError('failed $_link');
        return answer;
      case 'getChat':
        requests.add(request);
        return room;
      case 'searchContacts':
        requests.add(request);
        return {'@type': 'users', 'user_ids': <int>[]};
    }
    return super.send(request, timeout: timeout);
  }
}

void main() {
  test('M30 native and fallback checks pin target, grant and deadline', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramInvites.nativeReview, mode == '1');
    int check(int age, {int grant = 0, int remaining = 0, int flags = 3}) =>
        TelegramInvites.review(
          chat: -15,
          flags: flags,
          grant: grant,
          fresh: -15,
          rights: flags,
          remaining: remaining,
          elapsedMs: age,
        );
    expect(check(59999), 1);
    expect(check(60000), 0);
    expect(check(998, grant: 10, remaining: 9), 1);
    expect(check(998, grant: 10, remaining: 6), 0);
    expect(check(998, grant: 10, remaining: 11), 0);
    expect(check(10000, grant: 10, remaining: 1), 0);
    expect(check(12, flags: 35), 0);
    expect(check(12, flags: 67), 0);
  });

  group('M30 Telegram invite links', () {
    late _Engine engine;
    late TelegramClient client;
    late TelegramInvitation invite;
    bool active() => true;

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
      invite = TelegramInvitation(client);
      addTearDown(invite.close);
    });

    Future<TelegramInviteReview> review() async =>
        (await invite.review(_link, stillCurrent: active))!;

    test(
      'only an exact manually entered invitation URL can reach TDLib',
      () async {
        for (final url in [
          'http://t.me/+Fixture_Synthetic123',
          'https://t.me.example/+Fixture_Synthetic123',
          'https://t.me/username',
          'https://t.me/+abc',
          '$_link?query',
          '$_link#hash',
          '$_link/extra',
          '$_link%20',
          '$_link\u0000',
        ]) {
          expect(await invite.review(url, stillCurrent: active), isNull);
        }
        expect(engine.count('checkChatInviteLink'), 0);
        final shown = await review();
        expect(shown.title, 'Book club');
        expect(shown.approval, isFalse);
        expect(shown.channel, isTrue);
        expect(engine.count('checkChatInviteLink'), 1);
        expect(engine.count('joinChatByInviteLink'), 0);
        final result = await invite.joinConfirmed(shown, stillCurrent: active);
        expect(result?.chat?.kind, TgChatKind.channel);
        expect(result?.chat, same(client.chats[-15]));
        expect(result?.requested, false);
        expect(engine.count('checkChatInviteLink'), 2);
        expect(engine.count('joinChatByInviteLink'), 1);
        expect(engine.count('getChat'), 1);
        expect(engine.count('viewMessages'), 0);
        expect(engine.count('sendMessage'), 0);
        expect(await invite.joinConfirmed(shown, stillCurrent: active), isNull);
        expect(engine.count('joinChatByInviteLink'), 1);
      },
    );

    test('an approval request is distinct from a confirmed join', () async {
      engine.preview['creates_join_request'] = true;
      engine.preview['type'] = {'@type': 'inviteLinkChatTypeBasicGroup'};
      engine.answer
        ..clear()
        ..['@type'] = 'chatJoinResultRequestSent';
      const link = 'https://t.me/joinchat/FixtureFake';
      final shown = (await invite.review(link, stillCurrent: active))!;
      expect(shown.approval, isTrue);
      expect(shown.channel, isFalse);
      final result = await invite.joinConfirmed(shown, stillCurrent: active);
      expect(result?.chat, isNull);
      expect(result?.requested, true);
      expect(engine.count('getChat'), 0);
      expect(engine.requests.last, {
        '@type': 'joinChatByInviteLink',
        'invite_link': link,
      });
    });

    for (final (key, value) in <(String, Object?)>[
      ('@type', 'error'),
      ('title', 'Different room'),
      ('title', 'Different\u202eroon'),
      ('chat_id', -32),
      ('type', {'@type': 'inviteLinkChatTypeSupergroup'}),
      ('is_public', true),
      ('creates_join_request', true),
      ('creates_join_request', null),
      ('accessible_for', 7),
      ('subscription_info', {'can_reuse': true}),
      ('verification_status', {'@type': 'verificationStatus', 'is_scam': true}),
    ]) {
      test('a change to $key = $value retires confirmation', () async {
        final shown = await review();
        engine.preview[key] = value;
        expect(await invite.joinConfirmed(shown, stillCurrent: active), isNull);
        expect(engine.count('joinChatByInviteLink'), 0);
        expect(invite.submitted, isFalse);
        engine.preview['title'] = 'Book club';
        expect(await invite.joinConfirmed(shown, stillCurrent: active), isNull);
        expect(engine.count('checkChatInviteLink'), 2);
      });
    }

    for (final change in ['close', 'logout', 'covered']) {
      test('a delayed recheck cannot join after $change', () async {
        final shown = await review();
        engine.release = Completer<void>();
        var visible = true;
        final pending = invite.joinConfirmed(
          shown,
          stillCurrent: () => visible,
        );
        expect(engine.count('checkChatInviteLink'), 2);
        expect(await invite.joinConfirmed(shown, stillCurrent: active), isNull);
        switch (change) {
          case 'close':
            invite.close();
          case 'logout':
            client.retireSession();
          case 'covered':
            visible = false;
        }
        engine.release!.complete();
        expect(await pending, isNull);
        expect(engine.count('joinChatByInviteLink'), 0);
      });
    }

    for (final result in [
      'timeout',
      'guard',
      'id',
      'title',
      'type',
      'logout',
    ]) {
      test('no replay or opening after $result', () async {
        engine.preview['chat_id'] = -15;
        final shown = await review();
        switch (result) {
          case 'timeout':
            engine.uncertain = true;
          case 'guard':
            engine.answer['@type'] = 'chatJoinResultGuardBotApprovalRequired';
          case 'id':
            engine.answer['chat_id'] = -41;
          case 'title':
            engine.room['title'] = 'Different';
          case 'type':
            engine.room['type'] = {
              '@type': 'chatTypeSupergroup',
              'is_channel': false,
              'supergroup_id': 41,
            };
          case 'logout':
            engine.submitting = Completer<void>();
        }
        final pending = invite.joinConfirmed(shown, stillCurrent: active);
        await Future<void>.delayed(Duration.zero);
        if (engine.submitting case final gate?) {
          client.retireSession();
          gate.complete();
        }
        expect(await pending, isNull);
        expect(invite.submitted, isTrue);
        expect(await invite.review(_link, stillCurrent: active), isNull);
        expect(engine.count('joinChatByInviteLink'), 1);
        expect(engine.count('getGuardBotWebAppUrl'), 0);
        expect(client.chats, isEmpty);
      });
    }

    testWidgets(
      'a person reviews, joins, then explicitly opens the destination',
      (tester) async {
        final opened = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: TelegramChatList(
                client: client,
                open: opened.add,
                canaryFeatures: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        Future<void> tap(String id) async {
          await tester.tap(key(id));
          await tester.pumpAndSettle();
        }

        await tap('new-chat');
        await tap('by-invitation');
        await tester.enterText(key('invite-link'), _link);
        await tester.pump();
        expect(engine.count('checkChatInviteLink'), 0);
        await tap('invite-review');
        expect(find.text('Book club'), findsOneWidget);
        expect(find.text(_link), findsNothing);
        expect(engine.count('joinChatByInviteLink'), 0);
        await tap('invite-confirm');
        expect(engine.count('joinChatByInviteLink'), 1);
        expect(opened, isEmpty);
        await tap('invite-open');
        expect(opened, [-15]);
        expect(engine.count('viewMessages'), 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
