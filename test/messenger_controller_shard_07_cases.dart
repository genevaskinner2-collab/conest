part of 'messenger_controller_test.dart';

void registerMessengerControllerShard07() {
  _g9NostrReceiptTests();
  group('Matrix carrier', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<
      (
        MessengerController,
        MessengerController,
        FakeHomeserver,
        _FakeRelayClient,
      )
    >
    linkedPair() async {
      final server = await FakeHomeserver.start();
      addTearDown(server.close);
      server
        ..register('alice', 'a-pass')
        ..register('bob', 'b-pass');
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        matrixCarrierEnabled: true,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        matrixCarrierEnabled: true,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.signInToMatrix(
        homeserver: server.url.toString(),
        user: 'alice',
        password: 'a-pass',
      );
      await bob.signInToMatrix(
        homeserver: server.url.toString(),
        user: 'bob',
        password: 'b-pass',
      );
      await settle([alice, bob]);
      return (alice, bob, server, relay);
    }

    test(
      'with the native client the carrier rides on its single sync',
      () async {
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final hub = FakeMatrixHub();
        final relay = _FakeRelayClient();
        final aliceNative = FakeMatrixNative(hub);
        final bobNative = FakeMatrixNative(hub);
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          matrixCarrierEnabled: true,
          matrixNativeApi: aliceNative,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          matrixCarrierEnabled: true,
          matrixNativeApi: bobNative,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.signInToMatrix(
          homeserver: server.url.toString(),
          user: 'alice',
          password: 'unused',
        );
        await bob.signInToMatrix(
          homeserver: server.url.toString(),
          user: 'bob',
          password: 'unused',
        );
        expect(
          aliceNative.ops,
          containsAllInOrder(['login_password', 'start_sync']),
        );
        expect(alice.matrixClient?.signedIn, isTrue);
        await settle([alice, bob]);
        expect(
          alice.contacts.single.matrixAddress,
          startsWith('@bob:fake.test|CONEST_'),
        );

        relay.shouldFailStore = (_, _, _, _, _) => true;
        await alice.sendMessage(contact: alice.contacts.single, body: 'native');
        final aliceId = alice.identity!.deviceId;
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline) &&
            !bob.messagesFor(aliceId).any((m) => m.body == 'native')) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(bob.messagesFor(aliceId).map((m) => m.body), contains('native'));
        expect(
          bob.messagesFor(aliceId).firstWhere((m) => m.body == 'native').route,
          MessageRoute.matrixCarrier,
        );
        expect(
          hub.sent.where((frame) => frame.from == '@alice:fake.test'),
          isNotEmpty,
        );
        // Nothing went through the HTTP carrier's own client.
        expect(server.sent, isEmpty);

        // Conest cannot reach Bob at all (Matrix carrier off too): a pending
        // message may go to his Matrix account as plain Matrix, asked each time.
        final bobMatrixUser = alice.matrixUserIdFor(bob.identity!.deviceId);
        expect(bobMatrixUser, '@bob:fake.test');
        final connectivity = alice.identity!.connectivity;
        await alice.updateGlobalConnectivity(
          connectivity.copyWith(
            transportPolicies: {
              ...connectivity.transportPolicies,
              TransportKind.matrix: TransportPolicy.disabled,
            },
          ),
        );
        await alice.sendMessage(contact: alice.contacts.single, body: 'plain');
        final pending = alice
            .messagesFor(bob.identity!.deviceId)
            .firstWhere((m) => m.body == 'plain');
        expect(pending.state, DeliveryState.pending);
        expect(
          alice.canSendViaPlainMatrix(bob.identity!.deviceId, pending),
          isTrue,
        );
        final sentBefore = aliceNative.sentMessages.length;
        final sending = alice.sendViaPlainMatrix(
          contact: alice.contacts.single,
          messageId: pending.id,
        );
        // A second confirm while the first send runs is refused.
        await expectLater(
          alice.sendViaPlainMatrix(
            contact: alice.contacts.single,
            messageId: pending.id,
          ),
          throwsStateError,
        );
        await sending;
        expect(aliceNative.sentMessages.length, sentBefore + 1);
        expect(aliceNative.sentMessages.last.roomId, '!dm-@bob:fake.test');
        expect(aliceNative.sentMessages.last.content['body'], 'plain');
        final sent = alice
            .messagesFor(bob.identity!.deviceId)
            .firstWhere((m) => m.id == pending.id);
        expect(sent.route, MessageRoute.plainMatrix);
        expect(
          alice.canSendViaPlainMatrix(bob.identity!.deviceId, sent),
          isFalse,
        );
        // Conest no longer tries it, so it can never arrive twice.
        final attempts = relay.storeAttempts.length;
        await alice.retryUnacknowledgedMessagesNow();
        expect(
          bob.messagesFor(alice.identity!.deviceId).map((m) => m.body),
          isNot(contains('plain')),
        );
        expect(relay.storeAttempts.length, attempts);
        await alice.updateGlobalConnectivity(connectivity);

        // Revoked on the server (signed out from another Matrix app): the
        // route goes, and contacts stop offering it (told over the relay).
        relay.shouldFailStore = (_, _, _, _, _) => false;
        bobNative.emit({
          'type': 'sync_error',
          'error': 'M_UNKNOWN_TOKEN: Invalid access token passed.',
        });
        final revoked = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(revoked) &&
            alice.contacts.single.matrixAddress != null) {
          await settle([alice, bob]);
        }
        expect(bobNative.ops, contains('forget'));
        expect(bob.matrixStatus?.signedIn, isNot(isTrue));
        expect(alice.contacts.single.matrixAddress, isNull);

        await alice.signOutOfMatrix();
        expect(aliceNative.ops.last, 'logout');
        expect(alice.matrixClient?.signedIn, isFalse);
      },
    );

    test('contacts learn each other\'s Matrix device', () async {
      final (alice, bob, _, _) = await linkedPair();
      expect(alice.matrixStatus?.signedIn, isTrue);
      expect(
        alice.contacts.single.matrixAddress,
        startsWith('@bob:fake.test|CONEST_'),
      );
      expect(
        bob.contacts.single.matrixAddress,
        startsWith('@alice:fake.test|CONEST_'),
      );
    });

    test('messages arrive through Matrix when relays fail', () async {
      final (alice, bob, server, relay) = await linkedPair();
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final before = server.sent.length;
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'via matrix',
      );
      final aliceId = alice.identity!.deviceId;
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline) &&
          !bob.messagesFor(aliceId).any((m) => m.body == 'via matrix')) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        bob.messagesFor(aliceId).map((m) => m.body),
        contains('via matrix'),
      );
      final frames = server.sent.skip(before).toList();
      expect(frames, isNotEmpty);
      expect(frames.first.type, 'dev.conest.carrier.v1');
      expect(frames.first.to, startsWith('@bob:fake.test|CONEST_'));
      // Sealed: neither the text nor the envelope kind is visible.
      for (final frame in frames) {
        final raw = utf8.decode(
          base64Decode(frame.content['d'] as String),
          allowMalformed: true,
        );
        expect(raw, isNot(contains('via matrix')));
        expect(raw, isNot(contains('direct_message')));
      }
    });

    test('nothing is fetched or acknowledged while Online is off', () async {
      final (alice, bob, server, relay) = await linkedPair();
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final aliceAddress = MatrixAddress.decode(
        bob.contacts.single.matrixAddress,
      )!;
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      expect(alice.matrixStatus?.signedIn, isTrue);
      await bob.sendMessage(contact: bob.contacts.single, body: 'held');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(
        server.pendingFor(aliceAddress.userId, aliceAddress.deviceId),
        greaterThan(0),
        reason: 'the homeserver keeps it until Alice syncs again',
      );
      final bobId = bob.identity!.deviceId;
      expect(
        alice.messagesFor(bobId).map((m) => m.body),
        isNot(contains('held')),
      );
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: true),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline) &&
          !alice.messagesFor(bobId).any((m) => m.body == 'held')) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(alice.messagesFor(bobId).map((m) => m.body), contains('held'));
    });

    test('a late older exchange cannot roll back the Matrix address', () async {
      final (alice, bob, _, _) = await linkedPair();
      final address = alice.contacts.single.matrixAddress;
      expect(address, isNotNull);
      final me = bob.identity!;
      final aliceOnBob = bob.contacts.single;
      final staticOnly = CryptoService(identityProvider: () => me);
      final stale = await staticOnly.encryptPayloadEnvelope(
        kind: 'contact_exchange',
        messageId: 'stale-xchg',
        conversationId: 'contact-exchange-${aliceOnBob.deviceId}',
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: aliceOnBob.deviceId,
        contact: aliceOnBob,
        plaintext: jsonEncode({
          'exchangeVersion': 2,
          'invitePayload': (await bob.buildInvite()).encodePayload(),
          'featureCapabilityVersion': 1,
          'featureCapabilities': ['groupPollsV1'],
          'requestPeerCapabilities': false,
        }),
        createdAt: DateTime.now().toUtc().subtract(const Duration(hours: 1)),
      );
      await alice.processEnvelopesForTesting([stale]);
      expect(alice.contacts.single.matrixAddress, address);
    });

    for (final linked in [true, false]) {
      test(
        'repeated Matrix ${linked ? 'advertisement' : 'withdrawal'} survives restart and stale exchange',
        () async {
          final relay = _FakeRelayClient();
          final vault = _MemoryVaultStore();
          final alice = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
          );
          final bob = await _createController(
            relayClient: relay,
            displayName: 'Bob',
          );
          addTearDown(alice.dispose);
          addTearDown(bob.dispose);
          await _pairControllers(alice, bob);
          final me = bob.identity!;
          final target = bob.contacts.single;
          final sender = CryptoService(identityProvider: () => me);
          final invite = (await bob.buildInvite()).encodePayload();
          final at = DateTime.now().toUtc().add(const Duration(seconds: 10));
          const address = MatrixAddress(userId: '@bob:test.net', deviceId: 'B');
          Future<RelayEnvelope> exchange(int seconds, bool advertise) =>
              sender.encryptPayloadEnvelope(
                kind: 'contact_exchange',
                messageId: 'matrix-$seconds',
                conversationId: 'contact-exchange-${target.deviceId}',
                senderAccountId: me.accountId,
                senderDeviceId: me.deviceId,
                recipientDeviceId: target.deviceId,
                contact: target,
                plaintext: jsonEncode({
                  'exchangeVersion': 2,
                  'invitePayload': invite,
                  if (advertise) 'matrixAddress': address.toJson(),
                }),
                createdAt: at.add(Duration(seconds: seconds)),
              );

          await alice.processEnvelopesForTesting([
            await exchange(0, !linked),
            await exchange(1, linked),
            await exchange(3, linked),
          ]);
          final restored = _MemoryVaultStore();
          final stored = jsonEncode((await vault.load()).toJson());
          await restored.save(VaultSnapshot.fromJson(jsonDecode(stored)));
          final restarted = await _createController(
            relayClient: _FakeRelayClient(),
            displayName: 'Alice',
            vaultStore: restored,
            createIdentity: false,
          );
          addTearDown(restarted.dispose);
          await restarted.processEnvelopesForTesting([
            await exchange(2, !linked),
          ]);
          final contact = restarted.contacts.single;
          expect(contact.matrixAddress, linked ? address.encode() : isNull);
          expect(contact.matrixAddressAt, at.add(const Duration(seconds: 3)));
          await restarted.processEnvelopesForTesting([
            await exchange(4, !linked),
          ]);
          expect(
            restarted.contacts.single.matrixAddress,
            linked ? isNull : address.encode(),
          );
        },
      );
    }

    test('signing out clears the address at the contact', () async {
      final (alice, bob, _, _) = await linkedPair();
      await bob.signOutOfMatrix();
      await settle([alice, bob]);
      expect(bob.matrixStatus?.signedIn, isFalse);
      expect(alice.contacts.single.matrixAddress, isNull);
    });

    test('a frame from an unknown Matrix user is ignored', () async {
      final (alice, bob, server, _) = await linkedPair();
      server.register('mallory', 'm-pass');
      final mallory = MatrixClient(
        await MatrixClient.login(
          homeserver: server.url,
          user: 'mallory',
          password: 'm-pass',
          http: _realMatrixHttp(),
        ),
        http: _realMatrixHttp(),
      );
      addTearDown(mallory.close);
      final target = MatrixAddress.decode(alice.contacts.single.matrixAddress)!;
      await mallory.sendToDevice('dev.conest.carrier.v1', {
        target.userId: {
          target.deviceId: matrixCarrierFrames(
            'x',
            Uint8List.fromList(List<int>.filled(64, 1)),
          ).single,
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(bob.messagesFor(alice.identity!.deviceId), isEmpty);
    });
  });

  group('generic carriers', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<
      (
        MessengerController,
        MessengerController,
        _FakeCarrierNetwork,
        _FakeRelayClient,
      )
    >
    linkedPair({
      _MemoryVaultStore? aliceVault,
      TransportRegistry? registry,
    }) async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        transportRegistryFactory: registry == null
            ? null
            : (_) async => registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      await settle([alice, bob]);
      return (alice, bob, network, relay);
    }

    for (final change in ['stop', 'replace']) {
      test(
        'retired carrier keeps direct text pending until forced retry ($change)',
        () async {
          final registry = change == 'replace'
              ? TransportRegistry(const [])
              : null;
          final (alice, bob, network, relay) = await linkedPair(
            registry: registry,
          );
          final contact = alice.contacts.single;
          final adapter = alice.carrierTransport(TransportKind.nostr)!;
          final channel = adapter.channel!;
          final previous = adapter.limiter;
          final held = _HeldCarrierTurn();
          adapter.limiter = held;
          addTearDown(held.close);
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final before = network.frames.length;
          final first = alice.sendMessage(
            contact: contact,
            body: 'retired pending',
          );
          await held.entered.future.timeout(const Duration(seconds: 5));
          if (registry != null) {
            expect(registry.adapterFor(adapter.kind), same(adapter));
            registry.register(adapter);
          } else {
            await adapter.stop();
          }
          held.release.complete();
          await first;
          expect(
            alice.messagesFor(contact.deviceId).single.state,
            DeliveryState.pending,
          );
          expect(network.frames, hasLength(before));
          expect(bob.messagesFor(alice.identity!.deviceId), isEmpty);
          adapter.limiter = previous;
          if (registry == null) {
            adapter.attach(channel);
            await adapter.start();
          }
          await alice.retryUnacknowledgedMessagesNow();
          await _waitForIroh(
            () => bob.messagesFor(alice.identity!.deviceId).isNotEmpty,
          );
          expect(
            bob.messagesFor(alice.identity!.deviceId).single.body,
            'retired pending',
          );
        },
      );
    }

    for (final change in ['permissions', 'pairing', 'signing key']) {
      test('a waiting profile rechecks changed contact $change', () async {
        final vault = _MemoryVaultStore();
        final (alice, bob, network, relay) = await linkedPair(aliceVault: vault);
        await alice.flushPendingChanges();
        final adapter = alice.carrierTransport(TransportKind.nostr)!;
        final held = _HeldCarrierTurn();
        final previous = adapter.limiter;
        addTearDown(() {
          if (!held.release.isCompleted) held.release.complete();
          adapter.limiter = previous;
          held.close();
        });
        relay.shouldFailStore = (_, _, _, _, _) => true;
        adapter.limiter = held;
        const kind = TransportKind.deltaChat;
        await network.join(alice, 'alice@mail.example', kind: kind);
        await held.entered.future.timeout(const Duration(seconds: 5));
        final rows = vault._snapshot.contacts;
        final peer = rows.single;
        rows[0] = switch (change) {
          'permissions' => peer.copyWith(
            routing: peer.routing.copyWith(transportPolicies: {
              ...peer.routing.transportPolicies,
              kind: TransportPolicy.disabled,
            }),
          ),
          'pairing' => peer.copyWith(pairingRequestId: 'replacement'),
          _ => peer.copyWith(signingPublicKeyBase64: alice.identity!.signingPublicKeyBase64),
        };
        expect(alice.contacts.single, same(rows.single));
        held.release.complete();
        await settle([alice, bob]);
        expect(bob.contacts.single.carrierAddress(kind), isNull);
      });
    }

    for (final change in ['group opt-out', 'contact opt-out', 'removal']) {
      test('a waiting profile cannot advertise email after $change', () async {
        final (alice, bob, network, relay) = await linkedPair();
        const kind = TransportKind.deltaChat;
        Future<void> addEmail() =>
            network.join(alice, 'alice@mail.example', kind: kind);
        if (change == 'group opt-out') {
          await addEmail();
          await settle([alice, bob]);
        }
        final adapter = alice.carrierTransport(TransportKind.nostr)!;
        final previous = adapter.limiter;
        final old = _HeldCarrierTurn();
        final withdrawal = _HeldCarrierTurn();
        addTearDown(() {
          if (!old.release.isCompleted) old.release.complete();
          if (!withdrawal.release.isCompleted) withdrawal.release.complete();
          adapter.limiter = previous;
          old.close();
          withdrawal.close();
        });
        bool shared() => change == 'group opt-out'
            ? bob.contacts.single.groupCarrierAddresses!.containsKey(kind)
            : bob.contacts.single.carrierAddress(kind) != null;
        expect(shared(), isFalse);
        relay.shouldFailStore = (_, _, _, _, _) => true;
        adapter.limiter = old;
        if (change == 'group opt-out') {
          await alice.updateShareIdentifyingCarriersWithGroups(true);
        } else {
          await addEmail();
        }
        await old.entered.future.timeout(const Duration(seconds: 5));
        adapter.limiter = withdrawal;
        final peer = alice.contacts.single;
        switch (change) {
          case 'group opt-out':
            await alice.updateShareIdentifyingCarriersWithGroups(false);
          case 'contact opt-out':
            await alice.updateContactRoutingPreferences(
              peer.deviceId,
              peer.routing.copyWith(transportPolicies: {
                ...peer.routing.transportPolicies,
                kind: TransportPolicy.disabled,
              }),
            );
          case 'removal':
            await alice.unregisterCarrierTransport(kind);
        }
        await withdrawal.entered.future.timeout(const Duration(seconds: 5));
        old.release.complete();
        await settle([bob]);
        expect(shared(), isFalse);
        withdrawal.release.complete();
        await settle([alice, bob]);
        expect(shared(), isFalse);
        switch (change) {
          case 'group opt-out':
            await alice.updateShareIdentifyingCarriersWithGroups(true);
          case 'contact opt-out':
            await alice.updateContactRoutingPreferences(peer.deviceId, peer.routing);
          case 'removal':
            await addEmail();
        }
        await settle([alice, bob]);
        expect(shared(), isTrue);
      });
    }

    for (final changed in [false, true]) {
      test('a failed group email withdrawal on reconnect, re-paired=$changed', () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final vault = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: vault,
        );
        final bob = await _createController(relayClient: relay, displayName: 'Bob');
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        const kind = TransportKind.deltaChat;
        await network.join(alice, 'alice@mail.example', kind: kind);
        await alice.updateShareIdentifyingCarriersWithGroups(true);
        await _pairControllers(alice, bob);
        await settle([alice, bob]);
        bool shared() => bob.contacts.single.groupCarrierAddresses!.containsKey(kind);
        expect(shared(), isTrue);
        final aliceId = alice.identity!.deviceId;
        var offline = true;
        final attempts = <String>{};
        relay.shouldFailStore = (_, _, _, _, envelope) {
          if (envelope.senderDeviceId != aliceId ||
              envelope.kind != 'contact_exchange') {
            return false;
          }
          attempts.add(envelope.messageId);
          return offline;
        };
        await alice.updateShareIdentifyingCarriersWithGroups(false);
        await settle([alice, bob]);
        expect(attempts, isNotEmpty);
        expect(shared(), isTrue);
        offline = false;
        attempts.clear();
        await alice.checkContactRoutes(
          alice.contacts.single,
          exchangeRouteUpdate: false,
        );
        if (changed) {
          await alice.flushPendingChanges();
          final contacts = vault._snapshot.contacts;
          contacts[0] = contacts.single.copyWith(pairingRequestId: 'after');
          expect(alice.contacts.single, same(contacts.single));
        }

        Future<void> check(String text) async {
          await bob.sendMessage(contact: bob.contacts.single, body: text);
          await settle([alice, bob]);
          expect(alice.messagesFor(bob.identity!.deviceId).last.body, text);
          await Future<void>.delayed(const Duration(milliseconds: 650));
          await settle([alice, bob]);
        }
        await check('back');
        expect(shared(), changed);
        expect(bob.contacts.single.carrierAddress(kind), 'alice@mail.example');
        expect(attempts.length, changed ? 0 : inInclusiveRange(1, 2));
        attempts.clear();
        await check('again');
        expect(attempts, isEmpty);
      });
    }

    test(
      'a carrier enabled while the contact was away reaches it later',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        // Bob is unreachable while Alice turns the carrier on.
        relay.shouldFailStore = (_, _, _, recipient, _) =>
            recipient == bob.identity!.deviceId;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await settle([alice, bob]);
        expect(bob.contacts.single.carrierAddress(TransportKind.nostr), isNull);

        // Back in touch: the next path check carries Alice's carrier digest.
        relay.shouldFailStore = null;
        await alice.checkContactRoutes(alice.contacts.single);
        await settle([alice, bob]);
        expect(
          bob.contacts.single.carrierAddress(TransportKind.nostr),
          'npub-alice|wss://relay.one',
        );
      },
    );

    test('with every transport but one carrier switched off, contacts are '
        'reached over it', () async {
      // The lab's serve mode: carriers first, pairing with everything on,
      // then one carrier alone at runtime.
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      await network.join(
        alice,
        'alice@mail.example',
        kind: TransportKind.deltaChat,
      );
      await network.join(
        bob,
        'bob@mail.example',
        kind: TransportKind.deltaChat,
      );
      await _pairControllers(alice, bob);
      await settle([alice, bob]);
      expect(
        alice.contacts.single.carrierAddress(TransportKind.nostr),
        'npub-bob|wss://relay.two',
      );
      for (final controller in [alice, bob]) {
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            lanEnabled: false,
            transportPolicies: {
              for (final kind in TransportKind.values)
                kind: kind == TransportKind.nostr
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
            },
          ),
        );
      }
      relay.shouldFailStore = (_, _, _, _, _) => true;
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'over Nostr alone',
      );
      await settle([alice, bob]);
      expect(
        bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'over Nostr alone'),
        isTrue,
      );
    });

    test('a carrier switched off and on again still reaches contacts, with '
        'no other route left', () async {
      // The mesh in a blackout: paused while other routes worked, then the
      // only one. Its address must not have been forgotten meanwhile.
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      await network.join(
        alice,
        'alice@mail.example',
        kind: TransportKind.deltaChat,
      );
      await network.join(
        bob,
        'bob@mail.example',
        kind: TransportKind.deltaChat,
      );
      await _pairControllers(alice, bob);
      await settle([alice, bob]);
      Future<void> only(TransportKind kept) async {
        for (final controller in [alice, bob]) {
          await controller.updateGlobalConnectivity(
            controller.identity!.connectivity.copyWith(
              lanEnabled: false,
              transportPolicies: {
                for (final kind in TransportKind.values)
                  kind: kind == kept
                      ? TransportPolicy.automatic
                      : TransportPolicy.disabled,
              },
            ),
          );
        }
        // Each tells the other what it can be reached on now.
        for (final controller in [alice, bob]) {
          await controller.checkContactRoutes(controller.contacts.single);
        }
        await settle([alice, bob]);
      }

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await only(TransportKind.nostr);
      await only(TransportKind.deltaChat);
      expect(
        alice.contacts.single.carrierAddress(TransportKind.deltaChat),
        'bob@mail.example',
      );
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'over mail alone, after a pause',
      );
      await settle([alice, bob]);
      expect(
        bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'over mail alone, after a pause'),
        isTrue,
      );
    });

    test('contacts can be added over a carrier alone', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      // No relay, LAN or Iroh between them: only the carrier.
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final invite = await bob.buildInvite();
      expect(invite.encodePayload(), startsWith('ci7|'));
      expect(invite.encodeCompatiblePayload(), startsWith('ci6|'));
      expect(ContactInvite.decodePayload(invite.encodePayload()).carrierHints, {
        TransportKind.nostr: 'npub-bob|wss://relay.two',
      });

      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: invite.encodePayload(),
        codephrase: '',
      );
      final aliceId = alice.identity!.deviceId;
      for (
        var round = 0;
        round < 20 &&
            !bob.pendingContactRequests.any((r) => r.senderDeviceId == aliceId);
        round++
      ) {
        await settle([alice, bob]);
      }
      final request = bob.pendingContactRequests.singleWhere(
        (r) => r.senderDeviceId == aliceId,
      );
      await bob.approvePendingContactRequest(request.id);
      for (
        var round = 0;
        round < 20 &&
            alice.contacts.single.pairingState != ContactPairingState.accepted;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(alice.contacts.single.pairingState, ContactPairingState.accepted);

      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'hi via nostr',
      );
      for (
        var round = 0;
        round < 20 &&
            !bob.messagesFor(aliceId).any((m) => m.body == 'hi via nostr');
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(
        bob
            .messagesFor(aliceId)
            .singleWhere((m) => m.body == 'hi via nostr')
            .route,
        MessageRoute.nostrCarrier,
      );
    });

    // Meaningful on carriers that authenticate senders (Nostr events are
    // signed, Matrix homeservers vouch for user ids); email and Tor senders
    // are self-claimed, where it only filters accidents.
    test(
      'a first contact counts only from the address its invite names',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(bob, 'npub-bob|wss://relay.two');
        relay.shouldFailStore = (_, _, _, _, _) => true;
        network.holdFrom.add('npub-alice');
        await alice.addContactFromInvite(
          alias: 'Bob',
          payload: (await bob.buildInvite()).encodePayload(),
          codephrase: '',
        );
        await settle([alice, bob]);
        expect(network.held, isNotEmpty);
        // Mallory replays Alice's request from her own address.
        for (final (_, to, frame) in network.held) {
          network.deliver('npub-mallory', to, frame);
        }
        await settle([alice, bob]);
        expect(bob.pendingContactRequests, isEmpty);
        // From Alice's own address it is a request.
        network.holdFrom.clear();
        for (final (from, to, frame) in network.held) {
          network.deliver(from, to, frame);
        }
        await settle([alice, bob]);
        expect(
          bob.pendingContactRequests.map((r) => r.senderDeviceId),
          contains(alice.identity!.deviceId),
        );
      },
    );

    testWidgets(
      'the invite screen shows the extended invite, legacy on request',
      (tester) async {
        late MessengerController alice;
        late ContactInvite invite;
        final network = _FakeCarrierNetwork();
        await tester.runAsync(() async {
          alice = await _createController(
            relayClient: _FakeRelayClient(),
            displayName: 'Alice',
          );
          await network.join(alice, 'npub-alice|wss://relay.one');
          invite = await alice.buildInvite();
        });
        addTearDown(alice.dispose);
        Future<void> show(ContactInvite invite) async {
          await tester.pumpWidget(
            MaterialApp(
              home: app.InviteScreen(
                key: ValueKey(invite.encodePayload()),
                controller: alice,
                invite: invite,
                palette: app.ConestPalette(),
              ),
            ),
          );
          await tester.pump();
        }

        await show(invite);
        String shownPayload() => tester
            .widgetList<SelectableText>(find.byType(SelectableText))
            .map((text) => text.data ?? '')
            // An invite, not a codephrase that happens to start with "ci".
            .firstWhere((text) => RegExp(r'^ci\d\|').hasMatch(text));
        final code = currentPairingCodeSnapshotForPayload(
          invite.encodeCompatiblePayload(),
        ).codephrase;
        expect(shownPayload(), startsWith('ci7|'));
        expect(find.text(code), findsWidgets);
        await tester.ensureVisible(find.byKey(const ValueKey('invite-legacy')));
        await tester.tap(find.byKey(const ValueKey('invite-legacy')));
        await tester.pump();
        expect(shownPayload(), startsWith('ci6|'));
        expect(find.text(code), findsWidgets);

        // A very long carrier address makes the invite Beam-first.
        final long = invite.copyWithCarrierHints({
          TransportKind.nostr: 'npub-alice|${'wss://relay.example/' * 60}',
        }, 'sig');
        await show(long);
        expect(find.byKey(const ValueKey('invite-beam-first')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test(
      'group members who are not contacts reach each other over carriers',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(bob, 'npub-bob|wss://relay.two');
        await network.join(carol, 'npub-carol|wss://relay.three');
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await settle(people);
        final group = await alice.createGroup(
          title: 'Three',
          members: alice.contacts,
        );
        await settle(people);
        expect(
          bob.contacts.map((c) => c.deviceId),
          isNot(contains(carol.identity!.deviceId)),
        );
        final carolProfile = bob.groups.single.memberProfileFor(
          carol.identity!.deviceId,
        )!;
        expect(
          carolProfile.carrierAddresses[TransportKind.nostr],
          'npub-carol|wss://relay.three',
        );
        // Bob and Carol cannot use relays between them.
        final bobId = bob.identity!.deviceId;
        final carolId = carol.identity!.deviceId;
        relay.shouldFailStore = (_, _, _, recipient, envelope) =>
            (envelope.senderDeviceId == carolId && recipient == bobId) ||
            (envelope.senderDeviceId == bobId && recipient == carolId);
        await carol.sendGroupMessage(groupId: group.groupId, body: 'hi Bob');
        for (
          var round = 0;
          round < 20 &&
              !bob
                  .messagesForGroup(group.groupId)
                  .any((m) => m.body == 'hi Bob');
          round++
        ) {
          await settle(people);
        }
        final got = bob
            .messagesForGroup(group.groupId)
            .singleWhere((m) => m.body == 'hi Bob');
        expect(got.route, MessageRoute.nostrCarrier);
      },
    );

    test('group co-members add each other over a carrier', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final people = <MessengerController>[];
      for (final name in ['Alice', 'Bob', 'Carol']) {
        final person = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(person.dispose);
        people.add(person);
      }
      final [alice, bob, carol] = people;
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      await network.join(carol, 'npub-carol|wss://relay.three');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await settle(people);
      await alice.createGroup(title: 'Three', members: alice.contacts);
      await settle(people);
      final bobId = bob.identity!.deviceId;
      final carolId = carol.identity!.deviceId;
      relay.shouldFailStore = (_, _, _, recipient, envelope) =>
          (envelope.senderDeviceId == carolId && recipient == bobId) ||
          (envelope.senderDeviceId == bobId && recipient == carolId);
      // The group profile must not stand in for a contact being added.
      await bob.addContactFromInvite(
        alias: 'Carol',
        payload: (await carol.buildInvite()).encodePayload(),
        codephrase: '',
      );
      for (
        var round = 0;
        round < 20 &&
            !carol.pendingContactRequests.any((r) => r.senderDeviceId == bobId);
        round++
      ) {
        await settle(people);
        await bob.retryContactPairingNow(carolId);
      }
      expect(
        carol.pendingContactRequests.map((r) => r.senderDeviceId),
        contains(bobId),
      );
      await carol.approvePendingContactRequest(
        carol.pendingContactRequests
            .singleWhere((r) => r.senderDeviceId == bobId)
            .id,
      );
      ContactPairingState bobSeesCarol() =>
          bob.contacts.singleWhere((c) => c.deviceId == carolId).pairingState;
      for (
        var round = 0;
        round < 20 && bobSeesCarol() != ContactPairingState.accepted;
        round++
      ) {
        await settle(people);
      }
      expect(bobSeesCarol(), ContactPairingState.accepted);
    });

    test('email addresses reach group members only when allowed', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final people = <MessengerController>[];
      for (final name in ['Alice', 'Bob', 'Carol']) {
        final person = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(person.dispose);
        people.add(person);
      }
      final [alice, bob, carol] = people;
      await network.join(carol, 'npub-carol|wss://relay.three');
      await network.join(
        carol,
        'carol@chat.example',
        kind: TransportKind.deltaChat,
      );
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await settle(people);
      await alice.createGroup(title: 'Three', members: alice.contacts);
      await settle(people);
      final carolId = carol.identity!.deviceId;
      Map<TransportKind, String> seenByBob() =>
          bob.groups.single.memberProfileFor(carolId)!.carrierAddresses;
      // Alice, a contact, knows both.
      expect(
        alice.contacts
            .singleWhere((c) => c.deviceId == carolId)
            .carrierAddresses
            .keys,
        contains(TransportKind.deltaChat),
      );
      // Bob, only a group member, learns the pseudonymous Nostr key.
      expect(seenByBob()[TransportKind.nostr], 'npub-carol|wss://relay.three');
      expect(seenByBob(), isNot(contains(TransportKind.deltaChat)));

      await carol.updateShareIdentifyingCarriersWithGroups(true);
      for (
        var round = 0;
        round < 20 && !seenByBob().containsKey(TransportKind.deltaChat);
        round++
      ) {
        await settle(people);
      }
      expect(seenByBob()[TransportKind.deltaChat], 'carol@chat.example');
    });

    test(
      'a member who keeps its email private does not email group peers',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await network.join(
          bob,
          'bob@chat.example',
          kind: TransportKind.deltaChat,
        );
        await network.join(carol, 'npub-carol|wss://relay.three');
        await network.join(
          carol,
          'carol@chat.example',
          kind: TransportKind.deltaChat,
        );
        await bob.updateShareIdentifyingCarriersWithGroups(true);
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await settle(people);
        final group = await alice.createGroup(
          title: 'Three',
          members: alice.contacts,
        );
        await settle(people);
        final bobId = bob.identity!.deviceId;
        final carolId = carol.identity!.deviceId;
        expect(
          carol.groups.single.memberProfileFor(bobId)!.carrierAddresses,
          contains(TransportKind.deltaChat),
        );
        expect(
          bob.groups.single.memberProfileFor(carolId)!.carrierAddresses,
          isNot(contains(TransportKind.deltaChat)),
        );
        relay.shouldFailStore = (_, _, _, recipient, envelope) =>
            (envelope.senderDeviceId == carolId && recipient == bobId) ||
            (envelope.senderDeviceId == bobId && recipient == carolId);
        network.frames.clear();
        await carol.sendGroupMessage(groupId: group.groupId, body: 'hi Bob');
        for (var round = 0; round < 5; round++) {
          await settle(people);
        }
        final leaked = network.frames
            .where((f) => f.$1 == 'carol@chat.example')
            .map((f) => f.$2)
            .toSet();
        expect(leaked, isNot(contains('bob@chat.example')));
      },
    );

    test(
      'a late older exchange does not share a withdrawn email again',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(carol, 'npub-carol|wss://relay.three');
        await network.join(
          carol,
          'carol@chat.example',
          kind: TransportKind.deltaChat,
        );
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await settle(people);
        await alice.createGroup(title: 'Three', members: alice.contacts);
        await settle(people);
        final aliceId = alice.identity!.deviceId;
        final carolId = carol.identity!.deviceId;
        Map<TransportKind, String> seenByBob() =>
            bob.groups.single.memberProfileFor(carolId)!.carrierAddresses;
        expect(seenByBob(), isNot(contains(TransportKind.deltaChat)));
        // Carol shares, but the exchange is slow (held on the carrier).
        relay.shouldFailStore = (_, _, _, recipient, envelope) =>
            envelope.senderDeviceId == carolId && recipient == aliceId;
        network.holdFrom.add('npub-carol');
        await carol.updateShareIdentifyingCarriersWithGroups(true);
        await settle([carol]);
        // She changes her mind; this one arrives at once.
        relay.shouldFailStore = null;
        network.holdFrom.clear();
        final held = List.of(network.held);
        network.held.clear();
        await carol.updateShareIdentifyingCarriersWithGroups(false);
        await settle(people);
        // The old one shows up late.
        for (final (from, to, frame) in held) {
          network.deliver(from, to, frame);
        }
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        expect(seenByBob(), isNot(contains(TransportKind.deltaChat)));
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      "an admin's update keeps the admin's own carrier addresses",
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol', 'Dave']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol, dave] = people;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(bob, 'npub-bob|wss://relay.two');
        await network.join(carol, 'npub-carol|wss://relay.three');
        await network.join(dave, 'npub-dave|wss://relay.four');
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await _pairControllers(bob, dave);
        await settle(people);
        final group = await alice.createGroup(
          title: 'Four',
          members: alice.contacts,
        );
        await settle(people);
        final bobId = bob.identity!.deviceId;
        await alice.setGroupMemberRole(
          groupId: group.groupId,
          memberDeviceId: bobId,
          role: GroupMemberRole.admin,
        );
        await settle(people);
        expect(
          carol.groups.single.memberProfileFor(bobId)!.carrierAddresses,
          contains(TransportKind.nostr),
        );
        await bob.addGroupMembers(
          groupId: group.groupId,
          members: [
            bob.contacts.singleWhere(
              (c) => c.deviceId == dave.identity!.deviceId,
            ),
          ],
        );
        await settle(people);
        expect(
          carol.groups.single.memberProfileFor(bobId)!.carrierAddresses,
          contains(TransportKind.nostr),
        );
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test(
      'withdrawing an email over a carrier reaches the group',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(carol, 'npub-carol|wss://relay.three');
        await network.join(
          carol,
          'carol@chat.example',
          kind: TransportKind.deltaChat,
        );
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await settle(people);
        await alice.createGroup(title: 'Three', members: alice.contacts);
        await settle(people);
        final aliceId = alice.identity!.deviceId;
        final carolId = carol.identity!.deviceId;
        Map<TransportKind, String> seenByBob() =>
            bob.groups.single.memberProfileFor(carolId)!.carrierAddresses;
        await carol.updateShareIdentifyingCarriersWithGroups(true);
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        expect(seenByBob(), contains(TransportKind.deltaChat));
        relay.shouldFailStore = (_, _, _, recipient, envelope) =>
            envelope.senderDeviceId == carolId && recipient == aliceId;
        await carol.updateShareIdentifyingCarriersWithGroups(false);
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        expect(
          alice.contacts
              .singleWhere((c) => c.deviceId == carolId)
              .groupCarrierAddresses,
          isNot(contains(TransportKind.deltaChat)),
        );
        expect(seenByBob(), isNot(contains(TransportKind.deltaChat)));
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test(
      'an owner withdrawing its email reaches every member',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Dave']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, dave] = people;
        await network.join(alice, 'npub-alice|wss://relay.one');
        await network.join(
          alice,
          'alice@chat.example',
          kind: TransportKind.deltaChat,
        );
        await alice.updateShareIdentifyingCarriersWithGroups(true);
        await _pairControllers(alice, bob);
        await _pairControllers(bob, dave);
        await settle(people);
        final group = await alice.createGroup(
          title: 'G',
          members: alice.contacts,
        );
        await settle(people);
        await alice.setGroupMemberRole(
          groupId: group.groupId,
          memberDeviceId: bob.identity!.deviceId,
          role: GroupMemberRole.admin,
        );
        await settle(people);
        await bob.addGroupMembers(
          groupId: group.groupId,
          members: [
            bob.contacts.singleWhere(
              (c) => c.deviceId == dave.identity!.deviceId,
            ),
          ],
        );
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        final aliceId = alice.identity!.deviceId;
        await alice.updateShareIdentifyingCarriersWithGroups(false);
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        expect(
          dave.groups.single.memberProfileFor(aliceId)!.carrierAddresses,
          isNot(contains(TransportKind.deltaChat)),
        );
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test(
      "a profile change racing an admin's add keeps the group whole",
      () async {
        final network = _FakeCarrierNetwork();
        // Bob reaches only Dave for a while: his copies to anyone else, and
        // anything to him, are lost on the way.
        var bobCutOff = false;
        late final String bobId;
        late final String daveId;
        final relay = _FakeRelayClient(
          shouldBlackholeStore: (_, _, _, recipient, envelope) =>
              bobCutOff &&
              (envelope.senderDeviceId == bobId && recipient != daveId ||
                  recipient == bobId),
        );
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol', 'Dave']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol, dave] = people;
        bobId = bob.identity!.deviceId;
        daveId = dave.identity!.deviceId;
        await network.join(carol, 'npub-carol|wss://relay.three');
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await _pairControllers(bob, dave);
        await settle(people);
        final group = await alice.createGroup(
          title: 'G',
          members: alice.contacts,
        );
        await settle(people);
        await alice.setGroupMemberRole(
          groupId: group.groupId,
          memberDeviceId: bobId,
          role: GroupMemberRole.admin,
        );
        await settle(people);
        bobCutOff = true;
        // Meanwhile Carol's profile changes, and the owner passes it on.
        await carol.updateShareIdentifyingCarriersWithGroups(true);
        await network.join(carol, 'npub-carol2|wss://relay.three');
        await settle([alice, carol]);
        await bob.addGroupMembers(
          groupId: group.groupId,
          members: [bob.contacts.singleWhere((c) => c.deviceId == daveId)],
        );
        await settle([bob, dave]);
        bobCutOff = false;
        bool whole() => [alice, bob, carol].every(
          (person) => person.groups.single.memberDeviceIds.contains(daveId),
        );
        // Bob's add is repeated once he is back; it must not be refused.
        for (var round = 0; round < 20 && !whole(); round++) {
          await bob.retryUnacknowledgedMessagesNow();
          await settle(people);
        }
        for (final person in [alice, bob, carol]) {
          expect(person.groups.single.memberDeviceIds, contains(daveId));
        }
        // Dave got Bob's old view of Carol; the owner sends the newer one.
        final carolId = carol.identity!.deviceId;
        String? carolFor(MessengerController person) => person.groups.single
            .memberProfileFor(carolId)
            ?.carrierAddresses[TransportKind.nostr];
        for (
          var round = 0;
          round < 20 &&
              [bob, dave].any(
                (person) => carolFor(person) != 'npub-carol2|wss://relay.three',
              );
          round++
        ) {
          await alice.retryUnacknowledgedMessagesNow();
          await settle(people);
        }
        expect(carolFor(bob), 'npub-carol2|wss://relay.three');
        expect(carolFor(dave), 'npub-carol2|wss://relay.three');
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test(
      'a group message does not take back the owner\'s profile number',
      () async {
        final network = _FakeCarrierNetwork();
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await network.join(carol, 'npub-carol|wss://relay.three');
        await network.join(
          carol,
          'carol@chat.example',
          kind: TransportKind.deltaChat,
        );
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await settle(people);
        final group = await alice.createGroup(
          title: 'Three',
          members: alice.contacts,
        );
        await settle(people);
        // A profile change noticed only when the owner next writes.
        await alice.updateBio('new bio');
        await alice.sendGroupMessage(groupId: group.groupId, body: 'hi');
        await settle(people);
        expect(
          alice.groups.single.profileRevision,
          greaterThanOrEqualTo(bob.groups.single.profileRevision),
        );
        // So the next change still reaches the members.
        final carolId = carol.identity!.deviceId;
        await carol.updateShareIdentifyingCarriersWithGroups(true);
        for (
          var round = 0;
          round < 10 &&
              !bob.groups.single
                  .memberProfileFor(carolId)!
                  .carrierAddresses
                  .containsKey(TransportKind.deltaChat);
          round++
        ) {
          await settle(people);
        }
        expect(
          bob.groups.single.memberProfileFor(carolId)!.carrierAddresses,
          contains(TransportKind.deltaChat),
        );
      },
    );

    test(
      "the owner's new name reaches a member who is not its contact",
      () async {
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Dave']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, dave] = people;
        await _pairControllers(alice, bob);
        await _pairControllers(bob, dave);
        await settle(people);
        final group = await alice.createGroup(
          title: 'G',
          members: alice.contacts,
        );
        await settle(people);
        final aliceId = alice.identity!.deviceId;
        await alice.setGroupMemberRole(
          groupId: group.groupId,
          memberDeviceId: bob.identity!.deviceId,
          role: GroupMemberRole.admin,
        );
        await settle(people);
        // Dave is Bob's contact only.
        await bob.addGroupMembers(
          groupId: group.groupId,
          members: [
            bob.contacts.singleWhere(
              (c) => c.deviceId == dave.identity!.deviceId,
            ),
          ],
        );
        for (var round = 0; round < 3; round++) {
          await settle(people);
        }
        String? aliceAtDave() =>
            dave.groups.single.memberProfileFor(aliceId)?.displayName;
        expect(aliceAtDave(), 'Alice');
        await alice.updateDisplayName('Alicia');
        await alice.sendGroupMessage(groupId: group.groupId, body: 'renamed');
        for (var round = 0; round < 10 && aliceAtDave() != 'Alicia'; round++) {
          await settle(people);
        }
        expect(aliceAtDave(), 'Alicia');
      },
    );

    test('a clock set back does not hold up profile changes', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      var offset = Duration.zero;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => DateTime.now().toUtc().add(offset),
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(bob.dispose);
      final people = [alice, bob];
      await network.join(
        alice,
        'alice@chat.example',
        kind: TransportKind.deltaChat,
      );
      await _pairControllers(alice, bob);
      await settle(people);
      await alice.createGroup(title: 'G', members: alice.contacts);
      await settle(people);
      final start = alice.groups.single.profileRevision;
      // Three changes use up the minute's allowance.
      for (final share in [true, false, true]) {
        await alice.updateShareIdentifyingCarriersWithGroups(share);
        await settle(people);
      }
      expect(alice.groups.single.profileRevision - start, 3);
      // An hour back, those three look like the future: they do not count.
      offset = const Duration(hours: -1);
      await alice.updateShareIdentifyingCarriersWithGroups(false);
      await settle(people);
      expect(alice.groups.single.profileRevision - start, 4);
    });

    test('reset retires a delayed group profile update', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      var now = DateTime.now().toUtc();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(bob.dispose);
      await network.join(
        alice,
        'alice@chat.example',
        kind: TransportKind.deltaChat,
      );
      await _pairControllers(alice, bob);
      final people = [alice, bob];
      await settle(people);
      await alice.createGroup(title: 'G', members: alice.contacts);
      await settle(people);
      final revision = alice.groups.single.profileRevision;
      for (final share in [true, false, true]) {
        await alice.updateShareIdentifyingCarriersWithGroups(share);
        await settle(people);
      }
      expect(alice.groups.single.profileRevision, revision + 3);
      // A unique remaining interval identifies this timer among app timers.
      const offset = Duration(microseconds: 4317);
      now = now.add(offset);
      final timers = <Timer>[];
      await runZoned(() async {
        await alice.updateShareIdentifyingCarriersWithGroups(false);
        await settle(people);
      }, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          final timer = parent.createTimer(zone, delay, callback);
          if (delay == const Duration(minutes: 1) - offset) timers.add(timer);
          return timer;
        },
      ));
      expect(alice.groups.single.profileRevision, revision + 3);
      expect(timers, hasLength(1));
      expect(timers.single.isActive, isTrue);
      await alice.resetIdentity();
      expect(timers.single.isActive, isFalse);
    });

    test('a mutual add works over a carrier alone', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final aliceInvite = await alice.buildInvite();
      final bobInvite = await bob.buildInvite();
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
        round < 15 &&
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
    });

    test('junk from strangers does not block a first contact', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      await network.join(bob, 'npub-bob|wss://relay.two');
      relay.shouldFailStore = (_, _, _, _, _) => true;
      for (var i = 0; i < 100; i++) {
        network.deliver(
          'npub-mallory$i',
          'npub-bob|wss://relay.two',
          Uint8List.fromList(List<int>.filled(80, i)),
        );
      }
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      for (
        var round = 0;
        round < 5 && bob.pendingContactRequests.isEmpty;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(bob.pendingContactRequests, isNotEmpty);
    });

    test('the shown codephrase works with an extended invite', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(alice, 'npub-alice|wss://relay.one');
      final invite = await alice.buildInvite();
      final code = currentPairingCodeSnapshotForPayload(
        invite.encodeCompatiblePayload(),
      ).codephrase;
      await bob.addContactFromInvite(
        alias: 'Alice',
        payload: invite.encodePayload(),
        codephrase: code,
      );
      expect(bob.contacts.single.deviceId, alice.identity!.deviceId);
    });

    test('a ci7 invite with altered carrier hints is refused', () async {
      final relay = _FakeRelayClient();
      final network = _FakeCarrierNetwork();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await network.join(bob, 'npub-bob|wss://relay.two');
      final payload = (await bob.buildInvite()).encodePayload();
      final tampered = payload.replaceFirst(
        Uri.encodeComponent('npub-bob|wss://relay.two'),
        Uri.encodeComponent('npub-mallory|wss://relay.two'),
      );
      expect(tampered, isNot(payload));
      await expectLater(
        alice.addContactFromInvite(
          alias: 'Bob',
          payload: tampered,
          codephrase: '',
        ),
        throwsA(anything),
      );
      expect(alice.contacts, isEmpty);
    });

    test('contacts learn each other\'s carrier address', () async {
      final (alice, bob, _, _) = await linkedPair();
      expect(
        alice.contacts.single.carrierAddress(TransportKind.nostr),
        'npub-bob|wss://relay.two',
      );
      expect(
        bob.contacts.single.carrierAddress(TransportKind.nostr),
        'npub-alice|wss://relay.one',
      );
    });

    test(
      'messages arrive sealed over the carrier with its route mark',
      () async {
        final (alice, bob, network, relay) = await linkedPair();
        relay.shouldFailStore = (_, _, _, _, _) => true;
        await alice.sendMessage(
          contact: alice.contacts.single,
          body: 'via nostr',
        );
        final aliceId = alice.identity!.deviceId;
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline) &&
            !bob.messagesFor(aliceId).any((m) => m.body == 'via nostr')) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final received = bob
            .messagesFor(aliceId)
            .singleWhere((m) => m.body == 'via nostr');
        expect(received.route, MessageRoute.nostrCarrier);
        expect(network.frames, isNotEmpty);
        for (final (_, _, frame) in network.frames) {
          final raw = utf8.decode(frame, allowMalformed: true);
          expect(raw, isNot(contains('via nostr')));
          expect(raw, isNot(contains('direct_message')));
        }
      },
    );

    test('a frame from an unknown sender is ignored', () async {
      final (alice, bob, network, _) = await linkedPair();
      network.deliver(
        'npub-mallory',
        'npub-alice|wss://relay.one',
        carrierBinaryFrames(
          CarrierFraming.nostr,
          Uint8List.fromList(List<int>.filled(64, 1)),
        ).single,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(alice.messagesFor(bob.identity!.deviceId), isEmpty);
    });

    test('turning a carrier off for a contact withdraws the address', () async {
      final (alice, bob, _, _) = await linkedPair();
      final bobOnAlice = alice.contacts.single;
      await alice.updateContactRoutingPreferences(
        bobOnAlice.deviceId,
        bobOnAlice.routing.copyWith(
          transportPolicies: {
            ...bobOnAlice.routing.transportPolicies,
            TransportKind.nostr: TransportPolicy.disabled,
          },
        ),
      );
      await settle([alice, bob]);
      expect(bob.contacts.single.carrierAddress(TransportKind.nostr), isNull);
      expect(
        alice.contacts.single.carrierAddress(TransportKind.nostr),
        'npub-bob|wss://relay.two',
      );
    });

    test('a held unregister cannot remove a newer carrier', () async {
      final (alice, controller, network, relay) = await linkedPair();
      const address = 'npub-bob|wss://relay.two';
      final channel = _HeldCarrierStop(address);
      final old = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(old, advertise: false);
      network._byAddress[address] = old;
      final removing = controller.unregisterCarrierTransport(TransportKind.nostr);
      await channel.stopEntered.future;
      final replacement = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(_FakeCarrierChannel(network, address));
      await controller.registerCarrierTransport(replacement, advertise: false);
      network._byAddress[address] = replacement;
      expect(controller.carrierTransport(TransportKind.nostr), same(replacement));
      channel.firstStop.complete();
      await removing;
      expect(controller.carrierTransport(TransportKind.nostr), same(replacement));
      relay.shouldFailStore = (_, _, _, _, _) => true;
      await alice.sendMessage(contact: alice.contacts.single, body: 'replacement receives');
      await _waitForIroh(() => controller.messagesFor(alice.identity!.deviceId)
          .any((message) => message.body == 'replacement receives'));
      expect(controller.messagesFor(alice.identity!.deviceId)
          .any((message) => message.body == 'replacement receives'), isTrue);
    });

    test('a held unregister cannot remove a re-registered same carrier', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice');
      addTearDown(controller.dispose);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      final removing = controller.unregisterCarrierTransport(TransportKind.nostr);
      await channel.stopEntered.future;
      final other = CarrierTransportAdapter(kind: TransportKind.telegram,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(_FakeCarrierChannel(_FakeCarrierNetwork(), 'bot-other'));
      await controller.registerCarrierTransport(other, advertise: false);
      await controller.registerCarrierTransport(carrier, advertise: false);
      channel.firstStop.complete();
      await removing;
      expect(controller.carrierTransport(TransportKind.nostr), same(carrier));
      expect(controller.carrierTransport(TransportKind.telegram), same(other));
      await controller.unregisterCarrierTransport(TransportKind.nostr);
      expect(controller.carrierTransport(TransportKind.nostr), isNull);
    });

    test('a held register cannot replace a newer carrier', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice');
      addTearDown(controller.dispose);
      final channel = _HeldCarrierStop();
      final old = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(old, advertise: false);
      CarrierTransportAdapter next(String address) => CarrierTransportAdapter(
          kind: TransportKind.nostr, sealer: controller.carrierSealer,
          framing: CarrierFraming.nostr)
        ..attach(_FakeCarrierChannel(_FakeCarrierNetwork(), address));
      final stale = next('npub-stale');
      final pending = controller.registerCarrierTransport(stale, advertise: false);
      await channel.stopEntered.future;
      final latest = next('npub-latest');
      await controller.registerCarrierTransport(latest, advertise: false);
      channel.firstStop.complete();
      await pending;
      expect(controller.carrierTransport(TransportKind.nostr), same(latest));
    });

    test('a changed registry binding refuses stale public cleanup', () async {
      final registry = TransportRegistry(const []);
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        transportRegistryFactory: (_) async => registry);
      addTearDown(controller.dispose);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      expect(registry.adapterFor(TransportKind.nostr), same(carrier));
      final pending = controller.unregisterCarrierTransport(TransportKind.nostr);
      await channel.stopEntered.future;
      registry.register(carrier);
      channel.firstStop.complete();
      await expectLater(pending, throwsStateError);
      expect(registry.adapterFor(TransportKind.nostr), same(carrier));
      expect(controller.carrierTransport(TransportKind.nostr), same(carrier));
      await controller.unregisterCarrierTransport(TransportKind.nostr);
      expect(registry.adapterFor(TransportKind.nostr), isNull);
    });

    test('registry stop does not strand a pending carrier removal', () async {
      final registry = TransportRegistry(const []);
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        transportRegistryFactory: (_) async => registry);
      addTearDown(controller.dispose);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      final pending = controller.unregisterCarrierTransport(TransportKind.nostr);
      await channel.stopEntered.future;
      await registry.stop();
      channel.firstStop.complete();
      await pending;
      expect(registry.adapterFor(TransportKind.nostr), isNull);
      expect(controller.carrierTransport(TransportKind.nostr), isNull);
    });

    test('removing a carrier clears the address at the contact', () async {
      final (alice, bob, _, _) = await linkedPair();
      await bob.unregisterCarrierTransport(TransportKind.nostr);
      await settle([alice, bob]);
      expect(alice.contacts.single.carrierAddress(TransportKind.nostr), isNull);
    });
  });

  group('Nostr private messages', () {
    Future<void> until(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    test('chats with people on other Nostr apps, alone or in groups', () async {
      final nostr = FakeNostrRelays();
      for (final url in [
        'wss://alice.relay',
        'wss://other.relay',
        'wss://purplepag.es',
      ]) {
        nostr.relay(url);
      }
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: nostr.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableNostrDirect(relays: [Uri.parse('wss://alice.relay')]);
      final aliceKey = alice.nostrPublicKey!;
      expect(alice.nostrNpub, startsWith('npub1'));

      // Someone using another NIP-17 app, and a friend of theirs.
      NostrDirectService other(int seed, List<NostrDirectMessage> got) {
        final service = NostrDirectService(
          secretKey: Uint8List.fromList(List.filled(32, seed)),
          relays: [Uri.parse('wss://other.relay')],
          onMessage: got.add,
          connector: nostr.connect,
        )..start();
        addTearDown(service.stop);
        return service;
      }

      final bobGot = <NostrDirectMessage>[];
      final carolGot = <NostrDirectMessage>[];
      final bob = other(7, bobGot);
      final carol = other(8, carolGot);
      await until(() => nostr.relay('wss://purplepag.es').stored.length >= 3);

      await bob.send([aliceKey], 'hi Alice, from another app');
      await until(() => alice.nostrChats.chats.isNotEmpty);
      final chat = alice.nostrChats.chats.values.single;
      expect(chat.people, [bob.publicKey]);
      expect(chat.messages.single.text, 'hi Alice, from another app');
      expect(chat.unread, 1);

      await alice.sendNostrMessage(chat.key, 'hello Bob');
      await until(() => bobGot.any((m) => m.content == 'hello Bob'));
      expect(bobGot.last.author, aliceKey);
      expect(alice.nostrChats.chats[chat.key]!.messages.last.outgoing, isTrue);

      // A group: its own chat, with everyone in it.
      await bob.send(
        [aliceKey, carol.publicKey],
        'hello both',
        subject: 'Weekend',
      );
      await until(() => alice.nostrChats.chats.length == 2);
      final group = alice.nostrChats.chats.values.singleWhere(
        (chat) => chat.isGroup,
      );
      expect(group.people.toSet(), {bob.publicKey, carol.publicKey});
      expect(group.subject, 'Weekend');
      await alice.sendNostrMessage(group.key, 'count me in');
      await until(
        () =>
            bobGot.any((m) => m.content == 'count me in') &&
            carolGot.any((m) => m.content == 'count me in'),
      );
      expect(
        carolGot.singleWhere((m) => m.content == 'count me in').participants,
        {aliceKey, bob.publicKey, carol.publicKey},
      );

      // Off and on again: the same address.
      await alice.disableNostrDirect();
      expect(alice.nostrDirectConfig, isNull);
      expect(alice.nostrChats.chats, hasLength(2));
      await alice.enableNostrDirect();
      expect(alice.nostrPublicKey, aliceKey);
    });

    test('a message dated in the future is shown as arriving now', () async {
      final nostr = FakeNostrRelays()
        ..relay('wss://alice.relay')
        ..relay('wss://purplepag.es');
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: nostr.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableNostrDirect(relays: [Uri.parse('wss://alice.relay')]);
      final stranger = Uint8List.fromList(List.filled(32, 9));
      final wraps = Nip17.wrap(
        secretKey: stranger,
        recipients: [alice.nostrPublicKey!],
        content: 'from the year 2999',
        now: DateTime.utc(2999),
      );
      final forAlice = wraps
          .singleWhere((entry) => entry.$1 == alice.nostrPublicKey)
          .$2;
      nostr.relay('wss://alice.relay').inject(forAlice);
      await until(() => alice.nostrChats.chats.isNotEmpty);
      final at = alice.nostrChats.chats.values.single.messages.single.at;
      expect(at.isBefore(DateTime.now().add(const Duration(hours: 1))), isTrue);
    });

    test('Nostr messages run with Conest, not in Matrix-only mode', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: FakeNostrRelays().connect,
      );
      addTearDown(alice.dispose);
      await alice.setAppMode(AppMode.matrixOnly);
      expect(alice.enableNostrDirect, throwsStateError);
      expect(alice.nostrDirectConfig, isNull);
    });

    test('a new chat takes npubs and profiles, not junk', () async {
      final nostr = FakeNostrRelays()..relay('wss://alice.relay');
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: nostr.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableNostrDirect(relays: [Uri.parse('wss://alice.relay')]);
      const npub =
          'npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg';
      final key = await alice.startNostrChat(npub);
      expect(
        key,
        '7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e',
      );
      expect(() => alice.startNostrChat('hello'), throwsArgumentError);
      expect(() => alice.startNostrChat(alice.nostrNpub!), throwsArgumentError);
    });
  });

  group('Nostr carrier', () {
    test('a superseded Nostr setup still reports its persistence failure', () async {
      final vault = _DelayedVaultStore();
      final relays = FakeNostrRelays()..relay('wss://first.test');
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        vaultStore: vault, nostrConnector: relays.connect,
      );
      addTearDown(controller.dispose);
      await controller.flushPendingChanges();
      vault.writeStarted = Completer<void>();
      final release = vault.releaseWrite = Completer<void>();
      final enabling = controller.enableNostrCarrier(relays: ['wss://first.test']);
      final failed = expectLater(enabling, throwsA(isA<FileSystemException>()));
      await vault.writeStarted!.future;
      await controller.disableNostrCarrier();
      vault.failSaves = true;
      release.complete();
      await failed;
      vault.failSaves = false;
    });
    test('debug run records a superseded Nostr setup separately', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final relays = FakeNostrRelays();
      final root = Directory.systemTemp.createTempSync('conest_nostr_');
      addTearDown(() => root.deleteSync(recursive: true));
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        debugBuildId: 'test@abc',
        nostrConnector: (uri) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return relays.connect(uri);
        },
      );
      addTearDown(controller.dispose);
      final running = runDebugRequest(controller,
        const DebugRunRequest(what: 'none', carriers: ['nostr'], wait: Duration.zero),
        defaultReportPath: () async => '${root.path}/report.json');
      await entered.future;
      await controller.disableNostrCarrier();
      release.complete();
      await running;
      final report = jsonDecode(File('${root.path}/report.json').readAsStringSync()) as Map;
      final steps = report['steps'] as List;
      final step = steps.cast<Map>().singleWhere((s) => s['step'] == 'carrier nostr');
      expect(step['ok'], isFalse);
      expect(step['status'], 'superseded');
      expect(step.containsKey('error'), isFalse);
    });
    test('a held Nostr probe cannot overwrite a newer setup', () async {
      final relays = FakeNostrRelays();
      relays.relay('wss://first.test');
      relays.relay('wss://second.test');
      final entered = Completer<void>();
      final release = Completer<void>();
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: (uri) async {
          if (uri.host == 'first.test') {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
          return relays.connect(uri);
        },
      );
      addTearDown(controller.dispose);
      final probing = controller.enableNostrCarrier(candidates: ['wss://first.test']);
      await entered.future;
      await controller.enableNostrCarrier(relays: ['wss://second.test']);
      release.complete();
      await probing;
      expect(controller.nostrCarrierConfig?.relays, ['wss://second.test']);
    });
    test('a held Nostr probe cannot undo a later disable', () async {
      final relays = FakeNostrRelays();
      relays.relay('wss://first.test');
      final entered = Completer<void>();
      final release = Completer<void>();
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: (uri) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return relays.connect(uri);
        },
      );
      addTearDown(controller.dispose);
      final enabling = controller.enableNostrCarrier(candidates: ['wss://first.test']);
      await entered.future;
      await controller.disableNostrCarrier();
      release.complete();
      await enabling;
      expect(controller.nostrCarrierConfig, isNull);
      expect(controller.nostrChannel, isNull);
    });
    test('a reentrant registration prevents the old Nostr disable cleanup', () async {
      final relays = FakeNostrRelays();
      relays.relay('wss://first.test');
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: relays.connect,
      );
      addTearDown(controller.dispose);
      expect(await controller.enableNostrCarrier(relays: ['wss://first.test']), isTrue);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      Future<void>? registering;
      channel.onFirstStop = () {
        registering = controller.registerCarrierTransport(carrier, advertise: false);
      };
      final disabling = controller.disableNostrCarrier();
      await channel.stopEntered.future;
      channel.firstStop.complete();
      await disabling;
      await registering;
      expect(controller.nostrCarrierConfig?.relays, ['wss://first.test']);
    });
    test('a rejected Nostr setup does not cancel an in-flight disable', () async {
      final relays = FakeNostrRelays();
      relays.relay('wss://first.test');
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: relays.connect,
      );
      addTearDown(controller.dispose);
      await controller.enableNostrCarrier(relays: ['wss://first.test']);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      final disabling = controller.disableNostrCarrier();
      await channel.stopEntered.future;
      await expectLater(controller.enableNostrCarrier(relays: []), throwsArgumentError);
      channel.firstStop.complete();
      await disabling;
      expect(controller.nostrCarrierConfig, isNull);
      expect(controller.nostrChannel, isNull);
    });
    test('a held disable does not erase a newer Nostr setup', () async {
      final relays = FakeNostrRelays();
      relays.relay('wss://first.test');
      relays.relay('wss://second.test');
      final controller = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice',
        nostrConnector: relays.connect,
      );
      addTearDown(controller.dispose);
      await controller.enableNostrCarrier(relays: ['wss://first.test']);
      final channel = _HeldCarrierStop();
      final carrier = CarrierTransportAdapter(kind: TransportKind.nostr,
          sealer: controller.carrierSealer, framing: CarrierFraming.nostr)
        ..attach(channel);
      await controller.registerCarrierTransport(carrier, advertise: false);
      final disabling = controller.disableNostrCarrier();
      await channel.stopEntered.future;
      await controller.enableNostrCarrier(relays: ['wss://second.test']);
      channel.firstStop.complete();
      await disabling;
      expect(controller.nostrCarrierConfig?.relays, ['wss://second.test']);
      expect(controller.nostrChannel, isNotNull);
    });
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<void> until(bool Function() condition) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!condition() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    test(
      'two devices talk over Nostr relays when Conest relays fail',
      () async {
        final relays = FakeNostrRelays();
        final inbox = relays.relay('wss://inbox.test', requireAuth: true);
        relays.relay('wss://public.test');
        final relay = _FakeRelayClient();
        final aliceVault = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: aliceVault,
          nostrConnector: relays.connect,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          nostrConnector: relays.connect,
        );
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.enableNostrCarrier(relays: ['wss://inbox.test']);
        await bob.enableNostrCarrier(relays: ['wss://public.test']);
        await settle([alice, bob]);
        final aliceAddress = alice.nostrChannel!.localAddress!;
        expect(
          bob.contacts.single.carrierAddress(TransportKind.nostr),
          aliceAddress,
        );
        expect(
          alice.contacts.single.carrierAddress(TransportKind.nostr),
          bob.nostrChannel!.localAddress,
        );

        relay.shouldFailStore = (_, _, _, _, _) => true;
        await bob.sendMessage(contact: bob.contacts.single, body: 'over nostr');
        final bobId = bob.identity!.deviceId;
        await until(
          () => alice.messagesFor(bobId).any((m) => m.body == 'over nostr'),
        );
        final received = alice
            .messagesFor(bobId)
            .singleWhere((m) => m.body == 'over nostr');
        expect(received.route, MessageRoute.nostrCarrier);
        expect(inbox.stored, isNotEmpty);
        for (final event in inbox.stored) {
          expect(event.content, isNot(contains('over nostr')));
        }

        // After a restart the same key and relays come back.
        alice.dispose();
        final restarted = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: aliceVault,
          createIdentity: false,
          nostrConnector: relays.connect,
        );
        addTearDown(restarted.dispose);
        expect(restarted.nostrChannel?.localAddress, aliceAddress);
        await bob.sendMessage(contact: bob.contacts.single, body: 'again');
        await until(
          () => restarted.messagesFor(bobId).any((m) => m.body == 'again'),
        );
        expect(
          restarted.messagesFor(bobId).map((m) => m.body),
          contains('again'),
        );
      },
    );

    test(
      'a shut-down relay in a saved setup is replaced and re-announced',
      () async {
        final relays = FakeNostrRelays()..relay('wss://public.test');
        final relay = _FakeRelayClient();
        final aliceVault = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: aliceVault,
          nostrConnector: relays.connect,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          nostrConnector: relays.connect,
        );
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.enableNostrCarrier(
          relays: ['wss://relay.0xchat.com', 'wss://public.test'],
        );
        await settle([alice, bob]);
        alice.dispose();

        final restarted = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: aliceVault,
          createIdentity: false,
          nostrConnector: relays.connect,
        );
        addTearDown(restarted.dispose);
        expect(restarted.nostrCarrierConfig!.relays, [
          'wss://relay.primal.net',
          'wss://public.test',
        ]);
        await settle([restarted, bob]);
        expect(
          bob.contacts.single.carrierAddress(TransportKind.nostr),
          restarted.nostrChannel!.localAddress,
        );
        expect(
          bob.contacts.single.carrierAddress(TransportKind.nostr),
          isNot(contains('0xchat')),
        );
      },
    );

    test('a new Nostr setup uses the relays that answer here', () async {
      final nostr = FakeNostrRelays();
      nostr.relay('wss://up1.test');
      nostr.relay('wss://up2.test');
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: nostr.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableNostrCarrier(
        candidates: ['wss://down.test', 'wss://up1.test', 'wss://up2.test'],
      );
      expect(alice.nostrCarrierConfig!.relays.toSet(), {
        'wss://up1.test',
        'wss://up2.test',
      });
    });

    test(
      'turning Nostr off withdraws the address and forgets the key',
      () async {
        final relays = FakeNostrRelays()..relay('wss://r.test');
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          nostrConnector: relays.connect,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          nostrConnector: relays.connect,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await alice.enableNostrCarrier(relays: ['wss://r.test']);
        await settle([alice, bob]);
        expect(
          bob.contacts.single.carrierAddress(TransportKind.nostr),
          isNotNull,
        );
        await alice.disableNostrCarrier();
        await settle([alice, bob]);
        expect(bob.contacts.single.carrierAddress(TransportKind.nostr), isNull);
        expect(alice.nostrCarrierConfig, isNull);
        expect(alice.carrierTransport(TransportKind.nostr), isNull);
      },
    );

    test('relay lists are checked', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nostrConnector: FakeNostrRelays().connect,
      );
      addTearDown(alice.dispose);
      for (final relays in [
        <String>[],
        ['http://relay.example'],
        ['wss://a.x', 'wss://b.x', 'wss://c.x', 'wss://d.x', 'wss://e.x'],
      ]) {
        await expectLater(
          alice.enableNostrCarrier(relays: relays),
          throwsArgumentError,
        );
      }
      expect(alice.nostrCarrierConfig, isNull);
      expect(defaultNostrRelays, hasLength(lessThanOrEqualTo(4)));
    });
  });

  group('Email carrier', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<void> until(bool Function() condition) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!condition() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    test('with Online off, setting up probes no server at all', () async {
      final contacted = <String>[];
      final nostr = FakeNostrRelays();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        internetRelayHost: null,
        mailConnector: (host, port, {required bool tls}) async {
          contacted.add(host);
          throw const SocketException('not reached');
        },
        nostrConnector: (url) {
          contacted.add(url.host);
          return nostr.connect(url);
        },
      );
      addTearDown(alice.dispose);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      await expectLater(alice.enableChatmailCarrier(), throwsStateError);
      final checks = await alice.checkInternetTransports(
        timeout: const Duration(milliseconds: 200),
      );
      expect(
        checks.every((check) => check.state != InternetTransportState.works),
        isTrue,
      );
      await alice.enableNostrCarrier();
      expect(contacted, isEmpty);
    });

    test('the setup check tries every chatmail server', () async {
      // Only the last server in the list answers here; the others never
      // do (a network that drops their connections).
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        internetRelayHost: null,
        nostrConnector: FakeNostrRelays().connect,
        mailConnector: (host, port, {required bool tls}) =>
            host == defaultChatmailDomains.last
            ? server.connect(host, port, tls: tls)
            : Completer<MailSocket>().future,
      );
      addTearDown(alice.dispose);
      final checks = await alice.checkInternetTransports(
        timeout: const Duration(seconds: 1),
      );
      expect(
        checks
            .firstWhere((check) => check.kind == TransportKind.deltaChat)
            .state,
        InternetTransportState.works,
      );
    });

    for (final (action, stopAt) in [
      ('remove during probe', 1),
      ('remove before login', 2),
      ('ask first', 2),
      ('pause and resume', 2),
      ('reset profile', 2),
    ]) {
      test('automatic Chatmail stops on $action', () async {
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        final blocked = Completer<void>();
        final resume = Completer<void>();
        var connections = 0;
        final vault = _MemoryVaultStore();
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          mailConnector: (host, port, {required bool tls}) async {
            if (++connections == stopAt) {
              blocked.complete();
              await resume.future;
            }
            return server.connect(host, port, tls: tls);
          },
        );
        addTearDown(alice.dispose);
        final setup = alice.setUpAutomaticChatmail(candidates: ['chat.test']);
        await blocked.future.timeout(const Duration(seconds: 5));
        try {
          final prefs = alice.identity!.connectivity;
          switch (action) {
            case 'ask first':
              await alice.updateGlobalConnectivity(
                prefs.copyWith(
                  transportPolicies: {
                    ...prefs.transportPolicies,
                    TransportKind.deltaChat: TransportPolicy.askBeforeUse,
                  },
                ),
              );
            case 'pause and resume':
              await alice.setCarrierPaused(TransportKind.deltaChat, true);
              await alice.setCarrierPaused(TransportKind.deltaChat, false);
            case 'reset profile':
              await alice.resetIdentity();
            default:
              await alice.disableEmailCarrier();
          }
        } finally {
          resume.complete();
        }
        await setup;
        expect(server.passwords.length, 0);
        expect(connections, stopAt);
        expect(alice.emailChannel, isNull);
        expect(alice.emailCarrierConfig, isNull);
        expect(
          (await vault.load()).carrierAccounts.containsKey('deltaChat'),
          isFalse,
        );
      });
    }

    test(
      'automatic Chatmail shares one signup and preserves it on restart',
      () async {
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        final vault = _MemoryVaultStore();
        final release = Completer<void>();
        var probes = 0;
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          mailConnector: (host, port, {required bool tls}) async {
            if (!release.isCompleted) {
              probes++;
              await release.future;
            }
            return server.connect(host, port, tls: tls);
          },
        );
        final first = alice.setUpAutomaticChatmail(candidates: ['chat.test']);
        final second = alice.setUpAutomaticChatmail(candidates: ['other.test']);
        release.complete();
        try {
          await Future.wait([first, second]);
          await alice.flushPendingChanges();
          expect(probes, 1);
          expect(server.passwords.length, 1);
          expect(alice.emailCarrierConfig!.mail.endsWith('@chat.test'), isTrue);
        } finally {
          alice.dispose();
        }
        final restarted = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          createIdentity: false,
          vaultStore: vault,
          mailConnector: server.connect,
        );
        addTearDown(restarted.dispose);
        await restarted.setUpAutomaticChatmail(candidates: ['other.test']);
        expect(server.passwords.length, 1);
        expect(
          server.passwords.containsKey(restarted.emailCarrierConfig!.mail),
          isTrue,
        );
      },
    );

    test(
      'an explicit mailbox supersedes automatic Chatmail before login',
      () async {
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        final blocked = Completer<void>();
        final resume = Completer<void>();
        var automaticConnections = 0;
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          mailConnector: (host, port, {required bool tls}) async {
            if (host == 'auto.test' && ++automaticConnections == 2) {
              blocked.complete();
              await resume.future;
            }
            return server.connect(host, port, tls: tls);
          },
        );
        addTearDown(alice.dispose);
        final setup = alice.setUpAutomaticChatmail(candidates: ['auto.test']);
        await blocked.future.timeout(const Duration(seconds: 5));
        try {
          await alice.enableChatmailCarrier('chosen.test');
        } finally {
          resume.complete();
        }
        await setup;
        expect(server.passwords.length, 1);
        expect(alice.emailCarrierConfig!.mail.endsWith('@chosen.test'), isTrue);
        expect(alice.emailCarrierConfig!.serverPicked, isFalse);
      },
    );

    test(
      'automatic Chatmail defers to ask-first while explicit setup works',
      () async {
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        var contacts = 0;
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          mailConnector: (host, port, {required bool tls}) {
            contacts++;
            return server.connect(host, port, tls: tls);
          },
        );
        addTearDown(alice.dispose);
        final prefs = alice.identity!.connectivity;
        await alice.updateGlobalConnectivity(
          prefs.copyWith(
            transportPolicies: {
              ...prefs.transportPolicies,
              TransportKind.deltaChat: TransportPolicy.askBeforeUse,
            },
          ),
        );
        await alice.setUpAutomaticChatmail(candidates: ['chat.test']);
        expect(contacts, 0);
        await alice.enableChatmailCarrier('chat.test');
        expect(server.passwords.length, 1);
        expect(alice.emailCarrierConfig, isNotNull);
      },
    );

    test('automatic Chatmail preserves a configured mailbox', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final alice = await _createController(
        relayClient: _FakeRelayClient(), displayName: 'Alice', mailConnector: server.connect,
      );
      addTearDown(alice.dispose);
      await alice.setUpAutomaticChatmail(candidates: ['chat.test']);
      final mailbox = alice.emailCarrierConfig!.mail;
      await alice.setUpAutomaticChatmail(candidates: ['other.test']);
      expect(alice.emailCarrierConfig!.mail, mailbox);
      expect(server.passwords.keys, [mailbox]);
    });

    test(
      'a new email account goes to a chatmail server reachable here',
      () async {
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          // The first server is blocked on this network.
          mailConnector: (host, port, {required bool tls}) async {
            if (host == 'blocked.test') {
              throw const SocketException('Connection timed out');
            }
            return server.connect(host, port, tls: tls);
          },
        );
        addTearDown(alice.dispose);
        final chosen = await alice.enableChatmailCarrier(null, [
          'blocked.test',
          'chat.test',
        ]);
        expect(chosen, 'chat.test');
        expect(alice.emailCarrierConfig!.mail, endsWith('@chat.test'));
        expect(server.passwords, contains(alice.emailCarrierConfig!.mail));
        expect(
          alice.recentDebugLog.join('\n'),
          contains('fastest first: chat.test'),
        );
      },
    );

    test(
      'an email account on a server this network freezes moves',
      () async {
        final frozen = await FakeMailServer.start();
        final other = await FakeMailServer.start();
        addTearDown(frozen.close);
        addTearDown(other.close);
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          mailConnector: (host, port, {required bool tls}) =>
              (host == 'chat.test' ? frozen : other).connect(
                host,
                port,
                tls: tls,
              ),
        );
        addTearDown(alice.dispose);
        alice.emailReadTimeout = const Duration(milliseconds: 300);
        alice.emailTransferCheckTimeout = const Duration(seconds: 1);
        // Picked here (a server the user named is never left).
        await alice.enableChatmailCarrier(null, ['chat.test']);
        final first = alice.emailCarrierConfig!.mail;
        // Reading (mail from before it started is never read).
        final connected = DateTime.now().add(const Duration(seconds: 10));
        while (alice.emailChannel?.state != EmailCarrierState.connected &&
            DateTime.now().isBefore(connected)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        // Now the network freezes that server's connections after 2 KB, and
        // mail bigger than that comes.
        frozen.freezeAfterBytes = 2000;
        await frozen.dropConnections();
        frozen.deliver(
          first,
          'Content-Type: multipart/encrypted\r\n\r\n${'x' * 20000}\r\n',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        while (alice.emailCarrierConfig?.mail == first &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        final moved = alice.emailCarrierConfig!.mail;
        expect(moved, isNot(first));
        expect(moved, isNot(endsWith('@chat.test')));
        expect(other.passwords, contains(moved));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('a server the user named is not left, and a move the user overtook '
        'is dropped', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        mailConnector: server.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableChatmailCarrier('chat.test');
      expect(alice.emailCarrierConfig!.serverPicked, isFalse);
      final named = alice.emailCarrierConfig!.mail;
      await alice.moveFrozenChatmailAccountForTesting();
      expect(alice.emailCarrierConfig!.mail, named);

      // A setup no longer wanted when its sign-up ends changes nothing.
      await expectLater(
        alice.enableChatmailCarrier(
          null,
          ['other.test'],
          (movedAt: DateTime.utc(2026, 10, 21), stillWanted: () => false),
        ),
        throwsStateError,
      );
      expect(alice.emailCarrierConfig!.mail, named);
    });

    test('two devices talk over chatmail when Conest relays fail', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final relay = _FakeRelayClient();
      final aliceVault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        mailConnector: server.connect,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        mailConnector: server.connect,
      );
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.enableChatmailCarrier('chat.test');
      await bob.enableChatmailCarrier('chat.test');
      await settle([alice, bob]);
      final aliceMail = alice.emailCarrierConfig!.mail;
      expect(aliceMail, endsWith('@chat.test'));
      expect(server.passwords, contains(aliceMail));
      expect(
        bob.contacts.single.carrierAddress(TransportKind.deltaChat),
        alice.emailChannel!.localAddress,
      );

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by mail');
      final bobId = bob.identity!.deviceId;
      await until(
        () => alice.messagesFor(bobId).any((m) => m.body == 'by mail'),
      );
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by mail');
      expect(received.route, MessageRoute.emailCarrier);

      alice.dispose();
      final restarted = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        createIdentity: false,
        mailConnector: server.connect,
      );
      addTearDown(restarted.dispose);
      expect(restarted.emailCarrierConfig?.mail, aliceMail);
      await bob.sendMessage(contact: bob.contacts.single, body: 'again');
      await until(
        () => restarted.messagesFor(bobId).any((m) => m.body == 'again'),
      );
      expect(
        restarted.messagesFor(bobId).map((m) => m.body),
        contains('again'),
      );
    });

    test('turning email off withdraws the address', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        mailConnector: server.connect,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        mailConnector: server.connect,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.enableChatmailCarrier('chat.test');
      await settle([alice, bob]);
      expect(
        bob.contacts.single.carrierAddress(TransportKind.deltaChat),
        isNotNull,
      );
      await alice.disableEmailCarrier();
      await settle([alice, bob]);
      expect(
        bob.contacts.single.carrierAddress(TransportKind.deltaChat),
        isNull,
      );
      expect(alice.emailCarrierConfig, isNull);
    });

    test('the lab keeps a device\'s mail account: written after signing '
        'up, used again instead of a new one', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      final root = Directory.systemTemp.createTempSync('conest_email_');
      addTearDown(() => root.deleteSync(recursive: true));
      Future<MessengerController> device() async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'unused',
          createIdentity: false,
          mailConnector: server.connect,
          debugBuildId: 'test@abc',
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final first = await device();
      await runDebugRequest(
        first,
        const DebugRunRequest(
          what: 'none',
          name: 'lab',
          carriers: ['email'],
          chatmail: 'chat.test',
          wait: Duration.zero,
        ),
        defaultReportPath: () async => '${root.path}/first.json',
      );
      final kept = File('${root.path}/first.json.email').readAsStringSync();
      expect(kept.split(',').first, first.emailCarrierConfig!.mail);
      expect(
        DebugRunRequest.fromArgs([
          '--debug-run=none',
          '--debug-email=$kept',
        ])!.email,
        kept,
      );

      final second = await device();
      await runDebugRequest(
        second,
        DebugRunRequest(
          what: 'none',
          name: 'lab-again',
          carriers: const ['email'],
          email: kept,
          wait: Duration.zero,
        ),
        defaultReportPath: () async => '${root.path}/second.json',
      );
      expect(second.emailCarrierConfig!.mail, first.emailCarrierConfig!.mail);
      expect(File('${root.path}/second.json.email').existsSync(), isFalse);
      // A chatmail account stays one when the lab hands it back: its mail
      // is paced per minute (the server's limit), not by the hourly quota
      // of an ordinary provider, which a burst used up in minutes (gate,
      // build 308: every send refused for the next 57 minutes).
      expect(second.emailCarrierConfig!.chatmail, isTrue);
      final budget = second.limiterForTesting(TransportKind.deltaChat)!.budget;
      expect(budget.window, const Duration(minutes: 1));
      expect(budget.quota, lessThanOrEqualTo(60));
      // The report says which kind of envelope the handling time went to.
      final report =
          jsonDecode(File('${root.path}/first.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(report['performance']['handlingByKind'], isA<Map>());
      expect(report['performance']['handlingStages'], isA<Map>());
      // Files the lab kept before this field existed still work.
      expect(
        DebugRunRequest.fromArgs([
          '--debug-run=none',
          '--debug-email=a@chat.test,pw,chat.test,chat.test',
        ])!.email,
        isNotNull,
      );
    });

    test('an account on a known chatmail server is paced as one, kept by '
        'the lab before it said so or entered by hand', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      server.passwords['me@tarpit.fun'] = 'right';
      server.passwords['me@gmail.test'] = 'right';
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        mailConnector: server.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableOwnEmailCarrier(
        mail: 'me@tarpit.fun',
        password: 'right',
        imapHost: 'tarpit.fun',
        smtpHost: 'tarpit.fun',
      );
      final config = alice.emailCarrierConfig!;
      expect(config.chatmail, isTrue);
      // The user gave this account: it is never moved to another server.
      expect(config.serverPicked, isFalse);
      expect(
        alice.limiterForTesting(TransportKind.deltaChat)!.budget.window,
        const Duration(minutes: 1),
      );
      // An ordinary provider keeps the hourly quota.
      await alice.enableOwnEmailCarrier(
        mail: 'me@gmail.test',
        password: 'right',
        imapHost: 'imap.gmail.test',
        smtpHost: 'smtp.gmail.test',
      );
      expect(alice.emailCarrierConfig!.chatmail, isFalse);
    });

    test('a failed login keeps email off', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      server.passwords['me@chat.test'] = 'right';
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        mailConnector: server.connect,
      );
      addTearDown(alice.dispose);
      await expectLater(
        alice.enableOwnEmailCarrier(
          mail: 'me@chat.test',
          password: 'wrong',
          imapHost: 'chat.test',
          smtpHost: 'chat.test',
        ),
        throwsA(anything),
      );
      expect(alice.emailCarrierConfig, isNull);
      await expectLater(
        alice.enableChatmailCarrier('not a domain'),
        throwsArgumentError,
      );
    });

    test('a connection the network drops is tried again', () async {
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      var drops = 2;
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        mailConnector: (host, port, {required bool tls}) {
          if (drops-- > 0) {
            throw const SocketException(
              'Software caused connection abort',
              osError: OSError('Software caused connection abort', 103),
            );
          }
          return server.connect(host, port, tls: tls);
        },
      );
      addTearDown(alice.dispose);
      await alice.enableChatmailCarrier('chat.test');
      expect(alice.emailCarrierConfig, isNotNull);
    });
  });

  group('Reticulum carrier', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<void> until(bool Function() condition) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!condition() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    test('Reticulum is ready only while its link is up', () async {
      final bus = FakeRnsBus();
      // A node that drops every link (seen on a public node).
      var drop = true;
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        reticulumConnector: (config) async {
          final link = bus.attach();
          if (drop) {
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 10),
                link.close,
              ),
            );
          }
          return link;
        },
      );
      addTearDown(controller.dispose);
      await controller.enableReticulumCarrier(host: 'node.test');
      CarrierStatus status() => controller.carrierStatuses.singleWhere(
        (status) => status.kind == TransportKind.reticulum,
      );
      await until(() => controller.reticulumChannel?.lastError != null);
      expect(status().ready, isFalse);
      expect(status().lastError, contains('closed'));
      // Its address is there all along, for invites.
      expect(status().address, isNotNull);
      drop = false;
      await until(() => status().ready);
      expect(status().ready, isTrue);
    });

    test('a contact is added over Reticulum alone', () async {
      final bus = FakeRnsBus();
      final relay = _FakeRelayClient();
      Future<MessengerController> device(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          reticulumConnector: bus.connect,
        );
        addTearDown(controller.dispose);
        // Every other route off: the request can only go by Reticulum.
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            lanEnabled: false,
            transportPolicies: {
              for (final kind in TransportKind.values)
                kind: kind == TransportKind.reticulum
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
            },
          ),
        );
        await controller.enableReticulumCarrier(host: 'node.test');
        return controller;
      }

      final alice = await device('Alice');
      final bob = await device('Bob');
      await until(() => alice.reticulumChannel?.localAddress != null);
      final invite = (await alice.buildInvite()).encodePayload();
      expect(
        ContactInvite.decodePayload(
          invite,
        ).carrierHints[TransportKind.reticulum],
        alice.reticulumChannel!.localAddress,
      );
      await bob.addContactFromInvite(
        alias: 'Alice',
        payload: invite,
        codephrase: '',
      );
      final bobId = bob.identity!.deviceId;
      await until(
        () =>
            alice.pendingContactRequests.any((r) => r.senderDeviceId == bobId),
      );
      expect(
        alice.pendingContactRequests.any((r) => r.senderDeviceId == bobId),
        isTrue,
        reason: 'the request reaches Alice over Reticulum',
      );
      await alice.approvePendingContactRequest(
        alice.pendingContactRequests
            .firstWhere((r) => r.senderDeviceId == bobId)
            .id,
      );
      await until(() => bob.contacts.single.canSendOutbound);
      expect(bob.contacts.single.canSendOutbound, isTrue);
      await bob.sendMessage(
        contact: bob.contacts.single,
        body: 'over Reticulum',
      );
      await until(
        () => alice.messagesFor(bobId).any((m) => m.body == 'over Reticulum'),
      );
      expect(alice.messagesFor(bobId).single.route, MessageRoute.reticulum);
    });

    // Through a real Reticulum transport node (rnsd), where paths are
    // learnt from announces, unlike the fake bus where every packet
    // reaches everyone.
    test(
      'a contact is added through a real Reticulum node',
      () async {
        final node = Platform.environment['CONEST_RNSD']!;
        final at = node.lastIndexOf(':');
        final relay = _FakeRelayClient();
        Future<MessengerController> device(String name) async {
          final controller = await _createController(
            relayClient: relay,
            displayName: name,
          );
          addTearDown(controller.dispose);
          await controller.updateGlobalConnectivity(
            controller.identity!.connectivity.copyWith(
              lanEnabled: false,
              transportPolicies: {
                for (final kind in TransportKind.values)
                  kind: kind == TransportKind.reticulum
                      ? TransportPolicy.automatic
                      : TransportPolicy.disabled,
              },
            ),
          );
          await controller.enableReticulumCarrier(
            host: node.substring(0, at),
            port: int.parse(node.substring(at + 1)),
          );
          return controller;
        }

        Future<void> waitFor(bool Function() done, String what) async {
          final deadline = DateTime.now().add(const Duration(seconds: 60));
          while (!done() && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          expect(done(), isTrue, reason: what);
        }

        bool linked(MessengerController controller) => controller
            .carrierStatuses
            .any((s) => s.kind == TransportKind.reticulum && s.ready);
        final alice = await device('Alice');
        final bob = await device('Bob');
        await waitFor(() => linked(alice) && linked(bob), 'both linked');
        final invite = (await alice.buildInvite()).encodePayload();
        await bob.addContactFromInvite(
          alias: 'Alice',
          payload: invite,
          codephrase: '',
        );
        final bobId = bob.identity!.deviceId;
        await waitFor(
          () => alice.pendingContactRequests.any(
            (r) => r.senderDeviceId == bobId,
          ),
          'the request reaches Alice through the node',
        );
        await alice.approvePendingContactRequest(
          alice.pendingContactRequests
              .firstWhere((r) => r.senderDeviceId == bobId)
              .id,
        );
        await waitFor(
          () => bob.contacts.single.canSendOutbound,
          'Bob hears Alice accepted',
        );
        await bob.sendMessage(contact: bob.contacts.single, body: 'via rnsd');
        await waitFor(
          () => alice.messagesFor(bobId).any((m) => m.body == 'via rnsd'),
          'a message follows',
        );
      },
      skip: Platform.environment['CONEST_RNSD'] == null
          ? 'CONEST_RNSD (host:port of an rnsd) is not set'
          : null,
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test('two devices talk over a Reticulum network', () async {
      final bus = FakeRnsBus();
      final relay = _FakeRelayClient();
      final aliceVault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        reticulumConnector: bus.connect,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        reticulumConnector: bus.connect,
      );
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.enableReticulumCarrier(host: 'node.test');
      await bob.enableReticulumCarrier(host: 'node.test');
      await settle([alice, bob]);
      final aliceAddress = alice.reticulumChannel!.localAddress!;
      expect(
        bob.contacts.single.carrierAddress(TransportKind.reticulum),
        aliceAddress,
      );

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by radio');
      final bobId = bob.identity!.deviceId;
      await until(
        () => alice.messagesFor(bobId).any((m) => m.body == 'by radio'),
      );
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by radio');
      expect(received.route, MessageRoute.reticulum);

      // Another node keeps the same identity and address.
      await alice.enableReticulumCarrier(host: 'other.test', port: 4965);
      expect(alice.reticulumChannel!.localAddress, aliceAddress);
      alice.dispose();
      final restarted = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        createIdentity: false,
        reticulumConnector: bus.connect,
      );
      addTearDown(restarted.dispose);
      expect(restarted.reticulumChannel?.localAddress, aliceAddress);
      expect(restarted.reticulumCarrierConfig?.port, 4965);

      // Turning it off is announced over the remaining routes.
      relay.shouldFailStore = (_, _, _, _, _) => false;
      await restarted.disableReticulumCarrier();
      await settle([restarted, bob]);
      expect(
        bob.contacts.single.carrierAddress(TransportKind.reticulum),
        isNull,
      );
    });

    test('node addresses are checked', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        reticulumConnector: FakeRnsBus().connect,
      );
      addTearDown(alice.dispose);
      for (final (host, port) in [('', 4242), ('a b', 4242), ('x', 0)]) {
        await expectLater(
          alice.enableReticulumCarrier(host: host, port: port),
          throwsArgumentError,
        );
      }
      expect(alice.reticulumCarrierConfig, isNull);
      expect(defaultReticulumPort, 4242);
      // An RNode needs a device path and valid radio settings.
      await expectLater(
        alice.enableReticulumCarrier(
          host: 'ttyACM0',
          link: ReticulumLink.rnodeSerial,
          radio: RnodeConfig.eu869,
        ),
        throwsArgumentError,
      );
      await expectLater(
        alice.enableReticulumCarrier(
          host: '/dev/ttyACM0',
          link: ReticulumLink.rnodeSerial,
        ),
        throwsArgumentError,
      );
      await alice.enableReticulumCarrier(
        host: '/dev/ttyACM0',
        link: ReticulumLink.rnodeSerial,
        radio: RnodeConfig.eu869,
      );
      await expectLater(
        alice.enableReticulumCarrier(
          host: 'not-a-mac',
          link: ReticulumLink.rnodeBluetooth,
          radio: RnodeConfig.eu869,
        ),
        throwsArgumentError,
      );
      final saved = alice.reticulumCarrierConfig!;
      expect(saved.link, ReticulumLink.rnodeSerial);
      expect(saved.radio?.frequency, RnodeConfig.eu869.frequency);
      expect(saved.label, '/dev/ttyACM0');
    });
  });
}

class _HeldCarrierTurn extends NetworkLimiter {
  _HeldCarrierTurn()
      : super(const LimiterBudget(name: 'held carrier', gap: Duration.zero));

  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> acquire({
    int cost = 1,
    Duration? maxWait,
    LimiterPriority priority = LimiterPriority.interactive,
  }) async {
    await super.acquire(cost: cost, maxWait: maxWait, priority: priority);
    if (!entered.isCompleted) entered.complete();
    await release.future;
  }
}
