part of 'messenger_controller_test.dart';

class _OfflineSetupController extends Fake implements MessengerController {
  @override
  final Object nostrSettingsOwner = Object();
  @override
  IdentityRecord? get identity => null;
  final listeners = <VoidCallback>{};
  @override
  void addListener(VoidCallback listener) => listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => listeners.remove(listener);
  bool failSave = false;
  UserMode? chosen;
  @override
  Future<void> setUserMode(UserMode mode) async {
    if (failSave) throw StateError('internal save details');
    chosen = mode;
  }
}

class _OfflineInviteController extends _OfflineSetupController {
  @override
  bool get supportsScanner => false;

  @override
  void activatePairingSession() {}

  @override
  Future<ContactAdditionResult> addContactFromInvite({
    required String alias, required String payload, required String codephrase,
  }) async {
    if (payload.isNotEmpty) throw const FormatException('Unexpected token');
    throw ArgumentError('No contact advertising that codephrase was found. Scanned routes.');
  }
}

void registerMessengerControllerShard11() {
  group('User modes', () {
    testWidgets('automatic results keep open chats available without setup', (tester) async {
      final controller = _OfflineSetupController();
      final theme = app.ConestThemeController.memory();
      final palette = theme.resolve(platformBrightness: Brightness.light);
      await tester.pumpWidget(MaterialApp(theme: palette.themeData(courier: true),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UserModeScreen(controller: controller)));
      await tester.tap(find.byKey(const ValueKey('setup-automatic')));
      await tester.pump();
      expect(find.byKey(const ValueKey('setup-open-chats')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('setup-open-chats')));
      await tester.pump();
      expect(controller.chosen, UserMode.normal);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(controller.listeners, isEmpty);
      theme.dispose();
    });

    testWidgets('a failed setup save keeps the choices and permits retry', (tester) async {
      final controller = _OfflineSetupController()..failSave = true;
      await tester.pumpWidget(MaterialApp(
        theme: app.ConestPalette().themeData(courier: true),
        home: UserModeScreen(controller: controller),
      ));
      await tester.tap(find.byKey(const ValueKey('setup-automatic')));
      await tester.pumpAndSettle();
      final open = find.byKey(const ValueKey('setup-open-chats'));
      await tester.tap(open);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(controller.chosen, isNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('internal save details'), findsNothing);
      controller.failSave = false;
      await tester.tap(open);
      await tester.pump();
      expect(controller.chosen, UserMode.normal);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(controller.listeners, isEmpty);
    });

    for (final config in [(320.0, const Locale('en')), (360.0, const Locale('ar')), (1000.0, const Locale('en'))]) {
      testWidgets('Courier setup remains usable with large text ${config.$1} ${config.$2}', (tester) async {
        tester.view.physicalSize = Size(config.$1, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final theme = app.ConestThemeController.memory();
        final palette = theme.resolve(platformBrightness: Brightness.light);
        final relay = _FakeRelayClient();
        late MessengerController before, after;
        await tester.runAsync(() async {
          before = await _createController(relayClient: relay, displayName: 'Owner', createIdentity: false);
          after = await _createController(relayClient: relay, displayName: 'Owner');
        });
        Widget appWith(Widget child) => MaterialApp(
          locale: config.$2, theme: palette.themeData(courier: true),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.8)), child: child!),
          home: child,
        );
        await tester.pumpWidget(appWith(app.OnboardingScreen(controller: before, palette: palette)));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('setup-name')));
        tester.view.viewInsets = const FakeViewPadding(bottom: 280);
        await tester.pump();
        await tester.ensureVisible(find.byKey(const ValueKey('setup-name-continue')));
        await tester.pump();
        expect(tester.takeException(), isNull);
        tester.view.resetViewInsets();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpWidget(appWith(UserModeScreen(controller: after)));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(find.byKey(const ValueKey('setup-skip')), 150);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('setup-skip')), findsOneWidget);
        expect(tester.widget<OutlinedButton>(find.byKey(const ValueKey('setup-skip'))).onPressed, isNotNull);
        await tester.scrollUntilVisible(find.byKey(const ValueKey('setup-automatic')), -150);
        await tester.pumpAndSettle();
        expect(tester.widget<ListTile>(find.byKey(const ValueKey('setup-automatic'))).onTap, isNotNull);
        await tester.scrollUntilVisible(find.byKey(const ValueKey('setup-guided')), 150);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('setup-guided')));
        await tester.pump();
        await tester.scrollUntilVisible(find.byKey(const ValueKey('setup-yes')), 150);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('setup-no')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(find.byType(BackButton), -150);
        await tester.pumpAndSettle();
        await tester.tap(find.byType(BackButton));
        await tester.pump();
        await tester.scrollUntilVisible(find.byKey(const ValueKey('setup-manual')), 150);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('setup-manual')));
        await tester.pump();
        expect(find.byKey(const ValueKey('setup-manual-lan')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(() async { before.dispose(); after.dispose(); theme.dispose(); });
      });
    }

    test('a new identity chooses a mode; older vaults stay advanced', () async {
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
      );
      addTearDown(alice.dispose);
      expect(alice.needsUserModeChoice, isTrue);
      await alice.setUserMode(UserMode.minimal);
      expect(alice.needsUserModeChoice, isFalse);
      expect(alice.userMode, UserMode.minimal);
      expect((await vault.load()).userMode, UserMode.minimal);

      // A vault from before modes: advanced, nothing to choose.
      final old = VaultSnapshot.fromJson(
        (await vault.load()).toJson()
          ..remove('userMode')
          ..remove('userModeChosen'),
      );
      expect(old.userMode, isNull);
      expect(old.userModeChosen, isTrue);
    });

    test('the language is kept, and can follow the device again', () async {
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
      );
      addTearDown(alice.dispose);
      expect(alice.localeCode, isNull);
      await alice.setLocaleCode('fa');
      expect((await vault.load()).localeCode, 'fa');
      await alice.setLocaleCode(null);
      expect(alice.localeCode, isNull);
      expect((await vault.load()).localeCode, isNull);
    });

    Widget localized(Widget child) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

    testWidgets('setup keeps retries in route order as checks finish', (tester) async {
      final finish = Completer<SetupResult>();
      final controller = _OfflineSetupController();
      final attempts = <TransportKind>[];
      final setup = ConnectionSetup(
        current: () => true,
        attempt: (kind, {required background, required solve}) async {
          attempts.add(kind);
          if (kind == TransportKind.lan) return finish.future;
          return kind == TransportKind.iroh && attempts.length <= 2
              ? SetupResult.needsInput
              : SetupResult.configured;
        },
      );
      addTearDown(setup.dispose);
      setup.start(
        [TransportKind.lan, TransportKind.iroh, TransportKind.conestRelay],
        background: false,
        solve: (_) async => null,
      );
      await tester.pumpWidget(localized(Scaffold(
        body: SetupReport(controller: controller, setup: setup),
      )));
      await tester.pump();
      final row = find.byKey(const ValueKey('setup-result-iroh'));
      final lan = find.byKey(const ValueKey('setup-result-lan'));
      expect(tester.getCenter(row).dy, greaterThan(tester.getCenter(lan).dy));
      expect(tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator)).value, 2 / 3);
      await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.refresh)));
      await tester.pump();
      expect(attempts, [...automaticRoutes.take(3), TransportKind.iroh]);
      expect(find.descendant(of: row, matching: find.byIcon(Icons.check_circle)), findsOneWidget);
      finish.complete(SetupResult.configured);
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(tester.getCenter(row).dy, greaterThan(tester.getCenter(lan).dy));
    });

    testWidgets('setup report follows adding and removing a relay', (
      tester,
    ) async {
      final owner = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        internetRelayHost: null,
      )))!;
      addTearDown(owner.dispose);
      final setup = ConnectionSetup.forProfile(owner);
      setup.start(
        [TransportKind.conestRelay],
        background: false,
        solve: (_) async => null,
      );
      Widget report() => localized(Scaffold(
        body: SetupReport(controller: owner, setup: setup),
      ));
      await tester.pumpWidget(report());
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('setup-result-conestRelay'));
      final retry = find.descendant(of: row, matching: find.byIcon(Icons.refresh));
      expect(retry, findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'tcp://relay.test');
      await tester.runAsync(() async {
        await tester.tap(find.byType(FilledButton));
        await _waitForIroh(() => owner.configuredRelays.isNotEmpty);
      });
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(retry, findsNothing);
      expect(setup.states[TransportKind.conestRelay], SetupResult.configured);
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      await tester.runAsync(() => owner.removeRelay(owner.configuredRelays.single));
      await tester.pumpWidget(report());
      await tester.pumpAndSettle();
      expect(setup.states[TransportKind.conestRelay], SetupResult.needsInput);
      expect(retry, findsOneWidget);
    });

    test('background setup never repeats a denied Bluetooth prompt', () async {
      var requests = 0;
      final owner = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        bitchatConnector: () async {
          requests++;
          throw StateError('Bluetooth access was not allowed.');
        },
      );
      addTearDown(owner.dispose);
      final setup = ConnectionSetup.forProfile(owner);
      for (final background in [false, true]) {
        setup.start(
          [TransportKind.bitchat],
          background: background,
          solve: (_) async => null,
        );
        await _waitForIroh(() => !setup.busy);
        expect(setup.states[TransportKind.bitchat], SetupResult.needsInput);
        expect(requests, 1);
      }
    });

    testWidgets('setup after restart reads saved routes without registration', (
      tester,
    ) async {
      final server = FakeXmppServer();
      var requests = 0;
      late Completer<void> permission;
      final owner = (await tester.runAsync(() async {
        final vault = _MemoryVaultStore();
        permission = Completer<void>();
        final area = FakeBleNeighbourhood();
        Future<MessengerController> open(bool create) => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          vaultStore: vault,
          createIdentity: create,
          bitchatConnector: () async {
            if (++requests == 1) {
              await permission.future;
              throw StateError('Bluetooth access was not allowed.');
            }
            return area.node('owner');
          },
          xmppNetwork: XmppNetwork(
            connector: server.connect,
            webSocketConnector: server.connectWebSocket,
            webSocketLookup: null,
            serverList: () async => const [XmppServerEntry('xmpp.test')],
          ),
        );
        final original = await open(true);
        await original.enableXmppCarrier(servers: ['xmpp.test']);
        await original.setCarrierPaused(TransportKind.nostr, true);
        await original.setUserMode(UserMode.normal);
        original.dispose();
        await vault.closeGroupHistory();
        return open(false);
      }))!;
      addTearDown(owner.dispose);
      expect(ConnectionSetup.existing(owner), isNull);
      Widget settingsPage() => localized(
        Scaffold(
          body: SetupBanner(
            controller: owner,
            inSettings: true,
            showSaved: true,
          ),
        ),
      );
      await tester.pumpWidget(settingsPage());
      final settings = find.byKey(const ValueKey('settings-setup-results'));
      await tester.tap(settings);
      await tester.pumpAndSettle();
      Finder row(String name) => find.byKey(ValueKey('setup-result-$name'));
      Finder retry(String name) =>
          find.descendant(of: row(name), matching: find.byType(IconButton));
      Finder status(String name, String text) =>
          find.descendant(of: row(name), matching: find.textContaining(text));
      expect(status('nostr', 'Disabled'), findsOneWidget);
      expect(retry('nostr'), findsNothing);
      expect(status('xmpp', 'Set up'), findsOneWidget);
      expect(retry('xmpp'), findsNothing);
      expect(status('deltaChat', 'Needs your input'), findsOneWidget);
      expect(
        status('deltaChat', 'Conest can create a separate account'),
        findsOneWidget,
      );
      expect(owner.emailCarrierConfig, isNull);
      expect(requests, 0);
      expect(server.passwords, hasLength(1));
      expect(ConnectionSetup.existing(owner)!.states, isEmpty);
      final bluetooth = retry('bitchat');
      await tester.ensureVisible(bluetooth);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(bluetooth);
        await _waitForIroh(() => requests == 1);
      });
      await tester.pump();
      expect(status('bitchat', 'Setting up connections…'), findsOneWidget);
      expect(bluetooth, findsNothing);

      // A Guided choice can finish on the second worker while permission
      // is pending. Reopening Settings must keep both outcomes.
      final active = ConnectionSetup.existing(owner)!;
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pumpWidget(localized(UserModeScreen(controller: owner)));
      await tester.tap(find.byKey(const ValueKey('setup-guided')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('setup-yes')));
      await tester.pumpAndSettle();
      expect(active.states[TransportKind.lan], SetupResult.configured);
      await tester.pumpWidget(settingsPage());
      final open = tester.widget<ListTile>(settings).onTap!;
      await tester.tap(settings);
      await tester.pumpAndSettle();
      expect(ConnectionSetup.existing(owner), same(active));
      expect(status('lan', 'Set up'), findsOneWidget);
      expect(status('bitchat', 'Setting up connections…'), findsOneWidget);
      expect(requests, 1);
      await tester.runAsync(() async {
        permission.complete();
        await _waitForIroh(() => !ConnectionSetup.existing(owner)!.busy);
      });
      await tester.pumpAndSettle();
      expect(status('bitchat', 'Needs your input'), findsOneWidget);
      expect(requests, 1);
      await tester.ensureVisible(bluetooth);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(bluetooth);
        await _waitForIroh(() => !ConnectionSetup.existing(owner)!.busy);
      });
      await tester.pumpAndSettle();
      expect(requests, 2);
      expect(status('bitchat', 'Set up'), findsOneWidget);
      expect(server.passwords, hasLength(1));
      await tester.runAsync(() => owner.disableBitchatCarrier());
      await tester.pumpAndSettle();
      expect(bluetooth, findsOneWidget);
      final stale = tester.widget<IconButton>(bluetooth).onPressed!;
      await tester.runAsync(
        () => owner.setCarrierPaused(TransportKind.bitchat, true),
      );
      await tester.pumpAndSettle();
      expect(status('bitchat', 'Disabled'), findsOneWidget);
      expect(bluetooth, findsNothing);
      stale();
      await tester.pump();
      expect(requests, 2);
      expect(ConnectionSetup.existing(owner)!.busy, isFalse);
      await tester.runAsync(() async {
        await owner.resetIdentity();
        await owner.createIdentity(displayName: 'Replacement');
      });
      await tester.pumpAndSettle();
      expect(row('xmpp'), findsNothing);
      open();
      stale();
      await tester.pumpAndSettle();
      expect(ConnectionSetup.existing(owner), isNull);
      expect(requests, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('dismissed setup remains available in settings', (tester) async {
      final alice = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
      )))!;
      addTearDown(alice.dispose);
      final setup = ConnectionSetup.forProfile(alice);
      setup.start([TransportKind.lan], background: false, solve: (_) async => null);
      await tester.pumpWidget(localized(Scaffold(body: Column(children: [
        SetupBanner(controller: alice),
        SetupBanner(controller: alice, inSettings: true),
      ]))));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-banner')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('settings-setup-results')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-result-lan')), findsOneWidget);
      expect(setup.dismissed, isTrue);
    });

    testWidgets('first screen asks only for a display name', (tester) async {
      final alice = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice', createIdentity: false,
      )))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(localized(app.OnboardingScreen(
        controller: alice, palette: app.ConestPalette(),
      )));
      expect(find.byType(TextField), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('setup-name-continue')));
      await tester.pumpAndSettle();
      final name = find.byKey(const ValueKey('setup-name'));
      expect(tester.widget<TextField>(name).decoration!.errorText, 'Choose a display name');
      await tester.enterText(name, 'Alice');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(name).decoration!.errorText, isNull);
      await tester.tap(find.byKey(const ValueKey('setup-name-options')));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsAtLeastNWidgets(4));
    });

    testWidgets('guided and configurable setup keep individual route choices', (tester) async {
      final alice = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
      )))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(localized(UserModeScreen(controller: alice)));
      await tester.tap(find.byKey(const ValueKey('setup-guided')));
      await tester.pumpAndSettle();
      expect(find.text('LAN'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('setup-no')));
        // The preference changes before the async listener restart and save.
        for (var i = 0; i < 100; i++) {
          await tester.pump();
          if (find.text('Iroh').evaluate().isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Iroh'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('LAN'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('setup-manual')));
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('setup-manual-lan'));
      expect(tester.widget<Switch>(find.descendant(of: row, matching: find.byType(Switch))).value, isFalse);
      expect(find.byKey(const ValueKey('setup-manual-localSend')), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-skip')), findsOneWidget);
    });

    testWidgets('skip goes to chats and does not request Bluetooth or reenable paused routes', (tester) async {
      final alice = (await tester.runAsync(() async {
        final controller = await _createController(relayClient: _FakeRelayClient(), displayName: 'Alice');
        for (final kind in [TransportKind.nostr, TransportKind.xmpp, TransportKind.tor, TransportKind.deltaChat]) {
          await controller.setCarrierPaused(kind, true);
        }
        return controller;
      }))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(localized(UserModeScreen(controller: alice)));
      await tester.ensureVisible(find.byKey(const ValueKey('setup-skip')));
      await tester.tap(find.byKey(const ValueKey('setup-skip')));
      await tester.pumpAndSettle();
      expect(alice.needsUserModeChoice, isFalse);
      expect(alice.userMode, UserMode.normal);
      expect(alice.bitchatCarrierConfig,isNull);
      expect(alice.isCarrierPaused(TransportKind.nostr),isTrue);
      expect(alice.xmppCarrierConfig,isNull);
    });

    testWidgets('Automatic configures fake online services and retries only the chosen route', (tester) async {
      final mail = (await tester.runAsync(FakeMailServer.start))!;
      addTearDown(mail.close);
      final xmpp = FakeXmppServer();
      final nostr = FakeNostrRelays()..relay(nostrRelayCandidates.first);
      var mailAvailable = false;
      final alice = (await tester.runAsync(() async {
        final c = await _createController(
          relayClient: _FakeRelayClient(), displayName: 'Alice',
          mailConnector: (host, port, {required bool tls}) async {
            if (!mailAvailable) throw const SocketException('No test route');
            return mail.connect(host, port, tls: tls);
          },
          nostrConnector: nostr.connect,
          xmppNetwork: XmppNetwork(
            connector: xmpp.connect,
            webSocketConnector: xmpp.connectWebSocket,
            serverList: () async => const [XmppServerEntry('xmpp.test')],
            webSocketLookup: null,
          ),
        );
        await c.setCarrierPaused(TransportKind.bitchat, true);
        await c.setCarrierPaused(TransportKind.tor, true);
        return c;
      }))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(localized(UserModeScreen(controller: alice)));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('setup-automatic')));
        await _waitForIroh(() => ConnectionSetup.existing(alice)?.busy == false);
      });
      await tester.pumpAndSettle();
      final setup = ConnectionSetup.existing(alice)!;
      expect(setup.states[TransportKind.deltaChat], SetupResult.failed);
      expect(setup.states[TransportKind.xmpp], SetupResult.configured);
      expect(setup.states[TransportKind.nostr], SetupResult.configured);
      expect(setup.states[TransportKind.bitchat], SetupResult.needsInput);
      expect(alice.bitchatCarrierConfig, isNull);
      final jid = alice.xmppCarrierConfig!.jid;
      final row = find.byKey(const ValueKey('setup-result-deltaChat'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      mailAvailable = true;
      await tester.runAsync(() async {
        await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.refresh)));
        await _waitForIroh(() => !setup.busy);
      });
      await tester.pumpAndSettle();
      expect(setup.states[TransportKind.deltaChat], SetupResult.configured);
      expect(mail.passwords, hasLength(1));
      expect(alice.xmppCarrierConfig!.jid, jid);
      expect(xmpp.passwords, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('after the mode, the ways that work here are offered', (
      tester,
    ) async {
      // On this network: one Nostr relay answers, no chatmail server does.
      final nostr = FakeNostrRelays()..relay(nostrRelayCandidates[2]);
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          internetRelayHost: null,
          nostrConnector: nostr.connect,
          mailConnector: (host, port, {required bool tls}) async =>
              throw const SocketException('Connection timed out'),
        ),
      ))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(localized(UserModeScreen(controller: alice)));
      await tester.ensureVisible(find.byKey(const ValueKey('setup-modes')));
      await tester.tap(find.byKey(const ValueKey('setup-modes')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('user-mode-advanced')));
      await tester.pump();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('user-mode-continue')),
        200,
      );
      await tester.tap(find.byKey(const ValueKey('user-mode-continue')));
      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          await tester.pump();
          if (find
              .byKey(const ValueKey('transports-count'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      // Nostr answers: offered ticked. Email is blocked here: not offered.
      final nostrRow = tester.widget<CheckboxListTile>(
        find.byKey(const ValueKey('transport-nostr')),
      );
      expect(nostrRow.value, isTrue);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('transport-deltaChat')),
          matching: find.text('Blocked here'),
        ),
        findsOneWidget,
      );
      expect(find.text('1 set up: 3 recommended'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('transports-start')),
      );
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('transports-start')));
        await _waitForIroh(() => alice.nostrCarrierConfig != null);
      });
      await tester.pump();
      expect(alice.userMode, UserMode.advanced);
      expect(alice.nostrCarrierConfig?.relays, [nostrRelayCandidates[2]]);
    });

    testWidgets('finishing with no way over the internet asks first', (
      tester,
    ) async {
      final nostr = FakeNostrRelays(); // every relay refuses
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          internetRelayHost: null,
          nostrConnector: nostr.connect,
          mailConnector: (host, port, {required bool tls}) async =>
              throw const SocketException('Connection timed out'),
        ),
      ))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(
        localized(
          Scaffold(
            body: SingleChildScrollView(
              child: TransportsStep(
                controller: alice,
                onBack: () {},
                onDone: () => alice.setUserMode(UserMode.normal),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          await tester.pump();
          if (find
              .byKey(const ValueKey('transports-count'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      expect(
        find.text('None set up yet: 1 needed, 3 recommended'),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('transports-start')),
      );
      await tester.tap(find.byKey(const ValueKey('transports-start')));
      await tester.pumpAndSettle();
      expect(find.text('Only nearby devices could reach you'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('transports-skip-confirm')));
      await tester.pump();
      await tester.runAsync(
        () => _waitForIroh(() => alice.userMode == UserMode.normal),
      );
      expect(alice.userMode, UserMode.normal);
    });

    testWidgets('the transports step links to the guide on routes', (
      tester,
    ) async {
      final bridge = _RecordingPlatformBridge();
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          internetRelayHost: null,
          platformBridge: bridge,
          nostrConnector: FakeNostrRelays().connect,
          mailConnector: (host, port, {required bool tls}) async =>
              throw const SocketException('Connection timed out'),
        ),
      ))!;
      addTearDown(alice.dispose);
      await tester.pumpWidget(
        localized(
          Scaffold(
            body: SingleChildScrollView(
              child: TransportsStep(
                controller: alice,
                onBack: () {},
                onDone: () async {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('transports-guide')));
      await tester.pump();
      expect(bridge.opened, [
        Uri.parse(
          'https://github.com/glitch-228/conest/blob/main/docs/reaching-people.md',
        ),
      ]);
      // Let the network check finish before the controller goes.
      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          await tester.pump();
          if (find
              .byKey(const ValueKey('transports-count'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
    });

    testWidgets('the chat list says when only this network can reach us', (
      tester,
    ) async {
      final nostr = FakeNostrRelays()..relay('wss://r.test');
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          internetRelayHost: null,
          nostrConnector: nostr.connect,
        ),
      ))!;
      addTearDown(alice.dispose);
      expect(alice.internetTransportsWorking, 0);
      var setUp = 0;
      await tester.pumpWidget(
        localized(
          Scaffold(
            body: InternetReachBanner(
              controller: alice,
              onSetUp: () => setUp++,
              grace: const Duration(milliseconds: 10),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        find.byKey(const ValueKey('internet-reach-banner')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('internet-reach-set-up')));
      expect(setUp, 1);
      // A way over the internet works: the banner goes.
      await tester.runAsync(() async {
        await alice.enableNostrCarrier(relays: ['wss://r.test']);
        await _waitForIroh(() => alice.internetTransportsWorking > 0);
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('internet-reach-banner')), findsNothing);
    });

    testWidgets('standard mode on a phone has chats and calls tabs', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
        ),
      ))!;
      addTearDown(alice.dispose);
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      Future<void> show() async {
        await tester.pumpWidget(
          MaterialApp(
            home: ListenableBuilder(
              listenable: alice,
              builder: (context, _) => app.HomeScreen(
                controller: alice,
                updateService: updates,
                buildInfo: _createBuildInfo(),
                themeController: theme,
                palette: app.ConestPalette(),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await tester.runAsync(() => alice.setUserMode(UserMode.advanced));
      await show();
      expect(find.byKey(const ValueKey('phone-tabs')), findsNothing);

      await tester.runAsync(() => alice.setUserMode(UserMode.normal));
      await show();
      expect(find.byKey(const ValueKey('phone-tabs')), findsOneWidget);
      await tester.tap(find.text('Calls'));
      await tester.pump();
      expect(find.textContaining('No calls yet'), findsOneWidget);
    });

    testWidgets('Courier canary routing menu rejects stale owners', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final alice = (await tester.runAsync(() => _createController(relayClient: relay, displayName: 'Alice')))!;
      final bob = (await tester.runAsync(() => _createController(relayClient: relay, displayName: 'Bob')))!;
      final carol = (await tester.runAsync(() => _createController(relayClient: relay, displayName: 'Carol')))!;
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await tester.runAsync(() async { await _pairControllers(alice, bob); await _pairControllers(alice, carol); await alice.setUserMode(UserMode.advanced); });
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      Widget home(UpdateChannel channel) => MaterialApp(
        home: ListenableBuilder(listenable: alice, builder: (context, _) => app.HomeScreen(
          key: ValueKey(channel), controller: alice, updateService: updates,
          buildInfo: ConestBuildInfo(appName: 'Conest', packageName: 'test', version: '1',
            buildNumber: '1', channel: channel, isDebugBuild: true),
          themeController: theme, palette: app.ConestPalette(),
        )),
      );
      Future<void> openChat(UpdateChannel channel) async {
        await tester.pumpWidget(home(channel));
        await tester.pump();
        await tester.tap(find.text('Bob').first);
        await tester.pump(const Duration(milliseconds: 300));
      }
      await openChat(UpdateChannel.stable);
      await tester.tap(find.byTooltip('Chat options'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Transport policy'), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump(const Duration(milliseconds: 300));
      await openChat(UpdateChannel.canary);
      final menu = tester.widget<PopupMenuButton<String>>(find.ancestor(
        of: find.byTooltip('Chat options'), matching: find.byType(PopupMenuButton<String>)).first);
      await tester.runAsync(() => alice.setUserMode(UserMode.normal));
      menu.onSelected!('routing');
      await tester.pump();
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsNothing);
      await tester.runAsync(() => alice.setUserMode(UserMode.advanced));
      await tester.pump();
      await tester.tap(find.byTooltip('Chat options'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Transport policy'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsOneWidget);
      final save = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save').last);
      await tester.runAsync(() => alice.updateDisplayName('Alice changed'));
      save.onPressed!();
      await tester.pump();
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsOneWidget);
      expect(alice.contacts.firstWhere((c) => c.deviceId == bob.identity!.deviceId).routing.policyFor(TransportKind.lan), TransportPolicy.automatic);
      await tester.tap(find.text('Cancel').last);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byTooltip('Chat options'));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Transport policy'));
      await tester.pump(const Duration(milliseconds: 300));
      final lan = find.descendant(of: find.byKey(const ValueKey('contact-tier-editor')),
        matching: find.byKey(const ValueKey(TransportKind.lan)));
      await tester.ensureVisible(lan);
      await tester.tap(lan);
      await tester.pump();
      await tester.ensureVisible(find.text('Save').last);
      await tester.tap(find.text('Save').last);
      await tester.pump();
      expect(alice.contacts.firstWhere((c) => c.deviceId == bob.identity!.deviceId).routing.policyFor(TransportKind.lan), TransportPolicy.preferred);
      final oldMenu = tester.widget<PopupMenuButton<String>>(find.ancestor(
        of: find.byTooltip('Chat options'), matching: find.byType(PopupMenuButton<String>)).first);
      await tester.tap(find.text('Carol').first);
      await tester.pump(const Duration(milliseconds: 300));
      oldMenu.onSelected!('routing');
      await tester.pump();
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsNothing);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('contact tier editor stays available on nightly and saves the draft', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final alice = (await tester.runAsync(
        () => _createController(relayClient: relay, displayName: 'Alice'),
      ))!;
      final bob = (await tester.runAsync(
        () => _createController(relayClient: relay, displayName: 'Bob'),
      ))!;
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await tester.runAsync(() async {
        await _pairControllers(alice, bob);
        await alice.setUserMode(UserMode.advanced);
        final global = alice.identity!.connectivity;
        await alice.updateGlobalConnectivity(
          global.copyWith(
            transportPolicies: {
              ...global.transportPolicies,
              TransportKind.iroh: TransportPolicy.preferred,
            },
          ),
        );
        await alice.sendMessage(contact: alice.contacts.single, body: 'hello');
      });
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.runAsync(() => theme.setShell(ConestShell.garrison));
      Widget home(UpdateChannel channel) => MaterialApp(
        home: ListenableBuilder(
          listenable: alice,
          builder: (context, _) => app.HomeScreen(
            key: ValueKey(channel),
            controller: alice,
            updateService: updates,
            buildInfo: ConestBuildInfo(
              appName: 'Conest',
              packageName: 'test',
              version: '1',
              buildNumber: '1',
              channel: channel,
              isDebugBuild: true,
            ),
            themeController: theme,
            palette: app.ConestPalette(),
          ),
        ),
      );
      Future<void> open(UpdateChannel channel) async {
        await tester.pumpWidget(home(channel));
        await tester.pump();
        await tester.tap(find.text('Bob').first);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          find.byKey(ValueKey('chat-${bob.identity!.deviceId}')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('contact-routing-chip')));
        await tester.pump(const Duration(milliseconds: 300));
      }

      await open(UpdateChannel.stable);
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsNothing);
      expect(find.byKey(const ValueKey('effective-policy-iroh')), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pump(const Duration(milliseconds: 300));
      await open(UpdateChannel.nightly);
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('effective-policy-iroh'))).data,
        'Policy after saving: Preferred',
      );
      await tester.tap(find.text('Cancel').last);
      await tester.pump(const Duration(milliseconds: 300));
      await open(UpdateChannel.canary);
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('effective-policy-iroh'))).data,
          'Policy after saving: Preferred');
      expect(tester.widget<Text>(find.byKey(const ValueKey('effective-policy-optical'))).data,
          'Policy after saving: Ask first');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('contact-tier-editor')),
          matching: find.byKey(const ValueKey(TransportKind.iroh)),
        ),
        findsNothing,
      );
      final lan = find.descendant(
        of: find.byKey(const ValueKey('contact-tier-editor')),
        matching: find.byKey(const ValueKey(TransportKind.lan)),
      );
      await tester.ensureVisible(lan);
      await tester.tap(lan);
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('effective-policy-lan'))).data,
          'Policy after saving: Preferred');
      expect(
        alice.contacts.single.routing.policyFor(TransportKind.lan),
        TransportPolicy.automatic,
      );
      final lanToggle = find.widgetWithText(CheckboxListTile, 'LAN');
      await tester.ensureVisible(lanToggle);
      await tester.tap(lanToggle);
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('effective-policy-lan'))).data,
          'Policy after saving: Disabled');
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Save').last,
            )
            .onPressed,
        isNull,
      );
      await tester.tap(lanToggle);
      await tester.pump();
      final save = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Save').last,
      );
      await tester.runAsync(() => alice.updateDisplayName('Alice updated'));
      save.onPressed!();
      await tester.pump();
      expect(find.byKey(const ValueKey('effective-policy-lan')), findsNothing);
      expect(
        alice.contacts.single.routing.policyFor(TransportKind.lan),
        TransportPolicy.automatic,
      );
      expect(find.byKey(const ValueKey('contact-tier-editor')), findsOneWidget);
      await tester.tap(find.text('Cancel').last);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('contact-routing-chip')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.ensureVisible(lan);
      await tester.tap(lan);
      await tester.pump();
      await tester.ensureVisible(find.text('Save').last);
      await tester.tap(find.text('Save').last);
      await tester.pump();
      expect(
        alice.contacts.single.routing.policyFor(TransportKind.lan),
        TransportPolicy.preferred,
      );
      expect(
        alice.contacts.single.routing.policyFor(TransportKind.optical),
        TransportPolicy.askBeforeUse,
      );
      expect(
        alice.contacts.single.routing.policyFor(TransportKind.localSend),
        TransportPolicy.disabled,
      );
      await tester.pump(const Duration(seconds: 1));
    });

    test('contact tier policy survives controller restart', () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final alice = await _createController(relayClient: relay, displayName: 'Alice', vaultStore: vault);
      final bob = await _createController(relayClient: relay, displayName: 'Bob');
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final original = alice.contacts.single;
      await alice.updateContactRoutingPreferences(original.deviceId, original.routing.copyWith(
        transportPolicies: {...original.routing.transportPolicies, TransportKind.lan: TransportPolicy.preferred},
      ));
      alice.dispose();
      await vault.closeGroupHistory();
      final restored = await _createController(relayClient: relay, displayName: 'ignored',
        vaultStore: vault, createIdentity: false);
      addTearDown(restored.dispose);
      expect(restored.contacts.single.routing.policyFor(TransportKind.lan), TransportPolicy.preferred);
      expect(restored.contacts.single.routing.policyFor(TransportKind.optical), TransportPolicy.askBeforeUse);
      expect(restored.contacts.single.routing.policyFor(TransportKind.localSend), TransportPolicy.disabled);
    });

    testWidgets('simple mode shows only personal settings until asked', (
      tester,
    ) async {
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
        ),
      ))!;
      addTearDown(alice.dispose);
      await tester.runAsync(() => alice.setUserMode(UserMode.minimal));
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: app.SettingsDialog(
              controller: alice,
              updateService: updates,
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Local network (LAN)'), findsNothing);
      expect(find.byType(UserModeSelector), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('show-all-settings')),
      );
      await tester.tap(find.byKey(const ValueKey('show-all-settings')));
      await tester.pump();
      // Every category is there now, each its own page.
      expect(
        find.byKey(const ValueKey('settings-category-Connectivity')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('settings-category-Connectivity')),
      );
      await tester.pump();
      expect(find.text('Local network (LAN)'), findsOneWidget);
    });

    Future<void> openSettings(
      WidgetTester tester,
      MessengerController alice, {
      required Size size,
      required UpdateChannel channel,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final updates = UpdateService(
        buildInfo: ConestBuildInfo(
          appName: 'Conest',
          packageName: 'dev.conest.conest',
          version: '0.1.0',
          buildNumber: '1',
          channel: channel,
          isDebugBuild: channel == UpdateChannel.debug,
        ),
        targetPlatform: UpdateTargetPlatform.unsupported,
        applicationSupportDirectoryProvider: () async => Directory.systemTemp,
        tempDirectoryProvider: () async => Directory.systemTemp,
        exitCallback: (_) {},
      );
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: app.SettingsDialog(
              fullscreenOnMobile: true,
              controller: alice,
              updateService: updates,
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<MessengerController> settingsFor(
      WidgetTester tester,
      UserMode mode, {
      required Size size,
      PlatformBridge? platformBridge,
      CableLinkEnvironment? cableLinkEnvironment,
      UpdateChannel channel = UpdateChannel.nightly,
      bool autoDispose = true,
      bool lanOff = false,
    }) async {
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          platformBridge: platformBridge,
          cableLinkEnvironment: cableLinkEnvironment,
        ),
      ))!;
      if (autoDispose) addTearDown(alice.dispose);
      await tester.runAsync(() => alice.setUserMode(mode));
      if (lanOff) {
        await tester.runAsync(() => alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(lanEnabled: false, transportPolicies: {
            ...alice.identity!.connectivity.transportPolicies,
            TransportKind.lan: TransportPolicy.preferred,
          }),
        ));
      }
      await openSettings(tester, alice, size: size, channel: channel);
      return alice;
    }

    testWidgets('wide settings show one page beside the categories', (
      tester,
    ) async {
      await settingsFor(tester, UserMode.normal, size: const Size(1200, 900));
      expect(find.byType(UserModeSelector), findsOneWidget);
      expect(find.text('Local network (LAN)'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('settings-category-Connectivity')),
      );
      await tester.pump();
      expect(find.text('Local network (LAN)'), findsOneWidget);
      expect(find.byType(UserModeSelector), findsNothing);
      expect(find.textContaining('// CONNECTIVITY'), findsNothing);
      expect(find.text('Close'), findsOneWidget);
      // Network detail is for Advanced mode.
      expect(find.text('Transport policy'), findsNothing);
    });

    testWidgets('settings open the user guide', (tester) async {
      final bridge = _RecordingPlatformBridge();
      await settingsFor(
        tester,
        UserMode.normal,
        size: const Size(1200, 900),
        platformBridge: bridge,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings-user-guide')),
      );
      await tester.tap(find.byKey(const ValueKey('settings-user-guide')));
      await tester.pump();
      expect(bridge.opened, [
        Uri.parse(
          'https://github.com/glitch-228/conest/blob/main/docs/README.md',
        ),
      ]);
    });

    testWidgets('the phone list of settings pages scrolls on a short screen', (
      tester,
    ) async {
      await settingsFor(tester, UserMode.normal, size: const Size(360, 300));
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('settings-category-Danger')),
        100,
        scrollable: find.byType(Scrollable).last,
      );
      expect(
        find.byKey(const ValueKey('settings-category-Danger')),
        findsOneWidget,
      );
    });

    testWidgets('standalone settings work without a Matrix client', (
      tester,
    ) async {
      final alice = await settingsFor(
        tester,
        UserMode.normal,
        size: const Size(1200, 900),
      );
      expect(alice.matrixAvailable, isFalse);
      await tester.tap(
        find.byKey(const ValueKey('settings-category-Connectivity')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-mode-matrixOnly')), findsNothing);
      expect(find.byKey(const ValueKey('app-mode-both')), findsNothing);
      final xmpp = find.byKey(const ValueKey('app-mode-xmppOnly'));
      expect(xmpp, findsOneWidget);
      await tester.ensureVisible(xmpp);
      await tester.pumpAndSettle();
      await tester.tap(xmpp);
      await tester.pumpAndSettle();
      final cancel = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Cancel'),
      );
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(alice.appMode, AppMode.conest);
      expect(alice.conestActive, isTrue);
    });

    const releaseChannels = [
      UpdateChannel.stable,
      UpdateChannel.nightly,
      UpdateChannel.canary,
    ];
    for (final channel in releaseChannels) {
      testWidgets('advanced settings show the transport policies on ${channel.name}', (
        tester,
      ) async {
        final alice = await settingsFor(
          tester,
          UserMode.advanced,
          size: const Size(1200, 900),
          channel: channel,
          autoDispose: false,
        );
        await tester.tap(
          find.byKey(const ValueKey('settings-category-Connectivity')),
        );
        await tester.pump();
        await tester.ensureVisible(find.text('Transport policy'));
        expect(find.text('Transport policy'), findsOneWidget);
        final shortcuts =
            channel == UpdateChannel.stable ? findsNothing : findsOneWidget;
        expect(find.byKey(const ValueKey('carrier-settings-links')), shortcuts);
        expect(find.byKey(const ValueKey('lan-policy-near-switch')), shortcuts);
        expect(
          find.byType(DropdownButton<TransportPolicy>),
          findsNWidgets(alice.configurableTransports.length),
        );
        if (channel != UpdateChannel.stable) {
          final lan = find.descendant(
            of: find.byKey(const ValueKey('lan-policy-near-switch')),
            matching: find.byType(DropdownButton<TransportPolicy>),
          );
          await tester.ensureVisible(lan);
          await tester.pumpAndSettle();
          await tester.tap(lan);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Preferred').last);
          await tester.pumpAndSettle();
          expect(
            alice.identity!.connectivity.policyFor(TransportKind.lan),
            TransportPolicy.preferred,
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        alice.dispose();
      });

      testWidgets('Settings with a live cable on ${channel.name}', (tester) async {
        final host = StrictBeaconNetwork().addHost('169.254.10.1');
        final interfaces = StrictInterfaceSource([
          RawInterface(name: 'usb0', index: 7, addresses: ['169.254.10.1']),
        ]);
        final alice = await settingsFor(
          tester,
          UserMode.normal,
          size: const Size(1200, 900),
          channel: channel,
          autoDispose: false,
          cableLinkEnvironment: CableLinkEnvironment(
            interfaceSource: interfaces.call,
            pingSockets: (local) async => host.bind(local),
          ),
        );
        try {
          final cable = alice.cableLinks!;
          await tester.runAsync(cable.onLinksChanged);
          expect(cable.views.single.name, 'usb0');
          await tester.tap(
            find.byKey(const ValueKey('settings-category-Connectivity')),
          );
          await tester.pumpAndSettle();
          final entry = find.byKey(const ValueKey('cable-links-entry'));
          if (channel == UpdateChannel.stable) {
            expect(entry, findsNothing);
            return;
          }
          expect(find.descendant(of: entry, matching: find.text('usb0')), findsOneWidget);
          await tester.ensureVisible(entry);
          await tester.pumpAndSettle();
          await tester.tap(entry);
          await tester.pumpAndSettle();
          final link = find.byKey(const ValueKey('cable-link-usb0'));
          final toggle = find.byKey(const ValueKey('cable-links-enabled'));
          expect(link, findsOneWidget);
          expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(alice.identity!.connectivity.cableLinksEnabled, isFalse);
          expect(alice.identity!.connectivity.lanEnabled, isTrue);
          expect(link, findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          alice.dispose();
        }
      });
    }

    testWidgets('Settings with a linked device across release channels', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      // Reuse a single real link. Only the build channel changes between views.
      final (alice, phone) = (await tester.runAsync(() async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        Future<MessengerController> device(String name) => _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
        );
        final alice = await device('Alice');
        addTearDown(alice.dispose);
        final phone = await device('Phone');
        addTearDown(phone.dispose);
        await alice.startLinkFromQrCode(await phone.startLinkAsNewDevice());
        await _waitForIroh(
          () => phone.linkCode != null && alice.linkCode != null,
        );
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() => phone.linkState == LinkState.linked);
        return (alice, phone);
      }))!;
      for (final channel in releaseChannels) {
        expect(alice.linkedHistoryEditor!.current, isTrue);
        await openSettings(
          tester,
          alice,
          size: const Size(1200, 900),
          channel: channel,
        );
        await tester.tap(find.byKey(const ValueKey('settings-category-Devices')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('sync-speed')), findsOneWidget);
        expect(find.byKey(const ValueKey('share-settings')), findsOneWidget);
        expect(
          find.byKey(ValueKey('private-holder-${phone.identity!.deviceId}')),
          channel == UpdateChannel.canary ? findsOneWidget : findsNothing,
          reason: channel.name,
        );
        final status = find.byKey(const ValueKey('check-sync-status'));
        final history = find.byKey(const ValueKey('linked-history'));
        if (channel == UpdateChannel.stable) {
          expect(status, findsNothing);
          expect(history, findsNothing);
        } else {
          await tester.ensureVisible(status);
          await tester.pumpAndSettle();
          await tester.tap(status);
          await tester.pumpAndSettle();
          expect(find.textContaining('Queued updates'), findsOneWidget);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          await tester.ensureVisible(history);
          await tester.pumpAndSettle();
          await tester.tap(history);
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('linked-history-days')), findsOneWidget);
          final save = find.byKey(const ValueKey('linked-history-save'));
          expect(tester.widget<FilledButton>(save).onPressed, isNull);
          await tester.tap(find.byKey(const ValueKey('linked-history-saved')));
          await tester.pumpAndSettle();
          expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(alice.linkedHistoryEditor!.savedAll, isTrue);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('canary Settings offers setup with no active run', (
      tester,
    ) async {
      final owner = await settingsFor(
        tester,
        UserMode.normal,
        size: const Size(1200, 900),
        channel: UpdateChannel.canary,
      );
      await tester.tap(
        find.byKey(const ValueKey('settings-category-Connectivity')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('settings-setup-results')),
        findsOneWidget,
      );
      expect(ConnectionSetup.existing(owner), isNull);
    });

    testWidgets('canary LAN policy sits beside switch and rejects stale callback', (tester) async {
      final alice = await settingsFor(tester, UserMode.advanced,
          size: const Size(1200, 900), channel: UpdateChannel.canary, autoDispose: false);
      await tester.tap(find.byKey(const ValueKey('settings-category-Connectivity')));
      await tester.pump();
      final selector = find.byKey(const ValueKey('lan-policy-near-switch'));
      expect(selector, findsOneWidget);
      expect(find.byType(DropdownButton<TransportPolicy>), findsNWidgets(alice.configurableTransports.length));
      final dropdown = find.descendant(of: selector, matching: find.byType(DropdownButton<TransportPolicy>));
      final captured = tester.widget<DropdownButton<TransportPolicy>>(dropdown).onChanged!;
      captured(TransportPolicy.preferred);
      await tester.pump();
      expect(alice.identity!.connectivity.transportPolicies[TransportKind.lan], TransportPolicy.preferred);
      await tester.runAsync(() => alice.updateDisplayName('Updated'));
      captured(TransportPolicy.disabled);
      await tester.pump();
      expect(alice.identity!.connectivity.transportPolicies[TransportKind.lan], TransportPolicy.preferred);
      await tester.pumpWidget(const SizedBox.shrink());
      alice.dispose();
      await tester.pump();
    });

    testWidgets('disabled LAN keeps its stored policy visible', (tester) async {
      final alice = await settingsFor(tester, UserMode.advanced,
          size: const Size(1200, 900), channel: UpdateChannel.canary, lanOff: true);
      await tester.tap(find.byKey(const ValueKey('settings-category-Connectivity')));
      await tester.pump();
      final selector = find.byKey(const ValueKey('lan-policy-near-switch'));
      final dropdown = tester.widget<DropdownButton<TransportPolicy>>(
        find.descendant(of: selector, matching: find.byType(DropdownButton<TransportPolicy>)),
      );
      expect(dropdown.value, TransportPolicy.preferred);
      expect(dropdown.onChanged, isNull);
      expect(alice.identity!.connectivity.lanEnabled, isFalse);
      expect(alice.identity!.connectivity.transportPolicies[TransportKind.lan], TransportPolicy.preferred);
    });

    for (final width in [430.0, 1200.0]) {
      testWidgets(
        'carrier shortcuts jump to saved settings without resuming them at $width',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final hub = FakeTelegramBots();
          final bot = hub.addBot('local_fixture_bot');
          final alice = (await tester.runAsync(() async {
            final c = await _createController(
              relayClient: _FakeRelayClient(),
              displayName: 'Owner',
              telegramNetwork: hub.network,
            );
            await c.setUserMode(UserMode.advanced);
            await c.enableTelegramCarrier(bot.token);
            await c.setCarrierPaused(TransportKind.telegram, true);
            return c;
          }))!;
          addTearDown(alice.dispose);
          final theme = app.ConestThemeController.memory();
          addTearDown(theme.dispose);
          final updates = UpdateService(
            buildInfo: ConestBuildInfo(
              appName: 'Conest',
              packageName: 'dev.conest.conest',
              version: '0.1.0',
              buildNumber: '1',
              channel: UpdateChannel.debug,
              isDebugBuild: true,
            ),
            targetPlatform: UpdateTargetPlatform.unsupported,
            applicationSupportDirectoryProvider: () async => Directory.systemTemp,
            tempDirectoryProvider: () async => Directory.systemTemp,
            exitCallback: (_) {},
          );
          addTearDown(updates.dispose);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: app.SettingsDialog(
                  fullscreenOnMobile: true,
                  controller: alice,
                  updateService: updates,
                  themeController: theme,
                  palette: app.ConestPalette(),
                ),
              ),
            ),
          );
          await tester.tap(
            find.byKey(const ValueKey('settings-category-Connectivity')),
          );
          await tester.pump();
          final channelBefore = alice.telegramChannel;
          final jump = find.byKey(const ValueKey('carrier-settings-links'));
          final target = find.byKey(const ValueKey('telegram-carrier-switch'));
          expect(target.hitTestable(), findsNothing);
          await tester.ensureVisible(jump);
          await tester.tap(jump);
          await tester.pumpAndSettle();
          final dialog = find.byType(SimpleDialog);
          final items = find.descendant(
            of: dialog,
            matching: find.byType(SimpleDialogOption),
          );
          expect(
            tester.widget(items.first).key,
            const ValueKey('carrier-jump-telegram'),
          );
          expect(find.text('Telegram · Settings saved · Paused'), findsOneWidget);
          expect(
            find.descendant(of: dialog, matching: find.textContaining(bot.token)),
            findsNothing,
          );
          expect(
            find.descendant(
              of: dialog,
              matching: find.textContaining(bot.username),
            ),
            findsNothing,
          );
          await tester.tap(items.first);
          await tester.pumpAndSettle();
          expect(target.hitTestable(), findsOneWidget);
          expect(alice.isCarrierPaused(TransportKind.telegram), isTrue);
          expect(alice.telegramBotConfig!.token, bot.token);
          expect(alice.telegramChannel, same(channelBefore));
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('a replaced Nostr panel keeps its new editor after an old probe', (tester) async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final relays = FakeNostrRelays()..relay('wss://new.test');
      final alice = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: (uri) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return relays.connect(uri);
        },
      )))!;
      final bob = (await tester.runAsync(() => _createController(
        relayClient: _FakeRelayClient(), displayName: 'Bob', nostrConnector: relays.connect,
      )))!;
      await tester.runAsync(() => bob.enableNostrCarrier(relays: ['wss://new.test']));
      Widget panel(MessengerController controller) => localized(Scaffold(
        body: SingleChildScrollView(child: NostrCarrierPanel(controller: controller)),
      ));
      await tester.pumpWidget(panel(alice));
      await tester.tap(find.byKey(const ValueKey('nostr-carrier-switch')));
      await tester.pump();
      await tester.runAsync(() => entered.future);
      await tester.pumpWidget(panel(bob));
      await tester.enterText(find.byKey(const ValueKey('nostr-relays-field')), 'wss://draft.test');
      await tester.runAsync(alice.disableNostrCarrier);
      release.complete();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(find.text('wss://draft.test'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); });
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a carrier switched off is paused, not forgotten', (
      tester,
    ) async {
      final relays = FakeNostrRelays()..relay('wss://r.test');
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          nostrConnector: relays.connect,
        ),
      ))!;
      await tester.runAsync(alice.enableNostrCarrier);
      final key = alice.nostrCarrierConfig!.toJson().toString();
      await tester.pumpWidget(
        localized(
          Scaffold(
            body: SingleChildScrollView(
              child: NostrCarrierPanel(controller: alice),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }

      // Off: paused, its key kept.
      await tester.tap(find.byKey(const ValueKey('nostr-carrier-switch')));
      await settle();
      expect(alice.isCarrierPaused(TransportKind.nostr), isTrue);
      expect(alice.nostrCarrierConfig!.toJson().toString(), key);
      expect(
        find.text('Paused: kept, not used. Turn on to use it again.'),
        findsOneWidget,
      );
      // On again: the same key.
      await tester.tap(find.byKey(const ValueKey('nostr-carrier-switch')));
      await settle();
      expect(alice.isCarrierPaused(TransportKind.nostr), isFalse);
      expect(alice.nostrCarrierConfig!.toJson().toString(), key);
      // Remove asks first, then forgets it.
      await tester.tap(
        find.byKey(const ValueKey("[<'nostr-carrier-switch'>]-remove")),
      );
      await tester.pumpAndSettle();
      expect(find.text('Remove Nostr relays?'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey("[<'nostr-carrier-switch'>]-remove-confirm")),
      );
      await settle();
      expect(alice.nostrCarrierConfig, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      alice.dispose();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('the email account in use can be changed', (tester) async {
      final server = (await tester.runAsync(FakeMailServer.start))!;
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          mailConnector: server.connect,
        ),
      ))!;
      await tester.runAsync(
        () => alice.enableOwnEmailCarrier(
          mail: 'alice@mail.test',
          password: 'secret',
          imapHost: 'mail.test',
          imapPort: 993,
          smtpHost: 'mail.test',
          smtpPort: 465,
        ),
      );
      await tester.pumpWidget(
        localized(
          Scaffold(
            body: SingleChildScrollView(
              child: EmailCarrierPanel(controller: alice),
            ),
          ),
        ),
      );
      expect(find.text('alice@mail.test'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('email-change-account')));
      await tester.pump();
      // The form, filled in with the account in use.
      expect(find.widgetWithText(TextField, 'alice@mail.test'), findsOneWidget);
      expect(find.byKey(const ValueKey('email-save-account')), findsOneWidget);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.byKey(const ValueKey('email-save-account')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      alice.dispose();
      await tester.runAsync(server.close);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('invite errors explain the next step without raw diagnostics', (tester) async {
      await tester.pumpWidget(localized(app.AddContactDialog(
        controller: _OfflineInviteController(),
        palette: app.ConestPalette(),
      )));
      final submit = find.byType(FilledButton);
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      final input = find.byType(TextField).at(1);
      await tester.enterText(input, 'broken');
      await tester.pump();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.textContaining('Can’t verify this invite'), findsOneWidget);
      expect(find.textContaining('FormatException'), findsNothing);
      await tester.enterText(input, '');
      await tester.enterText(find.byType(TextField).last, 'test only');
      await tester.pump();
      expect(find.textContaining('Can’t verify this invite'), findsNothing);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.textContaining('keep their invite open'), findsOneWidget);
      expect(find.textContaining('Scanned routes'), findsNothing);
    });

    testWidgets('invalid relay ports stay editable with inline guidance', (tester) async {
      await settingsFor(tester, UserMode.normal, size: const Size(390, 800));
      await tester.tap(find.byKey(const ValueKey('settings-category-Network / Relay')));
      await tester.pump();
      final port = find.widgetWithText(TextField, 'Local relay port');
      await tester.ensureVisible(port);
      await tester.enterText(port, '99999');
      final save = find.text('Save Port');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('Enter a port from 1 to 65535.'), findsOneWidget);
      expect(tester.widget<TextField>(port).controller!.text, '99999');
      await tester.enterText(port, '7667');
      await tester.pumpAndSettle();
      expect(find.text('Enter a port from 1 to 65535.'), findsNothing);
    });

    testWidgets('old transport choices cannot replace more recent file refusals', (tester) async {
      final owner = await settingsFor(tester, UserMode.advanced, size: const Size(390, 800));
      await tester.tap(find.byKey(const ValueKey('settings-category-Connectivity')));
      await tester.pumpAndSettle();
      final table = find.byKey(const ValueKey('content-routing-table'));
      await tester.ensureVisible(table);
      await tester.tap(table);
      await tester.pumpAndSettle();
      final lan = find.byKey(const ValueKey('content-lan-fileLarge'));
      final captured = tester.widget<CheckboxListTile>(lan).onChanged!;
      final updated = ContentRefusals.none.withRefused(
        TransportKind.iroh, ContentClass.fileSmall, true,
      );
      await tester.runAsync(() => owner.updateGlobalConnectivity(
        owner.identity!.connectivity.copyWith(contentRefusals: updated),
      ));
      captured(false);
      await tester.pumpAndSettle();
      expect(owner.identity!.connectivity.contentRefusals, updated);
      expect(tester.widget<CheckboxListTile>(lan).value, isTrue);
    });

    testWidgets('Storage opens unmetered limits beside the paid preset', (tester) async {
      final controller = await settingsFor(tester, UserMode.normal, size: const Size(390, 800));
      final prefs = controller.identity!.connectivity;
      await tester.tap(find.byKey(const ValueKey('settings-category-Storage')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('auto-media-metered')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('auto-media-settings')));
      await tester.pumpAndSettle();
      final photo = find.byKey(const ValueKey('auto-media-direct-photo'));
      final group = find.byKey(const ValueKey('auto-media-group-photo'));
      expect(photo.hitTestable(), findsOneWidget);
      expect(group.hitTestable(), findsOneWidget);
      expect(tester.getCenter(photo).dy, tester.getCenter(group).dy);
      expect(find.byType(CheckedPopupMenuItem<int>), findsNothing);
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.byType(CheckedPopupMenuItem<int>), findsWidgets);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BackButton).hitTestable().last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('auto-media-metered')), findsOneWidget);
      expect(controller.identity!.connectivity.automaticDownloads, same(prefs.automaticDownloads));
      expect(controller.identity!.connectivity.autoDownloadPreset, prefs.autoDownloadPreset);
    });

    testWidgets('Courier settings use a flat page and one phone header', (tester) async {
      await settingsFor(tester, UserMode.normal, size: const Size(390, 800));
      expect(find.text('Networks, accounts and file limits'), findsOneWidget);
      expect(find.text('Link or remove a device'), findsOneWidget);
      expect(find.text('Close'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('settings-category-Connectivity')));
      await tester.pump();
      expect(find.text('Connectivity'), findsOneWidget);
      expect(find.text('// CONNECTIVITY'), findsNothing);
      expect(find.text('Close'), findsNothing);
      expect(find.text('Local network (LAN)'), findsOneWidget);
      expect(find.text('Use a relay if needed'), findsOneWidget);
      expect(find.textContaining('pairing beacons'), findsNothing);
    });

    testWidgets('explicit theme keeps the original settings panels', (tester) async {
      final owner = await settingsFor(tester, UserMode.normal, size: const Size(1200, 900));
      final theme = app.ConestThemeController.memory(initialMode: ConestThemeMode.dark);
      final updates = _createUpdateService();
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      await tester.pumpWidget(localized(app.SettingsDialog(
        controller: owner,
        updateService: updates,
        themeController: theme,
        palette: theme.resolve(platformBrightness: Brightness.dark),
      )));
      expect(find.text('// PERSONAL'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('settings-category-Connectivity')));
      await tester.pump();
      expect(find.text('// CONNECTIVITY'), findsOneWidget);
      expect(find.textContaining('pairing beacons'), findsOneWidget);
    });

    testWidgets('the back button leaves a settings page for the list', (
      tester,
    ) async {
      await settingsFor(tester, UserMode.normal, size: const Size(400, 800));
      await tester.tap(find.byKey(const ValueKey('settings-category-Devices')));
      await tester.pump();
      expect(find.byKey(const ValueKey('settings-back')), findsOneWidget);
      // Android's back button.
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byKey(const ValueKey('settings-back')), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-category-Storage')),
        findsOneWidget,
      );
    });

    testWidgets('phone settings list the pages, open one, and go back', (
      tester,
    ) async {
      await settingsFor(tester, UserMode.normal, size: const Size(400, 800));
      expect(find.text('// PERSONAL'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('settings-category-Devices')));
      await tester.pump();
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(find.descendant(
        of: find.byType(AppBar), matching: find.text('Devices'),
      ), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-back')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-category-Storage')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('settings-back')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('settings-category-Storage')),
        findsOneWidget,
      );
    });
  });

  _relayPollControllerTests();
  group('Watching relays', () {
    Future<Set<String>> watchedHosts(EnergyMode mode) async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        enableLongPoll: true,
        energyPolicy: EnergyPolicy.fixed(mode),
      );
      addTearDown(alice.dispose);
      await alice.addRelay(host: 'relay-two.example', port: 7667);
      relay.waitingFetchHosts.clear();
      // The watchers look for relays every 5 s.
      await Future<void>.delayed(const Duration(seconds: 7));
      return relay.waitingFetchHosts.toSet();
    }

    test('on mains power a second relay is watched too', () async {
      expect(
        await watchedHosts(EnergyMode.unconstrained),
        containsAll(['relay.example', 'relay-two.example']),
      );
    });

    test('in battery saver one relay is watched', () async {
      expect((await watchedHosts(EnergyMode.saver)).length, 1);
    });
  });
}
