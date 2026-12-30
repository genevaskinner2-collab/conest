part of 'messenger_controller_test.dart';

void registerMessengerControllerShard03() {
  _registerConversationDeliveryControllerTests();
  group('nothing in incoming processing waits for a carrier', () {
    test(
      'a group membership update is acknowledged after processing',
      () async {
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
        // Bob reads nothing until the test hands him the update.
        relay.fetchDelay = const Duration(hours: 1);
        relay.storedEnvelopes.clear();
        final group = await alice.createGroup(
          title: 'G',
          members: alice.contacts,
        );
        final update = relay.storedEnvelopes.firstWhere(
          (e) =>
              e.kind == 'group_membership' &&
              e.recipientDeviceId == bob.identity!.deviceId,
        );
        relay.storeDelayFor = (e) => e.kind == 'group_membership_ack'
            ? const Duration(seconds: 3)
            : Duration.zero;
        final watch = Stopwatch()..start();
        await bob.processEnvelopesForTesting([update], settleReceipts: false);
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'processing waited for the acknowledgement',
        );
        expect(bob.groups.any((g) => g.groupId == group.groupId), isTrue);
        // The acknowledgement still goes.
        await _waitForIroh(
          () => relay.storedEnvelopes.any(
            (e) => e.kind == 'group_membership_ack',
          ),
          timeout: const Duration(seconds: 15),
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'a session offer is answered after processing',
      () async {
        final relay = _FakeRelayClient(
          shouldBlackholeStore: (_, _, _, _, e) => e.kind == 'ratchet_bundle',
        );
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          ratchetEngine: FakeRatchetEngine(),
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          ratchetEngine: FakeRatchetEngine(),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);

        RelayEnvelope? offer;
        for (var i = 0; i < 100 && offer == null; i++) {
          await alice.pollNow();
          await bob.pollNow();
          await alice.retryUnacknowledgedMessagesNow();
          await bob.retryUnacknowledgedMessagesNow();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          offer = relay.storedEnvelopes
              .where((e) => e.kind == 'ratchet_bundle')
              .firstOrNull;
        }
        expect(offer, isNotNull, reason: 'no session offer was made');
        final receiver = offer!.recipientDeviceId == alice.identity!.deviceId
            ? alice
            : bob;
        relay.storeDelayFor = (e) =>
            e.kind == 'ratchet_bundle' || e.kind == 'ratchet_hello'
            ? const Duration(seconds: 3)
            : Duration.zero;
        final watch = Stopwatch()..start();
        await receiver.processEnvelopesForTesting([
          offer,
        ], settleReceipts: false);
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'processing waited for the answer and the hello',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'answering a group history request does not hold the batch',
      () async {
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
        final group = await alice.createGroup(
          title: 'G',
          members: alice.contacts,
        );
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          return bob.groups.any((g) => g.groupId == group.groupId);
        });
        for (var i = 0; i < 3; i++) {
          await alice.sendGroupMessage(groupId: group.groupId, body: 'g$i');
        }
        final aliceId = alice.identity!.deviceId;
        final bobId = bob.identity!.deviceId;
        relay.fetchDelay = const Duration(hours: 1);
        RelayEnvelope? request;
        for (var i = 0; i < 30 && request == null; i++) {
          unawaited(bob.pollNow());
          await Future<void>.delayed(const Duration(milliseconds: 200));
          request = relay.storedEnvelopes
              .where(
                (e) =>
                    e.kind == 'group_history' &&
                    e.senderDeviceId == bobId &&
                    e.recipientDeviceId == aliceId,
              )
              .firstOrNull;
        }
        expect(request, isNotNull, reason: 'Bob never asked for the history');
        // A carrier's turn for the answer takes seconds.
        relay.storeDelayFor = (e) => e.kind == 'group_history'
            ? const Duration(seconds: 3)
            : Duration.zero;
        final watch = Stopwatch()..start();
        await alice.processEnvelopesForTesting([
          request!,
        ], settleReceipts: false);
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'processing waited for the answer to go out',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  group('a limiter that holds a send back is a wait', () {
    test(
      'refused attempts do not make the next retry later',
      () async {
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final hub = FakeMatrixHub();
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          matrixCarrierEnabled: true,
          matrixNativeApi: FakeMatrixNative(hub),
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          matrixCarrierEnabled: true,
          matrixNativeApi: FakeMatrixNative(hub),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        // One send a minute, and none may wait: the rest are refused.
        alice.limiterBudgetForTesting = (kind, budget) =>
            kind == TransportKind.matrix
            ? const LimiterBudget(
                name: 'Matrix',
                gap: Duration(minutes: 1),
                burst: 1,
                maxWait: Duration(milliseconds: 100),
              )
            : budget;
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
        for (var i = 0; i < 6; i++) {
          await alice.retryUnacknowledgedMessagesNow();
          await bob.retryUnacknowledgedMessagesNow();
          await alice.pollNow();
          await bob.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        relay.shouldFailStore = (_, _, _, _, _) => true;
        final bobId = bob.identity!.deviceId;
        for (var i = 0; i < 3; i++) {
          await alice.sendMessage(contact: alice.contacts.single, body: 'm$i');
        }
        for (var i = 0; i < 5; i++) {
          await alice.retryUnacknowledgedMessagesNow();
        }
        final refused = alice
            .messagesFor(bobId)
            .where(
              (m) => m.body.startsWith('m') && m.state == DeliveryState.pending,
            )
            .toList();
        expect(refused, isNotEmpty, reason: 'nothing was held back');
        for (final message in refused) {
          expect(
            alice.outboundAttemptsForTesting(bobId, message.id),
            lessThanOrEqualTo(1),
            reason: 'a refusal counted as a failed attempt',
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  group('receipts are sent off the processing path', () {
    Future<(MessengerController, MessengerController, _FakeRelayClient)>
    pairOnRelay({_MemoryVaultStore? bobVault, bool disposeBob = true}) async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        vaultStore: bobVault,
      );
      addTearDown(alice.dispose);
      if (disposeBob) addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      // Each learns what the other can do.
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        return bob.contacts.single.featureCapabilities.contains(
          ApplicationCapability.batchedAcksV1,
        );
      }, reason: 'Bob did not learn what Alice can do');
      return (alice, bob, relay);
    }

    Future<List<RelayEnvelope>> sendBurst(
      MessengerController alice,
      _FakeRelayClient relay,
      int count,
    ) async {
      relay.storedEnvelopes.clear();
      for (var i = 0; i < count; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'm$i');
      }
      final messages = relay.storedEnvelopes
          .where((e) => e.kind == 'direct_message')
          .toList();
      expect(messages, hasLength(count));
      relay.storedEnvelopes.clear();
      return messages;
    }

    test('a carrier that holds sends does not hold message processing, and '
        'the receipts arrive later', () async {
      final (alice, bob, relay) = await pairOnRelay();
      final messages = await sendBurst(alice, relay, 3);
      relay.storeDelayFor = (e) =>
          e.kind == 'ack' ? const Duration(seconds: 2) : Duration.zero;
      final watch = Stopwatch()..start();
      await bob.processEnvelopesForTesting(messages, settleReceipts: false);
      watch.stop();
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'processing waited for the receipts',
      );
      expect(bob.messagesFor(alice.identity!.deviceId), hasLength(3));
      expect(relay.storedEnvelopes.where((e) => e.kind == 'ack'), isEmpty);
      await bob.settleReceiptsForTesting();
      expect(relay.storedEnvelopes.where((e) => e.kind == 'ack'), isNotEmpty);
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice
            .messagesFor(bob.identity!.deviceId)
            .every((m) => m.state == DeliveryState.delivered);
      }, reason: 'the receipts did not arrive');
    });

    test('a burst of 20 messages gets a few receipts from a peer that takes '
        'batched ones, and single receipts from one that does not', () async {
      for (final batched in [true, false]) {
        final (alice, bob, relay) = await pairOnRelay();
        if (!batched) {
          bob.dropContactCapabilityForTesting(
            alice.identity!.deviceId,
            ApplicationCapability.batchedAcksV1,
          );
        } else {
          expect(
            bob.contacts.single.featureCapabilities,
            contains(ApplicationCapability.batchedAcksV1),
          );
        }
        final messages = await sendBurst(alice, relay, 20);
        // A send waits for its turn: the rest of the burst queues behind it.
        relay.storeDelayFor = (e) =>
            e.kind == 'ack' ? const Duration(seconds: 1) : Duration.zero;
        await bob.processEnvelopesForTesting(messages, settleReceipts: false);
        await bob.settleReceiptsForTesting();
        final acks = relay.storedEnvelopes
            .where((e) => e.kind == 'ack')
            .map((e) => e.messageId)
            .toSet();
        if (batched) {
          expect(acks.length, inInclusiveRange(1, 4), reason: 'batched');
        } else {
          // One receipt per message (a copy that came by a second route
          // may add one that names it).
          expect(
            relay.storedEnvelopes
                .where((e) => e.kind == 'ack')
                .map((e) => e.acknowledgedMessageId)
                .toSet(),
            hasLength(20),
            reason: 'old peer',
          );
          expect(acks.length, inInclusiveRange(20, 26), reason: 'old peer');
        }
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice
              .messagesFor(bob.identity!.deviceId)
              .where((m) => m.body.startsWith('m'))
              .every((m) => m.state == DeliveryState.delivered);
        }, reason: 'a message stayed unconfirmed (batched: $batched)');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test(
      'a group member takes batched receipts for a burst of group messages',
      () async {
        final (alice, bob, relay) = await pairOnRelay();
        final group = await alice.createGroup(
          title: 'Burst',
          members: alice.contacts,
        );
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          return bob.groups.any((g) => g.groupId == group.groupId);
        }, reason: 'Bob did not get the group');
        relay.storedEnvelopes.clear();
        for (var i = 0; i < 12; i++) {
          await alice.sendGroupMessage(groupId: group.groupId, body: 'g$i');
        }
        final messages = <RelayEnvelope>[];
        for (final envelope in relay.storedEnvelopes) {
          if (envelope.kind == 'group_message' &&
              envelope.recipientDeviceId == bob.identity!.deviceId &&
              !messages.any((known) => known.messageId == envelope.messageId)) {
            messages.add(envelope);
          }
        }
        expect(messages, hasLength(12));
        relay.storedEnvelopes.clear();
        relay.storeDelayFor = (e) =>
            e.kind == 'ack' ? const Duration(milliseconds: 600) : Duration.zero;
        await bob.processEnvelopesForTesting(messages);
        expect(
          relay.storedEnvelopes
              .where((e) => e.kind == 'ack')
              .map((e) => e.messageId)
              .toSet()
              .length,
          inInclusiveRange(1, 4),
        );
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice
              .messagesForGroup(group.groupId)
              .where((m) => m.body.startsWith('g'))
              .every(
                (m) =>
                    m.recipientStates[bob.identity!.deviceId] ==
                    DeliveryState.delivered,
              );
        }, reason: 'the group messages were not confirmed');
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'a copy by another route while the receipt is on its way gets its route '
      'named afterwards',
      () async {
        final (alice, bob, relay) = await pairOnRelay();
        final messages = await sendBurst(alice, relay, 1);
        // Bob's own fetches would bring copies by the relay route.
        relay.fetchDelay = const Duration(hours: 1);
        relay.storeDelayFor = (e) =>
            e.kind == 'ack' ? const Duration(seconds: 4) : Duration.zero;
        await bob.processEnvelopesForTesting(
          messages,
          route: MessageRoute.emailCarrier,
          settleReceipts: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // The receipt, built with the one route, is still being sent.
        await bob.processEnvelopesForTesting(
          messages,
          route: MessageRoute.nostrCarrier,
          settleReceipts: false,
        );
        await _waitForIroh(
          () =>
              relay.storedEnvelopes
                  .where((e) => e.kind == 'ack')
                  .map((e) => e.messageId)
                  .toSet()
                  .length >=
              2,
          timeout: const Duration(seconds: 30),
          reason: 'the new route was never named to the sender',
        );
      },
    );

    test('a contact whose sends fail costs one failed send, not one per '
        'receipt', () async {
      final (alice, bob, relay) = await pairOnRelay();
      bob.dropContactCapabilityForTesting(
        alice.identity!.deviceId,
        ApplicationCapability.batchedAcksV1,
      );
      final messages = await sendBurst(alice, relay, 10);
      var attempts = 0;
      relay.shouldFailStore = (_, _, _, _, envelope) {
        if (envelope.kind == 'ack') attempts++;
        return envelope.kind == 'ack';
      };
      // What one failed receipt costs (every route it tries)...
      await bob.processEnvelopesForTesting([messages.first]);
      final one = attempts;
      expect(one, greaterThan(0));
      attempts = 0;
      // ...is what nine more cost together: the contact is left to the
      // retry loop after the first failure.
      await bob.processEnvelopesForTesting(messages.skip(1).toList());
      expect(
        attempts,
        lessThanOrEqualTo(one),
        reason: 'every receipt tried the dead route ($attempts, one: $one)',
      );
      expect(
        bob.pendingAckDeliveries.where((entry) => entry.attempts > 1),
        hasLength(1),
        reason: 'more than one receipt was tried',
      );
    });

    test(
      'a receipt queued for a contact that is then removed is not sent',
      () async {
        final (alice, bob, relay) = await pairOnRelay();
        bob.dropContactCapabilityForTesting(
          alice.identity!.deviceId,
          ApplicationCapability.batchedAcksV1,
        );
        final messages = await sendBurst(alice, relay, 3);
        relay.storeDelayFor = (e) =>
            e.kind == 'ack' ? const Duration(seconds: 1) : Duration.zero;
        await bob.processEnvelopesForTesting(messages, settleReceipts: false);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await bob.removeContact(alice.identity!.deviceId, notifyPeer: false);
        await bob.settleReceiptsForTesting();
        expect(
          relay.storedEnvelopes
              .where((e) => e.kind == 'ack')
              .map((e) => e.messageId)
              .toSet(),
          // One at most: under load the removal can come before the first.
          hasLength(lessThanOrEqualTo(1)),
          reason: 'receipts went to a contact that was removed',
        );
      },
    );

    test('disposing stops the queue and saves nothing afterwards', () async {
      final vault = _MemoryVaultStore();
      final (alice, bob, relay) = await pairOnRelay(
        bobVault: vault,
        disposeBob: false,
      );
      bob.dropContactCapabilityForTesting(
        alice.identity!.deviceId,
        ApplicationCapability.batchedAcksV1,
      );
      final messages = await sendBurst(alice, relay, 3);
      relay.storeDelayFor = (e) =>
          e.kind == 'ack' ? const Duration(milliseconds: 700) : Duration.zero;
      await bob.processEnvelopesForTesting(messages, settleReceipts: false);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      bob.dispose();
      final saves = vault.saveCount;
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(vault.saveCount, saves, reason: 'saved after dispose');
      expect(
        relay.storedEnvelopes
            .where((e) => e.kind == 'ack')
            .map((e) => e.messageId)
            .toSet()
            .length,
        lessThanOrEqualTo(1),
        reason: 'the queue went on after dispose',
      );
    });

    test('ids a batched receipt adds are ignored unless they are messages '
        'sent to that contact in that chat', () async {
      final (alice, bob, relay) = await pairOnRelay();
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final group = await alice.createGroup(
        title: 'Other chat',
        members: alice.contacts,
      );
      await alice.sendGroupMessage(groupId: group.groupId, body: 'in a group');
      final inGroup = alice
          .messagesForGroup(group.groupId)
          .singleWhere((m) => m.body == 'in a group')
          .id;
      await bob.sendMessage(contact: bob.contacts.single, body: 'from bob');
      final incoming = bob.messagesFor(aliceId).single.id;
      final sent = await sendBurst(alice, relay, 2);
      relay.fetchDelay = const Duration(hours: 1);
      final chat = sent.first.conversationId;
      for (final id in [
        sent.first.messageId,
        inGroup,
        incoming,
        'ghost',
        sent.last.messageId,
      ]) {
        bob.queueReceiptForTesting(
          contactDeviceId: aliceId,
          messageId: id,
          conversationId: chat,
          send: id == sent.last.messageId,
        );
      }
      await bob.settleReceiptsForTesting();
      final acks = <RelayEnvelope>[];
      for (final e in relay.storedEnvelopes) {
        if (e.kind == 'ack' &&
            e.recipientDeviceId == aliceId &&
            e.senderDeviceId == bobId &&
            !acks.any((known) => known.messageId == e.messageId)) {
          acks.add(e);
        }
      }
      expect(acks, hasLength(1));
      final before = alice.confirmedFamiliesForTesting;
      await alice.processEnvelopesForTesting(acks);
      expect(
        alice.confirmedFamiliesForTesting - before,
        2,
        reason: 'ids that are not Alice\'s messages to Bob left marks',
      );
      expect(
        alice.messagesFor(bobId).where((m) => m.outbound).map((m) => m.state),
        everyElement(DeliveryState.delivered),
      );
    });

    test('a receipt names at most 64 messages', () async {
      final previous = MessengerController.receiptBatchLimit;
      MessengerController.receiptBatchLimit = 100;
      addTearDown(() => MessengerController.receiptBatchLimit = previous);
      final (alice, bob, relay) = await pairOnRelay();
      final aliceId = alice.identity!.deviceId;
      final sent = await sendBurst(alice, relay, 80);
      relay.fetchDelay = const Duration(hours: 1);
      for (final envelope in sent) {
        bob.queueReceiptForTesting(
          contactDeviceId: aliceId,
          messageId: envelope.messageId,
          conversationId: envelope.conversationId,
          send: envelope == sent.last,
        );
      }
      await bob.settleReceiptsForTesting();
      final acks = <RelayEnvelope>[];
      for (final e in relay.storedEnvelopes) {
        if (e.kind == 'ack' &&
            e.recipientDeviceId == aliceId &&
            !acks.any((known) => known.messageId == e.messageId)) {
          acks.add(e);
        }
      }
      expect(acks, hasLength(1));
      await alice.processEnvelopesForTesting(acks);
      expect(
        alice
            .messagesFor(bob.identity!.deviceId)
            .where((m) => m.outbound && m.state == DeliveryState.delivered),
        hasLength(64),
      );
    });

    test('copies by a new route while many receipts are on their way are named '
        'afterwards, without timers', () async {
      final (alice, bob, relay) = await pairOnRelay();
      final messages = await sendBurst(alice, relay, 5);
      bob.dropContactCapabilityForTesting(
        alice.identity!.deviceId,
        ApplicationCapability.batchedAcksV1,
      );
      relay.fetchDelay = const Duration(hours: 1);
      relay.storeDelayFor = (e) =>
          e.kind == 'ack' ? const Duration(seconds: 2) : Duration.zero;
      await bob.processEnvelopesForTesting(
        messages,
        route: MessageRoute.emailCarrier,
        settleReceipts: false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await bob.processEnvelopesForTesting(
        messages,
        route: MessageRoute.nostrCarrier,
        settleReceipts: false,
      );
      await bob.settleReceiptsForTesting();
      // The one-shot timers of copies seen before their receipt was sent
      // are done within seconds; nothing polls.
      await Future<void>.delayed(const Duration(seconds: 1));
      await bob.settleReceiptsForTesting();
      final perMessage = <String, int>{};
      for (final e in relay.storedEnvelopes.where((e) => e.kind == 'ack')) {
        perMessage[e.acknowledgedMessageId!] =
            (perMessage[e.acknowledgedMessageId!] ?? 0) + 1;
      }
      expect(perMessage.length, 5);
      relay.fetchDelay = Duration.zero;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        final families = {
          for (final m in alice.messagesFor(bob.identity!.deviceId))
            if (m.outbound && m.body.startsWith('m'))
              for (final t in m.routeTrace)
                if (t.mark == MessageRouteMark.confirmed) t.route.family,
        };
        return families.contains(MessageRoute.emailCarrier) &&
            families.contains(MessageRoute.nostrCarrier);
      }, reason: 'the sender never heard of the new route');
      await Future<void>.delayed(const Duration(seconds: 4));
      expect(bob.routeReceiptTimersForTesting, 0, reason: "timers linger");
    });

    test(
      'a receipt not sent before a crash is sent after the restart',
      () async {
        final vault = _MemoryVaultStore();
        final (alice, bob, relay) = await pairOnRelay(
          bobVault: vault,
          disposeBob: false,
        );
        final messages = await sendBurst(alice, relay, 1);
        // The send never completes: the app goes away while it waits.
        relay.storeDelayFor = (e) =>
            e.kind == 'ack' ? const Duration(minutes: 10) : Duration.zero;
        await bob.processEnvelopesForTesting(messages, settleReceipts: false);
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(relay.storedEnvelopes.where((e) => e.kind == 'ack'), isEmpty);
        bob.dispose();
        relay.storeDelayFor = null;
        final restored = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          vaultStore: vault,
          createIdentity: false,
        );
        addTearDown(restored.dispose);
        expect(restored.pendingAckDeliveries, isNotEmpty);
        await restored.retryPendingAckDeliveriesForTesting();
        expect(relay.storedEnvelopes.where((e) => e.kind == 'ack'), isNotEmpty);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice
              .messagesFor(bob.identity!.deviceId)
              .where((m) => m.body == 'm0')
              .every((m) => m.state == DeliveryState.delivered);
        }, reason: 'the receipt after the restart did not confirm');
      },
    );
  });

  group('push to talk', () {
    Future<(MessengerController, MessengerController, _VoiceRecordingBridge)>
    pair() async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final bridge = _VoiceRecordingBridge();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: bridge,
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        platformBridge: _VoiceRecordingBridge(),
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      await _waitForIroh(
        () => alice.contacts.single.featureCapabilities.contains(
          ApplicationCapability.voiceCallsV1,
        ),
      );
      await alice.updateVoiceSettings(
        alice.voiceSettings.copyWith(inputMode: VoiceInputMode.pushToTalk),
      );
      return (alice, bob, bridge);
    }

    Future<void> connect(
      MessengerController alice,
      MessengerController bob,
    ) async {
      final call = await alice.voiceCallService!.startOutgoing(
        bob.identity!.deviceId,
      );
      await alice.voiceCallService!.onAccepted(callId: call.callId);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }

    test('a hold from the last call does not open the next one', () async {
      final (alice, bob, bridge) = await pair();
      await connect(alice, bob);
      expect(bridge.mutes.last, isTrue);
      await alice.setPushToTalkHeld(true);
      expect(bridge.mutes.last, isFalse);
      await alice.voiceCallService!.end();
      await Future<void>.delayed(Duration.zero);
      expect(alice.pushToTalkHeld, isFalse);
      bridge.mutes.clear();
      await connect(alice, bob);
      expect(bridge.mutes, isNotEmpty);
      expect(bridge.mutes.last, isTrue);
    });

    test('a group-call change during a 1:1 call keeps the hold', () async {
      final (alice, bob, bridge) = await pair();
      await connect(alice, bob);
      await alice.setPushToTalkHeld(true);
      // The group service really announces a change (the controller's
      // listener runs on it) while no group call is joined.
      var changes = 0;
      final watch = alice.groupCallService!.changes.listen((_) => changes++);
      addTearDown(watch.cancel);
      await alice.groupCallService!.setNoiseSuppression(true);
      await Future<void>.delayed(Duration.zero);
      expect(changes, 1);
      expect(alice.pushToTalkHeld, isTrue);
      expect(bridge.mutes.last, isFalse);
    });

    test('letting go during reconnect mutes before the route returns', () async {
      final (alice, bob, bridge) = await pair();
      await connect(alice, bob);
      final voice = alice.voiceCallService!;
      final id = voice.active!.callId;
      await alice.setPushToTalkHeld(true);
      expect(bridge.mutes.last, isFalse);
      await voice.reconnecting(callId: id);
      await alice.releasePushToTalk();
      expect(voice.active!.state, VoiceCallState.reconnecting);
      expect(bridge.mutes.last, isTrue);
      bridge.mutes.clear();
      await voice.toggleMute();
      await voice.toggleMute();
      await pumpEventQueue();
      expect(voice.active!.muted, isFalse);
      expect(bridge.mutes, isNotEmpty);
      expect(bridge.mutes, everyElement(isTrue));
      voice.noteMediaReceived(id);
      await pumpEventQueue();
      expect(bridge.mutes.last, isTrue);
      await alice.setPushToTalkHeld(true);
      expect(bridge.mutes.last, isFalse);
      await voice.end();
    });

    test('losing the window focus lets go of the key', () async {
      final (alice, bob, bridge) = await pair();
      await connect(alice, bob);
      await alice.setPushToTalkHeld(true);
      alice.setWindowFocused(false);
      await Future<void>.delayed(Duration.zero);
      expect(alice.pushToTalkHeld, isFalse);
      expect(bridge.mutes.last, isTrue);
      await alice.setPushToTalkHeld(true);
      alice.setAppForegroundState(false);
      await Future<void>.delayed(Duration.zero);
      expect(alice.pushToTalkHeld, isFalse);
    });
  });

  group('a call whose audio device stops', () {
    Future<(MessengerController, _VoiceRecordingBridge)> connectedCall({
      _VoiceRecordingBridge? audio,
      _InProcessIrohNetwork? mesh,
    }) async {
      final waits = MessengerController.callAudioRetryWaits;
      MessengerController.callAudioRetryWaits = const [
        Duration(milliseconds: 10),
        Duration(milliseconds: 10),
      ];
      addTearDown(() => MessengerController.callAudioRetryWaits = waits);
      final network = mesh ?? _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final bridge = audio ?? _VoiceRecordingBridge();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: bridge,
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        keepErrorHistory: true,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        platformBridge: _VoiceRecordingBridge(),
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      await _waitForIroh(
        () => alice.contacts.single.featureCapabilities.contains(
          ApplicationCapability.voiceCallsV1,
        ),
      );
      final call = await alice.voiceCallService!.startOutgoing(
        bob.identity!.deviceId,
      );
      await alice.voiceCallService!.onAccepted(callId: call.callId);
      expect(alice.voiceCallService!.active?.state, VoiceCallState.connected);
      return (alice, bridge);
    }

    for (final change in ['push-to-talk', 'replacement', 'newer choice']) {
      test('late noise suppression preserves $change', () async {
        final bridge = _HeldSuppressionBridge();
        final (alice, _) = await connectedCall(audio: bridge);
        final old = alice.setVoiceNoiseSuppression(false);
        await bridge.entered.future;
        switch (change) {
          case 'push-to-talk':
            await alice.updateVoiceSettings(
              alice.voiceSettings.copyWith(inputMode: VoiceInputMode.pushToTalk),
            );
          case 'replacement':
            await alice.resetIdentity();
            await alice.createIdentity(displayName: 'Replacement');
          case 'newer choice':
            await alice.setVoiceNoiseSuppression(true);
        }
        final expectedDevice = alice.identity!.deviceId;
        bridge.release.complete();
        await old;
        expect(alice.identity!.deviceId, expectedDevice);
        final suppressed = change != 'push-to-talk';
        expect(alice.identity!.voiceNoiseSuppressionEnabled, suppressed);
        expect(alice.voiceCallService!.noiseSuppressionEnabled, suppressed);
        if (alice.groupCallService case final group?) {
          expect(group.noiseSuppressionEnabled, suppressed);
        }
        if (change != 'replacement') expect(bridge.applied, suppressed);
        if (change == 'push-to-talk') {
          expect(alice.voiceSettings.inputMode, VoiceInputMode.pushToTalk);
          await alice.setPushToTalkHeld(true);
          await alice.releasePushToTalk();
          expect(bridge.mutes.last, isTrue);
        }
      });
    }

    test('an earlier device error cannot reopen a later call', () async {
      const retry = Duration(seconds: 71);
      final retries = <void Function()>[];
      await runZoned(() async {
        final (alice, bridge) = await connectedCall();
        MessengerController.callAudioRetryWaits = const [retry];
        final service = alice.voiceCallService!;
        final peer = service.active!.peerDeviceId;
        bridge.frames.addError(StateError('Audio device stream stopped.'));
        await Future<void>.delayed(Duration.zero);
        expect(retries, hasLength(1));
        await service.end();
        final next = await service.startOutgoing(peer);
        await service.onAccepted(callId: next.callId);
        final opened = bridge.opens;
        bridge.frames.addError(StateError('New call device stopped.'));
        await Future<void>.delayed(Duration.zero);
        retries.first();
        await Future<void>.delayed(Duration.zero);
        expect(bridge.opens, opened);
        expect(retries, hasLength(2));
        bridge.frames.addError(StateError('Same outage repeated.'));
        await Future<void>.delayed(Duration.zero);
        expect(retries, hasLength(2));
        await service.reconnecting(callId: next.callId);
        retries.last();
        await Future<void>.delayed(Duration.zero);
        expect(bridge.opens, opened + 1);
        expect(service.active!.state, VoiceCallState.reconnecting);
        service.noteMediaReceived(next.callId);
        expect(service.active!.callId, next.callId);
        expect(service.active!.state, VoiceCallState.connected);
      }, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration != retry) {
            return parent.createTimer(zone, duration, callback);
          }
          retries.add(zone.bindCallback(callback));
          return parent.createTimer(zone, Duration.zero, () {});
        },
      ));
    });

    test('frames stay blocked when releasing push to talk fails', () async {
      final network = _InProcessIrohNetwork();
      final media = _RefusingMuteBridge();
      final (alice, _) = await connectedCall(audio: media, mesh: network);
      await alice.updateVoiceSettings(
        alice.voiceSettings.copyWith(inputMode: VoiceInputMode.pushToTalk),
      );
      final packets = <IrohBridgeDatagram>[];
      for (final endpoint in network.bridges.values) {
        final watch = endpoint.datagrams.listen(packets.add);
        addTearDown(watch.cancel);
      }
      await alice.setPushToTalkHeld(true);
      media.frames.add(Uint8List(20));
      await _waitForIroh(() => packets.length == 1);
      media.refuse = true;
      await alice.releasePushToTalk();
      media.frames.add(Uint8List(20));
      await pumpEventQueue();
      expect(packets, hasLength(1));
      media.refuse = false;
      await alice.setPushToTalkHeld(true);
      media.frames.add(Uint8List(20));
      await _waitForIroh(() => packets.length == 2);
      await alice.voiceCallService!.end();
    });

    test('a recovered call restores push to talk before sending frames', () async {
      final network = _InProcessIrohNetwork();
      final media = _RecoveringVoiceBridge();
      final (alice, _) = await connectedCall(audio: media, mesh: network);
      await alice.updateVoiceSettings(
        alice.voiceSettings.copyWith(inputMode: VoiceInputMode.pushToTalk),
      );
      expect(media.mutes.last, isTrue);
      media.mutes.clear();
      final packets = <IrohBridgeDatagram>[];
      for (final endpoint in network.bridges.values) {
        final watch = endpoint.datagrams.listen(packets.add);
        addTearDown(watch.cancel);
      }
      media.frames.addError(StateError('Device changed'));
      await _waitForIroh(() => alice.exportErrorHistory().contains('Call audio moved'));
      expect(media.mutes, [true]);
      expect(packets, isEmpty);
      await alice.setPushToTalkHeld(true);
      media.frames.add(Uint8List(20));
      await _waitForIroh(() => packets.isNotEmpty);
      expect(packets, hasLength(1));
    });

    test('moves to the current device and keeps going', () async {
      final (alice, bridge) = await connectedCall();
      final opened = bridge.opens;
      bridge.frames.addError(StateError('Audio device stream stopped.'));
      await _waitForIroh(
        () => alice.exportErrorHistory().contains('Call audio moved'),
        reason: 'the call audio was not reopened',
      );
      expect(bridge.opens, opened + 1);
      expect(alice.voiceCallService!.active?.state, VoiceCallState.connected);
    });

    test('ends when no device opens', () async {
      final (alice, bridge) = await connectedCall();
      bridge.openFails = true;
      bridge.frames.addError(StateError('Audio device stream stopped.'));
      await _waitForIroh(
        () => alice.voiceCallService!.active?.state != VoiceCallState.connected,
        reason: 'the call did not end',
      );
      expect(alice.exportErrorHistory(), contains('Call audio did not reopen'));
    });
  });
}

class _HeldSuppressionBridge extends _VoiceRecordingBridge {
  bool applied = true;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> setVoiceCallNoiseSuppression(bool enabled) async {
    if (!enabled && !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    applied = enabled;
  }
}

class _RefusingMuteBridge extends _VoiceRecordingBridge {
  bool refuse = false;
  @override
  Future<void> setVoiceCallMuted(bool muted) async {
    if (muted && refuse) throw StateError('Mute unavailable');
    await super.setVoiceCallMuted(muted);
  }
}

class _RecoveringVoiceBridge extends _VoiceRecordingBridge {
  @override
  Future<bool> openVoiceCallMedia({
    required String peerDeviceId,
    required bool outgoing,
  }) async {
    final opened = await super.openVoiceCallMedia(
      peerDeviceId: peerDeviceId,
      outgoing: outgoing,
    );
    if (opens > 1) {
      frames.add(Uint8List(20));
      await Future<void>.delayed(Duration.zero);
    }
    return opened;
  }
}
