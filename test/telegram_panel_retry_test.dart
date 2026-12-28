import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart' show IdentityRecord;
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_client_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);

  String? failure;
  final calls = <String>[];
  final _held = <String, Completer<Map<String, dynamic>>>{};

  Completer<Map<String, dynamic>> hold(String method) =>
      _held[method] = Completer<Map<String, dynamic>>();

  int count(String method) => calls.where((op) => op == method).length;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final type = request['@type'];
    final method =
        (type == 'loadChats' ? (request['chat_list'] as Map)['@type'] : type)
            as String;
    calls.add(method);
    final held = _held.remove(method);
    if (held != null) return held.future;
    if (method == failure) throw const TdError(503, 'unavailable detail');
    return super.send(request, timeout: timeout);
  }
}

class _Owner extends Fake implements MessengerController {
  _Owner(_Engine engine, {_Engine? second, bool standalone = false}) {
    if (standalone) account = {'enabled': true, 'dbKey': 'primary'};
    final engines = [engine, ?second].iterator;
    telegram = TelegramService(
      keys: const TelegramApiKeys(1, 'fixture'),
      probe: () => true,
      engineFactory: () => engines.moveNext() ? engines.current : null,
      directory: () async => Directory('/fixture/unused'),
      bridgeOwner: standalone ? null : () => profile,
      readAccount: () => account,
      writeAccount: (next) async => account = next!,
      readMods: () => null,
      writeMods: (_) {},
    );
    addTearDown(telegram.dispose);
  }

  Object profile = Object();
  Map<String, Object?> account = {
    'enabled': true,
    'dbKey': 'primary',
    'selectedSession': 'primary',
    'localSessions': [
      {'id': '1' * 32, 'dbKey': 'secondary', 'number': 2},
    ],
  };

  @override
  late final TelegramService telegram;
  @override
  IdentityRecord? get identity => null;
  @override
  void addListener(VoidCallback listener) => telegram.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      telegram.removeListener(listener);
}

