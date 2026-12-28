part of 'messenger_controller_test.dart';

void _registerLinkReplay(
  Future<void> Function(
    MessengerController,
    MessengerController,
    List<MessengerController>,
  )
  link,
  Future<
    (
      MessengerController,
      MessengerController,
      MessengerController,
      MessengerController,
    )
  >
  Function({VaultStore? phoneVault, Directory? phoneRoot})
  withData,
) {
  Future<Directory> diskRoot() async {
    final root = await Directory.systemTemp.createTemp('link-history-');
    addTearDown(() async {
      for (var attempt = 0; await root.exists(); attempt++) {
        try {
          await root.delete(recursive: true);
        } on FileSystemException {
          if (attempt >= 20) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      expect(await root.exists(), isFalse);
    });
    return root;
  }

  VaultStore open(Directory root) => VaultStore(
    vaultFileProvider: () async => File('${root.path}/data'),
    keyProvider: FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
    ),
  );
  Future<VaultSnapshot> readDisk(Directory root) async {
    final store = open(root);
    try {
      return await store.load();
    } finally {
      await store.closeGroupHistory();
    }
  }

  // The pending page was encrypted before deletion. Relay and direct
  // delivery can race, so hold both and replay each envelope only once.
  for (final scenario in [
    'saved-live',
    'direct-live',
    'saved-off',
    'direct-off',
    'saved-restart',
    'direct-restart',
  ]) {
    test(
      'M33 delayed history after deletion $scenario',
      () async {
        final root = await diskRoot();
        final timeout = MessengerController.historyAskTimeout;
        addTearDown(() {
          MessengerController.historyAskTimeout = timeout;
        });
        MessengerController.historyAskTimeout = const Duration(seconds: 2);
        final network = _InProcessIrohNetwork();
        bool Function(RelayEnvelope)? capture;
        final relay = _FakeRelayClient(
          shouldBlackholeStore: (_, _, _, _, envelope) =>
              capture?.call(envelope) ?? false,
        );
        Future<MessengerController> start(
          String name, {
          bool restart = false,
        }) async {
          final c = await _createController(
            relayClient: relay,
            displayName: name,
            createIdentity: !restart,
            transportRegistryFactory: network.registry,
            vaultStore: name == 'Phone' ? open(root) : null,
            attachmentRootProvider: name == 'Phone'
                ? () async => Directory(p.join(root.path, 'attachments'))
                : null,
          );
          return c;
        }

        final alice = await start('Alice');
        addTearDown(alice.dispose);
        final bob = await start('Bob');
        addTearDown(bob.dispose);
        var phone = await start('Phone');
        var alive = true;
        addTearDown(() async {
          if (alive) {
            try {
              await phone.flushPendingChanges();
            } finally {
              phone.dispose();
            }
          }
        });
        final saved = scenario.startsWith('saved-');
        final phoneId = phone.identity!.deviceId;
        final sourceId = alice.identity!.deviceId;
        final bobId = bob.identity!.deviceId;
        final target = saved ? phoneId : bobId;
        final origin = saved ? sourceId : bobId;
        final sender = saved ? alice : bob;
        if (!saved) {
          await _pairControllers(alice, bob);
          await phone.updateGlobalConnectivity(
            phone.identity!.connectivity.copyWith(
              ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
                SyncCategory.saved,
                SyncAmount.off,
              ),
            ),
          );
        }
        final recipient = saved
            ? alice.savedMessagesContact!
            : bob.contactByDeviceId(sourceId)!;
        for (final body in ['remove', 'keep']) {
          await sender.sendMessage(contact: recipient, body: body);
        }
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.messagesFor(origin).length == 2;
        }, reason: 'source did not receive both rows');
        final removed = alice
            .messagesFor(origin)
            .singleWhere((m) => m.body == 'remove');
        final sibling = alice
            .messagesFor(origin)
            .singleWhere((m) => m.body == 'keep');
        expect(removed.outbound, saved);
        int copies(ChatMessage row) => phone
            .messagesFor(target)
            .where((m) => m.id == row.id && !m.deleted && m.body == row.body)
            .length;
        Future<void> settle(int previous) async {
          await _waitForIroh(
            () {
              unawaited(alice.pollNow());
              unawaited(phone.pollNow());
              final peers = phone.ownSyncStatus().peers;
              return alice.historyPagesServedForTesting(phoneId) > previous &&
                  peers.length == 1 &&
                  peers.single.asked == 0 &&
                  peers.single.deferred == 0;
            },
            reason: 'history request did not complete',
            timeout: const Duration(seconds: 10),
          );
          await phone.flushPendingChanges();
          final pages = alice.historyPagesServedForTesting(phoneId) - previous;
          expect(
            pages,
            inInclusiveRange(1, 2),
            reason: 'single chat must finish before attempts are exhausted',
          );
          expect(copies(sibling), 1);
        }

        Future<void> restart() async {
          await phone.flushPendingChanges();
          phone.dispose();
          alive = false;
          phone = await start('Phone', restart: true);
          alive = true;
          expect(phone.identity!.deviceId, phoneId);
          expect(phone.identity!.accountId, alice.identity!.accountId);
          expect(copies(sibling), 1);
        }

        await link(alice, phone, [bob]);
        await settle(0);
        expect(copies(removed), 1);
        // Use the normal retry interval for the delayed request.
        MessengerController.historyAskTimeout = timeout;
        final previous = alice.historyPagesServedForTesting(phoneId);
        final initialAsks = phone.historyAsksForTesting;
        final held = <RelayEnvelope>[];

        capture = (envelope) {
          if (envelope.senderDeviceId != sourceId ||
              envelope.recipientDeviceId != phoneId ||
              envelope.kind != 'account_sync') {
            return false;
          }
          if (!held.any((e) => e.messageId == envelope.messageId)) {
            held.add(envelope);
          }
          return true;
        };
        network.holdEnvelope = (envelope) async => capture!(envelope);
        phone.askHistoryForTesting(sourceId);
        expect(phone.historyAsksForTesting, initialAsks + 1);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.historyPagesServedForTesting(phoneId) == previous + 1 &&
              alice.historyPageTimersForTesting == 0 &&
              held.isNotEmpty;
        }, reason: 'response did not leave the sender');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final delayed = held.toList();

        expect(phone.ownSyncStatus().peers.single.asked, 1);
        await phone.deleteMessage(
          contact: saved
              ? phone.savedMessagesContact!
              : phone.contactByDeviceId(bobId)!,
          messageId: removed.id,
        );
        await phone.flushPendingChanges();
        expect(copies(removed), 0);
        final disk = await readDisk(root);
        if (scenario.endsWith('-restart')) {
          final journal = disk.historyRecovery.single['active'] as List;
          expect(journal.single['excluded'], [removed.id]);
          expect(jsonEncode(journal), isNot(contains(sibling.id)));
        }
        final rows = disk.conversations
            .where((c) => c.peerDeviceId == target)
            .expand((c) => c.messages);
        expect(rows.where((m) => m.id == removed.id), isEmpty);
        expect(rows.where((m) => m.id == sibling.id), hasLength(1));
        final live = scenario.endsWith('-live');
        final disabled = scenario.endsWith('-off');
        if (!live) {
          await restart();
          expect(phone.historyAsksForTesting, 0);
          // Recovery restores the outstanding slot without sending a new ask.
          expect(phone.ownSyncStatus().peers.single.asked, 1);
        }
        if (disabled) {
          final prefs = phone.identity!.connectivity;
          final category = saved ? SyncCategory.saved : SyncCategory.messages;
          await phone.updateGlobalConnectivity(
            prefs.copyWith(
              ownDeviceSync: prefs.ownDeviceSync.withCategory(
                category,
                SyncAmount.off,
              ),
            ),
          );
          expect(
            phone.identity!.connectivity.ownDeviceSync.allows(category),
            isFalse,
          );
        }
        expect(copies(removed), 0);
        var received = 0;
        phone.afterOwnSyncDecryptionForTesting = (type) async {
          if (type == 'history_page') {
            received++;
          }
        };
        for (final envelope in delayed) {
          relay.deliverDirectly(phoneId, envelope);
        }
        await phone.pollNow();
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return received > 0;
        }, reason: 'held history page was not received');
        await Future<void>.delayed(Duration.zero);
        await phone.flushPendingChanges();
        expect(received, 1);
        expect(phone.historyAsksForTesting, live ? initialAsks + 1 : 0);
        expect(alice.historyPagesServedForTesting(phoneId), previous + 1);
        expect(phone.ownSyncStatus().peers.single.asked, 0);
        final after = copies(removed);
        expect(after, lessThanOrEqualTo(1));
        expect(copies(sibling), 1);
        await restart();
        expect(copies(removed), after);
        expect(phone.historyAsksForTesting, 0);
        expect(after, 0, reason: 'delayed page restored deletion $scenario');
      },
    );
  }

  for (final scenario in [
    'control',
    'peerRemoved',
    'localRemoved',
    'reapproved',
  ]) {
    test(
      'M33 contact state after vault restart $scenario',
      () async {
        final root = await diskRoot();
        final (alice, bob, phone, _) = await withData(
          phoneVault: open(root),
          phoneRoot: Directory(p.join(root.path, 'attachments')),
        );
        var closed = false;
        addTearDown(() {
          if (!closed) {
            phone.dispose();
          }
        });
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        ContactRecord? local() => phone.contactByDeviceId(bobId);
        final original = local()!.pairingRequestId!;
        expect(local()!.canSendOutbound, isTrue);
        expect(alice.contactByDeviceId(bobId)!.canSendOutbound, isTrue);
        if (scenario == 'localRemoved') {
          await phone.removeContact(bobId, notifyPeer: false);
          expect(local(), isNull);
        } else {
          await bob.removeContact(phoneId);
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return local()?.remoteRemovedAt != null;
          });
          expect(local()!.canSendOutbound, isFalse);
          if (scenario == 'reapproved') {
            await _pairControllers(phone, bob);
            expect(local()!.retiredPairingRequestIds, contains(original));
            expect(local()!.pairingRequestId, isNot(original));
            expect(local()!.canSendOutbound, isTrue);
          }
        }
        await phone.flushPendingChanges();
        final before = await readDisk(root);
        final prior = before.contacts
            .where((c) => c.deviceId == bobId)
            .firstOrNull;
        if (scenario == 'localRemoved') {
          expect(prior, isNull);
          expect(before.contactRemovalTombstones.containsKey(bobId), isTrue);
        } else if (scenario == 'reapproved') {
          expect(prior!.retiredPairingRequestIds, contains(original));
        } else {
          expect(prior!.remoteRemovedAt, isNotNull);
        }
        if (scenario != 'control') {
          await link(alice, phone, [bob]);
          expect(phone.identity!.accountId, alice.identity!.accountId);
        }
        await phone.flushPendingChanges();
        final after = local();
        final disk = await readDisk(root);
        expect(disk.identity!.accountId, phone.identity!.accountId);
        final saved = disk.contacts
            .where((c) => c.deviceId == bobId)
            .firstOrNull;
        expect(saved?.canSendOutbound, after?.canSendOutbound);
        phone.dispose();
        closed = true;
        final again = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Phone',
          vaultStore: open(root),
          createIdentity: false,
          attachmentRootProvider: () async => Directory(p.join(root.path, 'attachments')),
        );
        addTearDown(again.dispose);
        expect(again.identity!.deviceId, phoneId);
        final restored = again.contactByDeviceId(bobId);
        expect(restored?.remoteRemovedAt, saved?.remoteRemovedAt);
        expect(restored?.canSendOutbound, saved?.canSendOutbound);
        expect(
          restored?.retiredPairingRequestIds,
          saved?.retiredPairingRequestIds,
        );
        final outbound = restored?.canSendOutbound ?? false;
        final retired =
            restored?.retiredPairingRequestIds.contains(original) ?? false;
        if (scenario == 'reapproved') {
          expect(outbound, isTrue);
          expect(retired, isTrue, reason: 'retired pairing lost during link');
          expect(restored?.pairingRequestId, prior?.pairingRequestId);
        } else {
          expect(outbound, isFalse, reason: 'removal lost during link');
          if (scenario == 'localRemoved') {
            expect(disk.contactRemovalTombstones.containsKey(bobId), isTrue);
          } else {
            expect(restored?.remoteRemovedAt, prior?.remoteRemovedAt);
          }
        }
      },
    );
  }
}
