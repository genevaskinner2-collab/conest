part of 'messenger_controller_test.dart';

class _AlbumVault extends _MemoryVaultStore {
  var requireSavedIndex = false;

  @override
  bool get enableSavedDeletionTrial => requireSavedIndex;
}

class _FileHandoff extends _KeepingAdapter {
  _FileHandoff(this.acceptFirst)
    : super(kind: TransportKind.iroh, path: TransportPathKind.direct);

  final bool acceptFirst;
  final entered = Completer<void>();
  final release = Completer<void>();
  final returned = Completer<void>();
  final sent = <RelayEnvelope>[];

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    final row = RelayEnvelope.fromJson(
      jsonDecode(utf8.decode(envelope.bytes)) as Map<String, dynamic>,
    );
    final hold = row.kind == 'attachment_offer' && !entered.isCompleted;
    try {
      if (hold) {
        entered.complete();
        if (!acceptFirst) await release.future;
      }
      envelope.beforeHandoff?.call();
      sent.add(row);
      if (hold && acceptFirst) await release.future;
      return await super.sendEnvelope(
        peer: peer,
        route: route,
        envelope: envelope,
      );
    } finally {
      if (hold) returned.complete();
    }
  }
}

void _registerConversationCacheControllerTests() {
  for (final change in [
    'unchanged',
    'copy edit',
    'route edit',
    'accepted edit',
    'replacement text',
    'replacement file',
    'cancel',
  ]) {
    test('a live attachment offer follows its own row after $change', () async {
      final transport = _FileHandoff(change == 'accepted edit');
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Sender',
        transportRegistryFactory: (_) async => TransportRegistry([transport]),
      );
      final bob = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Recipient',
      );
      addTearDown(() {
        if (!transport.release.isCompleted) transport.release.complete();
        alice.dispose();
        bob.dispose();
      });
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await alice.addContactFromInvite(
        alias: 'Recipient',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await bob.addContactFromInvite(
        alias: 'Sender',
        payload: (await alice.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await alice.acceptContactPairingForTesting(bob.identity!.deviceId);
      await bob.acceptContactPairingForTesting(alice.identity!.deviceId);
      final peer = alice.contacts.single;
      final cipher = CryptoService(identityProvider: () => bob.identity!);
      const id = 'direct-file-operation';
      StagedAttachment source(int byte) => StagedAttachment(
        id: 'item-$byte',
        fileName: 'item.bin',
        mimeType: 'application/octet-stream',
        bytes: Uint8List.fromList([byte, 2, 3, 4]),
        sizeBytes: 4,
      );
      ChatMessage current() =>
          alice.messagesFor(peer.deviceId).singleWhere((m) => m.id == id);
      Future<void> edit() =>
          alice.editMessage(contact: peer, messageId: id, body: 'corrected');
      Iterable<RelayEnvelope> kind(String name) =>
          transport.sent.where((e) => e.kind == name);
      Future<Map<String, dynamic>> decode(RelayEnvelope row) async =>
          jsonDecode(
                await cipher.decryptMessage(
                  contact: bob.contacts.single,
                  envelope: row,
                ),
              )
              as Map<String, dynamic>;
      final started = ReceivePort();
      addTearDown(started.close);
      final copying = change == 'copy edit';
      final send = alice.sendAttachmentSource(
        contact: peer,
        source: copying ? _HeldDirectSource(started.sendPort) : source(1),
        caption: 'old caption',
        outgoingMessageId: id,
        cleanMetadata: false,
      );
      const limit = Duration(seconds: 10);
      if (copying) {
        final release = await started.first.timeout(limit) as SendPort;
        try {
          await edit();
          expect(current().body, 'corrected');
        } finally {
          release.send(true);
        }
      }
      await transport.entered.future.timeout(limit);
      await send;
      final original = current().attachment!.id;
      if (change == 'route edit' || change == 'accepted edit') {
        await edit();
      } else if (change == 'replacement text') {
        await alice.sendMessage(
          contact: peer,
          body: 'another operation',
          outgoingMessageId: id,
        );
      } else if (change == 'replacement file') {
        await alice.sendAttachmentSource(
          contact: peer,
          source: source(9),
          caption: 'another file',
          outgoingMessageId: id,
          cleanMetadata: false,
        );
        expect(current().attachment!.id, isNot(original));
      } else if (change == 'cancel') {
        await alice.cancelTransfer(original);
      }
      transport.release.complete();
      await transport.returned.future.timeout(limit);
      final offers = kind('attachment_offer');
      if (change == 'replacement text' || change == 'cancel') {
        expect(offers, isEmpty);
        if (change == 'replacement text') {
          expect(current().body, 'another operation');
          expect(current().attachment, isNull);
          final state = current().state;
          alice.retryAttachment(original);
          expect(current().state, state);
        } else {
          expect(current().state, DeliveryState.canceled);
        }
        return;
      }
      await _waitForIroh(() => offers.isNotEmpty);
      expect(offers, hasLength(1));
      final offer = await decode(offers.single);
      expect(offer['parentMessageId'], id);
      expect(offer['descriptor']['id'], current().attachment!.id);
      if (change == 'accepted edit') {
        expect(offer['caption'], 'old caption');
        await _waitForIroh(
          () => kind('message_edit').isNotEmpty,
          reason: 'A late caption must follow an already accepted offer.',
          timeout: const Duration(seconds: 3),
        );
        final revision = await decode(kind('message_edit').first);
        expect(revision['targetMessageId'], id);
        expect(revision['body'], 'corrected');
        // A faster route can deliver this revision before the file itself.
        await bob.processEnvelopesForTesting([
          kind('message_edit').first,
        ], failOnProcessingError: true);
        await bob.processEnvelopesForTesting([
          offers.single,
        ], failOnProcessingError: true);
        final received = bob
            .messagesFor(alice.identity!.deviceId)
            .singleWhere((m) => m.attachment?.id == original);
        expect(received.body, 'corrected');
        expect(received.editedAt, isNotNull);
        return;
      }
      final expected = change == 'unchanged'
          ? 'old caption'
          : change == 'replacement file'
          ? 'another file'
          : 'corrected';
      expect(current().body, expected);
      expect(offer['caption'], expected);
    });
  }

  void restored(String scenario, String action) {
    final remote = action == 'wire';
    final restart = action == 'restart';
    final panel = action.startsWith('panel');
    final outgoing = action.startsWith('outgoing ');
    final legacy = action.endsWith(' legacy');
    final interrupted = action == 'outgoing preparation';
    final migrated = legacy || interrupted;
    test(
      remote
          ? 'a restored file cancellation preserves $scenario ownership'
          : migrated
          ? 'an interrupted file journal $action preserves $scenario ownership'
          : outgoing
          ? 'a restored outgoing transfer ${action.split(' ').last} preserves $scenario ownership'
          : restart || panel
          ? 'a restored partial transfer $action preserves $scenario ownership'
          : 'a restored manual file action $action preserves $scenario ownership',
      () async {
        final vault = _FailingVaultStore();
        final relay = _FakeRelayClient();
        final first = await _createController(
          relayClient: relay,
          displayName: 'Receiver',
          vaultStore: vault,
        );
        final sender = await _createController(
          relayClient: relay,
          displayName: 'Sender',
        );
        addTearDown(sender.dispose);
        await _pairControllers(first, sender);
        await first.saveForUpdate();
        final me = first.identity!.deviceId;
        final peer = sender.identity!;
        final id = peer.deviceId;
        final crypto = CryptoService(identityProvider: () => peer);
        final conversation = crypto.conversationIdFor(me);
        first.dispose();
        final at = DateTime.now().toUtc();
        AttachmentDescriptor file(String key, int byte) => AttachmentDescriptor(
          id: key,
          protocolVersion: legacy ? 1 : 2,
          fileName: '$key.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 3,
          chunkSize: 128 * 1024,
          chunkCount: 1,
          chunkHashes: const [],
          fileHashBase64: base64Encode(List<int>.filled(32, byte)),
          encryptionKeyBase64: base64Encode(List<int>.filled(32, byte + 1)),
          noncePrefixBase64: base64Encode(List<int>.filled(16, byte + 2)),
          createdAt: at,
        );
        final offered = file('incoming-file', 7);
        final other = file('later-file', 17);
        const parent = 'shared-parent';
        const tag = 'incoming-album';
        final captioned = [
          'caption',
          'group twin',
          'duplicate ID',
        ].contains(scenario);
        final sending =
            scenario == 'outgoing twin' ||
            (outgoing && scenario != 'incoming twin');
        final primary = ChatMessage(
          id: parent,
          conversationId: conversation,
          senderDeviceId: scenario == 'wrong author'
              ? 'different-author'
              : sending
              ? me
              : id,
          recipientDeviceId: scenario == 'wrong recipient'
              ? 'another-device'
              : sending
              ? id
              : me,
          body: captioned ? 'the caption' : '',
          outbound: sending,
          state: scenario == 'settled'
              ? DeliveryState.delivered
              : DeliveryState.pending,
          createdAt: at,
          attachment: scenario == 'replacement'
              ? other
              : scenario == 'reused file ID'
              ? file(offered.id, 23)
              : AttachmentDescriptor.fromJson({
                  ...offered.toJson(),
                  if (scenario == 'replaced protocol') 'protocolVersion': 2,
                }),
          albumId: tag,
        );
        final twin = primary.copyWith(body: 'other', attachment: other);
        final root = _tempDirRemovedAfterTest('conest_manual_offer_');
        final foreign = scenario == 'foreign partial';
        final corrupt = scenario == 'wrong length';
        final paused = scenario == 'paused';
        final waiting = scenario == 'failed acceptance';
        final relative = p.join(
          'partial',
          '${attachmentStorageKey(foreign ? other.id : offered.id)}.part',
        );
        final partial = File(p.join(root.path, relative));
        final original = scenario == 'original source';
        final spool = p.join(
          'spool',
          '${attachmentStorageKey(scenario == 'foreign spool' ? other.id : offered.id)}.bin',
        );
        final source = File(
          p.join(root.path, original ? 'selected.bin' : spool),
        );
        var offers = 0;
        if (outgoing) {
          await source.parent.create(recursive: true);
          await source.writeAsBytes([1, 2, 3], flush: true);
          relay.shouldFailStore = (_, _, _, _, envelope) {
            if (envelope.kind != 'attachment_offer') return false;
            offers++;
            return true;
          };
        }
        var requests = 0;
        if (restart || legacy && !outgoing) {
          await partial.parent.create(recursive: true);
          await partial.writeAsBytes(
            foreign || corrupt ? [9, 8, 7, 6] : [1, 2, 3],
            flush: true,
          );
          relay.shouldFailStore = (_, _, _, _, envelope) {
            if (envelope.kind != 'attachment_chunk_request') return false;
            requests++;
            return true;
          };
        }
        vault._snapshot = vault._snapshot.copyWith(
          conversations: [
            if (scenario == 'group twin')
              ConversationRecord(
                id: id,
                peerDeviceId: id,
                kind: ConversationKind.group,
                messages: [twin],
              ),
            ConversationRecord(
              id: conversation,
              peerDeviceId: id,
              kind: ConversationKind.direct,
              messages: [primary, if (scenario.startsWith('duplicate')) twin],
            ),
          ],
          transferSessions: [
            TransferSession(
              id: offered.id,
              attachment: offered,
              peerDeviceIds: [id],
              state: interrupted
                  ? TransferState.preparing
                  : action == 'outgoing panel'
                  ? TransferState.paused
                  : outgoing
                  ? TransferState.queued
                  : waiting
                  ? TransferState.waitingForStorage
                  : paused
                  ? TransferState.paused
                  : restart
                  ? TransferState.transferring
                  : TransferState.pending,
              relativePath: restart || legacy && !outgoing
                  ? relative
                  : outgoing && !original
                  ? spool
                  : '',
              completedChunks: const [],
              createdAt: at,
              updatedAt: at,
              direction: outgoing
                  ? TransferDirection.outbound
                  : TransferDirection.inbound,
              messageId: parent,
              sourceKind: original
                  ? TransferSourceKind.originalPath
                  : outgoing
                  ? TransferSourceKind.privateSpool
                  : TransferSourceKind.partialFile,
              sourcePath: original ? source.path : null,
              recipientBinding: scenario == 'expired recipient'
                  ? 'device:expired'
                  : null,
              chatDeviceId: scenario == 'stale own device' ? id : null,
            ),
          ],
        );
        if (scenario == 'shared journal') {
          final session = vault._snapshot.transferSessions.single;
          vault._snapshot = vault._snapshot.copyWith(
            transferSessions: [session, session.copyWith()],
          );
        }
        var allocations = 0;
        var hold = false;
        const room = StorageCapacity(freeBytes: 800000, totalBytes: 1000000);
        final started = Completer<void>();
        final resume = Completer<StorageCapacity>();
        final receiver = await _createController(
          relayClient: relay,
          displayName: 'Receiver',
          vaultStore: vault,
          createIdentity: false,
          attachmentRootProvider: () async => root,
          storageCapacityProvider: (_) async {
            allocations++;
            if (!hold) return room;
            hold = false;
            started.complete();
            return resume.future;
          },
        );
        addTearDown(receiver.dispose);
        final single = ['caption', 'empty', 'group twin'].contains(scenario);
        if (migrated) {
          await receiver.flushPendingChanges();
          await receiver.saveForUpdate();
          expect(vault._snapshot.transferSessions, isEmpty);
          expect(offers, 0);
          expect(requests, 0);
          final chats = vault._snapshot.conversations;
          final direct = chats.singleWhere(
            (c) => c.kind == ConversationKind.direct && c.peerDeviceId == id,
          );
          if (scenario == 'group twin') {
            final group = chats.singleWhere(
              (c) => c.kind == ConversationKind.group && c.id == id,
            );
            expect(group.messages.single.state, twin.state);
          }
          if (scenario.startsWith('duplicate')) {
            expect(direct.messages.last.state, twin.state);
          }
          final row = direct.messages.first;
          expect(
            row.attachment?.fileHashBase64,
            primary.attachment!.fileHashBase64,
          );
          expect(
            row.state,
            !single
                ? primary.state
                : interrupted
                ? DeliveryState.failed
                : DeliveryState.canceled,
          );
          final stored = outgoing ? source : partial;
          if (single && legacy) {
            expect(await stored.exists(), isFalse);
          } else {
            expect(await stored.readAsBytes(), [1, 2, 3]);
          }
          return;
        }
        if (outgoing) {
          final allowed = single || original;
          final expired = scenario == 'expired recipient';
          if (action == 'outgoing resume') {
            await receiver.retryUnacknowledgedMessagesNow();
            if (allowed) {
              await _waitForIroh(
                () => offers > 0,
                reason: 'The exact outgoing file must be offered again.',
              );
            } else {
              expect(offers, 0);
            }
            expect(receiver.attachmentAvailableLocally(offered.id), allowed);
          } else {
            await receiver.cancelAttachmentById(offered.id);
          }
          await receiver.saveForUpdate();
          final chats = vault._snapshot.conversations;
          final direct = chats.singleWhere(
            (c) => c.kind == ConversationKind.direct && c.peerDeviceId == id,
          );
          if (scenario == 'group twin') {
            final group = chats.singleWhere(
              (c) => c.kind == ConversationKind.group && c.id == id,
            );
            expect(group.messages.single.state, twin.state);
          }
          if (scenario.startsWith('duplicate')) {
            expect(direct.messages.last.state, twin.state);
          }
          final row = direct.messages.first;
          expect(
            row.attachment?.fileHashBase64,
            primary.attachment!.fileHashBase64,
          );
          if (!allowed || action == 'outgoing panel') {
            expect(
              row.state,
              allowed || expired
                  ? DeliveryState.canceled
                  : scenario == 'wrong author'
                  ? DeliveryState.failed
                  : primary.state,
            );
          }
          if (expired || (!original && allowed && action == 'outgoing panel')) {
            expect(await source.exists(), isFalse);
          } else {
            expect(await source.readAsBytes(), [1, 2, 3]);
          }
          if (!allowed) expect(offers, 0);
          return;
        }
        if (restart) {
          expect(
            receiver.attachmentAwaitingAcceptance(offered.id),
            !single && !paused,
          );
          if (single) {
            await _waitForIroh(
              () => requests > 0,
              reason: 'The exact journal must resume.',
            );
          } else {
            await receiver.retryUnacknowledgedMessagesNow();
            await receiver.flushPendingChanges();
            expect(requests, 0);
          }
          if (corrupt) {
            expect(await partial.exists(), isFalse);
          } else {
            expect(
              await partial.readAsBytes(),
              foreign ? [9, 8, 7, 6] : [1, 2, 3],
            );
          }
          if (waiting) {
            final before = allocations;
            await receiver.acceptIncomingAttachment(offered.id);
            expect(receiver.attachmentAwaitingAcceptance(offered.id), isFalse);
            expect(allocations, before);
            expect(await partial.readAsBytes(), [1, 2, 3]);
          }
          await receiver.saveForUpdate();
          final saved = vault._snapshot.transferSessions.singleWhere(
            (s) => s.id == offered.id,
          );
          expect(saved.relativePath, foreign || corrupt ? '' : relative);
          return;
        }
        expect(receiver.attachmentAwaitingAcceptance(offered.id), isTrue);
        if (panel) {
          if (action == 'panel failed save') {
            vault.failNextSave = true;
            await expectLater(
              receiver.cancelTransfer(offered.id),
              throwsA(isA<FileSystemException>()),
            );
            await receiver.flushPendingChanges();
          } else {
            await receiver.cancelTransfer(offered.id);
            await receiver.saveForUpdate();
          }
          final chats = vault._snapshot.conversations;
          final direct = chats.singleWhere(
            (c) => c.kind == ConversationKind.direct && c.peerDeviceId == id,
          );
          if (scenario == 'group twin') {
            final group = chats.singleWhere(
              (c) => c.kind == ConversationKind.group && c.id == id,
            );
            expect(group.messages.single.state, twin.state);
          }
          final duplicate = scenario.startsWith('duplicate');
          if (duplicate) expect(direct.messages.last.state, twin.state);
          expect(
            direct.messages.first.attachment?.fileHashBase64,
            primary.attachment!.fileHashBase64,
          );
          expect(
            direct.messages.first.state,
            single || duplicate ? DeliveryState.canceled : primary.state,
          );
          final retired = vault._snapshot.transferSessions.singleWhere(
            (s) => s.id == offered.id,
          );
          expect(retired.state, TransferState.canceled);
          return;
        }
        if (action == 'retry failed save') {
          final before = allocations;
          vault.failNextSave = true;
          await receiver.acceptIncomingAttachment(offered.id);
          expect(vault.failNextSave, isFalse);
          expect(receiver.attachmentAwaitingAcceptance(offered.id), isTrue);
          expect(receiver.attachmentAcceptanceInProgress(offered.id), isFalse);
          final partial = root
              .listSync(recursive: true)
              .whereType<File>()
              .singleWhere((f) => f.path.endsWith('.part'));
          await partial.writeAsBytes([1, 2, 3], flush: true);
          await receiver.acceptIncomingAttachment(offered.id);
          expect(receiver.attachmentAwaitingAcceptance(offered.id), isFalse);
          expect(allocations - before, 1);
          expect(await partial.readAsBytes(), [1, 2, 3]);
          await receiver.saveForUpdate();
          final resumed = vault._snapshot.transferSessions.singleWhere(
            (s) => s.id == offered.id,
          );
          expect(resumed.relativePath, isNotEmpty);
          expect(resumed.state, isNot(TransferState.waitingForStorage));
          expect(resumed.lastError, isNull);
          return;
        }
        if (action == 'accept') {
          final before = allocations;
          await receiver.acceptIncomingAttachment(offered.id);
          expect(allocations - before, single ? 1 : 0);
          expect(receiver.attachmentAwaitingAcceptance(offered.id), !single);
          expect(receiver.attachmentAcceptanceInProgress(offered.id), isFalse);
          await receiver.saveForUpdate();
          final saved = vault._snapshot.transferSessions.singleWhere(
            (s) => s.id == offered.id,
          );
          expect(saved.relativePath.isNotEmpty, single);
          return;
        }
        if (action.startsWith('interrupt')) {
          hold = true;
          final pending = receiver.acceptIncomingAttachment(offered.id);
          try {
            await started.future.timeout(const Duration(seconds: 5));
            expect(receiver.attachmentAcceptanceInProgress(offered.id), isTrue);
            if (action == 'interrupt by decline') {
              await receiver.rejectIncomingAttachment(offered.id);
            } else {
              await receiver.removeContact(id, notifyPeer: false);
            }
          } finally {
            resume.complete(room);
            await pending;
          }
          expect(receiver.attachmentAcceptanceInProgress(offered.id), isFalse);
          expect(
            root
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => f.path.endsWith('.part')),
            isEmpty,
          );
          await receiver.saveForUpdate();
          expect(
            vault._snapshot.transferSessions.where(
              (s) => s.id == offered.id && s.relativePath.isNotEmpty,
            ),
            isEmpty,
          );
          return;
        }
        if (remote) {
          final cancel = await crypto.encryptPayloadEnvelope(
            kind: 'attachment_cancel',
            messageId: 'cancel-on-restore',
            conversationId: conversation,
            senderDeviceId: id,
            senderAccountId: peer.accountId,
            recipientDeviceId: me,
            contact: sender.contacts.single,
            plaintext: jsonEncode({'attachmentId': offered.id}),
          );
          await receiver.processEnvelopesForTesting([
            cancel,
          ], failOnProcessingError: true);
        } else {
          await receiver.rejectIncomingAttachment(offered.id);
          expect(receiver.attachmentAwaitingAcceptance(offered.id), isFalse);
        }
        await receiver.saveForUpdate();
        expect(
          vault._snapshot.transferSessions.where((s) => s.id == offered.id),
          isEmpty,
        );
        final chats = vault._snapshot.conversations;
        final direct = chats.singleWhere(
          (c) => c.kind == ConversationKind.direct && c.peerDeviceId == id,
        );
        if (scenario == 'group twin') {
          final group = chats.singleWhere(
            (c) => c.kind == ConversationKind.group && c.id == id,
          );
          expect(group.messages.single.attachment?.id, other.id);
        }
        if (scenario.startsWith('duplicate')) {
          expect(
            direct.messages
                .singleWhere((m) => m.body == 'other')
                .attachment
                ?.id,
            other.id,
          );
        }
        if (!remote && single) {
          expect(direct.messages, isEmpty);
        } else if (!remote && scenario.startsWith('duplicate')) {
          expect(direct.messages.single.body, 'other');
        } else if (scenario == 'empty') {
          expect(direct.messages, isEmpty);
        } else if (scenario == 'duplicate empty') {
          expect(direct.messages.single.body, 'other');
        } else if (captioned) {
          final text = direct.messages.singleWhere(
            (m) => m.body == 'the caption',
          );
          expect(text.attachment, isNull);
          expect(text.albumId, isNull);
        } else {
          expect(direct.messages.single.attachment?.id, primary.attachment!.id);
          expect(
            direct.messages.single.attachment?.fileHashBase64,
            primary.attachment!.fileHashBase64,
          );
          expect(direct.messages.single.state, primary.state);
        }
      },
    );
  }

  for (final scenario in [
    'caption',
    'empty',
    'group twin',
    'duplicate ID',
    'duplicate empty',
    'settled',
    'reused file ID',
    'replacement',
    'wrong author',
    'stale own device',
  ]) {
    if (scenario != 'stale own device') restored(scenario, 'wire');
    restored(scenario, 'accept');
    restored(scenario, 'reject');
    restored(scenario, 'panel');
    restored(scenario, 'restart');
  }
  restored('foreign partial', 'restart');
  restored('wrong length', 'restart');
  restored('paused', 'restart');
  restored('failed acceptance', 'restart');
  restored('wrong author', 'panel failed save');
  restored('caption', 'interrupt by decline');
  restored('caption', 'interrupt by contact removal');
  restored('caption', 'retry failed save');
  for (final scenario in [
    'caption',
    'empty',
    'group twin',
    'duplicate ID',
    'duplicate empty',
    'settled',
    'reused file ID',
    'replacement',
    'incoming twin',
    'foreign spool',
    'wrong recipient',
    'wrong author',
    'original source',
    'expired recipient',
  ]) {
    restored(scenario, 'outgoing panel');
    restored(scenario, 'outgoing resume');
  }
  for (final scenario in [
    'caption',
    'group twin',
    'duplicate ID',
    'settled',
    'reused file ID',
    'replacement',
    'wrong recipient',
    'wrong author',
    'shared journal',
    'stale own device',
    'replaced protocol',
  ]) {
    if (scenario != 'replaced protocol') {
      restored(scenario, 'outgoing preparation');
    }
    restored(scenario, 'outgoing legacy');
    restored(scenario, 'incoming legacy');
  }
  restored('incoming twin', 'outgoing preparation');
  restored('incoming twin', 'outgoing legacy');
  restored('outgoing twin', 'incoming legacy');

  test('saved album validates the displayed run before any deletion', () async {
    final vault = _AlbumVault();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      vaultStore: vault,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final saved = alice.savedMessagesContact!;
    const tag = 'saved-files';
    for (var i = 0; i < 3; i++) {
      if (i == 2) await alice.sendMessage(contact: saved, body: 'separate run');
      await alice.sendAttachment(
        contact: saved,
        bytes: Uint8List.fromList([1, 2, i]),
        fileName: 'kept-$i.bin',
        albumId: tag,
      );
    }
    List<ChatMessage> files() => [
      for (final m in alice.messagesFor(saved.deviceId))
        if (m.albumId == tag) m,
    ];
    final before = files();
    expect(before, hasLength(3));
    final selected = AlbumSelection(
      alice,
      chatId: saved.deviceId,
      group: false,
      members: before.take(2).toList(),
    );
    // This memory fixture has no authenticated Saved deletion index.
    vault.requireSavedIndex = true;
    await alice.cancelAlbum(tag, selection: selected);
    expect(files(), before);
    await expectLater(
      alice.deleteAlbum(tag, selection: selected),
      throwsA(isA<SavedRecoveryRequired>()),
    );
    expect(files(), before);
    for (final m in before) {
      expect(alice.attachmentAvailableLocally(m.attachment!.id), isTrue);
    }
    vault.requireSavedIndex = false;
    await alice.deleteAlbum(tag, selection: selected);
    expect(files().map((m) => m.id), [before.last.id]);
    expect(
      alice.attachmentAvailableLocally(before.last.attachment!.id),
      isTrue,
    );
  });

  for (final action in ['delete', 'cancel']) {
    test('album $action cannot use a tag shared by two chats', () async {
      final relay = _FakeRelayClient();
      Future<MessengerController> create(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await create('Alice');
      final bob = await create('Bob');
      final carla = await create('Carla');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carla);
      const album = 'shared-album-tag';
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_offer';
      final first = bob.identity!.deviceId;
      final second = carla.identity!.deviceId;
      for (final contact in alice.contacts) {
        for (var i = 0; i < 2; i++) {
          await alice.sendAttachment(
            contact: contact,
            bytes: Uint8List.fromList([i, 1, 2]),
            fileName: 'file-$i.bin',
            albumId: album,
          );
        }
      }
      List<ChatMessage> members(String chat) =>
          alice.messagesFor(chat).where((m) => m.albumId == album).toList();
      final selected = members(first);
      final untouched = members(second);
      expect(selected, hasLength(2));
      expect(untouched, hasLength(2));
      List<String> live(String chat) => [
        for (final row in members(chat))
          if (row.state.awaitsRecipientAck) row.id,
      ];
      expect(live(first), hasLength(2));
      expect(live(second), hasLength(2));
      // Legacy callers cannot distinguish these two albums.
      if (action == 'delete') {
        await alice.deleteAlbum(album);
      } else {
        await alice.cancelAlbum(album);
      }
      expect(live(first), selected.map((m) => m.id));
      expect(live(second), untouched.map((m) => m.id));

      AlbumSelection scope(
        List<ChatMessage> rows, {
        MessengerController? owner,
      }) => AlbumSelection(
        owner ?? alice,
        chatId: first,
        group: false,
        members: rows,
      );
      Future<void> apply(AlbumSelection selection) => action == 'delete'
          ? alice.deleteAlbum(album, selection: selection)
          : alice.cancelAlbum(album, selection: selection);

      // A stale final member must invalidate the entire request before the
      // first deletion. A selector obtained from a different owner is inert.
      await apply(scope([selected.first, untouched.last]));
      await apply(scope([selected.first, selected.first]));
      await apply(scope(selected, owner: bob));
      expect(live(first), selected.map((m) => m.id));
      expect(live(second), untouched.map((m) => m.id));
      final displayed = List<ChatMessage>.of(selected);
      final selection = scope(displayed);
      displayed.clear();

      // A new run can use the same tag before the menu result arrives.
      final peer = alice.contacts.singleWhere((c) => c.deviceId == first);
      await alice.sendMessage(contact: peer, body: 'separate run');
      await alice.sendAttachment(
        contact: peer,
        bytes: Uint8List.fromList([7, 8, 9]),
        fileName: 'later.bin',
        albumId: album,
      );
      final later = members(first).last.id;
      expect(live(first), hasLength(3));
      await apply(selection);
      expect(live(first), [later]);
      expect(live(second), untouched.map((m) => m.id));
      if (action == 'delete') {
        expect(members(first).map((m) => m.id), [later]);
      }
    });
  }

  for (final change in [
    'delete',
    'contact removal',
    'occupied ID',
    'automatic disabled',
    'smaller file limit',
    'exact file limit',
    'roaming',
    'none',
  ]) {
    test('an attachment storage check revalidates $change', () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      const room = StorageCapacity(freeBytes: 800000, totalBytes: 1000000);
      final started = Completer<void>();
      final resume = Completer<StorageCapacity>();
      var hold = false;
      final root = _tempDirRemovedAfterTest('conest_direct_offer_');
      final receiver = await _createController(
        relayClient: relay,
        vaultStore: vault,
        displayName: 'Receiver',
        attachmentRootProvider: () async => root,
        storageCapacityProvider: (_) async {
          if (!hold) return room;
          hold = false;
          started.complete();
          return resume.future;
        },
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
      const id = 'checking-storage';
      final file = AttachmentDescriptor(
        id: 'temporary-offer',
        fileName: 'test.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 3,
        chunkSize: 128 * 1024,
        chunkCount: 1,
        chunkHashes: const [],
        fileHashBase64: base64Encode(List<int>.filled(32, 7)),
        encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
        noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
        createdAt: DateTime.now().toUtc(),
      );
      if (change == 'occupied ID') {
        await receiver.sendMessage(
          contact: receiver.contacts.single,
          body: 'local text',
          outgoingMessageId: id,
        );
      }
      Future<RelayEnvelope> offer(String request) =>
          crypto.encryptPayloadEnvelope(
            kind: 'attachment_offer',
            messageId: request,
            conversationId: crypto.conversationIdFor(me),
            senderDeviceId: peer.deviceId,
            senderAccountId: peer.accountId,
            recipientDeviceId: me,
            contact: sender.contacts.single,
            plaintext: jsonEncode({
              'descriptor': file.toJson(),
              'parentMessageId': id,
              'caption': 'incoming file',
              'albumId': 'one-album',
            }),
          );
      final envelope = await offer('offer-with-storage-delay');
      hold = true;
      final delivery = receiver.processEnvelopesForTesting([
        envelope,
      ], failOnProcessingError: true);
      try {
        await started.future.timeout(const Duration(seconds: 3));
        final incoming = receiver.messageForAttachment(file.id)!;
        expect(incoming.body, 'incoming file');
        expect(incoming.albumId, 'one-album');
        if (change == 'occupied ID') {
          expect(incoming.id, isNot(id));
          expect(
            receiver
                .messagesFor(peer.deviceId)
                .singleWhere((m) => m.id == id)
                .body,
            'local text',
          );
        } else {
          expect(incoming.id, id);
        }
        if (change == 'delete') {
          await receiver.deleteMessage(
            contact: receiver.contacts.single,
            messageId: id,
          );
        } else if (change == 'contact removal') {
          await receiver.removeContact(peer.deviceId, notifyPeer: false);
        } else if (change == 'automatic disabled') {
          await receiver.updateAutomaticDownloads(
            AutomaticDownloads.desktop.withEnabled(false),
          );
        } else if (change == 'smaller file limit' ||
            change == 'exact file limit') {
          await receiver.updateAutomaticDownloads(
            AutomaticDownloads.desktop.withLimit(
              DownloadCategory.file,
              change == 'smaller file limit' ? 2 : 3,
              group: false,
            ),
          );
        } else if (change == 'roaming') {
          receiver.onConnectivityChanged(interfaceLabel: 'roaming');
        }
      } finally {
        if (!resume.isCompleted) resume.complete(room);
        await delivery;
      }
      if (change == 'delete') {
        // A newly encrypted retry carries a fresh envelope ID and the
        // same file parent. It must not recreate the deleted message.
        await receiver.processEnvelopesForTesting([
          await offer('retry-after-deletion'),
        ], failOnProcessingError: true);
        expect(receiver.messageForAttachment(file.id), isNull);
      }
      await receiver.saveForUpdate();
      final active =
          change == 'none' ||
          change == 'occupied ID' ||
          change == 'exact file limit';
      final manual =
          change == 'automatic disabled' ||
          change == 'smaller file limit' ||
          change == 'roaming';
      expect(
        vault._snapshot.transferSessions.any((s) => s.id == file.id),
        active || manual,
      );
      expect(
        receiver.transferSnapshots.any((s) => s.id == file.id),
        active || manual,
      );
      Iterable<File> partials() => root
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.part'));
      expect(partials(), hasLength(active ? 1 : 0));
      if (manual) {
        final saved = vault._snapshot.transferSessions.singleWhere(
          (s) => s.id == file.id,
        );
        expect(saved.state, TransferState.pending);
        expect(saved.relativePath, isEmpty);
        expect(saved.automaticAdmission, isFalse);
        expect(receiver.attachmentAwaitingAcceptance(file.id), isTrue);
        await receiver.acceptIncomingAttachment(file.id);
        expect(receiver.attachmentAwaitingAcceptance(file.id), isFalse);
        expect(partials(), hasLength(1));
      }
    });
  }

  Future<({Directory root, _MemoryVaultStore vault, _FakeRelayClient relay})>
  seed(
    Map<String, String> hashes, {
    Map<String, String> prior = const {},
  }) async {
    final root = _tempDirRemovedAfterTest('conest_cache_aliases_');
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      attachmentRootProvider: () async => root,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final now = DateTime.now().toUtc();
    final messages = [
      for (final entry in hashes.entries)
        ChatMessage(
          id: 'm-${entry.key}',
          conversationId: 'peer',
          senderDeviceId: 'peer',
          recipientDeviceId: vault._snapshot.identity!.deviceId,
          body: '',
          state: DeliveryState.delivered,
          outbound: false,
          createdAt: now,
          attachment: AttachmentDescriptor(
            id: entry.key,
            fileName: '${entry.key}.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 100,
            chunkSize: 64,
            chunkHashes: const [],
            encryptionKeyBase64: '',
            fileHashBase64: entry.value,
            createdAt: now,
          ),
        ),
    ];
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        ConversationRecord(
          id: 'peer',
          peerDeviceId: 'peer',
          kind: ConversationKind.direct,
          messages: messages,
        ),
      ],
      attachmentCacheReferences: [
        for (final entry in hashes.entries)
          AttachmentCacheReference(
            attachmentId: entry.key,
            fileHashBase64: prior[entry.key] ?? entry.value,
            lastAccessedAt: now,
          ),
      ],
    );
    return (root: root, vault: vault, relay: relay);
  }

  File cache(Directory root, String key) =>
      File(p.join(root.path, 'cache', attachmentStorageKey(key)));

  // The ten percent reserve is exactly one copy. Each startup may delete
  // one file under pressure and must stop as soon as the reserve is met.
  Future<MessengerController> restore(
    ({Directory root, _MemoryVaultStore vault, _FakeRelayClient relay}) source,
  ) => _createController(
    relayClient: source.relay,
    displayName: 'Owner',
    vaultStore: source.vault,
    createIdentity: false,
    attachmentRootProvider: () async => source.root,
    storageCapacityProvider: (_) async =>
        const StorageCapacity(freeBytes: 0, totalBytes: 1000),
  );

  test(
    'startup retires availability only after the last verified copy',
    () async {
      final source = await seed({'photo': 'shared'});
      final legacy = cache(source.root, 'photo');
      final managed = cache(source.root, 'sha256:shared');
      await legacy.writeAsBytes(Uint8List(100));
      await managed.writeAsBytes(Uint8List(100));
      final first = await restore(source);
      try {
        expect(await legacy.exists(), isNot(await managed.exists()));
        expect(first.attachmentAvailableLocally('photo'), isTrue);
        await first.flushPendingChanges();
      } finally {
        first.dispose();
      }

      final second = await restore(source);
      addTearDown(second.dispose);
      expect(await legacy.exists(), isFalse);
      expect(await managed.exists(), isFalse);
      expect(second.attachmentAvailableLocally('photo'), isFalse);
    },
  );

  test(
    'a stale cache reference cannot evict current or prior shared content',
    () async {
      final source = await seed(
        {'changed': 'replacement', 'current': 'replacement', 'previous': 'old'},
        prior: {'changed': 'old'},
      );
      final files = [
        for (final key in ['changed', 'sha256:replacement', 'sha256:old'])
          cache(source.root, key),
      ];
      for (final file in files) {
        await file.writeAsBytes(Uint8List(100));
      }
      final owner = await restore(source);
      addTearDown(owner.dispose);
      for (final file in files) {
        expect(await file.exists(), isTrue);
      }
      for (final id in ['changed', 'current', 'previous']) {
        expect(owner.attachmentAvailableLocally(id), isTrue);
      }
    },
  );
}
