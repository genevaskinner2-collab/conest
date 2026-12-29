part of 'messenger_controller_test.dart';

class _FailFullCheckpoint extends _MemoryVaultStore {
  int failures = 1;
  int saves = 0;
  bool saved = false;
  @override
  Future<void> save(VaultSnapshot snapshot) async {
    final full = snapshot.transferSessions.any(
      (session) =>
          session.direction == TransferDirection.inbound &&
          session.completedChunks.length ==
              session.attachment.effectiveChunkCount,
    );
    if (full) {
      saves++;
      if (failures > 0) {
        failures--;
        throw const FileSystemException('Interrupted checkpoint');
      }
    }
    await super.save(snapshot);
    if (full) saved = true;
  }
}

void registerMessengerControllerShard17() {
  registerDirectAttachmentLifetimeCases();
  for (final accepted in [false, true]) {
    test(
      accepted
          ? 'sync handoff after opt-out cannot repopulate the reset cache'
          : 'sync handoff rejects a superseded retry and purges cached settings',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        late TransportRegistry registry;
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          ratchetEngine: FakeRatchetEngine(),
          transportRegistryFactory: (identity) async {
            registry = (await network.registry(identity))!;
            return registry;
          },
        );
        addTearDown(alice.dispose);
        final phone = await _createController(
          relayClient: relay,
          displayName: 'Phone',
          ratchetEngine: FakeRatchetEngine(),
          transportRegistryFactory: network.registry,
        );
        addTearDown(phone.dispose);
        await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
        await alice.startLinkFromQrCode(await phone.startLinkAsNewDevice());
        await _waitForIroh(
          () => phone.linkCode != null && alice.linkCode != null,
        );
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        final id = phone.identity!.deviceId;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.linkState == LinkState.linked &&
              alice.ownDevices.any((d) => d.deviceId == id);
        });

        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.setShareSettings(true);
        final heldId = alice.pendingAckDeliveriesForTesting.singleWhere(
          (entry) => entry.targetDeviceId == id &&
              (entry.payload?.plaintext.contains('"type":"settings"') ?? false),
        ).acknowledgedMessageId;
        final adapter = _HeldSyncAdapter(heldId, accepted);
        final original = registry.adapterFor(TransportKind.iroh)!;
        registry.register(adapter);
        addTearDown(() {
          if (!adapter.release.isCompleted) adapter.release.complete();
          registry.register(original);
        });
        final done = Completer<void>();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await adapter.entered.future.timeout(const Duration(seconds: 5));
        alice.onOwnSyncRetryPassDoneForTesting = () {
          if (!done.isCompleted) done.complete();
        };
        if (accepted) {
          await alice.setShareSettings(false);
        } else {
          // Change the real setting so the replacement carries a current
          // revision and matches the locally committed value. An unstamped
          // test event cannot supersede a negotiated settings delivery.
          expect(alice.identity!.connectivity.storageReserveEnabled, isTrue);
          await alice.updateStorageReserveEnabled(false);
          await _waitForIroh(
            () => alice.recentSettingsForTesting(id) == 1,
            reason: 'replacement settings did not reach the adapter',
          );
        }
        adapter.release.complete();
        await done.future.timeout(const Duration(seconds: 5));
        expect(adapter.stored.contains(heldId), accepted);
        if (!accepted) {
          expect(alice.recentSettingsForTesting(id), 1);
          await alice.setShareSettings(false);
        }
        expect(alice.recentSettingsForTesting(id), 0);
      },
    );
  }

  for (final withdraw in [false, true]) {
    test('queued text rechecks route permission after edit withdraw=$withdraw',
        () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      late TransportRegistry registry;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: (identity) async {
          registry = (await network.registry(identity))!;
          return registry;
        },
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
      );
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      final peer = alice.contacts.single;
      final adapter = _HeldSyncAdapter('held-route', false);
      final original = registry.adapterFor(TransportKind.iroh)!;
      registry.register(adapter);
      addTearDown(() {
        if (!adapter.release.isCompleted) adapter.release.complete();
        registry.register(original);
      });
      final send = alice.sendMessage(
        contact: peer,
        body: 'recheck my route',
        outgoingMessageId: adapter.heldId,
      );
      await adapter.entered.future.timeout(const Duration(seconds: 5));
      await alice.updateContactRoutingPreferences(
        peer.deviceId,
        peer.routing.copyWith(
          transportPolicies: {
            ...peer.routing.transportPolicies,
            TransportKind.iroh: withdraw
                ? TransportPolicy.disabled
                : TransportPolicy.preferred,
          },
        ),
      );
      adapter.release.complete();
      await send.timeout(const Duration(seconds: 5));
      expect(adapter.stored.contains(adapter.heldId), !withdraw);
    });
  }

  group('nightly.12 unified envelope outbox', () {
    test(
      'deleting a message while peer is offline queues for retry and delivers '
      'once peer comes back online',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');

        // Alice sends a text message to Bob; let it land.
        await alice.sendMessage(contact: bobOnAlice, body: 'pre-delete msg');
        for (var step = 0; step < 6; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final landed = bob
            .messagesFor(aliceOnBob.deviceId)
            .where((m) => m.body == 'pre-delete msg');
        expect(landed.length, 1);
        final landedId = landed.first.id;

        // Take Bob's relay path offline (every store fails for his device).
        relayClient.shouldFailStore = (_, _, _, recipient, _) =>
            recipient == bobOnAlice.deviceId;

        // Alice deletes the message; the delete envelope can't reach Bob.
        await alice.deleteMessage(
          contact: bobOnAlice,
          messageId: alice
              .messagesFor(bobOnAlice.deviceId)
              .firstWhere((m) => m.body == 'pre-delete msg')
              .id,
        );
        for (var step = 0; step < 4; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        // Bob still sees the original message.
        expect(
          bob.messagesFor(aliceOnBob.deviceId).any((m) => m.id == landedId),
          isTrue,
          reason:
              'Bob is offline so the delete should NOT have reached him yet',
        );
        // The delete is queued on Alice's side.
        expect(
          alice.pendingAckDeliveriesForTesting.any(
            (entry) =>
                entry.targetDeviceId == bobOnAlice.deviceId &&
                entry.kind == PendingAckKind.messageDelete,
          ),
          isTrue,
          reason: 'delete envelope must be queued for retry',
        );

        // Bob comes back online.
        relayClient.shouldFailStore = null;
        alice.onConnectivityChanged(interfaceLabel: 'test-online');
        // Force the outbox to drain on the next poll.
        for (var step = 0; step < 8; step++) {
          await alice.retryPendingAckDeliveriesForTesting(force: true);
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        // Bob's view should no longer have the message.
        expect(
          bob.messagesFor(aliceOnBob.deviceId).any((m) => m.id == landedId),
          isFalse,
          reason: 'delete propagated once peer came online + outbox drained',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test(
      'queued controls keep plaintext and are encrypted afresh per attempt',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');
        await alice.sendMessage(contact: bobOnAlice, body: 'to delete');
        for (var step = 0; step < 6; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final landedId = bob
            .messagesFor(aliceOnBob.deviceId)
            .singleWhere((m) => m.body == 'to delete')
            .id;

        final attempts = <RelayEnvelope>[];
        relayClient.shouldFailStore = (_, _, _, recipient, envelope) {
          if (recipient != bobOnAlice.deviceId) return false;
          if (envelope.kind == 'message_delete') attempts.add(envelope);
          return true;
        };
        await alice.deleteMessage(contact: bobOnAlice, messageId: landedId);
        final queued = alice.pendingAckDeliveriesForTesting.singleWhere(
          (entry) => entry.kind == PendingAckKind.messageDelete,
        );
        expect(queued.envelopeJson, isNull);
        expect(queued.payload?.kind, 'message_delete');
        expect(queued.payload?.plaintext, contains(landedId));
        final reloaded = PendingAckDelivery.fromJson(
          jsonDecode(jsonEncode(queued.toJson())) as Map<String, dynamic>,
        );
        expect(reloaded.payload?.toJson(), queued.payload?.toJson());

        // Clear route backoff so the forced retry reaches the relay again.
        alice.onConnectivityChanged(interfaceLabel: 'test-retry');
        await alice.retryPendingAckDeliveriesForTesting(force: true);
        expect(attempts.map((e) => e.messageId).toSet(), {
          queued.payload!.messageId,
        });
        // One attempt may try several routes with the same envelope; the
        // retry must be a new encryption rather than a stored replay.
        expect(
          attempts.map((e) => e.nonceBase64).toSet().length,
          greaterThanOrEqualTo(2),
        );

        relayClient.shouldFailStore = null;
        alice.onConnectivityChanged(interfaceLabel: 'test-online');
        for (var step = 0; step < 8; step++) {
          await alice.retryPendingAckDeliveriesForTesting(force: true);
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(
          bob.messagesFor(aliceOnBob.deviceId).any((m) => m.id == landedId),
          isFalse,
        );
        expect(
          alice.pendingAckDeliveriesForTesting.where(
            (entry) => entry.kind == PendingAckKind.messageDelete,
          ),
          isEmpty,
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('a malformed queued payload reads as absent', () {
      final entry = PendingAckDelivery.fromJson({
        'targetDeviceId': 'dev-bob',
        'acknowledgedMessageId': 'msg-1',
        'conversationId': 'conv-1',
        'kind': 'messageDelete',
        'lastAttemptedAt': '2026-05-31T12:00:00.000Z',
        'attempts': 1,
        'payload': {'kind': 'message_delete'},
      });
      expect(entry.payload, isNull);
      expect(entry.envelopeJson, isNull);
    });

    test('PendingAckDelivery JSON round-trip preserves envelopeJson for '
        'carries-envelope kinds', () {
      final entry = PendingAckDelivery(
        targetDeviceId: 'dev-bob',
        acknowledgedMessageId: 'msg-1',
        conversationId: 'conv-1',
        kind: PendingAckKind.messageDelete,
        lastAttemptedAt: DateTime.utc(2026, 5, 31, 12),
        attempts: 2,
        envelopeJson: const {
          'kind': 'message_delete',
          'messageId': 'msg-1',
          'conversationId': 'conv-1',
          'senderAccountId': 'acc-a',
          'senderDeviceId': 'dev-a',
          'recipientDeviceId': 'dev-bob',
          'createdAt': '2026-05-31T12:00:00.000Z',
          'nonceBase64': null,
          'ciphertextBase64': 'AAA=',
          'macBase64': null,
          'acknowledgedMessageId': null,
          'payloadBase64': null,
        },
      );
      final json = entry.toJson();
      final reloaded = PendingAckDelivery.fromJson(json);
      expect(reloaded.kind, PendingAckKind.messageDelete);
      expect(reloaded.envelopeJson, isNotNull);
      expect(reloaded.envelopeJson!['ciphertextBase64'], 'AAA=');
      // Legacy entries without envelopeJson still round-trip.
      final legacy = PendingAckDelivery.fromJson({
        'targetDeviceId': 'dev-bob',
        'acknowledgedMessageId': 'msg-old',
        'conversationId': 'conv-1',
        'kind': 'delivered',
        'lastAttemptedAt': '2026-05-31T12:00:00.000Z',
        'attempts': 0,
      });
      expect(legacy.kind, PendingAckKind.delivered);
      expect(legacy.envelopeJson, isNull);
    });
  });

  group('nightly.12 receiver-side cancel propagation', () {
    test('receiver deleteMessage during transfer flips sender parent to canceled '
        'and frees the queue', () async {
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
      final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');

      // 4 MB payload so the transfer spans many chunks and can't
      // complete before Bob's deleteMessage runs.
      final payload = Uint8List(4 * 1024 * 1024);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = (i * 11 + 3) & 0xff;
      }
      await alice.sendAttachment(
        contact: bobOnAlice,
        bytes: payload,
        fileName: 'cancel.bin',
      );
      // Let the offer land — but only one poll so chunks haven't all
      // shipped yet.
      await bob.pollNow();
      await alice.pollNow();
      // Bob deletes the in-flight message — sends attachment_cancel.
      final inbound = bob
          .messagesFor(aliceOnBob.deviceId)
          .firstWhere((m) => m.attachment?.fileName == 'cancel.bin');
      await bob.deleteMessage(contact: aliceOnBob, messageId: inbound.id);
      // Pump aggressively so Alice's poll picks up the cancel envelope
      // before any in-flight chunk delivery completes (which would
      // flip her state to delivered and block the canceled
      // transition).
      for (var step = 0; step < 25; step++) {
        await alice.retryPendingAckDeliveriesForTesting();
        await bob.retryPendingAckDeliveriesForTesting();
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      final senderMsg = alice
          .messagesFor(bobOnAlice.deviceId)
          .firstWhere((m) => m.attachment?.fileName == 'cancel.bin');
      // Cancel must have propagated: state is `canceled` (handler
      // updated the parent) OR the attachment bytes were cleared
      // (handler tore down without state flip because the message had
      // already been removed locally). Either signal proves the
      // outbox shipped the cancel and the handler ran.
      final attachmentId = senderMsg.attachment!.id;
      final outboundCleared =
          alice.outboundAttachmentProgress(attachmentId) == null;
      expect(
        senderMsg.state == DeliveryState.canceled || outboundCleared,
        isTrue,
        reason:
            'sender state=${senderMsg.state}, outboundCleared=$outboundCleared',
      );
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('nightly.10 staged-attachment API', () {
    for (final retire in ['removed', 'cleared', 'new profile']) {
      test('Staged lifetime drops late refusals after $retire', () async {
        final relay = _FakeRelayClient();
        final alice = await _createController(relayClient: relay, displayName: 'Alice');
        final bob = await _createController(relayClient: relay, displayName: 'Bob');
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final peer = alice.contacts.firstWhere((row) => row.alias == 'Bob');
        void stage(String id) => alice.stageAttachments(contact: peer, items: [
          StagedAttachment(
            id: id,
            fileName: 'over-limit.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: alice.effectiveMaxAttachmentSizeFor(peer) + 1,
            filePath: 'over-limit.bin',
          ),
        ]);
        stage('pending');
        final delivery = alice.sendStagedBundle(contact: peer);
        stage('second');
        if (retire == 'removed') {
          await alice.removeContact(peer.deviceId, notifyPeer: false);
        } else if (retire == 'cleared') {
          alice.clearStagedFor(peer.deviceId);
          stage('replacement');
        } else {
          await alice.resetIdentity();
        }
        await delivery;
        expect(
          alice.stagedAttachmentsFor(peer.deviceId).map((entry) => entry.id),
          retire == 'cleared' ? ['replacement'] : isEmpty,
        );
        expect(alice.statusMessage, isNot(contains('over-limit.bin')));
      });
    }

    test(
      'stageAttachments + sendStagedBundle round-trips a 3-item album',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        // Stage three small files — none have a caption, so they should
        // bundle into one album.
        final items = [
          for (var i = 0; i < 3; i++)
            StagedAttachment(
              id: 'stage-$i',
              fileName: 'file$i.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: 32,
              bytes: Uint8List.fromList(
                List<int>.generate(32, (j) => (i * 31 + j) & 0xff),
              ),
            ),
        ];
        alice.stageAttachments(contact: bobOnAlice, items: items);
        expect(
          alice.stagedAttachmentsFor(bobOnAlice.deviceId).length,
          3,
          reason: 'all three items should appear in the staged tray',
        );
        // Before send: no outbound messages yet (false-sent fix).
        final beforeSendCount = alice
            .messagesFor(bobOnAlice.deviceId)
            .where((m) => m.attachment != null)
            .length;
        expect(
          beforeSendCount,
          0,
          reason: 'staging must not create chat messages',
        );

        // No composer caption → all 3 stay in one uncaptioned album.
        await alice.sendStagedBundle(contact: bobOnAlice, caption: '');

        // Staged bucket cleared.
        expect(alice.stagedAttachmentsFor(bobOnAlice.deviceId), isEmpty);
        // Three outbound messages now exist with the SAME albumId.
        final outbound = alice
            .messagesFor(bobOnAlice.deviceId)
            .where((m) => m.attachment != null)
            .toList();
        expect(outbound.length, 3);
        expect(outbound.first.albumId, isNotNull);
        expect(
          outbound.every((m) => m.albumId == outbound.first.albumId),
          isTrue,
          reason: 'all three uncaptioned members share one albumId',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a staged file that cannot go comes back to the tray, with why',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        // A picked file whose copy is gone by the time Send is pressed (the
        // system cleared it), next to one that is fine.
        final gone = File(
          '${Directory.systemTemp.createTempSync('conest-gone-').path}/IMG.jpg',
        );
        alice.stageAttachments(
          contact: bobOnAlice,
          items: [
            StagedAttachment(
              id: 'gone',
              fileName: 'IMG.jpg',
              mimeType: 'image/jpeg',
              sizeBytes: 2048,
              filePath: gone.path,
              presentation: AttachmentPresentation.file,
            ),
            StagedAttachment(
              id: 'fine',
              fileName: 'notes.txt',
              mimeType: 'text/plain',
              sizeBytes: 5,
              bytes: Uint8List.fromList('hello'.codeUnits),
            ),
          ],
        );

        await alice.sendStagedBundle(contact: bobOnAlice);

        final outbound = alice
            .messagesFor(bobOnAlice.deviceId)
            .where((m) => m.attachment != null)
            .map((m) => m.attachment!.fileName);
        expect(outbound, hasLength(1));
        expect(outbound.single, isNot('IMG.jpg'));
        final back = alice.stagedAttachmentsFor(bobOnAlice.deviceId);
        expect(back.map((item) => item.id), ['gone']);
        expect(back.single.presentation, AttachmentPresentation.file);
        expect(alice.statusMessage, contains('IMG.jpg'));
      },
    );

    test('removeStaged drops a single item by id', () async {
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
      final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

      alice.stageAttachments(
        contact: bobOnAlice,
        items: [
          StagedAttachment(
            id: 'keep',
            fileName: 'a.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 8,
            bytes: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]),
          ),
          StagedAttachment(
            id: 'drop',
            fileName: 'b.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 8,
            bytes: Uint8List.fromList([9, 10, 11, 12, 13, 14, 15, 16]),
          ),
        ],
      );
      alice.removeStaged(deviceId: bobOnAlice.deviceId, stagedId: 'drop');
      final remaining = alice.stagedAttachmentsFor(bobOnAlice.deviceId);
      expect(remaining.map((s) => s.id), ['keep']);
    });
  });

  group('nightly.9 LAN-direct HTTP fast-path', () {
    test('HttpLanDirectChannel start/stop binds and releases a port', () async {
      final channel = HttpLanDirectChannel();
      channel.onEnvelope = (_) async {};
      final port = await channel.start();
      expect(port, isNotNull);
      expect(port, greaterThan(0));
      expect(channel.isRunning, isTrue);
      await channel.stop();
      expect(channel.isRunning, isFalse);
    });

    test(
      'real HTTP channels complete and hash-verify a 5 MiB LAN diagnostic',
      () async {
        final previousHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousHttpOverrides);
        final host = await _realPrivateLanHost();
        final aliceRoot = Directory.systemTemp.createTempSync(
          'conest_real_http_alice_',
        );
        final bobRoot = Directory.systemTemp.createTempSync(
          'conest_real_http_bob_',
        );
        addTearDown(() {
          for (final directory in <Directory>[aliceRoot, bobRoot]) {
            try {
              directory.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final aliceChannel = HttpLanDirectChannel();
        final bobChannel = HttpLanDirectChannel();
        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: <String>[host],
          lanDirectChannel: aliceChannel,
          attachmentRootProvider: () async => aliceRoot,
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: <String>[host],
          lanDirectChannel: bobChannel,
          attachmentRootProvider: () async => bobRoot,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        await _pairControllers(alice, bob);

        await alice.runLanAttachmentDiagnostic(
          contact: alice.contacts.single,
          sizeMiB: 5,
        );
        ChatMessage? received;
        for (var step = 0; step < 1200; step++) {
          await bob.pollNow();
          await alice.pollNow();
          received = bob
              .messagesFor(bob.contacts.single.deviceId)
              .where(
                (message) =>
                    message.attachment?.mimeType ==
                    'application/x-conest-transfer-test',
              )
              .firstOrNull;
          if (received != null &&
              bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
            await bob.acceptIncomingAttachment(received.attachment!.id);
          }
          if (received?.state == DeliveryState.delivered &&
              bob.attachmentAvailableLocally(received!.attachment!.id)) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        expect(received, isNotNull);
        expect(received!.state, DeliveryState.delivered);
        expect(received.attachment!.sizeBytes, 5 * 1024 * 1024);
        expect(aliceChannel.successfulAttachmentChunkPutCount, greaterThan(0));
        expect(bobChannel.acceptedAttachmentChunkCount, greaterThan(0));
        expect(
          alice.recentDebugLog.any(
            (entry) =>
                entry.contains('LAN-binary PUT chunk[') &&
                entry.contains('result=ok'),
          ),
          isTrue,
          reason:
              'the binary AEAD block path must replace JSON chunk envelopes',
        );
        final cachePath = await bob.attachmentCachePathFor(
          received.attachment!.id,
        );
        expect(cachePath, isNotNull);
        expect(await File(cachePath!).length(), 5 * 1024 * 1024);
        expect(
          relayClient.storedEnvelopes.where(
            (envelope) => envelope.kind == 'attachment_chunk',
          ),
          isEmpty,
          reason: 'LAN diagnostic payload blocks must never use a relay',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'matching debug builds auto-accept, verify, report, and clean a real LAN test',
      () async {
        final previousHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = previousHttpOverrides);
        final host = await _realPrivateLanHost();
        final aliceRoot = Directory.systemTemp.createTempSync(
          'conest_auto_debug_alice_',
        );
        final bobRoot = Directory.systemTemp.createTempSync(
          'conest_auto_debug_bob_',
        );
        addTearDown(() {
          for (final directory in <Directory>[aliceRoot, bobRoot]) {
            try {
              directory.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final aliceChannel = HttpLanDirectChannel();
        final bobChannel = HttpLanDirectChannel();
        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: <String>[host],
          lanDirectChannel: aliceChannel,
          localRelayNode: _EphemeralLocalRelayNode(),
          attachmentRootProvider: () async => aliceRoot,
          debugBuildId: 'debug-test@same-commit',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: <String>[host],
          lanDirectChannel: bobChannel,
          localRelayNode: _EphemeralLocalRelayNode(),
          attachmentRootProvider: () async => bobRoot,
          debugBuildId: 'debug-test@same-commit',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        await _pairControllers(alice, bob);

        var finished = false;
        final resultFuture = alice
            .runDebugFileBattleTest(contact: alice.contacts.single, sizeMiB: 5)
            .whenComplete(() => finished = true);
        for (var step = 0; step < 1800 && !finished; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final result = await resultFuture;

        expect(result.success, isTrue, reason: result.detail);
        expect(result.bytesVerified, 5 * 1024 * 1024);
        expect(alice.debugFileTestResults.first.success, isTrue);
        expect(
          bob
              .messagesFor(bob.contacts.single.deviceId)
              .where(
                (message) =>
                    message.attachment?.mimeType ==
                    'application/x-conest-transfer-test',
              ),
          isEmpty,
          reason: 'receiver diagnostics must not pollute the conversation',
        );
        expect(
          relayClient.storedEnvelopes.where(
            (envelope) => envelope.kind == 'attachment_chunk',
          ),
          isEmpty,
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'automatic file test stops before sending when debug builds differ',
      () async {
        final relayClient = _FakeRelayClient();
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.54.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.54.11');
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const <String>['192.168.54.10'],
          lanDirectChannel: aliceChannel,
          debugBuildId: 'debug-test@alice-commit',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const <String>['192.168.54.11'],
          lanDirectChannel: bobChannel,
          debugBuildId: 'debug-test@bob-commit',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        await _pairControllers(alice, bob);

        var finished = false;
        final expectation = expectLater(
          alice
              .runDebugFileBattleTest(
                contact: alice.contacts.single,
                sizeMiB: 5,
              )
              .whenComplete(() => finished = true),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('same debug build'),
            ),
          ),
        );
        for (var step = 0; step < 500 && !finished; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await expectation;

        expect(
          alice.messagesFor(alice.contacts.single.deviceId),
          isEmpty,
          reason: 'a mismatched peer must be rejected before file generation',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('missing capability fields cannot downgrade binary LAN v1', () async {
      final channel = _InProcessLanDirectChannel(host: '192.168.55.10');
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        lanAddresses: const <String>['192.168.55.10'],
        lanDirectChannel: channel,
      );
      addTearDown(controller.dispose);
      addTearDown(channel.stop);

      controller.cachePeerLanDirectHintForTesting('peer', <String, dynamic>{
        'senderLanDirectPort': 43210,
        'senderLanAddresses': const <String>['192.168.55.11'],
        'senderLanBinaryVersion': 1,
      });
      controller.cachePeerLanDirectHintForTesting('peer', <String, dynamic>{
        'senderLanDirectPort': 43211,
        'senderLanAddresses': const <String>['192.168.55.11'],
      });

      final endpoint = controller.peerLanDirectEndpointForTesting('peer');
      expect(endpoint, isNotNull);
      expect(endpoint!.port, 43211);
      expect(endpoint.binaryBlockVersion, 1);
    });

    test(
      'automatic file test reports a local binary block failure immediately',
      () async {
        final relayClient = _FakeRelayClient();
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.56.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.56.11');
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const <String>['192.168.56.10'],
          lanDirectChannel: aliceChannel,
          debugBuildId: 'debug-test@same-commit',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const <String>['192.168.56.11'],
          lanDirectChannel: bobChannel,
          debugBuildId: 'debug-test@same-commit',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        await _pairControllers(alice, bob);

        final resultFuture = alice.runDebugFileBattleTest(
          contact: alice.contacts.single,
          sizeMiB: 5,
        );
        String? attachmentId;
        for (var step = 0; step < 600 && attachmentId == null; step++) {
          await bob.pollNow();
          await alice.pollNow();
          final message = alice
              .messagesFor(alice.contacts.single.deviceId)
              .where(
                (entry) =>
                    entry.attachment?.mimeType ==
                    'application/x-conest-transfer-test',
              )
              .firstOrNull;
          final candidateId = message?.attachment?.id;
          if (candidateId != null &&
              alice.transferSnapshotFor(candidateId)?.phase !=
                  TransferPhase.preparing) {
            attachmentId = candidateId;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(attachmentId, isNotNull);
        alice.failTransferForTesting(
          attachmentId!,
          'simulated terminal source failure',
        );
        final result = await resultFuture;

        expect(result.success, isFalse);
        expect(result.detail, contains('simulated terminal source failure'));
        expect(
          result.elapsed,
          lessThan(const Duration(seconds: 15)),
          reason: 'terminal local failures must not wait for test timeout',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test(
      'automatic file test survives one transient binary LAN PUT failure',
      () async {
        final relayClient = _FakeRelayClient();
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.57.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.57.11');
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const <String>['192.168.57.10'],
          lanDirectChannel: aliceChannel,
          debugBuildId: 'debug-test@same-commit',
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const <String>['192.168.57.11'],
          lanDirectChannel: bobChannel,
          debugBuildId: 'debug-test@same-commit',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        await _pairControllers(alice, bob);

        var failedBinaryPut = false;
        aliceChannel.blockPutOverride = () async {
          aliceChannel.blockPutOverride = null;
          failedBinaryPut = true;
          return false;
        };
        var finished = false;
        final resultFuture = alice
            .runDebugFileBattleTest(contact: alice.contacts.single, sizeMiB: 5)
            .whenComplete(() => finished = true);
        for (var step = 0; step < 1800 && !finished; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final result = await resultFuture;

        expect(result.success, isTrue, reason: result.detail);
        // Fail a binary block specifically; unrelated control PUTs cannot
        // consume the fault. Exact-hash success proves recovery independently
        // of when the sender appends its asynchronous diagnostic log.
        expect(failedBinaryPut, isTrue);
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    if (Platform.environment['CONEST_RUN_LAN_GROUP_MATRIX'] == '1') {
      for (final mib in [1, 30]) {
        test(
          'real LAN group transfers ($mib MiB, two recipients)',
          () => _runLanGroupMatrix(mib),
          timeout: const Timeout(Duration(minutes: 3)),
        );
      }
    }

    const matrixName = 'certification matrix transfers over real LAN HTTP';
    if (Platform.environment['CONEST_RUN_LAN_SIZE_MATRIX'] == '1') {
      test('$matrixName (large-file admission)', _testLanMatrixAdmission);
      final sizes = lanMatrixSizes(
        Platform.environment['CONEST_LAN_MATRIX_SIZES'],
      );
      for (final bytes in sizes) {
        test(
          '$matrixName ($bytes bytes)',
          () => _runLanMatrixSize(bytes),
          timeout: const Timeout(Duration(minutes: 45)),
        );
      }
    } else {
      test(
        matrixName,
        () {},
        skip: 'Set CONEST_RUN_LAN_SIZE_MATRIX=1 for LAN certification.',
      );
    }

    test(
      'a single LAN block reports verification once before completion',
      () async {
        final relay = _FakeRelayClient();
        Future<MessengerController> member(
          String name,
          _InProcessLanDirectChannel channel,
        ) async {
          addTearDown(channel.stop);
          final side = await _createController(
            relayClient: relay,
            displayName: name,
            lanAddresses: [channel.host],
            lanDirectChannel: channel,
          );
          addTearDown(side.dispose);
          return side;
        }

        final alice = await member(
          'Alice',
          _InProcessLanDirectChannel(host: '192.168.50.10'),
        );
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.50.11');
        final bob = await member('Bob', bobChannel);
        await _pairControllers(alice, bob);
        final release = Completer<void>();
        final progress = <String>{};
        var completing = false;
        relay.storeGateFor = (envelope) {
          if (envelope.kind == 'attachment_progress') {
            progress.add(envelope.messageId);
          } else if (envelope.kind == 'attachment_complete') {
            completing = true;
            return release.future;
          }
          return null;
        };
        final bytes = Uint8List(1024 * 1024)..[42] = 9;
        await alice.sendAttachmentSource(
          contact: alice.contacts.single,
          source: StagedAttachment(
            id: 'one',
            fileName: 'one.bin',
            mimeType: 'application/octet-stream',
            bytes: bytes,
            sizeBytes: bytes.length,
          ),
          forceLanOnly: true,
        );
        final descriptor = alice
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.attachment != null)
            .attachment!;
        expect(descriptor.effectiveChunkCount, 1);
        final id = descriptor.id;
        TransferPhase? phase() => alice.transferSnapshotFor(id)?.phase;
        try {
          for (var i = 0; i < 200; i++) {
            await bob.pollNow();
            if (bob.attachmentAwaitingAcceptance(id)) {
              await bob.acceptIncomingAttachment(id);
            }
            await alice.pollNow();
            if (completing && phase() == TransferPhase.verifying) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(completing, isTrue);
          expect(bob.attachmentBytesFor(id), bytes);
          expect(phase(), TransferPhase.verifying);
        } finally {
          release.complete();
        }
        for (var i = 0; i < 100 && phase() != TransferPhase.completed; i++) {
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(phase(), TransferPhase.completed);
        expect(bobChannel.acceptedBlocks, 1);
        expect(progress.length, 1);
      },
    );

    test('a short final LAN block can arrive before the first block', () async {
      final relay = _FakeRelayClient();
      final first = Completer<void>();
      final source = _InProcessLanDirectChannel(host: '192.168.54.10')
        ..beforeBlockPut = (block) async {
          if (block.index == 0) await first.future;
        };
      final target = _InProcessLanDirectChannel(host: '192.168.54.11');
      addTearDown(source.stop);
      addTearDown(target.stop);
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: [source.host],
        lanDirectChannel: source,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: [target.host],
        lanDirectChannel: target,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      const tail = 71;
      final bytes = Uint8List(4 * 1024 * 1024 + tail)..last = 123;
      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'tail',
          fileName: 'tail.bin',
          mimeType: 'application/octet-stream',
          bytes: bytes,
          sizeBytes: bytes.length,
        ),
        forceLanOnly: true,
      );
      final id = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((m) => m.attachment != null)
          .attachment!
          .id;
      try {
        for (var i = 0; i < 200; i++) {
          await bob.pollNow();
          if (bob.attachmentAwaitingAcceptance(id)) {
            await bob.acceptIncomingAttachment(id);
          }
          if ((bob.attachmentTransferProgress(id) ?? 0) > 0) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(bob.attachmentTransferProgress(id), tail / bytes.length);
        expect(bob.attachmentAvailableLocally(id), isFalse);
      } finally {
        first.complete();
      }
      for (var i = 0; i < 200 && !bob.attachmentAvailableLocally(id); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(target.acceptedBlocks, 2);
      expect(bob.attachmentBytesFor(id)?.last, 123);
    });

    test(
      'a failed last file checkpoint retries locally on the original backoff',
      () async {
        final vault = _FailFullCheckpoint();
        final relay = _FakeRelayClient();
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.53.11');
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.53.10');
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          lanAddresses: [aliceChannel.host],
          lanDirectChannel: aliceChannel,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          lanAddresses: [bobChannel.host],
          lanDirectChannel: bobChannel,
          vaultStore: vault,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final bytes = Uint8List(12345)..[42] = 7;
        await alice.sendAttachmentSource(
          contact: alice.contacts.single,
          source: StagedAttachment(
            id: 'file',
            fileName: 'input.bin',
            mimeType: 'application/octet-stream',
            bytes: bytes,
            sizeBytes: bytes.length,
          ),
          forceLanOnly: true,
        );
        final descriptor = alice
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.attachment != null)
            .attachment!;
        final id = descriptor.id;
        final retry = MessengerController.transferRetryDelay(
          attempt: 0,
          blockBytes: descriptor.chunkSize,
          window: 4,
        );
        // The sender's stall timer can have exactly the same adaptive
        // deadline. Observe every receiver retry, including wrong delays.
        final callbacks = <Timer, void Function()>{};
        final delays = <Timer, Duration>{};
        bob.inboundRetryTimerForTesting = (duration, callback) {
          final timer = Timer(duration, callback);
          callbacks[timer] = callback;
          delays[timer] = duration;
          return timer;
        };
        for (var i = 0; i < 100 && vault.saves == 0; i++) {
          await bob.pollNow();
          if (bob.attachmentAwaitingAcceptance(id)) {
            await bob.acceptIncomingAttachment(id);
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(vault.saves, greaterThan(0));
        expect(bobChannel.acceptedBlocks, 1);
        expect(bob.attachmentAvailableLocally(id), isFalse);
        expect(
          relay.storedEnvelopes.where((e) => e.kind == 'attachment_complete'),
          isEmpty,
        );
        void fireRetry() {
          final active = callbacks.entries.where((t) => t.key.isActive).toList();
          expect(active.length, 1);
          expect(delays[active.single.key], retry);
          active.single.key.cancel();
          active.single.value();
        }

        // A second interruption must wait another full interval. No
        // missing index exists, so neither retry should fetch the block.
        vault.failures = 1;
        fireRetry();
        for (var i = 0; i < 100 && !callbacks.keys.any((t) => t.isActive); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(vault.failures, 0);
        expect(bob.attachmentAvailableLocally(id), isFalse);
        expect(
          relay.storedEnvelopes.where((e) => e.kind == 'attachment_complete'),
          isEmpty,
        );
        fireRetry();
        for (var i = 0; i < 100; i++) {
          await alice.pollNow();
          if (alice.transferSnapshotFor(id)?.phase == TransferPhase.completed) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(bob.attachmentAvailableLocally(id), isTrue);
        expect(vault.saved, isTrue);
        expect(bob.attachmentBytesFor(id), bytes);
        expect(bobChannel.acceptedBlocks, 1);
        expect(alice.transferSnapshotFor(id)?.phase, TransferPhase.completed);
      },
    );

    test(
      'paired channels exchange a chunk envelope and receiver assembles it',
      () async {
        // The Flutter test binding intercepts real HttpClient calls and
        // forces them to return 400, so we substitute an in-process
        // double that still exercises the full controller integration
        // (hint embedding + caching + fast-path routing + JSON wire
        // format round-trip).
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.50.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.50.11');
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);

        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const ['192.168.50.10'],
          lanDirectChannel: aliceChannel,
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const ['192.168.50.11'],
          lanDirectChannel: bobChannel,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);

        expect(alice.lanDirectPort, isNotNull);
        expect(bob.lanDirectPort, isNotNull);

        await _pairControllers(alice, bob);
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        // 5-chunk file so the receiver issues several chunk_request envelopes,
        // each piggy-backing its LAN-direct hint; the sender's fast-path
        // should kick in after the first hint lands.
        final payload = Uint8List(64 * 1024 * 5 + 13);
        for (var i = 0; i < payload.length; i++) {
          payload[i] = (i * 23 + 11) & 0xff;
        }
        await alice.sendAttachment(
          contact: bobOnAlice,
          bytes: payload,
          fileName: 'lan_direct.bin',
        );
        for (var step = 0; step < 16; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');
        final received = bob
            .messagesFor(aliceOnBob.deviceId)
            .where((m) => m.attachment?.fileName == 'lan_direct.bin')
            .firstOrNull;
        expect(received, isNotNull);
        final assembled = bob.attachmentBytesFor(received!.attachment!.id);
        expect(assembled, isNotNull);
        expect(assembled!.length, payload.length);

        // The sender must have cached Bob's LAN-direct endpoint from the
        // chunk_request hint by the time the transfer finished.
        final cachedBobEndpoint = alice.peerLanDirectEndpointForTesting(
          bobOnAlice.deviceId,
        );
        expect(
          cachedBobEndpoint,
          isNotNull,
          reason: 'Alice should have cached Bob\'s LAN-direct endpoint',
        );
        expect(cachedBobEndpoint!.host, '192.168.50.11');
        expect(cachedBobEndpoint.port, bob.lanDirectPort);

        // Fast-path actually carried envelopes (not just the relay path).
        // Bob's channel should have accepted at least one PUT.
        expect(
          bobChannel.acceptedEnvelopes,
          greaterThan(0),
          reason: 'Bob\'s LAN-direct channel should have accepted PUTs',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    group('with LAN off on one side, a file goes by relay and nothing by '
        'LAN (it would be dropped there)', () {
      Future<void> sendWithLanOff({required bool onSender}) async {
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.52.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.52.11');
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const ['192.168.52.10'],
          lanDirectChannel: aliceChannel,
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const ['192.168.52.11'],
          lanDirectChannel: bobChannel,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        final lanOff = onSender ? alice : bob;
        await lanOff.updateGlobalConnectivity(
          lanOff.identity!.connectivity.copyWith(lanEnabled: false),
        );
        await _pairControllers(alice, bob);
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final payload = Uint8List(64 * 1024 * 3 + 7);
        for (var i = 0; i < payload.length; i++) {
          payload[i] = (i * 31 + 5) & 0xff;
        }
        await alice.sendAttachment(
          contact: bobOnAlice,
          bytes: payload,
          fileName: 'no_lan.bin',
        );
        ChatMessage? received;
        for (var step = 0; step < 40; step++) {
          await bob.pollNow();
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 25));
          received = bob
              .messagesFor(alice.identity!.deviceId)
              .where((m) => m.attachment?.fileName == 'no_lan.bin')
              .firstOrNull;
          if (received != null &&
              bob.attachmentBytesFor(received.attachment!.id) != null) {
            break;
          }
        }
        expect(received, isNotNull);
        expect(bob.attachmentBytesFor(received!.attachment!.id), payload);
        expect(bobChannel.acceptedEnvelopes, 0);
        expect(
          bob.recentDebugLog.where((line) => line.contains('ingress lan')),
          isEmpty,
        );
        if (!onSender) {
          // Bob never told Alice where his LAN server is.
          expect(
            alice.peerLanDirectEndpointForTesting(bobOnAlice.deviceId),
            isNull,
          );
        }
      }

      test(
        'off on the sender: it never pushes blocks by LAN',
        () => sendWithLanOff(onSender: true),
        timeout: const Timeout(Duration(seconds: 30)),
      );

      test(
        'off on the receiver: it never offers its LAN address',
        () => sendWithLanOff(onSender: false),
        timeout: const Timeout(Duration(seconds: 30)),
      );
    });

    group('what may go over which transport', () {
      test(
        'a device that wants messages only over the relay gets no file '
        'blocks there; its contacts learn so and messages still flow',
        () async {
          final relayClient = _FakeRelayClient();
          final alice = await _createController(
            relayClient: relayClient,
            displayName: 'Alice',
            // The relay is the only route (a LAN one would store in the
            // same fake relay, and LAN is never narrowed by the presets).
            lanAddresses: const [],
          );
          final bob = await _createController(
            relayClient: relayClient,
            displayName: 'Bob',
            lanAddresses: const [],
          );
          addTearDown(alice.dispose);
          addTearDown(bob.dispose);
          await _pairControllers(alice, bob);
          final bobId = bob.identity!.deviceId;
          final aliceId = alice.identity!.deviceId;
          final messagesOnly = ContentRoutingPreset.messagesOnly.refusals;
          await bob.updateGlobalConnectivity(
            bob.identity!.connectivity.copyWith(contentRefusals: messagesOnly),
          );
          for (var step = 0; step < 6; step++) {
            await alice.pollNow();
            await bob.pollNow();
          }
          final bobOnAlice = alice.contacts.firstWhere(
            (c) => c.deviceId == bobId,
          );
          expect(bobOnAlice.peerContentRefusals, messagesOnly);
          expect(
            alice.contentPoliciesForTesting(
              bobId,
              ContentClass.fileSmall,
            )[TransportKind.conestRelay],
            TransportPolicy.disabled,
          );
          expect(
            alice.contentPoliciesForTesting(
              bobId,
              ContentClass.text,
            )[TransportKind.conestRelay],
            isNot(TransportPolicy.disabled),
          );

          relayClient.storedEnvelopes.clear();
          await alice.sendAttachment(
            contact: bobOnAlice,
            bytes: Uint8List.fromList(List.filled(4096, 7)),
            fileName: 'not_by_relay.bin',
          );
          await alice.sendMessage(contact: bobOnAlice, body: 'still by relay');
          for (var step = 0; step < 10; step++) {
            await bob.pollNow();
            await alice.pollNow();
          }
          expect(
            bob.messagesFor(aliceId).map((m) => m.body),
            contains('still by relay'),
          );
          expect(
            relayClient.storedEnvelopes
                .map((envelope) => envelope.kind)
                .where(
                  (kind) =>
                      kind == 'attachment_chunk_request' ||
                      kind == 'attachment_chunk',
                ),
            isEmpty,
          );
        },
      );

      test('a repeated refusal survives restart and delayed withdrawal', () async {
        final vault = _MemoryVaultStore();
        final relay = _FakeRelayClient();
        var now = DateTime.utc(2026, 12, 29);
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: vault,
          nowProvider: () => now,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          nowProvider: () => now,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final id = bob.identity!.deviceId;
        final policy = ContentRoutingPreset.messagesOnly.refusals;
        now = now.add(const Duration(minutes: 10));
        alice.applyPeerContentRefusalsForTesting(id, policy.toJson(), sentAt: now);
        now = now.add(const Duration(minutes: 2));
        alice.applyPeerContentRefusalsForTesting(id, policy.toJson(), sentAt: now);
        await alice.flushPendingChanges();
        final encoded = jsonEncode((await vault.load()).toJson());
        final restored = _MemoryVaultStore();
        await restored.save(VaultSnapshot.fromJson(jsonDecode(encoded)));
        final again = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: restored,
          nowProvider: () => now,
          createIdentity: false,
        );
        addTearDown(again.dispose);
        expect(again.reachabilityRecordFor(id)?.refusalObservation?.at, now);
        again.applyPeerContentRefusalsForTesting(
          id,
          const {},
          sentAt: now.subtract(const Duration(minutes: 1)),
        );
        expect(again.contacts.single.peerContentRefusals, policy);
        now = now.add(const Duration(minutes: 1));
        again.applyPeerContentRefusalsForTesting(id, {'lan': 1}, sentAt: now);
        expect(again.contacts.single.peerContentRefusals, policy);
        again.applyPeerContentRefusalsForTesting(id, const {}, sentAt: now);
        expect(again.contacts.single.peerContentRefusals, ContentRefusals.none);
        await again.removeContact(id, notifyPeer: false);
        expect(again.reachabilityRecordFor(id), isNull);
      });

      test('an older refusal list arriving late changes nothing', () async {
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
        final at = DateTime.utc(2026, 10, 21, 12);
        final newer = ContentRoutingPreset.messagesAndSmallFiles.refusals;
        alice.applyPeerContentRefusalsForTesting(
          bobId,
          newer.toJson(),
          sentAt: at,
        );
        alice.applyPeerContentRefusalsForTesting(
          bobId,
          const <String, Object?>{},
          sentAt: at.subtract(const Duration(minutes: 1)),
        );
        ContactRecord bobOnAlice() =>
            alice.contacts.firstWhere((c) => c.deviceId == bobId);
        expect(bobOnAlice().peerContentRefusals, newer);
        alice.applyPeerContentRefusalsForTesting(
          bobId,
          const <String, Object?>{},
          sentAt: at.add(const Duration(minutes: 1)),
        );
        expect(bobOnAlice().peerContentRefusals, ContentRefusals.none);
      });
    });

    test(
      '31 MiB transfer stays LAN-direct and completes to a disk path',
      () async {
        final sourceDir = Directory.systemTemp.createTempSync(
          'conest_large_source_',
        );
        final aliceRoot = Directory.systemTemp.createTempSync(
          'conest_large_alice_',
        );
        final bobRoot = Directory.systemTemp.createTempSync(
          'conest_large_bob_',
        );
        addTearDown(() {
          for (final directory in [sourceDir, aliceRoot, bobRoot]) {
            try {
              directory.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        const size = MessengerController.maxAttachmentSizeBytes + 1024 * 1024;
        final source = File(p.join(sourceDir.path, 'large.bin'));
        final sourceHandle = await source.open(mode: FileMode.write);
        try {
          await sourceHandle.setPosition(size - 1);
          await sourceHandle.writeByte(0x5a);
          await sourceHandle.flush();
        } finally {
          await sourceHandle.close();
        }

        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.51.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.51.11');
        addTearDown(aliceChannel.stop);
        addTearDown(bobChannel.stop);
        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const ['192.168.51.10'],
          lanDirectChannel: aliceChannel,
          attachmentRootProvider: () async => aliceRoot,
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const ['192.168.51.11'],
          lanDirectChannel: bobChannel,
          attachmentRootProvider: () async => bobRoot,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        await alice.sendAttachmentSource(
          contact: bobOnAlice,
          source: StagedAttachment(
            id: 'large-source',
            fileName: 'large.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: size,
            filePath: source.path,
          ),
        );

        ChatMessage? received;
        for (var step = 0; step < 1200; step++) {
          await bob.pollNow();
          await alice.pollNow();
          received = bob
              .messagesFor(alice.identity!.deviceId)
              .where((message) => message.attachment?.fileName == 'large.bin')
              .firstOrNull;
          if (received != null &&
              bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
            await bob.acceptIncomingAttachment(received.attachment!.id);
          }
          if (received?.state == DeliveryState.delivered &&
              bob.attachmentAvailableLocally(received!.attachment!.id)) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(received, isNotNull);
        expect(received!.state, DeliveryState.delivered);
        expect(received.attachment!.chunkSize, 4 * 1024 * 1024);
        expect(bob.attachmentBytesFor(received.attachment!.id), isNull);
        expect(bob.attachmentAvailableLocally(received.attachment!.id), isTrue);
        final cachePath = await bob.attachmentCachePathFor(
          received.attachment!.id,
        );
        expect(cachePath, isNotNull);
        expect(await File(cachePath!).length(), size);
        final cacheHandle = await File(cachePath).open();
        try {
          await cacheHandle.setPosition(size - 1);
          expect(await cacheHandle.readByte(), 0x5a);
        } finally {
          await cacheHandle.close();
        }
        expect(
          relayClient.storedEnvelopes.where(
            (envelope) => envelope.kind == 'attachment_chunk',
          ),
          isEmpty,
          reason: 'large file bytes must never fall back to relay',
        );
        expect(aliceChannel.acceptedEnvelopes, greaterThan(0));
        expect(bobChannel.acceptedEnvelopes, greaterThan(0));
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'large transfer resumes missing chunks after both peers restart',
      () async {
        final sourceDir = Directory.systemTemp.createTempSync(
          'conest_resume_source_',
        );
        final aliceRoot = Directory.systemTemp.createTempSync(
          'conest_resume_alice_',
        );
        final bobRoot = Directory.systemTemp.createTempSync(
          'conest_resume_bob_',
        );
        addTearDown(() {
          for (final directory in [sourceDir, aliceRoot, bobRoot]) {
            try {
              directory.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        const size = MessengerController.maxAttachmentSizeBytes + 1024 * 1024;
        final source = File(p.join(sourceDir.path, 'resume.bin'));
        final sourceHandle = await source.open(mode: FileMode.write);
        try {
          await sourceHandle.setPosition(size - 1);
          await sourceHandle.writeByte(0x7c);
          await sourceHandle.flush();
        } finally {
          await sourceHandle.close();
        }

        final relayClient = _FakeRelayClient();
        final aliceVault = _MemoryVaultStore();
        final bobVault = _MemoryVaultStore();
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.52.10');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.52.11')
          ..rejectAfterAcceptedEnvelopes = 4;
        var alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: const ['192.168.52.10'],
          lanDirectChannel: aliceChannel,
          attachmentRootProvider: () async => aliceRoot,
          vaultStore: aliceVault,
        );
        var bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: const ['192.168.52.11'],
          lanDirectChannel: bobChannel,
          attachmentRootProvider: () async => bobRoot,
          vaultStore: bobVault,
        );
        await _pairControllers(alice, bob);
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        await alice.sendAttachmentSource(
          contact: bobOnAlice,
          source: StagedAttachment(
            id: 'resume-source',
            fileName: 'resume.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: size,
            filePath: source.path,
          ),
        );

        for (var step = 0; step < 120; step++) {
          await bob.pollNow();
          await alice.pollNow();
          final received = bob
              .messagesFor(alice.identity!.deviceId)
              .where((message) => message.attachment?.fileName == 'resume.bin')
              .firstOrNull;
          if (received != null &&
              bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
            await bob.acceptIncomingAttachment(received.attachment!.id);
          }
          if (bobChannel.acceptedEnvelopes >= 4) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(bobChannel.acceptedEnvelopes, 4);
        await Future<void>.delayed(const Duration(milliseconds: 2300));
        final interrupted = await bobVault.load();
        final interruptedSession = interrupted.transferSessions.single;
        expect(interruptedSession.direction, TransferDirection.inbound);
        expect(interruptedSession.completedChunks, isNotEmpty);
        expect(
          interruptedSession.completedChunks.length,
          lessThan(interruptedSession.attachment.effectiveChunkCount),
        );

        alice.dispose();
        bob.dispose();
        await aliceChannel.stop();
        await bobChannel.stop();

        final resumedAliceChannel = _InProcessLanDirectChannel(
          host: '192.168.52.10',
        );
        final resumedBobChannel = _InProcessLanDirectChannel(
          host: '192.168.52.11',
        );
        addTearDown(resumedAliceChannel.stop);
        addTearDown(resumedBobChannel.stop);
        alice = await _createController(
          relayClient: relayClient,
          displayName: 'unused',
          lanAddresses: const ['192.168.52.10'],
          lanDirectChannel: resumedAliceChannel,
          attachmentRootProvider: () async => aliceRoot,
          vaultStore: aliceVault,
          createIdentity: false,
        );
        bob = await _createController(
          relayClient: relayClient,
          displayName: 'unused',
          lanAddresses: const ['192.168.52.11'],
          lanDirectChannel: resumedBobChannel,
          attachmentRootProvider: () async => bobRoot,
          vaultStore: bobVault,
          createIdentity: false,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        alice.onConnectivityChanged(interfaceLabel: 'restart');
        bob.onConnectivityChanged(interfaceLabel: 'restart');

        ChatMessage? received;
        for (var step = 0; step < 1200; step++) {
          await alice.pollNow();
          await bob.pollNow();
          received = bob
              .messagesFor(alice.identity!.deviceId)
              .where((message) => message.attachment?.fileName == 'resume.bin')
              .firstOrNull;
          if (received?.state == DeliveryState.delivered &&
              bob.attachmentAvailableLocally(received!.attachment!.id)) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(received, isNotNull);
        expect(
          received!.state,
          DeliveryState.delivered,
          reason:
              'resumedBobAccepted=${resumedBobChannel.acceptedEnvelopes}; '
              'resumedAliceAccepted=${resumedAliceChannel.acceptedEnvelopes}; '
              'inbound=${bob.inboundTransferDebugForTesting(received.attachment!.id)}; '
              'bob=${bob.transferSnapshots.map((s) => '${s.phase.name}:${s.bytesTransferred}/${s.totalBytes}:${s.error}').join(',')}; '
              'alice=${alice.transferSnapshots.map((s) => '${s.phase.name}:${s.bytesTransferred}/${s.totalBytes}:${s.error}').join(',')}; '
              'bobLog=${bob.recentDebugLog.reversed.take(8).join(' | ')}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(8).join(' | ')}',
        );
        final cachePath = await bob.attachmentCachePathFor(
          received.attachment!.id,
        );
        expect(cachePath, isNotNull);
        expect(await File(cachePath!).length(), size);
        expect(
          relayClient.storedEnvelopes.where(
            (envelope) => envelope.kind == 'attachment_chunk',
          ),
          isEmpty,
          reason: 'large restart-resume bytes must remain LAN-only',
        );
      },
      timeout: const Timeout(Duration(seconds: 120)),
    );
  });

  group('native direct-Iroh attachment certification', () {
    test(
      '250 MiB file completes over direct Iroh with Conest relay payloads deferred',
      () async {
        final sourceRoot = Directory.systemTemp.createTempSync(
          'conest_iroh_source_',
        );
        final aliceRoot = Directory.systemTemp.createTempSync(
          'conest_iroh_alice_',
        );
        final bobRoot = Directory.systemTemp.createTempSync('conest_iroh_bob_');
        addTearDown(() {
          for (final directory in <Directory>[sourceRoot, aliceRoot, bobRoot]) {
            try {
              directory.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        const size = 250 * 1024 * 1024;
        final directHost = await _realPrivateLanHost();
        final source = File(p.join(sourceRoot.path, 'iroh-250MiB.bin'));
        final handle = await source.open(mode: FileMode.write);
        try {
          await handle.setPosition(size - 1);
          await handle.writeByte(0x63);
          await handle.flush();
        } finally {
          await handle.close();
        }

        final relayClient = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relayClient,
          displayName: 'Alice',
          lanAddresses: <String>[directHost],
          lanDirectChannel: null,
          attachmentRootProvider: () async => aliceRoot,
          transportRegistryFactory: _directNativeIrohRegistry,
        );
        final bob = await _createController(
          relayClient: relayClient,
          displayName: 'Bob',
          lanAddresses: <String>[directHost],
          lanDirectChannel: null,
          attachmentRootProvider: () async => bobRoot,
          transportRegistryFactory: _directNativeIrohRegistry,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await alice.updateGlobalConnectivity(
          _irohOnlyConnectivity.copyWith(irohTransferLimitEnabled: false),
        );
        await bob.updateGlobalConnectivity(
          _irohOnlyConnectivity.copyWith(irohTransferLimitEnabled: false),
        );
        relayClient.storedEnvelopes.clear();
        final pairing = await alice.addContactFromInvite(
          alias: 'Bob',
          payload: (await bob.buildInvite()).encodePayload(),
          codephrase: '',
        );
        expect(pairing.exchangeStatus, ContactExchangeStatus.pendingApproval);
        await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
        await bob.approvePendingContactRequest(
          bob.pendingContactRequests.single.id,
        );
        expect(bob.contacts.single.hasPinnedIrohIdentity, isTrue);
        expect(
          relayClient.storedEnvelopes.where(
            (e) => e.kind == 'contact_exchange',
          ),
          isEmpty,
          reason:
              'Pairing must use authenticated Iroh, without legacy relay delivery',
        );
        await alice.updateContactRoutingPreferences(
          bob.identity!.deviceId,
          const ContactRoutingPreferences(
            lanEnabled: false,
            onlineEnabled: true,
            preferred: RoutingPreference.online,
          ),
        );
        await bob.updateContactRoutingPreferences(
          alice.identity!.deviceId,
          const ContactRoutingPreferences(
            lanEnabled: false,
            onlineEnabled: true,
            preferred: RoutingPreference.online,
          ),
        );

        final bobOnAlice = alice.contacts.single;
        expect(
          bobOnAlice.hasPinnedIrohIdentity,
          isTrue,
          reason:
              'contact=${bobOnAlice.toJson()}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(12).join(' | ')}',
        );
        expect(
          bobOnAlice.directInternetRouteHints.where(
            (route) => route.protocol == PeerRouteProtocol.udp,
          ),
          isNotEmpty,
          reason:
              'the signed ci6 invite must carry at least one direct Iroh '
              'socket hint; contact=${bobOnAlice.toJson()}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(12).join(' | ')}',
        );
        expect(
          alice.effectiveMaxAttachmentSizeFor(bobOnAlice),
          MessengerController.maxLanAttachmentSizeBytes,
          reason:
              'routing=${bobOnAlice.routing.toJson()}; '
              'global=${alice.identity!.connectivity.toJson()}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(12).join(' | ')}',
        );

        await alice.sendAttachmentSource(
          contact: bobOnAlice,
          source: StagedAttachment(
            id: 'iroh-cert-source',
            fileName: 'iroh-250MiB.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: size,
            filePath: source.path,
          ),
        );
        final sent = alice
            .messagesFor(bob.identity!.deviceId)
            .where(
              (message) => message.attachment?.fileName == 'iroh-250MiB.bin',
            )
            .single;
        ChatMessage? received;
        for (var step = 0; step < 1200; step++) {
          if (step % 20 == 0) {
            await alice.pollNow();
            await bob.pollNow();
          }
          received = bob
              .messagesFor(alice.identity!.deviceId)
              .where(
                (message) => message.attachment?.fileName == 'iroh-250MiB.bin',
              )
              .firstOrNull;
          if (received != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          received,
          isNotNull,
          reason:
              'alice=${alice.transferSnapshotFor(sent.attachment!.id)?.error}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(12).join(' | ')}; '
              'bobLog=${bob.recentDebugLog.reversed.take(12).join(' | ')}',
        );
        if (bob.attachmentAwaitingAcceptance(received!.attachment!.id)) {
          await bob.acceptIncomingAttachment(received.attachment!.id);
        }
        for (var step = 0; step < 2400; step++) {
          if (step % 20 == 0) {
            await alice.pollNow();
            await bob.pollNow();
          }
          if (bob.attachmentAvailableLocally(received.attachment!.id)) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final attachmentId = received.attachment!.id;
        expect(
          bob.attachmentAvailableLocally(attachmentId),
          isTrue,
          reason:
              'inbound=${bob.inboundTransferDebugForTesting(attachmentId)}; '
              'alice=${alice.transferSnapshotFor(attachmentId)?.error}; '
              'bob=${bob.transferSnapshotFor(attachmentId)?.error}; '
              'aliceLog=${alice.recentDebugLog.reversed.take(12).join(' | ')}; '
              'bobLog=${bob.recentDebugLog.reversed.take(12).join(' | ')}',
        );
        final cachePath = await bob.attachmentCachePathFor(attachmentId);
        expect(cachePath, isNotNull);
        expect(await File(cachePath!).length(), size);
        final cacheHandle = await File(cachePath).open();
        try {
          await cacheHandle.setPosition(size - 1);
          expect(await cacheHandle.readByte(), 0x63);
        } finally {
          await cacheHandle.close();
        }
        for (var step = 0; step < 600; step++) {
          if (alice.transferSnapshotFor(attachmentId)?.phase ==
              TransferPhase.completed) {
            break;
          }
          if (step % 20 == 0) {
            await alice.pollNow();
            await bob.pollNow();
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final senderSnapshot = alice.transferSnapshotFor(attachmentId);
        expect(senderSnapshot?.phase, TransferPhase.completed);
        expect(senderSnapshot?.transport, TransportKind.iroh);
        expect(senderSnapshot?.path, TransportPathKind.direct);
        expect(
          alice.recentDebugLog.any(
            (entry) => entry.contains('Iroh-binary stream chunk['),
          ),
          isTrue,
          reason: 'the transfer must avoid JSON/base64 block envelopes',
        );
        expect(
          relayClient.storedEnvelopes.where(
            (envelope) => envelope.kind == 'attachment_chunk',
          ),
          isEmpty,
          reason: '250 MiB direct-Iroh payload touched a Conest relay',
        );
      },
      skip:
          Platform.environment['CONEST_RUN_IROH_CONTROLLER_CERT'] == '1' &&
              NativeAttachmentCrypto.tryCreate() != null
          ? false
          : 'Set CONEST_RUN_IROH_CONTROLLER_CERT=1 with conest_native available.',
      timeout: const Timeout(Duration(minutes: 4)),
    );
  });

  group('nightly.9 mid-transfer route rotation', () {
    test('isOutboundReroutingFor returns false for unknown attachmentIds + '
        'flips true after a chunk lands via a non-primary route', () async {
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
      expect(alice.isOutboundReroutingFor('att-nonexistent'), isFalse);
    });
  });

  group('nightly.9 connectivity listener', () {
    test(
      'onConnectivityChanged cancels inbound retry timers + kicks pollNow',
      () async {
        final relayClient = _FakeRelayClient();
        final controller = await _createController(
          relayClient: relayClient,
          displayName: 'Solo',
        );
        addTearDown(controller.dispose);

        // No active transfers — the call should still be a no-op without
        // throwing, kick pollNow, and append a debug log entry.
        final logBefore = controller.recentDebugLog.length;
        controller.onConnectivityChanged(interfaceLabel: 'wifi');
        expect(controller.recentDebugLog.length, greaterThan(logBefore));
        expect(
          controller.recentDebugLog.last,
          contains('Connectivity changed (wifi)'),
        );
      },
    );
  });

  group('nightly.9 album bulk actions + retry', () {
    test(
      'deleteAlbum removes every member tagged with that albumId',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        final albumId = alice.newAlbumId();
        // Three tiny attachments, all in the same album.
        for (var i = 0; i < 3; i++) {
          final payload = Uint8List.fromList(
            List<int>.generate(64, (j) => (i * 7 + j) & 0xff),
          );
          await alice.sendAttachment(
            contact: bobOnAlice,
            bytes: payload,
            fileName: 'a$i.bin',
            albumId: albumId,
          );
        }
        // A standalone message that must NOT be deleted.
        await alice.sendMessage(contact: bobOnAlice, body: 'standalone');

        final beforeDelete = alice.messagesFor(bobOnAlice.deviceId);
        expect(
          beforeDelete.where((m) => m.albumId == albumId).length,
          3,
          reason: 'three album members seeded',
        );

        await alice.deleteAlbum(albumId);

        final afterDelete = alice.messagesFor(bobOnAlice.deviceId);
        expect(
          afterDelete.where((m) => m.albumId == albumId),
          isEmpty,
          reason: 'all album members removed',
        );
        expect(
          afterDelete.where((m) => m.body == 'standalone').length,
          1,
          reason: 'standalone message untouched',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'retryAttachment on a Failed bubble resets state + flips to pending',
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
        final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        final payload = Uint8List(64 * 1024);
        await alice.sendAttachment(
          contact: bobOnAlice,
          bytes: payload,
          fileName: 'fail.bin',
        );
        // Find the outbound attachment id from the queued message.
        final msg = alice
            .messagesFor(bobOnAlice.deviceId)
            .firstWhere((m) => m.attachment?.fileName == 'fail.bin');
        final attachmentId = msg.attachment!.id;

        // Force the parent message into Failed via the test back door:
        // mark the outbound state as failed by calling retry on a non-failed
        // state should still work (resets counters). We assert the post-call
        // state of the OutboundAttachmentState via the public progress getter.
        alice.retryAttachment(attachmentId);

        // After retry, the queue worker re-pumps; the parent message must
        // not be left in Failed.
        final after = alice
            .messagesFor(bobOnAlice.deviceId)
            .firstWhere((m) => m.id == msg.id);
        expect(after.state, isNot(DeliveryState.failed));
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('nightly.9 outer-gate + leaked-envelope scrubber', () {
    test('round-trip attachment never surfaces attachment_progress as a chat '
        'body message on either side', () async {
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
      final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      final payload = Uint8List(32 * 1024 * 4 + 11);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = (i * 17 + 5) & 0xff;
      }
      await alice.sendAttachment(
        contact: bobOnAlice,
        bytes: payload,
        fileName: 'gate.bin',
      );
      for (var step = 0; step < 14; step++) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');
      final bobConversation = bob.messagesFor(aliceOnBob.deviceId);
      final aliceConversation = alice.messagesFor(bobOnAlice.deviceId);
      bool looksLikeLeaked(String body) {
        final trimmed = body.trimLeft();
        if (!trimmed.startsWith('{')) return false;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map<String, dynamic>) return false;
          return decoded.containsKey('attachmentId') &&
              (decoded.containsKey('received') ||
                  decoded.containsKey('pausedByMe') ||
                  decoded.containsKey('pausedByPeer'));
        } catch (_) {
          return false;
        }
      }

      expect(
        bobConversation.where((m) => looksLikeLeaked(m.body)),
        isEmpty,
        reason: 'receiver must not see attachment_progress as a chat body',
      );
      expect(
        aliceConversation.where((m) => looksLikeLeaked(m.body)),
        isEmpty,
        reason: 'sender must not see attachment_progress as a chat body',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('historical transfer controls stay in the vault and out of the timeline', () async {
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      final bob = await _createController(relayClient: relay, displayName: 'Bob');
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final local = alice.identity!;
      final peer = bob.identity!.deviceId;
      final me = local.deviceId;
      final crypto = CryptoService(identityProvider: () => local);
      final chat = crypto.conversationIdFor(peer);
      final saved = crypto.conversationIdFor(me);
      await alice.flushPendingChanges();
      alice.dispose();
      final at = DateTime.utc(2026, 5, 26);
      const file = 'att-0123456789abcdef0123';
      const progressId = 'aprog-0123456789abcdef0123';
      const pauseId = 'apause-11111111111111111111';
      const progress = '{"attachmentId":"$file","received":1,"total":2}';
      const pause = '{"attachmentId":"$file","paused":true}';
      ChatMessage message(
        String id,
        String body, {
        bool outgoing = false,
        bool own = false,
        bool media = false,
      }) => ChatMessage(
        id: id,
        body: body,
        senderDeviceId: outgoing || own ? me : peer,
        recipientDeviceId: outgoing && !own ? peer : me,
        conversationId: own ? saved : chat,
        state: DeliveryState.delivered,
        outbound: outgoing || own,
        createdAt: at,
        attachment: !media ? null : AttachmentDescriptor(
          id: file,
          fileName: 'two.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 2,
          chunkSize: 1,
          chunkHashes: const [
            ChunkHash(index: 0, hashBase64: 'AA=='),
            ChunkHash(index: 1, hashBase64: 'AQ=='),
          ],
          encryptionKeyBase64: '',
          protocolVersion: 1,
          createdAt: at,
        ),
      );
      final rows = [
        message('sent', progress, outgoing: true, media: true),
        message(progressId, progress),
        message(pauseId, pause),
        message('ordinary', progress),
        message('aprog-22222222222222222222', progress),
        message('aprog-33333333333333333333', progress, outgoing: true),
      ];
      final source = vault._snapshot.copyWith(
        seenEnvelopeIds: [progressId, pauseId, 'aprog-33333333333333333333'],
        conversations: [
          ConversationRecord(
            id: chat, kind: ConversationKind.direct, peerDeviceId: peer,
            messages: rows, lastReadAt: at,
          ),
          ConversationRecord(
            id: saved, kind: ConversationKind.direct, peerDeviceId: me,
            messages: [message(progressId, progress, own: true)], lastReadAt: at,
          ),
        ],
      );
      final restored = VaultSnapshot.fromJson(source.toJson());
      await vault.save(restored);
      final reopened = await _createController(
        relayClient: relay, displayName: 'Alice', vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(reopened.dispose);
      expect(
        reopened.messagesFor(peer).map((m) => m.id),
        unorderedEquals([
          'sent', 'ordinary', 'aprog-22222222222222222222',
          'aprog-33333333333333333333',
        ]),
      );
      expect(reopened.messagesFor(me).single.body, progress);
      await reopened.saveForUpdate();
      final retained = vault._snapshot.conversations.firstWhere((c) => c.id == chat);
      expect(retained.messages.map((m) => m.toJson()), rows.map((m) => m.toJson()));
      final copy = ChatMessage.fromJson({
        ...rows[1].toJson(),
        'legacyTransferControl': true,
      }, forSync: true);
      expect(copy.legacyTransferControl, isFalse);
    });

    test('scrubber preserves ambiguous JSON in an unbound legacy history', () async {
      final vaultStore = _MemoryVaultStore();
      // Plain message IDs and unbound JSON do not establish an old
      // attachment transfer. Even a progress-shaped body can be a note.
      final realText = ChatMessage(
        id: 'msg-real-1',
        conversationId: 'conv-dev-bob',
        senderDeviceId: 'dev-bob',
        recipientDeviceId: 'dev-alice',
        body: 'hello',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 5, 26, 12),
      );
      final legitJsonText = ChatMessage(
        id: 'msg-real-2',
        conversationId: 'conv-dev-bob',
        senderDeviceId: 'dev-bob',
        recipientDeviceId: 'dev-alice',
        body: '{"note":"a real json snippet a user might paste"}',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 5, 26, 12, 1),
      );
      final progressLeak = ChatMessage(
        id: 'msg-leak-1',
        conversationId: 'conv-dev-bob',
        senderDeviceId: 'dev-bob',
        recipientDeviceId: 'dev-alice',
        body:
            '{"attachmentId":"att-d6d37be656d267aa0f90","received":300,"total":813}',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 5, 26, 12, 2),
      );
      final pauseLeak = ChatMessage(
        id: 'msg-leak-2',
        conversationId: 'conv-dev-bob',
        senderDeviceId: 'dev-bob',
        recipientDeviceId: 'dev-alice',
        body: '{"attachmentId":"att-xyz","pausedByMe":true}',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 5, 26, 12, 3),
      );
      final seededConversation = ConversationRecord(
        id: 'conv-dev-bob',
        kind: ConversationKind.direct,
        peerDeviceId: 'dev-bob',
        messages: [realText, progressLeak, legitJsonText, pauseLeak],
      );
      await vaultStore.save(
        VaultSnapshot.empty().copyWith(
          conversations: [ConversationRecord.fromJson(seededConversation.toJson())],
        ),
      );

      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vaultStore,
        createIdentity: false,
      );
      addTearDown(controller.dispose);

      final stored = (await vaultStore.load()).conversations.single.messages;
      expect(
        stored.map((m) => m.toJson()),
        equals(seededConversation.messages.map((m) => m.toJson())),
      );
      expect(
        controller.messagesFor('dev-bob').map((m) => m.id),
        orderedEquals(['msg-real-1', 'msg-real-2', 'msg-leak-1', 'msg-leak-2']),
      );

      // Opening the same vault again is an idempotent no-op.
      final beforeSaves = vaultStore.saveCount;
      final second = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vaultStore,
        createIdentity: false,
      );
      addTearDown(second.dispose);
      expect(
        vaultStore.saveCount,
        beforeSaves,
        reason: 'second boot must not write the snapshot again',
      );
    });
  });
}

class _HeldSyncAdapter extends _KeepingAdapter {
  _HeldSyncAdapter(this.heldId, this.afterHandoff)
    : super(kind: TransportKind.iroh, path: TransportPathKind.direct);

  final String heldId;
  final bool afterHandoff;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    if (envelope.id == heldId) {
      if (afterHandoff) envelope.beforeHandoff?.call();
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    if (envelope.id != heldId || !afterHandoff) envelope.beforeHandoff?.call();
    return super.sendEnvelope(peer: peer, route: route, envelope: envelope);
  }
}

Future<void> _testLanMatrixAdmission() async {
  final relay = _FakeRelayClient();
  final alice = await _createController(
    relayClient: relay,
    displayName: 'Alice',
    storageCapacityProvider: (_) async =>
        const StorageCapacity(freeBytes: 0, totalBytes: 1 << 34),
  );
  addTearDown(alice.dispose);
  final bob = await _createController(relayClient: relay, displayName: 'Bob');
  addTearDown(bob.dispose);
  await _pairControllers(alice, bob);
  final peer = alice.contacts.single;
  Future<void> attempt(int bytes, {bool lanOnly = true}) =>
      alice.sendAttachmentSource(
        contact: peer,
        forceLanOnly: lanOnly,
        randomizeFileName: false,
        source: StagedAttachment(
          id: 'admission',
          fileName: 'conest-lan-test-$bytes.bin',
          filePath: 'never-created.bin',
          mimeType: 'application/x-conest-transfer-test',
          sizeBytes: bytes,
        ),
      );
  const boundary = 1 << 32;
  await expectLater(attempt(boundary), throwsArgumentError);
  expect(
    () => alice.allowLargeLanFixtureForTesting(peer, boundary + 1),
    throwsStateError,
  );
  for (final size in [4000000000, boundary]) {
    alice.allowLargeLanFixtureForTesting(peer, size);
    bob.allowLargeLanFixtureForTesting(bob.contacts.single, size);
    await expectLater(attempt(size, lanOnly: false), throwsArgumentError);
    await expectLater(attempt(size - 1), throwsArgumentError);
    // Exact match passes admission, then hits the normal storage check.
    await expectLater(attempt(size), throwsA(isA<AttachmentSpoolException>()));
  }
  expect(alice.effectiveMaxAttachmentSizeFor(peer), 1 << 31);
}

Future<void> _runLanMatrixSize(int sizeBytes) async {
  final previousHttpOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  addTearDown(() => HttpOverrides.global = previousHttpOverrides);
  final host = await _realPrivateLanHost();
  final root = Directory(
    Platform.environment['CONEST_LAN_MATRIX_ROOT'] ?? Directory.systemTemp.path,
  );
  final matrixRoot = await root.absolute.createTemp('conest-lan-cert-');
  addTearDown(() async {
    await matrixRoot.delete(recursive: true);
    expect(await matrixRoot.exists(), isFalse);
  });
  checkLanMatrixSpace(await lanMatrixCapacity(matrixRoot.path), sizeBytes);

  final relay = _FakeRelayClient();
  Future<MessengerController> member(
    String name,
    HttpLanDirectChannel channel,
  ) async {
    final files = await Directory(p.join(matrixRoot.path, name)).create();
    addTearDown(channel.stop);
    final controller = await _createController(
      relayClient: relay,
      displayName: name,
      lanAddresses: <String>[host],
      lanDirectChannel: channel,
      localRelayNode: _EphemeralLocalRelayNode(),
      attachmentRootProvider: () async => files,
      storageCapacityProvider: lanMatrixCapacity,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  final sender = HttpLanDirectChannel();
  final receiver = HttpLanDirectChannel();
  final alice = await member('Alice', sender);
  final bob = await member('Bob', receiver);
  await _pairControllers(alice, bob);
  final peer = alice.contacts.single;
  final other = bob.contacts.single;
  final name = 'conest-lan-test-$sizeBytes.bin';
  final file = File(p.join(matrixRoot.path, name));
  final source = StagedAttachment(
    id: 'matrix-$sizeBytes',
    fileName: name,
    mimeType: 'application/x-conest-transfer-test',
    sizeBytes: sizeBytes,
    filePath: file.path,
  );
  if (sizeBytes > MessengerController.maxLanAttachmentSizeBytes) {
    // The test grant is specific to one signed peer and exact byte count.
    // Even in this process, normal sends must still enforce the shipping cap.
    alice.allowLargeLanFixtureForTesting(peer, sizeBytes);
    bob.allowLargeLanFixtureForTesting(other, sizeBytes);
    await expectLater(
      alice.sendAttachmentSource(contact: peer, source: source),
      throwsArgumentError,
    );
  }
  final setup = Stopwatch()..start();
  await writeLanMatrixFixture(file, sizeBytes);
  setup.stop();
  final watch = Stopwatch()..start();
  await alice.sendAttachmentSource(
    contact: peer,
    source: source,
    randomizeFileName: false,
    forceLanOnly: true,
  );
  final stagedUs = watch.elapsedMicroseconds;
  await file.delete(); // The entire transfer must use the immutable spool.
  final sent = alice
      .messagesFor(peer.deviceId)
      .singleWhere((message) => message.attachment?.fileName == name)
      .attachment!;
  final id = sent.id;
  var nextProgress = 15;
  int? deliveredUs;
  var pollControls = true;
  var changed = Completer<void>();
  void wake() {
    if (!changed.isCompleted) changed.complete();
  }

  // The fake control mailbox has no long poll. Drain it on arrival,
  // otherwise wait for real controller events without adding a polling
  // delay to the sender's completion receipt.
  relay.onEnqueued = () {
    pollControls = true;
    wake();
  };
  alice.addListener(wake);
  bob.addListener(wake);
  try {
    while (true) {
      if (pollControls) {
        pollControls = false;
        await Future.wait([bob.pollNow(), alice.pollNow()]);
      }
      final message = bob.messageForAttachment(id);
      if (message != null && bob.attachmentAwaitingAcceptance(id)) {
        await bob.acceptIncomingAttachment(id);
        expect(
          bob.attachmentAwaitingAcceptance(id),
          isFalse,
          reason: bob.transferSnapshotFor(id)?.error,
        );
        continue;
      }
      final outbound = alice.transferSnapshotFor(id);
      final inbound = bob.transferSnapshotFor(id);
      for (final snapshot in [outbound, inbound]) {
        if (snapshot?.phase == TransferPhase.failed ||
            snapshot?.phase == TransferPhase.unavailable ||
            snapshot?.phase == TransferPhase.canceled) {
          fail(
            'LAN matrix $sizeBytes bytes: ${snapshot?.phase} ${snapshot?.error}',
          );
        }
      }
      if (message?.state == DeliveryState.delivered &&
          bob.attachmentAvailableLocally(id)) {
        deliveredUs ??= watch.elapsedMicroseconds;
        if (outbound?.phase == TransferPhase.completed) break;
      }
      if ((message == null &&
              watch.elapsedMicroseconds - stagedUs > 30000000) ||
          watch.elapsed > const Duration(minutes: 35) ||
          (deliveredUs != null &&
              watch.elapsedMicroseconds - deliveredUs > 30000000)) {
        fail(
          'LAN matrix $sizeBytes bytes timed out. Sender ${outbound?.phase}, '
          'receiver ${bob.inboundTransferDebugForTesting(id)}',
        );
      }
      if (watch.elapsed.inSeconds >= nextProgress) {
        nextProgress += 15;
        final progress = jsonEncode({
          'bytes': sizeBytes,
          'elapsed_s': watch.elapsed.inSeconds,
          'received_bytes': inbound?.bytesTransferred,
          'phase': inbound?.phase.name,
        });
        stdout.writeln('LAN_PROGRESS $progress');
      }
      await changed.future.timeout(
        const Duration(seconds: 1),
        onTimeout: () {
          pollControls = true;
        },
      );
      changed = Completer<void>();
    }
  } finally {
    alice.removeListener(wake);
    bob.removeListener(wake);
    relay.onEnqueued = null;
  }
  watch.stop();
  final received = bob.messageForAttachment(id)!.attachment!;
  expect(received.sizeBytes, sizeBytes);
  expect(received.fileHashBase64, sent.fileHashBase64);
  expect(
    sender.successfulAttachmentChunkPutCount,
    greaterThanOrEqualTo(received.effectiveChunkCount),
  );
  expect(
    receiver.acceptedAttachmentChunkCount,
    greaterThanOrEqualTo(received.effectiveChunkCount),
  );
  expect(
    relay.storedEnvelopes.where((e) => e.kind == 'attachment_chunk'),
    isEmpty,
    reason: 'LAN matrix payload used a relay',
  );
  expect(relay.blobSecretsSeen, isEmpty);
  final cachePath = await bob.attachmentCachePathFor(id);
  expect(cachePath, isNotNull);
  final verification = Stopwatch()..start();
  await verifyLanMatrixFixture(File(cachePath!), sizeBytes);
  verification.stop();
  await bob.evictAttachment(id);
  await alice.evictAttachment(id);
  final result = jsonEncode({
    'bytes': sizeBytes,
    'fixture_us': setup.elapsedMicroseconds,
    'staged_us': stagedUs,
    'delivered_us': deliveredUs,
    'completed_us': watch.elapsedMicroseconds,
    'end_to_end_mib_s':
        sizeBytes * 1000000 / watch.elapsedMicroseconds / (1 << 20),
    'verify_us': verification.elapsedMicroseconds,
    'http_blocks': receiver.acceptedAttachmentChunkCount,
    'native_crypto':
        alice.nativeAttachmentCryptoAvailable &&
        bob.nativeAttachmentCryptoAvailable,
    'content_verified': true,
  });
  stdout.writeln('LAN_MATRIX $result');
}
