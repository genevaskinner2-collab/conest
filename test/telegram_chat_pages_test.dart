import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/build_info.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_dialogs.dart';
import 'package:conest/src/telegram/telegram_eviction.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
  String? failedInitialList;
  final pages = <Completer<Map<String, dynamic>>>[];
  Completer<void>? detailsGate;
  final settings = <String, Object?>{
    '@type': 'chatNotificationSettings',
    'use_default_mute_for': false,
    'mute_for': 0,
    'sound_id': '-71',
  };

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChat':
        requests.add(request);
        await detailsGate?.future;
        return {
          ...chats[request['chat_id']]!,
          'notification_settings': settings,
        };
      case 'getUser':
        requests.add(request);
        return {
          '@type': 'user',
          'id': request['user_id'],
          'first_name': 'Current',
        };
      case 'getUserFullInfo':
        requests.add(request);
        return {
          '@type': 'userFullInfo',
          'bio': {'text': 'A short profile'},
        };
      case 'setChatNotificationSettings':
        requests.add(request);
        return {'@type': 'ok'};
    }
    if (request['@type'] == 'toggleChatIsMarkedAsUnread') {
      requests.add(request);
      return {'@type': 'ok'};
    }
    if (request['@type'] != 'loadChats') {
      return super.send(request, timeout: timeout);
    }
    if (initial) {
      if ((request['chat_list'] as Map)['@type'] == failedInitialList) {
        requests.add(request);
        throw const TdError(503, 'private startup detail');
      }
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

  void seedFolders(int count) {
    for (var i = 1; i <= count; i++) {
      final chat = addChat(1000 + i, 'Thread $i', order: 100 + i);
      (chat['positions'] as List).add({
        'list': {'@type': 'chatListFolder', 'chat_folder_id': 7},
        'order': '$i',
      });
    }
  }
}

class _PageClient extends TelegramClient {
  _PageClient(TdEngine engine)
    : super(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseDirectory: '/tmp/fake/db',
        filesDirectory: '/tmp/fake/files',
        databaseKey: 'fixture',
      );

  int snapshots = 0;
  int previews = 0;

  @override
  List<TgChat> chatList([String list = 'main']) {
    snapshots++;
    return super.chatList(list);
  }

  @override
  bool showsPreview(
    TelegramBridgeLogin? login,
    TgChat chat,
    TgMessage? message,
  ) {
    previews++;
    return super.showsPreview(login, chat, message);
  }
}

