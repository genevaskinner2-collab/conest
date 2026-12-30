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
import 'package:flutter/services.dart';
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
  Completer<void>? beforeTranslation;
  bool reject = false;
  bool denyEdit = false;
  int attempts = 0;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'getMessage') {
      requests.add(request);
      return history[request['chat_id']]!.singleWhere(
        (row) => row['id'] == request['message_id'],
      );
    }
    if (denyEdit && request['@type'] == 'getMessageProperties') {
      requests.add(request);
      return {'@type': 'messageProperties', 'can_be_edited': false};
    }
    if (request['@type'] == 'translateText') {
      await beforeTranslation?.future;
    }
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
  bool ownsClient(TelegramClient value) =>
      identical(client, value) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
  final cleaned = <(String, String, bool)>[];
  @override
  Future<String?> withoutFileMetadata(
    String path,
    String name, {
    bool acceptPartial = false,
  }) async {
    cleaned.add((path, name, acceptPartial));
    return null;
  }

  @override
  String outgoingFileName(String name) => name;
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

  Future<void> start(WidgetTester tester, {bool canary = false}) async {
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
                      canaryFeatures: canary,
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

  Map<String, dynamic> document() => {
    '@type': 'messageDocument',
    'caption': {'text': 'Trip notes'},
    'document': {
      'file_name': 'notes.pdf',
      'document': {'id': 77, 'size': 100, 'local': {}},
    },
  };

  Future<void> showDocument(WidgetTester tester) async {
    engine.history[10]!.first = FakeTdEngine.message(
      id: 1,
      chatId: 10,
      content: document(),
    );
    await start(tester);
    await open(tester);
    expect(find.text('Trip notes'), findsOneWidget);
  }

  void progress(int bytes) => engine.emit({
    '@type': 'updateFile',
    'file': {
      'id': 77,
      'size': 100,
      'local': {'is_downloading_active': true, 'downloaded_size': bytes},
    },
  });

  test('M30 media progress keeps distinct versions for shared files', () {
    const file = TgFile(id: 77, name: 'notes.pdf');
    const first = TgContent(TgContentKind.document, file: file);
    final second = TgContent(TgContentKind.document, file: file);
    final active = first.withFile(
      const TgFile(id: 77, name: 'notes.pdf', downloading: true),
    );
    expect(active.revision, same(first.revision));
    expect(active.revision, isNot(same(second.revision)));
    expect(active.revision, isNot(isA<TgContent>()));
    expect(active.revision, isNot(isA<TgFile>()));
    for (final replacement in [
      const TgFile(id: 78, name: 'notes.pdf'),
      const TgFile(id: 77, name: 'changed.pdf'),
      null,
    ]) {
      expect(
        active.withFile(replacement).revision,
        isNot(same(first.revision)),
      );
    }
  });

  for (final reopen in [false, true]) {
    testWidgets(
      'M30 media progress keeps a file reply through completion reopen=$reopen',
      (tester) async {
        await showDocument(tester);
        await choose(tester);
        await tester.enterText(field, 'My reply');
        engine.downloadsFinish = Completer<void>();
        await tester.tap(find.byKey(const ValueKey('telegram-download-1')));
        await tester.pumpAndSettle();
        expect(client.activeDownloads.single.downloadedBytes, 40);
        if (reopen) await leave(tester);
        progress(80);
        engine.downloadsFinish.complete();
        await tester.pumpAndSettle();
        if (reopen) await open(tester);
        expect(find.byKey(const ValueKey('telegram-open-1')), findsOneWidget);
        expect(draft(tester), 'My reply');
        expect(find.text('Trip notes'), findsNWidgets(2));
        expect(client.draftReply(10), same(client.visibleMessage(10, 1)));
        await tester.tap(send);
        await tester.pumpAndSettle();
        final request = engine.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        expect((request['reply_to'] as Map)['message_id'], 1);
        expect(draft(tester), isEmpty);
        await leave(tester);
      },
    );
  }

  testWidgets(
    'M30 media progress preserves an open reply menu but not a content replacement',
    (tester) async {
      await showDocument(tester);
      final original = client.visibleMessage(10, 1)!;
      await tester.longPress(find.text('Trip notes'));
      await tester.pumpAndSettle();
      progress(10);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-reply')));
      await tester.pumpAndSettle();
      expect(client.hasCurrentTarget(original), isTrue);
      expect(client.draftReply(10)?.id, 1);
      await tester.enterText(field, 'Keep the words');
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 1,
        'new_content': document(),
      });
      progress(40);
      await tester.pumpAndSettle();
      expect(client.hasCurrentTarget(original), isFalse);
      expect(client.draftReply(10), isNull);
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(engine.attempts, 0);
      expect(draft(tester), 'Keep the words');
      await leave(tester);
    },
  );

  testWidgets('M30 protected text cannot be translated from a stale menu', (
    tester,
  ) async {
    await showDocument(tester);
    await tester.longPress(find.text('Trip notes'));
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('telegram-translate'));
    expect(action, findsOneWidget);
    engine.emit({
      '@type': 'updateChatHasProtectedContent',
      'chat_id': 10,
      'has_protected_content': true,
    });
    await tester.pumpAndSettle();
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(
      engine.requests.where((r) => r['@type'] == 'translateText'),
      isEmpty,
    );
    await leave(tester);
  });

  testWidgets(
    'M30 media progress preserves caption translation only for its source',
    (tester) async {
      client.mods.translateTo = 'es';
      engine.beforeTranslation = Completer<void>();
      await showDocument(tester);
      await tester.longPress(find.text('Trip notes'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-translate')));
      await tester.pumpAndSettle();
      progress(10);
      await tester.pumpAndSettle();
      engine.beforeTranslation!.complete();
      await tester.pumpAndSettle();
      final translation = find.text('[es] Trip notes');
      expect(translation, findsOneWidget);
      progress(70);
      await tester.pumpAndSettle();
      expect(translation, findsOneWidget);
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 1,
        'new_content': document(),
      });
      await tester.pumpAndSettle();
      expect(translation, findsNothing);
      expect(
        engine.requests.where((r) => r['@type'] == 'translateText'),
        hasLength(1),
      );
      await leave(tester);
    },
  );

  testWidgets(
    'M30 media progress cannot send a picker result under a root dialog',
    (tester) async {
      await start(tester);
      final owner = _Owner(client);
      final screen = TelegramChatScreen(controller: owner, chatId: 10);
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
      final gate = Completer<void>();
      var launches = 0;
      const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        launches++;
        await gate.future;
        return [
          {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
        ];
      });
      await tester.enterText(field, 'Pending caption');
      await tester.tap(find.byIcon(Icons.attach_file));
      await tester.pump();
      expect(launches, 1);
      unawaited(
        showDialog<void>(
          context: tester.element(field),
          builder: (_) => const AlertDialog(content: Text('Cover')),
        ),
      );
      await tester.pumpAndSettle();
      gate.complete();
      await tester.pumpAndSettle();
      expect(engine.attempts, 0);
      expect(owner.cleaned, isEmpty);
      Navigator.of(tester.element(find.text('Cover'))).pop();
      await tester.pumpAndSettle();
      expect(draft(tester), 'Pending caption');
      await tester.tap(find.byIcon(Icons.attach_file));
      await tester.pumpAndSettle();
      expect(launches, 2);
      expect(owner.cleaned, [('/synthetic/demo.txt', 'demo.txt', false)]);
      expect(engine.attempts, 1);
      expect(draft(tester), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  group('M30 removing failed messages', () {
    final me = find.byKey(const ValueKey('telegram-delete-me'));
    final all = find.byKey(const ValueKey('telegram-delete-all'));
    final confirm = find.byKey(const ValueKey('telegram-confirm-delete'));
    final cancel = find.byKey(const ValueKey('telegram-cancel-delete'));
    final bubble = find.byKey(const ValueKey('telegram-message-2'));

    Future<void> menu(WidgetTester tester) async {
      await tester.longPressAt(tester.getTopLeft(bubble) + const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(all, findsNothing);
    }

    for (final replaced in [false, true]) {
      testWidgets('confirm retains the draft when replaced=$replaced', (
        tester,
      ) async {
        engine.history[10]!.last['sending_state'] = {
          '@type': 'messageSendingStateFailed',
          'can_retry': false,
        };
        await start(tester, canary: true);
        await open(tester);
        await tester.enterText(field, 'Unsent text');
        final before = engine.requests.length;
        await menu(tester);
        expect(me, findsOneWidget);
        await tester.ensureVisible(me);
        await tester.tap(me);
        await tester.pumpAndSettle();
        await tester.tap(cancel);
        await tester.pumpAndSettle();
        expect(engine.requests.skip(before), isEmpty);
        await menu(tester);
        await tester.ensureVisible(me);
        await tester.tap(me);
        await tester.pumpAndSettle();
        if (replaced) {
          final retained = tester.widget<FilledButton>(confirm).onPressed!;
          engine.emit({
            '@type': 'updateMessageSendSucceeded',
            'old_message_id': 2,
            'message': FakeTdEngine.message(
              id: 21,
              chatId: 10,
              sender: 1,
              outgoing: true,
              text: 'My message',
            ),
          });
          await tester.pumpAndSettle();
          expect(confirm, findsNothing);
          retained();
        } else {
          await tester.tap(confirm);
        }
        await tester.pumpAndSettle();
        expect(draft(tester), 'Unsent text');
        final changes = engine.requests
            .skip(before)
            .where(
              (r) => {
                'getMessageProperties',
                'getMessage',
                'deleteMessages',
                'resendMessages',
              }.contains(r['@type']),
            );
        if (replaced) {
          expect(changes, isEmpty);
          expect(client.visibleMessage(10, 21)?.sendState, TgSendState.sent);
        } else {
          expect(changes.map((r) => r['@type']), [
            'getMessageProperties',
            'getMessage',
            'deleteMessages',
          ]);
          expect(changes.last, {
            '@type': 'deleteMessages',
            'chat_id': 10,
            'message_ids': [2],
            'revoke': false,
          });
          expect(
            client.visibleMessage(10, 2)?.sendState,
            isNot(TgSendState.failed),
          );
        }
      });
    }

    for (final mode in ['stable', 'pending', 'incoming']) {
      testWidgets('no removal for $mode rows', (tester) async {
        final row = engine.history[10]!.last;
        row['sending_state'] = {
          '@type': mode == 'pending'
              ? 'messageSendingStatePending'
              : 'messageSendingStateFailed',
        };
        if (mode == 'incoming') row['is_outgoing'] = false;
        await start(tester, canary: mode != 'stable');
        await open(tester);
        await menu(tester);
        expect(me, findsNothing);
      });
    }
  });

  testWidgets('M30 confirms the selected deletion scope before sending', (
    tester,
  ) async {
    await start(tester);
    await open(tester);

    Future<void> chooseDeletion(String action) async {
      final bubble = find.byKey(const ValueKey('telegram-message-2'));
      // A repeated hold on the text itself selects words. Hold the bubble
      // padding to reopen the same actions after cancelling the first one.
      await tester.longPressAt(tester.getTopLeft(bubble) + const Offset(4, 4));
      await tester.pumpAndSettle();
      final tile = find.byKey(ValueKey('telegram-delete-$action'));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    await chooseDeletion('me');
    expect(find.text('Delete for me'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('telegram-cancel-delete')));
    await tester.pumpAndSettle();
    expect(
      engine.requests.where((r) => r['@type'] == 'getMessageProperties'),
      isEmpty,
    );

    await chooseDeletion('all');
    expect(find.text('Delete for everyone'), findsOneWidget);
    expect(
      engine.requests.where((r) => r['@type'] == 'deleteMessages'),
      isEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('telegram-confirm-delete')));
    await tester.pumpAndSettle();
    expect(engine.requests.singleWhere((r) => r['@type'] == 'deleteMessages'), {
      '@type': 'deleteMessages',
      'chat_id': 10,
      'message_ids': [2],
      'revoke': true,
    });
    await leave(tester);
  });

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

  const prevent = '''{
    "id":"prevent","name":"Prevent","permissions":["editOutgoing"],
    "rules":[
      {"do":"block","contains":"private:"},
      {"do":"replace","from":"typo","to":"correct"}
    ]
  }''';

  for (final when in ['before', 'during']) {
    testWidgets(
      'M30 outgoing rules installed $when picking a file protect the caption',
      (tester) async {
        await start(tester);
        await open(tester);
        final gate = Completer<void>();
        var launches = 0;
        const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            launches++;
            await gate.future;
            return [
              {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
            ];
          },
        );
        final caption = when == 'before' ? 'private: draft' : 'typo';
        await tester.enterText(field, caption);
        if (when == 'before') expect(client.mods.install(prevent), isTrue);
        await tester.tap(find.byIcon(Icons.attach_file));
        await tester.pump();
        if (when == 'during') expect(client.mods.install(prevent), isTrue);
        gate.complete();
        await tester.pumpAndSettle();
        expect(launches, when == 'before' ? 0 : 1);
        expect(engine.attempts, 0);
        expect(draft(tester), caption);
        expect(client.draftOf(10)!.text, caption);
        expect(
          find.textContaining('A message filter blocked this draft.'),
          findsOneWidget,
        );
        await leave(tester);
      },
    );
  }

  testWidgets(
    'M30 outgoing rules apply to an edit while restoring an ordinary draft',
    (tester) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'My own draft');
      await choose(tester, edit: true);
      expect(client.mods.install(prevent), isTrue);
      await tester.enterText(field, 'a typo');
      await tester.tap(send);
      await tester.pumpAndSettle();
      final edit = engine.requests.singleWhere(
        (r) => r['@type'] == 'editMessageText',
      );
      final input = edit['input_message_content'] as Map;
      expect((input['text'] as Map)['text'], 'a correct');
      expect(draft(tester), 'My own draft');
      expect(client.draftOf(10)!.text, 'My own draft');
      await leave(tester);
    },
  );

  testWidgets(
    'M30 outgoing rules keep a blocked edit and the original composer draft separate',
    (tester) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'My own draft');
      await choose(tester, edit: true);
      expect(client.mods.install(prevent), isTrue);
      await tester.enterText(field, 'private: edit');
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(
        engine.requests.where((r) => r['@type'] == 'editMessageText'),
        isEmpty,
      );
      expect(draft(tester), 'private: edit');
      expect(client.draftOf(10)!.text, 'My own draft');
      expect(
        find.textContaining('A message filter blocked this draft.'),
        findsOneWidget,
      );
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(draft(tester), 'My own draft');
    },
  );

  testWidgets(
    'M30 a denied edit preserves both the input and separate unsent draft',
    (tester) async {
      await start(tester);
      await open(tester);
      await tester.enterText(field, 'Unsent draft');
      await choose(tester, edit: true);
      await tester.enterText(field, 'Revised text');
      engine.denyEdit = true;
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(draft(tester), 'Revised text');
      expect(
        engine.requests.where((r) => r['@type'] == 'editMessageText'),
        isEmpty,
      );
      // Wait out the denial notice covering the send button.
      final notice = find.byType(SnackBar);
      expect(notice, findsOneWidget);
      await tester.pump(tester.widget<SnackBar>(notice).duration);
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
      engine.denyEdit = false;
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(draft(tester), 'Unsent draft');
      expect(find.text('Revised text'), findsOneWidget);
      expect(engine.attempts, 0);
      await leave(tester);
    },
  );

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
