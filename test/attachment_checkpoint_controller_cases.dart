part of 'messenger_controller_test.dart';

/// Publish the first partial normally. Refuse the next complete journal
/// before it reaches the vault, just as a failed atomic replacement would.
class _FailedAttachmentCheckpoint extends _MemoryVaultStore {
  final first = Completer<TransferSession>();
  final failed = Completer<TransferSession>();

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    final incoming = snapshot.transferSessions
        .where((session) => session.direction == TransferDirection.inbound)
        .firstOrNull;
    if (incoming != null &&
        first.isCompleted &&
        !failed.isCompleted &&
        incoming.completedChunks.length ==
            incoming.attachment.effectiveChunkCount) {
      failed.complete(incoming);
      throw const FileSystemException('Interrupted final attachment journal');
    }
    await super.save(snapshot);
    if (incoming != null &&
        !first.isCompleted &&
        incoming.completedChunks.isNotEmpty &&
        incoming.completedChunks.length <
            incoming.attachment.effectiveChunkCount) {
      first.complete(incoming);
    }
  }
}

void _attachmentCheckpointControllerTests() {
  test(
    'failed final attachment checkpoint rolls back before pause and restart',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final vault = _FailedAttachmentCheckpoint();
      final root = _tempDirRemovedAfterTest('checkpoint-restart-');
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
        transportRegistryFactory: network.registry,
      );
      addTearDown(sender.dispose);
      await sender.updateGlobalConnectivity(_irohOnlyConnectivity);
      Future<MessengerController> open(bool create) => _createController(
        relayClient: relay,
        displayName: 'Receiver',
        transportRegistryFactory: network.registry,
        vaultStore: vault,
        createIdentity: create,
        attachmentRootProvider: () async => root,
      );
      var receiver = await open(true);
      var active = true;
      addTearDown(() {
        if (active) receiver.dispose();
      });
      await receiver.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(sender, receiver);
      final offsets = <int>[];
      var resumed = false;
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      network.onAttachmentRange = (_, range, dropped) async {
        if (dropped) return;
        if (resumed) {
          offsets.add(range.offset);
        } else if (range.offset != 0) {
          await release.future;
        }
      };
      final bytes = Uint8List(1024 * 1024 + 17)
        ..first = 113
        ..last = 29;
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: bytes,
        fileName: 'checkpoint.bin',
      );
      await _waitForIroh(() => vault._snapshot.transferSessions.isNotEmpty);
      final id = vault._snapshot.transferSessions.single.id;
      if (receiver.attachmentAwaitingAcceptance(id)) {
        await receiver.acceptIncomingAttachment(id);
      }
      final confirmed = await vault.first.future.timeout(
        const Duration(seconds: 10),
      );
      expect(confirmed.completedChunks, [0]);
      expect(confirmed.bytesTransferred, confirmed.attachment.chunkSize);
      release.complete();
      final refused = await vault.failed.future.timeout(
        const Duration(seconds: 10),
      );
      expect(refused.bytesTransferred, bytes.length);
      await _waitForIroh(
        () => receiver.recentDebugLog.any(
          (line) => line.contains('Final file checkpoint interrupted'),
        ),
      );
      expect(receiver.attachmentAvailableLocally(id), isFalse);
      await receiver.pauseAttachment(id);
      await receiver.flushPendingChanges();
      final saved = vault._snapshot.transferSessions.single;
      expect(saved.pausedByMe, isTrue);
      expect(saved.completedChunks, confirmed.completedChunks);
      expect(saved.bytesTransferred, confirmed.bytesTransferred);
      receiver.dispose();
      active = false;
      await receiver.flushPendingChanges();
      vault._snapshot = VaultSnapshot.fromJson(
        jsonDecode(jsonEncode(vault._snapshot.toJson())),
      );
      resumed = true;
      receiver = await open(false);
      active = true;
      expect(receiver.attachmentAvailableLocally(id), isFalse);
      expect(
        receiver.attachmentTransferProgress(id),
        closeTo(confirmed.bytesTransferred / bytes.length, 0.00000001),
      );
      await _waitForIroh(() => sender.pauseStateFor(id)?.pausedByPeer == true);
      final blocked = Completer<void>();
      final unblock = Completer<void>();
      addTearDown(() {
        if (!unblock.isCompleted) unblock.complete();
      });
      var prematureRequests = 0;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind == 'attachment_pause_control') {
          if (!blocked.isCompleted) blocked.complete();
          await unblock.future;
        } else if (envelope.kind == 'attachment_chunk_request' &&
            !unblock.isCompleted) {
          prematureRequests++;
        }
        return false;
      };
      final resume = receiver.resumeAttachment(id);
      await blocked.future.timeout(const Duration(seconds: 10));
      expect(prematureRequests, 0);
      expect(sender.pauseStateFor(id)?.pausedByPeer, isTrue);
      unblock.complete();
      await resume;
      await _waitForIroh(
        () => receiver.attachmentAvailableLocally(id),
        timeout: const Duration(seconds: 20),
      );
      expect(offsets, isNotEmpty);
      expect(offsets, isNot(contains(0)));
      final path = await receiver.attachmentCachePathFor(id);
      expect(await File(path!).readAsBytes(), bytes);
      await receiver.flushPendingChanges();
      expect(vault._snapshot.transferSessions, isEmpty);
    },
  );
}
