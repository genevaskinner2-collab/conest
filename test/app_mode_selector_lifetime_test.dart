import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/app_mode_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Telegram extends Fake implements TelegramService {
  @override
  bool supported = true;
  @override
  Null get client => null;
}

class _Discord extends Fake implements DiscordService {
  @override
  bool get standaloneSupported => supported;
  @override
  Object? get standaloneIncarnation => client;
  @override
  bool supported = false;
  @override
  Null get client => null;
}

class _Matrix extends Fake implements MatrixClientService {
  @override
  Object? sessionIncarnation = Object();
}

class _Controller extends Fake implements MessengerController {
  @override
  Object? appModeOwner = Object();
  @override
  bool hasIdentity = true;
  @override
  AppMode appMode = AppMode.conest;
  @override
  final _Telegram telegram = _Telegram();
  @override
  final _Discord discord = _Discord();
  @override
  _Matrix? matrixClient;
  @override
  bool get matrixAvailable => matrixClient != null;
  @override
  Null get xmppChatClient => null;

  final _listeners = <VoidCallback>{};
  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);
  void changed() {
    for (final notify in _listeners.toList()) {
      notify();
    }
  }

  final writes = <AppMode>[];
  Completer<void>? gate;

  @override
  Future<void> setAppMode(AppMode mode) async {
    writes.add(mode);
    if (gate != null) await gate!.future;
    appMode = mode;
    changed();
  }
}

Future<void> _show(WidgetTester tester, _Controller controller) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: AppModeSelector(controller: controller)),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _mode(AppMode mode) => find.byKey(ValueKey('app-mode-${mode.name}'));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

VoidCallback _confirm(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byType(FilledButton)).onPressed!;

