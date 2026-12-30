part of 'messenger_controller_test.dart';

void _registerConversationDeliveryControllerTests() {
  test('a seen direct ID cannot acknowledge a mixed-author history', () async {
    final relay = _FakeRelayClient();
    final vault = _MemoryVaultStore();
    final receiver = await _createController(
      relayClient: relay,
      vaultStore: vault,
      displayName: 'Receiver',
    );
    final sender = await _createController(
      relayClient: relay,
      displayName: 'Sender',
    );
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);
    await _pairControllers(receiver, sender);
    final me = receiver.identity!.deviceId;
    final peer = sender.identity!;
    final crypto = CryptoService(identityProvider: () => peer);
    const id = 'accepted-then-restored';
    final envelope = await crypto.encryptPayloadEnvelope(
      kind: 'direct_message',
      messageId: id,
      conversationId: crypto.conversationIdFor(me),
      senderDeviceId: peer.deviceId,
      senderAccountId: peer.accountId,
      recipientDeviceId: me,
      contact: sender.contacts.single,
      plaintext: 'original',
    );
    await receiver.processEnvelopesForTesting([
      envelope,
    ], failOnProcessingError: true);
    await receiver.saveForUpdate();
    final accepted = vault._snapshot;
    expect(accepted.seenMessageDigests, contains(id));
    final chat = accepted.conversations.singleWhere(
      (c) => c.peerDeviceId == peer.deviceId,
    );
    final conflict = ChatMessage(
      id: id,
      conversationId: envelope.conversationId,
      senderDeviceId: me,
      recipientDeviceId: peer.deviceId,
      body: 'local row',
      outbound: true,
      state: DeliveryState.delivered,
      createdAt: envelope.createdAt,
    );
    final altered = accepted.copyWith(
      conversations: [
        chat.copyWith(messages: [...chat.messages, conflict]),
      ],
    );
    vault._snapshot = VaultSnapshot.fromJson(altered.toJson());
    await receiver.initialize(requireUnlock: true);
    final before = receiver.messageReceiptsSent;
    await receiver.processEnvelopesForTesting([
      envelope,
    ], failOnProcessingError: true);
    expect(receiver.messageReceiptsSent, before);
    expect(
      receiver.messagesFor(peer.deviceId).where((m) => m.id == id),
      hasLength(2),
    );
    vault._snapshot = VaultSnapshot.fromJson(accepted.toJson());
    await receiver.initialize(requireUnlock: true);
    await receiver.processEnvelopesForTesting([
      envelope,
    ], failOnProcessingError: true);
    expect(receiver.messageReceiptsSent, before + 1);
  });

  for (final batch in ['two texts', 'mixed', 'changed copy', 'failed save']) {
    test('direct lease across same-owner reload with $batch', () async {
      final relay = _FakeRelayClient();
      final vault = _FailingVaultStore();
      final alice = await _createController(
        relayClient: relay,
        vaultStore: vault,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.flushPendingChanges();
      final receiver = alice.identity!.deviceId;
      final sender = bob.identity!;
      final crypto = CryptoService(identityProvider: () => sender);
      const id = 'accepted-before-reload';
      Future<RelayEnvelope> send(
        String messageId,
        String body, {
        String kind = 'direct_message',
      }) => crypto.encryptPayloadEnvelope(
        kind: kind,
        messageId: messageId,
        conversationId: crypto.conversationIdFor(receiver),
        senderDeviceId: sender.deviceId,
        senderAccountId: sender.accountId,
        recipientDeviceId: receiver,
        contact: bob.contacts.single,
        plaintext: body,
      );
      final packets = [
        await send(id, 'first'),
        if (batch == 'two texts') await send('also-accepted', 'second'),
        if (batch == 'mixed')
          await send(
            'different-kind',
            jsonEncode({'targetMessageId': 'other'}),
            kind: 'message_delete',
          ),
        if (batch == 'changed copy') await send(id, 'different body'),
      ];
      relay.strictLeases = true;
      relay._queues[receiver] = List.of(packets);
      var renewed = false;
      alice.beforeDirectPublicationForTesting = () async {
        alice.beforeDirectPublicationForTesting = null;
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
        await alice.initialize(requireUnlock: true);
        vault.failNextSave = batch == 'failed save';
        renewed = true;
      };
      await alice.pollNow();
      expect(renewed, isTrue);
      expect(
        relay.leasedBatches
            .where((rows) => rows.contains(packets.first))
            .single,
        packets,
      );
      expect(
        alice.messagesFor(sender.deviceId).singleWhere((m) => m.id == id).body,
        'first',
      );
      final held = relay._rows[receiver]!.where(
        (row) => row.envelope.messageId == id,
      );
      if (batch == 'two texts') {
        expect(held, isEmpty);
        final saved = vault._snapshot.conversations.singleWhere(
          (c) => c.peerDeviceId == sender.deviceId,
        );
        expect(
          saved.messages.map((m) => m.body),
          containsAll(['first', 'second']),
        );
        expect(
          vault._snapshot.seenMessageDigests.keys,
          containsAll([id, 'also-accepted']),
        );
      } else {
        expect(held, isNotEmpty);
        expect(held.first.leaseId, isNotNull);
        if (batch == 'failed save') expect(vault.failNextSave, isFalse);
      }
    });
  }

  for (final winner in ['linked edit', 'local send', 'mixed authors']) {
    test('direct copy rechecks $winner during preview', () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final bridge = _RecordingPlatformBridge();
      final alice = await _createController(
        relayClient: relay,
        vaultStore: vault,
        displayName: 'Alice',
        platformBridge: bridge,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.flushPendingChanges();
      final sender = bob.identity!;
      final receiver = alice.identity!.deviceId;
      final crypto = CryptoService(identityProvider: () => sender);
      const id = 'inbound-during-preview';
      final envelope = await crypto.encryptPayloadEnvelope(
        kind: 'direct_message',
        messageId: id,
        conversationId: crypto.conversationIdFor(receiver),
        senderDeviceId: sender.deviceId,
        senderAccountId: sender.accountId,
        recipientDeviceId: receiver,
        contact: bob.contacts.single,
        plaintext: 'wire body',
      );
      final rows = [
        if (winner != 'local send')
          ChatMessage(
            id: id,
            conversationId: envelope.conversationId,
            senderDeviceId: sender.deviceId,
            recipientDeviceId: receiver,
            body: 'newer edit',
            outbound: false,
            state: DeliveryState.delivered,
            route: MessageRoute.viaOwnDevice,
            createdAt: envelope.createdAt,
            editedAt: envelope.createdAt.add(const Duration(seconds: 1)),
          ),
        if (winner != 'linked edit')
          ChatMessage(
            id: id,
            conversationId: envelope.conversationId,
            senderDeviceId: receiver,
            recipientDeviceId: sender.deviceId,
            body: 'local message',
            outbound: true,
            state: DeliveryState.delivered,
            createdAt: envelope.createdAt,
          ),
      ];
      // Reload the same owner with a newer copy of the chat. The inbox
      // lifetime remains valid, while the original absence check expires.
      var renewed = false;
      alice.beforeDirectPublicationForTesting = () async {
        alice.beforeDirectPublicationForTesting = null;
        final next = vault._snapshot.copyWith(
          conversations: [
            ConversationRecord(
              id: envelope.conversationId,
              peerDeviceId: sender.deviceId,
              kind: ConversationKind.direct,
              messages: rows,
            ),
          ],
        );
        vault._snapshot = VaultSnapshot.fromJson(next.toJson());
        await alice.initialize();
        alice.setAppForegroundState(false);
        renewed = true;
      };
      final receipts = alice.messageReceiptsSent;
      await alice.processEnvelopesForTesting([
        envelope,
      ], failOnProcessingError: true);
      await alice.saveForUpdate();
      expect(renewed, isTrue);
      final held = alice.messagesFor(sender.deviceId).where((m) => m.id == id);
      expect(held.map((m) => m.body), rows.map((m) => m.body));
      expect(held.map((m) => m.outbound), rows.map((m) => m.outbound));
      expect(held.map((m) => m.editedAt), rows.map((m) => m.editedAt));
      expect(
        bridge.shown.where(
          (call) => call.conversationId == envelope.conversationId,
        ),
        isEmpty,
      );
      final valid = winner == 'linked edit';
      expect(alice.messageReceiptsSent - receipts, valid ? 1 : 0);
      expect(vault._snapshot.seenMessageDigests.containsKey(id), valid);
    });
  }

  test('ordered read prefix stops at the displayed tied direct row', () async {
    final vault = _MemoryVaultStore();
    final now = DateTime.utc(2026, 1, 2);
    final owner = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Owner',
      vaultStore: vault,
      nowProvider: () => now,
    );
    addTearDown(owner.dispose);
    await owner.flushPendingChanges();
    final rows = [
      for (var i = 0; i < 2; i++)
        ChatMessage(
          id: 'm$i',
          conversationId: 'direct',
          senderDeviceId: 'peer',
          recipientDeviceId: owner.identity!.deviceId,
          body: 'visible $i',
          outbound: false,
          state: DeliveryState.delivered,
          createdAt: now.subtract(const Duration(minutes: 5)),
          receivedAt: now.subtract(Duration(minutes: 2 - i)),
        ),
    ];
    await vault.save(
      vault._snapshot.copyWith(
        conversations: [
          ConversationRecord(
            id: 'direct',
            peerDeviceId: 'peer',
            kind: ConversationKind.direct,
            messages: rows,
          ),
        ],
      ),
    );
    await owner.initialize();
    final displayed = owner.messagesFor('peer').first;
    expect(displayed.id, 'm0');
    expect(owner.unreadCountFor('peer'), 2);
    await owner.markConversationReadThroughMessage('peer', displayed);
    expect(owner.unreadCountFor('peer'), 1);
    await owner.flushPendingChanges();
    final direct = (await vault.load()).conversations.singleWhere(
      (c) => c.id == 'direct',
    );
    expect(direct.lastReadAt, displayed.receivedAt);
    await owner.markConversationReadThroughMessage('peer', displayed);
    expect(owner.unreadCountFor('peer'), 1);
  });

  for (final grouped in [false, true]) {
    test('one ${grouped ? 'group' : 'direct'} delivery batch preserves each '
        'arrival, route and signed read boundary', () async {
      final relay = _FakeRelayClient();
      final start = DateTime.now().toUtc();
      var tick = 0;
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
        nowProvider: () => start.add(Duration(microseconds: ++tick)),
      );
      final receiver = await _createController(
        relayClient: relay,
        displayName: 'Recipient',
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);
      await _pairControllers(sender, receiver);
      final peer = receiver.identity!;
      final group = grouped
          ? await sender.createGroup(
              title: 'Receipts',
              members: sender.contacts,
            )
          : null;
      if (group != null) await receiver.pollNow();
      relay.fetchDelay = const Duration(hours: 1);
      for (var i = 0; i < 4; i++) {
        if (group != null) {
          await sender.sendGroupMessage(groupId: group.groupId, body: 'row$i');
        } else {
          await sender.sendMessage(
            contact: sender.contacts.single,
            body: 'row$i',
          );
        }
      }
      List<ChatMessage> messages() =>
          (group == null
                  ? sender.messagesFor(peer.deviceId)
                  : sender.messagesForGroup(group.groupId))
              .where((m) => m.body.startsWith('row'))
              .toList();
      DeliveryState state(ChatMessage row) =>
          group == null ? row.state : row.recipientStates[peer.deviceId]!;
      final rows = messages();
      expect(rows, hasLength(4));
      final first = rows[0].id;
      final second = rows[1].id;
      final watermark = rows[2].id;
      final crypto = CryptoService(identityProvider: () => peer);
      final signedRead = start.add(const Duration(seconds: 2));
      final signedDelivery = start.add(const Duration(seconds: 4));
      final signedLast = start.add(const Duration(seconds: 6));
      Future<RelayEnvelope> receipt(bool read, {bool throughLast = false}) {
        final target = throughLast
            ? rows.last.id
            : read
            ? watermark
            : first;
        return crypto.encryptPayloadEnvelope(
          kind: 'ack',
          messageId: throughLast
              ? 'read-last'
              : read
              ? 'read-watermark'
              : 'batch-confirmation',
          conversationId: rows.first.conversationId,
          senderAccountId: peer.accountId,
          senderDeviceId: peer.deviceId,
          recipientDeviceId: sender.identity!.deviceId,
          contact: receiver.contacts.single,
          createdAt: throughLast
              ? signedLast
              : read
              ? signedRead
              : signedDelivery,
          acknowledgedMessageId: target,
          plaintext: jsonEncode({
            'receipt': read ? 'read' : 'delivered',
            'acknowledgedMessageId': target,
            if (throughLast) 'routes': [MessageRoute.matrixCarrier.name],
            if (!read) ...{
              'acknowledgedMessageIds': [first, 'unknown', second, second],
              'routes': [MessageRoute.emailCarrier.name],
              'routesById': {
                second: [MessageRoute.matrixCarrier.name],
              },
              'arrivedAt': start
                  .add(const Duration(seconds: 1))
                  .toIso8601String(),
              'arrivedAtById': {
                second: start.add(const Duration(seconds: 3)).toIso8601String(),
              },
            },
          }),
        );
      }

      tick = 10 * Duration.microsecondsPerSecond;
      final enabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = enabled);
      int reads() =>
          ActivityCounters.instance.snapshot().rebuilds['readReceiptRows'] ?? 0;
      final beforeRead = reads();
      await sender.processEnvelopesForTesting([await receipt(true)]);
      expect(reads() - beforeRead, 1);
      final previous = messages();
      expect(state(previous[0]).awaitsRecipientAck, isTrue);
      expect(state(previous[1]).awaitsRecipientAck, isTrue);
      expect(state(previous[2]), DeliveryState.read);
      expect(previous[2].recipientReadAt[peer.deviceId], signedRead);
      final awaiting = sender.awaitingRecipientAckCount;
      int publications() =>
          ActivityCounters.instance.snapshot().rebuilds['receiptBatch'] ?? 0;
      final count = publications();
      await sender.processEnvelopesForTesting([await receipt(false)]);
      expect(publications() - count, 1);
      final result = messages();
      expect(state(result[0]), DeliveryState.read);
      expect(state(result[1]), DeliveryState.delivered);
      expect(state(result[2]), DeliveryState.read);
      expect(state(result[3]).awaitsRecipientAck, isTrue);
      expect(state(previous[0]).awaitsRecipientAck, isTrue);
      expect(state(previous[1]).awaitsRecipientAck, isTrue);
      expect(sender.awaitingRecipientAckCount, awaiting - 2);
      final traces = [
        for (final (row, route) in [
          (result[0], MessageRoute.emailCarrier),
          (result[1], MessageRoute.matrixCarrier),
        ])
          row.routeTrace.singleWhere((t) => t.route == route),
      ];
      for (final trace in traces) {
        expect(trace.mark, MessageRouteMark.confirmed);
        expect(trace.signedAt, signedDelivery);
        expect(trace.receiptDeviceId, peer.deviceId);
        expect(trace.deviceId, group == null ? null : peer.deviceId);
      }
      expect(traces[1].observedAt!.isAfter(traces[0].observedAt!), isTrue);
      final beforeLast = reads();
      await sender.processEnvelopesForTesting([
        await receipt(true, throughLast: true),
      ]);
      expect(reads() - beforeLast, 1);
      final latest = messages();
      expect(latest.map(state), everyElement(DeliveryState.read));
      expect(sender.awaitingRecipientAckCount, awaiting - 3);
      expect(state(result[1]), DeliveryState.delivered);
      expect(latest[1].recipientReadAt.containsKey(peer.deviceId), isFalse);
      expect(latest[2].recipientReadAt[peer.deviceId], signedRead);
      expect(latest[3].recipientReadAt[peer.deviceId], signedLast);
      final trace = latest[3].routeTrace.singleWhere(
        (item) => item.route == MessageRoute.matrixCarrier,
      );
      expect(trace.signedAt, signedLast);
      expect(trace.receiptDeviceId, peer.deviceId);
    });
  }
}
