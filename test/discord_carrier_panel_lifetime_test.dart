import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/discord/discord_carrier.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/transport_models.dart';
import 'package:conest/src/ui/carrier_switch.dart';
import 'package:conest/src/ui/discord_carrier_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Controller extends Fake implements MessengerController {
  @override
  Object? appModeOwner = Object();
  @override
  bool conestActive = true;
  @override
  DiscordBotConfig? discordBotConfig;
  @override
  DiscordCarrierChannel? get discordChannel => null;

  final listeners = <VoidCallback>{};
  final attempts = <(String, String)>[];
  int removals = 0;
  Completer<void>? heldPause;
  Completer<void>? heldSetup;

  @override
  void addListener(VoidCallback listener) => listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => listeners.remove(listener);

  void notify() {
    for (final listener in listeners.toList()) {
      listener();
    }
  }

  @override
  bool isCarrierPaused(TransportKind kind) => false;

  @override
  Future<void> setCarrierPaused(TransportKind kind, bool paused) async {
    await heldPause?.future;
  }

  @override
  Future<String> enableDiscordCarrier(String token, String channelId) async {
    attempts.add((token, channelId));
    await heldSetup?.future;
    return 'bot|channel';
  }

  @override
  Future<void> disableDiscordCarrier() async {
    removals++;
  }
}

DiscordBotConfig _bot(String channelId) => DiscordBotConfig(
  token: 'test',
  botId: '123456789012345678',
  username: 'test-bot',
  channelId: channelId,
);

Future<void> _show(WidgetTester tester, _Controller client) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: DiscordCarrierPanel(controller: client),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  Finder field(String name) => find.byKey(ValueKey('discord-$name-field'));
  Finder key(String name) => find.byKey(ValueKey('discord-$name'));
  String value(WidgetTester tester, String name) =>
      tester.widget<TextField>(field(name)).controller!.text;

  Future<void> fill(WidgetTester tester) async {
    await tester.enterText(field('token'), 'test credential');
    await tester.enterText(field('channel'), '123456789012345678');
    await tester.pump();
  }

  for (final change in ['profile', 'controller', 'mode']) {
    testWidgets('Discord discards both bot fields after $change changes', (
      tester,
    ) async {
      final original = _Controller();
      await _show(tester, original);
      await fill(tester);
      final previous = tester.widget<CarrierSwitch>(find.byType(CarrierSwitch));
      switch (change) {
        case 'profile':
          original.appModeOwner = Object();
          original.notify();
        case 'controller':
          await _show(tester, _Controller());
          expect(original.listeners, isEmpty);
        case 'mode':
          original.conestActive = false;
          original.notify();
          original.conestActive = true;
          original.notify();
      }
      await tester.pumpAndSettle();
      expect(value(tester, 'token'), isEmpty);
      expect(value(tester, 'channel'), isEmpty);
      await previous.run(previous.onSetUp);
      expect(original.attempts, isEmpty);
    });
  }

  testWidgets('a switched channel retires a pending Discord removal', (
    tester,
  ) async {
    final client = _Controller()..discordBotConfig = _bot('100000000000000001');
    await _show(tester, client);
    const toggle = ValueKey('discord-carrier-switch');
    await tester.tap(find.byKey(ValueKey('$toggle-remove')));
    await tester.pumpAndSettle();
    client.discordBotConfig = _bot('100000000000000002');
    client.notify();
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('$toggle-remove-confirm')));
    await tester.pumpAndSettle();
    expect(client.removals, 0);
    await tester.tap(find.byKey(ValueKey('$toggle-remove')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('$toggle-remove-confirm')));
    await tester.pumpAndSettle();
    expect(client.removals, 1);
  });

  testWidgets('a late Discord unpause cannot submit another profile’s draft', (
    tester,
  ) async {
    final client = _Controller();
    final pending = client.heldPause = Completer<void>();
    await _show(tester, client);
    await fill(tester);
    await tester.tap(key('carrier-switch'));
    await tester.pump();
    client.appModeOwner = Object();
    client.notify();
    await tester.pumpAndSettle();
    await fill(tester);
    pending.complete();
    await tester.pumpAndSettle();
    expect(client.attempts, isEmpty);
    expect(value(tester, 'token'), 'test credential');
    await tester.tap(key('carrier-switch'));
    await tester.pumpAndSettle();
    expect(client.attempts, [('test credential', '123456789012345678')]);
    expect(value(tester, 'token'), isEmpty);
    expect(value(tester, 'channel'), isEmpty);
  });

  testWidgets('a cancelled Discord edit drops both fields and the old save', (
    tester,
  ) async {
    final client = _Controller()..discordBotConfig = _bot('100000000000000001');
    await _show(tester, client);
    await tester.tap(key('change-bot'));
    await tester.pumpAndSettle();
    await fill(tester);
    final stale = tester.widget<FilledButton>(key('save-bot')).onPressed!;
    await tester.tap(key('cancel-bot'));
    await tester.pumpAndSettle();
    await tester.tap(key('change-bot'));
    await tester.pumpAndSettle();
    expect(value(tester, 'token'), isEmpty);
    expect(value(tester, 'channel'), isEmpty);
    await fill(tester);
    stale();
    await tester.pumpAndSettle();
    expect(client.attempts, isEmpty);
  });

  testWidgets('a retired Discord completion cannot clear a new bot draft', (
    tester,
  ) async {
    final client = _Controller();
    final pending = client.heldSetup = Completer<void>();
    await _show(tester, client);
    await fill(tester);
    await tester.tap(key('carrier-switch'));
    await tester.pump();
    expect(client.attempts, hasLength(1));
    client.appModeOwner = Object();
    client.notify();
    await tester.pumpAndSettle();
    await fill(tester);
    pending.complete();
    await tester.pumpAndSettle();
    expect(value(tester, 'token'), 'test credential');
    expect(value(tester, 'channel'), '123456789012345678');
  });
}
