import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_content_access.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(10, 'Current');
    addChat(11, 'Shared');
  }

  final stops = <Completer<Map<String, dynamic>>>[];

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] != 'cancelDownloadFile') {
      return super.send(request, timeout: timeout);
    }
    requests.add(request);
    final pending = Completer<Map<String, dynamic>>();
    stops.add(pending);
    return pending.future;
  }

  void document(int chat, int id, String name, {String caption = ''}) => emit({
    '@type': 'updateNewMessage',
    'message': FakeTdEngine.message(
      id: id,
      chatId: chat,
      content: {
        '@type': 'messageDocument',
        'caption': {'@type': 'formattedText', 'text': caption},
        'document': {
          'file_name': name,
          'document': {'id': id, 'size': 100, 'local': {}},
        },
      },
    )..['can_be_saved'] = true,
  });

  void progress(int id, int bytes, {int size = 100, bool active = true}) =>
      emit({
        '@type': 'updateFile',
        'file': {
          'id': id,
          'size': size,
          'local': {
            'is_downloading_active': active,
            'is_downloading_completed': !active && bytes == size,
            'downloaded_size': bytes,
            'path': '/private/cache/fixture.data',
          },
        },
      });
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  final downloads = find.byKey(const ValueKey('telegram-downloads'));
  final screen = find.byKey(const ValueKey('telegram-downloads-screen'));
  Finder stop(int id) => find.byKey(ValueKey('telegram-download-stop-$id'));

  setUp(() {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fixture'),
      databaseDirectory: 'db',
      filesDirectory: 'files',
      databaseKey: 'fixture',
    );
    addTearDown(client.dispose);
  });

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
            open: (_) => fail('Downloads must not open a chat'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.bridgeLogin, isNotNull);
  }

  Future<void> open(WidgetTester tester) async {
    await tester.pumpAndSettle();
    expect(downloads, findsOneWidget);
    await tester.tap(downloads);
    await tester.pumpAndSettle();
    expect(screen, findsOneWidget);
  }

  test('M30 active downloads content access uses the selected backend', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramContentAccess.native, mode == '1');
  });

  testWidgets('M30 active downloads preserve the non-canary list', (
    tester,
  ) async {
    await show(tester, canary: false);
    engine.progress(7, 17);
    await tester.pumpAndSettle();
    expect(downloads, findsNothing);
    expect(client.activeDownloads.single.id, 7);
  });

  testWidgets(
    'M30 active downloads share one progress row without opening or reading a chat',
    (tester) async {
      tester.view.physicalSize = const Size(320, 620);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await show(tester);
      final search = find.byKey(const ValueKey('telegram-search'));
      await tester.enterText(search, 'Current');
      engine.document(10, 7, 'notes.pdf');
      engine.document(11, 7, 'notes.pdf');
      engine.progress(7, 17);
      engine.progress(8, 201, size: 0);
      final before = engine.requests.length;
      await open(tester);
      expect(find.text('Downloads'), findsOneWidget);
      expect(find.text('notes.pdf'), findsOneWidget);
      expect(find.text('17 B / 100 B'), findsOneWidget);
      expect(find.text('201 B'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(stop(7), findsOneWidget);
      expect(stop(8), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        0.17,
      );
      engine.progress(7, 31);
      await tester.pumpAndSettle();
      expect(find.text('31 B / 100 B'), findsOneWidget);
      engine.progress(7, 100, active: false);
      engine.progress(8, 201, active: false);
      await tester.pumpAndSettle();
      expect(find.text('No transfers yet.'), findsOneWidget);
      expect(stop(7), findsNothing);
      expect(stop(8), findsNothing);
      expect(engine.requests, hasLength(before));
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, 'Current');
    },
  );

  testWidgets(
    'M30 active downloads hide filtered, unsupported, protected and withdrawn labels',
    (tester) async {
      await show(tester);
      client.mods.hiddenWords = ['muted'];
      client.chats[11]!.hasProtectedContent = true;
      engine.document(10, 7, 'filtered.pdf', caption: 'muted');
      engine.document(10, 8, 'path/private.pdf');
      engine.document(11, 9, 'protected.pdf');
      engine.document(10, 10, 'shown.pdf');
      for (var id = 7; id <= 10; id++) {
        engine.progress(id, 17);
      }
      await open(tester);
      expect(find.text('shown.pdf'), findsOneWidget);
      expect(find.textContaining('filtered'), findsNothing);
      expect(find.textContaining('protected'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      expect(find.textContaining('muted'), findsNothing);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [10],
        'is_permanent': true,
      });
      await tester.pumpAndSettle();
      expect(find.text('shown.pdf'), findsNothing);
      expect(stop(10), findsOneWidget);
    },
  );

  testWidgets(
    'M30 active downloads stop one transfer and await file updates, with a private retry',
    (tester) async {
      await show(tester);
      engine.progress(7, 5);
      engine.progress(8, 9);
      await open(tester);
      expect(find.text('Stop this download in all chats'), findsNWidgets(2));
      final action = tester.widget<TextButton>(stop(7)).onPressed!;
      action();
      action();
      await tester.pump();
      expect(engine.stops, hasLength(1));
      expect(engine.requests.last, {
        '@type': 'cancelDownloadFile',
        'file_id': 7,
        'only_if_pending': false,
      });
      expect(tester.widget<TextButton>(stop(7)).onPressed, isNull);
      expect(tester.widget<TextButton>(stop(8)).onPressed, isNotNull);
      engine.stops.single.completeError(
        const TdError(503, 'private provider diagnostic'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('private'), findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      await tester.tap(stop(7));
      await tester.pump();
      expect(engine.stops, hasLength(2));
      engine.stops.last.complete({'@type': 'ok'});
      await tester.pumpAndSettle();
      expect(stop(7), findsOneWidget);
      engine.progress(7, 5, active: false);
      await tester.pumpAndSettle();
      expect(stop(7), findsNothing);
      expect(stop(8), findsOneWidget);
    },
  );

  testWidgets(
    'M30 active downloads coalesce stops across navigation but not a restarted transfer',
    (tester) async {
      await show(tester);
      engine.progress(7, 5);
      await open(tester);
      await tester.tap(stop(7));
      await tester.pump();
      expect(engine.stops, hasLength(1));
      await tester.pageBack();
      await tester.pumpAndSettle();
      engine.progress(7, 15);
      await open(tester);
      expect(tester.widget<TextButton>(stop(7)).onPressed, isNull);
      expect(engine.stops, hasLength(1));
      engine.progress(7, 15, active: false);
      engine.progress(7, 1);
      await tester.pumpAndSettle();
      await tester.tap(stop(7));
      await tester.pump();
      expect(engine.stops, hasLength(2));
      engine.stops.first.completeError(
        const TdError(409, 'private old failure'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Unavailable'), findsNothing);
      expect(tester.widget<TextButton>(stop(7)).onPressed, isNull);
      engine.stops.last.complete({'@type': 'ok'});
      await tester.pumpAndSettle();
      expect(tester.widget<TextButton>(stop(7)).onPressed, isNotNull);
    },
  );

  testWidgets(
    'M30 active downloads retire when a replacement client uses the same actor and file IDs',
    (tester) async {
      await show(tester);
      final oldEngine = engine;
      engine.progress(7, 5);
      await open(tester);
      final stale = tester.widget<TextButton>(stop(7)).onPressed!;
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fixture'),
        databaseDirectory: 'db-next',
        filesDirectory: 'files-next',
        databaseKey: 'fixture',
      );
      addTearDown(client.dispose);
      await show(tester);
      engine.progress(7, 15);
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      await open(tester);
      expect(find.text('15 B / 100 B'), findsOneWidget);
      stale();
      await tester.pump();
      expect(oldEngine.stops, isEmpty);
      expect(engine.stops, isEmpty);
    },
  );

  testWidgets(
    'M30 active downloads reject replaced and covered controls and retire on logout',
    (tester) async {
      await show(tester);
      engine.progress(7, 5);
      await open(tester);
      final stale = tester.widget<TextButton>(stop(7)).onPressed!;
      engine.progress(7, 5, active: false);
      engine.progress(7, 26);
      await tester.pumpAndSettle();
      stale();
      final action = tester.widget<TextButton>(stop(7)).onPressed!;
      final navigator = Navigator.of(tester.element(screen));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Cover')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      action();
      expect(engine.stops, isEmpty);
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      await tester.pumpAndSettle();
      expect(client.bridgeLogin, isNull);
      expect(find.text('Cover'), findsOneWidget);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      action();
      expect(engine.stops, isEmpty);
    },
  );
}
