part of 'messenger_controller_test.dart';

/// Hold only the deputy's new pinned list. Routine profile and receipt
/// writes can otherwise consume a barrier before the deputy signs.
class _HeldDeputyVault extends _MemoryVaultStore {
  String? revoked;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    final id = revoked;
    if (id != null &&
        !started.isCompleted &&
        snapshot.pinnedDeviceLists.any(
          (row) =>
              row['pinned'] == true &&
              AccountDeviceList.fromJson(row['list'])?.revoked.containsKey(id) ==
                  true,
        )) {
      started.complete();
      await release.future;
    }
    await super.save(snapshot);
  }
}

enum _LeaveWindow { commit, fail, crash, replay, reload }

class _HeldMemberLeaveVault extends _MemoryVaultStore {
  String? watch;
  final started = Completer<void>();
  final release = Completer<void>();
  bool refuse = false;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (!started.isCompleted &&
        snapshot.pendingGroupMembershipDeliveries.any(
          (row) => row.groupId == watch && row.reason == 'member_left',
        )) {
      started.complete();
      await release.future;
      if (refuse) throw const FileSystemException('Queue write interrupted');
    }
    await super.save(snapshot);
  }
}

/// Groups by account (M29) inside the controller.
void _groupAccountsControllerTests() {
  group('groups by account', () {
    Future<void> settle(
      List<MessengerController> controllers, {
      bool Function()? until,
      int rounds = 40,
    }) async {
      for (var round = 0; round < rounds; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        if (until?.call() ?? false) return;
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
    }

    test('a member that becomes an account is folded into the group by the '
        "owner's app, and the others follow", () async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      final carol = await _createController(
        relayClient: relay,
        displayName: 'Carol',
      );
      for (final c in [alice, bob, carol]) {
        addTearDown(c.dispose);
      }
      alice.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await _pairControllers(bob, carol);
      final group = await alice.createGroup(
        title: 'Account group',
        members: alice.contacts,
      );
      await settle(
        [alice, bob, carol],
        until: () =>
            bob.groups.any((g) => g.groupId == group.groupId) &&
            carol.groups.any((g) => g.groupId == group.groupId),
      );
      expect(bob.groups.any((g) => g.groupId == group.groupId), isTrue);
      GroupRecord of(MessengerController c) =>
          c.groups.firstWhere((g) => g.groupId == group.groupId);

      await bob.createAccount(deviceName: 'Bob phone');
      await settle(
        [alice, bob, carol],
        until: () =>
            of(alice).memberAccounts.isNotEmpty &&
            of(bob).memberAccounts.isNotEmpty &&
            of(carol).memberAccounts.isNotEmpty,
      );
      for (final c in [alice, bob, carol]) {
        final entry = of(c).memberAccounts.single;
        expect(entry.accountId, bob.identity!.accountId);
        expect(entry.role, GroupAccountRole.member);
        expect(of(c).hasActiveMember(bob.identity!.deviceId), isTrue);
      }
      // Still the same group and the same members.
      expect(of(carol).activeMemberDeviceIds, hasLength(3));
    });

    /// Alice owns a group with Bob and Carol; Bob made an account and linked
    /// a phone to it. Returns after the phone is a member everywhere.
    Future<
      ({
        MessengerController alice,
        MessengerController bob,
        MessengerController carol,
        MessengerController phone,
        String groupId,
        _FakeRelayClient relay,
        _InProcessIrohNetwork network,
      })
    >
    joinedPhone({
      DateTime Function()? aliceClock,
      bool settled = true,
      bool ownerWrites = true,
      Duration? deputyDelay,
      bool confirmFirst = false,
      VaultStore? aliceVault,
      VaultStore? bobVault,
      bool manageOwner = true,
    }) async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(
        String name, {
        DateTime Function()? clock,
      }) => _createController(
        relayClient: relay,
        displayName: name,
        vaultStore: switch (name) {
          'Alice' => aliceVault,
          'Bob' => bobVault,
          _ => null,
        },
        transportRegistryFactory: network.registry,
        nowProvider: clock,
      );
      final alice = await make('Alice', clock: aliceClock);
      final bob = await make('Bob');
      final carol = await make('Carol');
      final phone = await make('Bob phone');
      for (final c in [if (manageOwner) alice, bob, carol, phone]) {
        addTearDown(c.dispose);
      }
      if (deputyDelay != null) {
        bob.setDeputyDelayForTesting(deputyDelay);
        phone.setDeputyDelayForTesting(deputyDelay);
      }
      alice.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await _pairControllers(bob, carol);
      final group = await alice.createGroup(
        title: 'Account group',
        members: alice.contacts,
      );
      GroupRecord of(MessengerController c) =>
          c.groups.firstWhere((g) => g.groupId == group.groupId);
      bool has(MessengerController c) =>
          c.groups.any((g) => g.groupId == group.groupId);
      await settle([alice, bob, carol], until: () => has(bob) && has(carol));
      await bob.createAccount(deviceName: 'Bob laptop');
      await settle(
        [alice, bob, carol],
        until: () =>
            of(alice).memberAccounts.isNotEmpty &&
            of(carol).memberAccounts.isNotEmpty,
      );
      if (confirmFirst) {
        await alice.setConfirmNewDevices(group.groupId, true);
        await settle(
          [alice, bob, carol],
          until: () => of(carol).confirmNewDevices && of(bob).confirmNewDevices,
          rounds: 100,
        );
      }
      // From here the owner's app writes nothing more (a sibling stays one).
      if (!ownerWrites) {
        alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
      }
      final qr = await phone.startLinkAsNewDevice();
      await bob.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            bob.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await bob.confirmLinkCode();
      await _waitForIroh(() => phone.linkState == LinkState.linked);
      final phoneId = phone.identity!.deviceId;
      if (confirmFirst) {
        await settle(
          [alice, bob, carol, phone],
          until: () => alice
              .groupAccountStatus(group.groupId)!
              .pendingDeviceIds
              .contains(phoneId),
          rounds: 150,
        );
        return (
          alice: alice,
          bob: bob,
          carol: carol,
          phone: phone,
          groupId: group.groupId,
          relay: relay,
          network: network,
        );
      }
      if (!settled) {
        return (
          alice: alice,
          bob: bob,
          carol: carol,
          phone: phone,
          groupId: group.groupId,
          relay: relay,
          network: network,
        );
      }
      await settle(
        [alice, bob, carol, phone],
        until: () =>
            (ownerWrites
                ? of(alice).memberDeviceIds.contains(phoneId) &&
                      of(phone).memberDeviceIds.contains(phoneId)
                : of(alice).hasActiveMember(phoneId)) &&
            of(carol).hasActiveMember(phoneId),
      );
      return (
        alice: alice,
        bob: bob,
        carol: carol,
        phone: phone,
        groupId: group.groupId,
        relay: relay,
        network: network,
      );
    }

    test(
      'a second device of an account member joins by itself and posts '
      'in the group',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        expect(of(t.alice).hasActiveMember(phoneId), isTrue);
        expect(of(t.carol).hasActiveMember(phoneId), isTrue);
        // The owner pinned the new list: the signed record projects the phone.
        expect(of(t.alice).memberDeviceIds, contains(phoneId));
        expect(of(t.alice).memberAccounts.single.listVersion, 2);
        await t.phone.sendGroupMessage(groupId: t.groupId, body: 'from phone');
        bool got(MessengerController c) =>
            c.messagesForGroup(t.groupId).any((m) => m.body == 'from phone');
        await settle(all, until: () => got(t.carol) && got(t.alice));
        expect(got(t.carol), isTrue);
        expect(got(t.alice), isTrue);
      },
    );

    test(
      'a revoked device leaves the group at once and its later messages '
      'are refused',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        await t.bob.revokeAccountDevice(phoneId);
        await settle(
          all,
          until: () =>
              !of(t.alice).hasActiveMember(phoneId) &&
              !of(t.carol).hasActiveMember(phoneId) &&
              !of(t.alice).memberDeviceIds.contains(phoneId),
        );
        expect(of(t.alice).hasActiveMember(phoneId), isFalse);
        expect(of(t.carol).hasActiveMember(phoneId), isFalse);
        // The owner's app pinned the revocation and dropped the device.
        expect(of(t.alice).memberDeviceIds, isNot(contains(phoneId)));
        try {
          await t.phone.sendGroupMessage(groupId: t.groupId, body: 'after');
        } catch (_) {}
        await settle(all, rounds: 8);
        for (final c in [t.alice, t.carol]) {
          expect(
            c.messagesForGroup(t.groupId).any((m) => m.body == 'after'),
            isFalse,
          );
        }
      },
    );

    test(
      'when one device of a member account leaves, the whole account '
      'leaves, through a record by the owner',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        final bobId = t.bob.identity!.deviceId;
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        await t.phone.leaveGroup(t.groupId);
        await settle(
          all,
          until: () =>
              of(t.alice).memberAccounts.isEmpty &&
              !of(t.carol).hasActiveMember(bobId),
        );
        expect(of(t.alice).memberAccounts, isEmpty);
        for (final c in [t.alice, t.carol]) {
          expect(of(c).hasActiveMember(bobId), isFalse);
          expect(of(c).hasActiveMember(phoneId), isFalse);
        }
      },
    );

    test(
      'a message from a device whose list has not arrived is kept and '
      'shown when it does',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(settled: false);
        final all = [t.alice, t.bob, t.carol, t.phone];
        // Written at once, before the others have heard of the phone.
        await t.phone.sendGroupMessage(groupId: t.groupId, body: 'early');
        bool got(MessengerController c) =>
            c.messagesForGroup(t.groupId).any((m) => m.body == 'early');
        await settle(
          all,
          until: () => got(t.carol) && got(t.alice),
          rounds: 80,
        );
        expect(got(t.carol), isTrue);
        expect(got(t.alice), isTrue);
      },
    );

    test(
      'parked envelopes are bounded, expire, and only come from devices '
      'in groups with accounts',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        var offset = Duration.zero;
        final t = await joinedPhone(
          aliceClock: () => DateTime.now().add(offset),
        );
        RelayEnvelope from(String sender, String id, {int pad = 0}) =>
            RelayEnvelope(
              kind: 'group_message',
              messageId: id,
              conversationId: t.groupId,
              senderAccountId: 'acc-x',
              senderDeviceId: sender,
              recipientDeviceId: t.alice.identity!.deviceId,
              createdAt: DateTime.now().toUtc(),
              ciphertextBase64: 'A' * pad,
            );
        expect(
          t.alice.isUnknownSiblingForTesting(from('dev-unknown', 'm0')),
          isTrue,
        );
        expect(
          t.alice.isUnknownSiblingForTesting(
            from(t.carol.identity!.deviceId, 'm0'),
          ),
          isFalse,
        );
        // Too large: not kept.
        expect(
          t.alice.parkSiblingEnvelopeForTesting(
            from('dev-unknown', 'big', pad: 70 * 1024),
          ),
          isFalse,
        );
        for (var i = 0; i < 60; i++) {
          t.alice.parkSiblingEnvelopeForTesting(from('dev-unknown', 'm$i'));
        }
        expect(
          t.alice.parkedSiblingEnvelopesForTesting.length,
          lessThanOrEqualTo(32),
        );
        // The oldest went first.
        expect(
          t.alice.parkedSiblingEnvelopesForTesting.last.envelopeJson,
          contains('"m59"'),
        );
        // A day later they are gone with the next one kept.
        offset = const Duration(hours: 25);
        t.alice.parkSiblingEnvelopeForTesting(from('dev-unknown', 'late'));
        expect(t.alice.parkedSiblingEnvelopesForTesting, hasLength(1));

        // Three of these frames fit when counting code units. Only the
        // latest two fit once the multibyte header is charged correctly.
        final sender = '界' * 80;
        for (var i = 0; i < 3; i++) {
          final id = 'byte-$i';
          final pad = 43600 - jsonEncode(from(sender, id).toJson()).length;
          expect(
            t.alice.parkSiblingEnvelopeForTesting(from(sender, id, pad: pad)),
            isTrue,
          );
        }
        final pending = t.alice.parkedSiblingEnvelopesForTesting;
        expect(pending, hasLength(2));
        expect(pending.first.envelopeJson, contains('"byte-1"'));
        expect(pending.last.envelopeJson, contains('"byte-2"'));
      },
    );

    test(
      'parked envelopes are read again once their sender is a member',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final carolId = t.carol.identity!.deviceId;
        RelayEnvelope parked(String id, String account, String sender) =>
            RelayEnvelope(
              kind: 'group_message',
              messageId: id,
              conversationId: t.groupId,
              senderAccountId: account,
              senderDeviceId: sender,
              recipientDeviceId: t.alice.identity!.deviceId,
              createdAt: DateTime.now().toUtc(),
            );
        t.alice.parkSiblingEnvelopeForTesting(
          parked('parked-1', t.carol.identity!.accountId, carolId),
        );
        t.alice.parkSiblingEnvelopeForTesting(
          parked('parked-2', 'acc-x', 'dev-still-unknown'),
        );
        expect(t.alice.parkedSiblingEnvelopesForTesting, hasLength(2));
        t.alice.replaySiblingParkedForTesting(t.groupId);
        await t.alice.settleSiblingReplaysForTesting();
        // The member's is read again; the unknown device's stays for its list.
        final left = t.alice.parkedSiblingEnvelopesForTesting;
        expect(left, hasLength(1));
        expect(left.single.senderDeviceId, 'dev-still-unknown');
      },
    );

    test(
      'envelopes that become due while a replay runs are read in a second '
      'pass',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final carol = t.carol.identity!;
        RelayEnvelope parked(String id) => RelayEnvelope(
          kind: 'group_message',
          messageId: id,
          conversationId: t.groupId,
          senderAccountId: carol.accountId,
          senderDeviceId: carol.deviceId,
          recipientDeviceId: t.alice.identity!.deviceId,
          createdAt: DateTime.now().toUtc(),
        );
        t.alice.parkSiblingEnvelopeForTesting(parked('first'));
        t.alice.replaySiblingParkedForTesting(t.groupId);
        // A save during the first dispatch must still retain its frame.
        expect(t.alice.parkedSiblingEnvelopesForTesting, hasLength(1));
        // Parked while the first replay is running: its call returns early.
        t.alice.parkSiblingEnvelopeForTesting(parked('second'));
        t.alice.replaySiblingParkedForTesting(t.groupId);
        await t.alice.settleSiblingReplaysForTesting();
        expect(t.alice.parkedSiblingEnvelopesForTesting, isEmpty);
      },
    );

    test(
      'M29 parked group messages resume on flight release and keep LAN ingress',
      () async {
        // Capture the real wire rows without also delivering them through
        // background polling or an independent history catch-up.
        var captureOnly = false;
        final relay = _FakeRelayClient(
          shouldBlackholeStore: (_, _, _, _, row) =>
              captureOnly &&
              (row.kind == 'group_message' || row.kind == 'group_history'),
        );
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
        final group = await alice.createGroup(
          title: 'Competing routes',
          members: alice.contacts,
        );
        await bob.pollNow();
        captureOnly = true;
        final id = group.groupId;
        Future<RelayEnvelope> capture(String body) async {
          await bob.sendGroupMessage(groupId: id, body: body);
          final sent = bob
              .messagesForGroup(id)
              .singleWhere((m) => m.body == body);
          bool matches(RelayEnvelope e) =>
              e.messageId == sent.id &&
              e.kind == 'group_message' &&
              e.recipientDeviceId == alice.identity!.deviceId;
          await _waitForIroh(() => relay.storedEnvelopes.any(matches));
          return relay.storedEnvelopes.firstWhere(matches);
        }

        final first = await capture('already arriving');
        final entered = Completer<void>();
        final release = Completer<void>();
        alice.beforeGroupPublicationForTesting = () async {
          alice.beforeGroupPublicationForTesting = null;
          entered.complete();
          await release.future;
        };
        final publishing = alice.processEnvelopesForTesting([
          first,
        ], failOnProcessingError: true);
        await entered.future.timeout(const Duration(seconds: 5));
        try {
          expect(alice.parkSiblingEnvelopeForTesting(first), isTrue);
          alice.replaySiblingParkedForTesting(id);
          await alice.settleSiblingReplaysForTesting();
          expect(alice.parkedSiblingEnvelopesForTesting, hasLength(1));
        } finally {
          release.complete();
        }
        await publishing;
        await alice.settleSiblingReplaysForTesting();
        expect(alice.parkedSiblingEnvelopesForTesting, isEmpty);
        expect(
          alice.messagesForGroup(id).where((m) => m.id == first.messageId),
          hasLength(1),
        );

        final failed = await capture('interrupted');
        final lan = await capture('independent');
        expect(alice.messagesForGroup(id).map((m) => m.id), [first.messageId]);
        alice.beforeGroupPublicationForTesting = () async {
          alice.beforeGroupPublicationForTesting = null;
          throw StateError('Publication interrupted');
        };
        expect(alice.parkSiblingEnvelopeForTesting(failed), isTrue);
        expect(
          alice.parkSiblingEnvelopeForTesting(lan, lanIngress: true),
          isTrue,
        );
        final copy = HeldEnvelope.fromJson(
          alice.parkedSiblingEnvelopesForTesting.last.toJson(),
        );
        expect(copy.lanIngress, isTrue);
        expect(
          alice.parkedSiblingEnvelopesForTesting.first.envelopeJson,
          contains(failed.messageId),
        );
        alice.replaySiblingParkedForTesting(id);
        await alice.settleSiblingReplaysForTesting();
        expect(alice.beforeGroupPublicationForTesting, isNull);
        expect(
          alice.parkedSiblingEnvelopesForTesting.single.envelopeJson,
          contains(failed.messageId),
        );
        final received = alice
            .messagesForGroup(id)
            .singleWhere((m) => m.id == lan.messageId);
        expect(received.route, MessageRoute.lanDirect);
      },
    );

    test(
      'M29 startup replays admitted parked frames after reopening the vault',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final sender = t.carol.identity!;
        await owner.flushPendingChanges();
        for (final id in [sender.deviceId, 'not-admitted']) {
          owner.parkSiblingEnvelopeForTesting(
            RelayEnvelope(
              kind: 'group_message',
              messageId: 'wait-$id',
              conversationId: t.groupId,
              senderAccountId: sender.accountId,
              senderDeviceId: id,
              recipientDeviceId: owner.identity!.deviceId,
              createdAt: DateTime.now().toUtc(),
            ),
          );
        }
        final parked = owner.parkedSiblingEnvelopesForTesting;
        expect(parked, hasLength(2));
        await vault.save(
          (await vault.load()).copyWith(parkedSiblingEnvelopes: parked),
        );
        await owner.initialize();
        await owner.settleSiblingReplaysForTesting();
        expect(
          owner.parkedSiblingEnvelopesForTesting.single.senderDeviceId,
          'not-admitted',
        );
      },
    );

    // A linked but still unprojected phone has no feature flags until its
    // own announcement arrives. Supply that event before exercising retries.
    Future<void> phoneReadyForAnnouncements(
      MessengerController bob,
      String id,
      String phone,
    ) async {
      final profile = bob.groups.single.memberProfileFor(phone)!;
      const feature = ApplicationCapability.groupAccountsV1;
      if (!profile.featureCapabilities.contains(feature)) {
        await bob.handleGroupDevicesForTesting(id, phone, {
          'announce': profile
              .copyWith(
                featureCapabilities: [...profile.featureCapabilities, feature],
                featureCapabilityVersion: 1,
              )
              .toJson(),
        });
      }
      expect(
        bob.groups.single.memberProfileFor(phone)?.featureCapabilities,
        contains(feature),
      );
      await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
    }

    test(
      'M29 offline announcements resume with only the latest recipients',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
        );
        final bob = t.bob;
        final id = t.groupId;
        final others = [t.alice.identity!.deviceId, t.carol.identity!.deviceId];
        final phone = t.phone.identity!.deviceId;
        await phoneReadyForAnnouncements(bob, id, phone);
        bob.onConnectivityChanged(interfaceLabel: 'none');
        var offlineSends = 0;
        await bob.announceDeviceListForTesting(id, (_, _) async {
          offlineSends++;
        });
        expect(offlineSends, 0);
        expect(
          bob.waitingForDeviceListForTesting(id),
          unorderedEquals([...others, phone]),
        );
        await bob.revokeAccountDevice(phone);
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        expect(bob.waitingForDeviceListForTesting(id), unorderedEquals(others));
        bob.onConnectivityChanged(interfaceLabel: 'wifi');
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        expect(bob.waitingForDeviceListForTesting(id), isEmpty);
        final peers = [t.alice, t.carol];
        bool updated() =>
            peers.every((peer) => !peer.groups.single.hasActiveMember(phone));
        await settle(peers, until: updated, rounds: 100);
        expect(updated(), isTrue);
      },
    );

    test(
      'M29 an offline restart recovers an unpinned revocation',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        const parked = Duration(days: 1);
        final t = await joinedPhone(deputyDelay: parked);
        final bob = t.bob;
        final id = t.groupId;
        final owner = t.alice.identity!.deviceId;
        final phone = t.phone.identity!.deviceId;
        t.alice.setOwnerWriterDelayForTesting(parked);
        await bob.synchronizeGroupHistory(
          groupId: id,
          peerDeviceId: owner,
          passOn: false,
        );
        expect(bob.groups.single.memberDeviceIds, contains(phone));
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        bob.onConnectivityChanged(interfaceLabel: 'none');
        await bob.revokeAccountDevice(phone);
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        await bob.flushPendingChanges();
        await bob.initialize(requireUnlock: true);
        final restored = bob.groups.single;
        expect(restored.hasActiveMember(phone), isFalse);
        expect(restored.memberDeviceIds, contains(phone));
        expect(
          restored.accountOf(bob.identity!.deviceId)?.listVersion,
          lessThan(bob.accountDevices!.version),
        );
        expect(
          bob.waitingForDeviceListForTesting(id),
          unorderedEquals([owner, t.carol.identity!.deviceId]),
        );
        bob.onConnectivityChanged(interfaceLabel: 'wifi');
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        expect(bob.waitingForDeviceListForTesting(id), isEmpty);
        final peers = [t.alice, t.carol];
        bool updated() =>
            peers.every((peer) => !peer.groups.single.hasActiveMember(phone));
        await settle(peers, until: updated, rounds: 100);
        expect(updated(), isTrue);
      },
    );

    test(
      'M29 a reconnect during a failed announcement retries only that peer once',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final bob = t.bob;
        final id = t.groupId;
        final interrupted = t.alice.identity!.deviceId;
        final refused = t.carol.identity!.deviceId;
        final healthy = t.phone.identity!.deviceId;
        await phoneReadyForAnnouncements(bob, id, healthy);
        final attempts = <String, int>{};
        await bob.announceDeviceListForTesting(id, (peer, _) async {
          attempts[peer] = (attempts[peer] ?? 0) + 1;
          if (peer == interrupted) {
            if (attempts[peer] == 1) {
              bob.onConnectivityChanged(interfaceLabel: 'wifi');
            }
            throw TimeoutException('Unavailable');
          }
          if (peer == refused) throw NoAllowedRouteException('Disabled');
        });
        expect(attempts, {interrupted: 2, refused: 1, healthy: 1});
        expect(bob.waitingForDeviceListForTesting(id), isEmpty);
      },
    );

    test(
      'M29 a newer signed revocation supersedes a busy announcement',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
        );
        final bob = t.bob;
        final phone = t.phone.identity!.deviceId;
        final version = bob.accountDevices!.version;
        await _waitForIroh(
          () => !bob.announcingDeviceListForTesting(t.groupId),
        );
        final delivered = <(String, AccountDeviceList)>[];
        await bob.announceDeviceListForTesting(t.groupId, (to, payload) async {
          final list = AccountDeviceList.fromJson(
            (payload['lists'] as List).single,
          )!;
          delivered.add((to, list));
          if (delivered.length == 1) await bob.revokeAccountDevice(phone);
        });
        expect(delivered.first.$2.version, version);
        expect(
          delivered.skip(1).map((entry) => entry.$1),
          unorderedEquals([
            t.alice.identity!.deviceId,
            t.carol.identity!.deviceId,
          ]),
        );
        for (final (_, list) in delivered.skip(1)) {
          expect(list.version, version + 1);
          expect(list.revoked.containsKey(phone), isTrue);
        }
      },
    );

    test(
      'M29 a retired announcement cannot continue or release a new one',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final bob = t.bob;
        final id = t.groupId;
        await bob.flushPendingChanges();
        await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
        final entered = Completer<void>();
        final finish = Completer<void>();
        final next = Completer<void>();
        final release = Completer<void>();
        var attempts = 0;
        final old = bob.announceDeviceListForTesting(id, (_, _) async {
          if (++attempts == 1) {
            entered.complete();
            await finish.future;
          }
        });
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          await bob.initialize();
          await _waitForIroh(() => !bob.announcingDeviceListForTesting(id));
          final replacement = bob.announceDeviceListForTesting(id, (
            _,
            _,
          ) async {
            if (!next.isCompleted) next.complete();
            await release.future;
          });
          await next.future.timeout(const Duration(seconds: 5));
          finish.complete();
          await old;
          expect(attempts, 1);
          expect(bob.announcingDeviceListForTesting(id), isTrue);
          release.complete();
          await replacement;
          expect(bob.announcingDeviceListForTesting(id), isFalse);
        } finally {
          if (!finish.isCompleted) finish.complete();
          if (!release.isCompleted) release.complete();
        }
      },
    );

    test(
      'an announced profile is the sender\'s own, and one account cannot '
      'crowd the others out of the slots',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        Future<void> announce(
          MessengerController from,
          Map<String, Object?> profile,
        ) => t.alice.handleGroupDevicesForTesting(
          t.groupId,
          from.identity!.deviceId,
          {
            'version': 1,
            'groupId': t.groupId,
            'type': 'devices',
            'announce': profile,
          },
        );
        final carol = t.carol.identity!;
        final carolProfile = of(t.alice).memberProfileFor(carol.deviceId)!;
        final base = t.alice.groupAccountStateSizeForTesting;
        // Another account's id in a profile is not the sender's to announce.
        await announce(t.carol, {
          ...carolProfile.toJson(),
          'accountId': 'acc-victim',
        });
        expect(t.alice.groupAccountStateSizeForTesting, base);
        // Sixteen slots taken under Carol's account leave none for her own.
        for (var i = 0; i < 16; i++) {
          t.alice.noteSiblingAnnounceForTesting(
            t.groupId,
            GroupMemberProfile.fromJson({
              ...carolProfile.toJson(),
              'deviceId': 'dev-fake-$i',
            }),
            DateTime.now().toUtc(),
          );
        }
        final full = t.alice.groupAccountStateSizeForTesting;
        await announce(t.carol, carolProfile.toJson());
        expect(t.alice.groupAccountStateSizeForTesting, full);
      },
    );

    test(
      'announced profiles and pending upgrades expire',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        var offset = Duration.zero;
        final t = await joinedPhone(
          aliceClock: () => DateTime.now().add(offset),
        );
        final base = t.alice.groupAccountStateSizeForTesting;
        final profile = GroupMemberProfile(
          accountId: 'acc-z',
          deviceId: 'dev-z',
          displayName: 'z',
          bio: '',
          relayCapable: false,
          publicKeyBase64: '',
          routeHints: const [],
        );
        t.alice.noteSiblingAnnounceForTesting(
          t.groupId,
          profile,
          DateTime.now().toUtc(),
        );
        final account = await TestAccount.create('acc-q');
        final device = await TestDevice.create('dev-q', 'acc-q');
        t.alice.notePendingUpgradeForTesting(
          t.groupId,
          await account.upgrade(device),
          await account.list(1, [device]),
          DateTime.now().toUtc(),
        );
        expect(t.alice.pendingUpgradeCountForTesting(t.groupId), 1);
        offset = const Duration(days: 8);
        t.alice.expireGroupAccountStateForTesting();
        expect(t.alice.pendingUpgradeCountForTesting(t.groupId), 0);
        expect(
          t.alice.groupAccountStateSizeForTesting,
          lessThanOrEqualTo(base),
        );
      },
    );

    test(
      'resetting the identity clears the account state',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        t.alice.parkSiblingEnvelopeForTesting(
          RelayEnvelope(
            kind: 'group_message',
            messageId: 'p',
            conversationId: t.groupId,
            senderAccountId: 'a',
            senderDeviceId: 'dev-unknown',
            recipientDeviceId: t.alice.identity!.deviceId,
            createdAt: DateTime.now().toUtc(),
          ),
        );
        expect(t.alice.groupAccountStateSizeForTesting, greaterThan(0));
        await t.alice.resetIdentity();
        expect(t.alice.groupAccountStateSizeForTesting, 0);
        expect(t.alice.parkedSiblingEnvelopesForTesting, isEmpty);
        expect(t.alice.groups, isEmpty);
      },
    );

    test(
      'any device of an account edits, deletes and reacts for the account',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        ChatMessage? find(MessengerController c, String body) => c
            .messagesForGroup(t.groupId)
            .where((m) => m.body == body)
            .firstOrNull;
        await t.bob.sendGroupMessage(groupId: t.groupId, body: 'hello');
        await settle(
          all,
          until: () =>
              find(t.phone, 'hello') != null && find(t.carol, 'hello') != null,
        );
        final onPhone = find(t.phone, 'hello')!;
        // The phone edits what the laptop wrote (once its signed copy is
        // here).
        for (var attempt = 0; attempt < 20; attempt++) {
          try {
            await t.phone.changeGroupMessage(
              groupId: t.groupId,
              messageId: onPhone.id,
              body: 'edited on the phone',
            );
            break;
          } on StateError {
            await settle(all, rounds: 3);
          }
        }
        await settle(
          all,
          until: () => find(t.carol, 'edited on the phone') != null,
        );
        expect(find(t.carol, 'edited on the phone'), isNotNull);
        expect(find(t.bob, 'edited on the phone'), isNotNull);
        // Reactions count once per account: the phone sets it, the laptop's
        // toggle takes it back.
        final id = find(t.carol, 'edited on the phone')!.id;
        await t.phone.toggleGroupReaction(
          groupId: t.groupId,
          messageId: id,
          emoji: '+',
        );
        await settle(
          all,
          until: () =>
              find(t.carol, 'edited on the phone')!.reactions['+']?.length == 1,
          rounds: 250,
        );
        expect(
          find(t.carol, 'edited on the phone')!.reactions['+'],
          hasLength(1),
        );
        await t.bob.toggleGroupReaction(
          groupId: t.groupId,
          messageId: id,
          emoji: '+',
        );
        await settle(
          all,
          until: () =>
              (find(t.carol, 'edited on the phone')!.reactions['+'] ?? {})
                  .isEmpty,
        );
        expect(
          find(t.carol, 'edited on the phone')!.reactions['+'] ?? {},
          isEmpty,
        );
        // And deletes.
        await t.phone.changeGroupMessage(
          groupId: t.groupId,
          messageId: onPhone.id,
          delete: true,
        );
        await settle(
          all,
          until: () => find(t.carol, 'edited on the phone') == null,
          rounds: 250,
        );
        expect(find(t.carol, 'edited on the phone'), isNull);
      },
    );

    test(
      'a deletion by a device of an account stays after the account leaves, '
      'for a member who reads the history later',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        ChatMessage? find(MessengerController c, String body) => c
            .messagesForGroup(t.groupId)
            .where((m) => m.body == body && !m.deleted)
            .firstOrNull;
        await t.bob.sendGroupMessage(groupId: t.groupId, body: 'doomed');
        await t.bob.sendGroupMessage(groupId: t.groupId, body: 'kept');
        await settle(
          all,
          until: () =>
              find(t.phone, 'doomed') != null && find(t.carol, 'kept') != null,
        );
        final onPhone = find(t.phone, 'doomed')!;
        for (var attempt = 0; attempt < 20; attempt++) {
          try {
            await t.phone.changeGroupMessage(
              groupId: t.groupId,
              messageId: onPhone.id,
              delete: true,
            );
            break;
          } on StateError {
            await settle(all, rounds: 3);
          }
        }
        await settle(
          all,
          until: () => find(t.carol, 'doomed') == null,
          rounds: 250,
        );
        expect(find(t.carol, 'doomed'), isNull);
        // The account leaves the group.
        final bobId = t.bob.identity!.deviceId;
        await t.bob.leaveGroup(t.groupId);
        await settle(
          all,
          until: () => !of(t.carol).hasActiveMember(bobId),
          rounds: 250,
        );
        expect(of(t.carol).memberAccounts, isEmpty);
        // Dave joins afterwards and reads the retained history.
        final dave = await _createController(
          relayClient: t.relay,
          displayName: 'Dave',
          transportRegistryFactory: t.network.registry,
        );
        addTearDown(dave.dispose);
        await _pairControllers(t.alice, dave);
        await t.alice.addGroupMembers(
          groupId: t.groupId,
          members: [
            t.alice.contacts.firstWhere(
              (c) => c.deviceId == dave.identity!.deviceId,
            ),
          ],
        );
        await settle(
          [t.alice, t.carol, dave],
          until: () => find(dave, 'kept') != null,
          rounds: 300,
        );
        expect(find(dave, 'kept'), isNotNull);
        expect(find(dave, 'doomed'), isNull);
      },
    );

    for (final legacyEndpoint in [false, true]) {
      test(
        'M29 an interrupted group invitation resumes from the vault only for its original pairing legacyEndpoint=$legacyEndpoint',
        timeout: const Timeout(Duration(minutes: 3)),
        () async {
          final t = await joinedPhone(ownerWrites: false);
          final id = t.groupId;
          final vault = _MemoryVaultStore();
          final dave = await _createController(
            relayClient: t.relay,
            vaultStore: vault,
            displayName: 'Dave',
            transportRegistryFactory: t.network.registry,
          );
          addTearDown(dave.dispose);
          await _pairControllers(t.alice, dave);
          final recipient = dave.identity!.deviceId;
          final issuer = t.alice.identity!.deviceId;
          final requests = <String>{};
          var hold = true;
          bool intercept(RelayEnvelope envelope) {
            if (envelope.conversationId != id) return false;
            // Membership retries cannot provide a second invitation.
            if (envelope.kind == 'group_membership' &&
                envelope.recipientDeviceId == recipient &&
                requests.isNotEmpty) {
              return true;
            }
            if (envelope.kind != 'group_history' ||
                envelope.senderDeviceId != recipient ||
                envelope.recipientDeviceId != issuer) {
              return false;
            }
            requests.add(envelope.messageId);
            return hold;
          }

          t.network.holdEnvelope = (envelope) async => intercept(envelope);
          t.relay.shouldFailStore = (_, _, _, _, envelope) => intercept(envelope);
          await t.alice.addGroupMembers(
            groupId: id,
            members: [
              t.alice.contacts.firstWhere((peer) => peer.deviceId == recipient),
            ],
          );
          await dave.pollNow();
          await _waitForIroh(() => requests.isNotEmpty);
          expect(dave.groups, isEmpty);
          await dave.flushPendingChanges();
          final checkpoint = VaultSnapshot.fromJson(
            jsonDecode(jsonEncode(vault._snapshot.toJson()))
                as Map<String, dynamic>,
          );
          final pull = checkpoint.pendingGroupPulls.single;
          expect(pull['group'], id);
          expect(pull['issuer'], issuer);
          expect(pull['ownerIroh'], t.alice.identity!.irohEndpointId);
          final interrupted = requests.length;

          vault._snapshot = checkpoint.copyWith(
            pendingGroupPulls: [
              {...pull, 'pairing': 'another pairing'},
            ],
          );
          await dave.initialize();
          await dave.saveForUpdate();
          expect(dave.groups, isEmpty);
          expect(vault._snapshot.pendingGroupPulls, isEmpty);
          expect(requests, hasLength(interrupted));

          vault._snapshot = legacyEndpoint
              ? checkpoint.copyWith(pendingGroupPulls: [
                  Map<String,dynamic>.of(pull)..remove('ownerIroh'),
                ])
              : checkpoint;
          hold = false;
          await dave.initialize();
          for (var i = 0; i < 180 && dave.groups.isEmpty; i++) {
            await dave.pollNow();
            await t.alice.pollNow();
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          expect(requests.length, greaterThan(interrupted));
          final admitted = await dave.currentSignedGroupForTesting(id);
          expect(admitted, isNotNull, reason:
              'Invitation recovery did not produce signed membership. '
              'groups=${dave.groups.length} '
              'pending=${vault._snapshot.pendingGroupPulls.length} '
              'log=${dave.recentDebugLog.join(" | ")}');
          expect(admitted!.hasActiveMember(recipient), isTrue);
          expect(admitted.ownerDeviceId, issuer);
          expect(dave.groups.single.title, t.alice.groups.single.title);
          await dave.saveForUpdate();
          expect(vault._snapshot.pendingGroupPulls, isEmpty);
        },
      );
    }

    test(
      'admin edits of a group with an account member stay signed: adding, '
      'role changes and removal, and a refused record is never stored',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final dave = await _createController(
          relayClient: t.relay,
          displayName: 'Dave',
          transportRegistryFactory: t.network.registry,
        );
        addTearDown(dave.dispose);
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final bobId = t.bob.identity!.deviceId;
        final phoneId = t.phone.identity!.deviceId;
        // A refused record (it adds a member with no identity) is not stored.
        final head = of(t.alice);
        final bad = head.signedView.copyWith(
          memberDeviceIds: [...head.memberDeviceIds, 'dev-nobody'],
          membershipVersion: head.membershipVersion + 1,
        );
        await expectLater(
          t.alice.commitGroupChangeForTesting(bad),
          throwsA(anything),
        );
        expect(of(t.alice).membershipVersion, head.membershipVersion);
        // A device-only member joins while the account's sibling is in the group.
        await _pairControllers(t.alice, dave);
        await t.alice.addGroupMembers(
          groupId: t.groupId,
          members: [
            t.alice.contacts.firstWhere(
              (c) => c.deviceId == dave.identity!.deviceId,
            ),
          ],
        );
        expect(of(t.alice).hasActiveMember(dave.identity!.deviceId), isTrue);
        // The invitee has no history yet: it believes the group once the
        // signed records back to the root, pulled from the sender, check out.
        await settle(
          [t.alice, t.bob, t.carol, t.phone, dave],
          until: () => dave.groups.any((g) => g.groupId == t.groupId),
          rounds: 200,
        );
        final joined = dave.groups.firstWhere((g) => g.groupId == t.groupId);
        expect(joined.memberAccounts, isNotEmpty);
        expect(joined.hasActiveMember(dave.identity!.deviceId), isTrue);
        // The owner can still sign: the account (with its sibling) gets a
        // role, then loses it, then is removed.
        await t.alice.setGroupMemberRole(
          groupId: t.groupId,
          memberDeviceId: bobId,
          role: GroupMemberRole.moderator,
        );
        expect(
          of(t.alice).memberAccounts.single.role,
          GroupAccountRole.moderator,
        );
        expect(of(t.alice).roleFor(bobId), GroupMemberRole.moderator);
        // The sibling is not in the signed projection yet: member powers.
        expect(of(t.alice).roleFor(phoneId), GroupMemberRole.member);
        await t.alice.setGroupMemberRole(
          groupId: t.groupId,
          memberDeviceId: bobId,
          role: GroupMemberRole.member,
        );
        expect(of(t.alice).memberAccounts.single.role, GroupAccountRole.member);
        await t.alice.removeGroupMember(
          groupId: t.groupId,
          memberDeviceId: phoneId,
        );
        expect(of(t.alice).memberAccounts, isEmpty);
        expect(of(t.alice).hasActiveMember(bobId), isFalse);
        expect(of(t.alice).hasActiveMember(phoneId), isFalse);
      },
    );

    test(
      'M29 an offline linked owner is succeeded by its projected admin',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(deputyDelay: const Duration(days: 1));
        final id = t.groupId;
        final phone = t.phone.identity!.deviceId;
        final desk = t.bob.identity!.deviceId;
        final alice = t.alice.identity!.deviceId;
        final carol = t.carol.identity!.deviceId;
        final peers = [t.alice, t.bob, t.carol];
        // The account founder cannot itself be revoked. Seed a signed
        // transfer to its linked phone, then leave that phone offline.
        final endpoint = t.phone.identity!.irohEndpointId!;
        t.relay.shouldFailStore = (_, _, _, target, _) => target == phone;
        for (final peer in peers) {
          final other = peer.identity!.irohEndpointId!;
          t.network.blockedPairs
            ..add((other, endpoint))
            ..add((endpoint, other));
        }
        final signed = (await t.alice.currentSignedGroupForTesting(id))!;
        expect(signed.memberDeviceIds, contains(phone));
        final delegated = await t.alice.commitGroupChangeForTesting(
          signed.copyWith(
            ownerDeviceId: phone,
            adminDeviceIds: [desk],
            memberAccounts: [
              signed.memberAccounts.single.copyWith(role: GroupAccountRole.owner),
            ],
            membershipVersion: signed.membershipVersion + 1,
            updatedAt: DateTime.now().toUtc(),
          ),
        );
        for (final peer in [t.bob, t.carol]) {
          await peer.synchronizeGroupHistory(
            groupId: id,
            peerDeviceId: alice,
            passOn: false,
          );
          expect(peer.groups.single.ownerDeviceId, phone);
          expect(peer.groups.single.roleFor(desk), GroupMemberRole.admin);
        }
        await t.bob.revokeAccountDevice(phone);
        await settle(
          peers,
          until: () => !t.bob.groups.single.hasActiveMember(phone),
        );
        expect(t.bob.groups.single.hasActiveMember(phone), isFalse);
        expect(t.bob.groups.single.ownerDeviceId, phone);
        await t.bob.runDeputyForTesting(id);
        await settle(
          peers,
          until: () => peers.every((p) => p.groups.single.ownerDeviceId == desk),
          rounds: 150,
        );
        for (final peer in peers) {
          final head = (await peer.currentSignedGroupForTesting(id))!;
          expect(head.membershipVersion, delegated.membershipVersion + 1);
          expect(head.ownerDeviceId, desk);
          expect(head.activeMemberDeviceIds, unorderedEquals([desk, alice, carol]));
          expect(head.adminDeviceIds, isEmpty);
          expect(head.memberAccounts.single.role, GroupAccountRole.owner);
          expect(head.memberProfileFor(phone), isNull);
          expect(await peer.hasMembershipConflictForTesting(id), isFalse);
        }
        await t.bob.setGroupMemberRole(
          groupId: id,
          memberDeviceId: carol,
          role: GroupMemberRole.moderator,
        );
        await settle(
          peers,
          until: () => peers.every(
            (p) => p.groups.single.roleFor(carol) == GroupMemberRole.moderator,
          ),
          rounds: 100,
        );
        for (final peer in peers) {
          expect(peer.groups.single.roleFor(carol), GroupMemberRole.moderator);
          expect(peer.groups.single.hasActiveMember(phone), isFalse);
        }
        // A new member learns the original signed root through the
        // accepted successor, even with no direct route to the founder.
        final dave = await _createController(
          relayClient: t.relay,
          displayName: 'Dave',
          transportRegistryFactory: t.network.registry,
        );
        addTearDown(dave.dispose);
        await _pairControllers(t.bob, dave);
        final recipient = dave.identity!.deviceId;
        var hold = true;
        final requests = <String>{};
        bool loseProofRequest(RelayEnvelope envelope) {
          if (envelope.senderDeviceId != recipient ||
              envelope.recipientDeviceId != desk ||
              envelope.kind != 'group_history' ||
              envelope.conversationId != id) {
            return false;
          }
          requests.add(envelope.messageId);
          return hold;
        }

        t.network.holdEnvelope = (envelope) async => loseProofRequest(envelope);
        t.relay.shouldFailStore = (_, _, _, target, envelope) =>
            target == phone || loseProofRequest(envelope);
        await t.bob.addGroupMembers(
          groupId: id,
          members: [
            t.bob.contacts.firstWhere(
              (contact) => contact.deviceId == recipient,
            ),
          ],
        );
        await dave.pollNow();
        await _waitForIroh(() => requests.isNotEmpty);
        expect(dave.groups, isEmpty);
        final interrupted = requests.length;
        hold = false;
        // The sender does not issue another invitation. The route change
        // retires the unanswered request and resumes the same signed pull.
        dave.onConnectivityChanged(interfaceLabel: 'wifi');
        for (var i = 0; i < 180 && dave.groups.isEmpty; i++) {
          await dave.pollNow();
          await t.bob.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
        expect(requests.length, greaterThan(interrupted));
        final received = (await dave.currentSignedGroupForTesting(id))!;
        expect(received.ownerDeviceId, desk);
        expect(received.hasActiveMember(recipient), isTrue);
        expect(received.hasActiveMember(phone), isFalse);
        expect(
          received.membershipVersion,
          t.bob.groups.single.membershipVersion,
        );
      },
    );

    test(
      'M29 owner retries a device addition interrupted by a local profile edit',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final owner = t.alice;
        final local = owner.identity!.deviceId;
        final phone = t.phone.identity!.deviceId;
        final id = t.groupId;
        final before = (await owner.currentSignedGroupForTesting(id))!;
        expect(before.memberDeviceIds, isNot(contains(phone)));
        expect(owner.groups.single.hasActiveMember(phone), isTrue);
        // No subsequent list or contact publication can trigger a retry.
        t.network.holdEnvelope = (envelope) async =>
            envelope.recipientDeviceId == local;
        t.relay.shouldFailStore = (_, _, _, target, _) => target == local;
        owner.setOwnerWriterDelayForTesting(const Duration(milliseconds: 100));
        const name = 'Owner after linking';
        final turn = owner.runOwnerWriterForTesting(id);
        final edit = owner.updateDisplayName(name);
        expect(owner.identity!.displayName, name);
        await Future.wait([turn, edit]);
        await _waitForIroh(
          () => owner.groups.single.memberDeviceIds.contains(phone),
          reason: 'The owner lost the interrupted linked-device addition.',
        );
        final head = (await owner.currentSignedGroupForTesting(id))!;
        expect(head.membershipVersion, before.membershipVersion + 1);
        expect(head.memberProfileFor(local)!.displayName, name);
        expect(head.memberDeviceIds, contains(phone));
        expect(
          head.memberAccounts.single.listVersion,
          t.bob.accountDevices!.version,
        );
      },
    );

    test(
      'M29 deputy retries a revocation interrupted by a local profile edit',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _HeldDeputyVault();
        final t = await joinedPhone(
          deputyDelay: const Duration(milliseconds: 100),
          bobVault: vault,
        );
        final id = t.groupId;
        final bob = t.bob;
        final desk = bob.identity!.deviceId;
        final phone = t.phone.identity!.deviceId;
        final before = (await bob.currentSignedGroupForTesting(id))!;
        expect(before.hasActiveMember(phone), isTrue);
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        t.network.holdEnvelope = (envelope) async =>
            envelope.recipientDeviceId == desk;
        t.relay.shouldFailStore = (_, _, _, target, _) => target == desk;
        vault.revoked = phone;
        await bob.revokeAccountDevice(phone);
        const name = 'Bob after revocation';
        final Future<void> edit;
        try {
          await vault.started.future.timeout(const Duration(seconds: 5));
          edit = bob.updateDisplayName(name);
          expect(bob.identity!.displayName, name);
          expect(bob.groups.single.membershipVersion, before.membershipVersion);
        } finally {
          vault.release.complete();
        }
        await edit;
        await _waitForIroh(
          () => bob.groups.single.membershipVersion > before.membershipVersion,
          reason: 'The deputy lost the interrupted revocation.',
        );
        final head = (await bob.currentSignedGroupForTesting(id))!;
        expect(head.membershipVersion, before.membershipVersion + 1);
        expect(head.memberProfileFor(desk)!.displayName, name);
        expect(head.hasActiveMember(phone), isFalse);
        expect(head.memberAccounts.single.listVersion, bob.accountDevices!.version);
        expect(await bob.hasMembershipConflictForTesting(id), isFalse);
      },
    );

    test(
      'a sibling pins the revocation of its own account when the owner is '
      'away',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(
          deputyDelay: const Duration(milliseconds: 50),
        );
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        expect(of(t.alice).memberDeviceIds, contains(phoneId));
        // The owner's app writes nothing from here; the laptop steps in.
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await t.bob.revokeAccountDevice(phoneId);
        await settle(
          all,
          until: () =>
              !of(t.alice).memberDeviceIds.contains(phoneId) &&
              !of(t.carol).memberDeviceIds.contains(phoneId),
          rounds: 200,
        );
        expect(of(t.alice).memberDeviceIds, isNot(contains(phoneId)));
        expect(of(t.carol).hasActiveMember(phoneId), isFalse);
        expect(of(t.alice).membershipVersion, greaterThan(3));
      },
    );

    test(
      'a sibling and the owner write at once: the owner merges the fork and '
      'the group keeps working',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(deputyDelay: const Duration(days: 1));
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await t.bob.revokeAccountDevice(phoneId);
        // Both know the revocation; neither has written a record for it.
        await settle(
          all,
          until: () =>
              !of(t.alice).hasActiveMember(phoneId) &&
              !of(t.bob).hasActiveMember(phoneId),
          rounds: 200,
        );
        expect(of(t.alice).memberDeviceIds, contains(phoneId));
        final base = of(t.alice).membershipVersion;
        expect(of(t.bob).membershipVersion, base);
        // Neither reaches the other while both sign.
        final alicePoint = t.alice.identity!.irohEndpointId!;
        final bobPoint = t.bob.identity!.irohEndpointId!;
        t.network.blockedPairs
          ..add((alicePoint, bobPoint))
          ..add((bobPoint, alicePoint));
        t.alice.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
        await t.alice.runOwnerWriterForTesting(t.groupId);
        await t.bob.runDeputyForTesting(t.groupId);
        expect(of(t.alice).membershipVersion, base + 1);
        expect(of(t.bob).membershipVersion, base + 1);
        // They meet again: two records on one parent. The owner resolves it.
        t.network.blockedPairs.clear();
        await settle(
          all,
          until: () =>
              of(t.alice).membershipVersion == base + 2 &&
              of(t.bob).membershipVersion == base + 2 &&
              of(t.carol).membershipVersion == base + 2,
          rounds: 300,
        );
        for (final c in [t.alice, t.bob, t.carol]) {
          expect(of(c).membershipVersion, base + 2);
          expect(of(c).memberDeviceIds, isNot(contains(phoneId)));
        }
        // Group traffic flows again.
        await t.carol.sendGroupMessage(groupId: t.groupId, body: 'after fork');
        bool got(MessengerController c) =>
            c.messagesForGroup(t.groupId).any((m) => m.body == 'after fork');
        await settle(all, until: () => got(t.alice) && got(t.bob), rounds: 100);
        expect(got(t.alice), isTrue);
        expect(got(t.bob), isTrue);
      },
    );

    test(
      'a leave that arrives while the group is forked is recorded after the '
      'merge, and merges are rate limited',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(deputyDelay: const Duration(days: 1));
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        final carolId = t.carol.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await t.bob.revokeAccountDevice(phoneId);
        await settle(
          all,
          until: () =>
              !of(t.alice).hasActiveMember(phoneId) &&
              !of(t.bob).hasActiveMember(phoneId),
          rounds: 200,
        );
        final base = of(t.alice).membershipVersion;
        final alicePoint = t.alice.identity!.irohEndpointId!;
        final bobPoint = t.bob.identity!.irohEndpointId!;
        t.network.blockedPairs
          ..add((alicePoint, bobPoint))
          ..add((bobPoint, alicePoint));
        t.alice.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
        await t.alice.runOwnerWriterForTesting(t.groupId);
        await t.bob.runDeputyForTesting(t.groupId);
        // The owner's app is slow to act: a day until its writer runs.
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        t.network.blockedPairs.clear();
        for (var i = 0; i < 100; i++) {
          if (await t.alice.hasMembershipConflictForTesting(t.groupId)) break;
          await settle(all, rounds: 2);
        }
        expect(
          await t.alice.hasMembershipConflictForTesting(t.groupId),
          isTrue,
        );
        final split = t.alice.groupAccountStatus(t.groupId)!;
        expect(split.membershipConflict, isTrue);
        expect(identical(t.alice.groupAccountStatus(t.groupId), split), isTrue);
        // Carol leaves in the middle of the fork.
        await t.carol.leaveGroup(t.groupId);
        await settle(
          all,
          until: () => !of(t.alice).hasActiveMember(carolId),
          rounds: 200,
        );
        expect(of(t.alice).hasActiveMember(carolId), isFalse);
        expect(
          await t.alice.hasMembershipConflictForTesting(t.groupId),
          isFalse,
        );
        expect(t.alice.groupAccountStatus(t.groupId)!.membershipConflict, isFalse);
        // Merge, then the leave: two records on the two heads.
        expect(of(t.alice).membershipVersion, base + 3);
        // A second merge within the window waits; the first one did not.
        expect(t.alice.mergeDueForTesting('another-group'), isTrue);
        expect(t.alice.mergeDueForTesting('another-group'), isFalse);
      },
    );

    test(
      'a stolen admin phone admits a thief device and is revoked: the owner\'s '
      'record for the revocation takes the thief device out too',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        final bobId = t.bob.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final dave = await _createController(
          relayClient: t.relay,
          displayName: 'Thief device',
          transportRegistryFactory: t.network.registry,
        );
        addTearDown(dave.dispose);
        final daveId = dave.identity!.deviceId;
        // Bob's account is an admin account: his phone can add members.
        await t.alice.setGroupMemberRole(
          groupId: t.groupId,
          memberDeviceId: bobId,
          role: GroupMemberRole.admin,
        );
        await settle(
          all,
          until: () => of(t.phone).roleFor(phoneId) == GroupMemberRole.admin,
          rounds: 200,
        );
        expect(of(t.phone).roleFor(phoneId), GroupMemberRole.admin);
        await _pairControllers(t.phone, dave);
        // The thief adds a device. The laptop does not hear of it.
        await t.phone.addGroupMembers(
          groupId: t.groupId,
          members: [t.phone.contacts.firstWhere((c) => c.deviceId == daveId)],
        );
        await settle(
          [t.alice, t.carol, t.phone, dave],
          until: () => of(t.alice).hasActiveMember(daveId),
          rounds: 200,
        );
        expect(of(t.alice).hasActiveMember(daveId), isTrue);
        // The laptop revokes the phone; the owner pins it.
        await t.bob.revokeAccountDevice(phoneId);
        await settle(
          all,
          until: () =>
              !of(t.alice).memberDeviceIds.contains(phoneId) &&
              !of(t.alice).hasActiveMember(daveId),
          rounds: 250,
        );
        expect(of(t.alice).memberDeviceIds, isNot(contains(phoneId)));
        expect(of(t.alice).hasActiveMember(daveId), isFalse);
        expect(of(t.carol).hasActiveMember(daveId), isFalse);
        expect(of(t.alice).hasActiveMember(bobId), isTrue);
      },
    );

    test(
      'a candidate at the head\'s version that is not the head is refused, '
      'the head itself is accepted',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final head = of(t.alice);
        // The same members and entries: nothing to sign, nothing changes.
        await t.alice.commitGroupChangeForTesting(head.signedView);
        expect(of(t.alice).membershipVersion, head.membershipVersion);
        // Another record at that version is not the head, and is not stored.
        await expectLater(
          t.alice.commitGroupChangeForTesting(
            head.signedView.copyWith(title: 'Not what was signed'),
          ),
          throwsA(isA<StateError>()),
        );
        expect(of(t.alice).title, head.title);
      },
    );

    test(
      'a device-only member\'s leave in a group with accounts is signed by the '
      'owner at the next version, whatever number the leaver claims',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final all = [t.alice, t.bob, t.carol, t.phone];
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final carolId = t.carol.identity!.deviceId;
        final base = of(t.alice).membershipVersion;
        // Carol leaves, claiming a version far ahead of the signed head.
        await t.carol.sendGroupLeaveForTesting(
          of(t.carol).copyWith(
            removedDeviceIds: [...of(t.carol).removedDeviceIds, carolId],
            membershipVersion: base + 90,
          ),
        );
        await settle(
          all,
          until: () =>
              !of(t.alice).hasActiveMember(carolId) &&
              !of(t.bob).hasActiveMember(carolId),
          rounds: 100,
        );
        expect(of(t.alice).hasActiveMember(carolId), isFalse);
        // One record, one version up: the number the leaver gave is not used.
        expect(of(t.alice).membershipVersion, base + 1);
        // The group still moves: the owner's next record is accepted.
        await t.alice.setGroupMemberRole(
          groupId: t.groupId,
          memberDeviceId: t.bob.identity!.deviceId,
          role: GroupMemberRole.moderator,
        );
        expect(of(t.alice).membershipVersion, base + 2);
        await settle(
          all,
          until: () => of(t.bob).membershipVersion == base + 2,
          rounds: 100,
        );
        expect(of(t.bob).membershipVersion, base + 2);
        expect(of(t.bob).hasActiveMember(carolId), isFalse);
      },
    );

    Future<void> checkLeaveQueue(_LeaveWindow window) async {
      final crash =
          window == _LeaveWindow.crash || window == _LeaveWindow.replay;
      final refuse = window == _LeaveWindow.fail || crash;
      final vault = _HeldMemberLeaveVault()..refuse = refuse;
      final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
      final id = t.groupId;
      final owner = t.alice.identity!.deviceId;
      final member = t.carol.identity!.deviceId;
      final handoff = Completer<RelayEnvelope>();
      final network = Completer<void>();
      RelayEnvelope? leave;
      bool capture(RelayEnvelope envelope) {
        if (envelope.kind != 'group_leave' ||
            envelope.conversationId != id ||
            envelope.recipientDeviceId != owner) {
          return false;
        }
        leave ??= envelope;
        return true;
      }

      Future<void>? hold(RelayEnvelope envelope) {
        if (envelope.kind != 'group_membership' ||
            envelope.conversationId != id ||
            envelope.senderDeviceId != owner ||
            !vault.started.isCompleted) {
          return null;
        }
        if (!handoff.isCompleted) handoff.complete(envelope);
        return network.future;
      }

      t.network.holdEnvelope = (envelope) async {
        if (capture(envelope)) return true;
        final sending = hold(envelope);
        if (sending == null) return false;
        await sending;
        return true;
      };
      t.relay.shouldFailStore = (_, _, _, _, envelope) => capture(envelope);
      t.relay.storeGateFor = hold;
      try {
        await t.carol.leaveGroup(id);
        expect(leave, isNotNull);
        await t.alice.flushPendingChanges();
        final before = vault._snapshot.groups.single;
        expect(before.hasActiveMember(member), isTrue);
        vault.watch = id;
        var consumed = false;
        final receiving = t.alice
            .processEnvelopesForTesting(
              [leave!],
              route: MessageRoute.conestRelay,
              settleReceipts: false,
              failOnProcessingError: true,
            )
            .whenComplete(() => consumed = true);
        const wait = Duration(seconds: 8);
        await vault.started.future.timeout(wait);
        await Future<void>.delayed(Duration.zero);
        expect(consumed, isFalse);
        expect(
          vault._snapshot.seenEnvelopeIds,
          isNot(contains(leave!.messageId)),
        );
        expect(handoff.isCompleted, isFalse);
        // A crash before this write must leave either the entire prior
        // projection or the new roster and its tickets together.
        expect(vault._snapshot.groups.single.hasActiveMember(member), isTrue);
        late VaultSnapshot saved;
        if (window == _LeaveWindow.reload) {
          final retired = expectLater(receiving, throwsStateError);
          final reload = t.alice.initialize(requireUnlock: true);
          await Future<void>.delayed(Duration.zero);
          vault.release.complete();
          await Future.wait([retired, reload]).timeout(wait);
          expect(handoff.isCompleted, isFalse);
          expect(
            vault._snapshot.seenEnvelopeIds,
            isNot(contains(leave!.messageId)),
          );
          return;
        }
        if (refuse) {
          final failed = expectLater(receiving, throwsStateError);
          vault.release.complete();
          await failed.timeout(wait);
          expect(handoff.isCompleted, isFalse);
          expect(
            vault._snapshot.seenEnvelopeIds,
            isNot(contains(leave!.messageId)),
          );
          if (crash) {
            // Only the signed journal survived. Recover the exact next
            // removal whether the writer or a replay arrives first.
            await t.alice.initialize(requireUnlock: true);
            if (window == _LeaveWindow.crash) {
              await t.alice.runOwnerWriterForTesting(id);
              expect(
                vault._snapshot.groups.single.hasActiveMember(member),
                isFalse,
              );
            }
            await t.alice.processEnvelopesForTesting(
              [leave!],
              route: MessageRoute.conestRelay,
              settleReceipts: false,
              failOnProcessingError: true,
            );
            saved = vault._snapshot;
            network.complete();
          } else {
            // A later vault flush retries the exact reservation. The
            // membership update must remain available after reopening.
            await t.alice.flushPendingChanges();
            saved = vault._snapshot;
            network.complete();
            await t.alice.initialize(requireUnlock: true);
            await t.alice.retryUnacknowledgedMessagesNow();
          }
        } else {
          vault.release.complete();
          expect(await receiving.timeout(wait), 1);
          saved = vault._snapshot;
        }
        expect(saved.groups.single.hasActiveMember(member), isFalse);
        final signed = (await t.alice.currentSignedGroupForTesting(id))!;
        expect(signed.hasActiveMember(member), isFalse);
        expect(signed.membershipVersion, before.membershipVersion + 1);
        final delivery = saved.pendingGroupMembershipDeliveries.singleWhere(
          (row) => row.groupId == id && row.targetDeviceId == member,
        );
        expect(delivery.signedMembershipId, isNotEmpty);
        expect(delivery.reason, crash ? 'devices' : 'member_left');
        expect(delivery.membershipVersion, signed.membershipVersion);
        final delivered = await handoff.future.timeout(wait);
        expect(
          saved.pendingGroupMembershipDeliveries.any(
            (row) =>
                row.groupId == id &&
                row.reason == delivery.reason &&
                row.membershipVersion == signed.membershipVersion &&
                row.targetDeviceId == delivered.recipientDeviceId,
          ),
          isTrue,
        );
      } finally {
        if (!vault.release.isCompleted) vault.release.complete();
        if (!network.isCompleted) network.complete();
      }
    }

    test(
      'M29 an inbound leave waits for the signed update queue but not the network',
      timeout: const Timeout(Duration(minutes: 3)),
      () => checkLeaveQueue(_LeaveWindow.commit),
    );
    test(
      'M29 an inbound leave remains retryable after a failed queue write',
      timeout: const Timeout(Duration(minutes: 3)),
      () => checkLeaveQueue(_LeaveWindow.fail),
    );
    test(
      'M29 an inbound leave survives a crash between journal and vault writes',
      timeout: const Timeout(Duration(minutes: 3)),
      () => checkLeaveQueue(_LeaveWindow.crash),
    );
    test(
      'M29 an inbound leave can replay before the recovered owner writer',
      timeout: const Timeout(Duration(minutes: 3)),
      () => checkLeaveQueue(_LeaveWindow.replay),
    );
    test(
      'M29 an inbound leave cannot finish in another vault session',
      timeout: const Timeout(Duration(minutes: 3)),
      () => checkLeaveQueue(_LeaveWindow.reload),
    );

    test(
      'M29 a restored owner never sends a later roster to a former member',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final id = t.groupId;
        final owner = t.alice;
        final former = t.carol.identity!.deviceId;
        await owner.flushPendingChanges();
        final previous = vault._snapshot;
        await owner.recordDepartureForTesting(id, former, () async {});
        await owner.setGroupMemberRole(
          groupId: id,
          memberDeviceId: t.bob.identity!.deviceId,
          role: GroupMemberRole.moderator,
        );
        final latest = (await owner.currentSignedGroupForTesting(id))!;
        expect(
          latest.membershipVersion,
          previous.groups.single.membershipVersion + 2,
        );
        expect(latest.hasActiveMember(former), isFalse);
        await owner.flushPendingChanges();
        // Restore an earlier vault next to the retained signed journal.
        // Only the immediate removal proof could be shared with Carol.
        await vault.save(previous);
        await owner.initialize(requireUnlock: true);
        expect(owner.groups.single.hasActiveMember(former), isTrue);
        await owner.runOwnerWriterForTesting(id);
        expect(owner.groups.single.membershipVersion, latest.membershipVersion);
        expect(owner.groups.single.hasActiveMember(former), isFalse);
        expect(
          vault._snapshot.pendingGroupMembershipDeliveries.where(
            (row) =>
                row.groupId == id &&
                row.targetDeviceId == former &&
                row.membershipVersion == latest.membershipVersion,
          ),
          isEmpty,
        );
      },
    );

    test(
      'M29 group history cannot target a refreshed contact with new keys',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final id = t.groupId;
        final member = t.carol.identity!.deviceId;
        await owner.flushPendingChanges();
        final prior = vault._snapshot;
        await vault.save(
          prior.copyWith(
            contacts: [
              for (final held in prior.contacts)
                if (held.deviceId == member)
                  held.copyWith(
                    publicKeyBase64: t.bob.identity!.publicKeyBase64,
                  )
                else
                  held,
            ],
          ),
        );
        await owner.initialize(requireUnlock: true);
        final attempted = Completer<void>();
        bool capture(RelayEnvelope envelope) {
          if (envelope.kind != 'group_history' ||
              envelope.conversationId != id ||
              envelope.recipientDeviceId != member) {
            return false;
          }
          if (!attempted.isCompleted) attempted.complete();
          return true;
        }

        t.network.holdEnvelope = (envelope) async => capture(envelope);
        t.relay.shouldFailStore = (_, _, _, _, envelope) => capture(envelope);
        final pull = owner.synchronizeGroupHistory(
          groupId: id,
          peerDeviceId: member,
          passOn: false,
        );
        final blocked = pull.then(
          (_) => false,
          onError: (Object error) => error is StateError,
        );
        expect(
          await Future.any([blocked, attempted.future.then((_) => false)]),
          isTrue,
          reason: 'History requests must stop before any encrypted handoff.',
        );
        expect(attempted.isCompleted, isFalse);
        t.network.holdEnvelope = null;
        t.relay.shouldFailStore = null;
        await owner.flushPendingChanges();
        await vault.save(vault._snapshot.copyWith(contacts: prior.contacts));
        await owner.initialize(requireUnlock: true);
        await owner.synchronizeGroupHistory(
          groupId: id,
          peerDeviceId: member,
          passOn: false,
        );
      },
    );

    test(
      'M29 an unrelated role change preserves the admitted contact keys',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final id = t.groupId;
        final member = t.carol.identity!.deviceId;
        final other = t.bob.identity!;
        await owner.flushPendingChanges();
        final prior = vault._snapshot;
        final pinned = prior.groups.single.memberProfileFor(member)!;
        await vault.save(
          prior.copyWith(
            contacts: [
              for (final held in prior.contacts)
                if (held.deviceId == member)
                  held.copyWith(publicKeyBase64: other.publicKeyBase64)
                else
                  held,
            ],
          ),
        );
        await owner.initialize(requireUnlock: true);
        await owner.setGroupMemberRole(
          groupId: id,
          memberDeviceId: other.deviceId,
          role: GroupMemberRole.moderator,
        );
        final head = (await owner.currentSignedGroupForTesting(id))!;
        expect(head.moderatorDeviceIds, contains(other.deviceId));
        expect(
          head.memberProfileFor(member)?.publicKeyBase64,
          pinned.publicKeyBase64,
        );
        expect(
          owner.groups.single.memberProfileFor(member)?.publicKeyBase64,
          pinned.publicKeyBase64,
        );
        await owner.flushPendingChanges();
        final pending = vault._snapshot.pendingGroupMembershipDeliveries
            .singleWhere(
              (row) => row.groupId == id && row.targetDeviceId == member,
            );
        expect(pending.membershipVersion, head.membershipVersion);
        expect(pending.attempts, 0);
      },
    );

    test(
      'M29 active group text waits for the admitted recipient keys',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final id = t.groupId;
        final member = t.carol.identity!.deviceId;
        final replacement = t.bob.identity!;
        await owner.flushPendingChanges();
        final original = vault._snapshot.contacts.singleWhere(
          (peer) => peer.deviceId == member,
        );
        Future<void> reload(ContactRecord contact) async {
          await owner.flushPendingChanges();
          await vault.save(
            vault._snapshot.copyWith(
              contacts: [
                for (final held in vault._snapshot.contacts)
                  held.deviceId == member ? contact : held,
              ],
            ),
          );
          await owner.initialize(requireUnlock: true);
        }

        final attempts = <String>[];
        bool capture(RelayEnvelope envelope) {
          if (envelope.kind != 'group_message' ||
              envelope.conversationId != id ||
              envelope.recipientDeviceId != member) {
            return false;
          }
          attempts.add(envelope.messageId);
          return true;
        }

        t.network.holdEnvelope = (envelope) async => capture(envelope);
        t.relay.shouldFailStore = (_, _, _, _, envelope) => capture(envelope);
        await reload(
          original.copyWith(publicKeyBase64: replacement.publicKeyBase64),
        );
        const body = 'membership stays with the admitted device';
        await owner.sendGroupMessage(groupId: id, body: body);
        await owner.retryUnacknowledgedMessagesNow();
        final row = owner
            .messagesForGroup(id)
            .singleWhere((m) => m.body == body);
        expect(row.groupHistoryEventId, isNotNull);
        expect(row.recipientStates[member]?.awaitsRecipientAck, isTrue);
        expect(attempts, isEmpty);
        await reload(
          original.copyWith(
            signingPublicKeyBase64: replacement.signingPublicKeyBase64,
          ),
        );
        await owner.retryUnacknowledgedMessagesNow();
        expect(attempts, isEmpty);
        expect(original.irohEndpointId, isNotEmpty);
        expect(replacement.irohEndpointId, isNotEmpty);
        await reload(
          original.copyWith(irohEndpointId: replacement.irohEndpointId),
        );
        await owner.retryUnacknowledgedMessagesNow();
        expect(attempts, isEmpty);
        await reload(original);
        await owner.retryUnacknowledgedMessagesNow();
        expect(attempts, contains(row.id));
      },
    );

    test(
      'M29 removal uses the admitted keys even after a contact refresh',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final id = t.groupId;
        final former = t.carol.identity!.deviceId;
        final replacement = t.bob.identity!;
        await owner.flushPendingChanges();
        final previous = vault._snapshot;
        final original = previous.contacts.singleWhere(
          (c) => c.deviceId == former,
        );
        final changed = original.copyWith(
          publicKeyBase64: replacement.publicKeyBase64,
        );
        await vault.save(
          previous.copyWith(
            contacts: [
              for (final held in previous.contacts)
                held.deviceId == former ? changed : held,
            ],
          ),
        );
        await owner.initialize(requireUnlock: true);
        final sent = <RelayEnvelope>[];
        bool capture(RelayEnvelope envelope) {
          if (envelope.kind != 'group_membership' ||
              envelope.conversationId != id ||
              envelope.recipientDeviceId != former) {
            return false;
          }
          sent.add(envelope);
          return true;
        }

        t.network.holdEnvelope = (envelope) async => capture(envelope);
        t.relay.shouldFailStore = (_, _, _, _, envelope) => capture(envelope);
        await owner.removeGroupMember(groupId: id, memberDeviceId: former);
        await owner.retryUnacknowledgedMessagesNow();
        expect(owner.groups.single.hasActiveMember(former), isFalse);
        expect(sent, isEmpty);
        final removed = vault._snapshot;
        final head = (await owner.currentSignedGroupForTesting(id))!;
        expect(
          head.memberProfileFor(former)?.publicKeyBase64,
          original.publicKeyBase64,
        );
        await vault.save(
          removed.copyWith(
            contacts: [
              for (final held in removed.contacts)
                held.deviceId == former ? original : held,
            ],
          ),
        );
        await owner.initialize(requireUnlock: true);
        await owner.retryUnacknowledgedMessagesNow();
        expect(sent, isNotEmpty);
      },
    );

    test(
      'M29 former member retries require the original signed recipient',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(ownerWrites: false, aliceVault: vault);
        final owner = t.alice;
        final id = t.groupId;
        final former = t.carol.identity!.deviceId;
        final replacement = t.bob.identity!;
        final sent = <RelayEnvelope>[];
        bool capture(RelayEnvelope envelope) {
          if (envelope.kind != 'group_membership' ||
              envelope.conversationId != id ||
              envelope.recipientDeviceId != former) {
            return false;
          }
          sent.add(envelope);
          return true;
        }

        t.network.holdEnvelope = (envelope) async => capture(envelope);
        t.relay.shouldFailStore = (_, _, _, _, envelope) => capture(envelope);
        await owner.recordDepartureForTesting(id, former, () async {});
        await _waitForIroh(() => sent.isNotEmpty);
        await owner.flushPendingChanges();
        final removed = vault._snapshot;
        final contact = removed.contacts.singleWhere(
          (c) => c.deviceId == former,
        );
        final ticket = removed.pendingGroupMembershipDeliveries.singleWhere(
          (row) => row.targetDeviceId == former && row.groupId == id,
        );
        expect(ticket.signedMembershipId, isNotEmpty);
        await owner.setGroupMemberRole(
          groupId: id,
          memberDeviceId: replacement.deviceId,
          role: GroupMemberRole.moderator,
        );
        await owner.flushPendingChanges();
        final latest = vault._snapshot;
        expect(
          latest.groups.single.membershipVersion,
          ticket.membershipVersion + 1,
        );
        Future<void> retry(ContactRecord current) async {
          sent.clear();
          await vault.save(
            latest.copyWith(
              contacts: [
                for (final held in latest.contacts)
                  held.deviceId == former ? current : held,
              ],
            ),
          );
          await owner.initialize(requireUnlock: true);
          await owner.retryUnacknowledgedMessagesNow();
        }

        for (final changed in [
          contact.copyWith(publicKeyBase64: replacement.publicKeyBase64),
          contact.copyWith(
            signingPublicKeyBase64: replacement.signingPublicKeyBase64,
          ),
        ]) {
          await retry(changed);
          expect(sent, isEmpty);
          final held = vault._snapshot.pendingGroupMembershipDeliveries
              .singleWhere(
                (row) => row.groupId == id && row.targetDeviceId == former,
              );
          expect(held.signedMembershipId, ticket.signedMembershipId);
          expect(held.attempts, ticket.attempts);
        }
        await retry(contact.copyWith(alias: 'Carol at home'));
        expect(sent, isNotEmpty);
        final delivery = vault._snapshot.pendingGroupMembershipDeliveries
            .singleWhere(
              (row) => row.groupId == id && row.targetDeviceId == former,
            );
        expect(delivery.signedMembershipId, ticket.signedMembershipId);
        expect(delivery.membershipVersion, ticket.membershipVersion);
        expect(delivery.attempts, ticket.attempts + 1);
      },
    );

    test(
      'M29 a local profile edit preserves a leave under the same admission',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final id = t.groupId;
        final owner = t.alice;
        final local = owner.identity!.deviceId;
        final leaving = t.carol.identity!.deviceId;
        final before = (await owner.currentSignedGroupForTesting(id))!;
        expect(before.hasActiveMember(leaving), isTrue);
        const name = 'Owner at departure';
        await owner.recordDepartureForTesting(
          id,
          leaving,
          () => owner.updateDisplayName(name),
        );
        final head = (await owner.currentSignedGroupForTesting(id))!;
        expect(head.membershipVersion, before.membershipVersion + 1);
        expect(head.memberProfileFor(local)!.displayName, name);
        expect(head.hasActiveMember(leaving), isFalse);
        expect(owner.groups.single.hasActiveMember(leaving), isFalse);
      },
    );

    test(
      'M29 a delayed leave cannot cross a same-profile vault reload',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(
          ownerWrites: false,
          aliceVault: _MemoryVaultStore(),
        );
        final owner = t.alice;
        final local = owner.identity!.deviceId;
        final leaving = t.carol.identity!.deviceId;
        final before = (await owner.currentSignedGroupForTesting(t.groupId))!;
        await owner.flushPendingChanges();
        await owner.recordDepartureForTesting(
          t.groupId,
          leaving,
          owner.initialize,
        );
        expect(owner.identity!.deviceId, local);
        final head = (await owner.currentSignedGroupForTesting(t.groupId))!;
        expect(head.membershipVersion, before.membershipVersion);
        expect(head.hasActiveMember(leaving), isTrue);
        expect(owner.groups.single.hasActiveMember(leaving), isTrue);
      },
    );

    test(
      'M29 a delayed leave cannot remove a new admission of the same device',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final id = t.groupId;
        final device = t.carol.identity!.deviceId;
        GroupRecord active() =>
            t.alice.groups.firstWhere((group) => group.groupId == id);
        final base = active().membershipVersion;
        await t.alice.recordDepartureForTesting(id, device, () async {
          await t.alice.removeGroupMember(groupId: id, memberDeviceId: device);
          expect(active().hasActiveMember(device), isFalse);
          await t.alice.addGroupMembers(
            groupId: id,
            members: [
              t.alice.contacts.firstWhere(
                (contact) => contact.deviceId == device,
              ),
            ],
          );
        });
        expect(active().hasActiveMember(device), isTrue);
        expect(active().membershipVersion, base + 2);
        final signed = (await t.alice.currentSignedGroupForTesting(id))!;
        expect(signed.hasActiveMember(device), isTrue);
        expect(signed.membershipVersion, base + 2);
      },
    );

    test(
      'two leaves in a row are both signed, the second from the new head',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        final all = [t.alice, t.bob, t.carol, t.phone];
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final carolId = t.carol.identity!.deviceId;
        final bobId = t.bob.identity!.deviceId;
        final base = of(t.alice).membershipVersion;
        await Future.wait([
          t.carol.leaveGroup(t.groupId),
          t.phone.leaveGroup(t.groupId),
        ]);
        await settle(
          all,
          until: () =>
              !of(t.alice).hasActiveMember(carolId) &&
              !of(t.alice).hasActiveMember(bobId),
          rounds: 150,
        );
        expect(of(t.alice).hasActiveMember(carolId), isFalse);
        expect(of(t.alice).hasActiveMember(bobId), isFalse);
        expect(of(t.alice).memberAccounts, isEmpty);
        expect(of(t.alice).membershipVersion, base + 2);
      },
    );

    /// A device certificate naming [deviceId] with keys that are not its own
    /// (an impostor's), issued by [keys].
    Future<DeviceCert> impostorCert(
      AccountKeys keys,
      String accountId,
      String deviceId, {
      DateTime? linkedAt,
    }) async {
      final impostor = await TestDevice.create(deviceId, accountId);
      return DeviceCert.issue(
        account: keys,
        accountId: accountId,
        deviceId: deviceId,
        encryptionKeyBase64: impostor.encryptionPublicKey,
        signingKeyBase64: impostor.signingPublicKey,
        irohEndpointId: impostor.iroh,
        name: 'impostor',
        linkedAt: linkedAt ?? fixtureEpoch,
        proofSignatureBase64: await signEd25519(
          DeviceCert.proofBytes(
            accountId: accountId,
            accountKeyBase64: keys.publicKeyBase64,
            deviceId: deviceId,
            encryptionKeyBase64: impostor.encryptionPublicKey,
            signingKeyBase64: impostor.signingPublicKey,
            irohEndpointId: impostor.iroh,
          ),
          publicKeyBase64: impostor.signingPublicKey,
          privateKeyBase64: impostor.signingPrivateKey,
        ),
      );
    }

    test(
      'a hostile account listing another member\'s device id does not block '
      'that member\'s record',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final phoneId = t.phone.identity!.deviceId;
        // Carol becomes an account too (a second account in the group).
        await t.carol.createAccount(deviceName: 'Carol phone');
        await settle(
          all,
          until: () => of(t.alice).memberAccounts.length == 2,
          rounds: 150,
        );
        expect(of(t.alice).memberAccounts, hasLength(2));
        // Carol's account (its key) lists Bob's laptop under keys that are
        // not the laptop's, in a list newer than any pinned one.
        final carol = t.carol.identity!;
        final keys = AccountKeys(
          publicKeyBase64: carol.accountKeyPublicBase64!,
          privateKeyBase64: carol.accountKeyPrivateBase64!,
        );
        final ownCert = t.carol.accountDevices!.devices.first;
        final hostile = await AccountDeviceList.issue(
          account: keys,
          accountId: carol.accountId,
          version: 50,
          devices: [
            ownCert,
            await impostorCert(keys, carol.accountId, t.bob.identity!.deviceId),
          ],
          issuedAt: DateTime.now().toUtc(),
        );
        await t.alice.handleGroupDevicesForTesting(t.groupId, carol.deviceId, {
          'version': 1,
          'groupId': t.groupId,
          'type': 'devices',
          'lists': [hostile.toJson()],
        });
        // Bob revokes his phone: the owner's record for Bob's account must
        // still be written, whatever Carol's account claims.
        await t.bob.revokeAccountDevice(phoneId);
        await settle(
          all,
          until: () => !of(t.alice).memberDeviceIds.contains(phoneId),
          rounds: 150,
        );
        expect(of(t.alice).memberDeviceIds, isNot(contains(phoneId)));
        expect(of(t.alice).hasActiveMember(t.bob.identity!.deviceId), isTrue);
      },
    );

    test(
      'a pending upgrade the owner will not fold is dropped without stopping '
      'the writer',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        // This assertion counts the entire pending set. A linked member
        // announcing its own upgrade must not race Carol's single request.
        final relay = _FakeRelayClient();
        final vault = _DelayedVaultStore();
        final alice = await _createController(
          relayClient: relay,
          vaultStore: vault,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        final peer = await _createController(
          relayClient: relay,
          displayName: 'Carol',
        );
        addTearDown(peer.dispose);
        alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await _pairControllers(alice, peer);
        final group = await alice.createGroup(
          title: 'Single pending upgrade',
          members: alice.contacts,
        );
        final groupId = group.groupId;
        final carol = peer.identity!;
        expect(alice.pendingUpgradeCountForTesting(groupId), 0);
        final keys = await AccountKeys.generate();
        final upgrade = await AccountUpgrade.create(
          accountId: carol.accountId,
          deviceId: carol.deviceId,
          deviceSigningPublicKeyBase64: carol.signingPublicKeyBase64!,
          deviceSigningPrivateKeyBase64: carol.signingPrivateKeyBase64!,
          account: keys,
          issuedAt: fixtureEpoch,
        );
        final own = await DeviceCert.issue(
          account: keys,
          accountId: carol.accountId,
          deviceId: carol.deviceId,
          encryptionKeyBase64: carol.publicKeyBase64,
          signingKeyBase64: carol.signingPublicKeyBase64!,
          irohEndpointId: carol.irohEndpointId,
          name: 'carol',
          linkedAt: fixtureEpoch,
          proofSignatureBase64: await signEd25519(
            DeviceCert.proofBytes(
              accountId: carol.accountId,
              accountKeyBase64: keys.publicKeyBase64,
              deviceId: carol.deviceId,
              encryptionKeyBase64: carol.publicKeyBase64,
              signingKeyBase64: carol.signingPublicKeyBase64!,
              irohEndpointId: carol.irohEndpointId,
            ),
            publicKeyBase64: carol.signingPublicKeyBase64!,
            privateKeyBase64: carol.signingPrivateKeyBase64!,
          ),
        );
        // The list also names the owner's device id with someone else's keys.
        final list = await AccountDeviceList.issue(
          account: keys,
          accountId: carol.accountId,
          version: 1,
          devices: [
            own,
            await impostorCert(
              keys,
              carol.accountId,
              alice.identity!.deviceId,
            ),
          ],
          issuedAt: fixtureEpoch,
        );
        alice.notePendingUpgradeForTesting(
          groupId,
          upgrade,
          list,
          DateTime.now().toUtc(),
        );
        expect(alice.pendingUpgradeCountForTesting(groupId), 1);
        await alice.runOwnerWriterForTesting(groupId);
        expect(alice.pendingUpgradeCountForTesting(groupId), 0);
        expect(alice.groups.single.membershipVersion, group.membershipVersion);
        expect(alice.groups.single.memberAccounts, isEmpty);

        // A subsequent clean list for this exact device still folds.
        final clean = await AccountDeviceList.issue(
          account: keys,
          accountId: carol.accountId,
          version: 2,
          devices: [own],
          issuedAt: fixtureEpoch,
        );
        alice.notePendingUpgradeForTesting(
          groupId,
          upgrade,
          clean,
          DateTime.now().toUtc(),
        );
        expect(alice.pendingUpgradeCountForTesting(groupId), 1);
        final replacement = await AccountDeviceList.issue(
          account: keys,
          accountId: carol.accountId,
          version: 3,
          devices: [own],
          issuedAt: fixtureEpoch.add(const Duration(seconds: 1)),
        );
        await alice.flushPendingChanges();
        final release = vault.releaseWrite = Completer<void>();
        final started = vault.writeStarted = Completer<void>();
        final writing = alice.runOwnerWriterForTesting(groupId);
        try {
          await started.future.timeout(const Duration(seconds: 5));
          alice.notePendingUpgradeForTesting(
            groupId,
            upgrade,
            replacement,
            DateTime.now().toUtc(),
          );
        } finally {
          release.complete();
        }
        await expectLater(writing, throwsStateError);
        expect(alice.pendingUpgradeCountForTesting(groupId), 1);
        expect(alice.groups.single.membershipVersion, group.membershipVersion);
        expect(
          (await alice.currentSignedGroupForTesting(groupId))!.memberAccounts,
          isEmpty,
        );
        await alice.flushPendingChanges();
        vault.failSaves = true;
        try {
          await expectLater(
            alice.runOwnerWriterForTesting(groupId),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          vault.failSaves = false;
        }
        expect(alice.pendingUpgradeCountForTesting(groupId), 1);
        // Neither the superseded decision nor the failed write throttles
        // an immediate retry of the newest proof.
        await alice.runOwnerWriterForTesting(groupId);
        expect(alice.pendingUpgradeCountForTesting(groupId), 0);
        final folded = alice.groups.single.memberAccounts.single;
        expect(folded.listVersion, replacement.version);
        final durable = (await alice.currentSignedGroupForTesting(groupId))!;
        expect(folded.listDigest, durable.memberAccounts.single.listDigest);
        expect(folded.accountId, carol.accountId);
        expect(folded.accountKeyBase64, keys.publicKeyBase64);
      },
    );

    for (final variant in [
      'exact',
      'changed signature',
      'changed timestamp',
      'no proof',
      'owner replacement',
      'pending replacement',
    ]) {
      test('a folded account announces its upgrade again ($variant)', () async {
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
        );
        addTearDown(bob.dispose);
        alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        await _pairControllers(alice, bob);
        final group = await alice.createGroup(
          title: 'Late upgrade',
          members: alice.contacts,
        );
        final id = group.groupId;
        await bob.createAccount(deviceName: 'Laptop');
        final sender = bob.identity!;
        final upgrade = sender.accountUpgrade!;
        Future<void> announce(Map<String, Object?> proof) =>
            alice.handleGroupDevicesForTesting(id, sender.deviceId, {
              'version': 1,
              'groupId': id,
              'type': 'devices',
              'lists': [bob.accountDevices!.toJson()],
              'upgrade': proof,
            });
        await announce(upgrade);
        expect(alice.pendingUpgradeCountForTesting(id), 1);
        await alice.runOwnerWriterForTesting(id);
        expect(alice.pendingUpgradeCountForTesting(id), 0);
        expect(alice.groups.single.memberAccounts.single.upgrade, upgrade);

        if (variant == 'no proof') {
          await alice.setConfirmNewDevices(id, true);
          await alice.setConfirmNewDevices(id, false);
        }
        final before = alice.groups.single.signedView;
        await announce({
          ...upgrade,
          if (variant == 'changed signature')
            'accountSignature': upgrade['deviceSignature'],
          if (variant == 'changed timestamp')
            'issuedAt': fixtureEpoch.toUtc().toIso8601String(),
        });
        expect(alice.pendingUpgradeCountForTesting(id), 1);
        final held = await alice.currentSignedGroupForTesting(id);
        expect(
          held!.memberAccounts.single.upgrade,
          variant == 'no proof' ? isNull : equals(upgrade),
        );
        var reads = 0;
        await alice.runOwnerWriterForTesting(id, beforePendingRead: () async {
          reads++;
          if (variant == 'owner replacement') {
            final owner = alice.identity;
            await alice.updateDisplayName('Alice renamed');
            expect(alice.identity, isNot(same(owner)));
          }
          if (variant == 'pending replacement') {
            alice.notePendingUpgradeForTesting(
              id,
              AccountUpgrade.fromJson(upgrade)!,
              bob.accountDevices!,
              DateTime.now().toUtc(),
            );
          }
        });
        expect(reads, 1);
        expect(
          alice.pendingUpgradeCountForTesting(id),
          variant == 'exact' ? 0 : 1,
        );
        final after = alice.groups.single.signedView;
        expect(after.membershipVersion, before.membershipVersion);
        expect(
          after.memberAccounts.single.toJson(),
          before.memberAccounts.single.toJson(),
        );
        if (variant == 'exact') {
          await alice.runOwnerWriterForTesting(id, beforePendingRead: () async {
            fail('An empty queue does not need another membership read.');
          });
        }
      });
    }

    test('M29 a live text arriving during a scan gets a fresh pull', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> member(String name) async {
        final c = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
        );
        addTearDown(c.dispose);
        await c.updateGlobalConnectivity(_irohOnlyConnectivity);
        c.groupHistoryTimerForTesting = (_, run) =>
            Timer(const Duration(hours: 1), run);
        return c;
      }

      final alice = await member('Alice');
      final bob = await member('Bob');
      await _pairControllers(alice, bob);
      final scheduled = <Future<void> Function()>[];
      bob.groupHistoryTimerForTesting = (_, run) {
        final timer = Timer(const Duration(hours: 1), run);
        scheduled.add(() {
          timer.cancel();
          return run();
        });
        return timer;
      };
      final group = await alice.createGroup(
        title: 'Overlap',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => scheduled.isNotEmpty);
      await scheduled.removeAt(0)();
      final author = alice.identity!;
      final recipient = bob.identity!;
      Future<int> scan() => bob.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: author.deviceId,
        passOn: false,
      );
      // Measure one complete empty scan. Hold the final reply of the
      // identical next scan after its inventory has already been prepared.
      final held = Completer<RelayEnvelope>();
      var replies = 0;
      int? holdAt;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind == 'group_history' &&
            envelope.senderDeviceId == author.deviceId &&
            envelope.recipientDeviceId == recipient.deviceId &&
            ++replies == holdAt) {
          held.complete(envelope);
          return true;
        }
        return false;
      };
      expect(await scan(), 0);
      expect(replies, greaterThan(0));
      holdAt = replies;
      replies = 0;
      final earlier = scan();
      final response = await held.future.timeout(const Duration(seconds: 10));
      const text = 'after the scan';
      await alice.sendGroupMessage(groupId: group.groupId, body: text);
      await _waitForIroh(() => scheduled.isNotEmpty);
      ChatMessage row(MessengerController c) =>
          c.messagesForGroup(group.groupId).singleWhere((m) => m.body == text);
      expect(row(bob).groupHistoryClaimed, isTrue);
      final followUp = scheduled.single();
      network.inject(recipient, author.irohEndpointId!, response);
      expect(await earlier, 0);
      await followUp;
      final event = row(alice).verifiedGroupHistoryEventId;
      expect(event, isNotNull);
      expect(row(bob).verifiedGroupHistoryEventId, event);
      expect(replies, greaterThan(holdAt));
    });

    test(
      'on slow routes one device of an account gets a message and passes it '
      'on to the other',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phone = t.phone.identity!.deviceId;
        // A projected sibling may become visible before the signed member
        // list has reached the sender and the chosen gateway.
        bool projected() => all.every((peer) {
          final group = peer.groups.single;
          return group.memberDeviceIds.contains(phone) &&
              group.membershipVersion ==
                  t.alice.groups.single.membershipVersion;
        });
        if (!projected()) await settle(all, until: projected);
        expect(projected(), isTrue);
        t.carol.setGatewayGraceForTesting(
          const Duration(days: 1),
          allSlow: true,
        );
        for (final c in all) {
          c.setPassOnStepForTesting(Duration.zero);
        }
        await t.carol.sendGroupMessage(groupId: t.groupId, body: 'via gateway');
        bool got(MessengerController c) =>
            c.messagesForGroup(t.groupId).any((m) => m.body == 'via gateway');
        await settle(all, until: () => got(t.bob) && got(t.phone), rounds: 300);
        expect(got(t.bob), isTrue);
        expect(got(t.phone), isTrue);
        final carol = t.carol.identity!.deviceId;
        final recipients = {t.bob.identity!.deviceId, t.phone.identity!.deviceId};
        final live = {
          for (final envelope in [
            ...t.network.envelopes,
            ...t.relay.storedEnvelopes,
          ])
            if (envelope.senderDeviceId == carol &&
                envelope.kind == 'group_message' &&
                recipients.contains(envelope.recipientDeviceId))
              envelope.recipientDeviceId,
        };
        expect(live, hasLength(1));
        for (final peer in [t.bob, t.phone]) {
          final row = peer.messagesForGroup(t.groupId)
              .singleWhere((m) => m.body == 'via gateway');
          expect(row.groupHistoryEventId, isNotNull);
          if (!live.contains(peer.identity!.deviceId)) {
            expect(row.groupHistoryClaimed, isFalse);
          }
        }
      },
    );

    test(
      'M29 a signed sibling history import acknowledges the author without a retry',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final id = t.groupId;
        final desk = t.bob.identity!.deviceId;
        final phone = t.phone.identity!.deviceId;
        final author = t.carol.identity!.deviceId;
        // The phone can only get the event from its sibling's journal.
        t.network.holdEnvelope = (envelope) async =>
            envelope.recipientDeviceId == phone &&
            (envelope.senderDeviceId != desk ||
                envelope.kind != 'group_history');
        t.relay.shouldFailStore = (_, _, _, target, _) => target == phone;
        const body = 'received through a sibling';
        await t.carol.sendGroupMessage(groupId: id, body: body);
        await t.bob.synchronizeGroupHistory(
          groupId: id,
          peerDeviceId: author,
          passOn: false,
        );
        await t.phone.synchronizeGroupHistory(
          groupId: id,
          peerDeviceId: desk,
          passOn: false,
        );
        final imported = t.phone.messagesForGroup(id).singleWhere(
          (m) => m.body == body,
        );
        expect(imported.groupHistoryClaimed, isFalse);
        expect(imported.groupHistoryEventId, isNotNull);
        await t.phone.settleReceiptsForTesting();
        await t.carol.pollNow();
        ChatMessage sent() =>
            t.carol.messagesForGroup(id).singleWhere((m) => m.body == body);
        await _waitForIroh(
          () => sent().recipientStates[phone] == DeliveryState.delivered,
          reason: 'the passive import never sent its own receipt',
        );
        expect(sent().groupHistoryEventId, imported.groupHistoryEventId);
        expect(
          [...t.network.envelopes, ...t.relay.storedEnvelopes].where(
            (e) =>
                e.kind == 'ack' &&
                e.senderDeviceId == phone &&
                e.recipientDeviceId == author &&
                e.acknowledgedMessageId == imported.id,
          ),
          isNotEmpty,
        );
      },
    );

    test(
      'M29 removing another recipient keeps delivery to a sibling account',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final alice = t.alice;
        final id = t.groupId;
        final desk = t.bob.identity!.deviceId;
        final phone = t.phone.identity!.deviceId;
        final other = t.carol.identity!.deviceId;
        final offline = {phone, other};
        alice.setGatewayGraceForTesting(Duration.zero, allSlow: true);
        t.relay.shouldFailStore = (_, _, _, target, _) =>
            offline.contains(target);
        t.network.holdEnvelope = (e) async =>
            offline.contains(e.recipientDeviceId);
        const body = 'account receipt survives roster changes';
        ChatMessage sent() =>
            alice.messagesForGroup(id).singleWhere((m) => m.body == body);
        await alice.sendGroupMessage(groupId: id, body: body);
        await settle(
          [alice, t.bob],
          until: () => sent().recipientStates[desk] == DeliveryState.delivered,
        );
        expect(sent().recipientStates[desk], DeliveryState.delivered);
        expect(sent().recipientStates[phone]!.awaitsRecipientAck, isTrue);
        expect(sent().recipientStates[other]!.awaitsRecipientAck, isTrue);
        await alice.removeGroupMember(groupId: id, memberDeviceId: other);
        final row = sent();
        expect(row.recipientStates[other], DeliveryState.canceled);
        expect(row.recipientStates[phone]!.awaitsRecipientAck, isTrue);
        expect(row.recipientStates[desk], DeliveryState.delivered);
        expect(row.state, DeliveryState.delivered);
      },
    );

    test(
      'M29 a signed read stops the offline sibling retry only for the read text',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone();
        final id = t.groupId;
        final phone = t.phone.identity!.deviceId;
        final desk = t.bob.identity!.deviceId;
        final author = t.carol.identity!.deviceId;
        final peers = [t.carol, t.bob, t.alice];
        t.carol.setGatewayGraceForTesting(Duration.zero, allSlow: true);
        t.relay.shouldFailStore = (_, _, _, target, _) => target == phone;
        // A transport accepting an envelope for the offline phone is
        // not a device receipt. Withhold every copy and history reply.
        t.network.holdEnvelope = (e) async => e.recipientDeviceId == phone;
        ChatMessage sent(String body) =>
            t.carol.messagesForGroup(id).singleWhere((m) => m.body == body);
        for (final body in ['seen', 'unread']) {
          await t.carol.sendGroupMessage(groupId: id, body: body);
          await settle(
            peers,
            until: () => sent(body).recipientStates[desk] == DeliveryState.delivered,
          );
          expect(sent(body).recipientStates[desk], DeliveryState.delivered);
          expect(sent(body).recipientStates[phone]!.awaitsRecipientAck, isTrue);
          expect(sent(body).groupHistoryClaimed, isFalse);
          expect(sent(body).groupHistoryEventId, isNotNull);
        }
        final first = t.bob.messagesForGroup(id).singleWhere((m) => m.body == 'seen');
        await t.bob.markGroupReadThroughMessage(id, first);
        await settle(
          peers,
          until: () => sent('seen').recipientStates[desk] == DeliveryState.read,
        );
        expect(sent('seen').recipientStates[desk], DeliveryState.read);
        expect(sent('unread').recipientStates[desk], DeliveryState.delivered);
        expect(sent('seen').recipientStates[phone]!.awaitsRecipientAck, isTrue);
        final attempts = <String>{};
        t.network.holdEnvelope = (e) async {
          if (e.recipientDeviceId != phone) return false;
          if (e.kind == 'group_message' && e.senderDeviceId == author) {
            attempts.add(e.messageId);
          }
          return true;
        };
        await t.carol.retryUnacknowledgedMessagesNow();
        expect(attempts, {sent('unread').id});
      },
    );

    for (final remove in [false, true]) {
      test(
        'M29 forwarded group read rechecks membership after a failed store '
        'remove=$remove',
        () async {
          final relay = _FakeRelayClient();
          Future<MessengerController> create(String name, String host) async {
            final c = await _createController(
              relayClient: relay,
              displayName: name,
              internetRelayHost: '$host.example',
              lanAddresses: ['192.168.10.${host.length}'],
            );
            addTearDown(c.dispose);
            return c;
          }

          final owner = await create('Alice', 'owner');
          final holder = await create('Bob', 'holder');
          final author = await create('Carol', 'writer1');
          final ownerId = owner.identity!.deviceId;
          final holderId = holder.identity!.deviceId;
          final authorId = author.identity!.deviceId;
          await _pairControllers(owner, holder);
          await _pairControllers(owner, author);
          await _pairControllers(holder, author);
          final self = holder.contacts.singleWhere((c) => c.deviceId == ownerId);
          await holder.updateContactRoutingPreferences(
            ownerId,
            self.routing.copyWith(carryForContact: true),
          );
          bool consent() => owner.contacts
              .singleWhere((c) => c.deviceId == holderId)
              .featureCapabilities
              .contains(ApplicationCapability.forwardForContactsV1);
          await settle([owner, holder], until: consent);
          expect(consent(), isTrue);
          final group = await owner.createGroup(
            title: 'Private read',
            members: owner.contacts,
          );
          final id = group.groupId;
          await settle(
            [owner, holder, author],
            until: () => author.groups.isNotEmpty && holder.groups.isNotEmpty,
          );
          const body = 'to be acknowledged';
          await author.sendGroupMessage(groupId: id, body: body);
          await settle(
            [owner, holder, author],
            until: () => owner.messagesForGroup(id).any((m) => m.body == body),
          );
          final message = owner.messagesForGroup(id).singleWhere(
            (m) => m.body == body,
          );
          await owner.settleReceiptsForTesting();
          final first = Completer<void>();
          final release = Completer<void>();
          void resume() {
            if (!release.isCompleted) release.complete();
          }
          addTearDown(resume);
          var forwards = 0;
          bool forwarding(RelayEnvelope e) =>
              e.senderDeviceId == ownerId &&
              e.recipientDeviceId == holderId &&
              e.kind == 'forward_request' &&
              e.messageId.startsWith('fwd-read-');
          relay.storeGateFor = (e) {
            if (!forwarding(e)) return null;
            forwards++;
            if (first.isCompleted) return null;
            first.complete();
            return release.future;
          };
          relay.shouldFailStore = (_, _, _, _, e) =>
              (e.kind == 'ack' &&
                  e.senderDeviceId == ownerId &&
                  e.recipientDeviceId == authorId &&
                  e.acknowledgedMessageId == message.id) ||
              (forwarding(e) && forwards == 1);
          final reading = owner.markGroupReadThroughMessage(id, message);
          await first.future.timeout(const Duration(seconds: 8));
          if (remove) {
            await owner.removeGroupMember(
              groupId: id,
              memberDeviceId: authorId,
            );
          }
          expect(owner.groups.single.hasActiveMember(authorId), !remove);
          expect(consent(), isTrue);
          resume();
          await reading;
          await owner.settleReceiptsForTesting();
          expect(forwards, remove ? equals(1) : greaterThan(1));
          expect(relay.storedEnvelopes.any(forwarding), !remove);
        },
      );
    }

    test(
      'M29 revocation during decryption invalidates a signed read receipt',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(deputyDelay: const Duration(days: 1));
        t.alice.setOwnerWriterDelayForTesting(const Duration(days: 1));
        t.carol.setGatewayGraceForTesting(Duration.zero, allSlow: true);
        final id = t.groupId;
        final phone = t.phone.identity!.deviceId;
        final desk = t.bob.identity!.deviceId;
        final author = t.carol.identity!.deviceId;
        const body = 'previously delivered';
        await t.carol.sendGroupMessage(groupId: id, body: body);
        ChatMessage sent() =>
            t.carol.messagesForGroup(id).singleWhere((m) => m.body == body);
        await settle(
          [t.alice, t.bob, t.carol, t.phone],
          until: () => sent().recipientStates[phone] == DeliveryState.delivered,
        );
        expect(sent().recipientStates[phone], DeliveryState.delivered);
        final received = t.phone.messagesForGroup(id).singleWhere(
          (m) => m.body == body,
        );
        final held = <RelayEnvelope>[];
        bool capture(RelayEnvelope e) {
          if (e.kind != 'ack' ||
              e.senderDeviceId != phone ||
              e.recipientDeviceId != author ||
              e.acknowledgedMessageId != received.id ||
              !e.messageId.startsWith('read-')) {
            return false;
          }
          held.add(e);
          return true;
        }
        t.network.holdEnvelope = (e) async => capture(e);
        t.relay.shouldFailStore = (_, _, _, _, e) => capture(e);
        await t.phone.markGroupReadThroughMessage(id, received);
        await t.phone.settleReceiptsForTesting();
        expect(held, isNotEmpty);
        final read = held.first;
        var intercepted = false;
        t.carol.afterGroupReceiptDecryptionForTesting = (e) async {
          if (e.messageId != read.messageId) return;
          intercepted = true;
          expect(t.carol.groups.single.hasActiveMember(phone), isTrue);
          await t.bob.revokeAccountDevice(phone);
          await t.carol.handleGroupDevicesForTesting(id, desk, {
            'lists': [t.bob.accountDevices!.toJson()],
          });
          expect(t.carol.groups.single.hasActiveMember(phone), isFalse);
        };
        await t.carol.processEnvelopesForTesting(
          [read],
          route: MessageRoute.irohDirect,
          failOnProcessingError: true,
        );
        expect(intercepted, isTrue);
        expect(t.carol.groups.single.memberDeviceIds, contains(phone));
        expect(t.carol.groups.single.hasActiveMember(phone), isFalse);
        expect(sent().recipientStates[phone], DeliveryState.delivered);
        expect(sent().recipientReadAt.containsKey(phone), isFalse);
      },
    );

    Future<void> recoverDroppedPoke({required bool reconnect}) async {
      final t = await joinedPhone();
      final id = t.groupId;
      final desk = t.bob.identity!.deviceId;
      final phone = t.phone.identity!.deviceId;
      final endpoint = t.phone.identity!.irohEndpointId!;
      final laptop = t.bob.identity!.irohEndpointId!;
      final peers = [t.alice, t.bob, t.carol, t.phone];
      final author = t.carol.identity!.deviceId;
      t.bob.setPassOnStepForTesting(Duration.zero);
      if (reconnect) {
        final prefs = t.bob.identity!.connectivity;
        await t.bob.updateGlobalConnectivity(
          prefs.copyWith(
            ownDeviceSync: prefs.ownDeviceSync.withCategory(
              SyncCategory.contacts,
              SyncAmount.off,
            ),
          ),
        );
      }
      t.relay.shouldFailStore = (_, _, _, target, _) => target == phone;
      for (final peer in [t.alice, t.bob, t.carol]) {
        final other = peer.identity!.irohEndpointId!;
        t.network.blockedPairs
          ..add((other, endpoint))
          ..add((endpoint, other));
      }
      const body = 'from the retained journal';
      await t.carol.sendGroupMessage(groupId: id, body: body);
      await t.bob.synchronizeGroupHistory(
        groupId: id,
        peerDeviceId: author,
        passOn: false,
      );
      bool pending() => t.bob.needsGroupCatchUpForTesting(id, phone);
      await settle(peers, until: pending, rounds: 100);
      expect(pending(), isTrue);
      expect(
        t.phone.messagesForGroup(id).where((m) => m.body == body),
        isEmpty,
      );
      // Only the sibling link returns. The author and the owner are
      // still unavailable, and a live copy cannot supply the message.
      t.network.blockedPairs
        ..remove((laptop, endpoint))
        ..remove((endpoint, laptop));
      t.network.holdEnvelope = (envelope) async =>
          envelope.recipientDeviceId == phone &&
          envelope.kind == 'group_message';
      if (reconnect) {
        t.bob.onConnectivityChanged(interfaceLabel: 'none');
        await Future<void>.delayed(Duration.zero);
        expect(pending(), isTrue);
        t.bob.onConnectivityChanged(interfaceLabel: 'wifi');
      } else {
        await t.phone.sendAccountSyncForTesting(desk, {
          'type': 'reach',
          'heard': <String, int>{},
        });
      }
      await settle(
        peers,
        until: () =>
            !pending() &&
            t.phone
                .messagesForGroup(id)
                .any((m) => m.body == body && m.groupHistoryClaimed == false),
        rounds: 250,
      );
      expect(pending(), isFalse);
      final row = t.phone
          .messagesForGroup(id)
          .singleWhere((m) => m.body == body);
      expect(row.senderDeviceId, author);
      expect(row.groupHistoryClaimed, isFalse);
      expect(
        row.groupHistoryEventId,
        t.carol
            .messagesForGroup(id)
            .singleWhere((m) => m.body == body)
            .groupHistoryEventId,
      );
      await t.phone.synchronizeGroupHistory(groupId: id, peerDeviceId: desk);
      expect(
        t.phone.messagesForGroup(id).where((m) => m.body == body),
        hasLength(1),
      );
    }

    test(
      'M29 a dropped sibling poke recovers on reach without a new message',
      timeout: const Timeout(Duration(minutes: 3)),
      () => recoverDroppedPoke(reconnect: false),
    );

    test(
      'M29 a dropped sibling poke recovers on reconnect with contacts off',
      timeout: const Timeout(Duration(minutes: 3)),
      () => recoverDroppedPoke(reconnect: true),
    );

    test(
      'M29 relay-only group files reach a linked phone until its revocation',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(deputyDelay: const Duration(days: 1));
        final peers = [t.alice, t.bob, t.carol, t.phone];
        final phone = t.phone.identity!.deviceId;
        final desk = t.bob.identity!.deviceId;
        final relay = t.relay;
        final groupId = t.groupId;
        bool ready() => peers.every((peer) {
          final group = peer.groups.single;
          final linked = group.memberProfileFor(phone);
          return group.memberDeviceIds.contains(phone) &&
              linked != null &&
              linked.featureCapabilities.contains(
                ApplicationCapability.groupFileRelayV1,
              ) &&
              linked.routeHints.any((hint) => hint.host == 'relay.example');
        });
        await settle(peers, until: ready, rounds: 80);
        expect(
          ready(),
          isTrue,
          reason: [
            for (final peer in peers)
              (
                peer.identity!.displayName,
                peer.identity!.internetRelayHost,
                peer.groups.single.memberDeviceIds.contains(phone),
                peer.groups.single.memberProfileFor(phone)?.routeHints.map(
                  (hint) => hint.host,
                ),
                peer.groups.single.memberProfileFor(phone)?.featureCapabilities,
              ),
          ].toString(),
        );
        for (final peer in peers) {
          expect(peer.groups.single.hasActiveMember(phone), isTrue);
          await peer.updateGlobalConnectivity(
            const GlobalConnectivityPreferences(
              lanEnabled: false,
              cableLinksEnabled: false,
              irohRelayEnabled: false,
              transportPolicies: {
                TransportKind.conestRelay: TransportPolicy.automatic,
              },
            ),
          );
        }
        // Linking uses the in-process direct network. Disable it completely
        // before publication so a stale route cannot satisfy this check.
        t.network.bridges.clear();
        t.network.groupFileHeaders.clear();
        relay.reachableAddresses = {};
        relay.strictLeases = true;
        final routes = <String>{};
        relay.shouldFailStore = (host, port, protocol, recipient, envelope) {
          if (envelope.kind == 'group_file_part') routes.add(host);
          return host != 'relay.example';
        };
        final root = _tempDirRemovedAfterTest('m29-relay-');
        final bytes = Uint8List(300 * 1024 + 17);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = (i * 31 + 9) & 255;
        }
        Future<String> send(String name) async {
          final file = await File('${root.path}/$name').writeAsBytes(bytes);
          return t.alice.publishGroupFile(
            groupId: groupId,
            path: file.path,
            fileName: name,
            mimeType: 'application/octet-stream',
          );
        }

        Future<void> check(MessengerController peer, String event) async {
          expect(
            peer.groupFileVerifiedBytes(event),
            bytes.length,
            reason: [
              for (final side in peers)
                (
                  side.identity!.displayName,
                  side.groupFileSession(event) != null,
                  side.groupFileDownloadState(event),
                  side.groupFileError(event)?.runtimeType,
                  relay.storedEnvelopes.where(
                    (e) => e.recipientDeviceId == side.identity!.deviceId &&
                        e.kind == 'group_history',
                  ).length,
                  relay.storedEnvelopes.where(
                    (e) => e.recipientDeviceId == side.identity!.deviceId &&
                        e.kind == 'group_file_part',
                  ).length,
                  routes,
                ),
            ].toString(),
          );
          final path = peer.groupFilePathFor(event)!;
          expect(listEquals(await File(path).readAsBytes(), bytes), isTrue);
        }

        bool done(MessengerController peer, String event) =>
            peer.groupFileDownloadState(event) == GroupFileDownloadState.complete;
        Iterable<RelayEnvelope> parts(String recipient) =>
            relay.storedEnvelopes.where(
              (e) =>
                  e.kind == 'group_file_part' &&
                  e.recipientDeviceId == recipient &&
                  e.conversationId == groupId,
            );
        final first = await send('before.bin');
        await settle(
          peers,
          until: () => done(t.phone, first) && done(t.bob, first),
          rounds: 250,
        );
        await check(t.phone, first);
        await check(t.bob, first);
        expect(parts(phone).length, greaterThan(1));
        expect(routes, {'relay.example'});
        expect(t.network.groupFileHeaders, isEmpty);
        await t.bob.revokeAccountDevice(phone);
        await settle(
          peers,
          until: () => [t.alice, t.bob, t.carol].every(
            (peer) => !peer.groups.single.memberDeviceIds.contains(phone),
          ),
          rounds: 200,
        );
        for (final peer in [t.alice, t.bob, t.carol]) {
          final head = await peer.currentSignedGroupForTesting(groupId);
          expect(head!.hasActiveMember(phone), isFalse);
          expect(head.hasActiveMember(desk), isTrue);
        }
        relay.storedEnvelopes.clear();
        bytes[0] ^= 0xff;
        final second = await send('after.bin');
        await settle(
          peers,
          until: () => done(t.bob, second) && done(t.carol, second),
          rounds: 250,
        );
        await check(t.bob, second);
        await check(t.carol, second);
        expect(parts(desk).length, greaterThan(1));
        expect(parts(phone), isEmpty);
        expect(t.phone.groupFileSession(second), isNull);
        expect(
          t.phone.messagesForGroup(groupId).where((m) => m.id == second),
          isEmpty,
        );
        // A healthy member still receives manifests while declining all
        // relay file blocks. The other recipient proves the same relay is up.
        await t.bob.updateGlobalConnectivity(
          t.bob.identity!.connectivity.copyWith(
            contentRefusals: const ContentRefusals({
              TransportKind.conestRelay: {ContentClass.fileSmall},
            }),
          ),
        );
        bytes[1] ^= 0xff;
        final third = await send('declined.bin');
        await settle(
          peers,
          until: () =>
              t.bob.groupFileSession(third) != null && done(t.carol, third),
          rounds: 250,
        );
        await check(t.carol, third);
        final declined = t.bob.groupFileSession(third)!;
        expect(declined.download.allowed(t.alice.identity!.deviceId, false), isFalse);
        expect(t.bob.groupFileVerifiedBytes(third), 0);
        expect(t.bob.groupFilePathFor(third), isNull);
        expect(routes, {'relay.example'});
        expect(t.network.groupFileHeaders, isEmpty);
      },
    );

    for (final reversed in [false, true]) {
      for (final approve in [false, true]) {
        test('ambiguous pending device has no decision '
            'reversed=$reversed approve=$approve', () async {
          final vault = _MemoryVaultStore();
          final relay = _FakeRelayClient();
          final original = await _createController(
            relayClient: relay,
            displayName: 'Owner',
            vaultStore: vault,
          );
          final me = original.identity!.deviceId;
          await original.flushPendingChanges();
          original.dispose();
          final lists = GroupFixture().lists;
          final entries = <GroupAccountMember>[];
          final profiles = <GroupMemberProfile>[];
          for (final id in reversed ? ['b', 'a'] : ['a', 'b']) {
            final account = await TestAccount.create(id);
            final laptop = await TestDevice.create('laptop-$id', id);
            final phone = await TestDevice.create('same-phone', id);
            final list = await account.list(1, [laptop, phone]);
            entries.add(GroupAccountMember(
              accountId: id,
              accountKeyBase64: account.keys.publicKeyBase64,
              role: GroupAccountRole.member,
              listVersion: 1,
              listDigest: lists.put(list),
              approvedDeviceIds: [laptop.id],
            ));
            profiles.add(laptop.profile());
          }
          // Leave out the owner profile as a tripwire. Entering history
          // preparation would fail with a different error before signing.
          final group = GroupRecord(
            groupId: 'mixed',
            title: 'Mixed',
            ownerDeviceId: me,
            memberDeviceIds: [me, for (final p in profiles) p.deviceId],
            memberProfiles: profiles,
            memberAccounts: entries,
            adminDeviceIds: [],
            removedDeviceIds: [],
            confirmNewDevices: true,
            membershipVersion: 1,
            createdAt: fixtureEpoch,
            updatedAt: fixtureEpoch,
          );
          vault._snapshot = vault._snapshot.copyWith(
            groups: [group],
            pinnedDeviceLists: lists.toJson(),
          );
          final owner = await _createController(
            relayClient: relay,
            displayName: 'Owner',
            vaultStore: vault,
            createIdentity: false,
          );
          addTearDown(owner.dispose);
          await owner.pollNow(); // Finish startup notifications before counting.
          final before = owner.groups.single;
          expect(owner.groupAccountStatus(group.groupId)!.pendingDeviceIds,
              ['same-phone', 'same-phone']);
          await owner.flushPendingChanges();
          final saved = vault.saveCount;
          final pinned = jsonEncode(vault._snapshot.pinnedDeviceLists);
          var changes = 0;
          owner.addListener(() => changes++);
          Future<void> decide(String id) => owner.decideAccountDevice(
            groupId: group.groupId,
            deviceId: id,
            approve: approve,
          );
          await expectLater(decide('absent'), throwsA(isA<ArgumentError>()
              .having((e) => e.message, 'message', 'That device is not waiting for approval.')));
          await expectLater(decide('same-phone'), throwsA(isA<ArgumentError>()
              .having((e) => e.message, 'message', 'More than one pending device has this ID.')));
          expect(identical(owner.groups.single, before), isTrue);
          expect(changes, 0);
          expect(vault.saveCount, saved);
          expect(jsonEncode(vault._snapshot.pinnedDeviceLists), pinned);
        });
      }
    }

    Future<void> viewPending(
      WidgetTester tester,
      Finder button,
      MessengerController controller,
      String groupId,
    ) async {
      // The signed-history queue was created in the controller's real zone.
      await tester.runAsync(() async {
        await tester.tap(button);
        await controller.currentSignedGroupForTesting(groupId);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('group details distinguish accounts from devices as approval changes', (
      tester,
    ) async {
      final t = (await tester.runAsync(() => joinedPhone(confirmFirst: true)))!;
      final before = t.alice.groups.singleWhere((g) => g.groupId == t.groupId);
      expect(before.memberAccounts, hasLength(1));
      Future<void> show(bool enabled) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: app.GroupDetailsDialog(
                controller: t.alice,
                palette: app.ConestPalette(),
                group: before,
                canaryFeatures: enabled,
              ),
            ),
          ),
        );
        await tester.pump();
      }

      final view = find.text('View pending devices');
      await show(false);
      expect(find.text('Member accounts (1)'), findsNothing);
      expect(find.text('Linked devices need approval to join.'), findsNothing);
      expect(view, findsNothing);
      await show(true);
      expect(find.text('Linked devices need approval to join.'), findsOneWidget);
      expect(find.text('Member accounts (1)'), findsOneWidget);
      expect(find.text('Member · Devices in group: 1'), findsOneWidget);
      expect(find.text('Some devices are awaiting approval.'), findsOneWidget);
      expect(find.textContaining('Devices (3)'), findsOneWidget);
      expect(view, findsOneWidget);
      await viewPending(tester, view, t.alice, t.groupId);
      expect(find.text('Pending device 1 of 1'), findsOneWidget);
      expect(find.text('Account 1 · Member'), findsOneWidget);
      for (final secret in [
        t.phone.identity!.deviceId,
        t.phone.identity!.signingPublicKeyBase64!,
        t.bob.identity!.accountId,
        t.bob.identity!.accountKeyPublicBase64!,
        'Bob phone',
      ]) {
        expect(find.textContaining(secret), findsNothing);
      }
      expect(t.alice.groups.single.membershipVersion, before.membershipVersion);
      expect(
        t.alice.groupAccountStatus(t.groupId)!.pendingDeviceIds,
        [t.phone.identity!.deviceId],
      );
      await tester.runAsync(() async {
        await t.alice.decideAccountDevice(
          groupId: t.groupId,
          deviceId: t.phone.identity!.deviceId,
          approve: true,
        );
        await settle(
          [t.alice, t.bob, t.phone, t.carol],
          until: () => t.alice.groupAccountStatus(t.groupId)!.pendingDeviceIds.isEmpty,
        );
      });
      await tester.pump();
      expect(find.text('Member accounts (1)'), findsOneWidget);
      expect(find.text('Member · Devices in group: 2'), findsOneWidget);
      expect(find.text('Some devices are awaiting approval.'), findsNothing);
      expect(find.text('Pending device 1 of 1'), findsNothing);
      expect(find.text('Account 1 · Member'), findsNothing);
      expect(view, findsNothing);
      expect(find.textContaining('Devices (4)'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a pending device page stays private and resets on list change',
      (tester) async {
        final t = (await tester.runAsync(
          () => joinedPhone(confirmFirst: true, ownerWrites: false),
        ))!;
        final owner = t.alice;
        final id = t.groupId;
        final bob = t.bob.identity!;
        final keys = AccountKeys(
          publicKeyBase64: bob.accountKeyPublicBase64!,
          privateKeyBase64: bob.accountKeyPrivateBase64!,
        );
        final old = t.bob.accountDevices!;
        Future<void> update(int version) async {
          await tester.runAsync(() async {
            final list = await AccountDeviceList.issue(
              account: keys,
              accountId: bob.accountId,
              version: version,
              devices: [
                ...old.devices,
                await impostorCert(keys, bob.accountId, 'private-device'),
              ],
              issuedAt: DateTime.now().toUtc(),
            );
            await owner.handleGroupDevicesForTesting(id, bob.deviceId, {
              'lists': [list.toJson()],
            });
          });
        }

        await update(old.version + 1);
        expect(owner.groupAccountStatus(id)!.pendingDeviceIds, hasLength(2));
        const locale = Locale('ar');
        final strings = lookupAppLocalizations(locale);
        await tester.pumpWidget(
          MaterialApp(
            locale: locale,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: app.GroupDetailsDialog(
                controller: owner,
                group: owner.groups.single,
                palette: app.ConestPalette(),
                canaryFeatures: true,
              ),
            ),
          ),
        );
        await tester.pump();
        final view = find.text(strings.groupViewPendingDevices);
        await viewPending(tester, view, owner, id);
        final page = find.text(strings.groupPendingDevicePage(1, 2));
        expect(page, findsOneWidget);
        final context = tester.element(page);
        expect(Directionality.of(context), TextDirection.rtl);
        final material = MaterialLocalizations.of(context);
        await viewPending(
          tester,
          find.byTooltip(material.nextPageTooltip),
          owner,
          id,
        );
        expect(find.text(strings.groupPendingDevicePage(2, 2)), findsOneWidget);
        expect(find.textContaining('private-device'), findsNothing);
        expect(find.textContaining('impostor'), findsNothing);
        await viewPending(
          tester,
          find.byTooltip(material.previousPageTooltip),
          owner,
          id,
        );
        expect(page, findsOneWidget);
        await update(old.version + 2);
        await tester.pump();
        expect(page, findsNothing);
        expect(view, findsOneWidget);
        await viewPending(tester, view, owner, id);
        expect(page, findsOneWidget);
        await tester.tap(find.byTooltip(material.closeButtonTooltip).first);
        await tester.pump();
        expect(page, findsNothing);
        expect(view, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('pending device details follow the signed roles while open', (
      tester,
    ) async {
      final t = (await tester.runAsync(
        () => joinedPhone(confirmFirst: true, ownerWrites: false),
      ))!;
      final id = t.groupId;
      final phone = t.phone.identity!.deviceId;
      final bob = t.bob.identity!.deviceId;
      final carol = t.carol.identity!.deviceId;
      final view = find.text('View pending devices');

      Future<void> show(MessengerController controller) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: app.GroupDetailsDialog(
                controller: controller,
                palette: app.ConestPalette(),
                group: controller.groups.single,
                canaryFeatures: true,
              ),
            ),
          ),
        );
        await tester.pump();
      }

      Future<void> changeRole(String target, GroupMemberRole role) async {
        await tester.runAsync(() async {
          await t.alice.setGroupMemberRole(
            groupId: id,
            memberDeviceId: target,
            role: role,
          );
          await settle([
            t.alice,
            t.bob,
            t.carol,
            t.phone,
          ], until: () => t.carol.groupRoleFor(id, target) == role);
        });
        expect(t.carol.groupRoleFor(id, target), role);
        expect(t.carol.groupAccountStatus(id)!.pendingDeviceIds, [phone]);
        await tester.pump();
      }

      await tester.runAsync(() async {
        await t.carol.handleGroupDevicesForTesting(id, bob, {
          'lists': [t.bob.accountDevices!.toJson()],
        });
      });
      await show(t.carol);
      expect(find.text('Some devices are awaiting approval.'), findsOneWidget);
      expect(view, findsNothing);
      await changeRole(carol, GroupMemberRole.moderator);
      expect(view, findsNothing);
      await changeRole(carol, GroupMemberRole.admin);
      await viewPending(tester, view, t.carol, id);
      expect(find.text('Account 1 · Member'), findsOneWidget);

      // Promotion makes Bob's account owner-only. Forget the old attribution
      // even though the same device is still pending.
      await changeRole(bob, GroupMemberRole.admin);
      expect(find.text('Account 1 · Member'), findsNothing);
      await viewPending(tester, view, t.carol, id);
      expect(find.text('Account status unavailable'), findsOneWidget);
      expect(find.text('Account 1 · Admin'), findsNothing);
      expect(find.textContaining('Only the owner'), findsNothing);
      await show(t.alice);
      await viewPending(tester, view, t.alice, id);
      expect(find.text('Account 1 · Admin'), findsOneWidget);
      expect(t.alice.groupAccountStatus(id)!.pendingDeviceIds, [phone]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test(
      'M29 a pending or excluded phone cannot read group mirrors or pages',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(confirmFirst: true);
        final id = t.groupId;
        final chat = 'group:$id';
        final phone = t.phone.identity!.deviceId;
        final desk = t.bob.identity!.deviceId;
        final peers = [t.alice, t.bob, t.carol, t.phone];
        Future<void> check(String body) async {
          expect(t.phone.groups.where((g) => g.groupId == id), isEmpty);
          expect(t.bob.chatDigestsForTesting().containsKey(chat), isFalse);
          await t.carol.sendGroupMessage(groupId: id, body: body);
          await settle(
            peers,
            until: () => t.bob.messagesForGroup(id).any((m) => m.body == body),
            rounds: 100,
          );
          expect(t.bob.messagesForGroup(id).where((m) => m.body == body), hasLength(1));
          final served = t.bob.historyPagesServedForTesting(phone);
          await t.phone.sendAccountSyncForTesting(desk, {
            'type': 'history_req',
            'chats': [{'chat': chat}],
          });
          await settle(peers, rounds: 6);
          expect(t.bob.historyPagesServedForTesting(phone), served);
          expect(t.bob.queuedSyncForTesting('group_message', phone), 0);
          expect(t.bob.queuedSyncForTesting('group_state', phone), 0);
          expect(t.bob.queuedSyncEventsForTesting('history_page', phone)
              .where((e) => e['chat'] == chat), isEmpty);
          expect(t.phone.groups.where((g) => g.groupId == id), isEmpty);
        }
        await check('before approval');
        await t.alice.decideAccountDevice(groupId: id, deviceId: phone, approve: false);
        await settle(
          peers,
          until: () => t.bob.groups.single.memberAccounts.single.excludedDeviceIds.contains(phone),
          rounds: 100,
        );
        expect(t.bob.groups.single.memberAccounts.single.excludedDeviceIds, contains(phone));
        await check('after exclusion');
      },
    );

    test(
      'in a group that confirms new devices a new device waits, and an admin '
      'decides',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(confirmFirst: true);
        final all = [t.alice, t.bob, t.carol, t.phone];
        final phoneId = t.phone.identity!.deviceId;
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        expect(of(t.alice).hasActiveMember(phoneId), isFalse);
        expect(of(t.carol).hasActiveMember(phoneId), isFalse);
        expect(
          t.alice.groupAccountStatus(t.groupId)!.pendingDeviceIds,
          contains(phoneId),
        );
        await expectLater(
          t.carol.decideAccountDevice(
            groupId: t.groupId,
            deviceId: phoneId,
            approve: true,
          ),
          throwsA(isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            'Only an admin can decide on new devices.',
          )),
        );
        await t.alice.decideAccountDevice(
          groupId: t.groupId,
          deviceId: phoneId,
          approve: true,
        );
        await settle(
          all,
          until: () =>
              of(t.carol).hasActiveMember(phoneId) &&
              t.phone.groups.any((g) => g.groupId == t.groupId) &&
              of(t.phone).memberDeviceIds.contains(phoneId),
          rounds: 200,
        );
        expect(of(t.carol).hasActiveMember(phoneId), isTrue);
        expect(of(t.phone).hasActiveMember(phoneId), isTrue);
        expect(of(t.alice).memberDeviceIds, contains(phoneId));
        expect(
          of(t.alice).memberAccounts.single.approvedDeviceIds,
          contains(phoneId),
        );
      },
    );

    for (final decision in ['approve', 'deny', 'disable']) {
      test(
        'M29 $decision carries a simultaneous signed device revocation',
        timeout: const Timeout(Duration(minutes: 3)),
        () async {
          final t = await joinedPhone(
            confirmFirst: true,
            ownerWrites: false,
            deputyDelay: const Duration(days: 1),
          );
          final owner = t.alice;
          final id = t.groupId;
          final bob = t.bob.identity!;
          final phone = t.phone.identity!.deviceId;
          final keys = AccountKeys(
            publicKeyBase64: bob.accountKeyPublicBase64!,
            privateKeyBase64: bob.accountKeyPrivateBase64!,
          );
          await owner.decideAccountDevice(
            groupId: id,
            deviceId: phone,
            approve: true,
          );
          final before = (await owner.currentSignedGroupForTesting(id))!;
          expect(before.hasActiveMember(phone), isTrue);
          final old = t.bob.accountDevices!;
          const tablet = 'new-tablet';
          final at = DateTime.now().toUtc();
          final updated = await AccountDeviceList.issue(
            account: keys,
            accountId: bob.accountId,
            version: old.version + 1,
            devices: [
              for (final cert in old.devices)
                if (cert.deviceId != phone) cert,
              if (decision != 'disable')
                await impostorCert(keys, bob.accountId, tablet, linkedAt: at),
            ],
            revoked: {...old.revoked, phone: at},
            issuedAt: at,
          );
          await owner.handleGroupDevicesForTesting(id, bob.deviceId, {
            'lists': [updated.toJson()],
          });
          expect(owner.groups.single.hasActiveMember(phone), isFalse);
          if (decision == 'disable') {
            await owner.setConfirmNewDevices(id, false);
          } else {
            final reviewed = await owner.reviewAccountDevice(
              groupId: id,
              deviceId: tablet,
            );
            await owner.decideReviewedAccountDevice(
              reviewed,
              approve: decision == 'approve',
            );
          }
          final signed = (await owner.currentSignedGroupForTesting(id))!;
          final account = signed.memberAccounts.single;
          expect(signed.membershipVersion, before.membershipVersion + 1);
          expect(account.listVersion, updated.version);
          expect(account.approvedDeviceIds, isNot(contains(phone)));
          expect(signed.hasActiveMember(phone), isFalse);
          expect(signed.hasActiveMember(bob.deviceId), isTrue);
          expect(signed.hasActiveMember(tablet), decision == 'approve');
          expect(account.excludedDeviceIds.contains(tablet), decision == 'deny');
          expect(signed.confirmNewDevices, decision != 'disable');
        },
      );
    }

    test(
      'turning confirmation on pins the identity of a sibling awaiting projection',
      () async {
        final t = await joinedPhone(
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
        );
        final owner = t.alice;
        const phone = 'other-phone';
        final bob = t.bob.identity!;
        final keys = AccountKeys(
          publicKeyBase64: bob.accountKeyPublicBase64!,
          privateKeyBase64: bob.accountKeyPrivateBase64!,
        );
        final old = t.bob.accountDevices!;
        Future<void> refresh(int version) async {
          final next = await AccountDeviceList.issue(
            account: keys,
            accountId: bob.accountId,
            version: version,
            devices: [
              ...old.devices,
              await impostorCert(keys, bob.accountId, phone),
            ],
            issuedAt: DateTime.now().toUtc(),
          );
          await owner.handleGroupDevicesForTesting(t.groupId, bob.deviceId, {
            'lists': [next.toJson()],
          });
        }

        await refresh(old.version + 1);
        await owner.setConfirmNewDevices(t.groupId, true);
        final before = await owner.currentSignedGroupForTesting(t.groupId);
        expect(before!.memberDeviceIds, isNot(contains(phone)));
        expect(before.memberAccounts.single.approvedDeviceIds, contains(phone));
        expect(owner.groups.single.hasActiveMember(phone), isTrue);
        await refresh(old.version + 2);
        expect(owner.groups.single.hasActiveMember(phone), isFalse);
        expect(owner.groups.single.hasActiveMember(bob.deviceId), isTrue);
        expect(owner.groups.single.membershipVersion, before.membershipVersion);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    for (final scenario in [
      'delay',
      'restart',
      'missing',
      'changed keys',
      'revoked',
      'profile refresh',
      'profile refresh then reset',
      'denied',
      'save fails',
      'late revocation',
    ]) {
      test('elevated sibling approval: $scenario', () async {
        final vault = _DelayedVaultStore();
        DateTime? now;
        DateTime clock() => now ?? DateTime.now().toUtc();
        final t = await joinedPhone(
          aliceVault: vault,
          aliceClock: clock,
          confirmFirst: true,
          ownerWrites: false,
          manageOwner: false,
          deputyDelay: const Duration(days: 1),
        );
        var owner = t.alice;
        addTearDown(() => owner.dispose());
        final id = t.groupId;
        final bob = t.bob.identity!;
        final phone = t.phone.identity!.deviceId;
        final role = scenario == 'restart'
            ? GroupMemberRole.moderator
            : GroupMemberRole.admin;
        await owner.setGroupMemberRole(
          groupId: id,
          memberDeviceId: bob.deviceId,
          role: role,
        );
        // Earlier observations are keyed only by device ID. An approval
        // cannot safely take credit for time before the reviewed identity.
        final approvedAt = clock().add(const Duration(days: 2));
        now = approvedAt;
        final review = await owner.reviewAccountDevice(
          groupId: id,
          deviceId: phone,
        );
        if (scenario == 'save fails') {
          await owner.flushPendingChanges();
          final before = await owner.currentSignedGroupForTesting(id);
          vault.failSaves = true;
          try {
            await expectLater(
              owner.decideReviewedAccountDevice(review, approve: true),
              throwsA(isA<FileSystemException>()),
            );
          } finally {
            vault.failSaves = false;
          }
          final after = await owner.currentSignedGroupForTesting(id);
          expect(after!.membershipVersion, before!.membershipVersion);
          expect(owner.groupAccountStatus(id)!.pendingDeviceIds, [phone]);
          expect(owner.groups.single.hasActiveMember(phone), isFalse);
          return;
        }
        await owner.decideReviewedAccountDevice(
          review,
          approve: scenario != 'denied',
        );
        GroupRecord current() => owner.groups.single;
        expect(current().roleFor(bob.deviceId), role);
        expect(current().memberDeviceIds, isNot(contains(phone)));
        expect(
          current().roleFor(phone),
          scenario == 'denied' ? isNull : GroupMemberRole.member,
        );
        expect(owner.groupAccountStatus(id)!.pendingDeviceIds, isEmpty);
        final accepted = await owner.currentSignedGroupForTesting(id);
        expect(accepted!.roleFor(phone), isNull);
        Future<void> restart(DateTime at) async {
          await owner.flushPendingChanges();
          expect(
            vault._snapshot.groupDeviceFirstSeen['$id|$phone'],
            approvedAt.toIso8601String(),
          );
          owner.dispose();
          await vault.closeGroupHistory();
          vault._snapshot = VaultSnapshot.fromJson(
            jsonDecode(jsonEncode(vault._snapshot.toJson()))
                as Map<String, dynamic>,
          );
          if (scenario == 'missing') {
            vault._snapshot = vault._snapshot.copyWith(
              groupDeviceFirstSeen: const {},
            );
          }
          now = at;
          owner = await _createController(
            relayClient: _FakeRelayClient(),
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
            nowProvider: clock,
          );
          owner.setOwnerWriterDelayForTesting(const Duration(days: 1));
        }

        if (scenario == 'restart' || scenario == 'missing') {
          await restart(approvedAt.add(const Duration(hours: 12)));
          expect(current().roleFor(phone), GroupMemberRole.member);
        }
        now = approvedAt.add(const Duration(hours: 23, minutes: 59));
        await owner.runOwnerWriterForTesting(id);
        expect(current().memberDeviceIds, isNot(contains(phone)));
        if (scenario == 'changed keys' ||
            scenario == 'revoked' ||
            scenario.startsWith('profile refresh') ||
            scenario == 'late revocation') {
          final keys = AccountKeys(
            publicKeyBase64: bob.accountKeyPublicBase64!,
            privateKeyBase64: bob.accountKeyPrivateBase64!,
          );
          final old = t.bob.accountDevices!;
          // This case isolates the promotion clock. An actual contact
          // profile publication racing signing is exercised below.
          final revoked = scenario == 'revoked' || scenario.startsWith('profile refresh');
          final replacement = await AccountDeviceList.issue(
            account: keys,
            accountId: bob.accountId,
            version: old.version + 1,
            devices: [
              for (final cert in old.devices)
                if (!revoked || cert.deviceId != phone)
                  if (cert.deviceId == phone && scenario == 'changed keys')
                    await impostorCert(
                      keys,
                      bob.accountId,
                      phone,
                      linkedAt: clock(),
                    )
                  else
                    cert,
            ],
            revoked: {
              if (scenario == 'changed keys') 'retired': clock(),
              if (revoked) phone: clock(),
            },
            issuedAt: clock(),
          );
          await owner.handleGroupDevicesForTesting(id, bob.deviceId, {
            'lists': [replacement.toJson()],
          });
          expect(current().hasActiveMember(phone), scenario == 'late revocation');
        }
        now = approvedAt.add(const Duration(hours: 24));
        if (scenario.startsWith('profile refresh')) {
          await owner.flushPendingChanges();
          final before = (await owner.currentSignedGroupForTesting(id))!;
          final revision = current().profileRevision;
          final started = vault.writeStarted = Completer<void>();
          final release = vault.releaseWrite = Completer<void>();
          owner.setOwnerWriterDelayForTesting(const Duration(milliseconds: 50));
          final refused = expectLater(
            owner.runOwnerWriterForTesting(id),
            throwsStateError,
          );
          try {
            await started.future.timeout(const Duration(seconds: 5));
            await t.bob.updateDisplayName('Bob after profile refresh');
            await t.bob.updateShareIdentifyingCarriersWithGroups(
              t.bob.identity!.connectivity.shareIdentifyingCarriersWithGroups,
            );
            await _waitForIroh(
              () => current().profileRevision > revision,
              reason:
                  'The profile refresh did not interrupt the held publication.',
            );
            // Recovery must proceed from the local journal without another
            // inbound announcement accidentally scheduling the next attempt.
            final recipient = owner.identity!.deviceId;
            t.network.holdEnvelope = (envelope) async =>
                envelope.recipientDeviceId == recipient;
            t.relay.shouldFailStore = (_, _, _, target, _) =>
                target == recipient;
          } finally {
            release.complete();
          }
          await refused;
          if (scenario.endsWith('then reset')) {
            await owner.resetIdentity();
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(vault._snapshot.identity, isNull);
            expect(vault._snapshot.groups, isEmpty);
            return;
          }
          expect(current().hasActiveMember(phone), isFalse);
          await _waitForIroh(
            () => current().membershipVersion > before.membershipVersion,
            reason: 'The automatic writer did not retry the superseded record.',
          );
          final accepted = (await owner.currentSignedGroupForTesting(id))!;
          expect(accepted.hasActiveMember(phone), isFalse);
          expect(accepted.roleFor(phone), isNull);
          expect(
            accepted.memberAccounts.single.listVersion,
            greaterThan(before.memberAccounts.single.listVersion),
          );
          return;
        }
        if (scenario == 'late revocation') {
          await owner.flushPendingChanges();
          final started = vault.writeStarted = Completer<void>();
          final release = vault.releaseWrite = Completer<void>();
          final writer = owner.runOwnerWriterForTesting(id);
          final refused = expectLater(writer, throwsStateError);
          Future<void>? changed;
          try {
            await started.future.timeout(const Duration(seconds: 5));
            final keys = AccountKeys(
              publicKeyBase64: bob.accountKeyPublicBase64!,
              privateKeyBase64: bob.accountKeyPrivateBase64!,
            );
            final old = t.bob.accountDevices!;
            final newer = await AccountDeviceList.issue(
              account: keys,
              accountId: bob.accountId,
              version: old.version + 2,
              devices: old.devices
                  .where((cert) => cert.deviceId != phone)
                  .toList(),
              revoked: {phone: clock()},
              issuedAt: clock(),
            );
            changed = owner.handleGroupDevicesForTesting(id, bob.deviceId, {
              'lists': [newer.toJson()],
            });
            await _waitForIroh(() => !current().hasActiveMember(phone));
          } finally {
            release.complete();
          }
          await changed;
          await refused;
          final signed = await owner.currentSignedGroupForTesting(id);
          expect(signed!.roleFor(phone), isNull);
          return;
        }
        await owner.runOwnerWriterForTesting(id);
        if (scenario == 'changed keys') {
          await restart(approvedAt.add(const Duration(hours: 25)));
          await owner.runOwnerWriterForTesting(id);
          expect(
            current().memberAccounts.single.listDigest,
            accepted.memberAccounts.single.listDigest,
          );
          expect(
            owner.groupAccountStatus(id)!.unverifiedDeviceIds,
            contains(phone),
          );
        }
        final granted = scenario == 'delay' || scenario == 'restart';
        final signed = await owner.currentSignedGroupForTesting(id);
        expect(signed!.roleFor(phone), granted ? role : isNull);
        if (scenario == 'missing') {
          expect(current().roleFor(phone), GroupMemberRole.member);
          now = approvedAt.add(const Duration(hours: 36));
          await owner.runOwnerWriterForTesting(id);
          expect(current().roleFor(phone), role);
        } else {
          expect(current().roleFor(phone), granted ? role : isNull);
        }
      });
    }

    for (final scenario in [
      'switch off with pending phone',
      'switch on after key change',
      'switch on after lost revocation',
      'review after lost revocation',
      'review after key change',
    ]) {
      test('confirmation snapshot: $scenario', () async {
        final review = scenario.startsWith('review');
        final off = scenario.startsWith('switch off');
        final t = await joinedPhone(
          confirmFirst: review || off,
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
        );
        final owner = t.alice;
        final bob = t.bob.identity!;
        final phone = t.phone.identity!.deviceId;
        final keys = AccountKeys(
          publicKeyBase64: bob.accountKeyPublicBase64!,
          privateKeyBase64: bob.accountKeyPrivateBase64!,
        );
        final old = t.bob.accountDevices!;
        final before = await owner.currentSignedGroupForTesting(t.groupId);
        Future<void> offer(int step, {bool revoke = false}) async {
          final next = await AccountDeviceList.issue(
            account: keys,
            accountId: bob.accountId,
            version: old.version + step,
            devices: [
              for (final cert in old.devices)
                if (cert.deviceId == phone && scenario.endsWith('key change'))
                  await impostorCert(keys, bob.accountId, phone)
                else
                  cert,
            ],
            revoked: {if (revoke) 'retired': old.issuedAt},
            issuedAt: old.issuedAt,
          );
          await owner.handleGroupDevicesForTesting(t.groupId, bob.deviceId, {
            'lists': [next.toJson()],
          });
        }

        if (scenario.endsWith('lost revocation')) {
          await offer(1, revoke: true);
        }
        if (!off) await offer(2);
        if (review || off) {
          expect(
            owner.groupAccountStatus(t.groupId)!.pendingDeviceIds,
            contains(phone),
          );
        }
        await expectLater(
          review
              ? owner.reviewAccountDevice(groupId: t.groupId, deviceId: phone)
              : owner.setConfirmNewDevices(t.groupId, !off),
          throwsStateError,
        );
        final after = await owner.currentSignedGroupForTesting(t.groupId);
        expect(after!.membershipVersion, before!.membershipVersion);
        expect(after.confirmNewDevices, before.confirmNewDevices);
        expect(owner.groups.single.hasActiveMember(phone), !(review || off));
      });
    }

    for (final replaceCert in [false, true]) {
      test(
        'a review cannot decide after list replacement cert=$replaceCert',
        () async {
          final vault = _MemoryVaultStore();
          final t = await joinedPhone(
            confirmFirst: true,
            ownerWrites: false,
            deputyDelay: const Duration(days: 1),
            aliceVault: vault,
          );
          final owner = t.alice;
          final phone = t.phone.identity!.deviceId;
          final bob = t.bob.identity!;
          final review = await owner.reviewAccountDevice(
            groupId: t.groupId,
            deviceId: phone,
          );
          expect(review.accountId, bob.accountId);
          expect(review.accountKeyBase64, bob.accountKeyPublicBase64);
          expect(review.certificate.deviceId, phone);
          expect(
            review.certificate.signingKeyBase64,
            t.phone.identity!.signingPublicKeyBase64,
          );
          await expectLater(
            t.carol.decideReviewedAccountDevice(review, approve: true),
            throwsStateError,
          );
          final keys = AccountKeys(
            publicKeyBase64: bob.accountKeyPublicBase64!,
            privateKeyBase64: bob.accountKeyPrivateBase64!,
          );
          final old = t.bob.accountDevices!;
          final replacement = await AccountDeviceList.issue(
            account: keys,
            accountId: bob.accountId,
            version: old.version + 1,
            devices: [
              for (final cert in old.devices)
                if (replaceCert && cert.deviceId == phone)
                  await impostorCert(keys, bob.accountId, phone)
                else
                  cert,
            ],
            issuedAt: DateTime.now().toUtc(),
          );
          await owner.handleGroupDevicesForTesting(t.groupId, bob.deviceId, {
            'lists': [replacement.toJson()],
          });
          expect(
            owner.groupAccountStatus(t.groupId)!.pendingDeviceIds,
            contains(phone),
          );
          await owner.flushPendingChanges();
          final before = await owner.currentSignedGroupForTesting(t.groupId);
          final saves = vault.saveCount;
          final pinned = jsonEncode(vault._snapshot.pinnedDeviceLists);
          for (final approve in [false, true]) {
            await expectLater(
              owner.decideReviewedAccountDevice(review, approve: approve),
              throwsStateError,
            );
          }
          final after = await owner.currentSignedGroupForTesting(t.groupId);
          expect(after!.membershipVersion, before!.membershipVersion);
          expect(vault.saveCount, saves);
          expect(jsonEncode(vault._snapshot.pinnedDeviceLists), pinned);
          expect(
            owner.groupAccountStatus(t.groupId)!.pendingDeviceIds,
            contains(phone),
          );
          if (!replaceCert) {
            final fresh = await owner.reviewAccountDevice(
              groupId: t.groupId,
              deviceId: phone,
            );
            await owner.decideReviewedAccountDevice(fresh, approve: false);
            expect(
              owner.groupAccountStatus(t.groupId)!.pendingDeviceIds,
              isEmpty,
            );
          }
        },
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }

    test(
      'M29 same-profile reload binds a fresh review to the reopened journal',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final t = await joinedPhone(
          aliceVault: _MemoryVaultStore(),
          confirmFirst: true,
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
        );
        final owner = t.alice;
        final phone = t.phone.identity!.deviceId;
        final bob = t.bob.identity!.deviceId;
        final id = t.groupId;
        final stale = await owner.reviewAccountDevice(
          groupId: id,
          deviceId: phone,
        );
        await owner.flushPendingChanges();
        await owner.initialize();
        await expectLater(
          owner.decideReviewedAccountDevice(stale, approve: true),
          throwsStateError,
        );
        await owner.handleGroupDevicesForTesting(id, bob, {
          'lists': [t.bob.accountDevices!.toJson()],
        });
        final fresh = await owner.reviewAccountDevice(
          groupId: id,
          deviceId: phone,
        );
        await owner.decideReviewedAccountDevice(fresh, approve: true);
        final accepted = (await owner.currentSignedGroupForTesting(id))!;
        expect(accepted.hasActiveMember(phone), isTrue);
        await owner.flushPendingChanges();
        await owner.initialize();
        final replay = (await owner.currentSignedGroupForTesting(id))!;
        expect(replay.membershipVersion, accepted.membershipVersion);
        expect(replay.hasActiveMember(phone), isTrue);
        expect(owner.groups.single.hasActiveMember(phone), isTrue);
      },
    );

    test(
      'M29 offline restart retains a revocation beyond 512 older lists',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final vault = _MemoryVaultStore();
        final t = await joinedPhone(
          deputyDelay: const Duration(days: 1),
          aliceVault: vault,
          manageOwner: false,
        );
        var owner = t.alice;
        addTearDown(() => owner.dispose());
        owner.setOwnerWriterDelayForTesting(const Duration(days: 1));
        final phone = t.phone.identity!.deviceId;
        final bob = t.bob.identity!.deviceId;
        expect(owner.groups.single.hasActiveMember(phone), isTrue);
        await t.bob.revokeAccountDevice(phone);
        await owner.handleGroupDevicesForTesting(t.groupId, bob, {
          'lists': [t.bob.accountDevices!.toJson()],
        });
        expect(owner.groups.single.hasActiveMember(phone), isFalse);
        expect(owner.groups.single.memberDeviceIds, contains(phone));
        await owner.flushPendingChanges();
        owner.dispose();
        await vault.closeGroupHistory();
        final unrelated = await TestAccount.create('unrelated');
        final older = <Map<String, dynamic>>[
          for (var i = 1; i <= 512; i++)
            {'list': (await unrelated.list(i, [])).toJson(), 'pinned': true},
        ];
        vault._snapshot = vault._snapshot.copyWith(
          pinnedDeviceLists: [...older, ...vault._snapshot.pinnedDeviceLists],
        );
        owner = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          createIdentity: false,
        );
        expect(owner.groups.single.hasActiveMember(phone), isFalse);
        expect(owner.groups.single.hasActiveMember(bob), isTrue);
        expect(owner.groups.single.memberDeviceIds, contains(phone));
      },
    );

    test(
      'M29 a revocation overtakes enabling device confirmation',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final vault = _DelayedVaultStore();
        final t = await joinedPhone(
          ownerWrites: false,
          deputyDelay: const Duration(days: 1),
          aliceVault: vault,
        );
        final owner = t.alice;
        final phone = t.phone.identity!.deviceId;
        final before = await owner.currentSignedGroupForTesting(t.groupId);
        expect(owner.groups.single.hasActiveMember(phone), isTrue);
        await owner.flushPendingChanges();
        final started = vault.writeStarted = Completer<void>();
        final release = vault.releaseWrite = Completer<void>();
        final refused = expectLater(
          owner.setConfirmNewDevices(t.groupId, true),
          throwsStateError,
        );
        Future<void>? changed;
        try {
          await started.future.timeout(const Duration(seconds: 5));
          await t.bob.revokeAccountDevice(phone);
          changed = owner.handleGroupDevicesForTesting(
            t.groupId,
            t.bob.identity!.deviceId,
            {'lists': [t.bob.accountDevices!.toJson()]},
          );
          await _waitForIroh(() => !owner.groups.single.hasActiveMember(phone));
        } finally {
          release.complete();
        }
        await changed;
        await refused;
        final after = await owner.currentSignedGroupForTesting(t.groupId);
        expect(after!.membershipVersion, before!.membershipVersion);
        expect(after.confirmNewDevices, isFalse);
        expect(after.memberAccounts.single.approvedDeviceIds, isEmpty);
      },
    );

    for (final (approve, change) in [
      (false, 'revocation'),
      (true, 'revocation'),
      (true, 'replacement list'),
    ]) {
      test(
        '$change overtakes a pending device decision: $approve',
        () async {
          final vault = _DelayedVaultStore();
          final t = await joinedPhone(
            confirmFirst: true,
            ownerWrites: false,
            deputyDelay: const Duration(days: 1),
            aliceVault: vault,
          );
          final owner = t.alice;
          final phone = t.phone.identity!.deviceId;
          final bob = t.bob.identity!;
          final before = await owner.currentSignedGroupForTesting(t.groupId);
          final version = before!.membershipVersion;
          await owner.flushPendingChanges();
          final started = vault.writeStarted = Completer<void>();
          final release = vault.releaseWrite = Completer<void>();
          final decision = owner.decideAccountDevice(
            groupId: t.groupId,
            deviceId: phone,
            approve: approve,
          );
          final refused = expectLater(decision, throwsStateError);
          Future<void>? changed;
          try {
            await started.future.timeout(const Duration(seconds: 5));
            final revoke = change == 'revocation';
            final AccountDeviceList replacement;
            if (revoke) {
              await t.bob.revokeAccountDevice(phone);
              replacement = t.bob.accountDevices!;
            } else {
              final keys = AccountKeys(
                publicKeyBase64: bob.accountKeyPublicBase64!,
                privateKeyBase64: bob.accountKeyPrivateBase64!,
              );
              final old = t.bob.accountDevices!;
              replacement = await AccountDeviceList.issue(
                account: keys,
                accountId: bob.accountId,
                version: old.version + 1,
                devices: [
                  ...old.devices,
                  await impostorCert(keys, bob.accountId, 'extra-phone'),
                ],
                issuedAt: DateTime.now().toUtc(),
              );
            }
            changed = owner.handleGroupDevicesForTesting(
              t.groupId,
              bob.deviceId,
              {
                'lists': [replacement.toJson()],
              },
            );
            await _waitForIroh(() {
              final pending = owner
                  .groupAccountStatus(t.groupId)!
                  .pendingDeviceIds;
              return revoke
                  ? !pending.contains(phone)
                  : pending.contains(phone) && pending.contains('extra-phone');
            });
            expect(owner.groups.single.membershipVersion, version);
          } finally {
            release.complete();
          }
          await changed;
          await refused;
          final signed = await owner.currentSignedGroupForTesting(t.groupId);
          expect(signed!.membershipVersion, version);
          expect(
            signed.memberAccounts.single.approvedDeviceIds,
            isNot(contains(phone)),
          );
          expect(
            signed.memberAccounts.single.excludedDeviceIds,
            isNot(contains(phone)),
          );
          expect(owner.groups.single.hasActiveMember(phone), isFalse);
        },
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }

    test(
      'a refused new device stays out',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(confirmFirst: true);
        final phoneId = t.phone.identity!.deviceId;
        await t.alice.decideAccountDevice(
          groupId: t.groupId,
          deviceId: phoneId,
          approve: false,
        );
        final group = t.alice.groups.firstWhere((g) => g.groupId == t.groupId);
        expect(
          group.memberAccounts.single.excludedDeviceIds,
          contains(phoneId),
        );
        expect(group.hasActiveMember(phoneId), isFalse);
        expect(
          t.alice.groupAccountStatus(t.groupId)!.pendingDeviceIds,
          isNot(contains(phoneId)),
        );
      },
    );

    test(
      'a list that names another member\'s device id is never pinned, and the '
      'owner can still sign the next record',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final t = await joinedPhone(ownerWrites: false);
        GroupRecord of(MessengerController c) =>
            c.groups.firstWhere((g) => g.groupId == t.groupId);
        final bob = t.bob.identity!;
        final accountKeys = AccountKeys(
          publicKeyBase64: bob.accountKeyPublicBase64!,
          privateKeyBase64: bob.accountKeyPrivateBase64!,
        );
        final carolId = t.carol.identity!.deviceId;
        final impostor = await TestDevice.create(carolId, bob.accountId);
        final laptop = t.bob.accountDevices!.devices.first;
        final cert = await DeviceCert.issue(
          account: accountKeys,
          accountId: bob.accountId,
          deviceId: carolId,
          encryptionKeyBase64: impostor.encryptionPublicKey,
          signingKeyBase64: impostor.signingPublicKey,
          irohEndpointId: impostor.iroh,
          name: 'impostor',
          linkedAt: fixtureEpoch,
          proofSignatureBase64: await signEd25519(
            DeviceCert.proofBytes(
              accountId: bob.accountId,
              accountKeyBase64: accountKeys.publicKeyBase64,
              deviceId: carolId,
              encryptionKeyBase64: impostor.encryptionPublicKey,
              signingKeyBase64: impostor.signingPublicKey,
              irohEndpointId: impostor.iroh,
            ),
            publicKeyBase64: impostor.signingPublicKey,
            privateKeyBase64: impostor.signingPrivateKey,
          ),
        );
        final hostile = await AccountDeviceList.issue(
          account: accountKeys,
          accountId: bob.accountId,
          version: 9,
          devices: [laptop, cert],
          issuedAt: DateTime.now().toUtc(),
        );
        final before = of(t.alice).membershipVersion;
        await t.alice.handleGroupDevicesForTesting(t.groupId, bob.deviceId, {
          'version': 1,
          'groupId': t.groupId,
          'type': 'devices',
          'lists': [hostile.toJson()],
        });
        await t.alice.runOwnerWriterForTesting(t.groupId);
        // Nothing was signed with the colliding list, and carol is still
        // carol.
        expect(of(t.alice).membershipVersion, before);
        expect(
          of(t.alice).memberProfileFor(carolId)!.accountId,
          t.carol.identity!.accountId,
        );
        expect(of(t.alice).hasActiveMember(carolId), isTrue);
        // The owner can still sign: the next record goes through.
        await t.alice.setGroupMemberRole(
          groupId: t.groupId,
          memberDeviceId: bob.deviceId,
          role: GroupMemberRole.moderator,
        );
        expect(of(t.alice).membershipVersion, before + 1);
      },
    );
  });
}
