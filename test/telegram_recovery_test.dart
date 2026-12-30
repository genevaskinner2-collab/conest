import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_recovery.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'Current',
      messages: [FakeTdEngine.message(id: 42, chatId: 10, text: 'Restored')],
    );
  }
  String? failure;
  int errorCode = 503;
  Completer<void>? release;
  bool foreground = true;
  bool pauseAfterIdentity = false;
  bool malformed = false;
  final cursors = <int>[];
  final calls = <String>[];
  int count(String type) => calls.where((name) => name == type).length;
  void connection(String type) => emit({
    '@type': 'updateConnectionState',
    'state': {'@type': 'connectionState$type'},
  });
  void restore() {
    failure = null;
    connection('WaitingForNetwork');
    connection('Connecting');
    connection('Ready');
    connection('Ready');
  }

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final type = request['@type'] as String;
    calls.add(type);
    if (type == 'getChatHistory') {
      cursors.add(request['from_message_id'] as int);
    }
    if (type == failure) {
      await release?.future;
      throw TdError(errorCode, 'offline detail');
    }
    if (type == 'getMe') {
      if (malformed) return {'@type': 'user', 'id': 'invalid'};
      if (pauseAfterIdentity) foreground = false;
    }
    return super.send(request, timeout: timeout);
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
}

