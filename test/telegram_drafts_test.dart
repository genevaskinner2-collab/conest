import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'First',
      messages: [
        FakeTdEngine.message(id: 1, chatId: 10, text: 'Original'),
        FakeTdEngine.message(
          id: 2,
          chatId: 10,
          text: 'My message',
          sender: 1,
          outgoing: true,
        ),
      ],
    );
    addChat(11, 'Second');
  }

  Completer<void>? beforeSend;
  Completer<void>? afterSend;
  bool reject = false;
  int attempts = 0;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] != 'sendMessage') {
      return super.send(request, timeout: timeout);
    }
    attempts++;
    if (reject) throw const TdError(503, 'fixture');
    if (beforeSend case final barrier?) await barrier.future;
    final answer = await super.send(request, timeout: timeout);
    if (afterSend case final barrier?) await barrier.future;
    return answer;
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

TelegramClient _client(_Engine engine) {
  final client = TelegramClient(
    engine: engine,
    keys: const TelegramApiKeys(1, 'fake'),
    databaseDirectory: '/tmp/fake/db',
    filesDirectory: '/tmp/fake/files',
    databaseKey: 'fixture',
  );
  addTearDown(client.dispose);
  return client;
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late GlobalKey<NavigatorState> nav;
  final field = find.byKey(const ValueKey('telegram-composer'));
  final send = find.byKey(const ValueKey('telegram-send'));
  String draft(WidgetTester tester) =>
      tester.widget<TextField>(field).controller!.text;

  setUp(() {
    engine = _Engine();
    client = _client(engine);
    nav = GlobalKey<NavigatorState>();
  });

  Future<void> start(WidgetTester tester) async {
    final owner = _Owner(client);
    await client.start();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                for (final id in [10, 11])
                  TextButton(
                    onPressed: () => openTelegramChat(
                      context,
                      owner,
                      id,
                      client: client,
                      actor: client.selfUserId,
                    ),
                    child: Text('Open $id'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.bridgeLogin, isNotNull);
  }

  Future<void> open(WidgetTester tester, [int id = 10]) async {
    await tester.tap(find.text('Open $id'));
    await tester.pumpAndSettle();
    expect(field, findsOneWidget);
  }

  Future<void> leave(WidgetTester tester) async {
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(field, findsNothing);
  }

  Future<void> choose(WidgetTester tester, {bool edit = false}) async {
    final bubble = find.byKey(ValueKey('telegram-message-${edit ? 2 : 1}'));
    await tester.longPressAt(tester.getTopLeft(bubble) + const Offset(20, 10));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey(edit ? 'telegram-edit' : 'telegram-reply')),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('M30 drafts restore per chat and send only a current reply', (
    tester,
  ) async {
    await start(tester);
    await open(tester);
    await choose(tester);
    await tester.enterText(field, '  unfinished\nline two  ');
    await leave(tester);
    await open(tester, 11);
    expect(draft(tester), isEmpty);
    await tester.enterText(field, 'Another chat');
    await leave(tester);
    await open(tester);
    expect(draft(tester), '  unfinished\nline two  ');
    expect(find.text('Original'), findsNWidgets(2));
    await tester.tap(send);
    await tester.pumpAndSettle();
    final request = engine.requests.singleWhere(
      (r) => r['@type'] == 'sendMessage',
    );
    expect((request['reply_to'] as Map)['message_id'], 1);
    expect(draft(tester), isEmpty);
    await leave(tester);
    await open(tester, 11);
    expect(draft(tester), 'Another chat');
    await leave(tester);
    await open(tester);
    expect(draft(tester), isEmpty);
    await leave(tester);
  });

  testWidgets('M30 drafts keep text when a reply target changes while away', (
    tester,
  ) async {
    await start(tester);
    await open(tester);
    await choose(tester);
    await tester.enterText(field, 'Keep this');
    await leave(tester);
    engine.emit({
      '@type': 'updateMessageContent',
      'chat_id': 10,
      'message_id': 1,
      'new_content': FakeTdEngine.message(
        id: 1,
        chatId: 10,
        text: 'Changed',
      )['content'],
    });
    await tester.pumpAndSettle();
    await open(tester);
    expect(draft(tester), 'Keep this');
    expect(find.byIcon(Icons.close), findsNothing);
    expect(client.draftReply(10), isNull);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(
      engine.requests
          .singleWhere((r) => r['@type'] == 'sendMessage')
          .containsKey('reply_to'),
      isFalse,
    );
    await leave(tester);
  });

  testWidgets('M30 drafts never restore an in-progress edit as a new message', (
    tester,
  ) async {
    await start(tester);
    await open(tester);
    await tester.enterText(field, 'My unsent text');
    await choose(tester, edit: true);
    await tester.enterText(field, 'Unsubmitted edit');
    await leave(tester);
    await open(tester);
    expect(draft(tester), 'My unsent text');
    await choose(tester, edit: true);
    await tester.enterText(field, 'Submitted edit');
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(draft(tester), 'My unsent text');
    expect(engine.attempts, 0);
    expect(
      engine.requests.where((r) => r['@type'] == 'editMessageText'),
      hasLength(1),
    );
    await leave(tester);
  });

  for (final changed in [false, true]) {
    testWidgets(
      'M30 drafts clear a reopened composer only on the matching send changed=$changed',
      (tester) async {
        await start(tester);
        await open(tester);
        await tester.enterText(field, 'Same words');
        engine.beforeSend = Completer<void>();
        await tester.tap(send);
        await tester.pump();
        expect(engine.attempts, 1);
        await leave(tester);
        await open(tester);
        expect(draft(tester), 'Same words');
        await tester.tap(send);
        await tester.pump();
        expect(engine.attempts, 1);
        if (changed) {
          await tester.enterText(field, 'A new version');
          await tester.enterText(field, 'Same words');
        }
        engine.beforeSend!.complete();
        await tester.pumpAndSettle();
        expect(draft(tester), changed ? 'Same words' : '');
        await leave(tester);
        await open(tester);
        expect(draft(tester), changed ? 'Same words' : '');
        await leave(tester);
      },
    );
  }

  testWidgets(
    'M30 drafts survive a rejected file and supersede a failed caption',
    (tester) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'My caption');
      final saved = client.draftOf(10)!;
      engine.reject = true;
      await expectLater(
        client.sendFile(10, '/fake/file', caption: saved.text, draft: saved),
        throwsA(isA<TdError>()),
      );
      expect(client.draftOf(10), same(saved));
      engine.reject = false;
      engine.failSends = true;
      await client.sendFile(
        10,
        '/fake/file',
        caption: saved.text,
        draft: saved,
      );
      expect(draft(tester), isEmpty);
      // Replace the caption before the pending message's failure arrives.
      tester.widget<TextField>(field).controller!.text = 'New text';
      await tester.pumpAndSettle();
      expect(draft(tester), 'New text');
      await leave(tester);
      await open(tester);
      expect(draft(tester), 'New text');
      await leave(tester);
    },
  );

  testWidgets(
    'M30 drafts correlate early failures across unrelated completions',
    (tester) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'Please retry');
      engine.failSends = true;
      engine.afterSend = Completer<void>();
      await tester.tap(send);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      engine.emit({
        '@type': 'updateMessageSendFailed',
        'old_message_id': 7654321,
        'chat_id': 10,
      });
      await tester.pump();
      engine.afterSend!.complete();
      await tester.pumpAndSettle();
      expect(draft(tester), 'Please retry');
      await leave(tester);
      await open(tester);
      expect(draft(tester), 'Please retry');
      await leave(tester);
    },
  );

  for (final early in [false, true]) {
    testWidgets('M30 drafts recover asynchronous failures early=$early', (
      tester,
    ) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'Please retry');
      engine.failSends = true;
      if (early) engine.afterSend = Completer<void>();
      await tester.tap(send);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      engine.afterSend?.complete();
      await tester.pumpAndSettle();
      expect(draft(tester), 'Please retry');
      await leave(tester);
      await open(tester);
      expect(draft(tester), 'Please retry');
      engine.failSends = false;
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(draft(tester), isEmpty);
      await leave(tester);
    });
  }

  testWidgets(
    'M30 drafts cannot cross a same-user login during a pending send',
    (tester) async {
      await start(tester);
      await open(tester);
      final old = client.bridgeLogin!;
      await tester.enterText(field, 'Private');
      final previous = client.draftOf(10)!;
      engine.beforeSend = Completer<void>();
      await tester.tap(send);
      await tester.pump();
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await tester.pumpAndSettle();
      expect(client.bridgeLogin, isNot(same(old)));
      expect(field, findsNothing);
      await leave(tester);
      await open(tester);
      expect(draft(tester), isEmpty);
      await tester.enterText(field, 'Current login');
      client.saveDraft(old, 10, 'Stale write');
      engine.beforeSend!.complete();
      await tester.pumpAndSettle();
      expect(
        await client.sendText(10, previous.text, draft: previous),
        isFalse,
      );
      expect(engine.attempts, 1);
      expect(draft(tester), 'Current login');
      expect(client.draftOf(10)?.text, 'Current login');
      await leave(tester);
    },
  );

  test(
    'M30 drafts are bounded, private and evicted with the chat or session',
    () async {
      for (var i = 1; i <= TelegramClient.maxDrafts; i++) {
        engine.addChat(100 + i, 'Thread $i');
      }
      await client.start();
      await Future<void>.delayed(Duration.zero);
      final login = client.bridgeLogin!;
      final before = engine.requests.length;
      var listUpdates = 0;
      client.addListener(() => listUpdates++);
      client.saveDraft(login, 10, 'Oldest');
      for (var i = 1; i <= TelegramClient.maxDrafts; i++) {
        client.saveDraft(login, 100 + i, 'private $i');
      }
      expect(client.draftOf(10), isNull);
      expect(client.draftOf(101)?.text, 'private 1');
      expect(client.exportChat(101), isNot(contains('private 1')));
      client.saveDraft(login, 101, 'x' * (maxTelegramTextChars + 1));
      expect(client.draftOf(101), isNull);
      expect(listUpdates, 0);
      expect(engine.requests, hasLength(before));
      client.chats.remove(102);
      client.refresh();
      engine.emit({
        '@type': 'updateNewChat',
        'chat': engine.addChat(102, 'Replaced'),
      });
      await Future<void>.delayed(Duration.zero);
      expect(client.draftOf(102), isNull);
      expect(client.draftOf(103), isNotNull);
      client.retireSession();
      expect(client.draftOf(103), isNull);
      expect(client.saveDraft(login, 103, 'Stale login'), isNull);
    },
  );
}
