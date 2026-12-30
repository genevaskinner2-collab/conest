part of 'messenger_controller_test.dart';

void _registerConversationDeliveryControllerTests() {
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
      Future<RelayEnvelope> receipt(bool read) => crypto.encryptPayloadEnvelope(
        kind: 'ack',
        messageId: read ? 'read-watermark' : 'batch-confirmation',
        conversationId: rows.first.conversationId,
        senderAccountId: peer.accountId,
        senderDeviceId: peer.deviceId,
        recipientDeviceId: sender.identity!.deviceId,
        contact: receiver.contacts.single,
        createdAt: read ? signedRead : signedDelivery,
        acknowledgedMessageId: read ? watermark : first,
        plaintext: jsonEncode({
          'receipt': read ? 'read' : 'delivered',
          'acknowledgedMessageId': read ? watermark : first,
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
      tick = 10 * Duration.microsecondsPerSecond;
      await sender.processEnvelopesForTesting([await receipt(true)]);
      final previous = messages();
      expect(state(previous[0]).awaitsRecipientAck, isTrue);
      expect(state(previous[1]).awaitsRecipientAck, isTrue);
      expect(state(previous[2]), DeliveryState.read);
      final awaiting = sender.awaitingRecipientAckCount;
      final enabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = enabled);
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
    });
  }
}