void main() {
  final conest = _mode(AppMode.conest);
  final xmpp = _mode(AppMode.xmppOnly);
  final telegram = _mode(AppMode.telegramOnly);
  final discord = _mode(AppMode.discordOnly);
  final matrix = _mode(AppMode.matrixOnly);
  final both = _mode(AppMode.both);
  final prompt = find.byType(AlertDialog);

  testWidgets('App mode lifetime supports standalone choices without Matrix', (
    tester,
  ) async {
    final controller = _Controller();
    await _show(tester, controller);
    expect(matrix, findsNothing);
    expect(both, findsNothing);
    expect(discord, findsNothing);
    expect(telegram, findsOneWidget);
    expect(xmpp, findsOneWidget);

    final choose = tester.widget<ChoiceChip>(xmpp).onSelected!;
    choose(true);
    choose(true);
    await tester.pumpAndSettle();
    expect(prompt, findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(prompt, findsNothing);
    expect(controller.writes, isEmpty);

    await _tap(tester, telegram);
    await _tap(tester, find.text('Switch'));
    expect(controller.writes, [AppMode.telegramOnly]);
    expect(tester.widget<ChoiceChip>(telegram).selected, isTrue);
    await _tap(tester, conest);
    expect(controller.writes.last, AppMode.conest);
    expect(prompt, findsNothing);
  });

  testWidgets(
    'App mode lifetime offers only supported modes and a way back to Conest',
    (tester) async {
      final controller = _Controller()..hasIdentity = false;
      controller.discord.supported = true;
      await _show(tester, controller);
      await _tap(tester, discord);
      expect(prompt, findsNothing);
      expect(controller.writes, [AppMode.discordOnly]);

      controller.discord.supported = false;
      controller.telegram.supported = false;
      controller.changed();
      await tester.pumpAndSettle();
      expect(discord, findsNothing);
      expect(telegram, findsNothing);
      await _tap(tester, conest);
      await _tap(tester, xmpp);
      expect(controller.writes, [
        AppMode.discordOnly,
        AppMode.conest,
        AppMode.xmppOnly,
      ]);
    },
  );

  testWidgets(
    'App mode lifetime retires same-controller profile actions and prompts',
    (tester) async {
      final controller = _Controller();
      await _show(tester, controller);
      final oldTap = tester.widget<ChoiceChip>(xmpp).onSelected!;
      await _tap(tester, telegram);
      final oldConfirm = _confirm(tester);

      controller.appModeOwner = null;
      controller.changed();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(tester.widget<ChoiceChip>(xmpp).onSelected, isNull);
      controller.appModeOwner = Object();
      controller.changed();
      await tester.pumpAndSettle();
      oldTap(true);
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);

      await _tap(tester, xmpp);
      oldConfirm();
      await tester.pumpAndSettle();
      expect(prompt, findsOneWidget);
      expect(controller.writes, isEmpty);
      await _tap(tester, find.text('Switch'));
      expect(controller.writes, [AppMode.xmppOnly]);
    },
  );

  testWidgets(
    'App mode lifetime rechecks the profile after a positive result',
    (tester) async {
      final controller = _Controller();
      await _show(tester, controller);
      await _tap(tester, xmpp);
      _confirm(tester)();
      // Replace the profile before the await continuation, without a rebuild.
      controller.appModeOwner = Object();
      await tester.pumpAndSettle();
      expect(controller.writes, isEmpty);
      expect(prompt, findsNothing);
      await _tap(tester, xmpp);
      await _tap(tester, find.text('Switch'));
      expect(controller.writes, [AppMode.xmppOnly]);
    },
  );

  testWidgets('App mode lifetime tracks only source and target logins', (
    tester,
  ) async {
    final client = _Matrix();
    final controller = _Controller()..matrixClient = client;
    await _show(tester, controller);
    await _tap(tester, matrix);
    final oldConfirm = _confirm(tester);
    client.sessionIncarnation = Object();
    controller.changed();
    await tester.pumpAndSettle();
    expect(prompt, findsNothing);
    oldConfirm();
    expect(controller.writes, isEmpty);

    await _tap(tester, xmpp);
    client.sessionIncarnation = Object();
    controller.changed();
    await tester.pumpAndSettle();
    expect(prompt, findsOneWidget);
    await _tap(tester, find.text('Switch'));
    expect(controller.writes, [AppMode.xmppOnly]);

    await _tap(tester, both);
    expect(controller.writes.last, AppMode.both);
    await _tap(tester, xmpp);
    client.sessionIncarnation = null;
    controller.changed();
    await tester.pumpAndSettle();
    expect(prompt, findsNothing);
    expect(controller.writes, [AppMode.xmppOnly, AppMode.both]);
  });

  testWidgets(
    'App mode lifetime abandons a changed mode or unavailable choice',
    (tester) async {
      final controller = _Controller();
      await _show(tester, controller);
      await _tap(tester, telegram);
      controller.appMode = AppMode.xmppOnly;
      controller.changed();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(tester.widget<ChoiceChip>(xmpp).selected, isTrue);
      await _tap(tester, telegram);
      controller.telegram.supported = false;
      controller.changed();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(telegram, findsNothing);
      expect(controller.writes, isEmpty);
    },
  );

  testWidgets(
    'App mode lifetime replaces only its own dialog below another route',
    (tester) async {
      final first = _Controller();
      final second = _Controller();
      await _show(tester, first);
      final navigator = Navigator.of(tester.element(xmpp));
      await _tap(tester, xmpp);
      final stale = _confirm(tester);
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Independent page')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(find.text('Independent page'), findsOneWidget);
      await _show(tester, second);
      expect(find.text('Independent page'), findsOneWidget);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(first.writes, isEmpty);
      expect(second.writes, isEmpty);
      await _tap(tester, xmpp);
      await _tap(tester, find.text('Switch'));
      expect(second.writes, [AppMode.xmppOnly]);
    },
  );

  testWidgets(
    'App mode lifetime refuses a result after independent navigation',
    (tester) async {
      final controller = _Controller();
      await _show(tester, controller);
      final navigator = Navigator.of(tester.element(xmpp));
      final stale = tester.widget<ChoiceChip>(telegram).onSelected!;
      await _tap(tester, xmpp);
      _confirm(tester)();
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Independent page')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      stale(true);
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(find.text('Independent page'), findsOneWidget);
      expect(controller.writes, isEmpty);
    },
  );

  testWidgets('App mode lifetime permits a retry after a refused switch', (
    tester,
  ) async {
    final controller = _Controller();
    final gate = controller.gate = Completer<void>();
    await _show(tester, controller);
    await _tap(tester, xmpp);
    await _tap(tester, find.text('Switch'));
    expect(tester.widget<ChoiceChip>(xmpp).onSelected, isNull);
    gate.completeError(StateError('Call active'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Call active'), findsOneWidget);
    expect(tester.widget<ChoiceChip>(conest).selected, isTrue);
    controller.gate = null;
    await _tap(tester, xmpp);
    await _tap(tester, find.text('Switch'));
    expect(controller.writes, [AppMode.xmppOnly, AppMode.xmppOnly]);
    expect(tester.widget<ChoiceChip>(xmpp).selected, isTrue);
  });

  testWidgets(
    'App mode lifetime ignores stale errors and keeps a newer choice active',
    (tester) async {
      final controller = _Controller();
      final gate = controller.gate = Completer<void>();
      await _show(tester, controller);
      await _tap(tester, xmpp);
      await _tap(tester, find.text('Switch'));
      expect(controller.writes, [AppMode.xmppOnly]);

      controller.gate = null;
      controller.appModeOwner = Object();
      controller.changed();
      await tester.pumpAndSettle();
      await _tap(tester, telegram);
      gate.completeError(StateError('Old profile'));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(prompt, findsOneWidget);
      await _tap(tester, find.text('Switch'));
      expect(controller.writes, [AppMode.xmppOnly, AppMode.telegramOnly]);
    },
  );
}