Future<void> _show(WidgetTester tester, _Owner owner) async {
  await owner.telegram.start();
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: TelegramClientPanel(controller: owner),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final retry = find.byKey(const ValueKey('telegram-panel-retry-list'));
  final connecting = find.byKey(const ValueKey('telegram-panel-connecting'));
  final signedIn = find.byKey(const ValueKey('telegram-signed-in'));
  final mods = find.byKey(const ValueKey('telegram-mods-open'));
  VoidCallback retryAction(WidgetTester tester) =>
      tester.widget<TextButton>(retry).onPressed!;
  Map<String, dynamic> user(String name) => {
    '@type': 'user',
    'id': 1,
    'first_name': name,
  };

  testWidgets(
    'Telegram panel retry waits for a verified identity and recovers getMe once',
    (tester) async {
      final engine = _Engine();
      final initial = engine.hold('getMe');
      final owner = _Owner(engine);
      await _show(tester, owner);
      expect(engine.count('getMe'), 1);
      expect(connecting, findsOneWidget);
      expect(signedIn, findsNothing);
      expect(mods, findsNothing);
      expect(retry, findsNothing);
      initial.completeError(const TdError(503, 'unavailable detail'));
      await tester.pumpAndSettle();
      expect(retry, findsOneWidget);
      expect(connecting, findsNothing);
      expect(signedIn, findsNothing);
      expect(find.textContaining('unavailable detail'), findsNothing);
      expect(engine.count('chatListMain'), 0);
      final stale = retryAction(tester);
      final next = engine.hold('getMe');
      await tester.tap(retry);
      stale();
      await tester.pumpAndSettle();
      expect(engine.count('getMe'), 2);
      expect(retry, findsNothing);
      expect(signedIn, findsNothing);
      expect(connecting, findsOneWidget);
      next.complete(user('Confirmed'));
      await tester.pumpAndSettle();
      stale();
      expect(retry, findsNothing);
      expect(signedIn, findsOneWidget);
      expect(mods, findsOneWidget);
      expect(find.textContaining('Confirmed'), findsOneWidget);
      expect(engine.count('getMe'), 2);
      expect(engine.count('chatListMain'), 1);
      expect(engine.count('chatListArchive'), 1);
      expect(engine.count('viewMessages'), 0);
    },
  );

  testWidgets(
    'Telegram panel retry restores a standalone session after a malformed identity',
    (tester) async {
      final engine = _Engine();
      final initial = engine.hold('getMe');
      final owner = _Owner(engine, standalone: true);
      await _show(tester, owner);
      initial.complete({...user('Unknown'), 'id': 0});
      await tester.pumpAndSettle();
      expect(signedIn, findsNothing);
      expect(find.textContaining('Unknown'), findsNothing);
      expect(retry, findsOneWidget);
      expect(engine.count('chatListMain'), 0);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(signedIn, findsOneWidget);
      expect(retry, findsNothing);
      expect(find.textContaining('Me Self'), findsOneWidget);
      expect(engine.count('getMe'), 2);
      expect(engine.count('chatListMain'), 1);
      expect(engine.count('chatListArchive'), 1);
    },
  );

  for (final failed in ['chatListMain', 'chatListArchive']) {
    testWidgets(
      'Telegram panel retry recovers only $failed without signing in again',
      (tester) async {
        final engine = _Engine()..failure = failed;
        final owner = _Owner(engine);
        await _show(tester, owner);
        final login = owner.telegram.client!.bridgeLogin;
        expect(login, isNotNull);
        expect(signedIn, findsOneWidget);
        expect(retry, findsOneWidget);
        final stale = retryAction(tester);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(retry, findsOneWidget);
        engine.failure = null;
        stale();
        expect(engine.count(failed), 2);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(retry, findsNothing);
        expect(signedIn, findsOneWidget);
        expect(owner.telegram.client!.bridgeLogin, same(login));
        expect(engine.count('getMe'), 1);
        expect(engine.count('chatListMain'), failed == 'chatListMain' ? 3 : 1);
        expect(
          engine.count('chatListArchive'),
          failed == 'chatListArchive' ? 3 : 1,
        );
        expect(engine.count('openChat'), 0);
        expect(engine.count('viewMessages'), 0);
      },
    );
  }

  testWidgets(
    'Telegram panel retry cannot consume a new account retry or finish on it',
    (tester) async {
      final first = _Engine()..failure = 'getMe';
      final second = _Engine()..failure = 'getMe';
      final owner = _Owner(first, second: second);
      await _show(tester, owner);
      final priorClient = owner.telegram.client!;
      final stale = retryAction(tester);
      final held = first.hold('getMe');
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(first.count('getMe'), 2);
      expect(owner.telegram.ownsClient(priorClient), isTrue);
      await tester.tap(find.byKey(const ValueKey('telegram-account-2')));
      await tester.pump();
      expect(owner.telegram.ownsClient(priorClient), isFalse);
      // Broadcast stream cancellation resumes on the root microtask queue.
      await tester.runAsync(() => Future<void>.microtask(() {}));
      await tester.pumpAndSettle();
      expect(first.closed, isTrue);
      expect(owner.telegram.client!.engine, same(second));
      expect(retry, findsOneWidget);
      stale();
      held.complete(user('Prior account'));
      await tester.pumpAndSettle();
      expect(second.count('getMe'), 1);
      expect(first.count('chatListMain'), 0);
      expect(signedIn, findsNothing);
      expect(find.textContaining('Prior account'), findsNothing);
      second.failure = null;
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(signedIn, findsOneWidget);
      expect(find.textContaining('Me Self'), findsOneWidget);
      expect(second.count('getMe'), 2);
    },
  );

  for (final changed in ['profile', 'slot', 'database']) {
    testWidgets(
      'Telegram panel retry hides late identity during $changed retirement',
      (tester) async {
        final engine = _Engine()..failure = 'getMe';
        final owner = _Owner(engine);
        await _show(tester, owner);
        final client = owner.telegram.client!;
        final next = engine.hold('getMe');
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(engine.count('getMe'), 2);
        switch (changed) {
          case 'profile':
            owner.profile = Object();
          case 'slot':
            // Reuse the same database value to prove the selected slot matters.
            owner.account = {
              'enabled': true,
              'selectedSession': '2' * 32,
              'localSessions': [
                {'id': '2' * 32, 'number': 2, 'dbKey': 'primary'},
              ],
            };
          case 'database':
            owner.account = {...owner.account, 'dbKey': 'other'};
        }
        expect(owner.telegram.ownsClient(client), isFalse);
        engine.failure = 'chatListArchive';
        next.complete(user('Old session'));
        await tester.pumpAndSettle();
        expect(owner.telegram.client, same(client));
        expect(client.bridgeLogin, isNotNull);
        expect(client.retryChats, isNotNull);
        expect(signedIn, findsNothing);
        expect(find.textContaining('Old session'), findsNothing);
        expect(retry, findsNothing);
        expect(mods, findsNothing);
      },
    );
  }

  testWidgets('Telegram panel retry ignores covered and superseded controls', (
    tester,
  ) async {
    final engine = _Engine()..failure = 'getMe';
    final owner = _Owner(engine);
    await _show(tester, owner);
    final stale = retryAction(tester);
    final context = tester.element(retry);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(content: Text('Cover')),
      ),
    );
    await tester.pumpAndSettle();
    stale();
    expect(engine.count('getMe'), 1);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    engine.emit({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateReady'},
    });
    await tester.pumpAndSettle();
    expect(engine.count('getMe'), 2);
    stale();
    expect(engine.count('getMe'), 2);
    expect(retry, findsOneWidget);
    owner.profile = Object();
    retryAction(tester)();
    expect(engine.count('getMe'), 2);
  });
}
