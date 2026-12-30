part of 'messenger_controller_test.dart';

void registerMessengerControllerShard05() {
  _registerContactScaling();
  _registerCourierFolders();
  _registerLargeHistoryBenchmark();
  test('the same receipt id waits independently in a group and direct chat', () async {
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
    final group = await alice.createGroup(title: 'Scope', members: alice.contacts);
    await bob.pollNow();
    await alice.pollNow();
    final sender = bob.identity!.deviceId;
    final direct = CryptoService(identityProvider: () => alice.identity!)
        .conversationIdFor(sender);
    const id = 'receipt|same|id';
    void queue(String chat, {bool send = false}) {
      alice.queueReceiptForTesting(
        contactDeviceId: sender,
        messageId: id,
        conversationId: chat,
        send: send,
      );
    }
    List<String> waiting() => [
      for (final row in alice.pendingAckDeliveries)
        if (row.acknowledgedMessageId == id) row.conversationId,
    ];
    queue(direct);
    queue(group.groupId);
    queue(direct);
    expect(waiting(), unorderedEquals([direct, group.groupId]));
    queue(group.groupId, send: true);
    queue(direct, send: true);
    await alice.settleReceiptsForTesting();
    expect(waiting(), isEmpty);
    final answered = {
      for (final row in relay.storedEnvelopes)
        if (row.acknowledgedMessageId == id) row.conversationId,
    };
    expect(answered, {direct, group.groupId});
  });
  test(
    'live group copies lost to removal never publish or replay a receipt',
    () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Live',
        members: alice.contacts,
      );
      await bob.pollNow();
      final sender = bob.identity!;
      final recipient = alice.identity!;
      final crypto = CryptoService(identityProvider: () => sender);
      Future<RelayEnvelope> copy(String id) => crypto.encryptGroupMessage(
        group: group,
        contact: bob.contacts.single,
        message: ChatMessage(
          id: id,
          conversationId: group.groupId,
          senderDeviceId: sender.deviceId,
          recipientDeviceId: recipient.deviceId,
          body: id,
          outbound: true,
          state: DeliveryState.pending,
          createdAt: DateTime.now().toUtc(),
        ),
      );

      final accepted = await copy('accepted-before-removal');
      final refused = await copy('removed-before-publication');
      await alice.processEnvelopesForTesting([
        accepted,
      ], failOnProcessingError: true);
      expect(
        alice.messagesForGroup(group.groupId).map((m) => m.id),
        contains(accepted.messageId),
      );
      final receipts = alice.messageReceiptsSent;
      var interrupted = false;
      alice.beforeGroupPublicationForTesting = () async {
        alice.beforeGroupPublicationForTesting = null;
        await alice.removeGroupMember(
          groupId: group.groupId,
          memberDeviceId: sender.deviceId,
        );
        interrupted = true;
      };
      await alice.processEnvelopesForTesting([
        refused,
      ], failOnProcessingError: true);
      expect(interrupted, isTrue);
      await alice.processEnvelopesForTesting([
        refused,
      ], failOnProcessingError: true);
      await alice.saveForUpdate();
      expect(
        alice.messagesForGroup(group.groupId).map((m) => m.id),
        isNot(contains(refused.messageId)),
      );
      expect(alice.messageReceiptsSent, receipts);
      expect(vault._snapshot.seenEnvelopeIds, contains(refused.messageId));
      expect(vault._snapshot.seenMessageDigests, contains(accepted.messageId));
      expect(
        vault._snapshot.seenMessageDigests,
        isNot(contains(refused.messageId)),
      );
    },
  );

  test('signed removal retries never disclose a later roster', () async {
    final vault = _MemoryVaultStore();
    final recipient = _MemoryVaultStore();
    final sent = <RelayEnvelope>[];
    final persisted = <bool>[];
    String? former;
    final relay = _FakeRelayClient(
      shouldBlackholeStore: (_, _, _, device, envelope) {
        if (envelope.kind != 'group_membership' || device != former) {
          return false;
        }
        sent.add(envelope);
        persisted.add(
          vault._snapshot.pendingGroupMembershipDeliveries.any(
            (entry) =>
                entry.originalMessageId == envelope.messageId &&
                entry.targetDeviceId == device,
          ),
        );
        return true;
      },
    );
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      vaultStore: recipient,
    );
    final carol = await _createController(
      relayClient: relay,
      displayName: 'Carol',
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    await _pairControllers(alice, bob);
    await _pairControllers(alice, carol);
    final target = bob.identity!.deviceId;
    final later = carol.identity!.deviceId;
    final group = await alice.createGroup(
      title: 'Sealed departure',
      members: [alice.contacts.firstWhere((peer) => peer.deviceId == target)],
    );
    await bob.pollNow();
    await alice.pollNow();
    expect(bob.groups.single.groupId, group.groupId);
    former = target;
    await alice.removeGroupMember(
      groupId: group.groupId,
      memberDeviceId: target,
    );
    PendingGroupMembershipDelivery removal() =>
        vault._snapshot.pendingGroupMembershipDeliveries.singleWhere(
          (entry) =>
              entry.targetDeviceId == target && entry.groupId == group.groupId,
        );
    final old = PendingGroupMembershipDelivery.fromJson(removal().toJson());
    expect(old.signedMembershipId, isNotNull);
    expect(sent, isNotEmpty);
    await alice.addGroupMembers(
      groupId: group.groupId,
      members: [alice.contacts.firstWhere((peer) => peer.deviceId == later)],
    );
    expect(
      alice.groups.single.membershipVersion,
      greaterThan(old.membershipVersion),
    );
    final prior = sent.length;
    await alice.retryUnacknowledgedMessagesNow();
    expect(sent.length, greaterThan(prior));
    expect(persisted, everyElement(isTrue));
    expect(removal().originalMessageId, sent.last.messageId);
    expect(removal().signedMembershipId, old.signedMembershipId);
    expect(removal().membershipVersion, old.membershipVersion);
    await bob.processEnvelopesForTesting([
      sent.last,
    ], failOnProcessingError: true);
    await bob.saveForUpdate();
    final snapshot = recipient._snapshot.groups.singleWhere(
      (g) => g.groupId == group.groupId,
    );
    expect(snapshot.membershipVersion, old.membershipVersion);
    expect(snapshot.removedDeviceIds, contains(target));
    expect(snapshot.memberProfileFor(later), isNull);
    expect(snapshot.memberDeviceIds, isNot(contains(later)));
  });

  test(
    'direct deletion wins a publication race without suppressing another peer after restart',
    () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      final carol = await _createController(
        relayClient: relay,
        displayName: 'Carol',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final target = alice.identity!.deviceId;
      const shared = 'direct-reused-id';
      Future<RelayEnvelope> send(
        MessengerController from, {
        bool deletion = false,
      }) {
        final owner = from.identity!;
        final crypto = CryptoService(identityProvider: () => owner);
        return crypto.encryptPayloadEnvelope(
          kind: deletion ? 'message_delete' : 'direct_message',
          messageId: deletion ? 'erase-reused-id' : shared,
          conversationId: crypto.conversationIdFor(target),
          senderDeviceId: owner.deviceId,
          senderAccountId: owner.accountId,
          recipientDeviceId: target,
          contact: from.contacts.single,
          plaintext: deletion
              ? jsonEncode({'targetMessageId': shared})
              : owner.displayName,
        );
      }

      final original = await send(bob);
      final deletion = await send(bob, deletion: true);
      var interrupted = false;
      alice.beforeDirectPublicationForTesting = () async {
        alice.beforeDirectPublicationForTesting = null;
        await alice.processEnvelopesForTesting([
          deletion,
        ], failOnProcessingError: true);
        interrupted = true;
      };
      await alice.processEnvelopesForTesting([
        original,
      ], failOnProcessingError: true);
      expect(interrupted, isTrue);
      expect(alice.messagesFor(bob.identity!.deviceId), isEmpty);
      await alice.saveForUpdate();
      final encoded = vault._snapshot.toJson();
      expect(encoded['directDeletionKeysV1'], hasLength(1));
      expect(
        jsonEncode(encoded['directDeletionKeysV1']),
        isNot(contains(shared)),
      );
      final saved = VaultSnapshot.fromJson(
        jsonDecode(jsonEncode(encoded)) as Map<String, dynamic>,
      );
      expect(saved.copyWith(clearIdentity: true).directDeletionKeys, isEmpty);
      await vault.save(saved.copyWith(seenEnvelopeIds: const ['unrelated']));
      await alice.initialize(requireUnlock: true);
      await alice.processEnvelopesForTesting([
        original,
        await send(carol),
      ], failOnProcessingError: true);
      expect(alice.messagesFor(bob.identity!.deviceId), isEmpty);
      expect(alice.messagesFor(carol.identity!.deviceId).single.body, 'Carol');
    },
  );

  group('Read marks', () {
    test('a direct read requires a visible current row in that exact chat', () async {
      final vault = _MemoryVaultStore();
      final recorder = _RecordingPlatformBridge();
      final now = DateTime.utc(2026, 1, 2);
      final owner = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        vaultStore: vault,
        platformBridge: recorder,
        nowProvider: () => now,
      );
      addTearDown(owner.dispose);
      await owner.flushPendingChanges();
      ChatMessage row(String chat, String id, int minute) => ChatMessage(
        id: id,
        conversationId: chat,
        senderDeviceId: 'peer',
        recipientDeviceId: owner.identity!.deviceId,
        body: 'visible',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: now.subtract(Duration(minutes: minute)),
      );
      final other = row('peer', 'a', 2);
      final first = row('direct', 'a', 2);
      final next = row('direct', 'b', 1);
      await vault.save(vault._snapshot.copyWith(conversations: [
        ConversationRecord(
          id: 'peer', peerDeviceId: 'peer', kind: ConversationKind.group,
          messages: [other],
        ),
        ConversationRecord(
          id: 'direct', peerDeviceId: 'peer', kind: ConversationKind.direct,
          messages: [first, next],
        ),
      ]));
      await owner.initialize();
      recorder.dismissed.clear();
      for (final stale in [
        other, first.copyWith(body: 'old revision'), row('direct', 'gone', 0),
      ]) {
        await owner.markConversationReadThroughMessage('peer', stale);
      }
      expect(owner.unreadCountFor('peer'), 2);
      expect(owner.unreadGroupCountFor('peer'), 1);
      expect(recorder.dismissed, isEmpty);
      await owner.markConversationReadThroughMessage('peer', first);
      expect(owner.unreadCountFor('peer'), 1);
      expect(owner.unreadGroupCountFor('peer'), 1);
      expect(recorder.dismissed, isEmpty);
      await owner.markConversationRead('peer');
      expect(owner.unreadCountFor('peer'), 0);
      expect(owner.unreadGroupCountFor('peer'), 1);
      expect(recorder.dismissed, hasLength(1));
    });

    test(
      'a contact whose clock was ahead cannot hide new messages as read',
      () async {
        final relayClient = _FakeRelayClient();
        var bobSkew = const Duration(hours: 2);
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          nowProvider: () => DateTime.now().add(bobSkew),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final bobId = bob.identity!.deviceId;

        await bob.sendMessage(contact: bob.contacts.single, body: 'one');
        await alice.pollNow();
        await alice.markConversationReadThroughMessage(
          bobId,
          alice.messagesFor(bobId).single,
        );
        expect(alice.unreadCountFor(bobId), 0);

        // Bob sets his clock right, then writes again.
        bobSkew = Duration.zero;
        await bob.sendMessage(contact: bob.contacts.single, body: 'two');
        await alice.pollNow();
        final two = alice.messagesFor(bobId).firstWhere((m) => m.body == 'two');
        expect(alice.isUnreadMessage(bobId, two), isTrue);
        expect(alice.unreadCountFor(bobId), 1);

        await alice.markConversationReadThroughMessage(bobId, two);
        await bob.pollNow();
        final sent = bob
            .messagesFor(alice.identity!.deviceId)
            .firstWhere((m) => m.body == 'two');
        expect(sent.state, DeliveryState.read);
      },
    );

    test('a read mark left in the future is brought back at start', () async {
      final relayClient = _FakeRelayClient();
      final aliceVault = _MemoryVaultStore();
      var aliceSkew = const Duration(hours: 2);
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        vaultStore: aliceVault,
        nowProvider: () => DateTime.now().add(aliceSkew),
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      await bob.sendMessage(contact: bob.contacts.single, body: 'one');
      await alice.pollNow();
      await alice.markConversationReadThroughMessage(
        bobId,
        alice.messagesFor(bobId).single,
      );
      await alice.flushPendingChanges();
      alice.dispose();

      aliceSkew = Duration.zero;
      final restarted = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        vaultStore: aliceVault,
        createIdentity: false,
      );
      addTearDown(restarted.dispose);
      await bob.sendMessage(contact: bob.contacts.single, body: 'two');
      await restarted.pollNow();
      expect(restarted.unreadCountFor(bobId), 1);
    });

    test('a failed save still sends the read receipt', () async {
      final relayClient = _FakeRelayClient();
      final aliceVault = _FailingVaultStore();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        vaultStore: aliceVault,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      await bob.sendMessage(contact: bob.contacts.single, body: 'read me');
      await alice.pollNow();
      await bob.pollNow();

      aliceVault.failNextSave = true;
      await alice.markConversationReadThroughMessage(
        bobId,
        alice.messagesFor(bobId).single,
      );
      await bob.pollNow();
      expect(
        bob.messagesFor(alice.identity!.deviceId).single.state,
        DeliveryState.read,
      );
    });

    test('reading a group sends each sender a receipt', () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      final carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final group = await alice.createGroup(
        title: 'Receipts for all',
        members: alice.contacts,
      );
      await bob.pollNow();
      await carol.pollNow();

      await bob.sendGroupMessage(groupId: group.groupId, body: 'from bob');
      await carol.sendGroupMessage(groupId: group.groupId, body: 'from carol');
      await alice.pollNow();
      final inbound = alice.messagesForGroup(group.groupId);
      expect(inbound, hasLength(2));
      final enabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = enabled);
      int publications() =>
          ActivityCounters.instance.snapshot().rebuilds['readReceiptBatch'] ?? 0;
      final before = publications();
      final sentBefore = alice.readReceiptsSent;
      await alice.markGroupReadThroughMessage(group.groupId, inbound.last);
      expect(alice.unreadGroupCountFor(group.groupId), 0);
      expect(publications() - before, 1);
      expect(alice.readReceiptsSent - sentBefore, 2);
      await alice.markGroupReadThroughMessage(group.groupId, inbound.last);
      expect(publications() - before, 1);
      expect(alice.readReceiptsSent - sentBefore, 2);

      await bob.pollNow();
      await carol.pollNow();
      final aliceId = alice.identity!.deviceId;
      for (final (device, body) in [(bob, 'from bob'), (carol, 'from carol')]) {
        final sent = device
            .messagesForGroup(group.groupId)
            .firstWhere((m) => m.body == body);
        expect(sent.recipientStates[aliceId], DeliveryState.read, reason: body);
      }
    });

    test('a delayed text receipt cannot confirm an unaccepted file', () async {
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
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      final peer = bob.identity!.deviceId;
      final sender = alice.identity!.deviceId;
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: bytes,
        fileName: 'manual.bin',
      );
      await bob.pollNow();
      final offer = bob.messagesFor(sender).singleWhere((m) => m.hasAttachment);
      final fileId = offer.attachment!.id;
      ChatMessage sent() =>
          alice.messagesFor(peer).singleWhere((m) => m.id == offer.id);
      expect(bob.attachmentAwaitingAcceptance(fileId), isTrue);
      expect(sent().state.awaitsRecipientAck, isTrue);

      await alice.retryUnacknowledgedMessagesNow();
      expect(
        relay.storedEnvelopes.where(
          (e) => e.messageId == offer.id && e.kind == 'direct_message',
        ),
        isEmpty,
        reason: 'Retrying the offer as text would confirm an empty message.',
      );

      // Older senders could have an ordinary receipt in flight for this id.
      bob.queueReceiptForTesting(
        contactDeviceId: sender,
        messageId: offer.id,
        conversationId: offer.conversationId,
      );
      await bob.settleReceiptsForTesting();
      await alice.pollNow();
      expect(sent().state.awaitsRecipientAck, isTrue);
      expect(bob.attachmentAvailableLocally(fileId), isFalse);

      await bob.acceptIncomingAttachment(fileId);
      for (var i = 0; i < 8 && sent().state.awaitsRecipientAck; i++) {
        await alice.pollNow();
        await bob.pollNow();
      }
      expect(bob.attachmentBytesFor(fileId), bytes);
      expect(sent().state, DeliveryState.delivered);
    });

    test('a file that was read shows as read to its sender', () async {
      final relayClient = _FakeRelayClient();
      final root = Directory.systemTemp.createTempSync('conest_read_file_');
      addTearDown(() => root.deleteSync(recursive: true));
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async =>
            Directory('${root.path}/a')..createSync(recursive: true),
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: () async =>
            Directory('${root.path}/b')..createSync(recursive: true),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final aliceId = alice.identity!.deviceId;
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List.fromList(List<int>.generate(5000, (i) => i % 251)),
        fileName: 'notes.pdf',
        mimeType: 'application/pdf',
      );
      await bob.pollNow();
      final received = bob
          .messagesFor(aliceId)
          .singleWhere((m) => m.hasAttachment);
      final sent = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment);
      expect(received.id, sent.id);

      // Reading the offer alone cannot confirm the bytes. Wait for the
      // recipient to verify the file and the sender to get that completion.
      final fileId = received.attachment!.id;
      if (bob.attachmentAwaitingAcceptance(fileId)) {
        await bob.acceptIncomingAttachment(fileId);
      }
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        return bob.attachmentAvailableLocally(fileId) &&
            alice.messageForAttachment(fileId)?.state == DeliveryState.delivered;
      }, reason: 'file completion did not arrive before the read');

      await bob.markConversationReadThroughMessage(aliceId, received);
      await bob.settleReceiptsForTesting();
      await alice.pollNow();
      expect(
        alice
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment)
            .state,
        DeliveryState.read,
      );
    });

    test(
      'a member who read a group message has read the ones before it',
      () async {
        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final group = await alice.createGroup(
          title: 'Read through',
          members: alice.contacts,
        );
        await bob.pollNow();
        await alice.sendGroupMessage(groupId: group.groupId, body: 'first');
        await alice.sendGroupMessage(groupId: group.groupId, body: 'second');
        await bob.pollNow();
        await alice.pollNow();

        // Bob's read names only the newest message.
        final second = bob
            .messagesForGroup(group.groupId)
            .firstWhere((m) => m.body == 'second');
        await bob.markGroupReadThroughMessage(group.groupId, second);
        await alice.pollNow();
        final bobId = bob.identity!.deviceId;
        for (final message in alice.messagesForGroup(group.groupId)) {
          expect(
            message.recipientStates[bobId],
            DeliveryState.read,
            reason: message.body,
          );
        }
      },
    );

    test('a read receipt for a later message does not mark earlier ones that '
        'never arrived as read, and they still arrive', () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      final aliceId = alice.identity!.deviceId;
      await alice.sendMessage(contact: alice.contacts.single, body: 'one');
      await alice.sendMessage(contact: alice.contacts.single, body: 'two');
      // The relay lost them (stored, never fetched).
      for (final queue in relayClient._queues.values) {
        queue.removeWhere((e) => e.kind == 'direct_message');
      }
      await alice.sendMessage(contact: alice.contacts.single, body: 'three');
      await bob.pollNow();
      await bob.markConversationReadThroughMessage(
        aliceId,
        bob.messagesFor(aliceId).singleWhere((m) => m.body == 'three'),
      );
      await alice.pollNow();
      DeliveryState stateOf(String body) => alice
          .messagesFor(bobId)
          .singleWhere((m) => m.outbound && m.body == body)
          .state;
      expect(stateOf('three'), DeliveryState.read);
      expect(stateOf('one').awaitsRecipientAck, isTrue);
      expect(stateOf('two').awaitsRecipientAck, isTrue);
      // They keep being retried and arrive.
      await alice.retryUnacknowledgedMessagesNow();
      await bob.pollNow();
      await alice.pollNow();
      expect(
        bob.messagesFor(aliceId).where((m) => !m.outbound).map((m) => m.body),
        containsAll(['one', 'two', 'three']),
      );
      // They arrived after the third was read: delivered, not read.
      expect(stateOf('one'), DeliveryState.delivered);
      expect(stateOf('two'), DeliveryState.delivered);
    });

    test('a read receipt that overtakes earlier delivery receipts still '
        'ends as read', () async {
      var hold = false;
      final held = <RelayEnvelope>[];
      final relayClient = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) {
          if (hold && envelope.kind == 'ack') {
            held.add(envelope);
            return true;
          }
          return false;
        },
      );
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      hold = true;
      for (final body in ['one', 'two', 'three']) {
        await alice.sendMessage(contact: alice.contacts.single, body: body);
      }
      await bob.pollNow();
      await bob.markConversationReadThroughMessage(
        aliceId,
        bob.messagesFor(aliceId).singleWhere((m) => m.body == 'three'),
      );
      // Marking read queues the receipt. Hold the route until the worker
      // has actually handed it to the relay.
      await bob.settleReceiptsForTesting();
      hold = false;
      expect(held.length, greaterThanOrEqualTo(4));
      // The read receipt (made last) gets there first.
      await alice.processEnvelopesForTesting([
        held.last,
        ...held.take(held.length - 1),
      ], route: MessageRoute.conestRelay);
      for (final message in alice.messagesFor(bobId).where((m) => m.outbound)) {
        expect(message.state, DeliveryState.read, reason: message.body);
      }
    });

    test('in a group, a read receipt that overtakes earlier delivery '
        'receipts still ends as read', () async {
      var hold = false;
      final held = <RelayEnvelope>[];
      final relayClient = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) {
          if (hold && envelope.kind == 'ack') {
            held.add(envelope);
            return true;
          }
          return false;
        },
      );
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Overtaken',
        members: alice.contacts,
      );
      await bob.pollNow();
      final bobId = bob.identity!.deviceId;
      hold = true;
      for (final body in ['one', 'two', 'three']) {
        await alice.sendGroupMessage(groupId: group.groupId, body: body);
      }
      await bob.pollNow();
      await bob.markGroupReadThroughMessage(
        group.groupId,
        bob
            .messagesForGroup(group.groupId)
            .singleWhere((m) => m.body == 'three'),
      );
      // Receipts leave through a queue: let the read receipt join them.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      hold = false;
      // Delivery receipts may travel batched (batchedAcksV1): at least one
      // of them, then the read receipt, which goes last.
      expect(held.length, greaterThanOrEqualTo(2));
      await alice.processEnvelopesForTesting([
        held.last,
        ...held.take(held.length - 1),
      ], route: MessageRoute.conestRelay);
      for (final message
          in alice.messagesForGroup(group.groupId).where((m) => m.outbound)) {
        expect(
          message.recipientStates[bobId],
          DeliveryState.read,
          reason: message.body,
        );
      }
    });

    for (final inGroup in [false, true]) {
      test(
        '${inGroup ? 'in a group, a' : 'A'} delivery receipt made after the '
        'read receipt, for a message that arrived before it, ends as read',
        () async {
          var hold = false;
          final held = <RelayEnvelope>[];
          final relayClient = _FakeRelayClient(
            shouldBlackholeStore: (_, _, _, _, envelope) {
              if (hold && envelope.kind == 'ack') {
                held.add(envelope);
                return true;
              }
              return false;
            },
          );
          final alice = await _createController(
            relayClient: relayClient,
            displayName: 'Alice',
          );
          final bob = await _createController(
            relayClient: relayClient,
            displayName: 'Bob',
          );
          addTearDown(alice.dispose);
          addTearDown(bob.dispose);
          await _pairControllers(alice, bob);
          final bobId = bob.identity!.deviceId;
          final aliceId = alice.identity!.deviceId;
          final group = inGroup
              ? await alice.createGroup(title: 'Late', members: alice.contacts)
              : null;
          await bob.pollNow();
          hold = true;
          for (final body in ['one', 'two']) {
            if (group != null) {
              await alice.sendGroupMessage(groupId: group.groupId, body: body);
            } else {
              await alice.sendMessage(
                contact: alice.contacts.single,
                body: body,
              );
            }
          }
          await bob.pollNow();
          // Their delivery receipts are lost; the read receipt is not.
          held.clear();
          final last = group != null
              ? bob
                    .messagesForGroup(group.groupId)
                    .singleWhere((m) => m.body == 'two')
              : bob.messagesFor(aliceId).singleWhere((m) => m.body == 'two');
          if (group != null) {
            await bob.markGroupReadThroughMessage(group.groupId, last);
          } else {
            await bob.markConversationReadThroughMessage(aliceId, last);
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
          hold = false;
          // Only the read receipt reaches Alice (the newest held one).
          await alice.processEnvelopesForTesting([
            held.last,
          ], route: MessageRoute.conestRelay);
          // Then Alice's retry brings a copy Bob answers again, now, with a
          // delivery receipt made after the read receipt.
          ChatMessage one() =>
              (group != null
                      ? alice.messagesForGroup(group.groupId)
                      : alice.messagesFor(bobId))
                  .singleWhere((m) => m.outbound && m.body == 'one');
          DeliveryState stateOfOne() =>
              group != null ? one().recipientStates[bobId]! : one().state;
          expect(stateOfOne().awaitsRecipientAck, isTrue);
          for (var i = 0; i < 40 && stateOfOne().awaitsRecipientAck; i++) {
            await alice.retryUnacknowledgedMessagesNow();
            await bob.pollNow();
            await Future<void>.delayed(const Duration(milliseconds: 300));
            await alice.pollNow();
          }
          expect(stateOfOne(), DeliveryState.read);
        },
      );
    }

    test('in a group, a member reading a later message does not mark ones '
        'that never reached them as read', () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Lost ones',
        members: alice.contacts,
      );
      await bob.pollNow();
      final bobId = bob.identity!.deviceId;
      await alice.sendGroupMessage(groupId: group.groupId, body: 'one');
      await alice.sendGroupMessage(groupId: group.groupId, body: 'two');
      for (final queue in relayClient._queues.values) {
        queue.removeWhere((e) => e.kind == 'group_message');
      }
      await alice.sendGroupMessage(groupId: group.groupId, body: 'three');
      await bob.pollNow();
      await bob.markGroupReadThroughMessage(
        group.groupId,
        bob
            .messagesForGroup(group.groupId)
            .singleWhere((m) => m.body == 'three'),
      );
      await alice.pollNow();
      DeliveryState? stateOf(String body) => alice
          .messagesForGroup(group.groupId)
          .singleWhere((m) => m.outbound && m.body == body)
          .recipientStates[bobId];
      expect(stateOf('three'), DeliveryState.read);
      expect(stateOf('one')!.awaitsRecipientAck, isTrue);
      expect(stateOf('two')!.awaitsRecipientAck, isTrue);
      await alice.retryUnacknowledgedMessagesNow();
      await bob.pollNow();
      await alice.pollNow();
      expect(
        bob.messagesForGroup(group.groupId).map((m) => m.body),
        containsAll(['one', 'two', 'three']),
      );
    });
  });

  testWidgets('Courier navigation keeps private and lobby drafts separate', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    await tester.runAsync(() async {
      final relay = _FakeRelayClient();
      alice = await _createController(relayClient: relay, displayName: 'Alice');
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
    });
    final theme = app.ConestThemeController.memory();
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.enterText(find.byType(TextField).last, 'private unfinished');
    await tester.tap(find.text('LAN lobby').first);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      isEmpty,
    );
    await tester.enterText(find.byType(TextField).last, 'lobby unfinished');
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      'private unfinished',
    );
    await tester.tap(find.text('LAN lobby').first);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      'lobby unfinished',
    );
    await tester.runAsync(alice.flushPendingChanges);
    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Courier filters Conest and Matrix chats in Both mode', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {'roomId': '!club:x', 'name': 'Book club', 'unread': 2},
      ];
    await tester.runAsync(() async {
      final relay = _FakeRelayClient();
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        matrixCarrierEnabled: true,
        matrixNativeApi: native,
      );
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
      await alice.matrixClient!.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
    });
    final theme = app.ConestThemeController.memory();
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    Finder tab(String label) => find.descendant(
      of: find.byKey(const ValueKey('courier-source-tabs')),
      matching: find.text(label),
    );
    Future<void> tapTab(String label) async {
      // The tab row scrolls sideways in the narrow chat list.
      await tester.scrollUntilVisible(
        tab(label),
        label == 'All chats' ? -80 : 80,
        scrollable: find
            .ancestor(
              of: tab('All chats'),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pump();
      await tester.tap(tab(label));
      await tester.pump();
    }

    final bobRow = find.byKey(
      ValueKey('courier-chat-${bob.identity!.deviceId}'),
    );
    final clubRow = find.byKey(const ValueKey('courier-chat-matrix:!club:x'));
    expect(tab('Conest'), findsOneWidget);
    expect(bobRow, findsOneWidget);
    expect(clubRow, findsOneWidget);

    await tapTab('Matrix');
    expect(clubRow, findsOneWidget);
    expect(bobRow, findsNothing);

    await tapTab('Conest');
    expect(clubRow, findsNothing);
    expect(bobRow, findsOneWidget);

    // Conest-only mode shows no Matrix chats and no filters.
    await tapTab('All chats');
    await tester.runAsync(() => alice.setAppMode(AppMode.conest));
    await tester.pump();
    expect(tab('Conest'), findsNothing);
    expect(clubRow, findsNothing);
    expect(bobRow, findsOneWidget);

    await tester.runAsync(alice.flushPendingChanges);
    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('bitchat chats join the chat list with a filter of their own', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late _FakeBitchatPhone phone;
    final area = FakeBleNeighbourhood()..connect('alice', 'phone');
    await tester.runAsync(() async {
      final relay = _FakeRelayClient();
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
      );
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
      await alice.enableBitchatCarrier();
      while (alice.bitchatChannel?.state != BitchatCarrierState.running) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      phone = await _FakeBitchatPhone.start(area, 'phone');
      await phone.say('anyone around?');
      while (alice.bitchatChats.mesh.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await alice.flushPendingChanges();
    });
    final theme = app.ConestThemeController.memory();
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    Finder tab(String label) => find.descendant(
      of: find.byKey(const ValueKey('courier-source-tabs')),
      matching: find.text(label),
    );
    final bobRow = find.byKey(
      ValueKey('courier-chat-${bob.identity!.deviceId}'),
    );
    final meshRow = find.byKey(const ValueKey('courier-chat-bitchat:#mesh'));
    expect(tab('bitchat'), findsOneWidget);
    expect(meshRow, findsOneWidget);
    expect(
      find.descendant(of: meshRow, matching: find.textContaining('anyone')),
      findsOneWidget,
    );
    expect(bobRow, findsOneWidget);

    // The tab row scrolls sideways in the narrow chat list.
    await tester.scrollUntilVisible(
      tab('bitchat'),
      80,
      scrollable: find
          .ancestor(
            of: tab('All chats'),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pump();
    await tester.tap(tab('bitchat'));
    await tester.pump();
    expect(meshRow, findsOneWidget);
    expect(bobRow, findsNothing);

    // Hidden from the chat list: no row and no filter, and the list falls
    // back to everything rather than staying empty.
    await tester.runAsync(() => alice.setShowsChatNetwork('bitchat', false));
    await tester.pump();
    expect(meshRow, findsNothing);
    expect(tab('bitchat'), findsNothing);
    expect(bobRow, findsOneWidget);

    await tester.runAsync(() async {
      await phone.stop();
      await alice.flushPendingChanges();
    });
    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Matrix-only home signs in, then lists rooms', (tester) async {
    late MessengerController controller;
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {'roomId': '!dm:x', 'name': 'Carol', 'direct': true, 'unread': 1},
      ];
    await tester.runAsync(() async {
      controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        createIdentity: false,
        matrixCarrierEnabled: true,
        matrixNativeApi: native,
      );
      await controller.setAppMode(AppMode.matrixOnly);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixHomeScreen(
          controller: controller,
          palette: app.ConestPalette(),
        ),
      ),
    );
    expect(find.text('Sign in to your Matrix account'), findsOneWidget);
    expect(find.text('Sign in with browser'), findsOneWidget);
    expect(find.byType(AppModeSelector), findsOneWidget);

    await tester.runAsync(
      () => controller.matrixClient!.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      ),
    );
    await tester.pump();
    expect(find.text('Carol'), findsOneWidget);
    expect(find.byTooltip('New Matrix chat'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Courier search keeps archived chats in the archive view', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late MessengerController carol;
    await tester.runAsync(() async {
      final relay = _FakeRelayClient();
      alice = await _createController(relayClient: relay, displayName: 'Alice');
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      carol = await _createController(relayClient: relay, displayName: 'Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await alice.updateConversationPreferences(
        ConversationKind.direct,
        bob.identity!.deviceId,
        archived: true,
      );
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    final theme = app.ConestThemeController.memory();
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    final search = find.byKey(const ValueKey('courier-search'));
    final bobRow = ValueKey('courier-chat-${bob.identity!.deviceId}');
    final carolRow = ValueKey('courier-chat-${carol.identity!.deviceId}');
    await tester.enterText(search, 'Bob');
    await tester.pump();
    expect(find.byKey(bobRow), findsNothing);

    await tester.enterText(search, '');
    await tester.pump();
    await tester.tap(find.text('Archived chats').first);
    await tester.pump();
    await tester.enterText(search, 'Bob');
    await tester.pump();
    expect(find.byKey(bobRow), findsOneWidget);
    expect(find.byKey(carolRow), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'double tap incoming message opens reply preview and can cancel',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      late MessengerController alice;
      late MessengerController bob;
      await tester.runAsync(() async {
        final relayClient = _FakeRelayClient();
        alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
        );
        bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
        );

        await _pairControllers(alice, bob);
        final bobContactForAlice = bob.contacts.single;
        await bob.sendMessage(
          contact: bobContactForAlice,
          body: 'incoming text',
        );
        await alice.pollNow();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: app.HomeScreen(
            controller: alice,
            updateService: _createUpdateService(),
            buildInfo: _createBuildInfo(),
            themeController: app.ConestThemeController.memory(),
            palette: app.ConestPalette(),
          ),
        ),
      );
      await tester.pump();

      await tester.ensureVisible(find.text('Bob').first);
      final divider = find.byKey(
        const ValueKey('conversation-sidebar-divider'),
      );
      expect(find.byKey(const ValueKey('courier-folder-sidebar')), findsNothing);
      expect(find.byKey(const ValueKey('courier-create-first-folder')), findsOneWidget);
      expect(tester.getTopLeft(divider).dx, 380);
      await tester.drag(divider, const Offset(1000, 0));
      await tester.pump();
      expect(tester.getTopLeft(divider).dx, 560);
      await tester.drag(divider, const Offset(-1000, 0));
      await tester.pump();
      expect(tester.getTopLeft(divider).dx, 300);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(tester.getTopLeft(divider).dx, 380);
      await tester.tap(find.text('Bob').first);
      await tester.pump();
      await tester.ensureVisible(find.text('incoming text').last);
      await tester.tap(find.text('incoming text').last);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.text('incoming text').last);
      await tester.pump();

      expect(find.text('Replying to Bob'), findsOneWidget);

      await tester.tap(find.byTooltip('Cancel reply'));
      await tester.pump();

      expect(find.text('Replying to Bob'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      alice.dispose();
      bob.dispose();
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets('double tap outgoing message opens the edit dialog', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;
      await alice.sendMessage(
        contact: aliceContactForBob,
        body: 'outgoing text',
      );
      await bob.pollNow();
      await alice.pollNow();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();

    await tester.ensureVisible(find.text('Bob').first);
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.ensureVisible(find.text('outgoing text').last);
    await tester.tap(find.text('outgoing text').last);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('outgoing text').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('Edit message'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('several selected messages are forwarded together, in order', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final root = Directory.systemTemp.createTempSync('conest_forward_missing_');
    addTearDown(() => root.deleteSync(recursive: true));
    late MessengerController alice;
    late MessengerController bob;
    late MessengerController carol;
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async =>
            Directory('${root.path}/a')..createSync(recursive: true),
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      await alice.sendMessage(contact: bobContact, body: 'first to forward');
      await alice.sendMessage(contact: bobContact, body: 'second to forward');
      await alice.sendAttachment(
        contact: bobContact,
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'missing.pdf',
        mimeType: 'application/pdf',
      );
      final attachment = alice.messagesFor(bob.identity!.deviceId).last.attachment!;
      final path = await alice.attachmentCachePathFor(attachment.id);
      expect(path, isNotNull);
      await File(path!).delete();
      expect(await alice.attachmentCachePathFor(attachment.id), isNull);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    // Beside the bubble for the same gesture on phone and desktop.
    Offset beside(String text) {
      final rect = tester.getRect(find.text(text).last);
      return Offset(rect.left - 120, rect.center.dy);
    }

    await tester.longPressAt(beside('first to forward'));
    await tester.pump();
    await tester.tapAt(beside('second to forward'));
    await tester.pump();
    await tester.tapAt(beside('missing.pdf'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('selection-forward')));
    await tester.pumpAndSettle();
    expect(find.text('Forward 3 messages'), findsOneWidget);
    final forward = find.byKey(const ValueKey('selection-forward'));
    expect(tester.widget<IconButton>(forward).onPressed, isNull);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
    expect(carol.messagesFor(alice.identity!.deviceId), isEmpty);
    expect(tester.widget<IconButton>(forward).onPressed, isNotNull);
    await tester.tap(forward);
    await tester.pumpAndSettle();
    expect(find.text('Forward 3 messages'), findsOneWidget);
    await tester.tap(find.text('Carol').last);
    await tester.runAsync(() async {
      for (var i = 0; i < 20; i++) {
        await carol.pollNow();
        if (carol.messagesFor(alice.identity!.deviceId).length >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    for (var i = 0; i < 30 && find.text('1 selected').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(find.text('1 selected'), findsOneWidget);
    expect(carol.messagesFor(alice.identity!.deviceId).map((m) => m.body), [
      'first to forward',
      'second to forward',
    ]);

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    carol.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('album files are selected one by one and have menus', (
    tester,
  ) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    final ids = <String>[];
    final root = Directory.systemTemp.createTempSync('conest_album_pick_');
    addTearDown(() => root.deleteSync(recursive: true));
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async =>
            Directory('${root.path}/a')..createSync(recursive: true),
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: () async =>
            Directory('${root.path}/b')..createSync(recursive: true),
      );
      await _pairControllers(alice, bob);
      final bobContact = alice.contacts.single;
      await alice.sendMessage(contact: bobContact, body: 'album caption');
      for (var i = 0; i < 2; i++) {
        await alice.sendAttachment(
          contact: bobContact,
          bytes: i == 0
              ? Uint8List.fromList(List<int>.generate(3000, (j) => j % 251))
              : Uint8List.fromList(img.encodePng(img.Image(width: 4, height: 4))),
          fileName: i == 0 ? 'part.pdf' : 'photo.png',
          mimeType: i == 0 ? 'application/pdf' : 'image/png',
          albumId: 'album-pick',
          caption: i == 0 ? 'two files' : '',
        );
      }
      ids.addAll(
        alice
            .messagesFor(bob.identity!.deviceId)
            .where((m) => m.albumId == 'album-pick')
            .map((m) => m.id),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    expect(ids, hasLength(2));

    // The file and its enclosing album have independent assistive actions.
    final actions = _selectionActionsFor(find.byKey(ValueKey('album-item-${ids.first}')));
    expect(actions, findsNWidgets(2));
    await _toggleThroughSemantics(tester, actions.first, selected: true);
    expect(find.text('1 selected'), findsOneWidget);
    expect(tester.getSemantics(actions.last), isSemantics(isSelected: false));
    await _toggleThroughSemantics(tester, actions.last, selected: true);
    expect(find.text('2 selected'), findsOneWidget);
    await _toggleThroughSemantics(tester, actions.last, selected: false);
    expect(find.text('2 selected'), findsNothing);

    // Holding the file itself selects it even over transfer controls.
    Offset tile(int i) => tester.getCenter(find.byKey(ValueKey('album-item-${ids[i]}')));
    final hold = await tester.startGesture(tile(0));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('1 selected'), findsOneWidget);
    await hold.moveTo(tile(1));
    await tester.pump();
    expect(find.text('2 selected'), findsOneWidget);
    await hold.moveTo(tile(0));
    await tester.pump();
    await hold.up();
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    // While selecting, a tap on the other file adds just that one.
    await tester.tap(find.byKey(ValueKey('album-item-${ids[1]}')));
    await tester.pump();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('album-item-${ids[1]}')));
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('album-item-${ids[0]}')));
    await tester.pump();

    // A hold on a photo selects that photo without opening the viewer.
    await tester.longPressAt(tile(1));
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tapAt(tile(1));
    await tester.pump();
    expect(find.text('1 selected'), findsNothing);

    // The in-flight photo has a continuously animating progress ring.
    Future<void> finishMenuTransition() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    // Right-click on a file: its own menu.
    await tester.tap(
      find.byKey(ValueKey('album-item-${ids[0]}')),
      buttons: kSecondaryButton,
    );
    await finishMenuTransition();
    expect(find.text('Forward attachment'), findsOneWidget);
    expect(find.text('Select'), findsOneWidget);
    await tester.tap(find.text('Select'));
    await finishMenuTransition();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('album-item-${ids[0]}')));
    await tester.pump();

    // Right-click on the album (its caption): the album's menu.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await tester.tap(find.text('two files'), buttons: kSecondaryButton);
    await finishMenuTransition();
    expect(find.text('Select album'), findsOneWidget);
    expect(find.text('Forward album'), findsOneWidget);
    await tester.tap(find.text('Select album'));
    await finishMenuTransition();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('2 selected'), findsNothing);
    debugDefaultTargetPlatformOverride = null;

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('albums are forwarded as one album and voice notes as voice', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late MessengerController carol;
    late String carolId;
    final root = Directory.systemTemp.createTempSync('conest_forward_album_');
    addTearDown(() => root.deleteSync(recursive: true));
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      Future<Directory> Function() rootFor(String name) =>
          () async =>
              Directory('${root.path}/$name')..createSync(recursive: true);
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: rootFor('a'),
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: rootFor('b'),
      );
      carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
        attachmentRootProvider: rootFor('c'),
      );
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      carolId = carol.identity!.deviceId;
      final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      for (var i = 0; i < 2; i++) {
        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(
            List<int>.generate(3000, (j) => (i + j) % 251),
          ),
          fileName: 'part$i.pdf',
          mimeType: 'application/pdf',
          albumId: 'album-src',
        );
      }
      final voice = Uint8List.fromList([
        ...'OggS'.codeUnits,
        ...List<int>.generate(2000, (j) => j % 251),
      ]);
      await alice.sendVoiceMessage(
        contact: bobContact,
        source: StagedAttachment(
          id: 'voice-src',
          fileName: 'voice-message.ogg',
          mimeType: 'audio/ogg; codecs=opus',
          sizeBytes: voice.length,
          bytes: voice,
        ),
        metadata: const VoiceMessageMetadata(durationMs: 2000),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    await tester.pump();

    int filesToCarol() =>
        alice.messagesFor(carolId).where((m) => m.attachment != null).length;
    Future<void> pickCarol(int files) async {
      await tester.pumpAndSettle();
      await tester.tap(find.text('Carol').last);
      // The forward runs on the test clock (it starts from a tap).
      for (var i = 0; i < 100 && filesToCarol() < files; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.tap(find.byTooltip('Album actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forward album'));
    await pickCarol(2);
    final album = alice
        .messagesFor(carolId)
        .where((m) => m.attachment != null)
        .toList();
    expect(album.map((m) => m.attachment!.fileName), [
      'part0.pdf',
      'part1.pdf',
    ]);
    expect(album.map((m) => m.albumId).toSet(), hasLength(1));
    expect(album.first.albumId, isNotNull);
    expect(album.first.albumId, isNot('album-src'));

    // The one message outside the album: the voice note.
    final voiceMenu = find.byWidgetPredicate(
      (widget) =>
          widget is PopupMenuButton<String> &&
          widget.tooltip == 'Message actions',
    );
    tester.state<PopupMenuButtonState<String>>(voiceMenu).showButtonMenu();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forward attachment'));
    await tester.pumpAndSettle();
    // The picker opens once the file is found on disk.
    for (var i = 0; i < 50 && find.byType(Dialog).evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await pickCarol(3);
    final forwardedVoice = alice
        .messagesFor(carolId)
        .lastWhere((m) => m.attachment != null)
        .attachment!;
    expect(forwardedVoice.fileName, 'voice-message.ogg');
    expect(forwardedVoice.voiceMetadata?.durationMs, 2000);

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    carol.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('message bubbles support selection and copy message actions', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final relayClient = _FakeRelayClient();
    String? copiedText;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final arguments = call.arguments;
            if (arguments is Map) {
              copiedText = arguments['text'] as String?;
            }
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    late MessengerController alice;
    late MessengerController bob;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;
      await alice.sendMessage(
        contact: aliceContactForBob,
        body: 'copyable outgoing text',
      );
      await bob.pollNow();
      await alice.pollNow();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();

    await tester.ensureVisible(find.text('Bob').first);
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.ensureVisible(find.text('copyable outgoing text').last);

    expect(
      find.ancestor(
        of: find.text('copyable outgoing text').last,
        matching: find.byType(SelectionArea),
      ),
      findsOneWidget,
    );

    final popupFinder = find.byWidgetPredicate(
      (widget) => widget is PopupMenuButton<String>,
    );
    final popupState = tester.state<PopupMenuButtonState<String>>(
      popupFinder.last,
    );
    popupState.showButtonMenu();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Copy message'), findsOneWidget);
    await tester.tap(find.text('Copy message'));
    await tester.pump();

    expect(copiedText, 'copyable outgoing text');

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
    debugDefaultTargetPlatformOverride = null;
  });

  Future<(MessengerController, MessengerController)> openChatWithMessage(
    WidgetTester tester,
    String body,
  ) async {
    // Tall enough for a message's whole menu.
    tester.view.physicalSize = const Size(1400, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final relayClient = _FakeRelayClient();
    late MessengerController alice;
    late MessengerController bob;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      await _pairControllers(alice, bob);
      await alice.sendMessage(contact: alice.contacts.single, body: body);
      await bob.pollNow();
      await alice.pollNow();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: alice,
          updateService: _createUpdateService(),
          buildInfo: _createBuildInfo(),
          themeController: app.ConestThemeController.memory(),
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.ensureVisible(find.text(body).last);
    return (alice, bob);
  }

  Future<void> closeChat(
    WidgetTester tester,
    (MessengerController, MessengerController) pair,
  ) async {
    await tester.pumpWidget(const SizedBox.shrink());
    pair.$1.dispose();
    pair.$2.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('desktop: clicks on a message are for its text', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final pair = await openChatWithMessage(tester, 'click me');
    final text = find.text('click me').last;
    // A click, on the text or the bubble around it, opens no menu.
    await tester.tap(text, kind: PointerDeviceKind.mouse);
    final around = tester.getRect(text);
    await tester.tapAt(
      Offset(around.center.dx, around.top - 4),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Copy message'), findsNothing);
    // A right click does.
    await tester.tap(
      text,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Copy message'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(milliseconds: 400));
    // Holding the message, its text or the bubble around it, does not
    // select it.
    await tester.longPress(text, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(find.text('1 selected'), findsNothing);
    // Inside the bubble, below the text (above the bubble's outer margin).
    final bubbleRect = tester.getRect(
      find.ancestor(of: text, matching: find.byType(AnimatedContainer)).first,
    );
    await tester.longPressAt(
      bubbleRect.bottomLeft + const Offset(8, -16),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    expect(find.text('1 selected'), findsNothing);
    // Holding the row beside the bubble does.
    final bubble = tester.getRect(text);
    await tester.longPressAt(
      Offset(bubble.left - 160, bubble.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    await closeChat(tester, pair);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('phone: a tap on a message opens its menu', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final pair = await openChatWithMessage(tester, 'tap me');
    // On phone the text itself opens the menu too.
    await tester.tap(find.text('tap me').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Copy message'), findsOneWidget);
    await closeChat(tester, pair);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('phone: select a message before selecting its text', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final pair = await openChatWithMessage(tester, 'pick this word');
    final text = find.text('pick this word').last;
    final area = find.ancestor(of: text, matching: find.byType(SelectionArea));
    expect(area, findsNothing);
    await tester.longPress(text);
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    expect(area, findsOneWidget);
    final rect = tester.getRect(text);
    await tester.longPressAt(Offset(rect.left + 5, rect.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
    expect(find.text('Copy message'), findsNothing);
    await closeChat(tester, pair);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop: the menu copies the selected text', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final pair = await openChatWithMessage(tester, 'pick this word');
    final rect = tester.getRect(find.text('pick this word').last);
    // Dragging across the first word selects it.
    final gesture = await tester.startGesture(
      Offset(rect.left + 1, rect.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + 30, rect.center.dy));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tapAt(
      Offset(rect.left + 6, rect.center.dy),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Copy selected text'), findsOneWidget);
    // Chosen as a tap on it does (the test window places the menu low).
    final item = find.text('Copy selected text');
    Navigator.of(tester.element(item)).pop(
      tester
          .widget<PopupMenuItem<String>>(
            find.ancestor(
              of: item,
              matching: find.byType(PopupMenuItem<String>),
            ),
          )
          .value,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // The selection, not the whole message.
    expect(copied, isNotEmpty);
    expect('pick this word'.startsWith(copied!), isTrue);
    expect(copied, isNot('pick this word'));
    await closeChat(tester, pair);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'contact list and chat header show the current reachability chip',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var now = DateTime.utc(2026, 7, 13, 18);
      late MessengerController alice;
      late MessengerController bob;
      await tester.runAsync(() async {
        final relayClient = _FakeRelayClient();
        alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          nowProvider: () => now,
        );
        bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          nowProvider: () => now,
        );

        await _pairControllers(alice, bob);
        final aliceContactForBob = alice.contacts.single;

        await alice.sendMessage(
          contact: aliceContactForBob,
          body: 'reachability',
        );
        await bob.pollNow();
        await alice.pollNow();

        expect(
          alice.reachabilityStateFor(aliceContactForBob.deviceId),
          ContactReachabilityState.online,
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: app.HomeScreen(
            controller: alice,
            updateService: _createUpdateService(),
            buildInfo: _createBuildInfo(),
            themeController: app.ConestThemeController.memory(),
            palette: app.ConestPalette(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('online'), findsWidgets);

      await tester.ensureVisible(find.text('Bob').first);
      await tester.tap(find.text('Bob').first);
      await tester.pump();

      expect(find.text('online'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      alice.dispose();
      bob.dispose();
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets('sidebar unread badge clears after opening a conversation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late ContactRecord aliceContactForBob;
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      aliceContactForBob = alice.contacts.single;
      await bob.sendMessage(contact: bobContactForAlice, body: 'fresh unread');
      await alice.pollNow();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: alice,
          builder: (context, _) => app.HomeScreen(
            controller: alice,
            updateService: _createUpdateService(),
            buildInfo: _createBuildInfo(),
            themeController: app.ConestThemeController.memory(),
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(alice.unreadCountFor(aliceContactForBob.deviceId), 1);
    expect(find.text('fresh unread'), findsOneWidget);
    expect(find.byKey(const Key('unread-badge-1')), findsOneWidget);

    await tester.ensureVisible(find.text('Bob').first);
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.pump();
    // The Telegram-style read sweep is debounced by 800 ms; pump past
    // it so the mark-read fires before we assert.
    await tester.pump(const Duration(milliseconds: 900));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    await tester.pump();

    expect(alice.unreadCountFor(aliceContactForBob.deviceId), 0);
    expect(find.byKey(const Key('unread-badge-1')), findsNothing);
    expect(find.text('new'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('an album as the newest message is marked read', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late String bobId;
    final root = Directory.systemTemp.createTempSync('conest_album_read_');
    addTearDown(() => root.deleteSync(recursive: true));
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async =>
            Directory('${root.path}/a')..createSync(recursive: true),
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: () async =>
            Directory('${root.path}/b')..createSync(recursive: true),
      );
      await _pairControllers(alice, bob);
      bobId = bob.identity!.deviceId;
      await bob.sendMessage(contact: bob.contacts.single, body: 'two files');
      for (var i = 0; i < 2; i++) {
        await bob.sendAttachment(
          contact: bob.contacts.single,
          bytes: Uint8List.fromList(
            List<int>.generate(3000, (j) => (i + j) % 251),
          ),
          fileName: 'part$i.pdf',
          mimeType: 'application/pdf',
          albumId: 'album-1',
        );
      }
      await alice.pollNow();
    });
    expect(alice.unreadCountFor(bobId), 3);

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: alice,
          builder: (context, _) => app.HomeScreen(
            controller: alice,
            updateService: _createUpdateService(),
            buildInfo: _createBuildInfo(),
            themeController: app.ConestThemeController.memory(),
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    expect(alice.unreadCountFor(bobId), 0);

    final first = alice.messagesFor(bobId).firstWhere((m) => m.albumId != null);
    final album = find.byKey(ValueKey('reply-swipe-${first.id}'));
    await tester.dragFrom(tester.getRect(album).centerRight - const Offset(8, 0), const Offset(-120, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-reply-source')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not locate this message'), findsNothing);
    expect(find.byKey(const ValueKey('composer-reply-source')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('scrolling a chat to newer unread messages marks them read', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late MessengerController alice;
    late MessengerController bob;
    late String bobId;
    await tester.runAsync(() async {
      final relayClient = _FakeRelayClient();
      alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      await _pairControllers(alice, bob);
      bobId = bob.identity!.deviceId;
      for (var i = 0; i < 40; i++) {
        await bob.sendMessage(contact: bob.contacts.single, body: 'line $i');
      }
      await alice.pollNow();
    });
    expect(alice.unreadCountFor(bobId), 40);

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: alice,
          builder: (context, _) => app.HomeScreen(
            controller: alice,
            updateService: _createUpdateService(),
            buildInfo: _createBuildInfo(),
            themeController: app.ConestThemeController.memory(),
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Bob').first);
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }

    await settle();
    expect(alice.unreadCountFor(bobId), 0);

    // Up in the history, new messages arrive out of sight.
    // [shown] counts the chat list's preview of the newest message too.
    Future<void> dragUntil(String text, double dy, {int shown = 1}) async {
      for (
        var i = 0;
        i < 12 && find.text(text).hitTestable().evaluate().length < shown;
        i++
      ) {
        // The last match is in the chat (the first is the chat list's
        // preview of the newest message).
        await tester.drag(
          find.textContaining('line ').hitTestable().last,
          Offset(0, dy),
        );
        await tester.pump();
      }
      expect(find.text(text).hitTestable(), findsNWidgets(shown));
    }

    await dragUntil('line 0', 400);
    await tester.runAsync(() async {
      for (var i = 0; i < 3; i++) {
        await bob.sendMessage(
          contact: bob.contacts.single,
          body: 'line new $i',
        );
      }
      await alice.pollNow();
    });
    await settle();
    expect(alice.unreadCountFor(bobId), 3);
    // Sweeps the arrival asked for run now, out of sight of the new ones.
    await tester.pump(const Duration(seconds: 1));

    // Scrolling down to them marks them read, with nothing else in the app
    // changing.
    await dragUntil('line new 2', -400, shown: 2);
    await settle();
    expect(alice.unreadCountFor(bobId), 0);

    await tester.pumpWidget(const SizedBox.shrink());
    alice.dispose();
    bob.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });
}
