import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/relay_client.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/ui/app_mode_selector.dart';
import 'package:conest/src/ui/client_only_home.dart';
import 'package:conest/src/ui/discord_carrier_panel.dart';
import 'package:conest/src/ui/discord_client_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _legacyAccount = {
  'enabled': true,
  'accepted': true,
  'token': 'dormant-offline-fixture',
};

class _Vault extends VaultStore {
  _Vault(Directory dir)
    : super(
        vaultFileProvider: () async => File('${dir.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/key'),
        ),
      );
  VaultSnapshot stored = VaultSnapshot.empty().copyWith(
    appMode: AppMode.discordOnly,
    carrierAccounts: {
      'discordClient': _legacyAccount,
      'discord': {'enabled': false, 'label': 'preserve bot settings'},
    },
  );

  @override
  Future<VaultSnapshot> load() async => stored;

  @override
  Future<void> save(VaultSnapshot snapshot) async => stored = snapshot;

  bool failRemoval = false;
  int attempts = 0;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    attempts++;
    if (failRemoval || !current()) throw StateError('Save unavailable');
    await save(snapshot);
  }
}

class _NoRelay extends Fake implements RelayClient {}

void main() {
  testWidgets(
    'M31 dormant Discord mode retains settings and bot setup without personal sign-in',
    (tester) async {
      late _Vault vault;
      late MessengerController controller;
      var networkCalls = 0;
      // Construct the vault and controller on the same event loop that
      // opens them. Their asynchronous storage queues start at creation.
      await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('conest-discord-');
        vault = _Vault(dir);
        addTearDown(() async {
          await vault.closeGroupHistory();
          await dir.delete(recursive: true);
        });
        controller = MessengerController(
          vaultStore: vault,
          relayClient: _NoRelay(),
          discordNetwork: DiscordNetwork(
            api: (_, _) {
              networkCalls++;
              throw StateError('Unexpected Discord request.');
            },
          ),
          dataRoot: () async => dir,
          enableLongPoll: false,
          enablePairingBeacon: false,
          loadNativeMatrixClient: false,
          tdEngineFactory: () => null,
        );
        addTearDown(controller.dispose);
        await controller.initialize(requireUnlock: true);
      });

      Widget host(Widget home) => MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      );
      Finder keyed(String key) => find.byKey(ValueKey(key));
      expect(controller.appMode, AppMode.discordOnly);
      expect(controller.conestActive, isFalse);
      expect(controller.discord.client, isNull);
      final bot = vault.stored.carrierAccounts['discord'];
      await tester.pumpWidget(
        host(clientOnlyHome(controller, ConestPalette())!),
      );
      await tester.pumpAndSettle();
      expect(keyed('app-mode-discordOnly'), findsNothing);
      expect(keyed('discord-token-field'), findsNothing);
      expect(keyed('discord-enable'), findsNothing);
      expect(keyed('app-mode-conest'), findsOneWidget);
      final remove = keyed('discord-remove');
      expect(remove, findsOneWidget);
      final stale = tester.widget<OutlinedButton>(remove).onPressed!;
      await tester.tap(keyed('app-mode-conest'));
      await tester.pumpAndSettle();
      expect(controller.conestActive, isTrue);
      expect(vault.stored.appMode, AppMode.conest);
      expect(vault.stored.carrierAccounts['discordClient'], _legacyAccount);

      await tester.pumpWidget(
        host(
          Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  ClientOnlyChoices(controller: controller),
                  AppModeSelector(controller: controller),
                  DiscordClientPanel(controller: controller),
                  DiscordCarrierPanel(controller: controller),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(keyed('onboarding-discord-only'), findsNothing);
      expect(keyed('onboarding-xmpp-only'), findsOneWidget);
      expect(keyed('app-mode-discordOnly'), findsNothing);
      expect(keyed('discord-enable'), findsNothing);
      expect(keyed('discord-carrier-switch'), findsOneWidget);
      expect(keyed('discord-channel-field'), findsOneWidget);
      // Both panels used the same field key. Only the empty bot form remains.
      final botField = tester.widget<TextField>(keyed('discord-token-field'));
      expect(botField.obscureText, isTrue);
      expect(botField.controller!.text, isEmpty);
      expect(find.text('dormant-offline-fixture'), findsNothing);
      expect(networkCalls, 0);
      final previous = tester.widget<OutlinedButton>(remove).onPressed!;
      await tester.runAsync(() => controller.initialize(requireUnlock: true));
      await tester.pumpAndSettle();
      stale();
      previous();
      await tester.pumpAndSettle();
      expect(vault.attempts, 0);
      expect(vault.stored.carrierAccounts['discordClient'], _legacyAccount);

      vault.failRemoval = true;
      await tester.ensureVisible(remove);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(vault.attempts, 1);
      expect(vault.stored.carrierAccounts['discordClient'], _legacyAccount);
      expect(remove, findsOneWidget);
      expect(find.text('dormant-offline-fixture'), findsNothing);

      vault.failRemoval = false;
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(vault.attempts, 2);
      expect(vault.stored.carrierAccounts.containsKey('discordClient'), isFalse);
      expect(vault.stored.carrierAccounts['discord'], bot);
      expect(remove, findsNothing);
      expect(keyed('discord-enable'), findsNothing);
      expect(keyed('discord-carrier-switch'), findsOneWidget);
      expect(networkCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
