part of 'messenger_controller_test.dart';

void registerMessengerControllerShard16() {
  group('forward-secret sessions', () {
    Future<void> settle(
      List<MessengerController> controllers, {
      int rounds = 8,
    }) async {
      for (var round = 0; round < rounds; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<MessengerController> ratchetController(
      _FakeRelayClient relay,
      String name, {
      bool ratchet = true,
      VaultStore? vaultStore,
      bool createIdentity = true,
    }) => _createController(
      relayClient: relay,
      displayName: name,
      vaultStore: vaultStore,
      createIdentity: createIdentity,
      ratchetEngine: ratchet ? FakeRatchetEngine() : null,
    );

    /// Pairs two ratchet controllers and exchanges one message each way.
    Future<void> establish(
      MessengerController alice,
      MessengerController bob,
    ) async {
      await _pairControllers(alice, bob);
      await settle([alice, bob]);
      // Both sessions open before the first messages: until then the app
      // rightly sends with the static key, and a slow machine (CI) needs
      // more rounds than a fixed count.
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      for (
        var round = 0;
        round < 40 &&
            !(await alice.hasRatchetSessionForTesting(bobId) &&
                await bob.hasRatchetSessionForTesting(aliceId));
        round++
      ) {
        await settle([alice, bob], rounds: 1);
      }
      await alice.sendMessage(contact: alice.contacts.single, body: 'a1');
      await bob.sendMessage(contact: bob.contacts.single, body: 'b1');
      await settle([alice, bob]);
    }

    /// Alice and Bob in sessions that keep Olm's 40 skipped keys, and what
    /// Bob wrote to Alice meanwhile (a message, then the receipt for one of
    /// hers, 45 times) as a slow relay would hand it over in one go.
    Future<
      (
        MessengerController,
        MessengerController,
        List<RelayEnvelope>,
        void Function(Duration),
      )
    >
    pileUp() async {
      final relay = _FakeRelayClient();
      var clock = DateTime.now().toUtc();
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        ratchetEngine: FakeRatchetEngine(skippedKeyLimit: 40),
        nowProvider: () => clock,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      // Alice reads nothing until the test hands it over.
      relay.fetchDelay = const Duration(hours: 1);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      relay.storedEnvelopes.clear();
      for (var i = 0; i < 45; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'a$i');
      }
      final fromAlice = <RelayEnvelope>[];
      for (final envelope in relay.storedEnvelopes) {
        if (envelope.kind == 'direct_message' &&
            envelope.senderDeviceId == aliceId &&
            !fromAlice.any((known) => known.messageId == envelope.messageId)) {
          fromAlice.add(envelope);
        }
      }
      expect(fromAlice, hasLength(45));
      relay.storedEnvelopes.clear();
      for (var i = 0; i < 45; i++) {
        await bob.sendMessage(contact: bob.contacts.single, body: 'b$i');
        await bob.processEnvelopesForTesting([fromAlice[i]]);
      }
      final fromBob = <RelayEnvelope>[];
      for (final envelope in relay.storedEnvelopes) {
        if (envelope.senderDeviceId == bobId &&
            envelope.protocolVersion == 3 &&
            (envelope.kind == 'direct_message' || envelope.kind == 'ack') &&
            !fromBob.any((known) => known.messageId == envelope.messageId)) {
          fromBob.add(envelope);
        }
      }
      expect(fromBob.length, greaterThanOrEqualTo(90));
      return (alice, bob, fromBob, (by) => clock = clock.add(by));
    }

    test('a hundred envelopes handed over at once are read in the order they '
        'arrived, not sorted by kind', () async {
      final (alice, bob, fromBob, _) = await pileUp();
      await alice.processEnvelopesForTesting(fromBob);
      final bobId = bob.identity!.deviceId;
      expect(
        alice.messagesFor(bobId).map((m) => m.body),
        containsAll([for (var i = 0; i < 45; i++) 'b$i']),
      );
      expect(
        alice
            .messagesFor(bobId)
            .where((m) => m.outbound && m.body.startsWith('a'))
            .every((m) => m.state == DeliveryState.delivered),
        isTrue,
        reason: 'a receipt was lost',
      );
    });

    for (final switchNetwork in [false, true]) {
      test(
        'a parked LAN hello respects the actual ingress after delayed setup, switch $switchNetwork',
        () async {
          String? receiverId;
          final relay = _FakeRelayClient(
            shouldBlackholeStore: (_, _, _, recipient, e) =>
                recipient == receiverId &&
                (e.kind == 'ratchet_bundle' || e.kind == 'ratchet_hello'),
          );
          final node = _StoredPeerNode();
          final other = _StoredPeerNode();
          Future<MessengerController> create(
            String name,
            _StoredPeerNode mailbox,
          ) async {
            final device = await _createController(
              relayClient: relay,
              displayName: name,
              localRelayNode: mailbox,
              ratchetEngine: FakeRatchetEngine(),
            );
            addTearDown(device.dispose);
            return device;
          }

          final first = await create('first', node);
          final second = await create('second', other);
          // The lower device ID offers first, awaiting the peer's answer.
          final lower =
              first.identity!.deviceId.compareTo(second.identity!.deviceId) < 0;
          final (receiver, sender, mailbox) = lower
              ? (first, second, node)
              : (second, first, other);
          receiverId = receiver.identity!.deviceId;
          final senderId = sender.identity!.deviceId;
          await _pairControllers(receiver, sender);
          RelayEnvelope? held(String kind) => relay.storedEnvelopes
              .where((e) => e.recipientDeviceId == receiverId && e.kind == kind)
              .firstOrNull;
          for (var i = 0; i < 50 && held('ratchet_hello') == null; i++) {
            await settle([receiver, sender], rounds: 1);
          }
          final answer = held('ratchet_bundle')!;
          final hello = held('ratchet_hello')!;
          expect(await receiver.hasRatchetSessionForTesting(senderId), isFalse);
          await receiver.updateGlobalConnectivity(
            receiver.identity!.connectivity.copyWith(
              lanEnabled: true,
              onlineEnabled: false,
            ),
          );
          const lan = '192.168.10.3';
          mailbox.receive(lan, hello);
          await _waitForIroh(() => receiver.parkedUnreadableCountForTesting > 0);
          if (switchNetwork) {
            await receiver.updateGlobalConnectivity(
              receiver.identity!.connectivity.copyWith(
                lanEnabled: false,
                onlineEnabled: true,
              ),
            );
          }
          // A late answer may arrive by a different path. Replaying a parked
          // hello must recheck its own ingress, never the answer's.
          mailbox.receive(switchNetwork ? '203.0.113.7' : lan, answer);
          await _waitForIroh(() => receiver.parkedUnreadableCountForTesting == 0);
          await receiver.settleReplaysForTesting();
          expect(
            await receiver.hasRatchetSessionForTesting(senderId),
            !switchNetwork,
          );
        },
      );
    }

    test('a hello ahead of its bundle is parked, kept across a restart and '
        'read when the bundle comes; the relay\'s lease is not held', () async {
      final relay = _FakeRelayClient()
        ..strictLeases = true
        ..leaseLength = const Duration(milliseconds: 300);
      final vault = _MemoryVaultStore();
      var clock = DateTime.utc(2026, 11, 1, 12);
      Future<MessengerController> device(
        String name, {
        VaultStore? store,
        bool create = true,
      }) => _createController(
        relayClient: relay,
        displayName: name,
        vaultStore: store,
        createIdentity: create,
        ratchetEngine: FakeRatchetEngine(),
        nowProvider: () => clock,
      );
      var alice = await device('Alice', store: vault);
      final bob = await device('Bob');
      addTearDown(bob.dispose);
      final aliceFirst =
          alice.identity!.deviceId.compareTo(bob.identity!.deviceId) < 0;
      // The one that offers is the one the answer must reach.
      final offerer = aliceFirst ? alice : bob;
      final offererId = offerer.identity!.deviceId;
      var holdBundles = true;
      var hellos = 0;
      relay.shouldFailStore = (_, _, _, recipient, envelope) {
        if (recipient != offererId) return false;
        if (envelope.kind == 'ratchet_bundle') return holdBundles;
        if (envelope.kind == 'ratchet_hello') return ++hellos > 1;
        return false;
      };
      await _pairControllers(alice, bob);
      final parkedHere = aliceFirst ? alice : bob;
      for (
        var i = 0;
        i < 40 &&
            (parkedHere.parkedUnreadableCountForTesting == 0 ||
                // (A route update ahead of its bundle parks first; wait for
                // the hello this test is about.)
                !relay.storedEnvelopes.any((e) => e.kind == 'ratchet_hello'));
        i++
      ) {
        clock = clock.add(const Duration(minutes: 1));
        await settle([alice, bob], rounds: 2);
      }
      expect(
        parkedHere.parkedUnreadableCountForTesting,
        greaterThan(0),
        reason: 'nothing was parked',
      );
      // The relay's copy is gone: handed out once, acknowledged.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await settle([alice, bob], rounds: 2);
      final helloId = relay.storedEnvelopes
          .firstWhere((e) => e.kind == 'ratchet_hello')
          .messageId;
      expect(
        relay.leasedBatches
            .expand((batch) => batch)
            .where((e) => e.messageId == helloId),
        hasLength(1),
        reason: 'the lease was held: the same hello came back',
      );
      // A restart: what was parked is on disk.
      final parkedBefore = parkedHere.parkedUnreadableCountForTesting;
      if (aliceFirst) {
        alice.dispose();
        alice = await device('Alice', store: vault, create: false);
      }
      addTearDown(alice.dispose);
      final restoredParked =
          (aliceFirst ? alice : bob).parkedUnreadableCountForTesting;
      expect(
        restoredParked,
        parkedBefore,
        reason: 'what was parked was not saved',
      );
      // The bundle comes: the parked hello is read, the session opens.
      holdBundles = false;
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      for (var i = 0; i < 60; i++) {
        clock = clock.add(const Duration(minutes: 1));
        await settle([alice, bob], rounds: 2);
        if (await alice.hasRatchetSessionForTesting(bobId) &&
            await bob.hasRatchetSessionForTesting(aliceId)) {
          break;
        }
      }
      expect(await alice.hasRatchetSessionForTesting(bobId), isTrue);
      expect(await bob.hasRatchetSessionForTesting(aliceId), isTrue);
      expect(
        parkedHere == alice
            ? alice.parkedUnreadableCountForTesting
            : bob.parkedUnreadableCountForTesting,
        0,
      );
    }, timeout: const Timeout(Duration(minutes: 4)));

    test('an envelope no session can read for good is dropped and the lease '
        'is let go; nothing is parked', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final garbage = RelayEnvelope(
        protocolVersion: 3,
        kind: 'direct_message',
        messageId: 'msg-garbage-1',
        conversationId: relay.storedEnvelopes.last.conversationId,
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: bob.identity!.deviceId,
        recipientDeviceId: alice.identity!.deviceId,
        createdAt: DateTime.now().toUtc(),
        ciphertextBase64: base64Encode(utf8.encode('garbage')),
        ratchetType: 1,
      );
      await alice.processEnvelopesForTesting([
        garbage,
      ], failOnProcessingError: true);
      expect(alice.parkedUnreadableCountForTesting, 0);
    });

    RelayEnvelope garbagePreKey(
      MessengerController to,
      MessengerController from,
      String id, {
      DateTime? at,
    }) => RelayEnvelope(
      protocolVersion: 3,
      kind: 'ratchet_hello',
      messageId: id,
      conversationId: 'c',
      senderAccountId: from.identity!.accountId,
      senderDeviceId: from.identity!.deviceId,
      recipientDeviceId: to.identity!.deviceId,
      createdAt: at ?? DateTime.now().toUtc(),
      ciphertextBase64: base64Encode(utf8.encode('x')),
      ratchetType: 0,
    );

    test('a batch that parked something fails, keeping its lease, when the '
        'save fails', () async {
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        ratchetEngine: FakeRatchetEngine(),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        ratchetEngine: FakeRatchetEngine(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      relay.shouldFailStore = (_, _, _, _, e) => e.kind == 'ratchet_bundle';
      await _pairControllers(alice, bob);
      vault.failSaves = true;
      await expectLater(
        alice.processEnvelopesForTesting([
          garbagePreKey(alice, bob, 'rhello-1'),
        ], failOnProcessingError: true),
        throwsA(anything),
      );
      vault.failSaves = false;
      // Not leased: the same call succeeds and parks.
      await alice.processEnvelopesForTesting([
        garbagePreKey(alice, bob, 'rhello-2'),
      ], failOnProcessingError: true);
      expect(alice.parkedUnreadableCountForTesting, greaterThan(0));
    });

    test('a parked envelope read again keeps its first time and is given up '
        'after three tries; old ones go when the vault loads', () async {
      var clock = DateTime.utc(2026, 11, 2, 12);
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      Future<MessengerController> device(String name, {bool create = true}) =>
          _createController(
            relayClient: relay,
            displayName: name,
            vaultStore: name == 'Alice' ? vault : null,
            createIdentity: create,
            ratchetEngine: FakeRatchetEngine(),
            nowProvider: () => clock,
          );
      var alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(bob.dispose);
      relay.shouldFailStore = (_, _, _, _, e) => e.kind == 'ratchet_bundle';
      await _pairControllers(alice, bob);
      final original = garbagePreKey(alice, bob, 'h1', at: clock);
      await alice.processEnvelopesForTesting([original]);
      final first = alice.firstParkedAtForTesting;
      expect(first, isNotNull);
      for (var i = 0; i < 2; i++) {
        clock = clock.add(const Duration(hours: 1));
        alice.parkUnreadableForTesting(original);
        expect(alice.firstParkedAtForTesting, first, reason: 'lease redelivery');
        alice.replayParkedForTesting(bob.identity!.deviceId);
        expect(
          alice.parkedUnreadableCountForTesting,
          1,
          reason: 'intervening saves still need the original',
        );
        await alice.settleReplaysForTesting();
        expect(alice.parkedUnreadableCountForTesting, 1, reason: 'try $i');
        expect(alice.firstParkedAtForTesting, first, reason: 'clock restarted');
      }
      clock = clock.add(const Duration(hours: 1));
      alice.replayParkedForTesting(bob.identity!.deviceId);
      await alice.settleReplaysForTesting();
      expect(alice.parkedUnreadableCountForTesting, 0, reason: 'no cap');
      // Old ones go on load.
      await alice.processEnvelopesForTesting([
        garbagePreKey(alice, bob, 'h2', at: clock),
      ]);
      expect(alice.parkedUnreadableCountForTesting, 1);
      alice.dispose();
      clock = clock.add(const Duration(hours: 25));
      alice = await device('Alice', create: false);
      addTearDown(alice.dispose);
      expect(alice.parkedUnreadableCountForTesting, 0);
    });

    test('parked envelopes are bounded in bytes, per sender and in all, and '
        'go with their contact', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      for (var i = 0; i < 300; i++) {
        alice.parkUnreadableForTesting(
          RelayEnvelope(
            protocolVersion: 3,
            kind: 'direct_message',
            messageId: 'msg-big-$i',
            conversationId: 'c',
            senderAccountId: bob.identity!.accountId,
            senderDeviceId: bobId,
            recipientDeviceId: alice.identity!.deviceId,
            createdAt: DateTime.now().toUtc(),
            payloadBase64: base64Encode(List<int>.filled(20 * 1024, i % 250)),
            ratchetType: 0,
          ),
        );
      }
      expect(
        alice.parkedUnreadableBytesForTesting,
        lessThanOrEqualTo(256 * 1024),
      );
      expect(alice.parkedUnreadableCountForTesting, greaterThan(0));
      // Each encoded conversation id takes 34,000 bytes. Seven fit, with
      // less than one of the older base64 rows left over.
      final largeId = 'я' * 17000;
      for (var i = 0; i < 10; i++) {
        alice.parkUnreadableForTesting(
          RelayEnvelope(
            protocolVersion: 3,
            kind: 'direct_message',
            messageId: 'msg-utf8-$i',
            conversationId: largeId,
            senderAccountId: bob.identity!.accountId,
            senderDeviceId: bobId,
            recipientDeviceId: alice.identity!.deviceId,
            createdAt: DateTime.now().toUtc(),
            payloadBase64: 'AA==',
            ratchetType: 0,
          ),
        );
      }
      expect(alice.parkedUnreadableCountForTesting, 7);
      expect(alice.parkedUnreadableBytesForTesting, inInclusiveRange(238000, 262144));
      await alice.removeContact(bobId, notifyPeer: false);
      expect(alice.parkedUnreadableCountForTesting, 0);
    });

    Future<(MessengerController, MessengerController, _FakeRelayClient)>
    strictPair({bool Function(RelayEnvelope envelope)? lose}) async {
      final relay = _FakeRelayClient(
        shouldBlackholeStore: lose == null ? null : (_, _, _, _, e) => lose(e),
      );
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        ratchetEngine: FakeRatchetEngine(
          skippedKeyLimit: 40,
          receivingChains: 5,
        ),
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      return (alice, bob, relay);
    }

    test('a retry after the peer has spoken is sealed again and read; one '
        'after it said nothing reuses the bytes', () async {
      var losing = false;
      String? firstId;
      final cipher = <String>[];
      String? aliceId;
      final (alice, bob, relay) = await strictPair(
        lose: (e) {
          if (e.kind != 'direct_message' || e.senderDeviceId != aliceId) {
            return false;
          }
          // The first message sent while losing never arrives.
          if (losing) firstId ??= e.messageId;
          if (e.messageId != firstId) return false;
          cipher.add(e.ciphertextBase64!);
          return losing;
        },
      );
      final me = alice.identity!.deviceId;
      aliceId = me;
      final bobId = bob.identity!.deviceId;
      losing = true;
      await alice.sendMessage(contact: alice.contacts.single, body: 'first');
      // The peer says nothing: a retry goes out with the same bytes.
      await alice.retryUnacknowledgedMessagesNow();
      await alice.retryUnacknowledgedMessagesNow();
      expect(cipher, isNotEmpty);
      expect(cipher.toSet(), hasLength(1), reason: 'silent peer: same bytes');
      // Six round trips while it is stuck: the peer keeps only the last five
      // chains of this device, and the one of the stuck message is gone.
      for (var i = 0; i < 6; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'p$i');
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          return bob.messagesFor(me).any((m) => m.body == 'p$i');
        }, reason: 'Bob did not get p$i');
        await bob.sendMessage(contact: bob.contacts.single, body: 'q$i');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.messagesFor(bobId).any((m) => m.body == 'q$i');
        }, reason: 'Alice did not get q$i');
      }
      expect(
        bob.messagesFor(me).any((m) => m.body == 'first'),
        isFalse,
        reason: 'the first got through by itself',
      );
      losing = false;
      await _waitForIroh(() {
        unawaited(alice.retryUnacknowledgedMessagesNow());
        unawaited(bob.pollNow());
        return bob.messagesFor(me).any((m) => m.body == 'first');
      }, reason: 'the retry arrived on a chain the peer had dropped');
      expect(cipher.toSet().length, greaterThan(1), reason: 'sealed afresh');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a message of a working session that cannot be read is late, and no '
        'reset follows for a peer that sends fresh retries; an older build '
        'gets one', () async {
      for (final fresh in [true, false]) {
        final (alice, bob, relay) = await strictPair();
        final bobId = bob.identity!.deviceId;
        if (!fresh) {
          alice.dropContactCapabilityForTesting(
            bobId,
            ApplicationCapability.freshRetriesV1,
          );
        } else {
          expect(
            alice.contacts.single.featureCapabilities,
            contains(ApplicationCapability.freshRetriesV1),
          );
        }
        relay.fetchDelay = const Duration(hours: 1);
        relay.storedEnvelopes.clear();
        // Bob writes 45 messages of one chain; the first reaches Alice last,
        // after 44 newer ones: its key is gone.
        for (var i = 0; i < 45; i++) {
          await bob.sendMessage(contact: bob.contacts.single, body: 'b$i');
        }
        final fromBob = <RelayEnvelope>[];
        for (final e in relay.storedEnvelopes) {
          if (e.senderDeviceId == bobId &&
              e.kind == 'direct_message' &&
              e.protocolVersion == 3 &&
              !fromBob.any((known) => known.messageId == e.messageId)) {
            fromBob.add(e);
          }
        }
        for (final e in fromBob.skip(1)) {
          await alice.processEnvelopesForTesting([e]);
        }
        relay.storedEnvelopes.clear();
        await alice.processEnvelopesForTesting([fromBob.first]);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final resets = relay.storedEnvelopes.where(
          (e) => e.kind == 'ratchet_bundle',
        );
        if (fresh) {
          expect(resets, isEmpty, reason: 'a late message started a reset');
        } else {
          expect(resets, isNotEmpty, reason: 'an older build got no reset');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('envelopes arrive in order within a run, and a bulk key at the end '
        'of a pile stays near it', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);
      RelayEnvelope envelope(String kind, int i) => RelayEnvelope(
        protocolVersion: 3,
        kind: kind,
        messageId: '$kind-$i',
        conversationId: 'c',
        senderAccountId: 'a',
        senderDeviceId: 'd',
        recipientDeviceId: 'r',
        createdAt: DateTime.now().toUtc(),
      );
      final pile = [
        for (var i = 0; i < 100; i++)
          envelope(i == 90 ? 'ratchet_bulk_key' : 'direct_message', i),
      ];
      final ordered = alice.orderForProcessingForTesting(pile);
      final at = ordered.indexWhere((e) => e.kind == 'ratchet_bulk_key');
      expect(
        at,
        greaterThan(90 - 12),
        reason: 'the bulk key passed ${90 - at} messages of its chain',
      );
      // Static-key setup still goes first.
      final withSetup = alice.orderForProcessingForTesting([
        ...pile,
        envelope('ratchet_bundle', 100),
      ]);
      expect(withSetup.first.kind, 'ratchet_bundle');
      // No message moves ahead of one that arrived more than a run before.
      for (var i = 0; i < pile.length; i++) {
        final moved = ordered.indexOf(pile[i]);
        expect((moved - i).abs(), lessThan(12));
      }
    });

    test('offers repeated while the hello is slow lose no messages', () async {
      // Over a slow route the offering side repeats its offer before the
      // hello that opens the session reaches it; each offer makes the other
      // side start another session (device lab, relay only).
      final relay = _FakeRelayClient();
      var clock = DateTime.utc(2026, 10, 19, 12);
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        ratchetEngine: FakeRatchetEngine(),
        nowProvider: () => clock,
        keepErrorHistory: true,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      final offerer =
          alice.identity!.deviceId.compareTo(bob.identity!.deviceId) < 0
          ? alice
          : bob;
      final starter = identical(offerer, alice) ? bob : alice;
      var holdHellos = true;
      relay.shouldFailStore = (_, _, _, recipient, envelope) =>
          holdHellos &&
          envelope.kind == 'ratchet_hello' &&
          recipient == offerer.identity!.deviceId;
      await _pairControllers(alice, bob);
      for (var offer = 0; offer < 6; offer++) {
        clock = clock.add(const Duration(minutes: 3));
        await settle([alice, bob], rounds: 3);
      }
      holdHellos = false;
      await settle([alice, bob]);
      for (var i = 0; i < 3; i++) {
        await offerer.sendMessage(
          contact: offerer.contacts.single,
          body: 'from offerer $i',
        );
        await starter.sendMessage(
          contact: starter.contacts.single,
          body: 'from starter $i',
        );
      }
      await settle([alice, bob], rounds: 12);
      final offererId = offerer.identity!.deviceId;
      final starterId = starter.identity!.deviceId;
      final failures = [
        offerer.exportErrorHistory(),
        starter.exportErrorHistory(),
      ].join('\n');
      expect(
        starter.messagesFor(offererId).map((m) => m.body),
        containsAll(['from offerer 0', 'from offerer 1', 'from offerer 2']),
        reason: failures,
      );
      expect(
        offerer.messagesFor(starterId).map((m) => m.body),
        containsAll(['from starter 0', 'from starter 1', 'from starter 2']),
        reason: failures,
      );
      expect(failures, isNot(contains('No ratchet session can decrypt')));
    });

    test(
      'a lost session answer and hello are sent again, not waited for',
      () async {
        // LAN only in the lab: the answering side's sends timed out for a
        // while, its answer and hello were never retried, and the offering
        // side dropped everything the answerer sent (no keys, no session).
        final relay = _FakeRelayClient();
        final clock = DateTime.utc(2026, 10, 29, 16);
        Future<MessengerController> device(String name) => _createController(
          relayClient: relay,
          displayName: name,
          ratchetEngine: FakeRatchetEngine(),
          nowProvider: () => clock,
          keepErrorHistory: true,
        );
        final alice = await device('Alice');
        final bob = await device('Bob');
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        final offerer =
            alice.identity!.deviceId.compareTo(bob.identity!.deviceId) < 0
            ? alice
            : bob;
        final starter = identical(offerer, alice) ? bob : alice;
        for (final controller in [alice, bob]) {
          controller.ratchetControlRetryDelays = List.filled(
            30,
            const Duration(milliseconds: 20),
          );
        }
        final failed = <String, int>{};
        // Every route fails for a while, then they work again.
        var blocked = true;
        DateTime? firstBlockedAt;
        relay.shouldFailStore = (_, _, _, recipient, envelope) {
          if (recipient != offerer.identity!.deviceId ||
              envelope.senderDeviceId != starter.identity!.deviceId ||
              (envelope.kind != 'ratchet_bundle' &&
                  envelope.kind != 'ratchet_hello')) {
            return false;
          }
          if (!blocked) return false;
          firstBlockedAt ??= DateTime.now();
          if (DateTime.now().difference(firstBlockedAt!) >
              const Duration(milliseconds: 300)) {
            blocked = false;
            return false;
          }
          failed[envelope.kind] = (failed[envelope.kind] ?? 0) + 1;
          return true;
        };
        await _pairControllers(alice, bob);
        // The clock stays put: no new offer is due, only the retries help.
        final offererId = offerer.identity!.deviceId;
        final starterId = starter.identity!.deviceId;
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        for (
          var round = 0;
          DateTime.now().isBefore(deadline) &&
              !(await offerer.hasRatchetSessionForTesting(starterId) &&
                  await starter.hasRatchetSessionForTesting(offererId));
          round++
        ) {
          await settle([alice, bob], rounds: 1);
        }
        expect(failed['ratchet_bundle'], isNotNull);
        expect(await starter.hasRatchetSessionForTesting(offererId), isTrue);
        expect(await offerer.hasRatchetSessionForTesting(starterId), isTrue);
        await starter.sendMessage(
          contact: starter.contacts.single,
          body: 'from starter',
        );
        await settle([alice, bob], rounds: 12);
        expect(
          offerer.messagesFor(starterId).map((m) => m.body),
          contains('from starter'),
          reason: offerer.exportErrorHistory(),
        );
      },
    );

    test('a hello that beat a slow answer is followed by a fresh one after '
        'it', () async {
      final relay = _FakeRelayClient();
      final clock = DateTime.utc(2026, 10, 29, 16);
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        ratchetEngine: FakeRatchetEngine(),
        nowProvider: () => clock,
        keepErrorHistory: true,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      final offerer =
          alice.identity!.deviceId.compareTo(bob.identity!.deviceId) < 0
          ? alice
          : bob;
      final starter = identical(offerer, alice) ? bob : alice;
      // The real shape: five slots. The answer's tries are slow to fail, so
      // the hello's timers would run out long before the answer's.
      for (final controller in [alice, bob]) {
        controller.ratchetControlRetryDelays = List.filled(
          5,
          const Duration(milliseconds: 40),
        );
      }
      for (final controller in [alice, bob]) {
        controller.freshHelloDelay = const Duration(milliseconds: 30);
      }
      bool isAnswer(RelayEnvelope envelope) =>
          envelope.kind == 'ratchet_bundle' &&
          envelope.senderDeviceId == starter.identity!.deviceId;
      relay.storeDelayFor = (envelope) => isAnswer(envelope)
          ? const Duration(milliseconds: 150)
          : Duration.zero;
      final order = <String>[];
      DateTime? firstAnswerAt;
      var offererBundles = 0;
      relay.shouldFailStore = (_, _, _, recipient, envelope) {
        if (recipient == starter.identity!.deviceId &&
            envelope.kind == 'ratchet_bundle') {
          offererBundles++;
        }
        if (recipient != offerer.identity!.deviceId) return false;
        // Other early traffic from the starter would also fail to decrypt
        // here (and rightly offer a reset); only the hello is under test.
        if (envelope.kind == 'route_update') return true;
        final fails =
            isAnswer(envelope) &&
            DateTime.now().difference(firstAnswerAt ??= DateTime.now()) <
                const Duration(milliseconds: 6000);
        if (envelope.kind == 'ratchet_hello') order.add('hello');
        if (isAnswer(envelope)) {
          order.add(fails ? 'answer-fail' : 'answer');
        }
        return fails;
      };
      await _pairControllers(alice, bob);
      final offererId = offerer.identity!.deviceId;
      final starterId = starter.identity!.deviceId;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline) &&
          !(await offerer.hasRatchetSessionForTesting(starterId) &&
              await starter.hasRatchetSessionForTesting(offererId))) {
        await settle([alice, bob], rounds: 1);
      }
      expect(await offerer.hasRatchetSessionForTesting(starterId), isTrue);
      expect(await starter.hasRatchetSessionForTesting(offererId), isTrue);
      // The hello was kept for the answer, and went only after it.
      expect(order, contains('answer'));
      expect(order, contains('hello'));
      // The hello that went first was parked at the peer (it did not know
      // the sender yet) and is read when the answer arrives: a fresh hello
      // after the answer is no longer the only way for the session to open.
      // The early hello is no failure: the offerer opens the session without
      // sending a reset after its offer.
      expect(offererBundles, 1);
    });

    test('ratchet peers switch to forward-secret envelopes', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      expect(await alice.hasRatchetSessionForTesting(bobId), isTrue);
      expect(await bob.hasRatchetSessionForTesting(aliceId), isTrue);
      expect(bob.messagesFor(aliceId).map((m) => m.body), contains('a1'));
      expect(alice.messagesFor(bobId).map((m) => m.body), contains('b1'));
      final directs = relay.storedEnvelopes
          .where((envelope) => envelope.kind == 'direct_message')
          .toList();
      expect(directs, hasLength(greaterThanOrEqualTo(2)));
      expect(directs.map((envelope) => envelope.protocolVersion).toSet(), {3});
      expect(directs.every((envelope) => envelope.nonceBase64 == null), isTrue);
    });

    test(
      'a duplicate after a restart is acknowledged without a new session',
      () async {
        final relay = _FakeRelayClient();
        final bobVault = _MemoryVaultStore();
        final alice = await ratchetController(relay, 'Alice');
        final bob = await ratchetController(relay, 'Bob', vaultStore: bobVault);
        addTearDown(alice.dispose);
        await establish(alice, bob);
        final aliceId = alice.identity!.deviceId;
        await alice.sendMessage(contact: alice.contacts.single, body: 'once');
        await settle([alice, bob]);
        // The first copy is the one Bob took: a retry after the session
        // setup may encrypt the message afresh, and a later copy (another
        // encryption) cannot be told from a replay without decrypting it.
        final copy = relay.storedEnvelopes.firstWhere(
          (envelope) =>
              envelope.kind == 'direct_message' &&
              envelope.senderDeviceId == aliceId &&
              envelope.messageId ==
                  bob
                      .messagesFor(aliceId)
                      .firstWhere((m) => m.body == 'once')
                      .id,
        );
        expect(copy.protocolVersion, 3);
        // A restart empties every in-memory cache of decrypted messages.
        bob.dispose();
        final restarted = await ratchetController(
          relay,
          'Bob',
          vaultStore: bobVault,
          createIdentity: false,
        );
        addTearDown(restarted.dispose);
        final before = relay.storedEnvelopes.length;
        await restarted.processEnvelopesForTesting([copy]);
        final sent = relay.storedEnvelopes
            .skip(before)
            .map((envelope) => envelope.kind)
            .toList();
        expect(sent, contains('ack'));
        expect(sent, isNot(contains('ratchet_bundle')));
        expect(
          restarted.messagesFor(aliceId).where((m) => m.body == 'once'),
          hasLength(1),
        );
      },
    );

    test('a late copy that fails to decrypt starts no new session', () async {
      final relay = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob', vaultStore: bobVault);
      addTearDown(alice.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      await alice.sendMessage(contact: alice.contacts.single, body: 'once');
      await settle([alice, bob]);
      final copy = relay.storedEnvelopes.lastWhere(
        (envelope) =>
            envelope.kind == 'direct_message' &&
            envelope.senderDeviceId == aliceId,
      );
      final bytes = base64Decode(copy.ciphertextBase64!);
      bytes[bytes.length ~/ 2] ^= 1;
      final altered = RelayEnvelope.fromJson({
        ...copy.toJson(),
        'ciphertextBase64': base64Encode(bytes),
      });
      bob.dispose();
      final restarted = await ratchetController(
        relay,
        'Bob',
        vaultStore: bobVault,
        createIdentity: false,
      );
      addTearDown(restarted.dispose);
      final before = relay.storedEnvelopes.length;
      await restarted.processEnvelopesForTesting([altered]);
      // A new session would be offered in the background.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final sent = relay.storedEnvelopes
          .skip(before)
          .map((envelope) => envelope.kind)
          .toList();
      expect(sent, isNot(contains('ack')));
      expect(sent, isNot(contains('ratchet_bundle')));
    });

    test('a retry after the session was dropped is encrypted again', () async {
      final copies = <RelayEnvelope>[];
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) {
          if (envelope.kind != 'direct_message') return false;
          copies.add(envelope);
          return copies.length > 2;
        },
      );
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final bobId = bob.identity!.deviceId;
      await alice.sendMessage(contact: alice.contacts.single, body: 'lost');
      final id = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'lost')
          .id;
      expect(copies.last.messageId, id);
      expect(copies.last.protocolVersion, 3);
      // Bob moved to a build without forward secrecy.
      await alice.forgetRatchetSessionsForTesting(bobId);
      await alice.retryUnacknowledgedMessagesNow();
      expect(copies.last.messageId, id);
      expect(copies.last.protocolVersion, 2);
    });

    test(
      'a late copy of a group update is acknowledged, not decrypted',
      () async {
        final relay = _FakeRelayClient();
        final bobVault = _MemoryVaultStore();
        final alice = await ratchetController(relay, 'Alice');
        final bob = await ratchetController(relay, 'Bob', vaultStore: bobVault);
        addTearDown(alice.dispose);
        await establish(alice, bob);
        await alice.createGroup(title: 'FS', members: alice.contacts);
        await settle([alice, bob]);
        final update = relay.storedEnvelopes.lastWhere(
          (envelope) =>
              envelope.kind == 'group_membership' &&
              envelope.recipientDeviceId == bob.identity!.deviceId,
        );
        bob.dispose();
        final restarted = await ratchetController(
          relay,
          'Bob',
          vaultStore: bobVault,
          createIdentity: false,
        );
        addTearDown(restarted.dispose);
        final before = relay.storedEnvelopes.length;
        await restarted.processEnvelopesForTesting([update]);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final sent = relay.storedEnvelopes
            .skip(before)
            .map((envelope) => envelope.kind)
            .toList();
        expect(sent, contains('group_membership_ack'));
        expect(sent, isNot(contains('ratchet_bundle')));
      },
    );

    test('retries send the same encrypted copy', () async {
      final copies = <RelayEnvelope>[];
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) {
          if (envelope.kind != 'direct_message') return false;
          copies.add(envelope);
          return copies.length > 2;
        },
      );
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      await alice.sendMessage(contact: alice.contacts.single, body: 'lost');
      for (var round = 0; round < 3; round++) {
        await alice.retryUnacknowledgedMessagesNow();
      }
      final lost = copies.where((envelope) {
        return envelope.senderDeviceId == aliceId &&
            envelope.messageId ==
                alice
                    .messagesFor(bob.identity!.deviceId)
                    .singleWhere((m) => m.body == 'lost')
                    .id;
      }).toList();
      expect(lost, hasLength(greaterThanOrEqualTo(2)));
      expect(
        lost.map((envelope) => envelope.ciphertextBase64).toSet(),
        hasLength(1),
      );
    });

    test('a peer without the ratchet keeps static-key envelopes', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob', ratchet: false);
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      expect(
        await alice.hasRatchetSessionForTesting(bob.identity!.deviceId),
        isFalse,
      );
      expect(
        bob.messagesFor(alice.identity!.deviceId).map((m) => m.body),
        contains('a1'),
      );
      expect(
        alice.messagesFor(bob.identity!.deviceId).map((m) => m.body),
        contains('b1'),
      );
      expect(
        relay.storedEnvelopes.where(
          (envelope) =>
              envelope.protocolVersion == 3 ||
              envelope.kind == 'ratchet_bundle',
        ),
        isEmpty,
      );
    });

    test('static-key messages from a ratchet peer are rejected', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final me = alice.identity!;
      final bobOnAlice = alice.contacts.single;
      final staticOnly = CryptoService(identityProvider: () => me);
      final downgraded = await staticOnly.encryptPayloadEnvelope(
        kind: 'direct_message',
        messageId: 'downgraded-1',
        conversationId: staticOnly.conversationIdFor(bobOnAlice.deviceId),
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: bobOnAlice.deviceId,
        contact: bobOnAlice,
        plaintext: 'downgraded',
        createdAt: DateTime.now().toUtc(),
      );
      expect(downgraded.protocolVersion, 2);
      await bob.processEnvelopesForTesting([downgraded]);
      expect(
        bob.messagesFor(me.deviceId).map((m) => m.body),
        isNot(contains('downgraded')),
      );
      // The rejection triggers a reset; afterwards the pair still talks.
      await settle([alice, bob]);
      await alice.sendMessage(contact: bobOnAlice, body: 'still secret');
      await settle([alice, bob]);
      expect(
        bob.messagesFor(me.deviceId).map((m) => m.body),
        contains('still secret'),
      );
    });

    test('sessions survive a restart', () async {
      final relay = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob', vaultStore: bobVault);
      addTearDown(alice.dispose);
      await establish(alice, bob);
      bob.dispose();
      final restarted = await ratchetController(
        relay,
        'Bob',
        vaultStore: bobVault,
        createIdentity: false,
      );
      addTearDown(restarted.dispose);
      final sentBefore = relay.storedEnvelopes.length;
      await alice.sendMessage(contact: alice.contacts.single, body: 'after');
      await settle([alice, restarted]);
      expect(
        restarted.messagesFor(alice.identity!.deviceId).map((m) => m.body),
        contains('after'),
      );
      final after = relay.storedEnvelopes
          .skip(sentBefore)
          .where((envelope) => envelope.kind == 'direct_message');
      expect(after.map((envelope) => envelope.protocolVersion).toSet(), {3});
    });

    test('call invites over a session carry a per-call media key', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      final carol = await ratchetController(relay, 'Carol', ratchet: false);
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await establish(alice, bob);
      await _pairControllers(alice, carol);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      VoiceCallSignal invite(String callId, String recipient) =>
          VoiceCallSignal(
            callId: callId,
            action: 'invite',
            senderDeviceId: aliceId,
            recipientDeviceId: recipient,
            issuedAt: DateTime.now().toUtc(),
          );
      final plaintext =
          jsonDecode(
                await alice.voiceCallSignalPlaintextForTesting(
                  invite('call-1', bobId),
                ),
              )
              as Map<String, dynamic>;
      final secret = base64Decode(plaintext['mediaSecret'] as String);
      expect(secret, hasLength(32));
      final aliceKey = await alice.voiceCallMediaKeyForTesting(bobId, 'call-1');
      final bobKey = await bob.voiceCallMediaKeyForTesting(
        aliceId,
        'call-1',
        receivedSecret: secret,
      );
      expect(aliceKey, bobKey);
      final staticKey = await alice.voiceCallMediaKeyForTesting(
        bobId,
        'call-without-secret',
      );
      expect(staticKey, isNot(aliceKey));

      final legacy =
          jsonDecode(
                await alice.voiceCallSignalPlaintextForTesting(
                  invite('call-2', carol.identity!.deviceId),
                ),
              )
              as Map<String, dynamic>;
      expect(legacy.containsKey('mediaSecret'), isFalse);
    });

    test(
      'group file frames between ratchet peers use bulk epoch keys',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final aliceRoot = await Directory.systemTemp.createTemp('conest_fs_a-');
        final bobRoot = await Directory.systemTemp.createTemp('conest_fs_b-');
        addTearDown(() async {
          await aliceRoot.delete(recursive: true);
          await bobRoot.delete(recursive: true);
        });
        Future<MessengerController> create(String name, Directory root) =>
            _createController(
              relayClient: relay,
              displayName: name,
              internetRelayHost: null,
              transportRegistryFactory: network.registry,
              attachmentRootProvider: () async => root,
              ratchetEngine: FakeRatchetEngine(),
            );
        final alice = await create('Alice', aliceRoot);
        final bob = await create('Bob', bobRoot);
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
        await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
        await _pairControllers(alice, bob);
        final aliceId = alice.identity!.deviceId;
        final bobId = bob.identity!.deviceId;
        Future<void> pump() async {
          await alice.retryUnacknowledgedMessagesNow();
          await bob.retryUnacknowledgedMessagesNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        // A dropped first offer is retried after 10 s, then 20 s.
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        while (DateTime.now().isBefore(deadline) &&
            !(await alice.hasRatchetSessionForTesting(bobId) &&
                await bob.hasRatchetSessionForTesting(aliceId))) {
          await pump();
        }
        expect(await alice.hasRatchetSessionForTesting(bobId), isTrue);
        expect(await bob.hasRatchetSessionForTesting(aliceId), isTrue);
        // One message each way confirms both sides speak the ratchet.
        await alice.sendMessage(contact: alice.contacts.single, body: 'hi');
        await bob.sendMessage(contact: bob.contacts.single, body: 'hey');
        await _waitForIroh(
          () =>
              bob.messagesFor(aliceId).any((m) => m.body == 'hi') &&
              alice.messagesFor(bobId).any((m) => m.body == 'hey'),
          reason: 'ratcheted messages',
        );
        // Both directions record the route they took.
        expect(
          bob.messagesFor(aliceId).firstWhere((m) => m.body == 'hi').route,
          MessageRoute.irohDirect,
        );
        expect(
          alice.messagesFor(bobId).firstWhere((m) => m.body == 'hey').route,
          MessageRoute.irohDirect,
        );

        final group = await alice.createGroup(
          title: 'Secret files',
          members: [alice.contacts.single],
        );
        await _waitForIroh(() => bob.groups.isNotEmpty, reason: 'group');
        final source = await File(
          '${aliceRoot.path}/source.bin',
        ).writeAsBytes([4, 2, 4, 2]);
        await alice.publishGroupFile(
          groupId: group.groupId,
          path: source.path,
          fileName: 'secret.bin',
          mimeType: 'application/octet-stream',
        );
        final eventId = alice
            .messagesForGroup(group.groupId)
            .singleWhere((message) => message.groupFile != null)
            .id;
        await _waitForIroh(
          () =>
              bob.groupFileSession(eventId)?.download.state ==
              GroupFileDownloadState.complete,
          reason: 'group file download',
        );
        expect(await File(bob.groupFilePathFor(eventId)!).readAsBytes(), [
          4,
          2,
          4,
          2,
        ]);
        final frames = network.groupFileHeaders
            .where((header) => header.eventId == eventId)
            .toList();
        expect(frames, isNotEmpty);
        expect(frames.every((header) => header.epoch != null), isTrue);
        expect(
          network.envelopes.where(
            (envelope) =>
                envelope.kind == 'ratchet_bulk_key' &&
                envelope.protocolVersion != 3,
          ),
          isEmpty,
        );
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'groups mix ratchet and static members, including non-contacts',
      () async {
        final relay = _FakeRelayClient();
        final alice = await ratchetController(relay, 'Alice');
        final bob = await ratchetController(relay, 'Bob');
        final carol = await ratchetController(relay, 'Carol', ratchet: false);
        final dave = await ratchetController(relay, 'Dave');
        for (final controller in [alice, bob, carol, dave]) {
          addTearDown(controller.dispose);
        }
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        await _pairControllers(alice, dave);
        final group = await alice.createGroup(
          title: 'Mixed',
          members: alice.contacts,
        );
        final everyone = [alice, bob, carol, dave];
        await settle(everyone);
        final bobId = bob.identity!.deviceId;
        final daveId = dave.identity!.deviceId;
        expect(bob.contacts.where((c) => c.deviceId == daveId), isEmpty);
        // Bob and Dave share only the group, yet still open a session. A
        // first offer can arrive before the group does; re-offers start at
        // ten seconds.
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        while (DateTime.now().isBefore(deadline) &&
            !(await bob.hasRatchetSessionForTesting(daveId) &&
                await dave.hasRatchetSessionForTesting(bobId))) {
          await settle(everyone, rounds: 1);
        }
        expect(await bob.hasRatchetSessionForTesting(daveId), isTrue);
        expect(await dave.hasRatchetSessionForTesting(bobId), isTrue);

        final before = relay.storedEnvelopes.length;
        await bob.sendGroupMessage(groupId: group.groupId, body: 'from bob');
        await settle(everyone);
        for (final member in [alice, carol, dave]) {
          expect(
            member.messagesForGroup(group.groupId).map((m) => m.body),
            contains('from bob'),
            reason: '${member.identity!.displayName} receives the message',
          );
        }
        final carolId = carol.identity!.deviceId;
        final fromBob = relay.storedEnvelopes
            .skip(before)
            .where(
              (envelope) =>
                  envelope.kind == 'group_message' &&
                  envelope.senderDeviceId == bobId,
            )
            .toList();
        expect(
          fromBob
              .where((envelope) => envelope.recipientDeviceId == carolId)
              .map((envelope) => envelope.protocolVersion)
              .toSet(),
          {2},
        );
        expect(
          fromBob
              .where((envelope) => envelope.recipientDeviceId == daveId)
              .map((envelope) => envelope.protocolVersion)
              .toSet(),
          {3},
        );
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a cached plaintext never serves a rewritten header', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobOnAlice = alice.contacts.single;
      final aliceOnBob = bob.contacts.single;
      final aliceSessions = RatchetSessions(
        engine: FakeRatchetEngine(),
        store: MemoryRatchetStore(),
      );
      final bobSessions = RatchetSessions(
        engine: FakeRatchetEngine(),
        store: MemoryRatchetStore(),
      );
      final aliceCrypto = CryptoService(identityProvider: () => alice.identity!)
        ..ratchet = aliceSessions;
      final bobCrypto = CryptoService(identityProvider: () => bob.identity!)
        ..ratchet = bobSessions;
      await aliceSessions.startSession(
        ratchetPeerId(bobOnAlice),
        await bobSessions.createBundle(),
      );
      await bobSessions.rememberPeerIdentity(
        ratchetPeerId(aliceOnBob),
        await aliceSessions.identityKey(),
      );
      final me = alice.identity!;
      final reaction = await aliceCrypto.encryptPayloadEnvelope(
        kind: 'message_reaction',
        messageId: 'reaction-1',
        conversationId: aliceCrypto.conversationIdFor(bobOnAlice.deviceId),
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: bobOnAlice.deviceId,
        contact: bobOnAlice,
        plaintext: '{"target":"m1"}',
      );
      expect(reaction.protocolVersion, 3);
      expect(
        await bobCrypto.decryptMessage(contact: aliceOnBob, envelope: reaction),
        '{"target":"m1"}',
      );
      // Same ciphertext again (a second route) is served from the cache...
      expect(
        await bobCrypto.decryptMessage(contact: aliceOnBob, envelope: reaction),
        '{"target":"m1"}',
      );
      // ...but not under a rewritten kind.
      final rewritten = RelayEnvelope.fromJson({
        ...reaction.toJson(),
        'kind': 'message_delete',
      });
      await expectLater(
        bobCrypto.decryptMessage(contact: aliceOnBob, envelope: rewritten),
        throwsFormatException,
      );
    });

    test('a contact removal notice still reaches a ratchet peer', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      await alice.removeContact(bob.identity!.deviceId);
      await settle([alice, bob]);
      expect(bob.contacts.single.isArchived, isTrue);
    });

    test('a delayed old capability list cannot withdraw the ratchet', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      // Taken before pairing: on a slow machine the session can be
      // confirmed while pairing finishes.
      final beforeConfirmation = DateTime.now().toUtc();
      await _pairControllers(alice, bob);
      await settle([alice, bob]);
      await alice.sendMessage(contact: alice.contacts.single, body: 'a1');
      await bob.sendMessage(contact: bob.contacts.single, body: 'b1');
      await settle([alice, bob]);
      final me = alice.identity!;
      final bobOnAlice = alice.contacts.single;
      final staticOnly = CryptoService(identityProvider: () => me);
      Future<RelayEnvelope> exchangeWithout(DateTime createdAt) async =>
          staticOnly.encryptPayloadEnvelope(
            kind: 'contact_exchange',
            messageId: 'xchg-${createdAt.microsecondsSinceEpoch}',
            conversationId: 'contact-exchange-${bobOnAlice.deviceId}',
            senderAccountId: me.accountId,
            senderDeviceId: me.deviceId,
            recipientDeviceId: bobOnAlice.deviceId,
            contact: bobOnAlice,
            plaintext: jsonEncode({
              'exchangeVersion': 2,
              'invitePayload': (await alice.buildInvite()).encodePayload(),
              'featureCapabilityVersion': 1,
              'featureCapabilities': ['groupPollsV1'],
              'requestPeerCapabilities': false,
            }),
            createdAt: createdAt,
          );
      await bob.processEnvelopesForTesting([
        await exchangeWithout(beforeConfirmation),
      ]);
      await settle([bob], rounds: 2);
      expect(await bob.hasRatchetSessionForTesting(me.deviceId), isTrue);
      await bob.processEnvelopesForTesting([
        await exchangeWithout(DateTime.now().toUtc()),
      ]);
      await settle([bob], rounds: 2);
      expect(await bob.hasRatchetSessionForTesting(me.deviceId), isFalse);
    });

    test(
      'moving one device to a build without the ratchet keeps chats working',
      () async {
        final relay = _FakeRelayClient();
        final bobVault = _MemoryVaultStore();
        final alice = await ratchetController(relay, 'Alice');
        final bob = await ratchetController(relay, 'Bob', vaultStore: bobVault);
        addTearDown(alice.dispose);
        await establish(alice, bob);
        bob.dispose();
        final stable = await ratchetController(
          relay,
          'Bob',
          vaultStore: bobVault,
          createIdentity: false,
          ratchet: false,
        );
        addTearDown(stable.dispose);
        await settle([alice, stable]);
        await stable.sendMessage(
          contact: stable.contacts.single,
          body: 'from stable',
        );
        await alice.sendMessage(
          contact: alice.contacts.single,
          body: 'to stable',
        );
        await settle([alice, stable], rounds: 12);
        final aliceId = alice.identity!.deviceId;
        expect(
          alice.messagesFor(stable.identity!.deviceId).map((m) => m.body),
          contains('from stable'),
        );
        expect(
          stable.messagesFor(aliceId).map((m) => m.body),
          contains('to stable'),
        );
      },
    );

    test('controls sent on a session the peer lost are sent again', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      final original = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((m) => m.body == 'a1');
      await bob.forgetRatchetSessionsForTesting(aliceId);
      await alice.editMessage(
        contact: alice.contacts.single,
        messageId: original.id,
        body: 'a1 edited',
      );
      await settle([alice, bob], rounds: 12);
      expect(
        bob.messagesFor(aliceId).map((m) => m.body),
        contains('a1 edited'),
      );
    });

    // Olm decrypts only within its last few ratchet chains: a message held
    // up (a relay lease that replays a minute later) can no longer be
    // decrypted, and the receiver asks for a new session. What waits for
    // that contact is then sent again at once, encrypted on the new
    // session, not on the next retry pass (device lab: a message lost).
    Future<void> pollOnly(List<MessengerController> controllers) async {
      for (var round = 0; round < 12; round++) {
        for (final controller in controllers) {
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    test('after a reset, waiting messages are sent again at once', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      await bob.forgetRatchetSessionsForTesting(aliceId);
      await alice.sendMessage(contact: alice.contacts.single, body: 'held');
      await pollOnly([alice, bob]);
      expect(bob.messagesFor(aliceId).map((m) => m.body), contains('held'));
    });

    test(
      'after a reset, waiting group messages are sent again at once',
      () async {
        final relay = _FakeRelayClient();
        final alice = await ratchetController(relay, 'Alice');
        final bob = await ratchetController(relay, 'Bob');
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await establish(alice, bob);
        final group = await alice.createGroup(
          title: 'Held',
          members: alice.contacts,
        );
        await settle([alice, bob]);
        final aliceId = alice.identity!.deviceId;
        await bob.forgetRatchetSessionsForTesting(aliceId);
        await alice.sendGroupMessage(
          groupId: group.groupId,
          body: 'held group',
        );
        await pollOnly([alice, bob]);
        expect(
          bob.messagesForGroup(group.groupId).map((m) => m.body),
          contains('held group'),
        );
      },
    );

    test('after a reset, a group invitation is sent again at once', () async {
      // Right after pairing the two sessions can cross: the first group
      // a contact was added to then waited for the next retry.
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      await bob.forgetRatchetSessionsForTesting(alice.identity!.deviceId);
      final group = await alice.createGroup(
        title: 'Crossed',
        members: alice.contacts,
      );
      await pollOnly([alice, bob]);
      expect(bob.groups.map((g) => g.groupId), contains(group.groupId));
    });

    test('waiting messages are re-sent at most every 30 s per peer', () async {
      // Bundles are cheap: a stream of them must not have everything
      // waiting encrypted and sent again each time.
      final relay = _FakeRelayClient();
      var clock = DateTime.now().toUtc();
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        ratchetEngine: FakeRatchetEngine(),
        nowProvider: () => clock,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      // Bob's acknowledgements never get back: the message keeps waiting.
      relay.shouldFailStore = (_, _, _, recipient, envelope) =>
          recipient == aliceId && envelope.kind == 'ack';
      await alice.sendMessage(contact: alice.contacts.single, body: 'waiting');
      await settle([alice, bob], rounds: 2);
      final id = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'waiting')
          .id;
      int copies() =>
          relay.storedEnvelopes.where((e) => e.messageId == id).length;
      Future<void> resend() async {
        alice.resendWaitingMessagesForTesting(bobId);
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }

      final before = copies();
      await resend();
      final once = copies();
      expect(once, greaterThan(before));
      await resend();
      await resend();
      expect(copies(), once, reason: 'again within 30 s');
      clock = clock.add(const Duration(seconds: 31));
      await resend();
      expect(copies(), greaterThan(once));
    });

    test(
      'relay fetches lease briefly and wait longer on a slow link',
      () async {
        // A fetch whose reply is lost leaves its envelopes leased: they came
        // back a minute later, too late to decrypt, on the device lab.
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        await alice.pollNow();
        expect(relay.leasedFetches, isNotEmpty);
        expect(relay.leasedFetches.last.$2, const Duration(seconds: 19));
        expect(relay.leasedFetches.last.$1, const Duration(seconds: 4));
        relay.fetchDelay = const Duration(seconds: 3);
        await alice.pollNow();
        await alice.pollNow();
        relay.fetchDelay = Duration.zero;
        relay.leasedFetches.clear();
        await alice.pollNow();
        // Three of its recent round trips: more than the default 4 s (LAN
        // routes keep their own short limit).
        expect(
          relay.leasedFetches
              .map((fetch) => fetch.$1)
              .reduce((a, b) => a > b ? a : b),
          greaterThan(const Duration(seconds: 4)),
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'a link slower than the first limit gets more time after it',
      () async {
        // Every reply takes 5 s: with no successful fetch to learn from,
        // the limit stayed at 4 s and every fetch timed out.
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        relay.fetchDelay = const Duration(seconds: 5);
        relay.leasedFetches.clear();
        await alice.pollNow();
        expect(
          relay.leasedFetches
              .firstWhere((fetch) => fetch.$1 > const Duration(seconds: 1))
              .$1,
          const Duration(seconds: 4),
        );
        relay.leasedFetches.clear();
        await alice.pollNow();
        final relayFetches = relay.leasedFetches
            .where((fetch) => fetch.$1 > const Duration(seconds: 1))
            .toList();
        expect(relayFetches, isNotEmpty);
        for (final (timeout, lease) in relayFetches) {
          expect(timeout, greaterThan(const Duration(seconds: 5)));
          // Long enough to process and acknowledge after the reply.
          expect(lease, timeout + const Duration(seconds: 15));
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('a lost session recovers through a reset bundle', () async {
      final relay = _FakeRelayClient();
      final alice = await ratchetController(relay, 'Alice');
      final bob = await ratchetController(relay, 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await establish(alice, bob);
      final aliceId = alice.identity!.deviceId;
      await bob.forgetRatchetSessionsForTesting(aliceId);
      await alice.sendMessage(contact: alice.contacts.single, body: 'lost');
      await settle([alice, bob], rounds: 12);
      expect(bob.messagesFor(aliceId).map((m) => m.body), contains('lost'));
      expect(await bob.hasRatchetSessionForTesting(aliceId), isTrue);
    });
  });
}
