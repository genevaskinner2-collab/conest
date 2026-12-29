import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _DirectoryEngine extends FakeTdEngine {
  _DirectoryEngine() : super(loggedIn: true);
  List<Object> contacts = [1, 7, '7', 0, ' 8', 9];
  Completer<Map<String, dynamic>>? opening;
  Completer<Map<String, dynamic>>? pending;
  int? replaceUser;
  int publicId = -15;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'searchContacts':
        requests.add(request);
        if (pending case final delayed?) return delayed.future;
        return {'@type': 'users', 'user_ids': contacts};
      case 'getUser':
        requests.add(request);
        final id = request['user_id'];
        return {'@type': 'user', 'id': id, 'first_name': 'Person $id'};
      case 'createPrivateChat':
        requests.add(request);
        if (opening case final delayed?) return delayed.future;
        final id = request['user_id'] as int;
        return addChat(id, 'Dialog $id', userId: replaceUser ?? id);
      case 'searchPublicChat':
        requests.add(request);
        return addChat(publicId, 'Book club', type: 'channel');
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _DirectoryEngine engine;
  late TelegramClient client;
  bool active() => true;

  setUp(() {
    engine = _DirectoryEngine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseKey: 'fake',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
    );
    addTearDown(client.dispose);
  });

  Future<TelegramDirectory> directory() async {
    await client.start();
    await Future<void>.delayed(Duration.zero);
    return TelegramDirectory(client);
  }

  test('M30 native and legacy row selection keep identical boundaries', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPolicy.native, mode == '1');
    final ids = [1, 3, 5, 1, 4, 3, 2, 5];
    final order = TelegramPolicy.history(ids);
    expect(order.positions, [3, 6, 5, 4, 7]);
    expect(order.more, isFalse);
    final full = TelegramPolicy.history([
      for (var i = 0; i < 400; i++) i,
      401,
      100,
    ]);
    expect(full.more, isTrue);
    expect(full.positions, hasLength(400));
    expect(full.positions.first, 1);
    expect(full.positions[99], 401);
    expect(full.positions.last, 400);
    final plan = TelegramPolicy.directory(1, 0, [0, -1, 1, 2, 2, 1 << 53, 3]);
    expect(plan.positions, [3, 6]);
  });

  test(
    'M30 contact pagination uses one bounded result and skips duplicate IDs',
    () async {
      final view = await directory();
      engine.contacts = [1, 9, 9, for (var i = 2; i < 28; i++) i];
      expect(await view.search('name', stillCurrent: active), isTrue);
      expect(view.peers.length, 24);
      expect(view.hasMore, isTrue);
      expect(await view.next(stillCurrent: active), isTrue);
      expect(view.hasMore, isFalse);
      expect(view.peers.map((peer) => peer.userId), [
        9,
        for (var i = 2; i < 28; i++)
          if (i != 9) i,
      ]);
      expect(
        engine.requests.where((r) => r['@type'] == 'searchContacts'),
        hasLength(1),
      );
      expect(
        engine.requests.where((r) => r['@type'] == 'createPrivateChat'),
        isEmpty,
      );
      final chat = await view.select(view.peers.first, stillCurrent: active);
      expect(chat!.userId, 9);
      expect(client.chats[9], same(chat));
      expect(await client.sendText(chat.id, 'first'), isTrue);
      expect(engine.requests.last['chat_id'], 9);
    },
  );

  test(
    'M30 old pages cannot change later choices or reopen a retired login',
    () async {
      final view = await directory();
      engine.pending = Completer();
      final pending = view.search('old', stillCurrent: active);
      expect(await view.search('@bookclub', stillCurrent: active), isTrue);
      engine.pending!.complete({
        '@type': 'users',
        'user_ids': [7],
      });
      expect(await pending, isFalse);
      final peer = view.peers.single;
      expect(peer.kind, TgChatKind.channel);
      engine.publicId = -16;
      expect((await view.select(peer, stillCurrent: active))!.id, -15);
      expect(
        engine.requests.where((r) => r['@type'] == 'searchPublicChat'),
        hasLength(1),
      );
      view.reset();
      expect(await view.select(peer, stillCurrent: active), isNull);
      engine.opening = Completer();
      final saved = view.select(null, stillCurrent: active);
      client.retireSession();
      engine.opening!.complete(engine.addChat(1, 'Old', userId: 1));
      expect(await saved, isNull);
      expect(client.chats, isEmpty);
      expect(view.current, isFalse);
      expect(view.peers, isEmpty);
    },
  );

  test('M30 rejects mismatched dialogs and malformed public names', () async {
    final view = await directory();
    final count = engine.requests.length;
    expect(await view.search('@chat/link', stillCurrent: active), isFalse);
    expect(await view.search('@', stillCurrent: active), isFalse);
    expect(engine.requests.length, count);
    expect(await view.search('', stillCurrent: active), isTrue);
    expect(view.peers.map((p) => p.userId), [7, 9]);
    engine.replaceUser = 42;
    expect(await view.select(view.peers.first, stillCurrent: active), isNull);
    expect(client.chats, isEmpty);
    engine.replaceUser = null;
    final saved = await view.select(null, stillCurrent: active);
    expect(saved!.kind, TgChatKind.saved);
    expect(saved.userId, client.selfUserId);
  });

  testWidgets(
    'M30 user opens a public chat only after explicit lookup and selection',
    (tester) async {
      final opened = <int>[];
      await client.start();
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
      await tester.tap(find.byKey(const ValueKey('telegram-new-chat')));
      await tester.pumpAndSettle();
      expect(find.text('Person 7'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('telegram-directory-query')),
        '@bookclub',
      );
      await tester.pump();
      expect(
        engine.requests.where((r) => r['@type'] == 'searchPublicChat'),
        isEmpty,
      );
      await tester.tap(find.byKey(const ValueKey('telegram-directory-submit')));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      await tester.tap(find.text('Book club'));
      await tester.pumpAndSettle();
      expect(opened, [-15]);
      expect(
        engine.requests.where(
          (r) =>
              ['joinChat', 'sendMessage', 'viewMessages'].contains(r['@type']),
        ),
        isEmpty,
      );
    },
  );
}
