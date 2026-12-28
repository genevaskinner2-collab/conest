part of 'messenger_controller_test.dart';

/// Keep the data path visible separately from availability and history probes.
/// A control packet arriving at the mailbox cannot satisfy a payload check.
class _M29RelayFiles extends _FakeRelayClient {
  static const mailbox = (
    'relay.example',
    defaultRelayPort,
    PeerRouteProtocol.tcp,
  );
  final routes = <(String, int, PeerRouteProtocol)>{};
  final pieces = <RelayEnvelope>[];
  bool capture = false;

  @override
  Future<bool> storeEnvelope({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    if (capture && envelope.kind == 'group_file_part') {
      routes.add((host, port, protocol));
      if ((envelope.ciphertextBase64?.length ?? 0) > 32768) {
        pieces.add(envelope);
      }
    }
    return super.storeEnvelope(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      envelope: envelope,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }
}

void _registerM29RelayFilesCases() {
  test(
    'M29 relay-only identities enforce approval, revocation during a piece, '
    'restart and offline catch-up',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _M29RelayFiles();
      final root = _tempDirRemovedAfterTest('m29-relay-files-');
      VaultStore openOwner() => VaultStore(
        vaultFileProvider: () async => File('${root.path}/owner.vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${root.path}/owner.key'),
        ),
      );
      var vault = openOwner();
      final olderVault = _MemoryVaultStore();
      final files = <String, Uint8List>{};
      final active = <MessengerController>{};
      addTearDown(() async {
        for (final controller in active) {
          controller.dispose();
        }
        await vault.closeGroupHistory();
      });

      Future<MessengerController> open(
        String name, {
        VaultStore? store,
        bool restore = false,
      }) async {
        final controller = await _createController(
          relayClient: relay,
          // A bare host advertises alternate HTTP and HTTPS routes as
          // well. Give all peers the same single TCP relay from creation.
          internetRelayHost: 'tcp://relay.example:$defaultRelayPort',
          displayName: name,
          createIdentity: !restore,
          vaultStore: store,
          transportRegistryFactory: network.registry,
          attachmentRootProvider: () async => Directory('${root.path}/$name'),
        );
        active.add(controller);
        addTearDown(() {
          if (active.remove(controller)) controller.dispose();
        });
        controller.setDeputyDelayForTesting(const Duration(days: 1));
        if (restore) network.bridges.clear();
        return controller;
      }

      Future<void> close(MessengerController peer, VaultStore store) async {
        await peer.flushPendingChanges();
        active.remove(peer);
        peer.dispose();
        await store.closeGroupHistory();
      }

      Future<void> pump(String phase, bool Function() ready) async {
        final elapsed = Stopwatch()..start();
        while (!ready() && elapsed.elapsed < const Duration(seconds: 25)) {
          for (final peer in active) {
            await peer.retryUnacknowledgedMessagesNow();
            await peer.pollNow();
          }
          if (!ready()) {
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
        }
        if (ready()) return;
        // Bounded failure evidence in fixture order. Never include any
        // identity, address, message, file contents or untrusted error.
        final states = [
          for (final peer in active)
            (
              members: peer.groups.firstOrNull?.activeMemberDeviceIds.length,
              version: peer.groups.firstOrNull?.membershipVersion,
              events: [
                for (final event in files.keys)
                  (
                    registered: peer.groupFileSession(event) != null,
                    state: peer.groupFileDownloadState(event),
                    verified: peer.groupFileVerifiedBytes(event),
                    failure: peer.groupFileError(event)?.runtimeType,
                  ),
              ],
              history: relay.storedEnvelopes
                  .where(
                    (e) =>
                        e.recipientDeviceId == peer.identity?.deviceId &&
                        e.kind == 'group_history',
                  )
                  .length,
              controls: relay.storedEnvelopes
                  .where(
                    (e) =>
                        e.recipientDeviceId == peer.identity?.deviceId &&
                        e.kind == 'group_file_part',
                  )
                  .length,
              parts: relay.pieces
                  .where((e) => e.recipientDeviceId == peer.identity?.deviceId)
                  .length,
              waits: [
                for (final kind in [
                  'Group file provider waiting',
                  'Group catch-up waiting',
                  'Group file frame',
                  'Group file announcement waiting',
                  'Group file authorization changed',
                ])
                  peer.recentDebugLog
                      .where((line) => line.contains(kind))
                      .length,
              ],
            ),
        ];
        fail('$phase, routes ${relay.routes.length}, peers $states');
      }

      var owner = await open('Owner', store: vault);
      final laptop = await open('Laptop');
      var older = await open('Device', store: olderVault);
      final sibling = await open('Phone');
      owner.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
      await _pairControllers(owner, laptop);
      await _pairControllers(owner, older);
      await _pairControllers(laptop, older);
      final created = await owner.createGroup(
        title: 'Mailbox',
        members: owner.contacts,
      );
      final groupId = created.groupId;
      final ownerId = owner.identity!.deviceId;
      final desk = laptop.identity!.deviceId;
      final old = older.identity!.deviceId;
      final initial = [owner, laptop, older];
      await pump(
        'initial membership',
        () => initial.every((p) => p.groups.isNotEmpty),
      );
      await laptop.createAccount(deviceName: 'Laptop');
      await pump(
        'account adoption',
        () => initial.every((p) => p.groups.single.memberAccounts.isNotEmpty),
      );
      await owner.setConfirmNewDevices(groupId, true);
      await pump(
        'confirmation required',
        () => initial.every((p) => p.groups.single.confirmNewDevices),
      );

      final qr = await sibling.startLinkAsNewDevice();
      await laptop.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            sibling.linkState == LinkState.compareCode &&
            laptop.linkState == LinkState.compareCode,
      );
      await sibling.confirmLinkCode();
      await laptop.confirmLinkCode();
      await _waitForIroh(() => sibling.linkState == LinkState.linked);
      final phone = sibling.identity!.deviceId;
      await pump(
        'new sibling awaiting review',
        () =>
            owner.groupAccountStatus(groupId)!.pendingDeviceIds.contains(phone),
      );
      expect(sibling.identity!.accountId, laptop.identity!.accountId);
      expect(owner.groups.single.hasActiveMember(phone), isFalse);
      expect(sibling.groups, isEmpty);
      final review = await owner.reviewAccountDevice(
        groupId: groupId,
        deviceId: phone,
      );
      await owner.decideReviewedAccountDevice(review, approve: true);
      await pump(
        'approved peer and its published relay route',
        () => active.every((p) {
          final group = p.groups.firstOrNull;
          final profile = group?.memberProfileFor(phone);
          return group != null &&
              group.memberDeviceIds.contains(phone) &&
              group.hasActiveMember(phone) &&
              profile != null &&
              profile.featureCapabilities.contains(
                ApplicationCapability.groupFileRelayV1,
              ) &&
              profile.routeHints.any(
                (hint) =>
                    hint.kind == PeerRouteKind.relay &&
                    (hint.host, hint.port, hint.protocol) ==
                        _M29RelayFiles.mailbox,
              );
        }),
      );
      final approved = await owner.currentSignedGroupForTesting(groupId);
      expect(
        approved!.memberAccounts.single.approvedDeviceIds,
        contains(phone),
      );
      expect(
        approved.activeMemberDeviceIds,
        unorderedEquals([ownerId, desk, old, phone]),
      );
      // The visible profile may have arrived before its full signed head.
      // Only move the group to the relay once all four have accepted it.
      for (final peer in active) {
        final head = await peer.currentSignedGroupForTesting(groupId);
        expect(head?.membershipVersion, approved.membershipVersion);
        expect(head?.hasActiveMember(phone), isTrue);
      }

      const mailbox = GlobalConnectivityPreferences(
        lanEnabled: false,
        cableLinksEnabled: false,
        irohRelayEnabled: false,
        transportPolicies: {
          TransportKind.conestRelay: TransportPolicy.automatic,
        },
      );
      for (final peer in active) {
        await peer.updateGlobalConnectivity(mailbox);
      }
      network.bridges.clear();
      network.groupFileHeaders.clear();
      relay
        ..reachableAddresses = {}
        ..strictLeases = true
        ..capture = true
        ..shouldFailStore = (host, port, protocol, to, envelope) =>
            (host, port, protocol) != _M29RelayFiles.mailbox;
      Future<String> share(int n) async {
        final bytes = Uint8List(300 * 1024 + 17);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = (i * 17 + n) & 255;
        }
        final file = await File('${root.path}/$n.bin').writeAsBytes(bytes);
        final id = await owner.publishGroupFile(
          groupId: groupId,
          path: file.path,
          fileName: '$n.bin',
          mimeType: 'application/octet-stream',
        );
        files[id] = bytes;
        return id;
      }

      bool complete(MessengerController peer, String id) =>
          peer.groupFileDownloadState(id) == GroupFileDownloadState.complete;
      Future<void> verify(MessengerController peer, String id) async {
        final bytes = files[id]!;
        expect(peer.groupFileVerifiedBytes(id), bytes.length);
        final path = peer.groupFilePathFor(id)!;
        expect(listEquals(await File(path).readAsBytes(), bytes), isTrue);
      }

      Iterable<RelayEnvelope> blocks(String recipient) =>
          relay.pieces.where((e) => e.recipientDeviceId == recipient);
      final joined = await share(1);
      await pump(
        'first relay file',
        () => active.every((p) => complete(p, joined)),
      );
      await verify(sibling, joined);
      await verify(older, joined);
      expect(blocks(phone).length, greaterThan(1));
      expect(blocks(old).length, greaterThan(1));
      expect(network.groupFileHeaders, isEmpty);
      expect(relay.routes, {_M29RelayFiles.mailbox});

      // Take one member offline. The laptop still sends signed device
      // updates but refuses this file, leaving a single possible seed.
      await close(older, olderVault);
      await laptop.updateGlobalConnectivity(
        mailbox.copyWith(
          contentRefusals: const ContentRefusals({
            TransportKind.conestRelay: {ContentClass.fileSmall},
          }),
        ),
      );
      relay.pieces.clear();
      final firstPart = Completer<void>();
      final release = Completer<void>();
      relay.storeGateFor = (envelope) {
        if (!firstPart.isCompleted &&
            envelope.senderDeviceId == ownerId &&
            envelope.recipientDeviceId == phone &&
            relay.pieces.contains(envelope)) {
          firstPart.complete();
          return release.future;
        }
        return null;
      };
      final stalled = await share(2);
      final serving = pump(
        'first part waiting at relay',
        () => firstPart.isCompleted,
      );
      try {
        await Future.any([serving, firstPart.future]);
        expect(firstPart.isCompleted, isTrue);
        expect(sibling.groupFileVerifiedBytes(stalled), 0);
        final provider = owner.groupFileSession(stalled)!.provider;
        expect(await provider.availability(phone), {0});
        // The relay is still processing the first part. Import the real
        // signed withdrawal now, before the next part can leave the sender.
        owner.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await laptop.revokeAccountDevice(phone);
        await owner.handleGroupDevicesForTesting(groupId, desk, {
          'lists': [laptop.accountDevices!.toJson()],
        });
        expect(owner.groups.single.memberDeviceIds, contains(phone));
        expect(owner.groups.single.hasActiveMember(phone), isFalse);
        expect(await provider.availability(phone), isEmpty);
        expect(await provider.readPiece(phone, 0), isNull);
        expect(await provider.availability(desk), {0});
      } finally {
        release.complete();
        await serving;
        relay.storeGateFor = null;
      }
      owner.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
      await owner.runOwnerWriterForTesting(groupId);
      await pump(
        'signed removal',
        () => [
          owner,
          laptop,
        ].every((p) => !p.groups.single.memberDeviceIds.contains(phone)),
      );
      expect(blocks(phone), hasLength(1));
      expect(sibling.groupFileVerifiedBytes(stalled), 0);
      expect(sibling.groupFilePathFor(stalled), isNull);
      expect(await sibling.groupFileSession(stalled)!.store.recover(), isEmpty);

      // Reopen both the encrypted owner vault and the attachment cache.
      // A revoked recipient must remain denied for the original event.
      await close(owner, vault);
      vault = openOwner();
      owner = await open('Owner', store: vault, restore: true);
      expect(owner.identity!.deviceId, ownerId);
      final head = await owner.currentSignedGroupForTesting(groupId);
      expect(head!.hasActiveMember(phone), isFalse);
      expect(head.hasActiveMember(desk), isTrue);
      owner.requestGroupHistoryCatchUp(groupId);
      await pump(
        'publisher cache recovery',
        () => owner.groupFileSession(stalled) != null,
      );
      final provider = owner.groupFileSession(stalled)!.provider;
      expect(await provider.readPiece(phone, 0), isNull);
      expect(
        listEquals(await provider.readPiece(desk, 0), files[stalled]),
        isTrue,
      );

      await laptop.updateGlobalConnectivity(mailbox);
      relay.pieces.clear();
      final after = await share(3);
      await pump('current member after restart', () => complete(laptop, after));
      await verify(laptop, after);
      expect(blocks(desk).length, greaterThan(1));
      expect(blocks(old), isEmpty);
      older = await open('Device', store: olderVault, restore: true);
      older.requestGroupHistoryCatchUp(groupId);
      await pump(
        'offline relay catch-up',
        () =>
            !older.groups.single.memberDeviceIds.contains(phone) &&
            complete(older, stalled) &&
            complete(older, after),
      );
      await verify(older, stalled);
      await verify(older, after);
      expect(blocks(old).length, greaterThan(1));
      expect(blocks(phone), isEmpty);
      expect(sibling.groupFileSession(after), isNull);
      expect(sibling.groupFilePathFor(stalled), isNull);
      expect(relay.routes, {_M29RelayFiles.mailbox});
      expect(network.groupFileHeaders, isEmpty);
      expect(relay.blobGets, 0);

      // Feed the actual journal received by the device-only peer to the
      // frozen pre-account implementation, including signed file proofs.
      final journal = await olderVault.openGroupHistory(groupId);
      final memberships =
          (await journal.readMembershipPage())
              .map(GroupMembershipRecord.fromEvent)
              .toList()
            ..sort((a, b) => a.proof.lamport.compareTo(b.proof.lamport));
      final legacy = LegacyGroupMembershipHistory(
        groupId: groupId,
        trustedOwner: created.memberProfileFor(ownerId)!,
      );
      for (final record in memberships) {
        legacyShapeCheck(record);
        expect(await legacy.import(record), GroupMembershipImport.accepted);
      }
      expect(legacy.current!.group.membershipVersion, head.membershipVersion);
      expect(legacy.current!.group.hasActiveMember(phone), isFalse);
      final events = await journal.readEvents(files.keys.toList());
      expect(events.map((e) => e.eventId), unorderedEquals(files.keys));
      for (final event in events) {
        expect(await legacy.canReceive(event, recipientDeviceId: old), isTrue);
        expect(
          await legacy.canForward(
            event,
            carrierDeviceId: desk,
            recipientDeviceId: old,
          ),
          isTrue,
        );
        expect(
          await legacy.canForward(
            event,
            carrierDeviceId: phone,
            recipientDeviceId: old,
          ),
          isFalse,
        );
      }
    },
  );
}
