import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart' show IdentityRecord;
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'Synthetic',
      messages: [FakeTdEngine.message(id: 1, chatId: 10)],
    );
  }

  final upload = Completer<void>();
  Completer<void>? reactionGate;
  int sends = 0;

  List<int> get reads => [
    for (final r in requests)
      if (r['@type'] == 'viewMessages')
        (r['message_ids'] as List).single as int,
  ];

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'searchChatMessages') {
      requests.add(request);
      return {
        '@type': 'foundChatMessages',
        'total_count': 1,
        'messages': [
          {
            ...FakeTdEngine.message(id: 42, chatId: 10, text: 'Pinned note'),
            'is_pinned': true,
          },
        ],
        'next_from_message_id': 0,
      };
    }
    if (request['@type'] == 'sendMessage') {
      sends++;
      await upload.future;
    }
    if (request['@type'] == 'getMessageAvailableReactions') {
      await reactionGate?.future;
    }
    return super.send(request, timeout: timeout);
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
  IdentityRecord? get identity => null;
  bool needsConsent = false;
  @override
  Future<String?> withoutFileMetadata(
    String path,
    String name, {
    bool acceptPartial = false,
  }) async {
    if (needsConsent) throw FileMetadataException(name);
    return null;
  }

  @override
  String outgoingFileName(String name) => name;
}