void main() {
  test(
    'M30 interrupted reads require a full connection edge and one failure',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramRecovery.native, mode == '1');
      final turn = TelegramRecovery()..start(offline: false);
      expect(turn.connected(), isFalse);
      expect(turn.failed(), isFalse);
      expect(turn.connected(), isFalse);
      turn.disconnected();
      expect(turn.connected(), isTrue);
      expect(turn.connected(), isFalse);
      turn.start(offline: true);
      expect(turn.failed(), isFalse);
      expect(turn.connected(), isFalse);
      final late = TelegramRecovery()..start(offline: true);
      expect(late.connected(), isFalse);
      expect(late.failed(), isTrue);
      final retired = TelegramRecovery()
        ..start(offline: true)
        ..finish();
      expect(retired.connected(), isFalse);
      expect(retired.failed(), isFalse);
    },
  );

  late _Engine engine;
  late TelegramClient client;
  setUp(() {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseKey: 'fixture',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
      canAutoRecover: () => engine.foreground,
    );
    addTearDown(client.dispose);
  });
  Future<void> start() async {
    await client.start();
    await Future<void>.delayed(Duration.zero);
  }

  void noWrite() {
    expect(
      engine.calls,
      isNot(
        contains(
          anyOf(
            'sendMessage',
            'resendMessages',
            'viewMessages',
            'setAuthenticationPhoneNumber',
            'requestQrCodeAuthentication',
            'checkAuthenticationCode',
          ),
        ),
      ),
    );
  }

  for (final failure in ['getMe', 'loadChats']) {
    for (final late in [false, true]) {
      test(
        'M30 recovers a transient $failure once across a network edge late=$late',
        () async {
          engine.failure = failure;
          if (late) engine.release = Completer<void>();
          await start();
          expect(engine.count('getMe'), 1);
          if (failure == 'getMe') expect(client.bridgeLogin, isNull);
          final old = client.retryChats;
          engine.restore();
          await Future<void>.delayed(Duration.zero);
          if (late) {
            expect(engine.count(failure), 1);
            engine.release!.complete();
            await Future<void>.delayed(Duration.zero);
          }
          old?.call();
          expect(client.bridgeLogin, isNotNull);
          expect(client.retryChats, isNull);
          expect(client.chats[10]?.title, 'Current');
          expect(engine.count('getMe'), failure == 'getMe' ? 2 : 1);
          // When the main list fails late, the archive can load normally.
          expect(
            engine.count('loadChats'),
            failure == 'getMe'
                ? 2
                : late
                ? 3
                : 4,
          );
          noWrite();
        },
      );
    }
  }

  for (final code in [400, 401, 403, 429]) {
    test('M30 provider refusal $code is never replayed', () async {
      engine.failure = 'getMe';
      engine.errorCode = code;
      await start();
      engine.restore();
      await Future<void>.delayed(Duration.zero);
      expect(client.bridgeLogin, isNull);
      expect(engine.count('getMe'), 1);
      expect(client.retryChats, isNotNull);
      noWrite();
    });
  }

  for (final reason in [
    'paused',
    'retired',
    'challenge',
    'malformed',
    'flood',
  ]) {
    test('M30 startup recovery is withheld after $reason', () async {
      engine.failure = 'getMe';
      if (reason == 'malformed') {
        engine.failure = null;
        engine.malformed = true;
      }
      if (reason == 'flood') {
        engine.failure = 'loadChats';
        engine.errorCode = 429;
      }
      await start();
      final old = client.retryChats;
      expect(old, isNotNull);
      switch (reason) {
        case 'paused':
          engine.foreground = false;
        case 'retired':
          client.retireSession();
        case 'challenge':
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': 'authorizationStateWaitCode'},
          });
      }
      engine.restore();
      await Future<void>.delayed(Duration.zero);
      if (reason == 'challenge' || reason == 'retired') old!();
      expect(engine.count('getMe'), 1);
      expect(engine.count('loadChats'), reason == 'flood' ? 2 : 0);
      noWrite();
    });
  }

  test('M30 a backgrounded retry stops before loading any list', () async {
    engine.failure = 'getMe';
    await start();
    engine.pauseAfterIdentity = true;
    engine.restore();
    await Future<void>.delayed(Duration.zero);
    expect(engine.count('loadChats'), 0);
    expect(client.retryChats, isNotNull);
    engine.foreground = true;
    client.retryChats!();
    await Future<void>.delayed(Duration.zero);
    expect(client.retryChats, isNull);
    expect(engine.count('loadChats'), 2);
    noWrite();
  });

  Finder key(String id) => find.byKey(ValueKey('telegram-$id'));
  Future<void> show(
    WidgetTester tester,
    String? failure, {
    bool canary = false,
  }) async {
    engine.failure = failure;
    final owner = _Owner(client);
    await client.start();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ListenableBuilder(
          listenable: client,
          builder: (_, _) => client.bridgeLogin == null
              ? const SizedBox.shrink()
              : TelegramChatScreen(
                  controller: owner,
                  chatId: 10,
                  canaryFeatures: canary,
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(key('retry-open'), failure == null ? findsNothing : findsOneWidget);
    expect(find.textContaining('offline detail'), findsNothing);
    await tester.enterText(key('composer'), 'Unsent');
    await tester.pumpAndSettle();
  }

  group('M30 interrupted older page', () {
    Future<void> press(WidgetTester tester, {bool canary = true}) async {
      await show(tester, null, canary: canary);
      expect(engine.cursors, [0]);
      engine.calls.clear();
      engine.history[10]!.insert(
        0,
        FakeTdEngine.message(id: 41, chatId: 10, text: 'Older'),
      );
      engine.failure = 'getChatHistory';
      await tester.tap(key('load-older'));
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42]);
      expect(key('message-41'), findsNothing);
      expect(find.textContaining('offline detail'), findsNothing);
      expect(
        find.text(
          engine.release == null
              ? 'Retry loading messages'
              : 'Loading history…',
        ),
        findsOneWidget,
      );
    }

    for (final late in [false, true]) {
      testWidgets('resumes that cursor once with late=$late', (tester) async {
        if (late) engine.release = Completer<void>();
        await press(tester);
        engine.restore();
        await tester.pumpAndSettle();
        if (late) {
          expect(engine.cursors, [0, 42]);
          engine.release!.complete();
          await tester.pumpAndSettle();
        }
        expect(engine.cursors, [0, 42, 42]);
        expect(key('message-41'), findsOneWidget);
        expect(find.text('Unsent'), findsOneWidget);
        expect(engine.count('openChat'), 0);
        engine.restore();
        await tester.pumpAndSettle();
        expect(engine.cursors, [0, 42, 42]);
        noWrite();
      });
    }

    testWidgets('does not block a deliberate send or start two page reads', (
      tester,
    ) async {
      final gate = engine.release = Completer<void>();
      await press(tester);
      try {
        expect(tester.widget<TextButton>(key('load-older')).onPressed, isNull);
        expect(tester.widget<IconButton>(key('send')).onPressed, isNotNull);
        await tester.tap(key('send'));
        await tester.pumpAndSettle();
        expect(engine.count('sendMessage'), 1);
        expect(engine.cursors, [0, 42]);
      } finally {
        gate.complete();
      }
      await tester.pumpAndSettle();
      expect(engine.count('sendMessage'), 1);
    });

    testWidgets('a failed reconnect leaves the next attempt to the user', (
      tester,
    ) async {
      await press(tester);
      engine.connection('WaitingForNetwork');
      engine.connection('Ready');
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42, 42]);
      expect(find.text('Retry loading messages'), findsOneWidget);
      expect(find.textContaining('offline detail'), findsNothing);
      engine.restore();
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42, 42]);
      await tester.tap(key('load-older'));
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42, 42, 42]);
      expect(key('message-41'), findsOneWidget);
      noWrite();
    });

    testWidgets('manual retry retires an interrupted attempt', (tester) async {
      await press(tester);
      engine.failure = null;
      engine.connection('Ready');
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42]);
      await tester.tap(key('load-older'));
      await tester.pumpAndSettle();
      expect(key('message-41'), findsOneWidget);
      engine.restore();
      await tester.pumpAndSettle();
      expect(engine.cursors, [0, 42, 42]);
      noWrite();
    });

    for (final reason in [
      'pause',
      'covered',
      'denied',
      'flood',
      'logout',
      'cursor',
      'stable',
      'policy',
    ]) {
      testWidgets('no replay after $reason', (tester) async {
        if (reason == 'denied') engine.errorCode = 403;
        if (reason == 'flood') engine.errorCode = 429;
        await press(tester, canary: reason != 'stable');
        switch (reason) {
          case 'pause':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          case 'covered':
            unawaited(
              showDialog<void>(
                context: tester.element(key('composer')),
                builder: (_) => const AlertDialog(content: Text('Covered')),
              ),
            );
            await tester.pumpAndSettle();
          case 'logout':
            client.retireSession();
            client.refresh();
          case 'cursor':
            engine.failure = null;
            await client.loadOlder(10);
            await tester.pumpAndSettle();
            expect(client.visibleMessage(10, 41), isNotNull);
          case 'policy':
            engine.foreground = false;
        }
        final before = [...engine.cursors];
        engine.restore();
        await tester.pumpAndSettle();
        expect(engine.cursors, before);
        noWrite();
      });
    }
  });

  for (final failed in ['openChat', 'getChatHistory']) {
    testWidgets(
      'M30 visible $failed recovers without reading or resending a draft',
      (tester) async {
        await show(tester, failed);
        engine.restore();
        await tester.pumpAndSettle();
        expect(find.text('Restored'), findsOneWidget);
        expect(find.text('Unsent'), findsOneWidget);
        expect(client.draftOf(10)!.text, 'Unsent');
        expect(key('retry-open'), findsNothing);
        expect(engine.count('openChat'), failed == 'openChat' ? 2 : 1);
        expect(
          engine.count('getChatHistory'),
          failed == 'getChatHistory' ? 2 : 1,
        );
        noWrite();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final reason in ['pause', 'covered', 'denied', 'logout']) {
    testWidgets('M30 visible history recovery is retired by $reason', (
      tester,
    ) async {
      if (reason == 'denied') engine.errorCode = 403;
      await show(tester, 'getChatHistory');
      if (reason == 'pause') {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
      } else if (reason == 'covered') {
        unawaited(
          showDialog<void>(
            context: tester.element(key('composer')),
            builder: (_) => const AlertDialog(content: Text('Covered')),
          ),
        );
        await tester.pumpAndSettle();
      } else if (reason == 'logout') {
        client.retireSession();
        client.refresh();
      }
      engine.restore();
      await tester.pumpAndSettle();
      if (reason == 'pause') {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      }
      expect(engine.count('getChatHistory'), 1);
      noWrite();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
