import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

Map<String, dynamic> _row(int id) => {
  ...FakeTdEngine.message(
    id: id,
    chatId: 10,
    text: id == 39 ? 'blocked' : 'Row $id',
    replyTo: id == 500
        ? {'@type': 'messageReplyToMessage', 'chat_id': 10, 'message_id': 40}
        : null,
  ),
  if (id == 41) 'self_destruct_type': {'@type': 'messageSelfDestructTypeTimer'},
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'History',
      messages: [for (var id = 1; id <= 500; id++) _row(id)],
    );
  }
  final contexts = <Map<String, Object?>>[];
  final started = Completer<void>();
  Completer<void>? release;
  String change = '';
  int? calendarDate;
  Completer<void>? checkingDate;
  final dateStarted = Completer<void>();
  int count(String type) => requests.where((r) => r['@type'] == type).length;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'getChatMessageByDate') {
      requests.add(request);
      if (!dateStarted.isCompleted) dateStarted.complete();
      await checkingDate?.future;
      final date = calendarDate = request['date'] as int;
      return switch (change) {
        'empty' => throw const TdError(404, 'fixture'),
        'earlier' => _row(40)..['date'] = date - 30 * 3600,
        'later' => _row(40)..['date'] = date + 1,
        'otherChat' => _row(40)..['chat_id'] = 11,
        'suppressed' => _row(39)..['date'] = date,
        'expires' => _row(41)..['date'] = date,
        _ => _row(40)..['date'] = date,
      };
    }
    if (request['@type'] == 'searchChatMessages') {
      requests.add(request);
      return {
        '@type': 'foundChatMessages',
        'next_from_message_id': 0,
        'messages': [
          {
            ..._row(40),
            'is_pinned': true,
            'contains_unread_mention': true,
            'unread_reactions': [
              {'@type': 'unreadReaction'},
            ],
          },
        ],
      };
    }
    if (request['@type'] != 'getChatHistory' || request['offset'] != -15) {
      return super.send(request, timeout: timeout);
    }
    contexts.add(request);
    if (!started.isCompleted) started.complete();
    await release?.future;
    final id = request['from_message_id'] as int;
    final rows = [
      for (var i = id + 15; i >= id - 15; i--)
        if (i > 0 && i <= 500) _row(i),
    ];
    if (calendarDate case final stamp?) {
      for (final row in rows) {
        if (row['id'] == 40) row['date'] = stamp;
      }
    }
    switch (change) {
      case 'own':
        rows[14]['is_outgoing'] = true;
        rows[14]['sender_id'] = {'@type': 'messageSenderUser', 'user_id': 1};
      case 'missing':
        rows.removeAt(15);
      case 'foreign':
        rows.first['chat_id'] = 11;
      case 'duplicate':
        rows.last = rows.first;
      case 'hidden':
        rows[15]['content'] = _row(39)['content'];
      case 'modified':
        rows[15]['content'] = _row(33)['content'];
      case 'repeated':
        rows.removeRange(16, rows.length);
    }
    return {'@type': 'messages', 'messages': rows};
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
  test(
    'M30 exact context requires a complete ordered anchor and excludes suppressed rows',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPolicy.nativeContext, mode == '1');
      final rows = [for (var i = 0; i < 31; i++) (10, 55 - i, i == 0 ? 1 : 0)];
      expect(TelegramPolicy.context(10, 40, rows), (
        visible: 0x7ffffffe,
        at: 15,
      ));
      expect(TelegramPolicy.context(10, 39, rows), isNull);
      expect(TelegramPolicy.context(10, 55, rows), isNull);
      expect(TelegramPolicy.context(10, 40, [...rows, (10, 24, 0)]), isNull);
      for (final invalid in [
        (10, 40, 1),
        (10, 40, 8),
        (10, 41, 0),
        (11, 40, 0),
      ]) {
        expect(
          TelegramPolicy.context(10, 40, [...rows]..[15] = invalid),
          isNull,
        );
      }
    },
  );

  test(
    'M30 unread context requires an exact incoming row and exact marker',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPolicy.nativeUnreadContext, mode == '1');
      const rows = [
        (10, 125, 1),
        (10, 95, 0),
        (10, 90, 0),
        (10, 68, 8),
        (10, 40, 0),
      ];
      expect(TelegramPolicy.context(10, 40, rows, firstUnread: true), (
        visible: 30,
        at: 2,
      ));
      expect(TelegramPolicy.context(10, 68, rows, firstUnread: true), (
        visible: 30,
        at: 2,
      ));
      expect(TelegramPolicy.context(10, 40, rows), isNull);
      expect(TelegramPolicy.context(10, 45, rows, firstUnread: true), isNull);
      expect(
        TelegramPolicy.context(10, 40, rows.sublist(3), firstUnread: true),
        isNull,
      );
      for (final flags in [-1, 1, 2, 4, 16]) {
        final changed = [...rows]..[2] = (10, 90, flags);
        expect(
          TelegramPolicy.context(10, 40, changed, firstUnread: true),
          isNull,
        );
      }
    },
  );

  test(
    'M30 calendar validation handles short and long local days and signed dates',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPolicy.nativeDateContext, mode == '1');
      const start = 1790000000;
      for (final hours in [23, 24, 25]) {
        final next = start + hours * 3600;
        expect(TelegramPolicy.dateContext(start, next, next), next - 1);
        expect(TelegramPolicy.dateContext(start, next, next, start - 1), 0);
        expect(TelegramPolicy.dateContext(start, next, next, start), next - 1);
        expect(TelegramPolicy.dateContext(start, next, next, next), -1);
        expect(TelegramPolicy.dateContext(start, next, start + 5), start + 5);
        expect(
          TelegramPolicy.dateContext(start, next, start + 5, start + 6),
          -1,
        );
        expect(TelegramPolicy.dateContext(start, next, 1 << 31), -1);
        expect(TelegramPolicy.dateContext(start, next, start - 1), -1);
      }
    },
  );

  group('M30 surrounding history', () {
    late _Engine engine;
    late TelegramClient client;
    late TgChat chat;
    bool active() => true;
    TelegramMessageContext reply() => TelegramMessageContext.fromReply(
      client,
      chat,
      client.visibleMessage(10, 500)!,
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
      client.mods.hiddenWords = ['blocked'];
      await client.loadOlder(10);
      chat = client.chats[10]!;
    });

    final selected = DateTime.now().subtract(const Duration(days: 45));
    TelegramMessageContext calendar() =>
        TelegramMessageContext.fromDate(client, chat, selected)!;

    test(
      'a calendar jump resolves its exact day then pages without reading',
      () async {
        final before = client.messagesOf(10);
        final view = calendar();
        expect(await view.load(stillCurrent: active), isTrue);
        final next = DateTime(selected.year, selected.month, selected.day + 1);
        expect(engine.calendarDate, next.millisecondsSinceEpoch ~/ 1000 - 1);
        expect(engine.contexts.single['from_message_id'], 40);
        expect(view.rows[view.focus].id, 40);
        expect(
          await view.load(towardsOlder: true, stillCurrent: active),
          isTrue,
        );
        expect(view.rows[view.focus].id, 25);
        expect(engine.count('getChatMessageByDate'), 1);
        expect(engine.count('viewMessages'), 0);
        expect(client.messagesOf(10), before);
        view.close();
        expect(
          TelegramMessageContext.fromDate(
            client,
            chat,
            DateTime.now().add(const Duration(days: 7)),
          ),
          isNull,
        );
      },
    );

    for (final change in [
      'empty',
      'earlier',
      'later',
      'otherChat',
      'suppressed',
      'expires',
      'modified',
      'missing',
    ]) {
      test(
        'a date lookup with $change never substitutes another row',
        () async {
          engine.change = change;
          final view = calendar();
          expect(await view.load(stillCurrent: active), isFalse);
          expect(view.rows, isEmpty);
          expect(view.missingDate, change == 'empty' || change == 'earlier');
          expect(
            engine.contexts.length,
            change == 'modified' || change == 'missing' ? 1 : 0,
          );
          expect(engine.count('viewMessages'), 0);
        },
      );
    }

    for (final change in ['logout', 'covered', 'dismiss']) {
      test('calendar result expires before paging on $change', () async {
        engine.checkingDate = Completer<void>();
        final view = calendar();
        var visible = true;
        final pending = view.load(stillCurrent: () => visible);
        await engine.dateStarted.future;
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'covered':
            visible = false;
          case 'dismiss':
            view.close();
        }
        engine.checkingDate!.complete();
        expect(await pending, isFalse);
        expect(engine.contexts, isEmpty);
        expect(engine.count('viewMessages'), 0);
      });
    }

    testWidgets('a date is looked up only after calendar confirmation', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
        ),
      );
      await tester.pumpAndSettle();
      final reads = engine.count('viewMessages');
      Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
      await tester.tap(key('chat-menu'));
      await tester.pumpAndSettle();
      await tester.tap(key('jump-to-date'));
      await tester.pumpAndSettle();
      expect(engine.count('getChatMessageByDate'), 0);
      final labels = MaterialLocalizations.of(
        tester.element(find.byType(DatePickerDialog)),
      );
      await tester.tap(find.text(labels.okButtonLabel));
      await tester.pumpAndSettle();
      expect(engine.count('getChatMessageByDate'), 1);
      expect(tester.widget<ListTile>(key('context-40')).selected, isTrue);
      expect(engine.count('viewMessages'), reads);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    Map<String, dynamic> inbox(int marker, {int count = 450}) => {
      '@type': 'updateChatReadInbox',
      'chat_id': 10,
      'last_read_inbox_message_id': marker,
      'unread_count': count,
    };

    test(
      'a distant first unread skips own rows without filling the live window',
      () async {
        engine.change = 'own';
        final before = client.messagesOf(10);
        expect(TelegramMessageContext.unreadMarker(chat), isNull);
        expect(chat.applyInbox(inbox(50)), isTrue);
        expect(TelegramMessageContext.fromUnread(client, chat, 49), isNull);
        final view = TelegramMessageContext.fromUnread(client, chat, 50)!;
        expect(await view.load(stillCurrent: active), isTrue);
        expect(view.rows[view.focus].id, 52);
        expect(engine.contexts.single['from_message_id'], 50);
        expect(client.messagesOf(10), before);
        expect(client.visibleMessage(10, 52), isNull);
        expect(client.firstUnreadAnchor(10), isNull);
        engine.change = '';
        expect(
          await view.load(towardsOlder: true, stillCurrent: active),
          isTrue,
        );
        expect(view.rows[view.focus].id, 35);
        expect(
          await view.load(towardsOlder: false, stillCurrent: active),
          isTrue,
        );
        expect(view.rows[view.focus].id, 50);
        engine.emit(inbox(52, count: 448));
        await Future<void>.delayed(Duration.zero);
        expect(view.current, isFalse);
        expect(view.rows, isEmpty);
        expect(engine.count('viewMessages'), 0);
      },
    );

    for (final marker in [38, 40, 41]) {
      test(
        'hidden or expiring marker or incoming row near $marker has no substitute',
        () async {
          chat.applyInbox(inbox(marker));
          final view = TelegramMessageContext.fromUnread(client, chat, marker)!;
          expect(await view.load(stillCurrent: active), isFalse);
          expect(view.rows, isEmpty);
          expect(engine.count('viewMessages'), 0);
        },
      );
    }

    for (final change in [
      'logout',
      'read',
      'advance',
      'replace',
      'outOfOrder',
    ]) {
      test('late first unread lookup is retired by $change', () async {
        chat.applyInbox(inbox(50));
        engine.release = Completer<void>();
        final view = TelegramMessageContext.fromUnread(client, chat, 50)!;
        final pending = view.load(stillCurrent: active);
        await engine.started.future;
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'read':
            engine.emit(inbox(50, count: 0));
          case 'advance':
            engine.emit(inbox(100, count: 400));
          case 'replace':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'New', userId: 8),
            });
          case 'outOfOrder':
            engine.emit({'@type': 'updateNewMessage', 'message': _row(55)});
        }
        await Future<void>.delayed(Duration.zero);
        engine.release!.complete();
        expect(await pending, isFalse);
        expect(view.rows, isEmpty);
        expect(engine.count('viewMessages'), 0);
      });
    }

    testWidgets(
      'long unread history opens from the chat menu without a receipt',
      (tester) async {
        chat.applyInbox(inbox(50));
        client.saveDraft(client.bridgeLogin!, 10, 'Pending here');
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(
              controller: _Owner(client),
              chatId: 10,
              canaryFeatures: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        expect(engine.contexts, isEmpty);
        expect(client.firstUnreadAnchor(10), isNull);
        await tester.tap(key('chat-menu'));
        await tester.pumpAndSettle();
        await tester.tap(key('first-unread'));
        await tester.pumpAndSettle();
        expect(tester.widget<ListTile>(key('context-51')).selected, isTrue);
        expect(engine.contexts.single['from_message_id'], 50);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Pending here'), findsOneWidget);
        expect(engine.count('viewMessages'), 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test(
      'a distant reply loads and pages both ways without modifying live rows',
      () async {
        final before = client.messagesOf(10);
        final view = reply();
        expect(await view.load(stillCurrent: active), isTrue);
        expect(engine.contexts.single, {
          '@type': 'getChatHistory',
          'chat_id': 10,
          'from_message_id': 40,
          'offset': -15,
          'limit': 31,
          'only_local': false,
        });
        expect(view.rows[view.focus].id, 40);
        expect(view.rows.map((r) => r.id), isNot(contains(39)));
        expect(view.rows.map((r) => r.id), isNot(contains(41)));
        expect(
          await view.load(towardsOlder: true, stillCurrent: active),
          isTrue,
        );
        expect(view.rows[view.focus].id, 25);
        expect(
          await view.load(towardsOlder: false, stillCurrent: active),
          isTrue,
        );
        expect(view.rows[view.focus].id, 40);
        expect(client.messagesOf(10), before);
        expect(client.visibleMessage(10, 40), isNull);
        expect(engine.count('viewMessages'), 0);
        view.close();
        expect(view.rows, isEmpty);
        expect(client.searchHistory(chat), isNotNull);
      },
    );

    for (final filter in TelegramHistoryFilter.values) {
      test('a $filter result retains its page when context closes', () async {
        final page = client.filteredHistory(chat, filter)!;
        expect(await page.load(stillCurrent: active), isTrue);
        final pin = page.visibleRows.single;
        expect(TelegramMessageContext.fromPage(page, pin.copyWith()), isNull);
        final view = TelegramMessageContext.fromPage(page, pin)!;
        expect(await view.load(stillCurrent: active), isTrue);
        expect(view.rows[view.focus].id, pin.id);
        view.close();
        expect(page.current, isTrue);
        expect(page.visibleRows.single, same(pin));
        expect(engine.count('viewMessages'), 0);
      });
    }

    test(
      'local search stays private and previous results survive bad edges',
      () async {
        final page = client.searchHistory(chat)!;
        final matches = await page.search('Row 475', stillCurrent: active);
        final row = matches!.rows.single;
        final view = TelegramMessageContext.fromPage(page, row)!;
        expect(await view.load(stillCurrent: active), isTrue);
        final prior = view.rows;
        for (final change in [
          'missing',
          'foreign',
          'duplicate',
          'hidden',
          'modified',
        ]) {
          engine.change = change;
          expect(
            await view.load(towardsOlder: true, stillCurrent: active),
            isFalse,
            reason: change,
          );
          expect(view.rows, same(prior));
        }
        engine.change = 'repeated';
        expect(
          await view.load(towardsOlder: true, stillCurrent: active),
          isTrue,
        );
        expect(view.older, isFalse);
        expect(view.rows, same(prior));
        expect(engine.count('searchChatMessages'), 0);
        expect(engine.contexts.any((r) => r.containsKey('query')), isFalse);
        view.close();
        expect(page.visibleRows, contains(row));
      },
    );

    for (final change in ['logout', 'delete', 'dismiss', 'covered']) {
      test('late context retires after $change', () async {
        engine.release = Completer<void>();
        final view = reply();
        var visible = true;
        final pending = view.load(stillCurrent: () => visible);
        await engine.started.future;
        switch (change) {
          case 'logout':
            client.retireSession();
          case 'delete':
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': 10,
              'message_ids': [40],
              'is_permanent': true,
            });
            await Future<void>.delayed(Duration.zero);
          case 'dismiss':
            view.close();
          case 'covered':
            visible = false;
        }
        engine.release!.complete();
        expect(await pending, isFalse);
        expect(view.rows, isEmpty);
        expect(engine.count('viewMessages'), 0);
      });
    }

    testWidgets(
      'a reply outside the live window opens its target and returns without reading',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
          ),
        );
        await tester.pumpAndSettle();
        final reads = engine.count('viewMessages');
        Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
        await tester.tap(key('reply-context-500'));
        await tester.pumpAndSettle();
        expect(tester.widget<ListTile>(key('context-40')).selected, isTrue);
        expect(key('context-39'), findsNothing);
        expect(key('context-41'), findsNothing);
        await tester.tap(key('context-older'));
        await tester.pumpAndSettle();
        expect(tester.widget<ListTile>(key('context-25')).selected, isTrue);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(key('reply-context-500'), findsOneWidget);
        expect(engine.count('viewMessages'), reads);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
