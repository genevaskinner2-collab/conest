part of 'messenger_controller_test.dart';

void _attachmentHedgeControllerTests(
  Future<
    (
      MessengerController,
      MessengerController,
      MessengerController,
      _InProcessIrohNetwork,
      _FakeRelayClient,
      void Function(Duration),
    )
  >
  Function({VaultStore? aliceVault})
  linkedPair,
) {
  for (final (fault, hedge) in [
    ('size', true),
    ('tag', true),
    ('tag', false),
    ('overlap', false),
    ('size', false),
  ]) {
    test(
      'a bad attachment $fault leaves the correct live turns (hedge $hedge)',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final vault = _MemoryVaultStore();
        final sender = await _createController(
          relayClient: relay,
          displayName: 'Sender',
          transportRegistryFactory: network.registry,
        );
        addTearDown(sender.dispose);
        final receiver = await _createController(
          relayClient: relay,
          displayName: 'Receiver',
          transportRegistryFactory: network.registry,
          vaultStore: vault,
        );
        addTearDown(receiver.dispose);
        await sender.updateGlobalConnectivity(_irohOnlyConnectivity);
        await receiver.updateGlobalConnectivity(_irohOnlyConnectivity);
        await _pairControllers(sender, receiver);

        // Hold the authentic response until the malformed one is processed.
        final arrived = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        var asks = 0;
        late String id;
        Object? retryTurn;
        network.holdEnvelope = (envelope) async {
          if (envelope.kind == 'attachment_chunk_request') {
            asks++;
            if (fault == 'overlap' && asks == 2) {
              // The replacement answers while the first response is still
              // awaiting its retry send. Its short block must be handled.
              final peer = BlockSource.peer(sender.identity!.deviceId);
              retryTurn = receiver
                  .blockSourcesForTesting(id)!
                  .requestTurn(0, peer);
              await receiver.receiveBlockForTesting(
                peer.id,
                id,
                0,
                Uint8List(15),
                Uint8List(32),
              );
            }
            return asks > 1;
          }
          return false;
        };
        network.onAttachmentRange = (_, range, dropped) async {
          if (dropped) return;
          expect(range.offset, 0);
          if (!arrived.isCompleted) arrived.complete();
          await release.future;
        };
        final bytes = Uint8List(96 * 1024)
          ..first = 25
          ..last = 79;
        await sender.sendAttachment(
          contact: sender.contacts.single,
          bytes: bytes,
          fileName: 'single-block.bin',
        );
        await _waitForIroh(() => vault._snapshot.transferSessions.isNotEmpty);
        id = vault._snapshot.transferSessions.single.id;
        if (receiver.attachmentAwaitingAcceptance(id)) {
          await receiver.acceptIncomingAttachment(id);
        }
        await arrived.future.timeout(const Duration(seconds: 10));
        final set = receiver.blockSourcesForTesting(id)!;
        final peer = BlockSource.peer(sender.identity!.deviceId);
        final turn = set.requestTurn(0, peer)!;
        const provider = BlockSource.retained('pending in-memory grant');
        // Borrow the live provider lease machinery without opening a store.
        if (hedge) {
          expect(set.add(provider), isTrue);
          set.begin(0, provider, hedge: true);
        }
        final lease = hedge ? set.claimProvider(0, provider)! : null;
        await receiver.receiveBlockForTesting(
          peer.id,
          id,
          0,
          Uint8List(bytes.length + (fault == 'size' ? 15 : 16)),
          Uint8List(32),
        );
        final retry = !hedge && fault == 'tag';
        expect(asks, retry || fault == 'overlap' ? 2 : 1);
        if (fault == 'overlap') {
          expect(retryTurn, isNotNull);
          expect(retryTurn, isNot(same(turn)));
        }
        expect(set.contains(peer), isTrue);
        expect(set.striper.isResting(peer), isTrue);
        expect(set.requestTurn(0, peer), isNot(same(turn)));
        expect(set.hasRequest(0), hedge || retry);
        expect(set.inFlightOn(peer), retry ? 1 : 0);
        if (lease != null) expect(lease.current, isTrue);
        expect(
          receiver.inboundTransferDebugForTesting(id),
          contains('received=0,requested=${hedge || retry ? 1 : 0},'),
        );
        expect(receiver.attachmentAvailableLocally(id), isFalse);
        release.complete();
        await _waitForIroh(() => receiver.attachmentAvailableLocally(id));
        expect(set.hasRequests, isFalse);
        expect(set.deliveredBy(peer), 1);
        expect(set.deliveredBy(provider), 0);
        if (lease != null) expect(lease.current, isFalse);
        final path = await receiver.attachmentCachePathFor(id);
        expect(await File(path!).readAsBytes(), bytes);
      },
    );
  }

  test(
    'M33 replay of a checkpointed block keeps the missing block retry',
    () async {
      final vault = _MemoryVaultStore();
      final (alice, bob, phone, network, _, advance) = await linkedPair(
        aliceVault: vault,
      );
      final holder = BlockSource.peer(phone.identity!.deviceId);
      await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
      await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
      final bytes = Uint8List(4 * 1024 * 1024 + 1)
        ..first = 113
        ..last = 29;
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      IrohAttachmentRangeFrame? first;
      network.onAttachmentRange = (path, range, dropped) async {
        if (dropped || path.$2 != alice.identity!.irohEndpointId) return;
        if (range.offset == 0) {
          first ??= range;
        } else {
          await release.future;
        }
      };
      Timer? retry;
      alice.inboundRetryTimerForTesting = (delay, callback) {
        return retry = Timer(delay, callback);
      };
      await phone.sendAttachment(
        contact: phone.contacts.single,
        bytes: bytes,
        fileName: 'replay.bin',
      );
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          unawaited(phone.pollNow());
          return first != null &&
              vault._snapshot.transferSessions.any(
                (s) =>
                    s.id == first!.attachmentId && s.completedChunks.isNotEmpty,
              );
        },
        reason: 'Missing partial linked checkpoint',
        timeout: const Duration(seconds: 10),
      );
      final frame = first!;
      final id = frame.attachmentId;
      final journal = vault._snapshot.transferSessions.singleWhere(
        (s) => s.id == id,
      );
      expect(journal.completedChunks, [0]);
      expect(journal.bytesTransferred, journal.attachment.chunkSize);
      expect(journal.bytesTransferred, lessThan(bytes.length));
      final sources = alice.blockSourcesForTesting(id)!;
      expect(sources.deliveredBy(holder), 1);
      expect(sources.hasRequest(0), isFalse);
      final missing = sources.requestTurn(1, holder);
      expect(missing, isNotNull);
      final deadline = retry!;
      expect(deadline.isActive, isTrue);
      await alice.receiveBlockForTesting(
        holder.id,
        id,
        0,
        frame.bytes,
        frame.sha256,
      );
      expect(retry, same(deadline), reason: 'A duplicate postponed recovery');
      expect(deadline.isActive, isTrue);
      expect(sources.requestTurn(1, holder), same(missing));
      expect(sources.deliveredBy(holder), 1);
      expect(
        alice.attachmentTransferProgress(id),
        journal.bytesTransferred / bytes.length,
      );
      int received() {
        final rows = (vault._snapshot.syncQuota as List)[3] as List;
        return rows.fold<int>(0, (n, r) => n + (r[3] as int));
      }

      await alice.flushPendingChanges();
      expect(received(), journal.bytesTransferred);
      advance(const Duration(seconds: 45));
      release.complete();
      await _waitForIroh(() => alice.attachmentAvailableLocally(id));
      final path = await alice.attachmentCachePathFor(id);
      expect(await File(path!).readAsBytes(), bytes);
      await alice.flushPendingChanges();
      expect(received(), bytes.length);
    },
  );

  test(
    'a resumed holder request outlives its previous write authorization',
    () async {
      final vault = _MemoryVaultStore();
      final (alice, bob, phone, network, _, advance) = await linkedPair(
        aliceVault: vault,
      );
      final holder = BlockSource.peer(phone.identity!.deviceId);
      final bytes = Uint8List(96 * 1024)
        ..first = 101
        ..last = 7;
      final settled = Completer<String>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      late Object resumed;
      alice.ownBlockWrittenForTesting = (id, index) async {
        alice.ownBlockWrittenForTesting = null;
        try {
          expect(index, 0);
          final sources = alice.blockSourcesForTesting(id)!;
          final first = sources.requestTurn(index, holder)!;
          network.holdEnvelope = (envelope) async {
            if (envelope.kind == 'attachment_chunk_request' &&
                envelope.senderDeviceId == alice.identity!.deviceId &&
                envelope.recipientDeviceId == holder.id) {
              await release.future;
            }
            return false;
          };
          // Restart the same single-block request during the physical write.
          // Its logical commit and quota settlement are still outstanding.
          await alice.pauseAttachment(id);
          expect(sources.hasRequest(index), isFalse);
          await alice.resumeAttachment(id);
          resumed = sources.requestTurn(index, holder)!;
          expect(resumed, isNot(same(first)));
          Timer.run(() => settled.complete(id));
        } catch (error, stack) {
          settled.completeError(error, stack);
        }
      };
      await phone.sendAttachment(
        contact: phone.contacts.single,
        bytes: bytes,
        fileName: 'stale-holder.bin',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        unawaited(phone.pollNow());
        return settled.isCompleted;
      }, reason: 'Missing holder write');
      final id = await settled.future;
      await alice.flushPendingChanges();
      final sources = alice.blockSourcesForTesting(id)!;
      expect(sources.requestTurn(0, holder), same(resumed));
      expect(sources.deliveredBy(holder), 0);
      expect(alice.attachmentAvailableLocally(id), isFalse);
      expect(
        alice.inboundTransferDebugForTesting(id),
        contains('received=0,requested=1,'),
      );
      final snapshot = await vault.load();
      final rows = (snapshot.syncQuota as List)[3] as List;
      expect(rows, everyElement(predicate<List>((r) => r[3] == 0)));
      advance(const Duration(seconds: 45));
      release.complete();
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return alice.attachmentAvailableLocally(id);
      }, reason: 'The current holder request did not complete');
      expect(sources.deliveredBy(holder), 1);
      expect(sources.hasRequests, isFalse);
      final path = await alice.attachmentCachePathFor(id);
      expect(await File(path!).readAsBytes(), bytes);
      await alice.flushPendingChanges();
      final finalRows = ((await vault.load()).syncQuota as List)[3] as List;
      expect(finalRows.fold<int>(0, (n, r) => n + (r[3] as int)), bytes.length);
    },
  );
}