void main() {
  late _PageEngine engine;
  late _PageClient client;
  setUp(() {
    engine = _PageEngine();
    client = _PageClient(engine);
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
          // The standalone home can rebuild along with the client itself.
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => TelegramChatList(
              client: client,
              canaryFeatures: canary,
              open: (_) => fail('Paging must not open a chat'),
            ),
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
  ScrollPosition position(WidgetTester tester) => tester
      .state<ScrollableState>(
        find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      )
      .position;

  final markRead = find.byKey(const ValueKey('telegram-list-mark-read'));
  Iterable<Map<String, Object?>> receipts() =>
      engine.requests.where((r) => r['@type'] == 'viewMessages');

  void deliver(int id, {bool outgoing = false}) {
    engine.emit({
      '@type': 'updateNewMessage',
      'message': FakeTdEngine.message(
        chatId: 10,
        id: id,
        text: 'Message $id',
        outgoing: outgoing,
      ),
    });
  }

  Future<void> organize(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.longPress(find.byKey(const ValueKey('telegram-chat-10')));
    await tester.pumpAndSettle();
  }

  group('M30 chat details from the list', () {
    final details = find.byKey(const ValueKey('telegram-list-details'));
    final mute = find.byKey(const ValueKey('telegram-mute-options'));
    Iterable<Map<String, Object?>> changes() => engine.requests.where(
      (row) => row['@type'] == 'setChatNotificationSettings',
    );
    void noConversation() {
      expect(receipts(), isEmpty);
      expect(
        engine.requests.where(
          (r) => const {
            'openChat',
            'getChatHistory',
            'sendMessage',
          }.contains(r['@type']),
        ),
        isEmpty,
      );
    }

    test('use the selected dialog backend', () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDialogs.native, mode == '1');
    });

    testWidgets('inspect and mute without reading, keeping search and draft', (
      tester,
    ) async {
      await show(tester);
      final saved = client.saveDraft(client.bridgeLogin!, 10, 'Keep me');
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'Cur');
      await organize(tester);
      expect(details, findsOneWidget);
      expect(engine.requests.where((r) => r['@type'] == 'getChat'), isEmpty);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.text('A short profile'), findsOneWidget);
      expect(changes(), isEmpty);
      expect(find.byKey(const ValueKey('telegram-edit-name')), findsNothing);
      await tester.tap(mute);
      await tester.pumpAndSettle();
      final labels = AppLocalizations.of(tester.element(mute));
      await tester.tap(find.text(labels.muteForHour).last);
      await tester.pumpAndSettle();
      expect(changes().single, {
        '@type': 'setChatNotificationSettings',
        'chat_id': 10,
        'notification_settings': {...engine.settings, 'mute_for': 3600},
      });
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, 'Cur');
      expect(client.draftOf(10), same(saved));
      expect(client.chats[10]!.unread, 3);
      noConversation();
    });

    testWidgets('do not follow a replacement chat with the same id', (
      tester,
    ) async {
      await show(tester);
      await organize(tester);
      expect(details, findsOneWidget);
      engine.receive(10, 'Replacement');
      await tester.pumpAndSettle();
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(engine.requests.where((r) => r['@type'] == 'getChat'), isEmpty);
      expect(mute, findsNothing);
      expect(changes(), isEmpty);
      noConversation();
    });

    testWidgets('retire a settings change on logout during refresh', (
      tester,
    ) async {
      await show(tester);
      await organize(tester);
      expect(details, findsOneWidget);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(mute, findsOneWidget);
      final labels = AppLocalizations.of(tester.element(mute));
      final gate = engine.detailsGate = Completer<void>();
      await tester.tap(mute);
      await tester.pumpAndSettle();
      await tester.tap(find.text(labels.muteForHour).last);
      await tester.pump();
      expect(
        engine.requests.where((r) => r['@type'] == 'getChat'),
        hasLength(2),
      );
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      await tester.pump();
      expect(client.bridgeLogin, isNull);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('A short profile'), findsNothing);
      expect(changes(), isEmpty);
      noConversation();
    });

    testWidgets('keep the existing stable list controls', (tester) async {
      await show(tester, canary: false);
      await organize(tester);
      expect(details, findsNothing);
      expect(find.byKey(const ValueKey('telegram-pin')), findsOneWidget);
      expect(engine.requests.where((r) => r['@type'] == 'getChat'), isEmpty);
      noConversation();
    });
  });

  for (final group in [false, true]) {
    testWidgets('M30 explicit list receipt waits for TDLib (group=$group)', (
      tester,
    ) async {
      if (group) engine.addChat(10, 'Current', type: 'group', unread: 3);
      engine.chats[10] = {
        ...engine.chats[10]!,
        'last_read_inbox_message_id': 17,
        'is_marked_as_unread': true,
        'unread_mention_count': 2,
      };
      await show(tester);
      deliver(21);
      await organize(tester);
      expect(find.text('Mark as read'), findsOneWidget);
      expect(receipts(), isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(receipts(), isEmpty);
      await organize(tester);
      await tester.tap(markRead);
      await tester.pumpAndSettle();
      expect(receipts().single, {
        '@type': 'viewMessages',
        'chat_id': 10,
        'message_ids': [21],
        'source': {'@type': 'messageSourceChatList'},
        'force_read': true,
      });
      final chat = client.chats[10]!;
      expect(chat.unread, 3);
      expect(chat.currentInboxMarker, 17);
      expect(chat.markedUnread, isTrue);
      expect(chat.unreadMentions, 2);
      expect(
        engine.requests.where(
          (r) => const {
            'openChat',
            'getChatHistory',
            'toggleChatIsMarkedAsUnread',
          }.contains(r['@type']),
        ),
        isEmpty,
      );
      engine.emit({
        '@type': 'updateChatReadInbox',
        'chat_id': 10,
        'last_read_inbox_message_id': 21,
        'unread_count': 0,
      });
      await organize(tester);
      expect(chat.unread, 0);
      expect(chat.currentInboxMarker, 21);
      expect(chat.markedUnread, isTrue);
      expect(chat.unreadMentions, 2);
      expect(markRead, findsNothing);
      expect(receipts(), hasLength(1));
    });
  }

  for (final reason in ['new', 'edited', 'marker', 'hidden', 'logout']) {
    testWidgets('M30 explicit list receipt rejects a stale choice ($reason)', (
      tester,
    ) async {
      engine.chats[10]!['last_read_inbox_message_id'] = 17;
      await show(tester);
      deliver(21);
      await organize(tester);
      expect(markRead, findsOneWidget);
      switch (reason) {
        case 'new':
          deliver(22);
        case 'edited':
          engine.emit({
            '@type': 'updateMessageContent',
            'chat_id': 10,
            'message_id': 21,
            'new_content': FakeTdEngine.message(
              id: 21,
              chatId: 10,
              text: 'Replacement',
            )['content'],
          });
        case 'marker':
          engine.emit({
            '@type': 'updateChatReadInbox',
            'chat_id': 10,
            'last_read_inbox_message_id': 18,
            'unread_count': 3,
          });
        case 'hidden':
          client.mods.hiddenWords = ['message'];
          client.refresh();
        case 'logout':
          client.retireSession();
      }
      await tester.pumpAndSettle();
      await tester.tap(markRead);
      await tester.pumpAndSettle();
      expect(receipts(), isEmpty);
    });
  }

  for (final reason in ['stable', 'outgoing', 'hidden', 'preview']) {
    testWidgets('M30 explicit list receipt excludes $reason', (tester) async {
      engine.chats[10]!['last_read_inbox_message_id'] = 17;
      if (reason == 'preview') {
        engine.chats[10]!['last_message'] = FakeTdEngine.message(
          id: 21,
          chatId: 10,
        );
      }
      await show(tester, canary: reason != 'stable');
      if (reason == 'hidden') client.mods.hiddenWords = ['message'];
      if (reason != 'preview') deliver(21, outgoing: reason == 'outgoing');
      await organize(tester);
      expect(markRead, findsNothing);
      expect(
        find.byKey(const ValueKey('telegram-toggle-unread')),
        findsOneWidget,
      );
      expect(receipts(), isEmpty);
    });
  }

  testWidgets(
    'M30 chat activity distinguishes mentions, reactions and manual unread reminders',
    (tester) async {
      engine.chats[10] = {
        ...engine.chats[10]!,
        'unread_mention_count': 2,
        'unread_reaction_count': 4,
        'is_marked_as_unread': true,
      };
      await show(tester);
      for (final key in ['mentions', 'reactions', 'marked']) {
        expect(find.byKey(ValueKey('telegram-$key-10')), findsOneWidget);
      }
      await tester.longPress(find.byKey(const ValueKey('telegram-chat-10')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-toggle-unread')));
      await tester.pumpAndSettle();
      expect(
        engine.requests.singleWhere(
          (r) => r['@type'] == 'toggleChatIsMarkedAsUnread',
        ),
        {
          '@type': 'toggleChatIsMarkedAsUnread',
          'chat_id': 10,
          'is_marked_as_unread': false,
        },
      );
      engine.emit({
        '@type': 'updateChatIsMarkedAsUnread',
        'chat_id': 10,
        'is_marked_as_unread': false,
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('telegram-marked-10')), findsNothing);
      expect(client.chats[10]!.unread, 3);
      expect(
        engine.requests.where((r) => r['@type'] == 'viewMessages'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('M30 chat cache evicts idle history before a local draft', () async {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramEviction.native, mode == '1');
    await start();
    final draft = client.saveDraft(client.bridgeLogin!, 20, 'Do not lose this');
    expect(draft, isNotNull);
    final remaining = maxTelegramChats - client.chats.length;
    for (var i = 0; i < remaining; i++) {
      client.chats[100 + i] = TgChat(
        id: 100 + i,
        title: 'Busy',
        kind: TgChatKind.private,
        orders: const {'main': 1000},
      );
    }
    engine.receive(8000, 'Next');
    await Future<void>.delayed(Duration.zero);
    expect(client.chats, hasLength(maxTelegramChats));
    expect(client.chats.containsKey(8000), isTrue);
    expect(client.chats.containsKey(10), isFalse);
    expect(client.draftOf(20), same(draft));
    expect(client.exportChat(20), isNot(contains('Do not lose this')));
    final busy = {
      for (var id in [20, 100, 101]) id: client.chats[id]!,
    };
    expect(
      TelegramEviction.choose(busy, drafts: {20: draft!}, active: {100}),
      101,
    );
    expect(TelegramEviction.choose(busy, drafts: {20: draft}, active: {}), 100);
  });

  testWidgets(
    'M30 marks local drafts without exposing content or a list refresh per keystroke',
    (tester) async {
      await show(tester);
      final login = client.bridgeLogin!;
      final before = client.snapshots;
      final requests = engine.requests.length;
      for (final word in ['local', 'local only', 'local only text']) {
        client.saveDraft(login, 10, word);
      }
      await tester.pumpAndSettle();
      expect(client.snapshots, before);
      expect(engine.requests, hasLength(requests));
      client.refresh();
      await tester.pumpAndSettle();
      final marker = find.byKey(const ValueKey('telegram-draft-10'));
      expect(marker, findsOneWidget);
      expect(find.textContaining('local only'), findsNothing);
      expect(find.text('3'), findsOneWidget);
      client.saveDraft(login, 10, '');
      client.refresh();
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'M30 dialog filters preserve TDLib order and keep mentions independent of messages',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDialogs.nativeFilter, mode == '1');
      TgChat row(int id, TgChatKind kind) =>
          TgChat(id: id, title: 'Test', kind: kind);
      final rows = [
        row(1, TgChatKind.private)..unread = 1,
        row(2, TgChatKind.group)
          ..applyActivity({'unread_mention_count': 2}, snapshot: true),
        row(3, TgChatKind.channel)
          ..applyActivity({'unread_reaction_count': 1}, snapshot: true),
        row(4, TgChatKind.secret)
          ..applyActivity({'is_marked_as_unread': true}, snapshot: true),
        row(5, TgChatKind.saved),
        row(6, TgChatKind.other),
      ];
      for (final (choice, ids) in [
        (TelegramDialogFilter.all, [1, 2, 3, 4, 5, 6]),
        (TelegramDialogFilter.unread, [1, 2, 3, 4]),
        (TelegramDialogFilter.direct, [1, 4, 5]),
        (TelegramDialogFilter.groups, [2]),
        (TelegramDialogFilter.channels, [3]),
        (TelegramDialogFilter.drafts, [2, 5]),
        (TelegramDialogFilter.mentions, [2]),
        (TelegramDialogFilter.reactions, [3]),
      ]) {
        final result = TelegramDialogs.filter(rows, choice, (chat) {
          expect(choice, TelegramDialogFilter.drafts);
          return chat.id == 2 || chat.id == 5;
        });
        expect(result.map((c) => c.id), ids);
        if (choice == TelegramDialogFilter.all) expect(result, same(rows));
      }
    },
  );

  Future<void> filter(WidgetTester tester, String name) async {
    await tester.tap(find.byKey(const ValueKey('telegram-chat-filter')));
    await tester.pumpAndSettle();
    final option = find.byKey(ValueKey('telegram-chat-filter-$name'));
    await tester.ensureVisible(option);
    await tester.pumpAndSettle();
    await tester.tap(option);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'M30 local inbox filters respect the query, stale taps and account-local draft presence',
    (tester) async {
      engine.addChat(30, 'Second thread', unread: 0);
      await show(tester);
      final previous = engine.requests.length;
      final old = tester.widget<TextButton>(next('main')).onPressed!;
      await filter(tester, 'unread');
      old();
      expect(engine.pages, isEmpty);
      expect(find.text('Current'), findsOneWidget);
      expect(find.text('Second thread'), findsNothing);
      final stale = tester
          .widget<ListTile>(find.byKey(const ValueKey('telegram-chat-10')))
          .onTap!;
      client.chats[10]!.unread = 0;
      stale();
      client.saveDraft(client.bridgeLogin!, 30, 'local draft only');
      client.refresh();
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsNothing);
      expect(next('main'), findsOneWidget);
      await filter(tester, 'drafts');
      expect(find.text('Second thread'), findsOneWidget);
      expect(find.textContaining('local draft'), findsNothing);
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'current');
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsNothing);
      expect(find.text('Second thread'), findsNothing);
      await filter(tester, 'all');
      expect(find.text('Current'), findsOneWidget);
      expect(find.text('Second thread'), findsNothing);
      expect(tester.widget<TextField>(search).controller!.text, 'current');
      expect(engine.requests, hasLength(previous));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'M30 filtered offsets stay out of an archive or folder and the main position returns',
    (tester) async {
      engine.seedFolders(500);
      await show(tester);
      position(tester).jumpTo(8000);
      await tester.pumpAndSettle();
      await filter(tester, 'unread');
      expect(position(tester).pixels, 0);
      await filter(tester, 'all');
      expect(position(tester).pixels, 8000);
      await filter(tester, 'channels');
      expect(next('main'), findsOneWidget);
      await tester.tap(tab('archive'));
      await tester.pumpAndSettle();
      expect(find.text('Archived'), findsOneWidget);
      await tester.tap(tab('folder:7'));
      await tester.pumpAndSettle();
      expect(find.text('Thread 500'), findsOneWidget);
      expect(position(tester).pixels, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final channel in [UpdateChannel.canary, UpdateChannel.nightly]) {
    testWidgets('M30 local chat search on ${channel.label}', (tester) async {
      final build = ConestBuildInfo(
        appName: 'Conest',
        packageName: 'dev.conest.conest',
        version: '0.4.3',
        buildNumber: '1',
        channel: channel,
        isDebugBuild: false,
      );
      engine.addChat(30, 'Second thread');
      await show(tester, canary: build.decemberFeatures);
      expect(find.text('Current'), findsOneWidget);
      expect(find.text('Second thread'), findsOneWidget);
      final before = engine.requests.length;
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'SECOND');
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsNothing);
      expect(find.text('Second thread'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('telegram-clear-search')));
      await tester.pumpAndSettle();
      expect(find.text('Current'), findsOneWidget);
      expect(client.chats[10]!.unread, 3);
      expect(engine.requests, hasLength(before));
    });
  }

  testWidgets(
    'M30 covered chat list catches up once visible and ignores stale controls',
    (tester) async {
      await show(tester);
      final chat = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
      final folder = tester.widget<ChoiceChip>(tab('folder:7')).onSelected!;
      final load = tester.widget<TextButton>(next('main')).onPressed!;
      final navigator = Navigator.of(
        tester.element(find.byType(TelegramChatList)),
      );
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Open conversation')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final before = client.snapshots;
      for (var i = 1; i <= 5; i++) {
        engine.receive(100 + i, 'Incoming $i');
        await tester.pump();
      }
      chat();
      load();
      folder(true);
      await tester.pump();
      expect(client.snapshots, before);
      expect(engine.pages, isEmpty);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.text('Incoming 5'), findsOneWidget);
      expect(tester.widget<ChoiceChip>(tab('main')).selected, isTrue);
      expect(client.snapshots, greaterThan(before));
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('viewMessages')),
      );
    },
  );

  testWidgets('M30 background page completion catches up on resume', (
    tester,
  ) async {
    await show(tester);
    await tester.tap(next('main'));
    await tester.pump();
    final chat = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    final before = client.snapshots;
    engine.receive(90, 'Delivered while away');
    engine.pages.single.complete({'@type': 'ok'});
    await tester.pump();
    chat();
    expect(client.snapshots, before);
    expect(find.text('Delivered while away'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Delivered while away'), findsOneWidget);
    expect(next('main'), findsOneWidget);
    expect(engine.pages, hasLength(1));
  });

  testWidgets(
    'M30 deep folder offsets survive search with bounded preview work',
    (tester) async {
      engine.seedFolders(500);
      await show(tester);
      position(tester).jumpTo(24000);
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 24000);
      await tester.tap(tab('folder:7'));
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 0);
      position(tester).jumpTo(14400);
      await tester.pumpAndSettle();
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'Thread');
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 0);
      position(tester).jumpTo(240);
      await tester.pumpAndSettle();
      await tester.enterText(search, 'missing');
      await tester.pumpAndSettle();
      final stale = tester.widget<TextButton>(next('folder:7')).onPressed!;
      client.previews = 0;
      await tester.tap(find.byKey(const ValueKey('telegram-clear-search')));
      await tester.pumpAndSettle();
      stale();
      expect(engine.pages, isEmpty);
      expect(position(tester).pixels, 14400);
      expect(client.previews, lessThan(60));

      client.previews = 0;
      await tester.tap(tab('main'));
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 24000);
      expect(client.previews, lessThan(60));
      // Drop and recreate the folder before the next frame.
      for (final visible in [false, true]) {
        engine.emit({
          '@type': 'updateChatFolders',
          'chat_folders': [
            if (visible) {'@type': 'chatFolderInfo', 'id': 7, 'title': 'New'},
          ],
        });
      }
      await tester.pumpAndSettle();
      await tester.tap(tab('folder:7'));
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 0);
    },
  );

  testWidgets('M30 offsets reset for a new login and replacement client', (
    tester,
  ) async {
    engine.seedFolders(60);
    await show(tester);
    position(tester).jumpTo(720);
    await tester.pumpAndSettle();
    final previous = client.bridgeLogin;
    engine.initial = true;
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateReady'},
    });
    await tester.pumpAndSettle();
    expect(client.bridgeLogin, isNot(same(previous)));
    expect(position(tester).pixels, 0);
    position(tester).jumpTo(1440);
    await tester.pumpAndSettle();
    final replacement = _PageEngine()..seedFolders(60);
    final fresh = _PageClient(replacement);
    addTearDown(fresh.dispose);
    await fresh.start();
    await tester.pumpAndSettle();
    expect(fresh.selfUserId, client.selfUserId);
    engine = replacement;
    client = fresh;
    await show(tester);
    expect(position(tester).pixels, 0);
  });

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

  testWidgets('M30 disabled paging hides the next page', (tester) async {
    await show(tester, canary: false);
    expect(next('main'), findsNothing);
    expect(find.text('Current'), findsOneWidget);
    expect(engine.pages, isEmpty);
  });

  testWidgets(
    'M30 partial startup keeps the main list usable during archive failure',
    (tester) async {
      engine.failedInitialList = 'chatListArchive';
      await show(tester);
      final retry = find.byKey(const ValueKey('telegram-retry-list'));
      expect(find.text('Current'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(client.nextChatPage('archive'), isNull);
      final oldRetry = tester.widget<TextButton>(retry).onPressed!;
      final load = tester.widget<TextButton>(next('main')).onPressed!;
      load();
      oldRetry();
      await tester.pump();
      expect(retry, findsNothing);
      expect(next('main'), findsNothing);
      expect(engine.pages, hasLength(1));
      expect(engine.requests.last['chat_list'], {'@type': 'chatListMain'});
      engine.receive(51, 'Another room');
      engine.pages.single.complete({'@type': 'ok'});
      await tester.pumpAndSettle();
      expect(find.text('Another room'), findsOneWidget);
      expect(retry, findsOneWidget);
      oldRetry();
      load();
      expect(engine.pages, hasLength(1));

      final stale = tester.widget<TextButton>(next('main')).onPressed!;
      await tester.tap(retry);
      stale();
      await tester.pump();
      expect(next('main'), findsNothing);
      expect(client.nextChatPage('folder:7'), isNull);
      expect(engine.pages, hasLength(2));
      expect(engine.requests.last['chat_list'], {'@type': 'chatListArchive'});
      engine.pages.last.completeError(const TdError(503, 'private detail'));
      await tester.pumpAndSettle();
      expect(next('main'), findsOneWidget);
      expect(retry, findsOneWidget);
      expect(find.textContaining('private'), findsNothing);

      await tester.tap(retry);
      engine.pages.last.completeError(const TdError(404, 'complete'));
      await tester.pumpAndSettle();
      expect(retry, findsNothing);
      expect(next('main'), findsOneWidget);
      await tester.tap(tab('archive'));
      await tester.pumpAndSettle();
      expect(find.text('Archived'), findsOneWidget);
      expect(next('archive'), findsNothing);
      expect(engine.pages, hasLength(3));
      expect(client.chats[10]!.unread, 3);
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('viewMessages')),
      );
    },
  );

  test(
    'M30 partial startup keeps archive paging independent of main retry',
    () async {
      engine.failedInitialList = 'chatListMain';
      await start();
      expect(client.nextChatPage('main'), isNull);
      final retry = client.retryChats!;
      client.nextChatPage('archive')!.run();
      expect(engine.requests.last['chat_list'], {'@type': 'chatListArchive'});
      engine.pages.single.completeError(const TdError(503, 'offline'));
      await Future<void>.delayed(Duration.zero);
      expect(client.nextChatPage('archive')!.retry, isTrue);
      retry();
      expect(engine.pages, hasLength(1));
      client.retryChats!();
      expect(engine.requests.last['chat_list'], {'@type': 'chatListMain'});
      engine.pages.last.complete({'@type': 'wrong'});
      await Future<void>.delayed(Duration.zero);
      expect(client.nextChatPage('main'), isNull);
      expect(client.nextChatPage('archive')!.retry, isTrue);
      client.retryChats!();
      engine.pages.last.complete({'@type': 'ok'});
      await Future<void>.delayed(Duration.zero);
      expect(client.retryChats, isNull);
      expect(client.nextChatPage('main')!.retry, isFalse);
      expect(client.nextChatPage('archive')!.retry, isTrue);
      expect(engine.pages, hasLength(3));
    },
  );

  test(
    'M30 partial startup folder changes never trigger a retry or page',
    () async {
      engine.failedInitialList = 'chatListArchive';
      await start();
      client.nextChatPage('folder:7')!.run();
      for (var i = 0; i < 10; i++) {
        engine.emit({
          '@type': 'updateChatFolders',
          'chat_folders': [
            {'@type': 'chatFolderInfo', 'id': 7, 'title': 'Revision $i'},
          ],
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(client.retryChats, isNull);
      expect(client.nextChatPage('main'), isNull);
      expect(engine.pages, hasLength(1));
      engine.pages.single.completeError(const TdError(404, 'replaced'));
      await Future<void>.delayed(Duration.zero);
      expect(client.retryChats, isNotNull);
      expect(client.nextChatPage('folder:7')!.retry, isFalse);
      expect(client.nextChatPage('archive'), isNull);
      expect(engine.pages, hasLength(1));
    },
  );

  test('M30 partial startup retry cannot end a newer login page', () async {
    engine.failedInitialList = 'chatListArchive';
    await start();
    final oldRetry = client.retryChats!;
    final previous = client.bridgeLogin;
    oldRetry();
    engine.initial = true;
    engine.failedInitialList = null;
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateReady'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(client.bridgeLogin, isNot(same(previous)));
    engine.initial = false;
    client.nextChatPage('main')!.run();
    expect(engine.pages, hasLength(2));
    engine.pages.first.completeError(const TdError(503, 'old login'));
    await Future<void>.delayed(Duration.zero);
    expect(client.retryChats, isNull);
    expect(client.nextChatPage('archive'), isNull);
    engine.pages.last.complete({'@type': 'ok'});
    await Future<void>.delayed(Duration.zero);
    oldRetry();
    expect(client.nextChatPage('archive')!.retry, isFalse);
    expect(client.retryChats, isNull);
    expect(engine.pages, hasLength(2));
  });

  test(
    'M30 partial startup retry respects the remaining chat capacity',
    () async {
      engine.failedInitialList = 'chatListArchive';
      await start();
      for (var i = client.chats.length; i < maxTelegramChats - 1; i++) {
        engine.receive(2000 + i, 'Room $i');
      }
      await Future<void>.delayed(Duration.zero);
      client.retryChats!();
      expect(engine.requests.last['limit'], 1);
      engine.pages.single.completeError(const TdError(503, 'offline'));
      await Future<void>.delayed(Duration.zero);
      final retry = client.retryChats!;
      engine.receive(999, 'Last');
      await Future<void>.delayed(Duration.zero);
      retry();
      expect(client.chats, hasLength(maxTelegramChats));
      expect(client.retryChats, isNull);
      expect(client.nextChatPage('main'), isNull);
      expect(engine.pages, hasLength(1));
    },
  );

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