void main() {
  const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
  const selected = [
    {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
  ];
  final field = find.byKey(const ValueKey('telegram-composer'));
  final attach = find.byIcon(Icons.attach_file);
  late _Engine engine;
  late _Owner owner;
  late TelegramClient client;
  late AppLocalizations labels;
  late Completer<Object?> result;
  late List<String> launches;

  Future<void> startChat(WidgetTester tester, {bool canary = false}) async {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseDirectory: '/tmp/fake/db',
      filesDirectory: '/tmp/fake/files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
    result = Completer<Object?>();
    launches = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) {
      launches.add(call.method);
      return result.future;
    });
    await client.start();
    await tester.pump();
    owner = _Owner(client);
    final screen = TelegramChatScreen(
      controller: owner,
      chatId: 10,
      canaryFeatures: canary,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Navigator(
          onGenerateRoute: (_) =>
              MaterialPageRoute<void>(builder: (_) => screen),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(engine.reads, [1]);
    labels = AppLocalizations.of(tester.element(field));
  }

  final counts = find.byKey(const ValueKey('telegram-reactions-1'));
  final fire = find.byKey(const ValueKey('telegram-option-🔥'));

  void updateReactions({bool mine = false}) {
    engine.emit({
      '@type': 'updateMessageInteractionInfo',
      'chat_id': 10,
      'message_id': 1,
      'interaction_info': {
        'reactions': {
          'reactions': [
            {
              'type': {'@type': 'reactionTypeEmoji', 'emoji': '🔥'},
              'total_count': 2,
              'is_chosen': mine,
            },
          ],
        },
      },
    });
  }

  Iterable<Map<String, Object?>> changes() => engine.requests.where(
    (r) => const {
      'addMessageReaction',
      'removeMessageReaction',
    }.contains(r['@type']),
  );

  for (final mine in [false, true]) {
    testWidgets('M30 reaction count waits for a choice (mine=$mine)', (
      tester,
    ) async {
      await startChat(tester, canary: true);
      await tester.enterText(field, 'My draft');
      updateReactions(mine: mine);
      await tester.pumpAndSettle();
      expect(counts, findsOneWidget);
      expect(
        engine.requests.where(
          (r) => r['@type'] == 'getMessageAvailableReactions',
        ),
        isEmpty,
      );
      await tester.tap(counts);
      await tester.pumpAndSettle();
      expect(changes(), isEmpty);
      expect(tester.widget<IconButton>(fire).isSelected, mine);
      await tester.tap(fire);
      await tester.pumpAndSettle();
      expect(
        changes().single['@type'],
        mine ? 'removeMessageReaction' : 'addMessageReaction',
      );
      expect(changes().single['chat_id'], 10);
      expect(changes().single['message_id'], 1);
      expect(tester.widget<TextField>(field).controller!.text, 'My draft');
      expect(engine.reads, [1]);
      expect(engine.sends, 0);
    });
  }

  testWidgets('M30 reaction count remains text on the regular chat', (
    tester,
  ) async {
    await startChat(tester);
    updateReactions();
    await tester.pumpAndSettle();
    expect(counts, findsNothing);
    expect(find.text('🔥 2'), findsOneWidget);
    expect(changes(), isEmpty);
  });

  testWidgets('M30 reaction count retains its long-press message menu', (
    tester,
  ) async {
    await startChat(tester, canary: true);
    updateReactions();
    await tester.pumpAndSettle();
    expect(counts, findsOneWidget);
    await tester.longPress(counts);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('telegram-reply')), findsOneWidget);
    expect(fire, findsNothing);
    expect(changes(), isEmpty);
  });

  testWidgets('M30 reaction count retires the picker after a changed choice', (
    tester,
  ) async {
    await startChat(tester, canary: true);
    updateReactions();
    await tester.pumpAndSettle();
    expect(counts, findsOneWidget);
    await tester.tap(counts);
    await tester.pumpAndSettle();
    final stale = tester.widget<IconButton>(fire).onPressed!;
    updateReactions(mine: true);
    await tester.pumpAndSettle();
    expect(fire, findsNothing);
    stale();
    await tester.pumpAndSettle();
    expect(changes(), isEmpty);
    expect(engine.reads, [1]);
  });

  for (final logout in [false, true]) {
    testWidgets('M30 reaction count drops a late response (logout=$logout)', (
      tester,
    ) async {
      await startChat(tester, canary: true);
      updateReactions();
      await tester.pumpAndSettle();
      final gate = engine.reactionGate = Completer<void>();
      final callback = tester.widget<TextButton>(counts).onPressed!;
      callback();
      callback();
      await tester.pump();
      if (logout) {
        client.retireSession();
      } else {
        updateReactions(mine: true);
      }
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        engine.requests.where(
          (r) => r['@type'] == 'getMessageAvailableReactions',
        ),
        hasLength(1),
      );
      expect(fire, findsNothing);
      expect(changes(), isEmpty);
      expect(engine.reads, [1]);
    });
  }

  testWidgets(
    'M30 More opens the provider reaction picker for exactly one message',
    (tester) async {
      await startChat(tester);
      final bubble = find.byKey(const ValueKey('telegram-message-1'));
      await tester.longPressAt(tester.getTopLeft(bubble) + const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(
        engine.requests.where(
          (r) => r['@type'] == 'getMessageAvailableReactions',
        ),
        isEmpty,
      );
      await tester.tap(find.byKey(const ValueKey('telegram-more-reactions')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-option-🔥')));
      await tester.pumpAndSettle();
      final selected = engine.requests.singleWhere(
        (r) => r['@type'] == 'addMessageReaction',
      );
      expect(selected['chat_id'], 10);
      expect(selected['message_id'], 1);
      expect(selected['reaction_type'], {
        '@type': 'reactionTypeEmoji',
        'emoji': '🔥',
      });
      expect(client.messagesOf(10).single.myReactions, {'🔥'});
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'M30 chat menu opens current pins without advancing live receipts',
    (tester) async {
      await startChat(tester);
      await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-pinned-list')));
      await tester.pumpAndSettle();
      expect(find.text('Pinned note'), findsOneWidget);
      expect(engine.reads, [1]);
      engine.emit({
        '@type': 'updateMessageIsPinned',
        'chat_id': 10,
        'message_id': 42,
        'is_pinned': false,
      });
      await tester.pumpAndSettle();
      expect(find.text('Pinned note'), findsNothing);
      expect(find.text(labels.uiUnavailable2C9C1F), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  Future<void> start(WidgetTester tester, {bool export = false}) async {
    await startChat(tester);
    await tester.enterText(field, 'My caption');
    if (export) {
      await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(labels.telegramExport));
    } else {
      await tester.tap(attach);
    }
    await tester.pumpAndSettle();
    expect(launches, [export ? 'save' : 'any']);
  }

  Future<void> incoming(WidgetTester tester, int id) async {
    engine.emit({
      '@type': 'updateNewMessage',
      'message': FakeTdEngine.message(id: id, chatId: 10, text: 'Row $id'),
    });
    await tester.pumpAndSettle();
    expect(find.text('Row $id'), findsOneWidget);
  }

  for (final action in ['cancel', 'export', 'upload']) {
    testWidgets('Telegram picker waits to read until $action returns', (
      tester,
    ) async {
      await start(tester, export: action == 'export');
      await incoming(tester, 2);
      await incoming(tester, 3);
      expect(engine.reads, [1]);
      final upload = action == 'upload';
      result.complete(upload ? selected : null);
      await tester.pumpAndSettle();
      expect(engine.reads, [1, 3]);
      expect(engine.sends, upload ? 1 : 0);
      if (upload) {
        engine.upload.complete();
        await tester.pumpAndSettle();
      } else {
        expect(client.draftOf(10)?.text, 'My caption');
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final allow in [true, false]) {
    testWidgets(
      'Telegram picker asks before sending the original allow=$allow',
      (tester) async {
        await start(tester);
        owner.needsConsent = true;
        result.complete(selected);
        await tester.pumpAndSettle();
        expect(find.text(labels.uiSendWithItsDetailsF287FB), findsOneWidget);
        expect(engine.sends, 0);
        await tester.tap(
          find.text(allow ? labels.uiSendAnyway911263 : labels.actionCancel),
        );
        await tester.pumpAndSettle();
        expect(engine.sends, allow ? 1 : 0);
        if (allow) {
          engine.upload.complete();
          await tester.pumpAndSettle();
        } else {
          expect(client.draftOf(10)?.text, 'My caption');
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Telegram picker blocks a second chooser during export', (
    tester,
  ) async {
    await start(tester, export: true);
    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(launches, ['save']);
    result.complete(null);
    await tester.pumpAndSettle();
    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(launches, ['save', 'any']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Telegram picker drops a covered failure and reads on dialog dismissal',
    (tester) async {
      await start(tester);
      final context = tester.element(field);
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(content: Text('Cover')),
        ),
      );
      await tester.pumpAndSettle();
      await incoming(tester, 2);
      result.completeError(PlatformException(code: 'fixture'));
      await tester.pumpAndSettle();
      expect(engine.reads, [1]);
      Navigator.of(context, rootNavigator: true).pop();
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(engine.reads, [1, 2]);
      expect(engine.sends, 0);
      expect(client.draftOf(10)?.text, 'My caption');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Telegram picker cannot send or read after signing back into the same user',
    (tester) async {
      await start(tester);
      final old = client.bridgeLogin!;
      await incoming(tester, 2);
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await tester.pumpAndSettle();
      expect(client.bridgeLogin, isNot(same(old)));
      expect(field, findsNothing);
      client.saveDraft(client.bridgeLogin!, 10, 'New login');
      result.complete(selected);
      await tester.pumpAndSettle();
      expect(engine.sends, 0);
      expect(engine.reads, [1]);
      expect(client.draftOf(10)?.text, 'New login');
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Telegram picker accepts selection before resume but waits to read',
    (tester) async {
      await start(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      try {
        await incoming(tester, 2);
        result.complete(selected);
        await tester.pumpAndSettle();
        expect(engine.sends, 1);
        expect(engine.reads, [1]);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpAndSettle();
      expect(engine.reads, [1, 2]);
      engine.upload.completeError(StateError('provider detail'));
      await tester.pumpAndSettle();
      expect(find.textContaining('provider detail'), findsNothing);
      expect(
        find.text(
          labels.uiCouldNotSendAttachmentValueEFF771(
            labels.uiUnavailable2C9C1F,
          ),
        ),
        findsOneWidget,
      );
      expect(client.draftOf(10)?.text, 'My caption');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Telegram picker explains pathless selection and preserves draft',
    (tester) async {
      await start(tester);
      result.complete([
        {'name': 'demo.txt', 'size': 1},
      ]);
      await tester.pumpAndSettle();
      expect(
        find.text(
          labels.uiValueLocalFilePathUnavailable217177(labels.uiFile2C3CAF),
        ),
        findsOneWidget,
      );
      expect(engine.sends, 0);
      expect(client.draftOf(10)?.text, 'My caption');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Telegram picker hides platform error details and resumes reads',
    (tester) async {
      await start(tester);
      await incoming(tester, 2);
      result.completeError(
        PlatformException(code: 'fixture', message: 'provider detail'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('provider detail'), findsNothing);
      expect(
        find.text(
          labels.uiCouldNotOpenFilePicker8FF0C0(labels.uiUnavailable2C9C1F),
        ),
        findsOneWidget,
      );
      expect(engine.reads, [1, 2]);
      expect(client.draftOf(10)?.text, 'My caption');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
