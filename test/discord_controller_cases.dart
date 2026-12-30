part of 'messenger_controller_test.dart';

/// The Discord bot carrier (M31) inside the controller.
void _discordControllerTests() {
  group('Discord bot carrier', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<MessengerController> person(
      FakeDiscord hub,
      _FakeRelayClient relay,
      String name,
    ) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        discordNetwork: hub.network,
      );
      addTearDown(controller.dispose);
      return controller;
    }

    Future<void> connected(MessengerController controller) async {
      for (
        var i = 0;
        i < 200 &&
            controller.discordChannel?.state != DiscordCarrierState.connected;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(controller.discordChannel?.state, DiscordCarrierState.connected);
    }

    test('two contacts talk through their Discord bots', () async {
      final hub = FakeDiscord();
      final aliceBot = hub.addBot('alice-bot');
      final bobBot = hub.addBot('bob-bot');
      final room = hub.addChannel(members: [aliceBot, bobBot]);
      final relay = _FakeRelayClient();
      final alice = await person(hub, relay, 'Alice');
      final bob = await person(hub, relay, 'Bob');
      await _pairControllers(alice, bob);
      expect(
        await alice.enableDiscordCarrier(aliceBot.token, room),
        '${aliceBot.id}|$room',
      );
      await bob.enableDiscordCarrier(bobBot.token, room);
      await connected(alice);
      await connected(bob);
      for (
        var round = 0;
        round < 20 &&
            bob.contacts.single.carrierAddress(TransportKind.discord) == null;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(
        bob.contacts.single.carrierAddress(TransportKind.discord),
        '${aliceBot.id}|$room',
      );

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by discord');
      final bobId = bob.identity!.deviceId;
      for (
        var round = 0;
        round < 80 &&
            !alice.messagesFor(bobId).any((m) => m.body == 'by discord');
        round++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by discord');
      expect(received.route, MessageRoute.discordCarrier);
      // What went over Discord is sealed: the text is not in it.
      expect(
        bobBot.sent.map((e) => e.content).join(),
        isNot(contains('discord')),
      );

      relay.shouldFailStore = null;
      await alice.disableDiscordCarrier();
      expect(alice.discordBotConfig, isNull);
      for (
        var round = 0;
        round < 10 &&
            bob.contacts.single.carrierAddress(TransportKind.discord) != null;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(bob.contacts.single.carrierAddress(TransportKind.discord), isNull);
    });

    test('a mutual add works over Discord alone', () async {
      final hub = FakeDiscord();
      final aliceBot = hub.addBot('alice-bot');
      final bobBot = hub.addBot('bob-bot');
      final room = hub.addChannel(members: [aliceBot, bobBot]);
      final relay = _FakeRelayClient();
      final alice = await person(hub, relay, 'Alice');
      final bob = await person(hub, relay, 'Bob');
      await alice.enableDiscordCarrier(aliceBot.token, room);
      await bob.enableDiscordCarrier(bobBot.token, room);
      await connected(alice);
      await connected(bob);
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final aliceInvite = await alice.buildInvite();
      final bobInvite = await bob.buildInvite();
      expect(
        aliceInvite.carrierHints[TransportKind.discord],
        '${aliceBot.id}|$room',
      );
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: bobInvite.encodePayload(),
        codephrase: '',
      );
      await bob.addContactFromInvite(
        alias: 'Alice',
        payload: aliceInvite.encodePayload(),
        codephrase: '',
      );
      for (
        var round = 0;
        round < 30 &&
            (alice.contacts.single.pairingState !=
                    ContactPairingState.accepted ||
                bob.contacts.single.pairingState !=
                    ContactPairingState.accepted);
        round++
      ) {
        await settle([alice, bob]);
        await alice.retryContactPairingNow(bob.identity!.deviceId);
        await bob.retryContactPairingNow(alice.identity!.deviceId);
      }
      expect(alice.contacts.single.pairingState, ContactPairingState.accepted);
      expect(bob.contacts.single.pairingState, ContactPairingState.accepted);
      expect(aliceBot.sent, isNotEmpty);
    });

    test('with Online off Discord is not contacted', () async {
      final hub = FakeDiscord();
      final aliceBot = hub.addBot('alice-bot');
      final room = hub.addChannel(members: [aliceBot]);
      final alice = await person(hub, _FakeRelayClient(), 'Alice');
      await alice.enableDiscordCarrier(aliceBot.token, room);
      await connected(alice);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final before = hub.calls.length;
      await expectLater(
        alice.enableDiscordCarrier(aliceBot.token, room),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(hub.calls.length, before);
    });

    for (final change in ['disable', 'offline and back', 'reset']) {
      test(
        'Discord bot setup is retired by $change during validation',
        () async {
          final hub = FakeDiscord();
          final bot = hub.addBot('alice-bot');
          final room = hub.addChannel(members: [bot]);
          final alice = await person(hub, _FakeRelayClient(), 'Alice');
          final entered = Completer<void>();
          final release = Completer<void>();
          hub.hold = (method, path) async {
            if (path == '/users/@me') {
              entered.complete();
              await release.future;
            }
          };
          final retired = expectLater(
            alice.enableDiscordCarrier(bot.token, room),
            throwsStateError,
          );
          try {
            await entered.future.timeout(const Duration(seconds: 5));
            switch (change) {
              case 'disable':
                await alice.disableDiscordCarrier();
              case 'offline and back':
                final prefs = alice.identity!.connectivity;
                await alice.updateGlobalConnectivity(
                  prefs.copyWith(onlineEnabled: false),
                );
                await alice.updateGlobalConnectivity(prefs);
              case 'reset':
                await alice.resetIdentity();
            }
          } finally {
            release.complete();
          }
          await retired;
          expect(hub.calls, ['bot GET /users/@me']);
          expect(alice.discordBotConfig, isNull);
          expect(alice.discordChannel, isNull);
          expect(alice.carrierTransport(TransportKind.discord), isNull);
        },
      );
    }

    test('a late Discord validation cannot replace a newer bot', () async {
      final hub = FakeDiscord();
      final old = hub.addBot('old');
      final next = hub.addBot('next');
      final oldRoom = hub.addChannel(members: [old]);
      final newRoom = hub.addChannel(members: [next]);
      final alice = await person(hub, _FakeRelayClient(), 'Alice');
      final entered = Completer<void>();
      final release = Completer<void>();
      hub.hold = (method, path) async {
        if (path == '/users/@me' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final retired = expectLater(
        alice.enableDiscordCarrier(old.token, oldRoom),
        throwsStateError,
      );
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        expect(
          await alice.enableDiscordCarrier(next.token, newRoom),
          '${next.id}|$newRoom',
        );
        await connected(alice);
      } finally {
        release.complete();
      }
      await retired;
      expect(hub.calls.where((line) => line.contains(oldRoom)), isEmpty);
      expect(alice.discordBotConfig?.botId, next.id);
      expect(alice.discordChannel?.config.botId, next.id);
      expect(
        alice.carrierTransport(TransportKind.discord)?.channel,
        same(alice.discordChannel),
      );
    });

    test(
      'a failed Discord vault save cannot publish bot credentials',
      () async {
        final hub = FakeDiscord();
        final bot = hub.addBot('alice-bot');
        final room = hub.addChannel(members: [bot]);
        final store = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          discordNetwork: hub.network,
          vaultStore: store,
        );
        addTearDown(alice.dispose);
        store.failSaves = true;
        try {
          await expectLater(
            alice.enableDiscordCarrier(bot.token, room),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          store.failSaves = false;
        }
        expect(alice.discordBotConfig, isNull);
        expect(alice.discordChannel, isNull);
        expect(
          (await store.load()).carrierAccounts,
          isNot(contains('discord')),
        );
      },
    );

    test(
      'disable during a staged Discord save keeps the login retired',
      () async {
        final hub = FakeDiscord();
        final bot = hub.addBot('alice-bot');
        final room = hub.addChannel(members: [bot]);
        final store = _DelayedVaultStore();
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          discordNetwork: hub.network,
          vaultStore: store,
        );
        addTearDown(alice.dispose);
        await alice.flushPendingChanges();
        final released = store.releaseWrite = Completer<void>();
        final entered = store.writeStarted = Completer<void>();
        final retired = expectLater(
          alice.enableDiscordCarrier(bot.token, room),
          throwsStateError,
        );
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(alice.discordBotConfig, isNull);
          await alice.disableDiscordCarrier();
        } finally {
          released.complete();
        }
        await retired;
        expect(alice.discordBotConfig, isNull);
        expect(alice.discordChannel, isNull);
        expect(
          (await store.load()).carrierAccounts,
          isNot(contains('discord')),
        );
      },
    );

    test(
      'a failed replacement keeps the previously saved Discord bot',
      () async {
        final hub = FakeDiscord();
        final original = hub.addBot('original');
        final replacement = hub.addBot('replacement');
        final room = hub.addChannel(members: [original, replacement]);
        final store = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          discordNetwork: hub.network,
          vaultStore: store,
        );
        addTearDown(alice.dispose);
        await alice.enableDiscordCarrier(original.token, room);
        await connected(alice);
        final channel = alice.discordChannel;
        store.failSaves = true;
        try {
          await expectLater(
            alice.enableDiscordCarrier(replacement.token, room),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          store.failSaves = false;
        }
        expect(alice.discordBotConfig?.botId, original.id);
        expect(alice.discordChannel, same(channel));
        expect(channel?.state, DiscordCarrierState.connected);
        expect(
          (await store.load()).carrierAccounts['discord']?['botId'],
          original.id,
        );
      },
    );

    test('a wrong or revoked bot token is refused at setup', () async {
      final hub = FakeDiscord();
      final aliceBot = hub.addBot('alice-bot');
      final room = hub.addChannel(members: [aliceBot]);
      final alice = await person(hub, _FakeRelayClient(), 'Alice');
      await expectLater(
        alice.enableDiscordCarrier('not a token', room),
        throwsArgumentError,
      );
      aliceBot.revoked = true;
      await expectLater(
        alice.enableDiscordCarrier(aliceBot.token, room),
        throwsStateError,
      );
      expect(alice.discordBotConfig, isNull);
    });
  });

  group('Discord client', () {
    Future<void> until(String step, bool Function() done) async {
      for (var i = 0; i < 300 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue, reason: step);
    }

    (FakeDiscord, FakeDiscordAccount) seeded() {
      final hub = FakeDiscord();
      final me = hub.addUser('me');
      final friend = hub.addUser('friend');
      final dm = hub.addChannel(members: [me, friend]);
      me.dms.add({
        'id': dm,
        'type': 1,
        'recipients': [
          {'id': friend.id, 'username': 'friend'},
        ],
      });
      hub.post(dm, friend, 'hi from friend');
      return (hub, me);
    }

    Future<MessengerController> launch(
      FakeDiscord hub, {
      _MemoryVaultStore? vault,
      bool createIdentity = true,
    }) async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        vaultStore: vault,
        createIdentity: createIdentity,
        displayName: 'Alice',
        discordNetwork: hub.network,
      );
      return controller;
    }

    test(
      'stays off until accepted, then follows the mode and Online',
      () async {
        final (hub, me) = seeded();
        final user = hub.addUser('x');
        final vault = _MemoryVaultStore();
        final alice = await launch(hub, vault: vault);
        await expectLater(
          alice.discord.enable(user.id, acceptedRisk: false),
          throwsStateError,
        );
        expect(hub.calls, isEmpty);
        await alice.discord.enable(me.id, acceptedRisk: true);
        expect(alice.discord.client!.signedIn, isTrue);
        // The carrier did not start and nothing was posted by the client.
        expect(alice.discordChannel, isNull);
        final original = alice.identity!.deviceId;
        alice.dispose();

        final again = await launch(hub, vault: vault, createIdentity: false);
        addTearDown(again.dispose);
        expect(again.identity!.deviceId, original);
        await until('restart', () => again.discord.client?.signedIn ?? false);

        // Creating another Conest identity in the same vault keeps the
        // accepted external profile, but retires the prior session.
        final before = again.discord.client!;
        await again.createIdentity(displayName: 'Alice');
        expect(again.identity!.deviceId, isNot(original));
        expect(before.signedIn, isFalse);
        await until(
          'new identity',
          () => again.discord.client?.signedIn ?? false,
        );
        expect(again.discord.client, isNot(same(before)));
        expect(again.discord.client!.selfId, me.id);
        await again.updateGlobalConnectivity(
          again.identity!.connectivity.copyWith(onlineEnabled: false),
        );
        await until('offline', () => again.discord.client == null);
        await again.updateGlobalConnectivity(
          again.identity!.connectivity.copyWith(onlineEnabled: true),
        );
        await until('online', () => again.discord.client?.signedIn ?? false);
        // Discord-only mode keeps it running with Conest dormant.
        await again.setAppMode(AppMode.discordOnly);
        expect(again.conestActive, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(again.discord.client?.signedIn, isTrue);
        await again.setAppMode(AppMode.xmppOnly);
        await until('XMPP only', () => again.discord.client == null);
        await again.setAppMode(AppMode.conest);
        await until('Conest', () => again.discord.client?.signedIn ?? false);
      },
    );

    testWidgets(
      'Discord local list loads visible rows and searches loaded titles only',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final (hub, me) = seeded();
        final firstGuild = hub.newId();
        final secondGuild = hub.newId();
        me.guilds[firstGuild] = 'Orchard';
        me.guilds[secondGuild] = 'Lantern';
        final channelId = hub.addChannel(members: [me]);
        me.guildChannels[firstGuild] = [
          {'id': channelId, 'name': 'Night shift', 'type': 0},
        ];
        me.guildChannels[secondGuild] = [
          {'id': hub.newId(), 'name': 'Night patrol', 'type': 0},
        ];
        late MessengerController alice;
        await tester.runAsync(() async {
          alice = await launch(hub);
          await alice.discord.enable(me.id, acceptedRisk: true);
        });
        addTearDown(alice.dispose);
        Widget home({bool search = true}) => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DiscordChatList(
              controller: alice,
              client: alice.discord.client!,
              canaryFeatures: search,
            ),
          ),
        );
        final field = find.byKey(const ValueKey('discord-list-search'));
        await tester.pumpWidget(home(search: false));
        expect(field, findsNothing);
        expect(find.text('friend'), findsOneWidget);
        await tester.pumpWidget(home());
        await tester.tap(find.text('Orchard'));
        await tester.pumpAndSettle();
        expect(find.text('#Night shift'), findsOneWidget);
        await tester.tap(find.text('Orchard'));
        await tester.pumpAndSettle();
        expect(find.text('#Night shift'), findsNothing);
        final count = hub.calls.length;
        await tester.enterText(field, '  niGht  ');
        await tester.pumpAndSettle();
        expect(find.text('#Night shift'), findsOneWidget);
        expect(find.text('#Night patrol'), findsNothing);
        expect(find.text('Lantern'), findsNothing);
        expect(find.text('Orchard'), findsOneWidget);
        final stale = tester
            .widget<ListTile>(find.widgetWithText(ListTile, '#Night shift'))
            .onTap!;
        await tester.enterText(field, 'lanTern');
        await tester.pumpAndSettle();
        stale();
        expect(find.text('Lantern'), findsOneWidget);
        expect(find.text('Orchard'), findsNothing);
        await tester.enterText(field, 'no matches here');
        await tester.pumpAndSettle();
        expect(find.byType(ListTile), findsNothing);
        await tester.enterText(field, 'frie');
        await tester.pumpAndSettle();
        expect(find.text('friend'), findsOneWidget);
        expect(hub.calls.length, count);
        var owner = true;
        final row = DiscordChatSource(
          alice,
          ownerCurrent: () => owner,
        ).chats().single;
        final context = tester.element(field);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        row.open(context);
        await tester.pumpAndSettle();
        expect(find.byType(DiscordChannelScreen), findsNothing);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(),
          ),
        );
        await tester.pumpAndSettle();
        row.open(context);
        await tester.pumpAndSettle();
        expect(find.byType(DiscordChannelScreen), findsNothing);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
        row.open(context);
        owner = false;
        await tester.pumpAndSettle();
        expect(find.byType(DiscordChannelScreen), findsNothing);
        expect(hub.calls.length, count);
        expect(find.byType(BackButton), findsOneWidget);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
        final staleDm = tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'friend'))
            .onTap!;
        await tester.runAsync(
          () => alice.discord.enable(me.id, acceptedRisk: true),
        );
        final after = hub.calls.length;
        staleDm();
        await tester.pumpWidget(home());
        await tester.pumpAndSettle();
        expect(hub.calls.length, after);
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(find.byType(DiscordChannelScreen), findsNothing);
        expect(find.text('#Night shift'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Discord local list bounds visible work and cancels older searches',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        tester.view.physicalSize = const Size(320, 540);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final (hub, me) = seeded();
        for (var i = 1; i < 1000; i++) {
          me.dms.add({'id': hub.newId(), 'name': 'Contact $i', 'type': 1});
        }
        for (var i = 0; i < 200; i++) {
          final server = hub.newId();
          me.guilds[server] = 'Server $i';
          if (i < 10) {
            me.guildChannels[server] = [
              for (var j = 0; j < 1000; j++)
                {'id': hub.newId(), 'name': 'Channel $i:$j', 'type': 0},
            ];
          }
        }
        late MessengerController alice;
        await tester.runAsync(() async {
          alice = await launch(hub);
          await alice.discord.enable(me.id, acceptedRisk: true);
          for (final id in me.guildChannels.keys) {
            await alice.discord.client!.loadChannels(id);
          }
        });
        addTearDown(alice.dispose);
        final client = alice.discord.client!;
        final reads = _ReadCountList(client.dms);
        client.dms = reads;
        final before = hub.calls.length;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('ar'),
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
                child: DiscordChatList(
                  controller: alice,
                  client: client,
                  canaryFeatures: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(reads.reads, greaterThan(0));
        expect(reads.reads, lessThan(40));
        expect(find.byType(ListTile).evaluate().length, lessThan(20));
        final field = find.byKey(const ValueKey('discord-list-search'));
        await tester.enterText(field, 'channel');
        await tester.pump();
        await tester.enterText(field, '#channel 9:999');
        await tester.pumpAndSettle();
        expect(find.text('#Channel 9:999'), findsOneWidget);
        expect(find.text('#Channel 1:999'), findsNothing);
        expect(find.text('Server 9'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.clear));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(hub.calls.length, before);
        await tester.enterText(field, 'server 9');
        await tester.pumpAndSettle();
        expect(find.text('#Channel 9:0'), findsNothing);
        final oldGuild = tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Server 9'))
            .onTap!;
        await tester.tap(find.text('Server 9'));
        await tester.pumpAndSettle();
        expect(hub.calls.length, before + 1);
        expect(tester.widget<TextField>(field).controller!.text, 'server 9');
        expect(find.text('#Channel 9:0'), findsOneWidget);
        expect(find.byType(ListTile).evaluate().length, lessThan(20));
        me.guilds.remove(me.guildChannels.keys.last);
        await client.refreshLists();
        await tester.pumpAndSettle();
        final refreshed = hub.calls.length;
        oldGuild();
        await tester.pumpAndSettle();
        expect(hub.calls.length, refreshed);
        expect(find.text('#Channel 9:0'), findsNothing);
        expect(find.text('Server 9'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    final composer = find.byKey(const ValueKey('discord-composer'));
    final sendButton = find.byKey(const ValueKey('discord-send'));

    Future<MessengerController> openChannel(
      WidgetTester tester,
      FakeDiscord hub,
      FakeDiscordAccount me, {
      String title = 'friend',
      String? guild,
    }) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      late MessengerController controller;
      await tester.runAsync(() async {
        controller = await launch(hub);
        await controller.discord.enable(me.id, acceptedRisk: true);
      });
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DiscordChatList(
              controller: controller,
              client: controller.discord.client!,
            ),
          ),
        ),
      );
      if (guild != null) {
        await tester.tap(find.text(guild));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      return controller;
    }

    testWidgets(
      'Discord group DM retires only after a complete list drops it',
      (tester) async {
        final (hub, me) = seeded();
        me.dms.single['type'] = 3;
        final controller = await openChannel(tester, hub, me);
        final client = controller.discord.client!;
        final live = me.dms.single;
        await tester.enterText(composer, 'keep this group draft');

        // A newly parsed instance with the same ID still refers to this chat.
        live['name'] = 'renamed group';
        await client.refreshLists();
        await tester.pumpAndSettle();
        expect(find.text('keep this group draft'), findsOneWidget);

        // A Discord failure leaves the last completed lists in place.
        me.dms.clear();
        hub.hold = (method, path) async {
          if (path == '/users/@me/channels') {
            throw DiscordException(path, 503, 'Unavailable');
          }
        };
        await expectLater(
          client.refreshLists(),
          throwsA(isA<DiscordException>()),
        );
        hub.hold = null;
        await tester.pumpAndSettle();
        expect(find.text('keep this group draft'), findsOneWidget);

        // A page at the app's cap cannot prove absence, even when valid.
        for (var i = 0; i < 1000; i++) {
          me.dms.add({'id': hub.newId(), 'name': 'DM $i', 'type': 1});
        }
        await client.refreshLists();
        await tester.pumpAndSettle();
        expect(find.text('keep this group draft'), findsOneWidget);

        me.dms
          ..clear()
          ..add({'type': 3});
        await client.refreshLists();
        await tester.pumpAndSettle();
        expect(find.text('keep this group draft'), findsOneWidget);

        final send = tester.widget<IconButton>(sendButton).onPressed!;
        final older = tester
            .widget<TextButton>(
              find.byKey(const ValueKey('discord-load-older')),
            )
            .onPressed!;
        me.dms.clear();
        me.channelIds.remove(live['id']);
        await client.refreshLists();
        final count = hub.calls.length;
        send();
        older();
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        expect(composer, findsNothing);
        expect(find.text('hi from friend'), findsNothing);
        expect(find.text('keep this group draft'), findsNothing);
        expect(controller.discord.client, same(client));
        expect(hub.calls.length, count);
        expect(me.sent, isEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final removeServer in [false, true]) {
      testWidgets(
        'Discord open channel retires when its ${removeServer ? 'server' : 'channel'} is removed',
        (tester) async {
          final (hub, me) = seeded();
          final server = hub.newId();
          final channel = hub.addChannel(members: [me]);
          me.guilds[server] = 'Server';
          me.guildChannels[server] = [
            {'id': channel, 'name': 'General', 'type': 0},
          ];
          hub.post(channel, me, 'cached server message');
          final controller = await openChannel(
            tester,
            hub,
            me,
            title: '#General',
            guild: 'Server',
          );
          final client = controller.discord.client!;
          expect(find.text('cached server message'), findsOneWidget);
          await tester.enterText(
            composer,
            'keep while the server is available',
          );

          await client.loadChannels(server);
          await tester.pumpAndSettle();
          expect(
            find.text('keep while the server is available'),
            findsOneWidget,
          );

          if (removeServer) {
            me.guilds.remove(server);
            // Until the second half of a list refresh succeeds, keep the
            // previous snapshot even if a message update arrives meanwhile.
            final hold = Completer<void>();
            hub.hold = (method, path) async {
              if (path != '/users/@me/channels') return;
              await hold.future;
              throw DiscordException(path, 503, 'Unavailable');
            };
            final failed = expectLater(
              client.refreshLists(),
              throwsA(isA<DiscordException>()),
            );
            await tester.pump(const Duration(seconds: 3));
            expect(
              find.text('keep while the server is available'),
              findsOneWidget,
            );
            hold.complete();
            await failed;
            hub.hold = null;
            me.channelIds.remove(channel);
            await client.refreshLists();
          } else {
            // A type the list does not display can still identify this row.
            me.guildChannels[server]!.single['type'] = 2;
            await client.loadChannels(server);
            await tester.pumpAndSettle();
            expect(composer, findsOneWidget);

            final voice = {'id': hub.newId(), 'name': 'Voice', 'type': 2};
            me.guildChannels[server] = [voice, voice];
            await client.loadChannels(server);
            await tester.pumpAndSettle();
            expect(composer, findsOneWidget);

            // One valid unsupported row cannot explain away the absence.
            me.guildChannels[server] = [voice];
            me.channelIds.remove(channel);
            await client.loadChannels(server);
          }

          final count = hub.calls.length;
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 5));
          expect(composer, findsNothing);
          expect(find.text('cached server message'), findsNothing);
          expect(hub.calls.length, count);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'Discord list removal retires a channel before a held load can subscribe',
      (tester) async {
        final (hub, me) = seeded();
        final gate = Completer<void>();
        hub.hold = (method, path) async {
          if (path.endsWith('/messages')) await gate.future;
        };
        final controller = await openChannel(tester, hub, me);
        final loads = hub.calls.where((line) => line.endsWith('/messages'));
        expect(loads, hasLength(1));
        expect(composer, findsOneWidget);
        me.dms.clear();
        await controller.discord.client!.refreshLists();
        // The already issued read may finish even after the list loses the row.
        gate.complete();
        await tester.pumpAndSettle();
        expect(loads, hasLength(1));
        expect(composer, findsNothing);
        expect(find.text('hi from friend'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Discord open channel never sends an old draft through a replacement',
      (tester) async {
        final (hub, me) = seeded();
        final controller = await openChannel(tester, hub, me);
        await tester.enterText(composer, 'old draft');
        final send = tester.widget<IconButton>(sendButton).onPressed!;
        await tester.runAsync(
          () => controller.discord.enable(me.id, acceptedRisk: true),
        );
        send();
        await tester.pumpAndSettle();
        expect(me.sent, isEmpty);
        expect(composer, findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
    );

    Future<void> menu(WidgetTester tester, FakeDiscord hub) async {
      await tester.longPress(
        find.descendant(
          of: find.byKey(
            ValueKey(
              'discord-message-${hub.channels.values.single.single["id"]}',
            ),
          ),
          matching: find.text('friend'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('discord-reply')), findsOneWidget);
    }

    testWidgets('Discord first history read distinguishes failure from empty', (
      tester,
    ) async {
      final (hub, me) = seeded();
      hub.channels.values.single.clear();
      final gate = Completer<void>();
      hub.hold = (method, path) async {
        if (!path.endsWith('/messages')) return;
        await gate.future;
        throw DiscordException(path, 503, 'Unavailable');
      };
      await openChannel(tester, hub, me);
      expect(find.text('Loading…'), findsOneWidget);
      expect(find.text('No messages yet'), findsNothing);

      gate.complete();
      await tester.pumpAndSettle();
      final retry = find.widgetWithText(TextButton, 'Retry loading messages');
      expect(retry, findsOneWidget);
      expect(find.text('No messages yet'), findsNothing);

      hub.hold = null;
      me.historyReplies.add({'unexpected': 'response'});
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(retry, findsOneWidget);
      expect(find.text('No messages yet'), findsNothing);

      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(retry, findsNothing);
      expect(find.text('No messages yet'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets(
      'Discord retries history without losing a cached reply or starting a hidden watch',
      (tester) async {
        final (hub, me) = seeded();
        await openChannel(tester, hub, me);
        await tester.pageBack();
        await tester.pumpAndSettle();
        hub.hold = (method, path) async {
          if (path.endsWith('/messages')) {
            throw DiscordException(path, 503, 'Unavailable');
          }
        };
        await tester.tap(find.text('friend'));
        await tester.pumpAndSettle();
        expect(find.text('hi from friend'), findsOneWidget);
        await menu(tester, hub);
        await tester.tap(find.byKey(const ValueKey('discord-reply')));
        await tester.pumpAndSettle();
        await tester.enterText(composer, 'first draft');

        final retry = tester
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Retry loading messages'),
            )
            .onPressed!;
        final gate = Completer<void>();
        hub.hold = (method, path) async {
          if (path.endsWith('/messages')) await gate.future;
        };
        final reads = hub.calls.where((line) => line.endsWith('/messages'));
        final before = reads.length;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        retry();
        expect(reads, hasLength(before));

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        retry();
        retry();
        expect(reads, hasLength(before + 1));
        await tester.pump();
        await tester.enterText(composer, 'newer draft');
        final context = tester.element(composer);
        unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(),
          ),
        );
        await tester.pumpAndSettle();
        gate.complete();
        await tester.pumpAndSettle();
        expect(reads, hasLength(before + 1));
        Navigator.of(context).pop();
        await tester.pumpAndSettle();

        final refresh = find.widgetWithText(TextButton, 'Refresh');
        expect(refresh, findsOneWidget);
        expect(find.text('Retry loading messages'), findsNothing);
        expect(
          tester.widget<TextField>(composer).controller!.text,
          'newer draft',
        );
        expect(find.text('hi from friend'), findsNWidgets(2));
        hub.hold = null;
        await tester.tap(refresh);
        await tester.pumpAndSettle();
        expect(refresh, findsNothing);
        expect(reads, hasLength(before + 3));
        await tester.pump(const Duration(seconds: 3));
        expect(reads, hasLength(before + 4));
        expect(
          tester.widget<TextField>(composer).controller!.text,
          'newer draft',
        );
        expect(find.text('hi from friend'), findsNWidgets(2));
        expect(me.sent, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'Discord open channel stops watching and omits unissued refresh on pop',
      (tester) async {
        final (hub, me) = seeded();
        final controller = await openChannel(tester, hub, me);
        final gate = Completer<void>();
        hub.hold = (method, path) async {
          if (method == 'PUT') await gate.future;
        };
        await menu(tester, hub);
        await tester.tap(find.text('👍'));
        await tester.pumpAndSettle();
        expect(hub.calls.last, contains('/reactions/'));
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.byType(DiscordChannelScreen), findsNothing);
        final before = hub.calls.length;
        gate.complete();
        await tester.pump(const Duration(seconds: 5));
        expect(controller.discord.client, isNotNull);
        expect(me.sent.single.content, startsWith('REACT '));
        expect(hub.calls.length, before);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Discord open channel retires when only the initiating view changes',
      (tester) async {
        final (hub, me) = seeded();
        final controller = await openChannel(tester, hub, me);
        await tester.enterText(composer, 'old view');
        final send = tester.widget<IconButton>(sendButton).onPressed!;
        final screen = tester.widget<DiscordChannelScreen>(
          find.byType(DiscordChannelScreen),
        );
        screen.view!.value = Object();
        final count = hub.calls.length;
        send();
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        expect(controller.discord.client, isNotNull);
        expect(hub.calls.length, count);
        expect(composer, findsNothing);
        expect(me.sent, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Discord open channel refuses stale send, history and menu after client replacement',
      (tester) async {
        final (hub, me) = seeded();
        final controller = await openChannel(tester, hub, me);
        await tester.enterText(composer, 'prior draft');
        final send = tester.widget<IconButton>(sendButton).onPressed!;
        final older = tester
            .widget<TextButton>(
              find.byKey(const ValueKey('discord-load-older')),
            )
            .onPressed!;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        send();
        older();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await menu(tester, hub);
        send();
        older();
        await tester.pump();
        expect(me.sent, isEmpty);
        await tester.runAsync(
          () => controller.discord.enable(me.id, acceptedRisk: true),
        );
        final calls = hub.calls.length;
        send();
        older();
        await tester.tap(find.text('👍'));
        await tester.pumpAndSettle();
        expect(hub.calls.length, calls);
        expect(me.sent, isEmpty);
        expect(composer, findsNothing);
        expect(find.text('prior draft'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'Discord open channel retains changed draft over held completion and normal refresh',
      (tester) async {
        final (hub, me) = seeded();
        final controller = await openChannel(tester, hub, me);
        await controller.discord.client!.refreshLists();
        await tester.pumpAndSettle();
        final gate = Completer<void>();
        hub.hold = (method, path) async {
          if (method == 'POST') await gate.future;
        };
        await tester.enterText(composer, 'first');
        await tester.tap(sendButton);
        await tester.pump();
        await tester.enterText(composer, 'later');
        gate.complete();
        await tester.pumpAndSettle();
        expect(me.sent.single.content, 'first');
        expect(tester.widget<TextField>(composer).controller!.text, 'later');
        await tester.tap(sendButton);
        await tester.pumpAndSettle();
        expect(me.sent.last.content, 'later');
        expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'Discord open channel retires before a held load can subscribe',
      (tester) async {
        final (hub, me) = seeded();
        final gate = Completer<void>();
        hub.hold = (method, path) async {
          if (path.endsWith('/messages')) await gate.future;
        };
        final controller = await openChannel(tester, hub, me);
        expect(
          hub.calls.where((line) => line.endsWith('/messages')),
          hasLength(1),
        );
        await controller.discord.stop();
        gate.complete();
        await tester.pumpAndSettle();
        expect(composer, findsNothing);
        expect(
          hub.calls.where((line) => line.endsWith('/messages')),
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('the panel warns first and the chat list opens a DM', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final (hub, me) = seeded();
      late MessengerController alice;
      await tester.runAsync(() async => alice = await launch(hub));
      addTearDown(alice.dispose);
      Widget host(Widget child) => MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: SingleChildScrollView(child: child)),
      );
      await tester.pumpWidget(host(DiscordClientPanel(controller: alice)));
      expect(find.byKey(const ValueKey('discord-token-field')), findsNothing);
      final connect = find.byKey(const ValueKey('discord-enable'));
      final accept = find.byKey(const ValueKey('discord-accept-risk'));
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(find.textContaining('unofficial third-party'), findsOneWidget);
      expect(find.textContaining('compatibility can change'), findsOneWidget);
      expect(find.textContaining('restrictions or suspension'), findsOneWidget);
      expect(hub.calls, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(accept, findsNothing);
      expect(hub.calls, isEmpty);
      expect(alice.discord.enabled, isFalse);
      await tester.tap(connect);
      await tester.pumpAndSettle();
      await alice.discord.stop();
      await tester.tap(accept);
      await tester.pumpAndSettle();
      expect(
        hub.calls,
        isEmpty,
        reason: 'Consent belonged to a retired session',
      );
      await tester.tap(connect);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('discord-accept-risk')));
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.byKey(const ValueKey('discord-signed-in')), findsOneWidget);

      final client = alice.discord.client!;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DiscordChatList(controller: alice, client: client),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('friend'));
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('hi from friend'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('discord-composer')),
        'hello back',
      );
      await tester.tap(find.byKey(const ValueKey('discord-send')));
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.text('hello back'), findsOneWidget);
      expect(me.sent.single.content, 'hello back');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });
  });
}
