import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_carrier.dart';
import 'package:conest/src/transport_models.dart';
import 'package:conest/src/ui/carrier_switch.dart';
import 'package:conest/src/ui/telegram_carrier_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _first = TelegramBotConfig(
  token: '100001:fixture_fixture_fixture_fixture',
  botId: 100001,
  username: 'test_fixture_bot',
);
const _second = TelegramBotConfig(
  token: '100001:changed_changed_changed_changed',
  botId: 100001,
  username: 'test_fixture_bot',
);

class _Owner extends Fake implements MessengerController {
  @override
  Object appModeOwner = Object();
  @override
  bool conestActive = true;
  @override
  TelegramBotConfig? telegramBotConfig;
  @override
  TelegramCarrierChannel? get telegramChannel => null;
  final listeners = <VoidCallback>{};
  @override
  void addListener(VoidCallback listener) => listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => listeners.remove(listener);
  void refresh() {
    for (final notify in listeners.toList()) {
      notify();
    }
  }

  void changeProfile() {
    appModeOwner = Object();
    refresh();
  }

  final attempts = <String>[];
  int removals = 0;
  Completer<void>? resume;
  Completer<void>? validation;
  @override
  bool isCarrierPaused(TransportKind kind) => false;
  @override
  Future<void> setCarrierPaused(TransportKind kind, bool paused) async {
    await resume?.future;
  }

  @override
  Future<String> enableTelegramCarrier(String token) async {
    attempts.add(token);
    await validation?.future;
    return _first.username;
  }

  @override
  Future<void> disableTelegramCarrier() async => removals++;
}

Future<void> _show(WidgetTester tester, _Owner owner) => tester.pumpWidget(
  MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: SingleChildScrollView(
        child: TelegramCarrierPanel(controller: owner),
      ),
    ),
  ),
);

void main() {
  const toggle = ValueKey('telegram-carrier-switch');
  final field = find.byKey(const ValueKey('telegram-token-field'));
  final edit = find.byKey(const ValueKey('telegram-change-bot'));
  String text(WidgetTester tester) =>
      tester.widget<TextField>(field).controller!.text;
  testWidgets('M30 replacing a controller retires the token and its controls', (
    tester,
  ) async {
    final old = _Owner();
    final next = _Owner();
    await _show(tester, old);
    await tester.enterText(field, _first.token);
    final prior = tester.widget<CarrierSwitch>(find.byType(CarrierSwitch));
    await _show(tester, next);
    expect(text(tester), isEmpty);
    expect(old.listeners, isEmpty);
    expect(next.listeners, hasLength(1));
    await tester.enterText(field, _second.token);
    await prior.run(prior.onSetUp);
    expect(next.attempts, isEmpty);
    expect(text(tester), _second.token);
    await tester.pumpWidget(const SizedBox());
    expect(next.listeners, isEmpty);
  });

  testWidgets('M30 a pending resume cannot submit in another profile', (
    tester,
  ) async {
    final owner = _Owner();
    final release = owner.resume = Completer<void>();
    await _show(tester, owner);
    await tester.enterText(field, _first.token);
    await tester.tap(find.byKey(toggle));
    await tester.pump();
    owner.changeProfile();
    await tester.pump();
    expect(text(tester), isEmpty);
    await tester.enterText(field, _second.token);
    release.complete();
    await tester.pumpAndSettle();
    expect(owner.attempts, isEmpty);
    expect(text(tester), _second.token);
    await tester.tap(find.byKey(toggle));
    await tester.pumpAndSettle();
    expect(owner.attempts, [_second.token]);
    expect(text(tester), isEmpty);
  });

  testWidgets(
    'M30 a late token check cannot clear new input or show its error',
    (tester) async {
      final owner = _Owner();
      final release = owner.validation = Completer<void>();
      await _show(tester, owner);
      await tester.enterText(field, _first.token);
      await tester.tap(find.byKey(toggle));
      await tester.pump();
      expect(owner.attempts, [_first.token]);
      owner.changeProfile();
      await tester.pump();
      expect(tester.widget<TextField>(field).enabled, isTrue);
      await tester.enterText(field, _second.token);
      release.completeError(StateError('retired bot feedback'));
      await tester.pumpAndSettle();
      expect(find.text('retired bot feedback'), findsNothing);
      expect(text(tester), _second.token);
    },
  );

  testWidgets('M30 an old removal dialog cannot forget a rotated token', (
    tester,
  ) async {
    final owner = _Owner()..telegramBotConfig = _first;
    await _show(tester, owner);
    Future<void> confirm({bool replace = false}) async {
      await tester.tap(find.byKey(ValueKey('$toggle-remove')));
      await tester.pumpAndSettle();
      if (replace) {
        owner.telegramBotConfig = _second;
        owner.refresh();
        await tester.pump();
      }
      await tester.tap(find.byKey(ValueKey('$toggle-remove-confirm')));
      await tester.pumpAndSettle();
    }

    await confirm(replace: true);
    expect(owner.removals, 0);
    await confirm();
    expect(owner.removals, 1);
  });

  testWidgets('M30 cancelling a bot edit forgets its unsaved token', (
    tester,
  ) async {
    final owner = _Owner()..telegramBotConfig = _first;
    await _show(tester, owner);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(field, _second.token);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(text(tester), isEmpty);
    expect(owner.attempts, isEmpty);
  });
}
