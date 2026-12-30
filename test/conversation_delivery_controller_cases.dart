part of 'messenger_controller_test.dart';

void _registerConversationDeliveryControllerTests() {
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
