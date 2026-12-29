import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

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
  const capacity = maxTelegramMessagesPerChat;
  const boundary = 100;
  const newest = boundary + capacity;
  final older = find.byKey(const ValueKey('telegram-load-older'));
  final browse = find.byKey(const ValueKey('telegram-earlier-open'));
  late FakeTdEngine engine;
  late TelegramClient client;
  int count(String type) =>
      engine.requests.where((r) => r['@type'] == type).length;

  Future<void> open(
    WidgetTester tester, {
    required bool canary,
    String kind = 'private',
    int visible = 1,
  }) async {
    engine = FakeTdEngine(loggedIn: true);
    engine.addChat(
      10,
      'History',
      type: kind,
      messages: [
        for (var id = 1; id <= newest; id++)
          FakeTdEngine.message(
            id: id,
            chatId: 10,
            text: id > boundary && id <= newest - visible ? 'filtered' : 'm$id',
          ),
      ],
    );
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: '/tmp/fake/db',
      filesDirectory: '/tmp/fake/files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
    final owner = _Owner(client);
    await client.start();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => openTelegramChat(
                context,
                owner,
                10,
                client: client,
                actor: client.selfUserId,
                canaryFeatures: canary,
              ),
              child: const Text('Open history'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    client.mods.hiddenWords = ['filtered'];
    client.mods.deletedNotice = false;
    await tester.tap(find.text('Open history'));
    await tester.pumpAndSettle();
    expect(count('getChatHistory'), 1);
  }

  for (final canary in [false, true]) {
    testWidgets('full raw window opens distinct older pages, canary=$canary', (
      tester,
    ) async {
      await open(tester, canary: canary);
      final stale = tester.widget<TextButton>(older).onPressed!;
      for (var i = 1; i < capacity ~/ 50; i++) {
        await tester.tap(older);
        await tester.pumpAndSettle();
      }
      expect(client.historyWindowFull(10), isTrue);
      expect(client.messagesOf(10).single.id, newest);
      expect(older, findsNothing);
      expect(browse, findsOneWidget);
      final before = count('getChatHistory');
      stale();
      await tester.pumpAndSettle();
      expect(count('getChatHistory'), before);
      final oldBrowse = tester.widget<TextButton>(browse).onPressed!;
      await tester.tap(browse);
      await tester.pumpAndSettle();
      expect(
        engine.requests.lastWhere(
          (r) => r['@type'] == 'getChatHistory',
        )['from_message_id'],
        boundary + 1,
      );
      expect(find.text('m100'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('telegram-history-query')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('telegram-earlier-next')));
      await tester.pumpAndSettle();
      expect(find.text('m50'), findsOneWidget);
      expect(count('getChatHistory'), before + 2);
      expect(client.visibleMessage(10, 100), isNull);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // A deletion frees one slot. The old viewer action must now be inert.
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [newest - 1],
        'is_permanent': true,
      });
      await tester.pumpAndSettle();
      oldBrowse();
      await tester.pumpAndSettle();
      expect(count('getChatHistory'), before + 2);
      expect(browse, findsNothing);
      expect(older, findsOneWidget);
      await tester.tap(older);
      await tester.pumpAndSettle();
      expect(count('getChatHistory'), before + 3);
      expect(older, findsNothing);
      expect(browse, findsOneWidget);
      expect(client.historyComplete(10), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'verified channel readers can browse beyond the live cap until revoked',
    (tester) async {
      await open(tester, canary: false, kind: 'channel');
      for (var i = 1; i < capacity ~/ 50; i++) {
        await client.loadOlder(10);
      }
      await tester.pumpAndSettle();
      expect(browse, findsNothing);
      void status(String type) => engine.emit({
        '@type': 'updateSupergroup',
        'supergroup': {
          '@type': 'supergroup',
          'id': 10,
          'is_channel': true,
          'status': {'@type': type},
        },
      });
      status('chatMemberStatusMember');
      await tester.pumpAndSettle();
      expect(client.chats[10]!.canPost, isFalse);
      final stale = tester.widget<TextButton>(browse).onPressed!;
      final reads = count('viewMessages');
      final before = count('getChatHistory');
      await tester.tap(browse);
      await tester.pumpAndSettle();
      expect(find.text('m100'), findsOneWidget);
      expect(count('getChatHistory'), before + 1);
      expect(client.visibleMessage(10, 100), isNull);
      final next = tester
          .widget<TextButton>(
            find.byKey(const ValueKey('telegram-earlier-next')),
          )
          .onPressed!;
      status('chatMemberStatusLeft');
      await tester.pumpAndSettle();
      expect(find.text('m100'), findsNothing);
      next();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(browse, findsNothing);
      stale();
      await tester.pumpAndSettle();
      expect(count('getChatHistory'), before + 1);
      expect(count('viewMessages'), reads);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('unsupported channel at capacity offers no ineffective fetch', (
    tester,
  ) async {
    await open(tester, canary: false, kind: 'channel');
    final stale = tester.widget<TextButton>(older).onPressed!;
    for (var i = 1; i < capacity ~/ 50; i++) {
      await client.loadOlder(10);
    }
    await tester.pumpAndSettle();
    stale();
    await tester.pumpAndSettle();
    expect(count('getChatHistory'), capacity ~/ 50);
    expect(older, findsNothing);
    expect(browse, findsNothing);
    expect(
      find.text('This chat has reached its limit of 400 loaded messages.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'ordinary earlier viewer protects new arrivals until a real scroll',
    (tester) async {
      await open(tester, canary: false, visible: 30);
      for (var i = 1; i < capacity ~/ 50; i++) {
        await client.loadOlder(10);
      }
      await tester.pumpAndSettle();
      final list = find.byType(ListView).last;
      final scroll = tester.widget<ListView>(list).controller!;
      for (var i = 0; i < 3 && browse.evaluate().isEmpty; i++) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(browse);
      await tester.pumpAndSettle();
      final reads = count('viewMessages');
      await tester.tap(browse);
      await tester.pumpAndSettle();
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(
          id: newest + 1,
          chatId: 10,
          text: 'latest',
        ),
      });
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-earlier-latest')));
      await tester.pumpAndSettle();
      expect(find.text('latest'), findsOneWidget);
      expect(count('viewMessages'), reads);
      await tester.drag(list, const Offset(0, 350));
      await tester.pumpAndSettle();
      await tester.drag(list, const Offset(0, -1000));
      await tester.pumpAndSettle();
      expect(count('viewMessages'), reads + 1);
      expect(
        engine.requests.lastWhere(
          (r) => r['@type'] == 'viewMessages',
        )['message_ids'],
        [newest + 1],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
