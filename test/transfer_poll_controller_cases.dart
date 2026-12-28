part of 'messenger_controller_test.dart';

void _transferPollControllerTests() {
  for (final end in ['pause', 'timeout', 'rewind']) {
    test('a polled block boosts only its active file until $end', () async {
      final shared = _FakeRelayClient();
      final tx = _GatedRelayClient(shared);
      final rx = _GatedRelayClient(shared);
      var now = DateTime.now().toUtc();
      final sender = await _createController(
        relayClient: tx,
        displayName: 'Sender',
        nowProvider: () => now,
      );
      addTearDown(sender.dispose);
      final receiver = await _createController(
        relayClient: rx,
        displayName: 'Receiver',
        nowProvider: () => now,
      );
      addTearDown(receiver.dispose);
      await _pairControllers(sender, receiver);
      await receiver.updateGlobalConnectivity(
        receiver.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      tx.reachable = {'relay.example'};
      rx.reachable = {'relay.example'};
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: Uint8List(300 * 1024),
        fileName: 'relayed.bin',
      );
      await receiver.pollNow();
      final id = receiver
          .messagesFor(sender.identity!.deviceId)
          .singleWhere((message) => message.attachment != null)
          .attachment!
          .id;
      expect(receiver.attachmentAwaitingAcceptance(id), isTrue);
      now = now.add(const Duration(seconds: 21));
      expect(receiver.hasActiveTransfer, isTrue);
      expect(receiver.pollIntervalForTesting, const Duration(seconds: 15));
      await receiver.acceptIncomingAttachment(id);
      expect(receiver.pollIntervalForTesting, const Duration(seconds: 5));
      await receiver.pollNow();
      await sender.pollNow();
      expect(sender.relayTransferPollBoosted, isTrue);
      expect(sender.pollIntervalForTesting, const Duration(milliseconds: 250));
      switch (end) {
        case 'pause':
          await sender.pauseAttachment(id);
          expect(sender.hasActiveTransfer, isTrue);
          expect(sender.relayTransferPollBoosted, isFalse);
          now = now.add(const Duration(seconds: 21));
          expect(sender.pollIntervalForTesting, const Duration(seconds: 15));
          await sender.resumeAttachment(id);
          expect(sender.pollIntervalForTesting, const Duration(seconds: 5));
        case 'timeout':
          now = now.add(const Duration(seconds: 30));
          expect(sender.relayTransferPollBoosted, isTrue);
          now = now.add(const Duration(microseconds: 1));
        case 'rewind':
          now = now.subtract(const Duration(seconds: 1));
          expect(sender.relayTransferPollBoosted, isFalse);
          now = now.add(const Duration(seconds: 1));
      }
      expect(sender.relayTransferPollBoosted, isFalse);
      expect(sender.pollIntervalForTesting, const Duration(seconds: 5));
    });
  }
}
