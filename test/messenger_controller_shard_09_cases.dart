part of 'messenger_controller_test.dart';

void registerMessengerControllerShard09() {
  group('Cold mode', () {
    Future<(MessengerController, MessengerController, _InProcessIrohNetwork)>
    coldPair() async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      for (final controller in [alice, bob]) {
        controller.coldModeForTesting
          ..lingerAfterSend = const Duration(milliseconds: 400)
          ..holdAfterWake = const Duration(milliseconds: 400);
      }
      return (alice, bob, network);
    }

    bool irohUp(MessengerController controller) =>
        controller.coldTransports.any((t) => t.id == 'iroh' && t.up);

    test(
      'idle transports are stopped, the relay push is not among them',
      () async {
        final (alice, _, _) = await coldPair();
        expect(alice.coldModeActive, isFalse);
        expect(irohUp(alice), isTrue);
        await alice.setEnergyBudget(EnergyBudgetSetting.cold);
        expect(alice.coldModeActive, isTrue);
        // (Telling the contacts wakes a route briefly without a warm relay.)
        await _waitForIroh(
          () => !irohUp(alice),
          timeout: const Duration(seconds: 6),
        );
        // The relay's live connection is not something cold mode can stop.
        expect(
          alice.coldTransports.map((t) => t.id),
          everyElement(isNot(anyOf('conestRelay', 'telegram', 'discord'))),
        );
        await alice.setEnergyBudget(EnergyBudgetSetting.balanced);
        expect(alice.coldModeActive, isFalse);
        expect(irohUp(alice), isTrue);
      },
    );

    test('a send wakes the routes it needs and they go cold after the '
        'linger', () async {
      final (alice, bob, _) = await coldPair();
      await alice.setEnergyBudget(EnergyBudgetSetting.cold);
      await _waitForIroh(
        () => !irohUp(alice),
        timeout: const Duration(seconds: 6),
      );
      await alice.sendMessage(contact: alice.contacts.single, body: 'wake');
      expect(irohUp(alice), isTrue);
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'wake');
      }, reason: 'the message did not arrive');
      await _waitForIroh(
        () => !irohUp(alice),
        reason: 'the route stayed up after the linger',
        timeout: const Duration(seconds: 6),
      );
    });

    test('a transport set to always on stays up', () async {
      final (alice, _, _) = await coldPair();
      final prefs = alice.identity!.connectivity.copyWith(
        energyBudget: EnergyBudgetSetting.cold,
        coldTransportModes: {'iroh': ColdTransportMode.alwaysOn},
      );
      await alice.updateGlobalConnectivity(prefs);
      expect(alice.coldModeActive, isTrue);
      expect(irohUp(alice), isTrue);
    });

    test(
      'a refresh wakes the transports, polls, and stops them again',
      () async {
        final (alice, bob, _) = await coldPair();
        await bob.setEnergyBudget(EnergyBudgetSetting.cold);
        expect(bob.coldLastCheckedAt, isNotNull);
        final before = bob.coldLastCheckedAt!;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await alice.sendMessage(contact: alice.contacts.single, body: 'later');
        await bob.refreshNow();
        expect(bob.coldLastCheckedAt!.isAfter(before), isTrue);
        expect(
          bob
              .messagesFor(alice.identity!.deviceId)
              .any((m) => m.body == 'later'),
          isTrue,
        );
        await _waitForIroh(
          () => !irohUp(bob),
          reason: 'it stayed awake after the refresh',
          timeout: const Duration(seconds: 6),
        );
      },
    );

    test('in the background a cold device keeps its relay connection: a '
        'message and a call invite arrive at once', () async {
      final relay = _FakeRelayClient();
      final network = _InProcessIrohNetwork();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: _VoiceRecordingBridge(),
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        enableLongPoll: true,
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        platformBridge: _VoiceRecordingBridge(),
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await _waitForIroh(
        () => bob.contacts.single.featureCapabilities.contains(
          ApplicationCapability.voiceCallsV1,
        ),
      );
      await alice.setEnergyBudget(EnergyBudgetSetting.cold);
      alice.setAppForegroundState(false);
      // Nothing direct gets through: the relay carries both.
      network.blockedPairs.add((
        bob.identity!.irohEndpointId!,
        alice.identity!.irohEndpointId!,
      ));
      expect(alice.coldModeActive, isTrue);
      expect(alice.longPollRunningForTesting, isTrue);
      final aliceId = alice.identity!.deviceId;
      await bob.sendMessage(contact: bob.contacts.single, body: 'ring ring');
      await _waitForIroh(
        () => alice
            .messagesFor(bob.identity!.deviceId)
            .any((m) => m.body == 'ring ring'),
        reason: 'the message waited for the next check',
        timeout: const Duration(seconds: 6),
      );
      await bob.voiceCallService!.startOutgoing(alice.identity!.deviceId);
      await _waitForIroh(
        () => alice.voiceCallService!.active != null,
        reason: 'the call invite waited for the next check',
        timeout: const Duration(seconds: 6),
      );
      expect(aliceId, isNotEmpty);
    });

    test('--debug-power sets the explicit power setting, and nothing without '
        'it', () {
      DebugRunRequest? request(List<String> extra) => DebugRunRequest.fromArgs([
        '--debug-run=burst',
        '--debug-name=lab',
        ...extra,
      ]);
      expect(request(const [])!.power, isNull);
      for (final setting in EnergyBudgetSetting.values) {
        expect(request(['--debug-power=${setting.name}'])!.power, setting);
      }
      expect(request(const ['--debug-power=nonsense'])!.power, isNull);
    });

    test('a fresh phone started with --debug-power=balanced is not cold after '
        'creating its identity, and an explicit cold stays cold', () async {
      for (final (setting, cold) in [
        (EnergyBudgetSetting.balanced, false),
        (EnergyBudgetSetting.cold, true),
      ]) {
        final policy = EnergyPolicy(
          source: _MutablePower(
            const PowerState(hasBattery: true, charging: false),
          ),
          isPhone: true,
        );
        final phone = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Phone',
          energyPolicy: policy,
          createIdentity: false,
        );
        addTearDown(phone.dispose);
        // What a lab run does first, before the identity exists.
        phone.initialEnergyBudget = setting;
        await phone.createIdentity(displayName: 'Phone');
        expect(phone.identity!.connectivity.energyBudget, setting);
        await phone.setUserMode(UserMode.advanced);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(phone.coldModeActive, cold, reason: setting.name);
      }
    });

    test('a fresh phone with the Automatic default creates its identity and '
        'is cold afterwards', () async {
      final policy = EnergyPolicy(
        source: _MutablePower(
          const PowerState(hasBattery: true, charging: false),
        ),
        isPhone: true,
      );
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        energyPolicy: policy,
        localRelayNode: LocalRelayNode(),
        lanDirectChannel: HttpLanDirectChannel(),
        transportRegistryFactory: _InProcessIrohNetwork().registry,
        enableLongPoll: true,
      ).timeout(const Duration(seconds: 20));
      addTearDown(alice.dispose);
      expect(alice.hasIdentity, isTrue);
      // While the new identity is still choosing how the app looks, nothing
      // is stopped under the setup.
      expect(alice.needsUserModeChoice, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(alice.coldModeActive, isFalse);
      await alice.setUserMode(UserMode.advanced);
      await _waitForIroh(
        () => alice.coldModeActive,
        reason: 'cold mode did not start',
        timeout: const Duration(seconds: 6),
      );
      // What a lab run does next: an invite for the other devices.
      final invite = await alice.buildInvite().timeout(
        const Duration(seconds: 20),
      );
      expect(invite.encodePayload(), isNotEmpty);
    });

    test(
      'with checks only on request, a failed message is still retried',
      () async {
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(
            energyBudget: EnergyBudgetSetting.cold,
            coldWakeMinutes: 0,
          ),
        );
        alice.coldModeForTesting.retryEvery = const Duration(milliseconds: 150);
        relay.shouldFailStore = (_, _, _, _, _) => true;
        await alice.sendMessage(
          contact: alice.contacts.single,
          body: 'retry me',
        );
        relay.shouldFailStore = null;
        final aliceId = alice.identity!.deviceId;
        await _waitForIroh(
          () {
            unawaited(bob.pollNow());
            return bob.messagesFor(aliceId).any((m) => m.body == 'retry me');
          },
          reason: 'nothing retried it',
          timeout: const Duration(seconds: 25),
        );
        // Each retry wake waits longer than the one before; a new message
        // starts over.
        expect(alice.coldRetryRoundForTesting, greaterThanOrEqualTo(1));
        await alice.sendMessage(contact: alice.contacts.single, body: 'new');
        expect(alice.coldRetryRoundForTesting, 0);
      },
    );

    test('only a transfer that moved bytes lately holds a route', () async {
      var now = DateTime.now().toUtc();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      expect(alice.coldInUseForTesting('iroh'), isFalse);
      alice.noteTransferMovedForTesting();
      expect(alice.coldInUseForTesting('iroh'), isTrue);
      expect(alice.coldInUseForTesting('lan'), isTrue);
      // Carriers are never held by a transfer.
      expect(alice.coldInUseForTesting('nostr'), isFalse);
      now = now.add(const Duration(seconds: 61));
      expect(alice.coldInUseForTesting('iroh'), isFalse);
    });

    test('a call that cannot be made does not wake Iroh', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: _VoiceRecordingBridge(),
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      alice.coldModeForTesting.lingerAfterSend = const Duration(
        milliseconds: 300,
      );
      await alice.updateExperimentalVoiceCallsEnabled(false);
      await alice.setEnergyBudget(EnergyBudgetSetting.cold);
      // Telling the contacts wakes Iroh briefly (no warm relay here).
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await _waitForIroh(
        () => !alice.coldTransports.any((t) => t.id == 'iroh' && t.up),
        timeout: const Duration(seconds: 6),
      );
      await expectLater(
        alice.voiceCallService!.startOutgoing(bob.identity!.deviceId),
        throwsA(anything),
      );
      expect(alice.coldTransports.any((t) => t.id == 'iroh' && t.up), isFalse);
    });

    test(
      'a receipt wakes no route while the relay connection is warm',
      () async {
        final relay = _FakeRelayClient();
        final network = _InProcessIrohNetwork();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          transportRegistryFactory: network.registry,
          enableLongPoll: true,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          transportRegistryFactory: network.registry,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.setEnergyBudget(EnergyBudgetSetting.cold);
        await _waitForIroh(
          () => !alice.coldTransports.any((t) => t.id == 'iroh' && t.up),
          reason: 'iroh stayed up',
          timeout: const Duration(seconds: 6),
        );
        expect(alice.longPollRunningForTesting, isTrue);
        await bob.sendMessage(contact: bob.contacts.single, body: 'hi');
        await _waitForIroh(
          () => alice
              .messagesFor(bob.identity!.deviceId)
              .any((m) => m.body == 'hi'),
          reason: 'hi never arrived',
          timeout: const Duration(seconds: 6),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          alice.coldTransports.any((t) => t.id == 'iroh' && t.up),
          isFalse,
          reason: 'answering woke Iroh',
        );
      },
    );

    test('plugging a laptop in or out changes Automatic', () async {
      final source = _MutablePower(
        const PowerState(hasBattery: true, charging: false),
      );
      final policy = EnergyPolicy(source: source, isPhone: false);
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        energyPolicy: policy,
      );
      addTearDown(alice.dispose);
      await alice.setUserMode(UserMode.advanced);
      await alice.syncColdMode();
      expect(alice.coldModeActive, isTrue);
      source.state = const PowerState(hasBattery: true, charging: true);
      await policy.refresh(force: true);
      await _waitForIroh(() => !alice.coldModeActive);
      source.state = const PowerState(hasBattery: true, charging: false);
      await policy.refresh(force: true);
      await _waitForIroh(() => alice.coldModeActive);
    });

    testWidgets('the chat list says when it last looked and offers a '
        'refresh; the settings list the routes', (tester) async {
      late MessengerController alice;
      await tester.runAsync(() async {
        final (a, _, _) = await coldPair();
        alice = a;
      });
      DateTime now = DateTime.now();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ColdModeBanner(controller: alice, now: () => now),
                ColdModeSettings(controller: alice, busy: false),
              ],
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey('cold-mode-banner')), findsNothing);
      await tester.runAsync(() async {
        await alice.setEnergyBudget(EnergyBudgetSetting.cold);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(find.text('Cold mode · checked just now'), findsOneWidget);
      now = now.add(const Duration(minutes: 3));
      await tester.runAsync(() async {
        await alice.refreshNow();
        await Future<void>.delayed(const Duration(milliseconds: 600));
      });
      await tester.pump();
      expect(find.textContaining('Cold mode · checked'), findsOneWidget);
      expect(find.byKey(const ValueKey('cold-mode-iroh')), findsOneWidget);
      expect(find.byKey(const ValueKey('cold-wake-minutes')), findsOneWidget);
    });

    test('a contact told that this device is cold stops trying its direct '
        'routes and uses a storing one', () async {
      final (alice, bob, network) = await coldPair();
      await bob.setEnergyBudget(EnergyBudgetSetting.cold);
      final bobId = bob.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.peerIsColdForTesting(bobId);
      }, reason: 'Alice was not told');
      await _waitForIroh(
        () => !irohUp(bob),
        reason: 'Bob stayed awake',
        timeout: const Duration(seconds: 6),
      );
      // The first message finds Bob asleep and goes by the relay.
      await alice.sendMessage(contact: alice.contacts.single, body: 'one');
      await _waitForIroh(
        () => alice.coldDirectSkippedForTesting(bobId),
        reason: 'the direct routes were still tried',
      );
      await _waitForIroh(() {
        unawaited(bob.refreshNow());
        return bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'one');
      }, reason: 'the relay did not carry the first message');
      final aliceEndpoint = alice.identity!.irohEndpointId!;
      final attempts = network.sendAttempts[aliceEndpoint];
      await alice.sendMessage(contact: alice.contacts.single, body: 'two');
      await _waitForIroh(() {
        unawaited(bob.refreshNow());
        return bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'two');
      }, reason: 'the relay did not carry the second message');
      expect(
        network.sendAttempts[aliceEndpoint],
        attempts,
        reason: 'a sleeping contact was dialed again',
      );
    });
  });

  group('Linking a device that already has data', () {
    Future<(MessengerController, MessengerController, MessengerController)>
    make3(List<String> names, {VaultStore? bobVault}) async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final list = <MessengerController>[];
      for (final name in names) {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          vaultStore: name == 'Bob' ? bobVault : null,
          transportRegistryFactory: network.registry,
        );
        addTearDown(controller.dispose);
        list.add(controller);
      }
      return (list[0], list[1], list[2]);
    }

    Future<void> link(
      MessengerController existing,
      MessengerController added,
      List<MessengerController> others, {
      bool leaveAccount = false,
      LinkChoice? choice,
    }) async {
      final qr = await added.startLinkAsNewDevice(
        leaveCurrentAccount: leaveAccount,
      );
      await existing.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => added.linkCode != null && existing.linkCode != null,
        reason: 'the codes did not show',
      );
      await added.confirmLinkCode();
      await existing.confirmLinkCode();
      var chose = false;
      Object? failure;
      await _waitForIroh(() {
        for (final c in [existing, added, ...others]) {
          unawaited(c.pollNow());
        }
        if (added.linkState == LinkState.chooseData && !chose) {
          chose = true;
          added
              .completeLink(choice ?? const LinkChoice())
              .catchError((Object e) => failure = e);
        }
        return failure != null || added.linkState == LinkState.linked;
      }, reason: 'the device was not linked');
      expect(failure, isNull);
    }

    /// Both codes shown and confirmed on both sides; the new device is at the
    /// choice.
    Future<void> toTheChoice(
      MessengerController existing,
      MessengerController added,
      List<MessengerController> others,
    ) async {
      final qr = await added.startLinkAsNewDevice();
      await existing.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => added.linkCode != null && existing.linkCode != null,
        reason: 'the codes did not show',
      );
      await added.confirmLinkCode();
      await existing.confirmLinkCode();
      await _waitForIroh(() {
        for (final c in [existing, added, ...others]) {
          unawaited(c.pollNow());
        }
        return added.linkState == LinkState.chooseData;
      }, reason: 'the choice did not come');
    }

    test('a proven contact join keeps early deletions local through restart', () async {
      final vault = _MemoryVaultStore();
      final (alice, bob, phone) = await make3(
        ['Alice', 'Bob', 'Phone'],
        bobVault: vault,
      );
      await _pairControllers(alice, bob);
      await _pairControllers(phone, bob);
      final previous = phone.identity!.accountId;
      final phoneId = phone.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final aliceId = alice.identity!.deviceId;
      Future<RelayEnvelope> send(String kind, String id, String body) {
        final crypto = CryptoService(identityProvider: () => phone.identity!);
        return crypto.encryptPayloadEnvelope(
          kind: kind,
          messageId: id,
          conversationId: crypto.conversationIdFor(bobId),
          senderDeviceId: phoneId,
          senderAccountId: phone.identity!.accountId,
          recipientDeviceId: bobId,
          contact: phone.contactByDeviceId(bobId)!,
          plaintext: body,
        );
      }
      final early = await send(
        'message_delete', 'early-join', jsonEncode({'targetMessageId': 'gone'}),
      );
      expect(await bob.processEnvelopesForTesting([early]), 1);
      expect(vault._snapshot.directDeletionKeys, hasLength(1));
      await bob.processEnvelopesForTesting([
        await send('direct_message', 'unread', 'still new'),
      ]);
      expect(bob.unreadCountFor(phoneId), 1);
      await link(alice, phone, [bob]);
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).any((d) => d.deviceId == phoneId);
      });
      expect(bob.unreadCountFor(aliceId), 1);
      await bob.saveForUpdate();
      final frozen = vault._snapshot;
      final copy = VaultSnapshot.fromJson(
        jsonDecode(jsonEncode(frozen.captureForVaultWorker())) as Map<String, dynamic>,
      );
      expect(copy.directDeletionOrigins.values, [previous]);
      expect(copy.directDeletionOrigins, frozen.directDeletionOrigins);
      expect(copy.copyWith(clearIdentity: true).directDeletionOrigins, isEmpty);
      final chat = copy.conversations.singleWhere((c) => c.peerDeviceId == aliceId);
      final proof = copy.directDeletionOrigins.keys.single;
      expect(jsonEncode(chat.toJson()), isNot(contains(proof)));
      expect(jsonEncode(chat.messages.single.toJson(forSync: true)), isNot(contains(proof)));
      final disk = _MemoryVaultStore().._snapshot = copy;
      final restored = await _createController(
        displayName: 'Bob',
        relayClient: _FakeRelayClient(),
        createIdentity: false,
        vaultStore: disk,
      );
      addTearDown(restored.dispose);
      expect(restored.unreadCountFor(aliceId), 1);
      await restored.processEnvelopesForTesting([
        await send('direct_message', 'gone', 'must stay removed'),
        await send('direct_message', 'fresh', 'new chat row'),
      ]);
      final ids = restored.messagesFor(aliceId).map((row) => row.id);
      expect(ids, containsAll(['unread', 'fresh']));
      expect(ids, isNot(contains('gone')));
    });

    test('a contact both devices know keeps one chat with every message '
        'once, and this device\'s own alias for them', () async {
      final (alice, bob, phone) = await make3(['Alice', 'Bob', 'Phone']);
      await _pairControllers(alice, bob);
      await _pairControllers(phone, bob);
      final bobId = bob.identity!.deviceId;
      await phone.updateContactProfile(
        deviceId: bobId,
        alias: 'Bobby',
        bio: '',
      );
      await phone.updateContactRoutingPreferences(
        bobId,
        const ContactRoutingPreferences(carryForContact: true),
      );
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'from alice',
      );
      await phone.sendMessage(
        contact: phone.contacts.single,
        body: 'from phone',
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.messagesFor(alice.identity!.deviceId).isNotEmpty &&
            bob.messagesFor(phone.identity!.deviceId).isNotEmpty;
      });
      await link(alice, phone, [bob]);
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        unawaited(alice.pollNow());
        return phone.messagesFor(bobId).any((m) => m.body == 'from alice');
      }, reason: 'the history did not arrive');
      final mine = phone.contacts.where((c) => c.deviceId == bobId).toList();
      expect(mine, hasLength(1), reason: 'one record for Bob');
      expect(mine.single.alias, 'Bobby', reason: 'the device\'s own alias');
      expect(mine.single.routing.carryForContact, isTrue);
      final bodies = phone.messagesFor(bobId).map((m) => m.body).toList();
      expect(bodies.where((b) => b == 'from alice'), hasLength(1));
      expect(bodies.where((b) => b == 'from phone'), hasLength(1));
      final ids = phone.messagesFor(bobId).map((m) => m.id).toList();
      expect(ids.toSet().length, ids.length, reason: 'no duplicates');
      // Bob knew both devices as separate contacts: now one person with
      // two devices, in one chat.
      final aliceId = alice.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).any((d) => d.deviceId == phoneId);
      }, reason: 'Bob did not learn the phone');
      expect(bob.contacts.map((c) => c.deviceId), [aliceId]);
      final atBob = bob.messagesFor(aliceId).map((m) => m.body);
      expect(atBob, containsAll(['from alice', 'from phone']));
      expect(
        bob.messagesFor(phoneId),
        isEmpty,
        reason: 'no second chat for the phone',
      );
    });

    test(
      'this device\'s alias and routing carry over for the same device; '
      'other keys under the same id keep this device\'s record, flagged',
      () async {
        final (alice, bob, phone) = await make3(['Alice', 'Bob', 'Phone']);
        await _pairControllers(alice, bob);
        await _pairControllers(phone, bob);
        final checked = DateTime.utc(2026, 11, 12);
        final known = phone.contacts.single.copyWith(
          alias: 'Bobby',
          transportIdentityVerifiedAt: checked,
        );
        final same = alice.contacts.single;
        final merged = phone.mergeLinkedContactsForTesting([same], [known]);
        expect(merged.first.alias, 'Bobby');
        expect(merged.single.pairingRequestId, known.pairingRequestId);
        expect(merged.single.safetyNumber, known.safetyNumber);
        expect(merged.single.transportIdentityVerifiedAt, checked);
        for (final state in ContactPairingState.values) {
          if (state == ContactPairingState.accepted) continue;
          final local = known.copyWith(pairingState: state);
          final held = phone.mergeLinkedContactsForTesting([same], [local]);
          expect(identical(held.single, local), isTrue);
          expect(held.single.canSendOutbound, isFalse);
        }
        final other = same.copyWith(publicKeyBase64: 'AAAA');
        final mismatched = phone.mergeLinkedContactsForTesting(
          [other],
          [known],
        );
        expect(mismatched.first.alias, 'Bobby');
        expect(mismatched.first.publicKeyBase64, known.publicKeyBase64);
        expect(mismatched.first.accountKeysDiffer, isTrue);
      },
    );

    Future<
      (
        MessengerController,
        MessengerController,
        MessengerController,
        MessengerController,
      )
    >
    withData({VaultStore? phoneVault, Directory? phoneRoot}) async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final list = <MessengerController>[];
      for (final name in ['Alice', 'Bob', 'Phone', 'Carol']) {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          vaultStore: name == 'Phone' ? phoneVault : null,
          attachmentRootProvider: name == 'Phone' && phoneRoot != null
              ? () async => phoneRoot
              : null,
        );
        // A phone with its own vault is disposed by the test (a restart).
        if (name != 'Phone' || phoneVault == null) {
          addTearDown(controller.dispose);
        }
        list.add(controller);
      }
      final (alice, bob, phone, carol) = (list[0], list[1], list[2], list[3]);
      await _pairControllers(alice, bob);
      await _pairControllers(phone, bob);
      await phone.updateContactProfile(
        deviceId: bob.identity!.deviceId,
        alias: 'Bobby',
        bio: '',
      );
      await phone.sendMessage(contact: phone.contacts.single, body: 'old chat');
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.high,
        ),
      );
      await phone.updateGlobalConnectivity(
        phone.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.low,
          lanEnabled: false,
        ),
      );
      return (alice, bob, phone, carol);
    }

    _registerLinkReplay(link, withData);

    testWidgets('the link dialog first shows counts, then the choices, and '
        'hands the whole choice over', (tester) async {
      final (alice, bob, phone) = (await tester.runAsync(() async {
        final (a, b, p, _) = await withData();
        return (a, b, p);
      }))!;
      await tester.runAsync(() async {
        final qr = await phone.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(() => phone.linkCode != null);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LinkNewDeviceDialog(controller: phone)),
        ),
      );
      await tester.pump();
      // Before the codes were compared: counts only, no choices.
      expect(find.textContaining('This device: 1 contacts'), findsOneWidget);
      expect(find.byKey(const ValueKey('link-mode-merge')), findsNothing);
      expect(find.textContaining('Bobby'), findsNothing);
      await tester.runAsync(() async {
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.linkState == LinkState.chooseData;
        });
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('link-mode-merge')), findsOneWidget);
      expect(find.byKey(const ValueKey('link-mode-bringMine')), findsNothing);
      expect(find.textContaining('Bobby'), findsOneWidget);
      expect(
        find.textContaining('automatic downloads'),
        findsOneWidget,
        reason: 'the settings it takes are named',
      );
      await tester.tap(find.byKey(const ValueKey('link-mode-replace')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('link-replace-confirm')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.ensureVisible(find.byKey(const ValueKey('link-complete')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('link-complete')));
      await tester.runAsync(() async {
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.linkState == LinkState.linked;
        });
      });
      await tester.pump();
      // What was picked on the screen is what happened.
      expect(phone.linkArchives, hasLength(1));
      expect(
        phone.contacts
            .singleWhere((c) => c.deviceId == bob.identity!.deviceId)
            .alias,
        'Bob',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('after a failed send the bound choice is shown and locked, '
        'and the retry sends exactly it', (tester) async {
      final (alice, bob, phone) = (await tester.runAsync(() async {
        final (a, b, p, _) = await withData();
        return (a, b, p);
      }))!;
      await tester.runAsync(() async {
        await toTheChoice(alice, phone, [bob]);
      });
      phone.linkChoiceRetryDelay = const Duration(milliseconds: 1);
      phone.linkAfterChoiceSendForTesting = () async =>
          throw StateError('no acknowledgement');
      // The grant that follows waits, so the failed state can be seen.
      final release = Completer<void>();
      phone.linkApplyPauseForTesting = () => release.future;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LinkNewDeviceDialog(controller: phone)),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('link-mode-replace')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('link-replace-confirm')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.ensureVisible(find.byKey(const ValueKey('link-complete')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('link-complete')));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(phone.boundLinkChoice?.mode, LinkMode.replace);
      // Merge cannot be picked now.
      await tester.tap(find.byKey(const ValueKey('link-mode-merge')));
      await tester.pump();
      Finder checked(String mode) => find.descendant(
        of: find.byKey(ValueKey('link-mode-$mode')),
        matching: find.byIcon(Icons.radio_button_checked),
      );
      expect(checked('replace'), findsOneWidget);
      expect(checked('merge'), findsNothing);
      phone.linkAfterChoiceSendForTesting = null;
      await tester.tap(find.byKey(const ValueKey('link-complete')));
      release.complete();
      await tester.runAsync(() async {
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.linkState == LinkState.linked;
        });
      });
      await tester.pump();
      expect(phone.linkArchives, hasLength(1), reason: 'replace was sent');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('opening an archived file asks first where it would be '
        'copied out', (tester) async {
      final phone = (await tester.runAsync(() async {
        final c = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Phone',
        );
        await c.addLinkArchiveForTesting(
          LinkArchive(
            id: 'a1',
            createdAt: DateTime.utc(2026, 1, 2),
            contacts: const [],
            groups: const [],
            conversations: [
              ConversationRecord(
                id: 'bob',
                kind: ConversationKind.direct,
                peerDeviceId: 'bob',
                messages: [
                  ChatMessage(
                    id: 'm1',
                    conversationId: 'bob',
                    senderDeviceId: 'bob',
                    recipientDeviceId: c.identity!.deviceId,
                    body: 'pic',
                    outbound: false,
                    state: DeliveryState.delivered,
                    createdAt: DateTime.utc(2026, 1, 1),
                    attachment: AttachmentDescriptor(
                      id: 'f1',
                      fileName: 'p.jpg',
                      mimeType: 'image/jpeg',
                      sizeBytes: 1,
                      chunkSize: 1,
                      chunkHashes: const [],
                      encryptionKeyBase64: '',
                      createdAt: DateTime.utc(2026, 1, 1),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
        return c;
      }))!;
      addTearDown(phone.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: LinkArchiveScreen(controller: phone, warnBeforeOpening: true),
        ),
      );
      await tester.pump();
      await tester.tap(find.textContaining('1 chats'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(const ValueKey('archive-chat-bob')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(const ValueKey('archive-message-m1')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byKey(const ValueKey('archive-open-confirm')),
        findsOneWidget,
      );
      expect(
        find.textContaining('not encrypted'),
        findsOneWidget,
        reason: 'the same warning as the export',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('closing the link dialog in any way ends the link', (
      tester,
    ) async {
      final (alice, phone) = (await tester.runAsync(() async {
        final (a, _, p, _) = await withData();
        final qr = await p.startLinkAsNewDevice();
        await a.startLinkFromQrCode(qr);
        await _waitForIroh(() => p.linkCode != null);
        return (a, p);
      }))!;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LinkNewDeviceDialog(controller: phone)),
        ),
      );
      await tester.pump();
      expect(phone.linkState, LinkState.compareCode);
      // Gone without a button (for example the route was removed).
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(phone.linkState, LinkState.none);
      alice.cancelLink();
      await tester.pump(const Duration(seconds: 10));
    });

    test('the offer holds counts only; names, ids and keys come after both '
        'codes matched, and the account only after the choice', () async {
      final (alice, bob, phone, carol) = await withData();
      final bobId = bob.identity!.deviceId;
      final carolId = carol.identity!.deviceId;
      await _pairControllers(alice, carol);
      alice.setContactPairingStateForTesting(
        carolId,
        ContactPairingState.declined,
      );
      final counts = alice.linkCountsForOfferForTesting();
      expect(counts.values.every((v) => v is int), isTrue);
      expect(counts['contacts'], 1, reason: 'declined contacts are not told');
      final details = jsonEncode(alice.linkDetailsForTesting());
      expect(details, contains(bobId));
      expect(details, isNot(contains(carolId)));
      final phoneAccount = phone.identity!.accountId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(() => phone.linkCode != null);
      var summary = phone.linkSummary();
      expect(summary.detailed, isFalse);
      expect(summary.accountContacts, 1);
      expect(summary.conflicts, isEmpty, reason: 'no names before the codes');
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.chooseData;
      });
      summary = phone.linkSummary();
      expect(summary.detailed, isTrue);
      expect(summary.conflicts.single.thisName, 'Bobby');
      expect(summary.conflicts.single.accountName, 'Bob');
      // Nothing was given yet.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(phone.identity!.accountId, phoneAccount);
      expect(alice.accountDevices?.devices.length ?? 1, 1);
      expect(
        () => phone.completeLink(
          const LinkChoice(mode: LinkMode.separateProfile),
        ),
        throwsStateError,
      );
      expect(
        () => phone.completeLink(const LinkChoice(mode: LinkMode.replace)),
        throwsStateError,
        reason: 'replacing needs the second confirmation',
      );
      await phone.completeLink(const LinkChoice());
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked;
      });
      expect(phone.identity!.accountId, isNot(phoneAccount));
      expect(phone.contactByDeviceId(carolId), isNull);
      expect(
        () => phone.completeLink(const LinkChoice()),
        throwsStateError,
        reason: 'the choice is bound once',
      );
    });

    test('importing Manual for paid data keeps local unmetered limits', () async {
      final (alice, bob, phone, _) = await withData();
      final local = AutomaticDownloads.mobile.withLimit(
        DownloadCategory.photo, 123456, group: true,
      );
      await phone.updateAutomaticDownloads(local);
      final received = <bool>[];
      phone.linkSettingsReceivedForTesting = received.add;
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(autoDownloadPreset: AutoDownloadPreset.custom),
      );
      await link(
        alice, phone, [bob],
        choice: const LinkChoice(settings: LinkSettingsChoice.takeAccount),
      );
      expect(received, [true]);
      final prefs = phone.identity!.connectivity;
      expect(prefs.autoDownloadPreset, AutoDownloadPreset.custom);
      expect(prefs.automaticDownloads?.toJson(), local.toJson());
    });

    test('merge keeps this device\'s names and, when asked, takes exactly '
        'the account\'s three settings', () async {
      final (alice, bob, phone, _) = await withData();
      await link(
        alice,
        phone,
        [bob],
        choice: const LinkChoice(settings: LinkSettingsChoice.takeAccount),
      );
      final bobId = bob.identity!.deviceId;
      expect(
        phone.contacts.singleWhere((c) => c.deviceId == bobId).alias,
        'Bobby',
      );
      expect(
        phone.identity!.connectivity.autoDownloadPreset,
        AutoDownloadPreset.high,
      );
      expect(
        phone.identity!.connectivity.lanEnabled,
        isFalse,
        reason: 'only the listed settings are taken',
      );
      expect(phone.messagesFor(bobId).map((m) => m.body), contains('old chat'));
    });

    test('keeping this device\'s settings leaves them', () async {
      final (alice, bob, phone, _) = await withData();
      final received = <bool>[];
      phone.linkSettingsReceivedForTesting = received.add;
      await link(alice, phone, [bob]);
      // The signed choice must also govern what crossed the wire.
      expect(received, [false]);
      expect(
        phone.identity!.connectivity.autoDownloadPreset,
        AutoDownloadPreset.low,
      );
    });

    _registerTransferIntegrity(link);

    test('paused link replacement retires the archived digest', () async {
      final (alice, bob, phone, _) = await withData();
      final bobId = bob.identity!.deviceId;
      await phone.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      final asks = phone.historyAsksForTesting;
      phone.linkApplyPauseForTesting = () async {
        expect(phone.chatDigestsForTesting(), contains(bobId));
      };
      await link(
        alice,
        phone,
        [bob],
        choice: const LinkChoice(mode: LinkMode.replace, confirmReplace: true),
      );
      expect(phone.linkArchives, hasLength(1));
      expect(phone.messagesFor(bobId), isEmpty);
      expect(phone.chatDigestsForTesting(), isNot(contains(bobId)));
      expect(phone.historyAsksForTesting, greaterThan(asks));
    });

    test('replace archives the chats inside the vault with the full contact '
        'records, keeps what the account lacks, and the archive and its files '
        'survive a restart', () async {
      final vault = _MemoryVaultStore();
      final root = Directory.systemTemp.createTempSync('conest_link_root_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final (alice, bob, phone, carol) = await withData(
        phoneVault: vault,
        phoneRoot: root,
      );
      final bobId = bob.identity!.deviceId;
      final carolId = carol.identity!.deviceId;
      // A contact, a chat and a group only this device has.
      await _pairControllers(phone, carol);
      await phone.sendMessage(
        contact: phone.contacts.singleWhere((c) => c.deviceId == carolId),
        body: 'carol chat',
      );
      final group = await phone.createGroup(
        title: 'Only mine',
        members: [phone.contacts.singleWhere((c) => c.deviceId == carolId)],
      );
      await link(
        alice,
        phone,
        [bob],
        choice: const LinkChoice(mode: LinkMode.replace, confirmReplace: true),
      );
      expect(
        phone.contacts.singleWhere((c) => c.deviceId == bobId).alias,
        'Bob',
      );
      expect(
        phone.messagesFor(bobId).map((m) => m.body),
        isNot(contains('old chat')),
      );
      // Not dropped: the contact, its chat and the group the account lacks.
      expect(phone.contacts.map((c) => c.deviceId), contains(carolId));
      expect(
        phone.messagesFor(carolId).map((m) => m.body),
        contains('carol chat'),
      );
      expect(phone.groups.map((g) => g.groupId), contains(group.groupId));
      final archive = phone.linkArchives.single;
      expect(
        archive.conversations.expand((c) => c.messages).map((m) => m.body),
        contains('old chat'),
      );
      final archivedBob = archive.contacts.singleWhere(
        (c) => c.deviceId == bobId,
      );
      expect(archivedBob.alias, 'Bobby');
      expect(archivedBob.publicKeyBase64, isNotEmpty);
      expect(archive.contacts.map((c) => c.deviceId), isNot(contains(carolId)));

      // A file of an archived chat, and one nothing names, both old.
      final attachment = AttachmentDescriptor(
        id: 'archived-file',
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
        sizeBytes: 3,
        chunkSize: 3,
        chunkHashes: const [],
        encryptionKeyBase64: '',
        createdAt: DateTime.utc(2026, 1, 1),
      );
      await phone.addLinkArchiveForTesting(
        LinkArchive(
          id: 'with-file',
          createdAt: DateTime.utc(2026, 1, 2),
          contacts: const [],
          groups: const [],
          conversations: [
            ConversationRecord(
              id: bobId,
              kind: ConversationKind.direct,
              peerDeviceId: bobId,
              messages: [
                ChatMessage(
                  id: 'm-file',
                  conversationId: bobId,
                  senderDeviceId: phone.identity!.deviceId,
                  recipientDeviceId: bobId,
                  body: 'a photo',
                  outbound: true,
                  state: DeliveryState.delivered,
                  createdAt: DateTime.utc(2026, 1, 1),
                  attachment: attachment,
                ),
              ],
            ),
          ],
        ),
      );
      final cache = Directory('${root.path}/cache')
        ..createSync(recursive: true);
      final kept = File(
        '${cache.path}/${attachmentStorageKey('archived-file')}',
      )..writeAsBytesSync([1, 2, 3]);
      final orphan = File('${cache.path}/${attachmentStorageKey('nobody')}')
        ..writeAsBytesSync([1, 2, 3]);
      final old = DateTime.now().subtract(const Duration(days: 30));
      kept.setLastModifiedSync(old);
      orphan.setLastModifiedSync(old);
      phone.dispose();

      // A restart: the vault goes through its JSON form, as on disk.
      await vault.save(
        VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson()))
              as Map<String, dynamic>,
        ),
      );
      final again = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
        createIdentity: false,
        attachmentRootProvider: () async => root,
      );
      addTearDown(again.dispose);
      await _waitForIroh(
        () => !orphan.existsSync(),
        reason: 'the cleanup did not run',
      );
      expect(kept.existsSync(), isTrue, reason: 'an archived chat\'s file');
      expect(again.linkArchives, hasLength(2));
      final restored = again.linkArchives.firstWhere(
        (a) => a.contacts.isNotEmpty,
      );
      expect(
        restored.conversations.expand((c) => c.messages).map((m) => m.body),
        contains('old chat'),
      );
      // Only the explicit export is plain text.
      final exported = utf8.decode(again.exportLinkArchive(restored.id));
      expect(exported, contains('old chat'));
      await again.deleteLinkArchive(restored.id);
      expect(again.linkArchives.map((a) => a.id), ['with-file']);
    });

    test('archived files are never evicted (age or space pressure), keep '
        'their references through a restart, open, and export with the '
        'archive without secrets', () async {
      final vault = _MemoryVaultStore();
      final root = Directory.systemTemp.createTempSync('conest_arc_files_');
      final out = Directory.systemTemp.createTempSync('conest_arc_out_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
        if (out.existsSync()) out.deleteSync(recursive: true);
      });
      final first = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
        attachmentRootProvider: () async => root,
      );
      final bobId = 'bob-device';
      final hash = base64Encode(List<int>.filled(32, 7));
      final attachment = AttachmentDescriptor(
        id: 'archived-photo',
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
        sizeBytes: 3,
        chunkSize: 3,
        chunkHashes: const [],
        fileHashBase64: hash,
        encryptionKeyBase64: 'FILE-KEY-MATERIAL',
        createdAt: DateTime.utc(2026, 1, 1),
      );
      final bob = ContactRecord.fromJson({
        'accountId': 'acc-bob',
        'deviceId': bobId,
        'alias': 'Bobby',
        'displayName': 'Bob',
        'bio': '',
        'relayCapable': false,
        'publicKeyBase64': base64Encode(List<int>.filled(32, 3)),
        'routeHints': const <Object>[],
        'safetyNumber': '1234',
        'trustedAt': DateTime.utc(2026, 1, 1).toIso8601String(),
        'bitchatInboxSecret': 'INBOX-SECRET-VALUE',
        'matrixAddress': '@bob:example.org',
      });
      await first.addLinkArchiveForTesting(
        LinkArchive(
          id: 'with-file',
          createdAt: DateTime.utc(2026, 1, 2),
          contacts: [bob],
          groups: const [],
          conversations: [
            ConversationRecord(
              id: bobId,
              kind: ConversationKind.direct,
              peerDeviceId: bobId,
              messages: [
                ChatMessage(
                  id: 'm-file',
                  conversationId: bobId,
                  senderDeviceId: bobId,
                  recipientDeviceId: first.identity!.deviceId,
                  body: 'a photo',
                  outbound: false,
                  state: DeliveryState.delivered,
                  createdAt: DateTime.utc(2026, 1, 1),
                  attachment: attachment,
                ),
              ],
            ),
          ],
        ),
      );
      final cache = Directory('${root.path}/cache')
        ..createSync(recursive: true);
      final file = File('${cache.path}/${attachmentStorageKey('sha256:$hash')}')
        ..writeAsBytesSync([1, 2, 3]);
      // Four months old: past the age limit on every platform.
      file.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 120)),
      );
      await first.markAttachmentExplicitlySaved('archived-photo');
      await first.flushPendingChanges();
      first.dispose();

      final again = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
        createIdentity: false,
        attachmentRootProvider: () async => root,
        // Nearly full, so space pressure would evict anything evictable.
        storageCapacityProvider: (_) async =>
            const StorageCapacity(freeBytes: 0, totalBytes: 1 << 30),
      );
      addTearDown(again.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(file.existsSync(), isTrue, reason: 'kept: it is archived');
      expect(
        again.cacheReferenceFor('archived-photo'),
        isNotNull,
        reason: 'the reference survives the start-up pruning',
      );
      expect(
        again.cacheReferenceFor('archived-photo')!.explicitlySaved,
        isTrue,
        reason: 'and what the user chose for the file',
      );
      expect(again.attachmentAvailableLocally('archived-photo'), isTrue);
      expect(
        await again.attachmentCachePathFor('archived-photo'),
        file.path,
        reason: 'it can be found and opened',
      );
      await expectLater(
        again.evictAttachment('archived-photo'),
        throwsStateError,
      );

      // The export: secrets and keys stay out, addresses are in.
      final text = utf8.decode(again.exportLinkArchive('with-file'));
      expect(text, contains('@bob:example.org'));
      expect(text, contains('a photo'));
      for (final secret in ['INBOX-SECRET-VALUE', 'FILE-KEY-MATERIAL']) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(text.toLowerCase(), isNot(contains('secret')));
      final copied = await again.exportLinkArchiveWithFiles('with-file', out);
      expect(copied, 1);
      final exportedFiles = Directory('${out.path}/files').listSync();
      expect(exportedFiles, hasLength(1));
      expect(File(exportedFiles.single.path).readAsBytesSync(), [1, 2, 3]);
      expect(
        File('${out.path}/conest-old-chats.json').readAsStringSync(),
        isNot(contains('INBOX-SECRET-VALUE')),
      );
      expect(
        lookupAppLocalizations(const Locale('en')).linkArchiveExportWarning,
        contains('addresses'),
      );
    });

    test('a new Replace is refused when the archives are full, and nothing '
        'is dropped silently', () async {
      final (alice, bob, phone, _) = await withData();
      for (var i = 0; i < 16; i++) {
        await phone.addLinkArchiveForTesting(
          LinkArchive(
            id: 'old-$i',
            createdAt: DateTime.utc(2026, 1, 1 + i),
            contacts: const [],
            groups: const [],
            conversations: const [],
          ),
        );
      }
      await toTheChoice(alice, phone, [bob]);
      await expectLater(
        phone.completeLink(
          const LinkChoice(mode: LinkMode.replace, confirmReplace: true),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Export or delete'),
          ),
        ),
      );
      expect(phone.linkArchives, hasLength(16));
      expect(phone.linkArchives.first.id, 'old-0');
      expect(phone.linkState, LinkState.chooseData, reason: 'may choose again');
      // Merging does not need an archive.
      await phone.completeLink(const LinkChoice());
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked;
      }, reason: 'the device was not linked');
    });

    test('a choice that was delivered but whose send threw is kept, and the '
        'grant that follows is applied', () async {
      final (alice, bob, phone, _) = await withData();
      await toTheChoice(alice, phone, [bob]);
      phone.linkChoiceRetryDelay = const Duration(milliseconds: 10);
      phone.linkAfterChoiceSendForTesting = () async =>
          throw StateError('lost the acknowledgement');
      // The send throws (maybe after the other device got the choice): the
      // grant that follows must still be applied.
      try {
        await phone.completeLink(const LinkChoice());
      } on StateError {
        // Either the grant came first or both tries failed.
      }
      phone.linkAfterChoiceSendForTesting = null;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked;
      }, reason: 'the grant that followed was dropped');
      expect(phone.identity!.accountId, alice.identity!.accountId);
    });

    testWidgets('a contact whose keys differ from the account shows the mark '
        'in its details, with the safety number, until it is compared', (
      tester,
    ) async {
      late MessengerController alice;
      late MessengerController bob;
      await tester.runAsync(() async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          transportRegistryFactory: network.registry,
        );
        bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          transportRegistryFactory: network.registry,
        );
        await _pairControllers(alice, bob);
        alice.markContactKeysDifferForTesting(bob.identity!.deviceId);
      });
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ListenableBuilder(
              listenable: alice,
              builder: (context, _) => app.ContactProfileDialog(
                fullscreenOnMobile: true,
                controller: alice,
                contact: alice.contacts.single,
                palette: app.ConestPalette(),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('contact-keys-differ')), findsOneWidget);
      expect(
        find.text(alice.contacts.single.safetyNumber),
        findsWidgets,
        reason: 'the number to compare',
      );
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('contact-keys-differ-ack')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('contact-keys-differ')), findsNothing);
      expect(alice.contacts.single.accountKeysDiffer, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('M29 link cancellation during initial account creation retires the scan', () async {
      final (alice, bob, phone) = await make3(['Alice', 'Bob', 'Phone']);
      expect(alice.hasAccount, isFalse);
      final qr = await phone.startLinkAsNewDevice();
      final scan = alice.startLinkFromQrCode(qr);
      alice.cancelLink();
      await scan;
      expect(alice.linkState, LinkState.none);
      expect(alice.linkCode, isNull);
      expect(alice.accountDevices!.devices, hasLength(1));
      await link(alice, bob, []);
      expect(alice.accountDevices!.deviceFor(phone.identity!.deviceId), isNull);
      expect(bob.identity!.accountId, alice.identity!.accountId);
    });

    test('M29 link keeps a local preference edited during grant verification', () async {
      final (alice, bob, phone, _) = await withData();
      final old = phone.identity!.connectivity.storageReserveEnabled;
      phone.linkApplyPauseForTesting = () async {
        await phone.updateGlobalConnectivity(
          phone.identity!.connectivity.copyWith(storageReserveEnabled: !old),
        );
      };
      await link(alice, phone, [bob]);
      expect(phone.identity!.connectivity.storageReserveEnabled, !old);
      expect(phone.identity!.accountId, alice.identity!.accountId);
    });

    test('M29 link reload retires both the grant and the outstanding choice', () async {
      final (alice, bob, phone, _) = await withData();
      final account = phone.identity!.accountId;
      await toTheChoice(alice, phone, [bob]);
      await alice.initialize();
      await phone.initialize();
      expect(alice.linkState, LinkState.none);
      expect(phone.linkState, LinkState.none);
      await expectLater(phone.completeLink(const LinkChoice()), throwsStateError);
      expect(phone.identity!.accountId, account);
      expect(alice.accountDevices!.deviceFor(phone.identity!.deviceId), isNull);
    });

    test('cancelling at the choice changes neither side', () async {
      final (alice, bob, phone, _) = await withData();
      final phoneAccount = phone.identity!.accountId;
      final contactsBefore = phone.contacts.map((c) => c.alias).toList();
      await toTheChoice(alice, phone, [bob]);
      phone.cancelLink();
      alice.cancelLink();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(phone.identity!.accountId, phoneAccount);
      expect(phone.contacts.map((c) => c.alias), contactsBefore);
      expect(phone.messagesFor(bob.identity!.deviceId), isNotEmpty);
      expect(alice.accountDevices?.devices.length ?? 1, 1);
      expect(phone.linkArchives, isEmpty);
      expect(
        () => phone.completeLink(const LinkChoice()),
        throwsStateError,
        reason: 'a cancelled link takes no choice',
      );
    });

    test('a link cancelled while the account is being checked is not '
        'applied', () async {
      final (alice, bob, phone, _) = await withData();
      final phoneAccount = phone.identity!.accountId;
      await toTheChoice(alice, phone, [bob]);
      phone.linkApplyPauseForTesting = () async => phone.cancelLink();
      await phone.completeLink(
        const LinkChoice(mode: LinkMode.replace, confirmReplace: true),
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return (alice.accountDevices?.devices.length ?? 1) == 2;
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(phone.identity!.accountId, phoneAccount);
      expect(phone.linkArchives, isEmpty);
      expect(phone.messagesFor(bob.identity!.deviceId), isNotEmpty);
    });

    test('a contact under other keys keeps this device\'s own record, '
        'flagged, and is shown as a key conflict', () async {
      final (alice, bob, phone, _) = await withData();
      final bobId = bob.identity!.deviceId;
      await phone.setContactSigningKeyForTesting(bobId, 'AAAA');
      await toTheChoice(alice, phone, [bob]);
      final conflict = phone.linkSummary().conflicts.single;
      expect(conflict.keysDiffer, isTrue);
      expect(conflict.thisFingerprint, isNot(conflict.accountFingerprint));
      await phone.completeLink(
        const LinkChoice(mode: LinkMode.replace, confirmReplace: true),
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked;
      });
      final mine = phone.contacts.singleWhere((c) => c.deviceId == bobId);
      expect(mine.signingPublicKeyBase64, 'AAAA', reason: 'not adopted');
      expect(mine.accountKeysDiffer, isTrue);
      expect(mine.alias, 'Bobby');
      // Not replaced: this chat is with other keys than the account's.
      expect(phone.messagesFor(bobId).map((m) => m.body), contains('old chat'));
      expect(phone.linkArchives, isEmpty);
      expect(
        ContactRecord.fromJson(mine.toJson()).accountKeysDiffer,
        isTrue,
        reason: 'kept in the vault',
      );
    });

    test('names from another device are cut and cleaned', () {
      expect(cleanLinkName('Bo\u202Eb\u0007'), 'Bob');
      expect(cleanLinkName('a\u2066b\u2069c\nd'), 'abcd');
      expect(cleanLinkName('x' * 300).length, 128);
      expect(cleanLinkName('  hi  '), 'hi');
    });

    test('a device that belongs to another account is refused until the '
        'user confirms leaving it', () async {
      final (alice, other, phone) = await make3(['Alice', 'Other', 'Phone']);
      await link(other, phone, [alice]);
      final oldAccount = phone.identity!.accountId;
      final oldPeer = other.identity!.deviceId;
      await phone.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      await phone.setShareSettings(true);
      await phone.updateStorageReserveEnabled(false);
      await phone.sendMessage(
        contact: phone.savedMessagesContact!,
        body: 'Keep my local note',
      );
      final previous = phone.identity!.connectivity.settingsChangedAt;
      expect(previous, isNotNull);
      await phone.flushPendingChanges();
      await phone.initialize();
      expect(phone.identity!.connectivity.settingsChangedAt, previous);
      expect(phone.queuedSyncForTesting('settings', oldPeer), 1);
      expect(phone.queuedSyncForTesting('sent', oldPeer), 1);
      expect(phone.ownDevices, hasLength(1));
      expect(phone.deviceLinkPreview().joinsOtherAccount, isTrue);
      await expectLater(
        phone.startLinkAsNewDevice(),
        throwsA(isA<LinkLeavesAccountException>()),
      );
      await link(alice, phone, [other], leaveAccount: true);
      expect(phone.identity!.accountId, alice.identity!.accountId);
      expect(phone.identity!.accountId, isNot(oldAccount));
      void isolated() {
        final prefs = phone.identity!.connectivity;
        expect(prefs.syncSpeed, SyncSpeed.paused);
        expect(prefs.storageReserveEnabled, isFalse);
        expect(prefs.sharesOwnDeviceSettings, isTrue);
        expect(prefs.settingsChangedAt, isNull);
        expect(prefs.settingsClocks, isEmpty);
        expect(phone.queuedSyncForTesting('settings', oldPeer), 0);
        expect(phone.queuedSyncForTesting('sent', oldPeer), 0);
        expect(
          phone.messagesFor(phone.identity!.deviceId).map((m) => m.body),
          contains('Keep my local note'),
        );
      }

      isolated();
      await phone.flushPendingChanges();
      await phone.initialize();
      isolated();
      expect(
        phone.ownDevices.map((d) => d.deviceId),
        [alice.identity!.deviceId],
        reason: 'the old account\'s devices are no longer its own',
      );
    });

    test('a group both devices were in is one group, and the link screen '
        'says what happens first', () async {
      final (alice, bob, phone) = await make3(['Alice', 'Bob', 'Phone']);
      await _pairControllers(alice, bob);
      await _pairControllers(phone, bob);
      final group = await bob.createGroup(title: 'Both', members: bob.contacts);
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return alice.groups.any((g) => g.groupId == group.groupId) &&
            phone.groups.any((g) => g.groupId == group.groupId);
      }, reason: 'both devices should be in the group');
      final preview = phone.deviceLinkPreview();
      expect(preview.contacts, 1);
      expect(preview.groups, 1);
      expect(preview.joinsOtherAccount, isFalse);
      await link(alice, phone, [bob]);
      expect(
        phone.groups.where((g) => g.groupId == group.groupId),
        hasLength(1),
      );
      final shown = phone.groups.firstWhere((g) => g.groupId == group.groupId);
      expect(phone.isActiveInGroup(shown), isTrue);
    });
  });
}
