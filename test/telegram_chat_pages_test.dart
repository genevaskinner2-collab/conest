import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/build_info.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'support/fake_td_engine.dart';

class _PageEngine extends FakeTdEngine {
  _PageEngine() : super(loggedIn: true) {
    addChat(10, 'Current', unread: 3);
    addChat(20, 'Archived', unread: 1)['positions'] = [
      {
        'list': {'@type': 'chatListArchive'},
        'order': '50',
      },
    ];
  }

  bool initial = true;
  final pages = <Completer<Map<String, dynamic>>>[];

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] != 'loadChats') {
      return super.send(request, timeout: timeout);
    }
    if (initial) {
      if ((request['chat_list'] as Map)['@type'] == 'chatListMain' &&
          !requests.any((r) => r['@type'] == 'loadChats')) {
        return super.send(request, timeout: timeout);
      }
      requests.add(request);
      return {'@type': 'ok'};
    }
    requests.add(request);
    final page = Completer<Map<String, dynamic>>();
    pages.add(page);
    return page.future;
  }

  void receive(int id, String title) {
    emit({'@type': 'updateNewChat', 'chat': addChat(id, title, unread: 2)});
  }
}

void main() {
  late _PageEngine engine;
  late TelegramClient client;
  setUp(() {
    engine = _PageEngine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: '/tmp/fake/db',
      filesDirectory: '/tmp/fake/files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
  });

  Future<void> start() async {
    await client.start();
    await Future<void>.delayed(Duration.zero);
    expect(client.bridgeLogin, isNotNull);
    expect(
      engine.requests.where((r) => r['@type'] == 'loadChats'),
      hasLength(2),
    );
    engine.initial = false;
  }

  Future<void> show(WidgetTester tester, {bool canary = true}) async {
    await client.start();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: TelegramChatList(
            client: client,
            canaryFeatures: canary,
            open: (_) => fail('Paging must not open a chat'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.bridgeLogin, isNotNull);
    engine.initial = false;
  }

  Finder next(String list) => find.byKey(ValueKey('telegram-next-chats-$list'));
  Finder tab(String list) => find.byKey(ValueKey('telegram-tab-$list'));

  // Run once per release channel with --dart-define=CONEST_BUILD_CHANNEL=...
  const channel = String.fromEnvironment('CONEST_BUILD_CHANNEL');
  testWidgets(
    'M30 release chat search stays local on $channel',
    (tester) async {
      final build = await ConestBuildInfo.load(
        packageInfoLoader: () async => PackageInfo(
          appName: 'Conest',
          packageName: 'conest',
          version: '0.4.3',
          buildNumber: '1',
        ),
      );
      expect(build.channel.label, channel);
      engine.addChat(30, 'Second thread');
      await show(tester, canary: build.canaryFeatures);
      expect(find.text('Current'), findsOneWidget);
      expect(find.text('Second thread'), findsOneWidget);
      final before = engine.requests.length;
      final search = find.byKey(const ValueKey('telegram-search'));
      expect(search, findsOneWidget, reason: 'Missing chat filter on $channel');
      await tester.enterText(search, 'SECOND');
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsNothing);
      expect(find.text('Second thread'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('telegram-clear-search')));
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsOneWidget);
      expect(client.chats[10]!.unread, 3);
      expect(engine.requests, hasLength(before));
    },
    skip: channel != 'canary' && channel != 'nightly',
  );

  testWidgets(
    'M30 chat 101 appears without sending the filter or marking read',
    (tester) async {
      for (var i = 1; i < 100; i++) {
        engine.addChat(1000 + i, 'Thread $i');
      }
      await show(tester);
      expect(client.chatList(), hasLength(100));
      final initial = engine.requests.length;
      final login = client.bridgeLogin;
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'buried');
      await tester.pumpAndSettle();
      final load = tester.widget<TextButton>(next('main')).onPressed!;
      load();
      load();
      await tester.pump();
      expect(engine.pages, hasLength(1));
      expect(next('main'), findsNothing);
      expect(engine.requests.skip(initial).single, {
        '@type': 'loadChats',
        'chat_list': {'@type': 'chatListMain'},
        'limit': 100,
      });
      engine.receive(999, 'Buried thread');
      engine.pages.single.complete({'@type': 'ok'});
      await tester.pumpAndSettle();
      expect(find.text('Buried thread'), findsOneWidget);
      expect(tester.widget<TextField>(search).controller!.text, 'buried');
      expect(client.chats[10]!.unread, 3);
      expect(client.chats[999]!.unread, 2);
      expect(client.bridgeLogin, same(login));
      load();
      await tester.pumpAndSettle();
      expect(engine.requests, hasLength(initial + 1));
    },
  );

  testWidgets('M30 folder retries and archive completion stay on their tab', (
    tester,
  ) async {
    await show(tester);
    final old = tester.widget<TextButton>(next('main')).onPressed!;
    await tester.tap(tab('folder:7'));
    await tester.pumpAndSettle();
    old();
    expect(engine.pages, isEmpty);
    await tester.tap(next('folder:7'));
    await tester.pump();
    expect(engine.requests.last['chat_list'], {
      '@type': 'chatListFolder',
      'chat_folder_id': 7,
    });
    await tester.tap(tab('archive'));
    await tester.pumpAndSettle();
    expect(next('archive'), findsNothing);
    engine.pages.single.completeError(const TdError(503, 'private detail'));
    await tester.pumpAndSettle();
    expect(find.text('Archived'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.tap(next('archive'));
    await tester.pump();
    expect(engine.requests.last['chat_list'], {'@type': 'chatListArchive'});
    engine.pages.last.completeError(const TdError(404, 'complete'));
    await tester.pumpAndSettle();
    expect(next('archive'), findsNothing);
    await tester.tap(tab('folder:7'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.refresh), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.tap(next('folder:7'));
    await tester.pump();
    engine.pages.last.complete({'@type': 'ok'});
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.refresh), findsNothing);
    expect(next('folder:7'), findsOneWidget);
    expect(client.chats[20]!.unread, 1);
    expect(engine.pages, hasLength(3));
    expect(
      engine.requests.map((r) => r['@type']),
      isNot(contains('viewMessages')),
    );
  });

  testWidgets('M30 chat paging stays off outside the canary', (tester) async {
    await show(tester, canary: false);
    expect(next('main'), findsNothing);
    expect(find.text('Current'), findsOneWidget);
    expect(engine.pages, isEmpty);
  });

  test('M30 a retired login cannot finish a page for the same actor', () async {
    await start();
    final previous = client.bridgeLogin;
    final page = client.nextChatPage('main')!;
    page.run();
    expect(client.nextChatPage('archive'), isNull);
    engine.initial = true;
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateReady'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(client.bridgeLogin, isNot(same(previous)));
    engine.initial = false;
    final fresh = client.nextChatPage('main')!;
    engine.pages.single.completeError(const TdError(404, 'complete'));
    await Future<void>.delayed(Duration.zero);
    expect(client.nextChatPage('main')!.retry, isFalse);
    page.run();
    expect(engine.pages, hasLength(1));
    fresh.run();
    expect(engine.pages, hasLength(2));
    await client.close();
    engine.pages.last.completeError(const TdError(503, 'private detail'));
    await Future<void>.delayed(Duration.zero);
    expect(client.nextChatPage('main'), isNull);
    expect(client.retryChats, isNull);
  });

  test('M30 folder replacement cancels an older folder completion', () async {
    await start();
    expect(client.nextChatPage('folder:8'), isNull);
    final page = client.nextChatPage('folder:7')!;
    page.run();
    engine.emit({
      '@type': 'updateChatFolders',
      'chat_folders': [
        {'@type': 'chatFolderInfo', 'id': 7, 'title': 'New folder'},
      ],
    });
    await Future<void>.delayed(Duration.zero);
    engine.pages.single.completeError(const TdError(404, 'complete'));
    await Future<void>.delayed(Duration.zero);
    expect(client.nextChatPage('folder:7')!.retry, isFalse);
    expect(client.folders.single.title, 'New folder');
  });

  test('M30 list pages stop at the local chat bound', () async {
    await start();
    for (var i = client.chats.length; i < maxTelegramChats - 1; i++) {
      engine.receive(2000 + i, 'Room $i');
    }
    await Future<void>.delayed(Duration.zero);
    client.nextChatPage('main')!.run();
    expect(engine.requests.last['limit'], 1);
    engine.receive(999, 'Last');
    engine.pages.single.complete({'@type': 'ok'});
    await Future<void>.delayed(Duration.zero);
    expect(client.chats, hasLength(maxTelegramChats));
    expect(client.nextChatPage('main'), isNull);
    expect(client.nextChatPage('folder:7'), isNull);
    expect(client.chats[10]!.unread, 3);
  });
}
