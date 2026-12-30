part of 'messenger_controller_test.dart';

class _ContactWriteBarrier extends _MemoryVaultStore {
  Completer<void>? barrier;
  final started = Completer<void>();
  final editStarted = Completer<void>();
  var attempts = 0;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    final block = barrier;
    if (block != null) {
      attempts++;
      if (attempts == 1) started.complete();
      if (attempts == 2) editStarted.complete();
      await block.future;
    }
    await super.save(snapshot);
  }
}

class _GroupRemovalVault extends _MemoryVaultStore {
  bool failRemoval = true;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (failRemoval && snapshot.groups.any((g) => g.localRemovedAt != null)) {
      throw const FileSystemException('disk full');
    }
    await super.save(snapshot);
  }
}

class _GroupPublicationVault extends _MemoryVaultStore {
  int publicationWrites = 0;
  Future<void> Function(GroupFilePreference)? beforePublication;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    final preference = snapshot.groupFilePreferences.singleOrNull;
    if (preference != null && preference.accepted) {
      publicationWrites++;
      final before = beforePublication;
      beforePublication = null;
      await before?.call(preference);
    }
    await super.save(snapshot);
  }
}

void registerMessengerControllerShard04() {
  _registerM29RelayFilesCases();
  const idleCases = [
    'direct',
    'lan',
    'leave',
    'relay',
    'rollback',
    'queued lan',
    'queued direct',
    'queued cooldown',
    'queued relay',
  ];
  for (final outcome in ['catch-up', 'busy', 'reconnect', ...idleCases]) {
    final idle = idleCases.contains(outcome);
    final phase = idle
        ? 'group file notice after a scan'
        : 'late group file notice during an active scan';
    test('$phase: $outcome', () async {
      final queued = outcome.startsWith('queued ');
      final network = _InProcessIrohNetwork(relayed: outcome.endsWith('relay'));
      final relay = _FakeRelayClient();
      var clock = DateTime.now();
      Future<MessengerController> member(String name) async {
        final result = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
          nowProvider: () => clock,
        );
        addTearDown(result.dispose);
        await result.updateGlobalConnectivity(_irohOnlyConnectivity);
        result.groupHistoryTimerForTesting = (_, run) =>
            Timer(const Duration(hours: 1), run);
        return result;
      }

      final alice = await member('Alice');
      final bob = await member('Bob');
      await _pairControllers(alice, bob);
      final scheduled = <(Duration, Future<void> Function())>[];
      final timers = <Timer>[];
      final noticed = Completer<void>();
      bob.groupHistoryTimerForTesting = (delay, run) {
        final timer = Timer(const Duration(hours: 1), run);
        timers.add(timer);
        scheduled.add((
          delay,
          () {
            timer.cancel();
            clock = clock.add(delay);
            return run();
          },
        ));
        return timer;
      };

      final crypto = CryptoService(identityProvider: () => bob.identity!);
      final held = Completer<RelayEnvelope>();
      var scans = 0;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind != 'group_history' ||
            envelope.senderDeviceId != alice.identity!.deviceId) {
          return false;
        }
        final message =
            jsonDecode(
                  await crypto.decryptMessage(
                    contact: bob.contacts.single,
                    envelope: envelope,
                  ),
                )
                as Map<String, dynamic>;
        if ((outcome == 'lan' || queued && outcome != 'queued direct') &&
            message['type'] == 'changed') {
          await bob.processEnvelopesForTesting(
            [envelope],
            route: outcome == 'queued relay'
                ? MessageRoute.irohRelay
                : MessageRoute.lanDirect,
          );
          if (!noticed.isCompleted) noticed.complete();
          return true;
        }
        if (message['type'] == 'response' &&
            message['operation'] == 'inventory') {
          scans++;
          if (outcome == 'busy') {
            envelope =
                await CryptoService(
                  identityProvider: () => alice.identity!,
                ).encryptPayloadEnvelope(
                  kind: envelope.kind,
                  messageId: envelope.messageId,
                  conversationId: envelope.conversationId,
                  senderAccountId: envelope.senderAccountId,
                  senderDeviceId: envelope.senderDeviceId,
                  recipientDeviceId: envelope.recipientDeviceId,
                  contact: alice.contacts.single,
                  plaintext: jsonEncode(
                    {...message, 'error': 'busy'}..remove('payload'),
                  ),
                );
            if (held.isCompleted) {
              network.inject(
                bob.identity!,
                alice.identity!.irohEndpointId!,
                envelope,
              );
              return true;
            }
          }
          if (!held.isCompleted) {
            held.complete(envelope);
            return true;
          }
        }
        return false;
      };
      final group = await alice.createGroup(
        title: 'Catch-up',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => scheduled.isNotEmpty);
      expect(scheduled.single.$1, const Duration(seconds: 1));
      final first = scheduled.removeAt(0).$2();
      final reply = await held.future.timeout(const Duration(seconds: 10));
      if (idle) {
        network.inject(bob.identity!, alice.identity!.irohEndpointId!, reply);
        await first;
        clock = outcome == 'rollback'
            ? clock.subtract(const Duration(hours: 1))
            : clock.add(
                Duration(seconds: outcome == 'queued cooldown' ? 2 : 6),
              );
        if (queued) {
          bob.requestGroupHistoryCatchUp(group.groupId);
          expect(
            scheduled.single.$1,
            Duration(seconds: outcome == 'queued cooldown' ? 3 : 1),
          );
        }
      }
      final dir = _tempDirRemovedAfterTest('late-group-file-');
      final file = await File('${dir.path}/late.bin').writeAsBytes([1, 2, 3]);
      final id = await alice.publishGroupFile(
        groupId: group.groupId,
        path: file.path,
        fileName: 'late.bin',
        mimeType: 'application/octet-stream',
      );
      await _waitForIroh(() => scheduled.isNotEmpty);
      if (queued) {
        if (outcome == 'queued direct') {
          await _waitForIroh(() => !timers.last.isActive);
        } else {
          await noticed.future.timeout(const Duration(seconds: 10));
        }
        expect(timers, hasLength(2));
        final expedited = outcome == 'queued lan' || outcome == 'queued direct';
        expect(timers.last.isActive, !expedited);
        if (!expedited) {
          expect(scans, 1);
          await scheduled.single.$2();
        }
        await _waitForIroh(
          () => bob.messagesForGroup(group.groupId).any((m) => m.id == id),
        );
        expect(scans, 2);
        // A stale timer invocation must never duplicate the completed pull.
        await scheduled.removeAt(0).$2();
        expect(scans, 2);
        return;
      }
      if (idle) {
        expect(scheduled.single.$1, switch (outcome) {
          'relay' => const Duration(seconds: 1),
          'rollback' => const Duration(seconds: 5),
          _ => Duration.zero,
        });
        expect(
          alice
              .messagesForGroup(group.groupId)
              .singleWhere((m) => m.id == id)
              .recipientStates[bob.identity!.deviceId],
          DeliveryState.relayed,
        );
        for (var i = 0; i < 20; i++) {
          bob.requestGroupHistoryCatchUp(group.groupId);
        }
        final pending = scheduled.single.$2;
        scheduled.clear();
        if (outcome == 'leave') {
          await bob.leaveGroup(group.groupId);
          await pending();
          expect(scans, 1);
          return;
        }
        await pending();
        expect(scans, 2);
        expect(
          bob.messagesForGroup(group.groupId).where((m) => m.id == id),
          hasLength(1),
        );
        bob.requestGroupHistoryCatchUp(group.groupId);
        expect(scheduled.single.$1, const Duration(seconds: 5));
        return;
      }
      expect(scheduled.single.$1, const Duration(seconds: 5));
      final next = scheduled.removeAt(0).$2();
      // The timer is due, but the author's previous answer is still in flight.
      for (var i = 0; i < 20; i++) {
        bob.requestGroupHistoryCatchUp(group.groupId);
      }
      expect(scans, 1);
      expect(scheduled, isEmpty);
      if (outcome == 'reconnect') {
        bob.onConnectivityChanged(interfaceLabel: 'wifi');
        await Future.wait([first, next]);
        expect(scans, 1);
        expect(scheduled.single.$1, const Duration(seconds: 1));
        await bob.leaveGroup(group.groupId);
        await scheduled.removeAt(0).$2();
        expect(scans, 1);
        expect(scheduled, isEmpty);
        return;
      }
      network.inject(bob.identity!, alice.identity!.irohEndpointId!, reply);
      await Future.wait([first, next]);
      expect(scans, 2);
      expect(
        bob.messagesForGroup(group.groupId).where((m) => m.id == id),
        outcome == 'busy' ? isEmpty : hasLength(1),
      );
      expect(scheduled, isEmpty);
      bob.requestGroupHistoryCatchUp(group.groupId);
      expect(scheduled.single.$1, const Duration(seconds: 5));
    });
  }

  test('LAN group publication overtakes pending membership catch-up', () async {
    final nodes = <String, _FakeLocalRelayNode>{};
    final relay = _FakeRelayClient(
      shouldBlackholeStore: (host, _, _, recipient, envelope) {
        final node = nodes[recipient];
        if (node == null || !host.startsWith('192.168.65.')) return false;
        node.onEnvelopeStored!(recipient, envelope);
        return true;
      },
    );
    Future<MessengerController> member(String name, String host) async {
      final node = _FakeLocalRelayNode();
      final side = await _createController(
        displayName: name,
        relayClient: relay,
        localRelayNode: node,
        lanAddresses: [host],
        internetRelayHost: null,
      );
      addTearDown(side.dispose);
      await side.updateGlobalConnectivity(
        side.identity!.connectivity.copyWith(
          lanEnabled: true,
          onlineEnabled: false,
          transportPolicies: {
            for (final kind in TransportKind.values)
              kind: kind == TransportKind.lan
                  ? TransportPolicy.automatic
                  : TransportPolicy.disabled,
          },
        ),
      );
      nodes[side.identity!.deviceId] = node;
      await side.pollNow();
      return side;
    }

    final alice = await member('Alice', '192.168.65.10');
    final bob = await member('Bob', '192.168.65.11');
    await _pairControllers(alice, bob);
    final timers = <Timer>[];
    bob.groupHistoryTimerForTesting = (delay, run) {
      expect(delay, const Duration(seconds: 1));
      final timer = Timer(const Duration(hours: 1), run);
      timers.add(timer);
      return timer;
    };
    final group = await alice.createGroup(
      title: 'LAN',
      members: [alice.contacts.single],
    );
    await _waitForIroh(
      () => timers.isNotEmpty,
      reason: 'LAN membership did not schedule catch-up',
    );
    expect(timers.single.isActive, isTrue);
    final dir = _tempDirRemovedAfterTest('opening-lan-chat-');
    final file = await File('${dir.path}/local.bin').writeAsBytes([1, 2, 3]);
    final id = await alice.publishGroupFile(
      groupId: group.groupId,
      path: file.path,
      fileName: 'local.bin',
      mimeType: 'application/octet-stream',
    );
    await _waitForIroh(
      () => bob.messagesForGroup(group.groupId).any((m) => m.id == id),
      reason: 'LAN manifest remained blocked by membership catch-up',
    );
    final received = bob
        .messagesForGroup(group.groupId)
        .singleWhere((m) => m.id == id);
    expect(received.groupFile?.fileName, 'local.bin');
    expect(timers.single.isActive, isFalse);
  });

  for (final (scenario, failFirst, stop) in [
    ('new file', false, false),
    ('retry failed save', true, false),
    ('stop sharing', false, true),
    ('stop sharing during failed save', true, true),
  ]) {
    test('group publication persists acceptance once: $scenario', () async {
      final relay = _FakeRelayClient();
      final vault = _GroupPublicationVault();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Publication',
        members: [alice.contacts.single],
      );
      await bob.pollNow();
      await alice.pollNow();
      final dir = _tempDirRemovedAfterTest('publication-');
      final file = await File('${dir.path}/file.bin').writeAsBytes([1, 2, 3]);
      Future<String> publish() => alice.publishGroupFile(
        groupId: group.groupId,
        path: file.path,
        fileName: 'file.bin',
        mimeType: 'application/octet-stream',
        scheduledOperationId: 'same-scheduled-file',
        randomizeFileName: false,
      );
      final before = alice.groupNoticesSent;
      final entered = Completer<String>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      vault.beforePublication = (preference) async {
        entered.complete(preference.eventId);
        await release.future;
        if (failFirst) throw const FileSystemException('disk full');
      };
      final pending = publish();
      final id = await entered.future.timeout(const Duration(seconds: 5));
      final session = alice.groupFileSession(id)!;
      expect(alice.groupNoticesSent, before);
      expect((await vault.load()).groupFilePreferences, isEmpty);
      expect(session.preferences.accepted, isFalse);
      final stopped = stop ? session.setSharing(false) : null;
      if (stopped != null) expect(session.provider.sharing, isFalse);
      release.complete();
      if (failFirst) {
        await expectLater(pending, throwsA(isA<FileSystemException>()));
        expect(session.preferences.accepted, isFalse);
        if (!stop) expect((await vault.load()).groupFilePreferences, isEmpty);
        expect(alice.groupNoticesSent, before);
      } else {
        expect(await pending, id);
      }
      await stopped;
      expect(session.provider.sharing, !stop);
      // A separate stop after a successful save persists its own choice.
      expect(vault.publicationWrites, stop && !failFirst ? 2 : 1);
      if (failFirst || stop) {
        vault.publicationWrites = 0;
        expect(await publish(), id);
        expect(vault.publicationWrites, 1);
        expect(session.provider.sharing, !stop);
      }
      final saved = await vault.load();
      final preference = saved.groupFilePreferences.single;
      expect(preference.eventId, id);
      expect(preference.accepted, isTrue);
      expect(preference.sharing, !stop);
      expect(session.preferences.toJson(), preference.toJson());
      final message = saved.conversations
          .expand((chat) => chat.messages)
          .singleWhere((m) => m.id == id);
      expect(message.groupFile?.fileName, 'file.bin');
      expect(
        message.recipientStates[bob.identity!.deviceId],
        DeliveryState.relayed,
      );
      expect(await File(alice.groupFilePathFor(id)!).readAsBytes(), [1, 2, 3]);
    });
  }

  test(
    'the synthetic Opus sink rejects silence and missing frames',
    () {
      final silence = List.generate(
        SyntheticOpus.count,
        (_) => Uint8List.fromList([0xf8, 0xff, 0xfe]),
      );
      expect(SyntheticOpus.energyAt(450, silence), lessThan(.05));
      silence.removeLast();
      expect(() => SyntheticOpus.energyAt(450, silence), throwsArgumentError);
    },
    skip: SyntheticOpus.available ? false : 'Requires Linux libopus.so.0',
  );

  test(
    'synthetic Opus tones reach each direct and group media sink',
    _syntheticCalls,
    skip: SyntheticOpus.available ? false : 'Requires Linux libopus.so.0',
    timeout: const Timeout(Duration(seconds: 60)),
  );

  for (final group in [false, true]) {
    test(
      'rejected datagrams fail a ${group ? 'group' : 'direct'} audio send',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final bridges = [_ToneBridge(), _ToneBridge()];
        Future<MessengerController> make(int index) async {
          addTearDown(bridges[index].frames.close);
          final device = await _createController(
            relayClient: relay,
            displayName: 'peer-$index',
            platformBridge: bridges[index],
            transportRegistryFactory: network.registry,
            ratchetEngine: FakeRatchetEngine(),
          );
          addTearDown(device.dispose);
          await device.updateGlobalConnectivity(_irohOnlyConnectivity);
          return device;
        }

        final first = await make(0);
        final other = await make(1);
        await _pairControllers(first, other);
        final peer = other.identity!.deviceId;
        final me = first.identity!.deviceId;
        await _waitForIroh(
          () => first.contacts.single.featureCapabilities.contains(
            group
                ? ApplicationCapability.groupVoiceCallsV1
                : ApplicationCapability.voiceCallsV1,
          ),
        );
        final frame = SyntheticOpus.available
            ? SyntheticOpus.tone(450).first
            : Uint8List.fromList([0xf8, 0xff, 0xfe]);
        if (!group) {
          final voice = first.voiceCallService!;
          final call = await voice.startOutgoing(peer);
          await _waitForIroh(
            () => other.voiceCallService?.active?.callId == call.callId,
          );
          await other.acceptVoiceCall();
          await _waitForIroh(
            () => voice.active?.state == VoiceCallState.connected,
          );
          network.refuseDatagrams = true;
          for (var i = 1; i <= 3; i++) {
            bridges.first.frames.add(frame);
            await _waitForIroh(() => network.datagramsRefused == i);
          }
          expect(voice.active!.state, VoiceCallState.reconnecting);
          network.refuseDatagrams = false;
          final played = bridges.first.expectFrame();
          bridges.last.frames.add(frame);
          await played.timeout(const Duration(seconds: 5));
          expect(voice.active!.state, VoiceCallState.connected);
          await voice.end();
          return;
        }

        final room = await first.createGroup(
          title: 'audio',
          members: first.contacts,
        );
        final key = room.groupId;
        await _waitForIroh(() => other.groups.any((g) => g.groupId == key));
        await first.joinOrStartGroupCall(key);
        final sender = first.groupCallService!;
        final receiver = other.groupCallService!;
        await _waitForIroh(() => receiver.roomFor(key) != null);
        await other.joinOrStartGroupCall(key);
        await _waitForIroh(
          () =>
              sender.active?.participants.length == 2 &&
              receiver.active?.connected == true,
        );
        network.refuseDatagrams = true;
        await sender.sendAudio(frame);
        await _waitForIroh(
          () =>
              network.datagramsRefused > 0 &&
              (sender.active!.framesSent.isNotEmpty ||
                  sender.active!.frameTrouble.isNotEmpty),
        );
        expect(sender.active!.framesSent.isEmpty, isTrue);
        expect(sender.active!.frameTrouble, isNotEmpty);
        expect(receiver.active!.framesHeard.isEmpty, isTrue);
        network.refuseDatagrams = false;
        await sender.sendAudio(frame);
        await _waitForIroh(() => receiver.active!.framesHeard[me] == 1);
        expect(sender.active!.framesSent[peer], 1);
        expect(bridges.last.unexpected, isFalse);
        await receiver.leave();
        await sender.leave();
      },
    );
  }

  test('a call whose audio cannot open says why in the log', () async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final bridge = _VoiceRecordingBridge()..openFails = true;
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: bridge,
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
      keepErrorHistory: true,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      platformBridge: _VoiceRecordingBridge(),
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
    await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
    await _pairControllers(alice, bob);
    await _waitForIroh(
      () => alice.contacts.single.featureCapabilities.contains(
        ApplicationCapability.voiceCallsV1,
      ),
    );
    final call = await alice.voiceCallService!.startOutgoing(
      bob.identity!.deviceId,
    );
    await alice.voiceCallService!.onAccepted(callId: call.callId);
    await _waitForIroh(
      () => alice.exportErrorHistory().contains(
        'Unsupported microphone sample format',
      ),
      reason: 'the reason the call ended is not in the log',
    );
  });

  Future<void> groupCallRevocation({bool foreignClaim = false}) async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    var now = DateTime.now().toUtc();
    final media = <FakeCallMedia>[];
    final peers = <MessengerController>[];
    final vaults = <_GroupCallVaultStore>[];
    for (final name in ['Alice', 'Bob', 'Phone', 'Carol']) {
      final audio = FakeCallMedia();
      final vault = _GroupCallVaultStore();
      final peer = await _createController(
        relayClient: relay,
        displayName: name,
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: audio,
        vaultStore: vault,
        nowProvider: () => now,
      );
      addTearDown(peer.dispose);
      peers.add(peer);
      media.add(audio);
      vaults.add(vault);
      await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
    }
    final [alice, bob, phone, carol] = peers;
    var stage = 0;
    Future<void> waitRevocation(bool Function() ready) async {
      stage++;
      var nextStep = DateTime.now().add(const Duration(milliseconds: 500));
      try {
        await _waitForIroh(
          () {
            if (ready()) return true;
            if (stage >= 5 && !DateTime.now().isBefore(nextStep)) {
              // Advance the injected protocol clock while waiting for calls.
              // A frozen clock otherwise suppresses the actual 2 s key retry.
              now = now.add(const Duration(milliseconds: 125));
              nextStep = DateTime.now().add(const Duration(milliseconds: 500));
              for (final peer in peers) {
                unawaited(peer.groupCallService?.tick());
              }
            }
            return false;
          },
          reason: "revocation setup stage $stage, foreign=$foreignClaim",
          timeout: const Duration(seconds: 45),
        );
      } catch (_) {
        for (var index = 0; index < peers.length; index++) {
          final peer = peers[index];
          final room = peer.groupCallService?.active;
          debugPrint(
            '${peer.identity!.displayName}: term=${room?.term} '
            'coordinator=${room?.coordinator} epoch=${room?.epoch}/${room?.cipher.epoch} '
            'roster=${room?.participants.map((p) => p.deviceId).toList()} '
            'ratchetWrites=${vaults[index].committedPeerWrites}',
          );
        }
        rethrow;
      }
    }

    await _pairControllers(alice, bob);
    await _pairControllers(bob, carol);
    now = now.add(const Duration(hours: 25));
    final qr = await phone.startLinkAsNewDevice();
    await alice.startLinkFromQrCode(qr);
    await waitRevocation(
      () => phone.linkCode != null && alice.linkCode != null,
    );
    expect(phone.linkCode, alice.linkCode);
    await phone.confirmLinkCode();
    await alice.confirmLinkCode();
    await waitRevocation(
      () =>
          phone.linkState == LinkState.linked &&
          bob.linkedDevicesOf(alice.identity!.deviceId).isNotEmpty,
    );
    final phoneId = phone.identity!.deviceId;
    await waitRevocation(
      () =>
          bob
              .contactByDeviceId(phoneId)
              ?.featureCapabilities
              .contains(ApplicationCapability.groupVoiceCallsV1) ==
          true,
    );
    final linked = bob.contactByDeviceId(phoneId)!;
    expect(linked.canInviteToGroup, isFalse);
    await expectLater(
      bob.createGroup(
        title: 'Wrong account',
        members: [linked.copyWith(accountAnchorDeviceId: carol.identity!.deviceId)],
      ),
      throwsArgumentError,
    );
    expect(bob.groups, isEmpty);
    final group = await bob.createGroup(
      title: 'Account call',
      members: [
        bob.contactByDeviceId(alice.identity!.deviceId)!,
        bob.contactByDeviceId(phoneId)!,
        bob.contactByDeviceId(carol.identity!.deviceId)!,
      ],
    );
    await waitRevocation(
      () => peers.every((p) => p.groups.any((g) => g.groupId == group.groupId)),
    );
    await bob.joinOrStartGroupCall(group.groupId);
    await waitRevocation(
      () => [
        alice,
        phone,
        carol,
      ].every((p) => p.groupCallService?.roomFor(group.groupId) != null),
    );
    for (final peer in [alice, phone, carol]) {
      await peer.joinOrStartGroupCall(group.groupId);
    }
    await waitRevocation(
      () => peers.every(
        (p) =>
            p.groupCallService?.active?.connected == true &&
            p.groupCallService!.active!.participants.length == 4,
      ),
    );
    final targetId = foreignClaim ? carol.identity!.deviceId : phoneId;
    final epoch = bob.groupCallService!.active!.epoch;
    await alice.revokeAccountDevice(targetId);
    await waitRevocation(
      () => bob
          .contactByDeviceId(alice.identity!.deviceId)!
          .accountRevokedDeviceIds
          .contains(targetId),
    );
    for (final peer in [alice, bob]) {
      // Revocation is authorization, not a destructive edit to group history.
      expect(
        peer.groups
            .singleWhere((g) => g.groupId == group.groupId)
            .hasActiveMember(targetId),
        true,
      );
      expect(
        peer.groups
            .singleWhere((g) => g.groupId == group.groupId)
            .memberProfileFor(targetId),
        isNotNull,
      );
      expect(
        peer
            .groupCallMembersFor(group.groupId)
            .singleWhere((m) => m.deviceId == targetId)
            .canJoin,
        foreignClaim,
      );
      await peer.groupCallService!.tick();
    }
    if (foreignClaim) {
      expect(bob.groupCallService!.active!.epoch, epoch);
      final before = media[0].played.length;
      await waitRevocation(() {
        if (media[0].played.length > before) return true;
        unawaited(carol.groupCallService!.sendAudio(Uint8List.fromList([74])));
        return false;
      });
      expect(media[0].played.last.$3, [74]);
      return;
    }
    expect(bob.linkedDevicesOf(alice.identity!.deviceId), isEmpty);
    await waitRevocation(
      () => [alice, bob, carol].every(
        (p) =>
            p.groupCallService!.active!.connected &&
            p.groupCallService!.active!.participants.length == 3,
      ),
    );
    expect(bob.groupCallService!.active!.epoch, greaterThan(epoch));
    // The former participant cannot install the survivors' rotated key.
    final frame = await bob.groupCallService!.active!.cipher.encrypt(
      Uint8List.fromList([0, 0, 0, 0, 1, 75]),
    );
    expect(
      await phone.groupCallService!.active!.cipher.decrypt(frame!),
      isNull,
    );
    await expectLater(
      bob.groupCallService!.transport.sendSignal(
        GroupCallSignal(
          groupId: group.groupId,
          callId: bob.groupCallService!.active!.callId,
          senderDeviceId: bob.identity!.deviceId,
          action: 'key',
          issuedAt: now,
          payload: {'key': base64Encode(GroupCallCipher.randomKey())},
        ),
        phoneId,
      ),
      throwsStateError,
    );
    final phoneCrypto = CryptoService(identityProvider: () => phone.identity!);
    final probe = RatchetSessions(
      engine: FakeRatchetEngine(random: Random(736)),
      store: MemoryRatchetStore(),
    );
    final bundle = await probe.createBundle();
    final written = vaults[1].watchIdentity(bundle.identityKey);
    final packet = await phoneCrypto.encryptPayloadEnvelope(
      kind: 'ratchet_bundle',
      messageId: 'revoked-bootstrap',
      conversationId: phoneCrypto.conversationIdFor(bob.identity!.deviceId),
      senderAccountId: phone.identity!.accountId,
      senderDeviceId: phoneId,
      recipientDeviceId: bob.identity!.deviceId,
      contact: phone.contactByDeviceId(bob.identity!.deviceId)!,
      plaintext: jsonEncode({
        'version': 1,
        'reason': 'answer',
        'bundle': bundle.toJson(),
      }),
    );
    network.inject(bob.identity!, phone.identity!.irohEndpointId!, packet);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(written.isCompleted, false);
    final played = [
      for (final index in [0, 1, 3]) media[index].played.length,
    ];
    await phone.groupCallService!.sendAudio(Uint8List.fromList([76]));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect([
      for (final index in [0, 1, 3]) media[index].played.length,
    ], played);
    final before = media[0].played.length;
    await waitRevocation(() {
      if (media[0].played.length > before) return true;
      unawaited(bob.groupCallService!.sendAudio(Uint8List.fromList([77])));
      return false;
    });
    expect(media[0].played.last.$3, [77]);
  }

  test(
    'account revocation excludes a linked device from stale group call profiles',
    () => groupCallRevocation(),
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'account revocation cannot exclude a different account from group calls',
    () => groupCallRevocation(foreignClaim: true),
    timeout: const Timeout(Duration(minutes: 2)),
  );

  Future<void> groupOnlyVoiceCall({
    bool carrierControls = false,
    bool probeBootstrap = false,
    bool probeAuthorization = false,
    bool relayed = false,
  }) async {
    final network = _InProcessIrohNetwork(relayed: relayed);
    final carrierNetwork = _FakeCarrierNetwork();
    final relay = _FakeRelayClient();
    final media = <FakeCallMedia>[];
    final peers = <MessengerController>[];
    final vaults = <_GroupCallVaultStore>[];
    var protocolNow = DateTime.now();
    var driveCallClock = false;
    DateTime? frozenNow;
    for (final name in ['Alice', 'Bob', 'Carol']) {
      final audio = FakeCallMedia();
      final vault = _GroupCallVaultStore();
      vaults.add(vault);
      media.add(audio);
      final peer = await _createController(
        relayClient: relay,
        displayName: name,
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: audio,
        vaultStore: vault,
        nowProvider: () => frozenNow ?? protocolNow,
      );
      peers.add(peer);
      addTearDown(peer.dispose);
      await peer.updateGlobalConnectivity(
        carrierControls
            ? _irohOnlyConnectivity.copyWith(
                transportPolicies: {
                  TransportKind.iroh: TransportPolicy.automatic,
                  TransportKind.nostr: TransportPolicy.automatic,
                },
              )
            : _irohOnlyConnectivity,
      );
      if (carrierControls) {
        await carrierNetwork.join(peer, 'npub-$name|wss://relay.one');
      }
    }
    final [alice, bob, carol] = peers;
    Future<void> waitForCall(
      bool Function() ready,
      String reason, {
      Duration? timeout,
    }) async {
      try {
        var nextStep = DateTime.now().add(const Duration(milliseconds: 500));
        await _waitForIroh(
          () {
            if (ready()) return true;
            if (driveCallClock &&
                frozenNow == null &&
                !DateTime.now().isBefore(nextStep)) {
              // The fake media engine emits no capture heartbeat. Advance
              // protocol time separately from real encrypted disk I/O; the
              // deterministic call-network tests cover failure deadlines.
              protocolNow = protocolNow.add(const Duration(milliseconds: 125));
              nextStep = DateTime.now().add(const Duration(milliseconds: 500));
              for (final peer in peers) {
                unawaited(peer.groupCallService?.tick());
              }
            }
            return false;
          },
          reason: reason,
          timeout:
              timeout ?? (driveCallClock ? const Duration(seconds: 15) : null),
        );
      } catch (_) {
        for (final peer in peers) {
          final room =
              peer.groupCallService?.active ??
              peer.groupCallService?.rooms.firstOrNull;
          // State only: never print the key-bearing signal payloads.
          debugPrint(
            '${peer.identity!.displayName}: contacts=${peer.contacts.length} '
            'requests=${peer.pendingContactRequests.length} '
            'groups=${peer.groups.length} call=${room?.callId} '
            'joined=${room?.joined} connected=${room?.connected} '
            'term=${room?.term} epoch=${room?.epoch}/${room?.cipher.epoch} '
            'participants=${room?.participants.map((p) => p.deviceId).toList()}',
          );
        }
        rethrow;
      }
    }

    for (final peer in [bob, carol]) {
      await alice.addContactFromInvite(
        alias: peer.identity!.displayName,
        payload: (await peer.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await waitForCall(
        () => peer.pendingContactRequests.isNotEmpty,
        'group call pairing request for ${peer.identity!.displayName}',
      );
      await peer.approvePendingContactRequest(
        peer.pendingContactRequests.single.id,
      );
    }
    if (carrierControls) {
      network.blockedEnvelopePairs.addAll([
        (bob.identity!.irohEndpointId!, carol.identity!.irohEndpointId!),
        (carol.identity!.irohEndpointId!, bob.identity!.irohEndpointId!),
      ]);
    }
    if (probeBootstrap) {
      network.heldHelloPairs.addAll([
        (bob.identity!.irohEndpointId!, carol.identity!.irohEndpointId!),
        (carol.identity!.irohEndpointId!, bob.identity!.irohEndpointId!),
      ]);
    }
    final group = await alice.createGroup(
      title: 'Voice group',
      members: alice.contacts,
    );
    await waitForCall(
      () => bob.groups.isNotEmpty && carol.groups.isNotEmpty,
      'group call membership arrived',
    );
    await waitForCall(
      () => peers.every(
        (p) => p.groupCallMembersFor(group.groupId).every((m) => m.canJoin),
      ),
      'group call capabilities arrived',
    );
    expect(bob.contactByDeviceId(carol.identity!.deviceId), isNull);
    expect(carol.contactByDeviceId(bob.identity!.deviceId), isNull);
    if (probeBootstrap) {
      await waitForCall(
        () => network.heldHellos.isNotEmpty,
        'group-only hello was captured',
        timeout: const Duration(seconds: 15),
      );
      final (endpoint, hello) = network.heldHellos.first;
      final recipientIndex = peers.indexWhere(
        (p) => p.identity!.deviceId == hello.recipientDeviceId,
      );
      final recipient = peers[recipientIndex];
      final vault = vaults[recipientIndex];
      final store = await vault.openRatchetStore();
      final sender = alice.contactByDeviceId(hello.senderDeviceId)!;
      for (var attempt = 0; attempt < 100; attempt++) {
        if ((await store.readPeer(ratchetPeerId(sender)))?.peerIdentityKey !=
            null) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final writeStarted = Completer<void>();
      final allowWrite = Completer<void>();
      addTearDown(() {
        if (!allowWrite.isCompleted) allowWrite.complete();
      });
      vault.beforePeerWrite = () async {
        if (!writeStarted.isCompleted) writeStarted.complete();
        await allowWrite.future;
      };
      int pairwiseBundles() => network.envelopes
          .where(
            (e) =>
                e.kind == 'ratchet_bundle' &&
                e.senderDeviceId != alice.identity!.deviceId &&
                e.recipientDeviceId != alice.identity!.deviceId,
          )
          .length;
      final beforeBundles = pairwiseBundles();
      final beforeWrites = vault.committedPeerWrites;
      network.inject(recipient.identity!, endpoint, hello);
      await writeStarted.future.timeout(const Duration(seconds: 5));
      network.inject(recipient.identity!, endpoint, hello);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      allowWrite.complete();
      vault.beforePeerWrite = null;
      await waitForCall(
        () => vault.committedPeerWrites > beforeWrites,
        'duplicate hello durable write completed',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        pairwiseBundles(),
        beforeBundles,
        reason: 'duplicate hello must not reset the session',
      );
      network.heldHelloPairs.clear();
      for (final (senderEndpoint, packet) in network.heldHellos.skip(1)) {
        final target = peers.singleWhere(
          (p) => p.identity!.deviceId == packet.recipientDeviceId,
        );
        network.inject(target.identity!, senderEndpoint, packet);
      }

      // Evict the hello from the 256-entry crypto plaintext cache using real
      // ratcheted traffic, then replay it. Seen ids must be checked first.
      var sent = 0;
      int encryptedMessages() => network.envelopes
          .where(
            (e) =>
                e.kind == 'direct_message' &&
                e.protocolVersion == 3 &&
                e.recipientDeviceId == recipient.identity!.deviceId,
          )
          .length;
      while (encryptedMessages() < 257 && sent < 270) {
        await alice.sendMessage(
          contact: alice.contactByDeviceId(recipient.identity!.deviceId)!,
          body: 'cache-fill-${sent++}',
        );
      }
      expect(encryptedMessages(), greaterThanOrEqualTo(257));
      await waitForCall(
        () => recipient.messagesFor(alice.identity!.deviceId).length >= sent,
        'ratchet cache eviction traffic arrived',
      );
      final beforeReplay = pairwiseBundles();
      network.inject(recipient.identity!, endpoint, hello);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        pairwiseBundles(),
        beforeReplay,
        reason: 'seen hello replay must not reset the session',
      );
    }
    driveCallClock = true;
    await alice.joinOrStartGroupCall(group.groupId);
    await waitForCall(
      () =>
          bob.groupCallService?.roomFor(group.groupId) != null &&
          carol.groupCallService?.roomFor(group.groupId) != null,
      'group call start discovered',
      // Allow one 5 s protocol beacon with the injected clock and real I/O.
      timeout: const Duration(seconds: 25),
    );
    await bob.joinOrStartGroupCall(group.groupId);
    await carol.joinOrStartGroupCall(group.groupId);
    await waitForCall(
      () => peers.every(
        (p) =>
            p.groupCallService?.active?.connected == true &&
            p.groupCallService!.active!.participants.length == 3,
      ),
      'group-only call keys arrived',
    );
    await waitForCall(() {
      if (media[1].played.isNotEmpty) return true;
      // A capture stream emits fresh frames; Iroh datagrams are best-effort.
      unawaited(
        carol.groupCallService!.sendAudio(Uint8List.fromList([36, 42])),
      );
      return false;
    }, 'group-only audio arrived');
    final packet = media[1].played.last;
    expect(packet.$3, [36, 42]);
    expect(
      bob.groupCallService!.active!.participants
          .singleWhere((p) => p.index == packet.$1)
          .deviceId,
      carol.identity!.deviceId,
    );
    final keys = network.envelopes.where(
      (e) => e.kind == 'group_call_signal' && e.protocolVersion == 3,
    );
    expect(keys, isNotEmpty);
    await bob.setVoiceNoiseSuppression(false);
    expect(media[1].noise.last, false);
    final carrierBeforeHandoff = carrierNetwork.frames.length;
    await alice.groupCallService!.leave();
    final survivors = [bob, carol];
    final leader =
        (survivors.map((p) => p.identity!.deviceId).toList()..sort()).first;
    await waitForCall(
      () => survivors.every(
        (p) =>
            p.groupCallService?.active?.coordinator == leader &&
            p.groupCallService!.active!.term == 1 &&
            p.groupCallService!.active!.participants.length == 2,
      ),
      'group-only coordinator handoff',
      timeout: const Duration(seconds: 15),
    );
    await waitForCall(
      () =>
          survivors.every((p) => p.groupCallService?.active?.connected == true),
      'group-only handoff key arrived',
      // A previously lost bootstrap offer backs off for 10 s. Media must
      // recover once that bounded session retry succeeds.
      timeout: const Duration(seconds: 45),
    );
    final beforeHandoffAudio = media[1].played.length;
    await waitForCall(() {
      if (media[1].played.length > beforeHandoffAudio) return true;
      unawaited(
        carol.groupCallService!.sendAudio(Uint8List.fromList([77, 88])),
      );
      return false;
    }, 'group-only handoff audio arrived');
    expect(media[1].played.last.$3, [77, 88]);
    if (carrierControls) {
      expect(carrierNetwork.frames.length, greaterThan(carrierBeforeHandoff));
    }
    expect(bob.contactByDeviceId(carol.identity!.deviceId), isNull);
    expect(carol.contactByDeviceId(bob.identity!.deviceId), isNull);
    await bob.groupCallService!.leave();
    expect(bob.groupCallSummariesFor(group.groupId), hasLength(1));
    if (probeAuthorization) {
      final crypto = CryptoService(identityProvider: () => bob.identity!);
      final target = alice.contactByDeviceId(carol.identity!.deviceId)!;
      final vault = vaults[2];
      Future<(RelayEnvelope, Completer<void>)> control(
        int sequence, {
        String? account,
        String? conversation,
        int padding = 0,
      }) async {
        final session = RatchetSessions(
          engine: FakeRatchetEngine(random: Random(500 + sequence)),
          store: MemoryRatchetStore(),
        );
        final bundle = await session.createBundle();
        final written = vault.watchIdentity(bundle.identityKey);
        final envelope = await crypto.encryptPayloadEnvelope(
          kind: 'ratchet_bundle',
          messageId: 'bootstrap-probe-$sequence',
          conversationId:
              conversation ?? crypto.conversationIdFor(target.deviceId),
          senderAccountId: account ?? bob.identity!.accountId,
          senderDeviceId: bob.identity!.deviceId,
          recipientDeviceId: target.deviceId,
          contact: target,
          plaintext: jsonEncode({
            'version': 1,
            'reason': 'answer',
            'bundle': bundle.toJson(),
            if (padding > 0) 'padding': 'x' * padding,
          }),
        );
        return (envelope, written);
      }

      final beforeInvalid = vault.watchedWrites;
      for (final (index, account, conversation, endpoint, padding) in [
        (1, 'wrong-account', null, bob.identity!.irohEndpointId!, 0),
        (2, null, 'wrong-conversation', bob.identity!.irohEndpointId!, 0),
        (3, null, null, 'ff' * 32, 0),
        (4, null, null, bob.identity!.irohEndpointId!, 70 * 1024),
      ]) {
        final (packet, _) = await control(
          index,
          account: account,
          conversation: conversation,
          padding: padding,
        );
        network.inject(carol.identity!, endpoint, packet);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          vault.watchedWrites,
          beforeInvalid,
          reason: 'invalid bootstrap identity/scope/pin/size $index',
        );
      }

      const marker = 'm36-private-control-marker';
      final malformed = await crypto.encryptPayloadEnvelope(
        kind: 'ratchet_bundle',
        messageId: 'bootstrap-malformed-probe',
        conversationId: crypto.conversationIdFor(target.deviceId),
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: bob.identity!.deviceId,
        recipientDeviceId: target.deviceId,
        contact: target,
        plaintext: '{"secret":"$marker',
      );
      network.inject(carol.identity!, bob.identity!.irohEndpointId!, malformed);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(carol.recentDebugLog.any((line) => line.contains(marker)), false);

      // A blocked durable write cannot create an unlimited bootstrap queue.
      // Freeze the policy clock only after the audible handoff has passed.
      frozenNow = DateTime.now().add(const Duration(seconds: 1));
      final writeStarted = Completer<void>();
      final allowWrite = Completer<void>();
      addTearDown(() {
        if (!allowWrite.isCompleted) allowWrite.complete();
      });
      vault.beforePeerWrite = () async {
        if (!writeStarted.isCompleted) writeStarted.complete();
        await allowWrite.future;
      };
      final beforeBurst = vault.watchedWrites;
      Completer<void>? last;
      for (var index = 10; index < 30; index++) {
        final (packet, written) = await control(index);
        last = written;
        network.inject(carol.identity!, bob.identity!.irohEndpointId!, packet);
      }
      await writeStarted.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      allowWrite.complete();
      vault.beforePeerWrite = null;
      await Future.any<void>([
        last!.future,
        Future<void>.delayed(const Duration(seconds: 2)),
      ]);
      expect(vault.watchedWrites - beforeBurst, inInclusiveRange(1, 16));
      await carol.flushPendingChanges();
      await Future<void>.delayed(Duration.zero);

      // Completed jobs still obey the per-second admission budget.
      frozenNow = frozenNow.add(const Duration(seconds: 1));
      final beforeRate = vault.watchedWrites;
      for (var index = 40; index < 80; index++) {
        final (packet, written) = await control(index);
        network.inject(carol.identity!, bob.identity!.irohEndpointId!, packet);
        await Future.any<void>([
          written.future,
          Future<void>.delayed(const Duration(milliseconds: 100)),
        ]);
        await Future<void>.delayed(Duration.zero);
        await carol.flushPendingChanges();
        await Future<void>.delayed(Duration.zero);
      }
      expect(vault.watchedWrites - beforeRate, inInclusiveRange(1, 32));
    }
  }

  test(
    'group-only members join encrypted voice calls over Iroh',
    () => groupOnlyVoiceCall(),
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'group-only members hear each other through the Iroh relay',
    () => groupOnlyVoiceCall(relayed: true),
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'group-only call keys survive handoff over a carrier',
    () => groupOnlyVoiceCall(carrierControls: true),
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'group-only hello duplicates and cache-evicted replays preserve call keys',
    () => groupOnlyVoiceCall(probeBootstrap: true),
    // 257 real durable ratchet writes exercise eviction under full-suite load.
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'group-only ratchet controls enforce identity privacy and resource bounds',
    () => groupOnlyVoiceCall(probeAuthorization: true),
    timeout: const Timeout(Duration(minutes: 3)),
  );

  for (final native in [false, true]) {
    for (final relayed in native ? [false] : [false, true]) {
      test(
        'Iroh group-only members exchange messages and receipts relayed=$relayed native=$native',
        () async {
          final network = _InProcessIrohNetwork(relayed: relayed);
          final relay = _FakeRelayClient();
          final peers = <MessengerController>[];
          for (final name in ['Alice', 'Bob', 'Carol']) {
            final peer = await _createController(
              relayClient: relay,
              displayName: name,
              internetRelayHost: null,
              transportRegistryFactory: native
                  ? _directNativeIrohRegistry
                  : network.registry,
            );
            peers.add(peer);
            addTearDown(peer.dispose);
            await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
          }
          final [alice, bob, carol] = peers;
          for (final peer in [bob, carol]) {
            await alice.addContactFromInvite(
              alias: peer.identity!.displayName,
              payload: (await peer.buildInvite()).encodePayload(),
              codephrase: '',
            );
            await _waitForIroh(
              () => peer.pendingContactRequests.isNotEmpty,
              reason: 'contact request reached ${peer.identity!.displayName}',
            );
            await peer.approvePendingContactRequest(
              peer.pendingContactRequests.single.id,
            );
          }
          final group = await alice.createGroup(
            title: 'Iroh only',
            members: alice.contacts,
          );
          await _waitForIroh(
            () => bob.groups.isNotEmpty && carol.groups.isNotEmpty,
            reason: 'group invitation reached Bob and Carol',
          );
          expect(bob.contactByDeviceId(carol.identity!.deviceId), isNull);
          expect(carol.contactByDeviceId(bob.identity!.deviceId), isNull);
          final profile = GroupRecord.fromJson(
            bob.groups.single.toJson(),
          ).memberProfileFor(carol.identity!.deviceId)!;
          expect(profile.irohEndpointId, carol.identity!.irohEndpointId);
          expect(
            profile.signingPublicKeyBase64,
            carol.identity!.signingPublicKeyBase64,
          );
          expect(profile.capabilities, contains(TransportKind.iroh));
          relay.storedEnvelopes.clear();
          await bob.sendGroupMessage(
            groupId: group.groupId,
            body: 'group without contacts',
          );
          await _waitForIroh(
            () => carol.messagesForGroup(group.groupId).length == 1,
            reason: "Bob's first group message reached Carol",
          );
          await _waitForIroh(
            () =>
                bob
                    .messagesForGroup(group.groupId)
                    .single
                    .recipientStates[carol.identity!.deviceId] ==
                DeliveryState.delivered,
            reason: "Carol's delivery receipt reached Bob",
          );
          await carol.markGroupReadThroughMessage(
            group.groupId,
            carol.messagesForGroup(group.groupId).single,
          );
          await _waitForIroh(
            () =>
                bob
                    .messagesForGroup(group.groupId)
                    .single
                    .recipientStates[carol.identity!.deviceId] ==
                DeliveryState.read,
            reason: "Carol's read receipt reached Bob",
          );
          // A valid pairwise encrypted DM must not inherit the group's trust.
          await carol.synchronizeGroupHistory(
            groupId: group.groupId,
            peerDeviceId: bob.identity!.deviceId,
          );
          final crypto = CryptoService(identityProvider: () => bob.identity!);
          final carolContact = alice.contacts.singleWhere(
            (c) => c.deviceId == carol.identity!.deviceId,
          );
          final forbidden = await crypto.encryptPayloadEnvelope(
            kind: 'direct_message',
            messageId: 'forbidden-group-dm',
            conversationId: crypto.conversationIdFor(carolContact.deviceId),
            senderAccountId: bob.identity!.accountId,
            senderDeviceId: bob.identity!.deviceId,
            recipientDeviceId: carolContact.deviceId,
            contact: carolContact,
            plaintext: 'private intrusion',
          );
          if (!native) {
            network.inject(
              carol.identity!,
              bob.identity!.irohEndpointId!,
              forbidden,
            );
          }
          await carol.sendGroupMessage(groupId: group.groupId, body: 'reply');
          await _waitForIroh(
            () => bob.messagesForGroup(group.groupId).length == 2,
            reason: "Carol's reply reached Bob",
          );
          expect(carol.messagesFor(bob.identity!.deviceId), isEmpty);
          await alice.setGroupMemberRole(
            groupId: group.groupId,
            memberDeviceId: carol.identity!.deviceId,
            role: GroupMemberRole.admin,
          );
          await _waitForIroh(
            () =>
                carol.groups.single.roleFor(carol.identity!.deviceId) ==
                    GroupMemberRole.admin &&
                bob.groups.single.roleFor(carol.identity!.deviceId) ==
                    GroupMemberRole.admin,
            reason: "Carol's promotion reached Carol and Bob",
          );
          await carol.removeGroupMember(
            groupId: group.groupId,
            memberDeviceId: bob.identity!.deviceId,
          );
          await _waitForIroh(
            () => !bob.groups.single.hasActiveMember(bob.identity!.deviceId),
            reason: "Bob's removal reached Bob",
          );
          await _waitForIroh(
            () => carol.pendingGroupMembershipDeliveries.isEmpty,
            reason: "Carol's membership deliveries finished",
          );
          final former = alice.contacts.singleWhere(
            (c) => c.deviceId == bob.identity!.deviceId,
          );
          expect(carol.contactByDeviceId(former.deviceId), isNull);
          final before = carol.groups.single.membershipVersion;
          for (final mismatch in [
            former.copyWith(publicKeyBase64: 'different'),
            former.copyWith(signingPublicKeyBase64: 'different'),
            former.copyWith(pendingVerification: true),
          ]) {
            await expectLater(
              carol.addGroupMembers(groupId: group.groupId, members: [mismatch]),
              throwsArgumentError,
            );
          }
          expect(carol.groups.single.membershipVersion, before);
          await carol.addGroupMembers(
            groupId: group.groupId,
            members: [former.copyWith(displayName: 'Unreviewed replacement')],
          );
          expect(
            carol.groups.single.memberProfileFor(former.deviceId)!.displayName,
            isNot('Unreviewed replacement'),
          );
          await _waitForIroh(
            () => bob.groups.single.hasActiveMember(bob.identity!.deviceId),
            reason: "Bob's re-admission reached Bob",
          );
          await bob.sendGroupMessage(
            groupId: group.groupId,
            body: 'after rejoining',
          );
          await _waitForIroh(
            () => carol.messagesForGroup(group.groupId).length == 3,
            reason: "Bob's message after rejoining reached Carol",
          );

          expect(
            network.envelopes.where(
              (e) => e.acknowledgedMessageId == forbidden.messageId,
            ),
            isEmpty,
          );
          expect(
            relay.storedEnvelopes.where(
              (e) => e.kind != 'pairing_announcement',
            ),
            isEmpty,
          );
        },
        skip:
            native && Platform.environment['CONEST_RUN_IROH_GROUP_CERT'] != '1',
      );
    }
  }

  test('a group file finished after a timeout still gets its receipt', () {
    bool finished(GroupFileDownloadState? previous) =>
        MessengerController.groupFileJustFinished(
          previous,
          GroupFileDownloadState.complete,
        );
    // A late piece completes a download that had gone back to waiting.
    expect(finished(GroupFileDownloadState.waiting), isTrue);
    expect(finished(GroupFileDownloadState.failed), isTrue);
    expect(finished(GroupFileDownloadState.paused), isTrue);
    expect(finished(GroupFileDownloadState.downloading), isTrue);
    // Read back whole after a restart: acknowledged before.
    expect(finished(null), isFalse);
    expect(finished(GroupFileDownloadState.checking), isFalse);
    expect(finished(GroupFileDownloadState.complete), isFalse);
    expect(
      MessengerController.groupFileJustFinished(
        GroupFileDownloadState.downloading,
        GroupFileDownloadState.failed,
      ),
      isFalse,
    );
  });

  testWidgets('group members who are not contacts have an Add contact button', (
    tester,
  ) async {
    late MessengerController alice;
    late MessengerController bob;
    late MessengerController carol;
    late GroupRecord bobsGroup;
    await tester.runAsync(() async {
      final relay = _FakeRelayClient();
      alice = await _createController(relayClient: relay, displayName: 'Alice');
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      carol = await _createController(relayClient: relay, displayName: 'Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final group = await alice.createGroup(
        title: 'Friends',
        members: alice.contacts.toList(),
      );
      for (var i = 0; i < 100; i++) {
        await bob.pollNow();
        final mine = bob.groups.where((g) => g.groupId == group.groupId);
        if (mine.isNotEmpty &&
            mine.single.memberProfileFor(carol.identity!.deviceId) != null) {
          bobsGroup = mine.single;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    final carolId = carol.identity!.deviceId;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: app.GroupDetailsDialog(
            controller: bob,
            palette: app.ConestPalette(),
            group: bobsGroup,
          ),
        ),
      ),
    );
    await tester.pump();
    // Alice is a contact already; Carol is not.
    expect(
      find.byKey(ValueKey('group-add-contact-${alice.identity!.deviceId}')),
      findsNothing,
    );
    await tester.tap(find.byKey(ValueKey('group-add-contact-$carolId')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    expect(bob.contacts.any((c) => c.deviceId == carolId), isTrue);
    expect(find.byKey(ValueKey('group-add-contact-$carolId')), findsNothing);
  });

  test(
    'a group member who is not a contact can be added from the group',
    () async {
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
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      Future<void> until(bool Function() ready, String what) async {
        for (var i = 0; i < 100 && !ready(); i++) {
          await Future.wait([alice.pollNow(), bob.pollNow(), carol.pollNow()]);
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(ready(), isTrue, reason: what);
      }

      final group = await alice.createGroup(
        title: 'Friends',
        members: alice.contacts.toList(),
      );
      final carolId = carol.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      await until(
        () =>
            bob.groups.any(
              (g) =>
                  g.groupId == group.groupId &&
                  g.memberProfileFor(carolId) != null,
            ) &&
            carol.groups.any((g) => g.groupId == group.groupId),
        'both are in the group',
      );
      expect(bob.contacts.any((c) => c.deviceId == carolId), isFalse);

      // Not someone outside the group, nor themselves.
      await expectLater(
        bob.requestContactFromGroup(
          groupId: group.groupId,
          memberDeviceId: 'dev-nobody',
        ),
        throwsArgumentError,
      );
      final result = await bob.requestContactFromGroup(
        groupId: group.groupId,
        memberDeviceId: carolId,
      );
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
      await until(
        () =>
            carol.pendingContactRequests.any((r) => r.senderDeviceId == bobId),
        'Carol sees an ordinary contact request from Bob',
      );
      final request = carol.pendingContactRequests.firstWhere(
        (r) => r.senderDeviceId == bobId,
      );
      await carol.approvePendingContactRequest(request.id);
      await until(
        () =>
            bob.contacts.any((c) => c.deviceId == carolId && c.canSendOutbound),
        'Bob hears Carol accepted',
      );
      await bob.sendMessage(
        contact: bob.contacts.firstWhere((c) => c.deviceId == carolId),
        body: 'hi from the group',
      );
      await until(
        () =>
            carol.messagesFor(bobId).any((m) => m.body == 'hi from the group'),
        'a direct message reaches Carol',
      );
      // Already a contact now.
      await expectLater(
        bob.requestContactFromGroup(
          groupId: group.groupId,
          memberDeviceId: carolId,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'group files reach a member only relays reach',
    () async {
      // No LAN or Iroh between them: as files in direct chats, group file
      // frames go by relay, in parts.
      // A shared fake inbox must not also answer the local node's polls.
      final relay = _FakeRelayClient(allowedHosts: {'relay.example:7667'});
      final aliceRoot = await Directory.systemTemp.createTemp('conest_gfr_a-');
      final bobRoot = await Directory.systemTemp.createTemp('conest_gfr_b-');
      addTearDown(() async {
        if (await aliceRoot.exists()) await aliceRoot.delete(recursive: true);
        if (await bobRoot.exists()) await bobRoot.delete(recursive: true);
      });
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'By relay',
        members: [alice.contacts.single],
      );
      await bob.pollNow();
      await alice.pollNow();
      // Larger than one part.
      bob.beginDebugFileTimingCapture();
      final content = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => (i * 31) & 0xff),
      );
      final source = await File(
        '${aliceRoot.path}/photo.bin',
      ).writeAsBytes(content);
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'photo.bin',
        mimeType: 'application/octet-stream',
      );
      final eventId = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .id;
      bool done() =>
          bob.groupFileSession(eventId)?.download.state ==
          GroupFileDownloadState.complete;
      for (var round = 0; round < 120 && !done(); round++) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(done(), isTrue);
      final pieces = bob.groupFileSession(eventId)!.manifest.pieceHashes.length;
      expect(bob.debugFileCompletionMs(eventId), isNotNull);
      expect(bob.debugGroupFileDataRoute(eventId, pieces), 'conestRelay');
      expect(
        relay.storedEnvelopes.where((e) => e.kind == 'group_file_part'),
        isNotEmpty,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final hold in ['direct', 'receipt']) {
    test(
      'Iroh group file confirms while an unrelated $hold send waits',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final vault = _MemoryVaultStore();
        Future<MessengerController> device(String name) async {
          final controller = await _createController(
            relayClient: relay,
            displayName: name,
            internetRelayHost: null,
            transportRegistryFactory: network.registry,
            vaultStore: name == 'Alice' ? vault : null,
          );
          addTearDown(controller.dispose);
          await controller.updateGlobalConnectivity(_irohOnlyConnectivity);
          return controller;
        }

        final alice = await device('Alice');
        final bob = await device('Bob');
        await _pairControllers(alice, bob);
        final group = await alice.createGroup(
          title: 'Held send',
          members: [alice.contacts.single],
        );
        await _waitForIroh(
          () =>
              bob.groups.isNotEmpty &&
              alice.pendingGroupMembershipDeliveries.isEmpty,
        );
        await bob.settleReceiptsForTesting();
        final aliceId = alice.identity!.deviceId;
        final bobId = bob.identity!.deviceId;
        final held = Completer<void>();
        final release = Completer<void>();
        network.holdEnvelope = (envelope) async {
          final selected = hold == 'direct'
              ? envelope.senderDeviceId == aliceId &&
                    envelope.kind == 'direct_message'
              : envelope.senderDeviceId == bobId &&
                    envelope.kind == 'ack' &&
                    envelope.conversationId == group.groupId;
          if (!held.isCompleted && selected) {
            held.complete();
            await release.future;
          }
          return false;
        };
        String? eventId;
        final text = hold == 'direct'
            ? alice.sendMessage(contact: alice.contacts.single, body: 'direct')
            : alice.sendGroupMessage(groupId: group.groupId, body: 'earlier');
        try {
          await held.future.timeout(const Duration(seconds: 5));
          final root = _tempDirRemovedAfterTest('group-held-');
          final bytes = [1, 4, 9, 16];
          final file = await File('${root.path}/held.bin').writeAsBytes(bytes);
          final id = await alice.publishGroupFile(
            groupId: group.groupId,
            path: file.path,
            fileName: 'held.bin',
            mimeType: 'application/octet-stream',
          );
          eventId = id;
          await _waitForIroh(
            () =>
                bob.groupFileDownloadState(id) ==
                GroupFileDownloadState.complete,
            reason: 'file missing while $hold held',
            timeout: const Duration(seconds: 10),
          );
          expect(await File(bob.groupFilePathFor(id)!).readAsBytes(), bytes);
          bool delivered(Iterable<ChatMessage> messages) => messages.any(
            (m) =>
                m.id == id &&
                m.recipientStates[bobId] == DeliveryState.delivered,
          );
          await _waitForIroh(
            () => delivered(alice.messagesForGroup(group.groupId)),
            reason: 'receipt missing while $hold held',
          );
          await _waitForIroh(
            () => delivered(
              vault._snapshot.conversations
                  .where((c) => c.id == group.groupId)
                  .expand((c) => c.messages),
            ),
            reason: 'receipt was not saved',
          );
        } finally {
          release.complete();
          await text;
          await bob.settleReceiptsForTesting();
        }
        expect(
          network.envelopes.where(
            (e) =>
                e.kind == 'ack' &&
                e.acknowledgedMessageId == eventId &&
                e.senderDeviceId == bobId,
          ),
          hasLength(1),
        );
      },
    );
  }

  for (final scenario in ['automatic', 'paused', 'evicted']) {
    test('early group file probe before projection: $scenario', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final source = await Directory.systemTemp.createTemp('early-probe-');
      addTearDown(() => source.delete(recursive: true));
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      final reserving = Completer<void>();
      final release = Completer<void>();
      var observeStorage = false;
      var reservations = 0;
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        storageCapacityProvider: (_) async {
          if (observeStorage) {
            reservations++;
            if (!reserving.isCompleted) reserving.complete();
            await release.future;
          }
          return const StorageCapacity(freeBytes: 1 << 30, totalBytes: 2 << 30);
        },
      );
      addTearDown(bob.dispose);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Early probe',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);
      final groupId = group.groupId;
      final bobId = bob.identity!.deviceId;
      Future<int> sync() => bob.synchronizeGroupHistory(
        groupId: groupId,
        peerDeviceId: alice.identity!.deviceId,
      );
      bob.deferGroupFileProjectionForTesting = true;
      final bytes = [4, 8, 15, 16, 23, 42];
      final file = await File('${source.path}/file.bin').writeAsBytes(bytes);
      final id = await alice.publishGroupFile(
        groupId: groupId,
        path: file.path,
        fileName: 'file.bin',
        mimeType: 'application/octet-stream',
      );
      await sync();
      // The authorized event is already readable. A peer can ask for its
      // pieces before the message has been projected into Bob's chat.
      final probe = alice
          .groupFileSession(id)!
          .transport
          .queryAvailability(bobId);
      expect(await probe.timeout(const Duration(seconds: 5)), isEmpty);
      final session = bob.groupFileSession(id)!;
      expect(bob.messagesForGroup(groupId).where((m) => m.id == id), isEmpty);
      expect(session.download.state, GroupFileDownloadState.checking);
      if (scenario == 'paused') await session.setPaused(true);
      if (scenario == 'evicted') await bob.evictGroupFile(groupId, id);
      expect(reservations, 0);
      observeStorage = true;
      bob.deferGroupFileProjectionForTesting = false;
      await sync();
      expect(
        bob.messagesForGroup(groupId).where((m) => m.id == id),
        hasLength(1),
      );
      expect(bob.groupFileSession(id), same(session));
      if (scenario != 'automatic') {
        await sync();
        expect(
          session.download.state,
          scenario == 'paused'
              ? GroupFileDownloadState.paused
              : GroupFileDownloadState.waiting,
        );
        expect(reservations, 0);
        return;
      }
      await _waitForIroh(
        () => reserving.isCompleted,
        reason:
            'projected file still ${session.download.state} after early probe',
      );
      await sync(); // Reprojection while the storage check is pending.
      expect(reservations, 1);
      release.complete();
      await _waitForIroh(
        () => session.download.state == GroupFileDownloadState.complete,
      );
      await sync(); // Reprojection after completion.
      expect(reservations, 1);
      expect(session.preferences.accepted, isFalse);
      expect(await File(bob.groupFilePathFor(id)!).readAsBytes(), bytes);
      await _waitForIroh(
        () =>
            alice
                .messagesForGroup(groupId)
                .singleWhere((m) => m.id == id)
                .recipientStates[bobId] ==
            DeliveryState.delivered,
      );
    });
  }

  for (final pause in [false, true]) {
    test('group provider query lost before reconnect, paused=$pause', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> member(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
        );
        addTearDown(controller.dispose);
        await controller.updateGlobalConnectivity(_irohOnlyConnectivity);
        return controller;
      }

      final alice = await member('Alice');
      final bob = await member('Bob');
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Reconnected',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);
      final root = _tempDirRemovedAfterTest('group-probe-reconnect-');
      final bytes = [11, 42, 16];
      final source = await File('${root.path}/resume.bin').writeAsBytes(bytes);
      final author = alice.identity!;
      final recipient = bob.identity!;
      final path = (recipient.irohEndpointId!, author.irohEndpointId!);
      bob.deferGroupFileProjectionForTesting = true;
      final id = await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'resume.bin',
        mimeType: 'application/octet-stream',
      );
      Future<int> sync() => bob.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: author.deviceId,
      );
      await sync();
      bob.deferGroupFileProjectionForTesting = false;
      final seen = Completer<void>();
      network.dropFirstGroupProbeForTesting = (candidate) {
        if (candidate != path || seen.isCompleted) return false;
        seen.complete();
        return true;
      };
      await sync();
      await seen.future.timeout(const Duration(seconds: 5));
      final session = bob.groupFileSession(id)!;
      expect(bob.groupFilePathFor(id), isNull);
      DeliveryState? status() => alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.id == id)
          .recipientStates[recipient.deviceId];
      expect(status(), DeliveryState.relayed);
      if (pause) await session.setPaused(true);
      bob.onConnectivityChanged(interfaceLabel: 'wifi');
      bob.onConnectivityChanged(interfaceLabel: 'wifi');
      if (pause) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(session.download.state, GroupFileDownloadState.paused);
        expect(status(), DeliveryState.relayed);
        expect(bob.groupFilePathFor(id), isNull);
        return;
      }
      await _waitForIroh(
        () => session.download.state == GroupFileDownloadState.complete,
        timeout: const Duration(seconds: 4),
        reason: 'a lost probe still held the old route after reconnect',
      );
      expect(await File(bob.groupFilePathFor(id)!).readAsBytes(), bytes);
      expect(session.preferences.accepted, isFalse);
      await _waitForIroh(() => status() == DeliveryState.delivered);
    });
  }

  test(
    'group file handoff catches up from a verified group-only peer after sender closes',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final root = _tempDirRemovedAfterTest('conest_group_handoff_');
      final active = <MessengerController>[];
      addTearDown(() {
        for (final peer in active) {
          peer.dispose();
        }
      });
      for (final name in ['Author', 'Holder', 'Returning']) {
        final peer = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
          attachmentRootProvider: () =>
              Directory(p.join(root.path, name)).create(),
        );
        active.add(peer);
        await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
      }
      final [author, holder, returning] = active;
      for (final peer in [holder, returning]) {
        await peer.updateAutomaticDownloads(
          peer.defaultAutomaticDownloads.withLimit(
            DownloadCategory.file,
            8 * 1024 * 1024,
            group: true,
          ),
        );
      }
      await _pairControllers(author, holder);
      await _pairControllers(author, returning);
      final group = await author.createGroup(
        title: 'Handoff',
        members: author.contacts,
      );
      final id = group.groupId;
      final authorId = author.identity!.deviceId;
      final holderId = holder.identity!.deviceId;
      final returningId = returning.identity!.deviceId;
      await _waitForIroh(
        () =>
            author.pendingGroupMembershipDeliveries.isEmpty &&
            [holder, returning].every(
              (peer) => peer.groups.any(
                (g) => g.groupId == id && g.activeMemberDeviceIds.length == 3,
              ),
            ),
      );
      expect(returning.contactByDeviceId(holderId), isNull);
      final endpoint = returning.identity!.irohEndpointId!;
      final absent = network.bridges.remove(endpoint)!;
      // More than one piece, including a short final piece.
      final content = Uint8List(4 * 1024 * 1024 + 39);
      for (var i = 0; i < content.length; i += 127) {
        content[i] = i & 0xff;
      }
      final file = await File(
        p.join(root.path, 'source.bin'),
      ).writeAsBytes(content);
      final event = await author.publishGroupFile(
        groupId: id,
        path: file.path,
        fileName: 'handoff.bin',
        mimeType: 'application/octet-stream',
      );
      await _waitForIroh(
        () =>
            holder.groupFileDownloadState(event) ==
            GroupFileDownloadState.complete,
        reason: 'first recipient verifies the shared file',
        timeout: const Duration(seconds: 20),
      );
      Future<void> checkCopy(MessengerController peer) async {
        final bytes = await File(peer.groupFilePathFor(event)!).readAsBytes();
        expect(listEquals(bytes, content), isTrue);
      }

      await checkCopy(holder);
      expect(holder.groupFileSession(event)!.provider.sharing, isTrue);
      expect(
        holder.groupFileSession(event)!.manifest.pieceHashes,
        hasLength(2),
      );
      expect(
        returning.messagesForGroup(id).where((m) => m.id == event),
        isEmpty,
      );
      expect(returning.groupFileSession(event), isNull);
      // Only the verified copy can serve the returning member.
      network.bridges.remove(author.identity!.irohEndpointId);
      active.remove(author);
      author.dispose();
      await file.delete();
      network.groupFileHeaders.clear();
      network.bridges[endpoint] = absent;
      returning.onConnectivityChanged(interfaceLabel: 'wifi');
      await _waitForIroh(
        () => returning
            .messagesForGroup(id)
            .any((m) => m.id == event && m.groupFile != null),
        reason: 'the original signed file offer arrives on reconnect',
      );
      await _waitForIroh(
        () =>
            returning.groupFileDownloadState(event) ==
            GroupFileDownloadState.complete,
        reason: 'automatic handoff without a manual download',
        timeout: const Duration(seconds: 20),
      );
      final session = returning.groupFileSession(event)!;
      expect(session.event.authorDeviceId, authorId);
      expect(session.preferences.accepted, isFalse);
      expect(returning.groupFileVerifiedBytes(event), content.length);
      await checkCopy(returning);
      expect(
        network.groupFileHeaders
            .where((h) => h.eventId == event && h.recipient == returningId)
            .map((h) => h.sender)
            .toSet(),
        {holderId},
      );
      expect(returning.contactByDeviceId(holderId), isNull);
      expect(
        relay.storedEnvelopes.where((e) => e.kind == 'group_file_part'),
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'group files get receipts and stay finished with nobody reachable',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final aliceRoot = await Directory.systemTemp.createTemp('conest_gf_a-');
      final bobRoot = await Directory.systemTemp.createTemp('conest_gf_b-');
      addTearDown(() async {
        if (await aliceRoot.exists()) await aliceRoot.delete(recursive: true);
        if (await bobRoot.exists()) await bobRoot.delete(recursive: true);
      });
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        vaultStore: bobVault,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => bobRoot,
      );
      var aliceDisposed = false;
      var bobDisposed = false;
      addTearDown(() {
        if (!aliceDisposed) alice.dispose();
        if (!bobDisposed) bob.dispose();
      });
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Receipts',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);
      alice.beginDebugFileTimingCapture();
      bob.beginDebugFileTimingCapture();
      final source = await File(
        '${aliceRoot.path}/photo.bin',
      ).writeAsBytes([4, 8, 15, 16, 23, 42]);
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'photo.bin',
        mimeType: 'application/octet-stream',
      );
      final eventId = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .id;
      await _waitForIroh(
        () => bob.groupFileSession(eventId) != null,
        reason: 'the receiver has the file offer before transfer completes',
      );
      expect(bob.debugFileCompletionMs(eventId), isNull);
      final bobId = bob.identity!.deviceId;
      ChatMessage aliceCopy() => alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.id == eventId);
      // Sent, not "waiting for a reachable path".
      expect(aliceCopy().state, isNot(DeliveryState.pending));
      await _waitForIroh(
        () =>
            bob.groupFileSession(eventId)?.download.state ==
            GroupFileDownloadState.complete,
      );
      expect(bob.debugFileCompletionMs(eventId), isNotNull);
      await _waitForIroh(
        () => aliceCopy().recipientStates[bobId] == DeliveryState.delivered,
        reason: 'Bob tells Alice he has the file',
      );
      await _waitForIroh(
        () => alice.debugFileConfirmationMs(eventId).length == 1,
        reason: 'the sender records Bob\'s complete-file receipt once',
      );
      expect(alice.debugFileConfirmationMs(eventId), hasLength(1));
      expect(bob.debugGroupFileDataRoute(eventId, 1), 'irohDirect');
      final receipts = alice.debugGroupFileConfirmations(eventId);
      expect(receipts, {
        bobId: {
          'senderReceiptMs': alice.debugFileConfirmationMs(eventId).single,
          'ackIngress': 'irohDirect',
        },
      });
      expect(aliceCopy().state, DeliveryState.delivered);

      // Starting a later diagnostic run clears the old run's capture, while
      // reports already built from it remain independent copies.
      alice.beginDebugFileTimingCapture();
      bob.beginDebugFileTimingCapture();
      expect(alice.debugFileConfirmationMs(eventId), isEmpty);
      expect(alice.debugGroupFileConfirmations(eventId), isEmpty);
      expect(receipts, hasLength(1));
      expect(bob.debugGroupFileDataRoute(eventId, 1), isNull);
      expect(bob.debugFileCompletionMs(eventId), isNull);

      // Nobody else is reachable when Bob starts again.
      alice.dispose();
      aliceDisposed = true;
      bob.dispose();
      bobDisposed = true;
      final resumed = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: bobVault,
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(resumed.dispose);
      await _waitForIroh(
        () =>
            resumed.groupFileSession(eventId)?.download.state ==
            GroupFileDownloadState.complete,
        reason: 'a file held whole needs no provider',
      );
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    'retained group file sessions restore providers after a vault restart',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final aliceRoot = await Directory.systemTemp.createTemp(
        'conest_group_file_restart_alice-',
      );
      final bobRoot = await Directory.systemTemp.createTemp(
        'conest_group_file_restart_bob-',
      );
      addTearDown(() async {
        if (await aliceRoot.exists()) await aliceRoot.delete(recursive: true);
        if (await bobRoot.exists()) await bobRoot.delete(recursive: true);
      });
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        vaultStore: bobVault,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(alice.dispose);
      var bobDisposed = false;
      addTearDown(() {
        if (!bobDisposed) bob.dispose();
      });
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Restartable files',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);

      final source = await File(
        '${aliceRoot.path}/source.bin',
      ).writeAsBytes([1, 3, 3, 7, 9]);
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'restartable.bin',
        mimeType: 'application/octet-stream',
      );
      final eventId = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .id;
      await _waitForIroh(
        () => bob
            .messagesForGroup(group.groupId)
            .any((message) => message.id == eventId),
      );
      await _waitForIroh(
        () =>
            bob.groupFileSession(eventId)?.download.state ==
            GroupFileDownloadState.complete,
      );

      bob.dispose();
      bobDisposed = true;
      final resumed = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: bobVault,
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(resumed.dispose);
      await _waitForIroh(
        () =>
            resumed.groupFileSession(eventId)?.download.state ==
            GroupFileDownloadState.complete,
      );
      expect(await File(resumed.groupFilePathFor(eventId)!).readAsBytes(), [
        1,
        3,
        3,
        7,
        9,
      ]);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  for (final lan in [true, false]) {
    test(
      'real socket group-only messaging uses ${lan ? "LAN" : "custom relay"}',
      () async {
        Future<LocalRelayNode> startNode() async {
          final reservation = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final port = reservation.port;
          await reservation.close();
          final node = LocalRelayNode(maxRequestsPerMinute: 10000);
          await node.start(port);
          addTearDown(node.stop);
          return node;
        }

        int? relayPort;
        if (!lan) {
          final reservation = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          relayPort = reservation.port;
          await reservation.close();
          final directory = await Directory.systemTemp.createTemp(
            'conest_group_relay_',
          );
          final process = await Process.start(
            Platform.environment['CONEST_RELAY_TEST_BINARY']!,
            [
              '127.0.0.1:$relayPort',
              '--identity-seed-path',
              '${directory.path}/identity.seed',
              '--database-path',
              '${directory.path}/relay.sqlite3',
              '--max-requests-per-minute',
              '10000',
            ],
          );
          process.stdout.listen((_) {});
          process.stderr.listen((_) {});
          addTearDown(() async {
            process.kill();
            await process.exitCode;
            await directory.delete(recursive: true);
          });
          var ready = false;
          for (var attempt = 0; attempt < 50 && !ready; attempt++) {
            try {
              final socket = await Socket.connect(
                '127.0.0.1',
                relayPort,
                timeout: const Duration(milliseconds: 100),
              );
              socket.destroy();
              ready = true;
            } catch (_) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          }
          expect(ready, isTrue);
        }
        final traffic = <RelayEnvelope>[];
        final peers = <MessengerController>[];
        for (final name in ['Alice', 'Bob', 'Carol']) {
          final node = lan ? await startNode() : _FakeLocalRelayNode();
          final peer = await _createController(
            relayClient: RelayClient(),
            displayName: name,
            createIdentity: false,
            localRelayNode: node,
            lanAddresses: lan ? ['127.0.0.1'] : [],
            transportRegistryFactory: (_) async => null,
          );
          addTearDown(peer.dispose);
          await peer.createIdentity(
            displayName: name,
            internetRelayHost: lan ? null : 'tcp://127.0.0.1',
            internetRelayPort: relayPort ?? 7667,
            localRelayPort: node.port ?? 7667,
          );
          await peer.updateGlobalConnectivity(
            GlobalConnectivityPreferences(
              lanEnabled: lan,
              onlineEnabled: !lan,
              transportPolicies: {
                TransportKind.lan: lan
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
                TransportKind.iroh: TransportPolicy.disabled,
                TransportKind.conestRelay: lan
                    ? TransportPolicy.disabled
                    : TransportPolicy.automatic,
              },
            ),
          );
          if (lan) {
            final onStored = node.onEnvelopeStored;
            node.onEnvelopeStored = (id, envelope) {
              traffic.add(envelope);
              onStored?.call(id, envelope);
            };
          }
          peers.add(peer);
        }
        final [alice, bob, carol] = peers;
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        final group = await alice.createGroup(
          title: 'Socket group',
          members: alice.contacts,
        );
        await bob.pollNow();
        await carol.pollNow();
        expect(bob.contactByDeviceId(carol.identity!.deviceId), isNull);
        await bob.sendGroupMessage(
          groupId: group.groupId,
          body: 'real sockets',
        );
        await carol.pollNow();
        await bob.pollNow();
        await _waitForIroh(
          () => carol.messagesForGroup(group.groupId).isNotEmpty,
        );
        await _waitForIroh(
          () =>
              bob
                  .messagesForGroup(group.groupId)
                  .single
                  .recipientStates[carol.identity!.deviceId] ==
              DeliveryState.delivered,
        );
        if (lan) {
          expect(
            traffic.where(
              (e) =>
                  e.kind == 'group_message' &&
                  e.senderDeviceId == bob.identity!.deviceId,
            ),
            isNotEmpty,
          );
        } else {
          expect(
            peers.every((peer) => peer.pinnedRelayIdentityKeys.isNotEmpty),
            isTrue,
          );
        }
        await carol.sendGroupMessage(
          groupId: group.groupId,
          body: 'socket reply',
        );
        await bob.pollNow();
        await _waitForIroh(
          () => bob.messagesForGroup(group.groupId).length == 2,
        );
      },
      skip: !lan && Platform.environment['CONEST_RELAY_TEST_BINARY'] == null,
    );
  }

  test('a relay with v2 sessions pushes direct and group messages over '
      'subscriptions, a member who is not a contact included', () async {
    await RelayClient.resetSessionsForTesting();
    addTearDown(RelayClient.resetSessionsForTesting);
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final relayPort = reservation.port;
    await reservation.close();
    final relay = LocalRelayNode(
      maxRequestsPerMinute: 10000,
      identitySeed: List<int>.generate(32, (index) => 200 - index),
    );
    await relay.start(relayPort);
    addTearDown(relay.stop);
    final peers = <MessengerController>[];
    for (final name in ['Alice', 'Bob', 'Carol']) {
      final peer = await _createController(
        relayClient: RelayClient(),
        displayName: name,
        createIdentity: false,
        enableLongPoll: true,
        localRelayNode: _FakeLocalRelayNode(),
        lanAddresses: [],
        transportRegistryFactory: (_) async => null,
      );
      addTearDown(peer.dispose);
      await peer.createIdentity(
        displayName: name,
        internetRelayHost: 'tcp://127.0.0.1',
        internetRelayPort: relayPort,
      );
      await peer.updateGlobalConnectivity(
        GlobalConnectivityPreferences(
          lanEnabled: false,
          onlineEnabled: true,
          transportPolicies: {
            TransportKind.lan: TransportPolicy.disabled,
            TransportKind.iroh: TransportPolicy.disabled,
            TransportKind.conestRelay: TransportPolicy.automatic,
          },
        ),
      );
      peers.add(peer);
    }
    final [alice, bob, carol] = peers;
    await _pairControllers(alice, bob);
    await _pairControllers(alice, carol);
    // Every device watches its mailbox with a subscription.
    await _waitForIroh(
      () => peers.every(
        (peer) => relay.subscribedMailboxes.contains(peer.identity!.deviceId),
      ),
      timeout: const Duration(seconds: 40),
    );
    expect(relay.sessionsServed, greaterThan(0));
    await alice.sendMessage(
      contact: alice.contactByDeviceId(bob.identity!.deviceId)!,
      body: 'pushed to Bob',
    );
    await _waitForIroh(
      () => bob
          .messagesFor(alice.identity!.deviceId)
          .any((message) => message.body == 'pushed to Bob'),
      timeout: const Duration(seconds: 20),
    );
    final group = await alice.createGroup(
      title: 'Session group',
      members: alice.contacts,
    );
    await _waitForIroh(
      () =>
          bob.groups.any((entry) => entry.groupId == group.groupId) &&
          carol.groups.any((entry) => entry.groupId == group.groupId),
      timeout: const Duration(seconds: 20),
    );
    expect(bob.contactByDeviceId(carol.identity!.deviceId), isNull);
    await bob.sendGroupMessage(groupId: group.groupId, body: 'over sessions');
    await _waitForIroh(
      () => carol
          .messagesForGroup(group.groupId)
          .any((message) => message.body == 'over sessions'),
      timeout: const Duration(seconds: 20),
    );
  }, timeout: const Timeout(Duration(seconds: 120)));

  test(
    'Iroh bootstrap rejects spoofed endpoint bindings, signatures and unknown messages',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      final invite = await alice.buildInvite();
      RelayEnvelope request(
        String id, {
        ContactInvite? payload,
        String kind = 'contact_exchange',
        String? recipient,
      }) => RelayEnvelope(
        protocolVersion: 1,
        kind: kind,
        messageId: id,
        conversationId: 'pairing',
        senderAccountId: alice.identity!.accountId,
        senderDeviceId: alice.identity!.deviceId,
        recipientDeviceId: recipient ?? bob.identity!.deviceId,
        createdAt: DateTime.now().toUtc(),
        payloadBase64: base64Encode(
          utf8.encode((payload ?? invite).encodePayload()),
        ),
      );
      network.inject(bob.identity!, 'unrelated-endpoint', request('spoofed'));
      network.inject(
        bob.identity!,
        alice.identity!.irohEndpointId!,
        request(
          'tampered',
          payload: invite.copyWithSignature(
            base64Encode(List<int>.filled(64, 0)),
          ),
        ),
      );
      network.inject(
        bob.identity!,
        alice.identity!.irohEndpointId!,
        request('unknown-message', kind: 'message'),
      );
      network.inject(
        bob.identity!,
        alice.identity!.irohEndpointId!,
        request('wrong-recipient', recipient: 'somebody-else'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bob.pendingContactRequests, isEmpty);
      expect(bob.contacts, isEmpty);
      network.inject(
        bob.identity!,
        alice.identity!.irohEndpointId!,
        request('valid'),
      );
      await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
      expect(bob.pendingContactRequests.single.id, 'valid');
    },
  );

  test(
    'unrelated contacts cannot control or collide with another peer attachment and cancellation survives restart',
    () async {
      final relay = _FakeRelayClient();
      final aliceVault = _MemoryVaultStore();
      final aliceRoot = Directory.systemTemp.createTempSync(
        'conest_cancel_restart_',
      );
      addTearDown(() => aliceRoot.deleteSync(recursive: true));
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        attachmentRootProvider: () async => aliceRoot,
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
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      await alice.sendAttachment(
        contact: alice.contactByDeviceId(bob.identity!.deviceId)!,
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'private.bin',
      );
      final message = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((m) => m.attachment != null);
      final descriptor = message.attachment!;
      final crypto = CryptoService(identityProvider: () => carol.identity!);
      for (final kind in [
        'attachment_pause_control',
        'attachment_complete',
        'attachment_cancel',
        'attachment_offer',
      ]) {
        final forged = await crypto.encryptPayloadEnvelope(
          kind: kind,
          messageId: 'forged-$kind',
          conversationId: crypto.conversationIdFor(alice.identity!.deviceId),
          senderAccountId: carol.identity!.accountId,
          senderDeviceId: carol.identity!.deviceId,
          recipientDeviceId: alice.identity!.deviceId,
          contact: carol.contacts.single,
          plaintext: jsonEncode({
            'attachmentId': descriptor.id,
            'paused': true,
            'descriptor': descriptor.toJson(),
          }),
        );
        await relay.storeEnvelope(
          host: 'relay.example',
          port: defaultRelayPort,
          recipientDeviceId: alice.identity!.deviceId,
          envelope: forged,
        );
        await alice.pollNow();
        expect(alice.pauseStateFor(descriptor.id), (
          pausedByMe: false,
          pausedByPeer: false,
        ), reason: kind);
        expect(
          aliceVault._snapshot.transferSessions
              .singleWhere((s) => s.attachment.id == descriptor.id)
              .pausedByPeer,
          isFalse,
          reason: kind,
        );
        expect(
          alice
              .messagesFor(carol.identity!.deviceId)
              .where((m) => m.attachment != null),
          isEmpty,
          reason: kind,
        );
      }
      await alice.cancelTransfer(descriptor.id);
      await _waitForIroh(
        () =>
            aliceVault._snapshot.transferSessions
                .singleWhere((s) => s.attachment.id == descriptor.id)
                .state ==
            TransferState.canceled,
      );
      expect(
        alice
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.id == message.id)
            .state,
        DeliveryState.canceled,
      );
      final restarted = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: aliceVault,
        attachmentRootProvider: () async => aliceRoot,
      );
      addTearDown(restarted.dispose);
      expect(restarted.pauseStateFor(descriptor.id), isNull);
      expect(
        restarted
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.id == message.id)
            .state,
        DeliveryState.canceled,
      );
      expect(aliceRoot.listSync(recursive: true).whereType<File>(), isEmpty);
    },
  );

  test('payload alone adds a contact without a codephrase', () async {
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final invite = _bobInvite();
    final result = await controller.addContactFromInvite(
      alias: 'Bob',
      payload: invite.encodePayload(),
      codephrase: '',
    );

    expect(controller.contacts.single.alias, 'Bob');
    expect(controller.contacts.single.deviceId, invite.deviceId);
    expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
  });

  test(
    'codephrase alone resolves a contact through the shared relay',
    () async {
      final relayClient = _FakeRelayClient();
      final sender = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final receiver = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      final payload = (await sender.buildInvite()).encodePayload();
      final codephrase = currentPairingCodeSnapshotForPayload(
        payload,
      ).codephrase;
      final spacedCodephrase = codephrase.replaceAll('-', ' ');

      final result = await receiver.addContactFromInvite(
        alias: 'Alice',
        payload: '',
        codephrase: spacedCodephrase,
      );

      expect(receiver.contacts.single.deviceId, sender.identity!.deviceId);
      expect(receiver.contacts.single.alias, 'Alice');
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
    },
  );

  test(
    'codephrase resolution tolerates rotation while the other device pairs',
    () async {
      final relayClient = _FakeRelayClient();
      final sender = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final receiver = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      final payload = (await sender.buildInvite()).encodePayload();
      final nextCodephrase = pairingCodephrasesForPayload(
        payload,
        slotOffsets: const <int>[1],
      ).single;

      final result = await receiver.addContactFromInvite(
        alias: 'Alice',
        payload: '',
        codephrase: nextCodephrase,
      );

      expect(receiver.contacts.single.deviceId, sender.identity!.deviceId);
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
    },
  );

  test(
    'relay-disabled peers still advertise direct routes for codephrase add',
    () async {
      final relayClient = _FakeRelayClient();
      final sender = await _createController(
        relayClient: relayClient,
        displayName: 'Android',
      );
      final receiver = await _createController(
        relayClient: relayClient,
        displayName: 'Windows',
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      await sender.updateRelayModeEnabled(false);
      final invite = await sender.buildInvite();
      final payload = invite.encodePayload();
      final codephrase = currentPairingCodeSnapshotForPayload(
        payload,
      ).codephrase;

      expect(invite.relayCapable, isFalse);
      expect(
        invite.routeHints.any((route) => route.kind == PeerRouteKind.lan),
        isTrue,
      );

      final result = await receiver.addContactFromInvite(
        alias: '',
        payload: '',
        codephrase: codephrase,
      );

      expect(result.contact.deviceId, sender.identity!.deviceId);
      expect(result.contact.relayCapable, isFalse);
      expect(result.contact.routeHints, isNotEmpty);
    },
  );

  test('invite route hints stay compact across several networks', () async {
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      lanAddresses: const <String>['10.0.0.20', '172.16.0.20', '192.168.1.20'],
    );
    addTearDown(controller.dispose);

    final invite = await controller.buildInvite();
    final payload = invite.encodePayload();

    expect(invite.routeHints.length, lessThanOrEqualTo(8));
    // Every LAN address goes out, best first (TCP and UDP); the others are
    // TCP only: the best-ranked one can be an interface the peer cannot
    // reach.
    final lan = invite.routeHints
        .where((route) => route.kind == PeerRouteKind.lan)
        .toList();
    expect(lan, hasLength(4));
    expect(lan.first.host, '192.168.1.20');
    expect(lan.map((route) => route.host).toSet(), {
      '192.168.1.20',
      '10.0.0.20',
      '172.16.0.20',
    });
    // A way in from another network always makes it.
    expect(
      invite.routeHints.where((route) => route.kind == PeerRouteKind.relay),
      hasLength(inInclusiveRange(1, 2)),
    );
    expect(controller.invitesReachOverInternet, isTrue);
    expect(payload.length, lessThan(900));
    expect(payload, startsWith('ci6|'));
    expect(invite.usesSignedFormat, isTrue);
    expect(invite.irohEndpointId, isNotEmpty);
  });

  test('an invite with no internet route says so', () async {
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);
    expect(controller.invitesReachOverInternet, isFalse);
  });

  test('hotspot gateway addresses are treated as LAN discovery addresses', () {
    expect(isLanDiscoveryAddress('172.20.10.1'), isTrue);
    expect(isLanDiscoveryAddress('192.168.43.1'), isTrue);
    expect(isIgnoredLanInterfaceName('wlan0'), isFalse);
    expect(isIgnoredLanInterfaceName('docker0'), isTrue);
  });

  test('virtual, VPN and mobile-data interfaces are never LAN', () {
    for (final name in [
      'virbr0',
      'lxcbr0',
      'incusbr0',
      'podman0',
      'cni0',
      'waydroid0',
      'wg0',
      'throne-tun',
      'rmnet_data0',
      'ccmni1',
      'v4-rmnet_data0',
    ]) {
      expect(isIgnoredLanInterfaceName(name), isTrue, reason: name);
    }
    for (final name in ['wlan0', 'wlp3s0', 'enp0s31f6', 'eth0', 'ap0']) {
      expect(isIgnoredLanInterfaceName(name), isFalse, reason: name);
    }
  });

  test(
    'pairing announcements can be fetched by more than one device',
    () async {
      final relayClient = _FakeRelayClient();
      final sender = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final receiverOne = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      final receiverTwo = await _createController(
        relayClient: relayClient,
        displayName: 'Dave',
      );
      addTearDown(sender.dispose);
      addTearDown(receiverOne.dispose);
      addTearDown(receiverTwo.dispose);

      final payload = (await sender.buildInvite()).encodePayload();
      final codephrase = currentPairingCodeSnapshotForPayload(
        payload,
      ).codephrase;

      final first = await receiverOne.addContactFromInvite(
        alias: 'Alice',
        payload: '',
        codephrase: codephrase,
      );
      final second = await receiverTwo.addContactFromInvite(
        alias: 'Alice',
        payload: '',
        codephrase: codephrase,
      );

      expect(first.contact.deviceId, sender.identity!.deviceId);
      expect(second.contact.deviceId, sender.identity!.deviceId);
    },
  );

  test(
    'codephrase LAN discovery uses cached beacon routes when subnet scan misses',
    () async {
      final relayClient = _HostScopedFakeRelayClient();
      final sender = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        lanAddresses: const <String>['192.168.50.22'],
        internetRelayHost: null,
      );
      final receiver = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
        lanAddresses: const <String>['10.10.10.7'],
        internetRelayHost: null,
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      receiver.rememberPairingBeaconRouteForTesting(
        const PeerEndpoint(
          kind: PeerRouteKind.lan,
          host: '192.168.50.22',
          port: defaultRelayPort,
        ),
      );

      final payload = (await sender.buildInvite()).encodePayload();
      final codephrase = currentPairingCodeSnapshotForPayload(
        payload,
      ).codephrase;

      final result = await receiver.addContactFromInvite(
        alias: 'Alice',
        payload: '',
        codephrase: codephrase,
      );

      expect(result.contact.deviceId, sender.identity!.deviceId);
      expect(
        receiver.recentPairingBeaconRoutes.map((route) => route.host),
        contains('192.168.50.22'),
      );
    },
  );

  test(
    'a sealed LAN beacon is accepted as the cleartext one was, and junk is not',
    () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);
      final beacon = {
        'app': 'conest',
        'kind': 'pairing_route',
        'version': 2,
        'deviceId': 'dev-neighbour',
        'relayPort': 7667,
      };
      // Sealed: no cleartext tell, and the route still gets noted.
      final sealed = await LanBeaconCodec.seal(beacon);
      expect(
        utf8.decode(sealed, allowMalformed: true),
        isNot(contains('conest')),
      );
      controller.receivePairingBeaconForTesting(
        Datagram(sealed, InternetAddress('192.168.50.77'), 7668),
      );
      for (var i = 0; i < 60; i++) {
        if (controller.recentPairingBeaconRoutes.any(
          (route) => route.host == '192.168.50.77',
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        controller.recentPairingBeaconRoutes.map((route) => route.host),
        contains('192.168.50.77'),
      );
      // The old cleartext form still works.
      controller.receivePairingBeaconForTesting(
        Datagram(
          utf8.encode(jsonEncode({...beacon, 'relayPort': 7700})),
          InternetAddress('192.168.50.78'),
          7668,
        ),
      );
      expect(
        controller.recentPairingBeaconRoutes.map((route) => route.host),
        contains('192.168.50.78'),
      );
      // Damaged or random datagrams note nothing.
      final damaged = Uint8List.fromList(
        await LanBeaconCodec.seal({...beacon, 'relayPort': 7701}),
      )..[20] ^= 1;
      controller.receivePairingBeaconForTesting(
        Datagram(damaged, InternetAddress('192.168.50.79'), 7668),
      );
      controller.receivePairingBeaconForTesting(
        Datagram(
          Uint8List.fromList(List<int>.generate(90, (i) => i * 3 + 1)),
          InternetAddress('192.168.50.80'),
          7668,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 800));
      final hosts = controller.recentPairingBeaconRoutes
          .map((route) => route.host)
          .toSet();
      expect(hosts, isNot(contains('192.168.50.79')));
      expect(hosts, isNot(contains('192.168.50.80')));
    },
  );

  test(
    'a flood of sealed LAN beacons is opened only up to a cap a second',
    () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);
      final sealed = await LanBeaconCodec.seal({
        'app': 'conest',
        'kind': 'pairing_route',
        'deviceId': 'dev-flood',
        'relayPort': 7667,
      });
      for (var i = 1; i <= 120; i++) {
        controller.receivePairingBeaconForTesting(
          Datagram(sealed, InternetAddress('192.168.61.$i'), 7668),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      final hosts = controller.recentPairingBeaconRoutes
          .map((route) => route.host)
          .toSet();
      expect(hosts, isNotEmpty);
      expect(hosts.length, lessThan(120));
    },
  );

  test('rotatePairingCodeNow changes the codephrase immediately', () async {
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final firstPayload = (await controller.buildInvite()).encodePayload();
    final firstCode = currentPairingCodeSnapshotForPayload(
      firstPayload,
    ).codephrase;
    final secondPayload = (await controller.rotatePairingCodeNow())
        .encodePayload();
    final secondCode = currentPairingCodeSnapshotForPayload(
      secondPayload,
    ).codephrase;

    expect(secondPayload, isNot(firstPayload));
    expect(secondCode, isNot(firstCode));
  });

  test(
    'adding a contact creates a pending request on the other side',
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

      final result = await alice.addContactFromInvite(
        alias: 'Bob',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
      await bob.pollNow();
      expect(bob.contacts, isEmpty);
      expect(bob.pendingContactRequests, hasLength(1));
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      expect(
        bob.contacts.any(
          (contact) => contact.deviceId == alice.identity!.deviceId,
        ),
        isTrue,
      );
    },
  );

  test('group records round-trip and v0.1 vaults load without groups', () {
    final createdAt = DateTime.utc(2026, 4, 25, 10);
    final group = GroupRecord(
      groupId: 'grp-test',
      title: 'Core team',
      ownerDeviceId: 'dev-alice',
      adminDeviceIds: const <String>['dev-alice', 'dev-bob', 'dev-bob'],
      moderatorDeviceIds: const <String>[
        'dev-bob',
        'dev-carol',
        'dev-dana',
        'dev-erin',
      ],
      memberDeviceIds: const <String>['dev-bob', 'dev-carol', 'dev-dana'],
      removedDeviceIds: const <String>['dev-dana', 'dev-alice'],
      memberProfiles: <GroupMemberProfile>[
        GroupMemberProfile(
          accountId: 'acc-bob',
          deviceId: 'dev-bob',
          displayName: 'Bob',
          bio: 'group profile',
          relayCapable: true,
          publicKeyBase64: 'bob-key',
          routeHints: const <PeerEndpoint>[
            PeerEndpoint(
              kind: PeerRouteKind.relay,
              host: 'relay.example',
              port: defaultRelayPort,
            ),
          ],
        ),
      ],
      membershipVersion: 3,
      createdAt: createdAt,
      updatedAt: createdAt.add(const Duration(minutes: 2)),
    );

    final decoded = GroupRecord.fromJson(group.toJson());
    expect(decoded.groupId, group.groupId);
    expect(decoded.adminDeviceIds, ['dev-bob']);
    expect(decoded.moderatorDeviceIds, ['dev-carol']);
    expect(decoded.memberDeviceIds, [
      'dev-alice',
      'dev-bob',
      'dev-carol',
      'dev-dana',
    ]);
    expect(decoded.removedDeviceIds, ['dev-dana']);
    expect(decoded.roleFor('dev-alice'), GroupMemberRole.owner);
    expect(decoded.roleFor('dev-bob'), GroupMemberRole.admin);
    expect(decoded.roleFor('dev-carol'), GroupMemberRole.moderator);
    expect(decoded.roleFor('dev-dana'), isNull);
    expect(decoded.memberProfileFor('dev-bob')?.displayName, 'Bob');
    expect(
      decoded.memberProfileFor('dev-bob')?.routeHints.single.host,
      'relay.example',
    );
    expect(decoded.membershipVersion, 3);

    final legacyJson = Map<String, dynamic>.from(group.toJson())
      ..remove('moderatorDeviceIds');
    final legacy = GroupRecord.fromJson(legacyJson);
    expect(legacy.moderatorDeviceIds, isEmpty);
    expect(legacy.roleFor('dev-bob'), GroupMemberRole.admin);
    expect(legacy.roleFor('dev-carol'), GroupMemberRole.member);

    final migrated = VaultSnapshot.fromJson(const <String, dynamic>{
      'identity': null,
      'contacts': <dynamic>[],
      'reachabilityRecords': <dynamic>[],
      'conversations': <dynamic>[],
      'seenEnvelopeIds': <dynamic>[],
    });
    expect(migrated.groups, isEmpty);
  });

  test(
    'group create and send fans out encrypted messages to members',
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
        title: 'Launch',
        members: alice.contacts,
      );
      await bob.pollNow();
      await carol.pollNow();

      expect(bob.groups.single.groupId, group.groupId);
      expect(carol.groups.single.groupId, group.groupId);

      await alice.sendGroupMessage(groupId: group.groupId, body: 'hello team');
      await bob.pollNow();
      await carol.pollNow();

      expect(bob.messagesForGroup(group.groupId).single.body, 'hello team');
      expect(carol.messagesForGroup(group.groupId).single.body, 'hello team');
      final groupEnvelopes = relayClient.storedEnvelopes.where(
        (envelope) => envelope.kind == 'group_message',
      );
      expect(groupEnvelopes, hasLength(2));
      expect(
        groupEnvelopes.every((envelope) => envelope.payloadBase64 == null),
        isTrue,
      );
      expect(
        groupEnvelopes.every((envelope) => envelope.ciphertextBase64 != null),
        isTrue,
      );
    },
  );

  test('group offline member stays pending and retries later', () async {
    late String carolDeviceId;
    var failCarolGroupMessages = true;
    var now = DateTime.utc(2026, 7, 13, 12);
    final relayClient = _FakeRelayClient(
      shouldFailStore: (_, _, _, recipientDeviceId, envelope) =>
          failCarolGroupMessages &&
          envelope.kind == 'group_message' &&
          recipientDeviceId == carolDeviceId,
    );
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      nowProvider: () => now,
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
      nowProvider: () => now,
    );
    final carol = await _createController(
      relayClient: relayClient,
      displayName: 'Carol',
      nowProvider: () => now,
    );
    carolDeviceId = carol.identity!.deviceId;
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);

    await _pairControllers(alice, bob);
    await _pairControllers(alice, carol);
    final group = await alice.createGroup(
      title: 'Launch',
      members: alice.contacts,
    );
    await bob.pollNow();
    await carol.pollNow();

    await alice.sendGroupMessage(groupId: group.groupId, body: 'retry me');
    final queued = alice.messagesForGroup(group.groupId).single;
    expect(queued.recipientStates[carolDeviceId], DeliveryState.pending);
    expect(
      queued.recipientStates[bob.identity!.deviceId],
      isNot(DeliveryState.pending),
    );

    failCarolGroupMessages = false;
    now = now.add(const Duration(seconds: 16));
    await alice.retryUnacknowledgedMessagesNow();
    await carol.pollNow();
    // LAN-first preferred routes can leave a microtask of group-message
    // snapshot work pending right after pollNow returns under specific
    // test orderings; an empty delay drains it. In production every
    // notifyListeners triggers a fresh UI read on the next frame anyway.
    await Future<void>.delayed(Duration.zero);

    expect(carol.messagesForGroup(group.groupId).single.body, 'retry me');
    final retried = alice.messagesForGroup(group.groupId).single;
    expect(
      retried.recipientStates[carolDeviceId],
      isNot(DeliveryState.pending),
    );
  });

  test('group read receipts update per-member recipient state', () async {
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
      title: 'Read receipts',
      members: alice.contacts,
    );
    await bob.pollNow();

    await alice.sendGroupMessage(groupId: group.groupId, body: 'seen?');
    await bob.pollNow();
    final inbound = bob.messagesForGroup(group.groupId).single;
    await bob.markGroupReadThroughMessage(group.groupId, inbound);
    await alice.pollNow();

    final outbound = alice.messagesForGroup(group.groupId).single;
    expect(
      outbound.recipientStates[bob.identity!.deviceId],
      DeliveryState.read,
    );
  });

  test('group replies preserve quoted metadata', () async {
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
      title: 'Replies',
      members: alice.contacts,
    );
    await bob.pollNow();

    await alice.sendGroupMessage(groupId: group.groupId, body: 'first');
    await bob.pollNow();
    final first = bob.messagesForGroup(group.groupId).single;
    await bob.sendGroupMessage(
      groupId: group.groupId,
      body: 'second',
      replyTo: first,
    );
    await alice.pollNow();

    final reply = alice.messagesForGroup(group.groupId).last;
    expect(reply.body, 'second');
    expect(reply.replyToMessageId, first.id);
    expect(reply.replySnippet, 'first');
    expect(reply.replySenderDeviceId, alice.identity!.deviceId);
  });

  test('group members can reach each other without being contacts', () async {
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
      title: 'Non-contact members',
      members: alice.contacts,
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(
      bob.contacts.any(
        (contact) => contact.deviceId == carol.identity!.deviceId,
      ),
      isFalse,
    );
    expect(
      carol.contacts.any(
        (contact) => contact.deviceId == bob.identity!.deviceId,
      ),
      isFalse,
    );
    expect(
      bob.groups.single.memberProfileFor(carol.identity!.deviceId),
      isNotNull,
    );
    expect(
      carol.groups.single.memberProfileFor(bob.identity!.deviceId),
      isNotNull,
    );

    await bob.sendGroupMessage(groupId: group.groupId, body: 'from bob');
    await alice.pollNow();
    await carol.pollNow();
    await bob.pollNow();

    expect(alice.messagesForGroup(group.groupId).single.body, 'from bob');
    expect(carol.messagesForGroup(group.groupId).single.body, 'from bob');
    final bobOutbound = bob.messagesForGroup(group.groupId).single;
    expect(
      bobOutbound.recipientStates[carol.identity!.deviceId],
      isNot(DeliveryState.pending),
    );

    await carol.sendGroupMessage(groupId: group.groupId, body: 'from carol');
    await alice.pollNow();
    await bob.pollNow();

    expect(bob.messagesForGroup(group.groupId).last.body, 'from carol');
    expect(alice.messagesForGroup(group.groupId).last.body, 'from carol');

    await alice.removeContact(carol.identity!.deviceId, notifyPeer: false);
    expect(
      alice.contacts.any(
        (contact) => contact.deviceId == carol.identity!.deviceId,
      ),
      isFalse,
    );

    await alice.sendGroupMessage(
      groupId: group.groupId,
      body: 'from creator after contact removal',
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(
      carol.messagesForGroup(group.groupId).last.body,
      'from creator after contact removal',
    );
    expect(
      bob.messagesForGroup(group.groupId).last.body,
      'from creator after contact removal',
    );
  });

  test(
    'owner can remove a group member and removed member cannot send',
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
        title: 'Removal',
        members: alice.contacts,
      );
      await bob.pollNow();

      await alice.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: bob.identity!.deviceId,
      );
      await bob.pollNow();

      // Bob keeps the group visible (he can still see history and the
      // "you left" badge will render in the sidebar) until he explicitly
      // calls removeGroupFromList.
      expect(bob.visibleGroups, hasLength(1));
      expect(
        bob.visibleGroups.single.hasActiveMember(bob.identity!.deviceId),
        isFalse,
      );
      expect(bob.visibleGroups.single.localRemovedAt, isNull);
      expect(
        bob.sendGroupMessage(groupId: group.groupId, body: 'nope'),
        throwsArgumentError,
      );
    },
  );

  test('removing a member stops messages waiting for them', () async {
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
      title: 'Waiting',
      members: alice.contacts,
    );
    await bob.pollNow();
    await alice.pollNow();
    // Carol is away: only Bob receives it.
    await alice.sendGroupMessage(groupId: group.groupId, body: 'hello');
    await bob.pollNow();
    await alice.pollNow();
    final carolId = carol.identity!.deviceId;
    final bobId = bob.identity!.deviceId;
    var sent = alice.messagesForGroup(group.groupId).last;
    expect(sent.recipientStates[bobId], DeliveryState.delivered);
    expect(sent.recipientStates[carolId]!.awaitsRecipientAck, isTrue);
    expect(sent.state.awaitsRecipientAck, isTrue);

    await alice.removeGroupMember(
      groupId: group.groupId,
      memberDeviceId: carolId,
    );
    sent = alice.messagesForGroup(group.groupId).last;
    expect(sent.recipientStates[carolId], DeliveryState.canceled);
    expect(sent.state, DeliveryState.delivered);
    expect(alice.groupDeliverySummary(sent), 'Delivered to all 1');

    // Added again: the message waits for her again.
    await alice.addGroupMembers(
      groupId: group.groupId,
      members: [alice.contacts.firstWhere((c) => c.deviceId == carolId)],
    );
    sent = alice.messagesForGroup(group.groupId).last;
    expect(sent.recipientStates[carolId], DeliveryState.pending);
    expect(sent.state.awaitsRecipientAck, isTrue);
  });

  for (final (grouped, change) in [
    (false, 'cancel'),
    (false, 'forced delete'),
    (false, 'edit'),
    (false, 'recipient key'),
    (false, 'late recipient key'),
    (false, 'same key'),
    (false, 'reset'),
    (false, 'late reset'),
    (false, 'late edit'),
    (false, 'late replacement'),
    (false, 'forced valid'),
    (false, 'forced reaction'),
    (true, 'remove'),
    (true, 'late remove'),
    (true, 'delete'),
    (true, 'edit'),
    (true, 'reset'),
    (true, 'recipient key'),
    (true, 'forced remove'),
    (true, 'forced valid'),
    (true, 'forced reaction'),
    (true, 'other receipt'),
  ]) {
    final kind = grouped ? 'group_message' : 'direct_message';
    test('primary $kind during handoff ($change)', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> member(String name) async {
        final c = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          internetRelayHost: null,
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
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final carol = change == 'other receipt' ? await member('Carol') : null;
      if (carol != null) await _pairControllers(alice, carol);
      final groupId = grouped
          ? (await alice.createGroup(
              title: 'Friends',
              members: alice.contacts,
            )).groupId
          : null;
      const id = 'text-in-flight';
      final held = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      relay.shouldFailStore = (_, _, _, _, e) => e.kind == kind;
      // A forced retry starts with an accepted but unconfirmed copy.
      // Delay one actual handoff until the controller's state changes.
      var armed = !change.startsWith('forced');
      var attempts = 0;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind != kind ||
            envelope.messageId != id ||
            envelope.recipientDeviceId != bobId) {
          return false;
        }
        if (!armed) return true;
        attempts++;
        if (!held.isCompleted) {
          held.complete();
          await release.future;
          if (change.startsWith('late')) return true;
          throw StateError('First stream failed');
        }
        return change == 'late replacement';
      };
      ContactRecord peer() => alice.contactByDeviceId(bobId)!;
      Future<void> send() => groupId == null
          ? alice.sendMessage(
              contact: peer(),
              body: 'original',
              outgoingMessageId: id,
            )
          : alice.sendGroupMessage(
              groupId: groupId,
              body: 'original',
              outgoingMessageId: id,
            );
      ChatMessage row() =>
          (groupId == null
                  ? alice.messagesFor(bobId)
                  : alice.messagesForGroup(groupId))
              .singleWhere((m) => m.id == id);
      if (!armed) {
        await send();
        armed = true;
      }
      final sending = change.startsWith('forced')
          ? alice.retryUnacknowledgedMessagesNow()
          : send();
      await held.future.timeout(const Duration(seconds: 5));
      switch (change) {
        case 'cancel':
          await alice.cancelPendingMessage(contact: peer(), messageId: id);
        case 'forced delete':
          await alice.deleteMessage(contact: peer(), messageId: id);
        case 'edit':
        case 'late edit':
          if (groupId == null) {
            await alice.editMessage(
              contact: peer(),
              messageId: id,
              body: 'edited',
            );
          } else {
            await alice.changeGroupMessage(
              groupId: groupId,
              messageId: id,
              body: 'edited',
            );
          }
        case 'forced reaction':
          if (groupId == null) {
            await alice.toggleMessageReaction(
              contact: peer(),
              messageId: id,
              emoji: '👍',
            );
          } else {
            await alice.toggleGroupReaction(
              groupId: groupId,
              messageId: id,
              emoji: '👍',
            );
          }
        case 'same key':
          await alice.setContactSigningKeyForTesting(
            bobId,
            peer().signingPublicKeyBase64!,
          );
        case 'late recipient key':
        case 'recipient key':
          await alice.setContactSigningKeyForTesting(bobId, 'AAAA');
        case 'reset':
        case 'late reset':
          await alice.resetIdentity();
        case 'late replacement':
          await send();
        case 'remove':
        case 'late remove':
        case 'forced remove':
          await alice.removeGroupMember(
            groupId: groupId!,
            memberDeviceId: bobId,
          );
        case 'delete':
          await alice.changeGroupMessage(
            groupId: groupId!,
            messageId: id,
            delete: true,
          );
          expect(
            alice.messagesForGroup(groupId).where((m) => m.id == id),
            isEmpty,
          );
        case 'other receipt':
          await _waitForIroh(
            () =>
                row().recipientStates[carol!.identity!.deviceId] ==
                DeliveryState.delivered,
          );
      }
      final expected = change == 'late replacement' ? 2 : 1;
      expect(attempts, expected);
      final retained = change.startsWith('late') && change != 'late reset'
          ? row()
          : null;
      release.complete();
      await sending;
      final valid =
          change == 'same key' ||
          change == 'forced valid' ||
          change == 'forced reaction' ||
          change == 'other receipt';
      expect(attempts, valid ? 2 : expected);
      if (retained != null) expect(row(), same(retained));
      if (valid) {
        await _waitForIroh(
          () =>
              (groupId == null
                      ? bob.messagesFor(aliceId)
                      : bob.messagesForGroup(groupId))
                  .any((m) => m.id == id && m.body == 'original'),
        );
      }
    });
  }

  for (final grouped in [false, true]) {
    final kind = grouped ? 'group' : 'direct';
    test('automatic $kind retry checks again after a carrier wait', () async {
      final network = _FakeCarrierNetwork();
      final relay = _FakeRelayClient();
      const address = 'npub-alice|wss://relay.one';
      Future<MessengerController> member(String name, String address) async {
        final c = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(c.dispose);
        await network.join(c, address);
        return c;
      }

      final alice = await member('Alice', address);
      final bob = await member('Bob', 'npub-bob|wss://relay.two');
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      await _pairControllers(alice, bob);
      final chat = grouped
          ? (await alice.createGroup(
              title: 'Friends',
              members: alice.contacts,
            )).groupId
          : null;
      await bob.pollNow();
      await alice.pollNow();
      Future<void> routes(bool carrier) => alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(
          lanEnabled: false,
          transportPolicies: {
            for (final kind in TransportKind.values)
              kind: carrier && kind == TransportKind.nostr
                  ? TransportPolicy.automatic
                  : TransportPolicy.disabled,
          },
        ),
      );
      await routes(false);
      relay.shouldFailStore = (_, _, _, _, _) => true;
      const id = 'old-text';
      if (chat == null) {
        await alice.sendMessage(
          contact: alice.contacts.single,
          body: 'old',
          outgoingMessageId: id,
        );
        await alice.sendMessage(contact: alice.contacts.single, body: 'next');
      } else {
        await alice.sendGroupMessage(
          groupId: chat,
          body: 'old',
          outgoingMessageId: id,
        );
      }
      final channel = _DelayedSyncChannel(network, address);
      addTearDown(() {
        if (!channel.release.isCompleted) channel.release.complete();
      });
      alice.carrierTransport(TransportKind.nostr)!.attach(channel);
      await routes(true);
      alice.resendWaitingMessagesForTesting(bobId);
      final target = carrierSendId(bobId, id);
      await _waitForIroh(() => channel.waiting.contains(target));
      if (chat == null) {
        await alice.cancelPendingMessage(
          contact: alice.contacts.single,
          messageId: id,
        );
      } else {
        await alice.changeGroupMessage(
          groupId: chat,
          messageId: id,
          delete: true,
        );
      }
      channel.release.complete();
      await _waitForIroh(
        () =>
            channel.cancelled.contains(target) || channel.sent.contains(target),
      );
      expect(channel.cancelled, contains(target));
      expect(channel.sent, isNot(contains(target)));
      if (chat == null) {
        await _waitForIroh(
          () => bob.messagesFor(aliceId).any((m) => m.body == 'next'),
        );
        expect(bob.messagesFor(aliceId).any((m) => m.body == 'old'), isFalse);
      }
    });
  }

  test('a retry after the receipt came sends nothing', () async {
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
    final group = await alice.createGroup(
      title: 'Copies',
      members: alice.contacts,
    );
    await bob.pollNow();
    await alice.pollNow();

    await alice.sendMessage(contact: alice.contacts.single, body: 'direct');
    await alice.sendGroupMessage(groupId: group.groupId, body: 'grouped');
    // Copies taken by a retry pass before the receipts came.
    final direct = alice.messagesFor(bobId).last;
    final grouped = alice.messagesForGroup(group.groupId).last;
    expect(direct.state.awaitsRecipientAck, isTrue);
    await bob.pollNow();
    await alice.pollNow();
    expect(alice.messagesFor(bobId).last.state, DeliveryState.delivered);
    expect(
      alice.messagesForGroup(group.groupId).last.recipientStates[bobId],
      DeliveryState.delivered,
    );

    int storedCopies(String id) => relayClient.storedEnvelopes
        .where((envelope) => envelope.messageId == id)
        .length;
    final before = (storedCopies(direct.id), storedCopies(grouped.id));
    expect(await alice.retryMessageForTesting(bobId, direct), isTrue);
    expect(
      await alice.retryMessageForTesting(
        bobId,
        grouped,
        groupId: group.groupId,
      ),
      isTrue,
    );
    expect((storedCopies(direct.id), storedCopies(grouped.id)), before);
  });

  test('owner can add a member after group creation', () async {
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
    final bobContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == bob.identity!.deviceId,
    );
    final carolContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == carol.identity!.deviceId,
    );
    final group = await alice.createGroup(
      title: 'Add later',
      members: [bobContact],
    );
    await bob.pollNow();

    await alice.addGroupMembers(
      groupId: group.groupId,
      members: [carolContact],
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(
      bob.groups.single.activeMemberDeviceIds,
      contains(carol.identity!.deviceId),
    );
    expect(carol.groups.single.groupId, group.groupId);
    expect(carol.groups.single.membershipVersion, 2);
  });

  test('owner can assign and demote group roles', () async {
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
    final bobContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == bob.identity!.deviceId,
    );
    final carolContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == carol.identity!.deviceId,
    );

    final group = await alice.createGroup(
      title: 'Roles',
      members: [bobContact, carolContact],
      adminDeviceIds: [bob.identity!.deviceId],
      moderatorDeviceIds: [carol.identity!.deviceId],
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(group.roleFor(alice.identity!.deviceId), GroupMemberRole.owner);
    expect(
      bob.groups.single.roleFor(bob.identity!.deviceId),
      GroupMemberRole.admin,
    );
    expect(
      carol.groups.single.roleFor(carol.identity!.deviceId),
      GroupMemberRole.moderator,
    );

    await alice.setGroupMemberRole(
      groupId: group.groupId,
      memberDeviceId: carol.identity!.deviceId,
      role: GroupMemberRole.admin,
    );
    await alice.setGroupMemberRole(
      groupId: group.groupId,
      memberDeviceId: bob.identity!.deviceId,
      role: GroupMemberRole.member,
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(
      alice.groups.single.roleFor(carol.identity!.deviceId),
      GroupMemberRole.admin,
    );
    expect(
      bob.groups.single.roleFor(bob.identity!.deviceId),
      GroupMemberRole.member,
    );
    expect(
      carol.groups.single.roleFor(bob.identity!.deviceId),
      GroupMemberRole.member,
    );
    expect(carol.groups.single.membershipVersion, 3);
  });

  test(
    'admin can add and remove ordinary members but cannot manage roles',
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
      final carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );
      final dave = await _createController(
        relayClient: relayClient,
        displayName: 'Dave',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      addTearDown(dave.dispose);

      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await _pairControllers(bob, dave);
      final bobContact = alice.contacts.firstWhere(
        (contact) => contact.deviceId == bob.identity!.deviceId,
      );
      final carolContact = alice.contacts.firstWhere(
        (contact) => contact.deviceId == carol.identity!.deviceId,
      );
      final daveContact = bob.contacts.firstWhere(
        (contact) => contact.deviceId == dave.identity!.deviceId,
      );

      final group = await alice.createGroup(
        title: 'Admin managed',
        members: [bobContact, carolContact],
        adminDeviceIds: [bob.identity!.deviceId, carol.identity!.deviceId],
      );
      await bob.pollNow();
      await carol.pollNow();

      expect(
        bob.setGroupMemberRole(
          groupId: group.groupId,
          memberDeviceId: carol.identity!.deviceId,
          role: GroupMemberRole.member,
        ),
        throwsArgumentError,
      );
      expect(
        bob.removeGroupMember(
          groupId: group.groupId,
          memberDeviceId: alice.identity!.deviceId,
        ),
        throwsArgumentError,
      );
      expect(
        bob.removeGroupMember(
          groupId: group.groupId,
          memberDeviceId: carol.identity!.deviceId,
        ),
        throwsArgumentError,
      );

      await alice.setGroupMemberRole(
        groupId: group.groupId,
        memberDeviceId: carol.identity!.deviceId,
        role: GroupMemberRole.moderator,
      );
      await bob.pollNow();
      await carol.pollNow();

      expect(
        carol.contacts.any(
          (contact) => contact.deviceId == bob.identity!.deviceId,
        ),
        isFalse,
      );
      await bob.addGroupMembers(groupId: group.groupId, members: [daveContact]);
      await alice.pollNow();
      await carol.pollNow();
      await dave.pollNow();

      expect(
        carol.groups.single.activeMemberDeviceIds,
        contains(dave.identity!.deviceId),
      );
      expect(
        dave.groups.single.roleFor(dave.identity!.deviceId),
        GroupMemberRole.member,
      );

      await bob.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: carol.identity!.deviceId,
      );
      await alice.pollNow();
      await carol.pollNow();
      await dave.pollNow();

      expect(
        alice.groups.single.activeMemberDeviceIds,
        isNot(contains(carol.identity!.deviceId)),
      );
      expect(carol.canAddGroupMembers(group.groupId), isFalse);
      expect(
        carol.sendGroupMessage(groupId: group.groupId, body: 'nope'),
        throwsArgumentError,
      );
    },
  );

  test('moderator cannot add or remove group members', () async {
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
    final dave = await _createController(
      relayClient: relayClient,
      displayName: 'Dave',
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    addTearDown(dave.dispose);

    await _pairControllers(alice, bob);
    await _pairControllers(alice, carol);
    await _pairControllers(bob, dave);
    final bobContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == bob.identity!.deviceId,
    );
    final carolContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == carol.identity!.deviceId,
    );
    final daveContact = bob.contacts.firstWhere(
      (contact) => contact.deviceId == dave.identity!.deviceId,
    );

    final group = await alice.createGroup(
      title: 'Moderated',
      members: [bobContact, carolContact],
      moderatorDeviceIds: [bob.identity!.deviceId],
    );
    await bob.pollNow();

    expect(bob.canAddGroupMembers(group.groupId), isFalse);
    expect(
      bob.addGroupMembers(groupId: group.groupId, members: [daveContact]),
      throwsArgumentError,
    );
    expect(
      bob.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: carol.identity!.deviceId,
      ),
      throwsArgumentError,
    );
  });

  test('an offline group leave survives a hidden chat and restart', () async {
    final relay = _FakeRelayClient();
    final vault = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      vaultStore: vault,
    );
    addTearDown(alice.dispose);
    final bobId = bob.identity!.deviceId;
    late final GroupRecord group;
    late final String snapshot;
    try {
      await _pairControllers(alice, bob);
      group = await alice.createGroup(title: 'Offline', members: alice.contacts);
      await bob.pollNow();
      await alice.pollNow();
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'group_leave';
      await bob.leaveGroup(group.groupId);
      expect(bob.groups.single.hasActiveMember(bobId), isFalse);
      final row = bob.pendingGroupMembershipDeliveries.single;
      expect(row.departure, isNotNull);
      expect(row.targetDeviceId, alice.identity!.deviceId);
      await bob.removeGroupFromList(group.groupId);
      await bob.flushPendingChanges();
      expect(alice.groups.single.hasActiveMember(bobId), isTrue);
      snapshot = jsonEncode((await vault.load()).toJson());
    } finally {
      bob.dispose();
    }
    final restored = VaultSnapshot.fromJson(
      jsonDecode(snapshot) as Map<String, dynamic>,
    );
    expect(restored.pendingGroupMembershipDeliveries.single.departure, isNotNull);
    final reopened = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      vaultStore: _MemoryVaultStore().._snapshot = restored,
      createIdentity: false,
    );
    addTearDown(reopened.dispose);
    relay.shouldFailStore = null;
    await reopened.retryUnacknowledgedMessagesNow();
    await alice.pollNow();
    expect(reopened.visibleGroups, isEmpty);
    expect(reopened.pendingGroupMembershipDeliveries, isEmpty);
    expect(alice.groups.single.hasActiveMember(bobId), isFalse);
    expect(alice.groups.single.membershipVersion, group.membershipVersion + 1);
  });

  test('non-owner member can leave a group', () async {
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
      title: 'Leave',
      members: alice.contacts,
    );
    await bob.pollNow();

    await bob.leaveGroup(group.groupId);
    await alice.pollNow();

    // After leaving Bob still sees the group in his list (so he can decide
    // when to remove it himself). The active membership has dropped.
    expect(bob.visibleGroups, hasLength(1));
    expect(
      bob.visibleGroups.single.hasActiveMember(bob.identity!.deviceId),
      isFalse,
    );
    expect(bob.visibleGroups.single.localRemovedAt, isNull);
    expect(
      alice.groups.single.activeMemberDeviceIds,
      isNot(contains(bob.identity!.deviceId)),
    );
  });

  test(
    'a member removed by the owner keeps the group visible until they remove it',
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
        title: 'Boot',
        members: alice.contacts,
      );
      await bob.pollNow();
      expect(bob.visibleGroups, hasLength(1));

      await alice.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: bob.identity!.deviceId,
      );
      await bob.pollNow();

      // Bob still sees the group in his sidebar with hasActiveMember false.
      expect(bob.visibleGroups, hasLength(1));
      expect(
        bob.visibleGroups.single.hasActiveMember(bob.identity!.deviceId),
        isFalse,
      );
      expect(
        alice.groups.single.activeMemberDeviceIds,
        isNot(contains(bob.identity!.deviceId)),
      );
    },
  );

  test(
    'removeGroupFromList hides the group from visibleGroups and deletes its messages',
    () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final vault = _GroupRemovalVault();
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        vaultStore: vault,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Goodbye',
        members: alice.contacts,
      );
      await alice.sendGroupMessage(groupId: group.groupId, body: 'hello');
      await bob.pollNow();
      expect(bob.messagesForGroup(group.groupId), hasLength(1));

      await bob.leaveGroup(group.groupId);
      await expectLater(
        bob.removeGroupFromList(group.groupId),
        throwsA(isA<FileSystemException>()),
      );
      expect(bob.visibleGroups, hasLength(1));
      expect(bob.messagesForGroup(group.groupId).single.body, 'hello');
      vault.failRemoval = false;
      await bob.removeGroupFromList(group.groupId);
      await bob.setConversationDraft(
        ConversationKind.group,
        group.groupId,
        'a late draft',
      );
      await bob.updateConversationPreferences(
        ConversationKind.group,
        group.groupId,
        pinned: true,
      );
      await bob.flushPendingChanges();
      expect(
        vault._snapshot.conversations.where(
          (c) => c.kind == ConversationKind.group && c.id == group.groupId,
        ),
        isEmpty,
      );
      expect(bob.visibleGroups, isEmpty);
      expect(bob.groups, hasLength(1));
      expect(bob.groups.single.localRemovedAt, isNotNull);
      expect(bob.messagesForGroup(group.groupId), isEmpty);
    },
  );

  test(
    'removeGroupFromList throws while the user is still an active member',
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
        title: 'Cannot remove while active',
        members: alice.contacts,
      );
      await bob.pollNow();

      expect(bob.removeGroupFromList(group.groupId), throwsArgumentError);
    },
  );

  test('owner can transfer group ownership and is demoted to admin', () async {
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
      title: 'Transfer',
      members: alice.contacts,
    );
    await bob.pollNow();
    await carol.pollNow();

    await alice.transferGroupOwnership(
      groupId: group.groupId,
      newOwnerDeviceId: bob.identity!.deviceId,
    );
    await bob.pollNow();
    await carol.pollNow();

    expect(alice.groups.single.ownerDeviceId, bob.identity!.deviceId);
    expect(
      alice.groups.single.roleFor(alice.identity!.deviceId),
      GroupMemberRole.admin,
    );
    expect(bob.groups.single.ownerDeviceId, bob.identity!.deviceId);
    expect(
      bob.groups.single.roleFor(bob.identity!.deviceId),
      GroupMemberRole.owner,
    );
    expect(carol.groups.single.ownerDeviceId, bob.identity!.deviceId);
    expect(
      carol.groups.single.roleFor(alice.identity!.deviceId),
      GroupMemberRole.admin,
    );
  });

  test('transferGroupOwnership rejects non-owner caller', () async {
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
      title: 'Not yours',
      members: alice.contacts,
    );
    await bob.pollNow();

    expect(
      bob.transferGroupOwnership(
        groupId: group.groupId,
        newOwnerDeviceId: alice.identity!.deviceId,
      ),
      throwsArgumentError,
    );
  });

  test('transferGroupOwnership rejects an inactive target', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);

    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: _bobInvite().encodePayload(),
      codephrase: '',
    );
    final group = await alice.createGroup(
      title: 'Inactive transfer',
      members: alice.contacts,
    );
    await alice.removeGroupMember(
      groupId: group.groupId,
      memberDeviceId: 'dev-bob',
    );

    expect(
      alice.transferGroupOwnership(
        groupId: group.groupId,
        newOwnerDeviceId: 'dev-bob',
      ),
      throwsArgumentError,
    );
  });

  test('owner can dissolve a group for everyone', () async {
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
      title: 'Dissolve me',
      members: alice.contacts,
    );
    await bob.pollNow();

    await alice.dissolveGroup(group.groupId);
    await bob.pollNow();

    expect(
      alice.groups.single.hasActiveMember(alice.identity!.deviceId),
      isFalse,
    );
    expect(alice.groups.single.activeMemberDeviceIds, isEmpty);
    expect(bob.groups.single.hasActiveMember(bob.identity!.deviceId), isFalse);
    expect(bob.groups.single.activeMemberDeviceIds, isEmpty);
  });

  test('dissolveGroup rejects non-owner caller', () async {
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
      title: 'You cannot dissolve',
      members: alice.contacts,
    );
    await bob.pollNow();

    expect(bob.dissolveGroup(group.groupId), throwsArgumentError);
  });

  test(
    'pending group membership delivery is cleared after the target acks',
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
        title: 'Pending',
        members: alice.contacts,
      );
      // After the synchronous send, Alice has at least one pending entry
      // for Bob (the ack hasn't come back yet — Bob still has to poll).
      expect(
        alice.pendingGroupMembershipDeliveries.any(
          (entry) =>
              entry.groupId == group.groupId &&
              entry.targetDeviceId == bob.identity!.deviceId,
        ),
        isTrue,
      );

      // Bob polls, applies the membership update, and acks. Alice polls
      // to receive the ack.
      await bob.pollNow();
      await alice.pollNow();

      expect(
        alice.pendingGroupMembershipDeliveries.any(
          (entry) => entry.targetDeviceId == bob.identity!.deviceId,
        ),
        isFalse,
        reason:
            'membership ack from Bob should clear the queued delivery on Alice',
      );
    },
  );

  test(
    'pending membership delivery is upgraded when the version advances',
    () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);

      // Add Bob (and Carol-shaped contact) as offline contacts so the
      // sends queue but never ack — letting us observe the version-upgrade
      // behavior without depending on a live peer.
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final group = await alice.createGroup(
        title: 'Upgrade',
        members: alice.contacts,
      );
      final firstVersion = group.membershipVersion;
      final firstEntry = alice.pendingGroupMembershipDeliveries.firstWhere(
        (entry) => entry.targetDeviceId == 'dev-bob',
      );
      expect(firstEntry.membershipVersion, firstVersion);

      await alice.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: 'dev-bob',
      );
      // After the remove, the queue should still hold a single entry for
      // dev-bob (we re-queue the latest snapshot rather than accumulating).
      final pendingForBob = alice.pendingGroupMembershipDeliveries
          .where((entry) => entry.targetDeviceId == 'dev-bob')
          .toList(growable: false);
      expect(pendingForBob, hasLength(1));
      expect(pendingForBob.single.membershipVersion, greaterThan(firstVersion));
    },
  );

  test(
    'a membership copy sent again carries the signed membership history',
    () async {
      // Nostr only in the lab: the first copy timed out on public relays,
      // the copy sent again had no history proof, and the member could never
      // send to the group ("Waiting for the owner's signed membership history").
      final relayClient = _FakeRelayClient();
      var clock = DateTime.utc(2026, 10, 29, 17);
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => clock,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        nowProvider: () => clock,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      var hold = true;
      relayClient.shouldFailStore = (_, _, _, _, envelope) =>
          hold && envelope.kind == 'group_membership';
      final group = await alice.createGroup(
        title: 'Slow relays',
        members: alice.contacts,
      );
      await bob.pollNow();
      expect(bob.groups, isEmpty);
      hold = false;
      clock = clock.add(const Duration(minutes: 10));
      await alice.retryUnacknowledgedMessagesNow();
      await bob.pollNow();
      expect(bob.groups.map((g) => g.groupId), contains(group.groupId));
      expect(
        await bob.groupHasSignedMembershipForTesting(group.groupId),
        isTrue,
      );
    },
  );

  test('group roles stay bound to the displayed contact after reload', () async {
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    final carol = await _createController(relayClient: relay, displayName: 'Carol');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    await _pairControllers(alice, bob);
    await _pairControllers(alice, carol);
    final first = alice.contacts.firstWhere((c) => c.deviceId == bob.identity!.deviceId);
    final shown = alice.contacts.firstWhere((c) => c.deviceId == carol.identity!.deviceId);
    final pending = shown.copyWith(
      publicKeyBase64: '',
      unverifiedPublicKeyBase64: shown.publicKeyBase64,
      pendingVerification: true,
    );
    final saved = await vault.load();
    await vault.save(saved.copyWith(contacts: [first, pending]));
    await alice.initialize(requireUnlock: true);
    Future<GroupRecord> create(ContactRecord contact) => alice.createGroup(
      title: 'Reviewed',
      members: [first, contact],
      adminDeviceIds: [contact.deviceId],
    );
    await expectLater(create(pending), throwsArgumentError);
    await expectLater(create(shown), throwsArgumentError);
    await expectLater(
      alice.createGroup(
        title: 'No unselected role',
        members: [first],
        moderatorDeviceIds: [shown.deviceId],
      ),
      throwsArgumentError,
    );
    expect(alice.groups, isEmpty);
    expect((await vault.load()).groups, isEmpty);
    final group = await alice.createGroup(title: 'Keep', members: [first]);
    Future<void> add(ContactRecord contact) => alice.addGroupMembers(
      groupId: group.groupId,
      members: [contact],
    );
    await expectLater(add(pending), throwsArgumentError);
    final committed = await vault.load();
    await vault.save(committed.copyWith(contacts: [first, shown]));
    await alice.initialize(requireUnlock: true);
    for (final stale in [
      shown.copyWith(publicKeyBase64: first.publicKeyBase64),
      shown.copyWith(signingPublicKeyBase64: first.signingPublicKeyBase64),
      shown.copyWith(pairingState: ContactPairingState.declined),
      shown.copyWith(accountKeysDiffer: true),
      shown.copyWith(ownDevice: true),
    ]) {
      await expectLater(add(stale), throwsArgumentError);
    }
    expect(alice.groups.single.membershipVersion, group.membershipVersion);
    expect(alice.groups.single.activeMemberDeviceIds, isNot(contains(shown.deviceId)));
    await add(shown.copyWith(alias: 'Outdated nickname'));
    expect(alice.groups.single.activeMemberDeviceIds, contains(shown.deviceId));
    expect(alice.groups.single.membershipVersion, group.membershipVersion + 1);
    await alice.removeGroupMember(
      groupId: group.groupId,
      memberDeviceId: shown.deviceId,
    );
    await alice.removeContact(shown.deviceId, notifyPeer: false);
    await expectLater(create(shown), throwsArgumentError);
    await expectLater(add(shown), throwsArgumentError);
    expect(alice.groups, hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('pending membership deliveries survive a vault round-trip', () async {
    final relayClient = _FakeRelayClient();
    final vaultStore = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      vaultStore: vaultStore,
    );
    addTearDown(alice.dispose);

    // Adding an offline contact + creating a group leaves Alice with a
    // pending membership delivery that hasn't been ack'd yet.
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: _bobInvite().encodePayload(),
      codephrase: '',
    );
    await alice.createGroup(title: 'Persistent', members: alice.contacts);
    expect(alice.pendingGroupMembershipDeliveries, isNotEmpty);

    final persisted = await vaultStore.load();
    expect(
      persisted.pendingGroupMembershipDeliveries.any(
        (entry) => entry.targetDeviceId == 'dev-bob',
      ),
      isTrue,
      reason: 'pending entries must round-trip through the vault store',
    );
  });

  test('stale group membership updates are ignored', () async {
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
    final bobContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == bob.identity!.deviceId,
    );
    final carolContact = alice.contacts.firstWhere(
      (contact) => contact.deviceId == carol.identity!.deviceId,
    );
    final group = await alice.createGroup(
      title: 'Stale',
      members: [bobContact],
    );
    await alice.addGroupMembers(
      groupId: group.groupId,
      members: [carolContact],
    );

    final queue = relayClient._queues[bob.identity!.deviceId]!;
    final memberships = queue
        .where((envelope) => envelope.kind == 'group_membership')
        .toList();
    expect(memberships, hasLength(2));
    queue
      ..removeWhere((envelope) => envelope.kind == 'group_membership')
      ..insertAll(0, memberships.reversed);

    await bob.pollNow();

    expect(bob.groups.single.membershipVersion, 2);
    expect(
      bob.groups.single.activeMemberDeviceIds,
      contains(carol.identity!.deviceId),
    );
  });

  test('unknown group sender is ignored', () async {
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
      title: 'Known group',
      members: alice.contacts,
    );
    await bob.pollNow();

    await relayClient.storeEnvelope(
      host: 'relay.example',
      port: defaultRelayPort,
      recipientDeviceId: bob.identity!.deviceId,
      envelope: RelayEnvelope(
        kind: 'group_message',
        messageId: 'unknown-message',
        conversationId: group.groupId,
        senderAccountId: 'acc-missing',
        senderDeviceId: 'dev-missing',
        recipientDeviceId: bob.identity!.deviceId,
        createdAt: DateTime.now().toUtc(),
        payloadBase64: base64Encode(utf8.encode('plaintext')),
      ),
    );

    await bob.pollNow();

    expect(bob.messagesForGroup(group.groupId), isEmpty);
  });

  test(
    'checking paths exchanges refreshed route information both ways',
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

      await bob.addContactFromInvite(
        alias: 'Alice',
        payload: (await alice.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await alice.pollNow();
      await alice.approvePendingContactRequest(
        alice.pendingContactRequests.single.id,
      );

      await alice.updateLocalRelayPort(8777);
      expect(
        bob.contacts.single.routeHints.any((route) => route.port == 8777),
        isFalse,
      );

      await bob.checkContactRoutes(bob.contacts.single);
      await alice.pollNow();
      await bob.pollNow();

      expect(
        bob.contacts.single.routeHints.any((route) => route.port == 8777),
        isTrue,
      );
      expect(
        alice.contacts.single.routeHints.any(
          (route) => route.host == bob.identity!.lanAddresses.single,
        ),
        isTrue,
      );
    },
  );

  test(
    'checking paths and sendMessage rediscover a hotspot-host LAN peer',
    () async {
      final relayClient = _FakeRelayClient(
        allowedHosts: <String>{'172.20.10.1:7667'},
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Client',
        lanAddresses: const <String>['172.20.10.2'],
        internetRelayHost: null,
      );
      addTearDown(controller.dispose);

      final staleInvite = ContactInvite(
        version: 4,
        accountId: 'acc-hotspot',
        deviceId: 'dev-hotspot',
        displayName: 'Hotspot host',
        bio: 'mobile hotspot',
        pairingNonce: 'hotspot-nonce',
        pairingEpochMs: 1760000000000,
        relayCapable: false,
        publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
        routeHints: const <PeerEndpoint>[
          PeerEndpoint(
            kind: PeerRouteKind.lan,
            host: '172.20.10.9',
            port: defaultRelayPort,
          ),
        ],
      );
      await controller.addContactFromInvite(
        alias: 'Hotspot host',
        payload: staleInvite.encodePayload(),
        codephrase: '',
      );
      await controller.acceptContactPairingForTesting(
        controller.contacts.single.deviceId,
      );

      var contact = controller.contacts.single;
      final checks = await controller.checkContactRoutes(
        contact,
        persist: false,
        exchangeRouteUpdate: false,
        fast: true,
      );

      expect(
        checks.any(
          (check) => check.available && check.route.host == '172.20.10.1',
        ),
        isTrue,
      );
      contact = controller.contacts.single;
      expect(
        contact.routeHints.any((route) => route.host == '172.20.10.1'),
        isTrue,
      );

      relayClient.storeAttempts.clear();
      await controller.sendMessage(
        contact: contact,
        body: 'hello hotspot host',
      );

      expect(relayClient.storeAttempts, contains('172.20.10.1:7667'));
      expect(
        controller.messagesFor(contact.deviceId).single.state,
        DeliveryState.local,
      );
    },
  );

  test('path rediscovery keeps same-subnet route expansion bounded', () async {
    final relayClient = _FakeRelayClient(
      allowedHosts: <String>{'192.168.3.245:7667', 'relay.example:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      lanAddresses: const <String>['192.168.3.9'],
    );
    addTearDown(controller.dispose);

    final invite = ContactInvite(
      version: 4,
      accountId: 'acc-bob',
      deviceId: 'dev-bob',
      displayName: 'Bob',
      bio: 'same subnet peer',
      pairingNonce: 'bob-nonce',
      pairingEpochMs: 1760000000000,
      relayCapable: true,
      publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
      routeHints: const <PeerEndpoint>[
        PeerEndpoint(
          kind: PeerRouteKind.lan,
          host: '192.168.3.245',
          port: defaultRelayPort,
        ),
        PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: 'relay.example',
          port: defaultRelayPort,
        ),
      ],
    );
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: invite.encodePayload(),
      codephrase: '',
    );

    final checks = await controller.checkContactRoutes(
      controller.contacts.single,
      persist: false,
      exchangeRouteUpdate: false,
      fast: true,
    );

    expect(checks.length, lessThanOrEqualTo(13));
    expect(checks.first.route.host, '192.168.3.245');
    expect(controller.contacts.single.routeHints.length, lessThanOrEqualTo(10));
  });

  test('LAN lobby sends messages to nearby peers without contacts', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      lanAddresses: const <String>['192.168.1.20'],
      internetRelayHost: null,
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
      lanAddresses: const <String>['192.168.1.30'],
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    alice.rememberPairingBeaconRouteForTesting(
      const PeerEndpoint(
        kind: PeerRouteKind.lan,
        host: '192.168.1.30',
        port: defaultRelayPort,
      ),
    );

    final accepted = await alice.sendLanLobbyMessage('hello nearby');
    // A damaged first delivery must not retire the valid copy's id.
    final queue = relayClient._queues['lan-lobby-v1']!;
    final envelope = queue.first;
    final data = jsonDecode(utf8.decode(base64Decode(envelope.payloadBase64!)))
        as Map<String, dynamic>;
    data['body'] = 'damaged';
    queue.insert(
      0,
      RelayEnvelope.fromJson({
        ...envelope.toJson(),
        'payloadBase64': base64Encode(utf8.encode(jsonEncode(data))),
      }),
    );
    await bob.pollNow();

    expect(accepted, greaterThan(0));
    expect(alice.contacts, isEmpty);
    expect(bob.contacts, isEmpty);
    expect(alice.lanLobbyMessages.single.outbound, isTrue);
    expect(bob.lanLobbyMessages.single.outbound, isFalse);
    expect(bob.lanLobbyMessages.single.body, 'hello nearby');
    expect(bob.lanLobbyMessages.single.senderDisplayName, 'Alice');
    expect(bob.lanLobbyMessages.single.untrusted, isTrue);

    await expectLater(
      alice.sendLanLobbyMessage('🚦' * 26000),
      throwsArgumentError,
    );
    expect(alice.lanLobbyMessages, hasLength(1));
    expect(queue, isEmpty);
  });

  test('a retired lobby send cannot publish into a reset profile', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    final old = alice.sendLanLobbyMessage('retired');
    await alice.resetIdentity();
    expect(await old, 0);
    expect(alice.lanLobbyMessages, isEmpty);
    expect(relay.storedEnvelopes.where((e) => e.kind == 'lan_lobby_message'), isEmpty);
  });

  test(
    'unknown exchange requires approval and remote removal archives history',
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

      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await bob.pollNow();
      expect(alice.contacts, hasLength(1));
      expect(bob.contacts, isEmpty);
      expect(bob.pendingContactRequests, hasLength(1));
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      expect(bob.contacts, hasLength(1));
      await alice.pollNow();
      expect(alice.contacts.single.canSendOutbound, isTrue);

      await alice.sendMessage(contact: alice.contacts.single, body: 'keep me');
      await bob.pollNow();
      expect(bob.messagesFor(bob.contacts.single.deviceId), hasLength(1));

      await alice.removeContact(bob.identity!.deviceId);
      await bob.pollNow();

      expect(alice.contacts, isEmpty);
      expect(bob.contacts, hasLength(1));
      expect(bob.contacts.single.remoteRemovedAt, isNotNull);
      expect(bob.contacts.single.canSendOutbound, isFalse);
      expect(bob.messagesFor(bob.contacts.single.deviceId), hasLength(1));
    },
  );

  test(
    'isolated contact timing follows the requested diagnostic run',
    () async {
      const isolated = bool.fromEnvironment('CONEST_ISOLATED_LAB');
      final nodes = <String, _FakeLocalRelayNode>{};
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, recipient, envelope) {
          final node = nodes[recipient];
          if (node == null) return false;
          node.onEnvelopeStored!(recipient, envelope);
          return true;
        },
      );
      Future<MessengerController> peer(String name, String host) async {
        final lan = _InProcessLanDirectChannel(host: host);
        final mailbox = _FakeLocalRelayNode();
        addTearDown(lan.stop);
        final side = await _createController(
          localRelayNode: mailbox,
          relayClient: relay,
          displayName: name,
          lanAddresses: [host],
          lanDirectChannel: lan,
          internetRelayHost: null,
          debugBuildId: 'test@contact',
        );
        addTearDown(side.dispose);
        await side.updateGlobalConnectivity(
          side.identity!.connectivity.copyWith(
            lanEnabled: true,
            onlineEnabled: false,
            transportPolicies: {
              for (final kind in TransportKind.values)
                kind: kind == TransportKind.lan
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
            },
          ),
        );
        nodes[side.identity!.deviceId] = mailbox;
        await side.pollNow();
        return side;
      }

      final alice = await peer('Alice', '192.168.65.10');
      final bob = await peer('Bob', '192.168.65.11');
      final old = alice.beginReceiptDiagnostics()!;
      final owner = alice.beginReceiptDiagnostics()!;
      alice.endReceiptDiagnostics(old);
      expect(alice.isolatedContactTimings(old), isNull);
      expect(bob.isolatedContactTimings(owner), isNull);
      final other = bob.beginReceiptDiagnostics()!;
      await _pairControllers(alice, bob);
      if (isolated) {
        await _waitForIroh(
          () =>
              alice.isolatedContactTimings(owner)?['active'] == 0 &&
              bob.isolatedContactTimings(other)?['active'] == 0,
          reason: 'LAN contact handlers have not settled',
        );
      }
      final received = bob.isolatedContactTimings(other);
      final answered = alice.isolatedContactTimings(owner);
      if (isolated) {
        final handlers = (received!['handlers'] as List).cast<Map>();
        expect(
          handlers.any(
            (row) =>
                row['operation'] == 'incomingRequest' &&
                row['stagesUs'] is Map &&
                row['stagesUs'].containsKey('persistence'),
          ),
          isTrue,
        );
        final updates = (answered!['handlers'] as List).cast<Map>();
        expect(
          updates.any(
            (row) =>
                row['operation'] == 'incomingUpdate' &&
                row['stagesUs'] is Map &&
                row['stagesUs'].containsKey('verifyInvite') &&
                row['stagesUs'].containsKey('decrypt'),
          ),
          isTrue,
        );
        expect(answered['deliveryAttempts'], isNotEmpty);
        for (final name in [
          'Alice',
          'Bob',
          alice.identity!.deviceId,
          bob.identity!.deviceId,
        ]) {
          expect(jsonEncode([received, answered]), isNot(contains(name)));
        }
      } else {
        expect(received, isNull);
        expect(answered, isNull);
      }
      alice.endReceiptDiagnostics(owner);
      bob.endReceiptDiagnostics(other);
      expect(alice.isolatedContactTimings(owner), isNull);
      expect(bob.isolatedContactTimings(other), isNull);
    },
  );

  for (final outcome in ['save', 'failure', 'local edit']) {
    test(
      'overlapping verified contact copies await the same $outcome',
      () async {
        final relay = _FakeRelayClient();
        final vault = _ContactWriteBarrier();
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

        final me = bob.identity!;
        final sender = CryptoService(identityProvider: () => me);
        final target = bob.contacts.single;
        final payload = (await bob.buildInvite()).encodePayload();
        final at = DateTime.now().toUtc().add(const Duration(seconds: 10));
        Future<RelayEnvelope> copy(bool bare) => sender.encryptPayloadEnvelope(
          kind: 'contact_exchange',
          messageId: bare ? 'bare-copy' : 'structured-update',
          conversationId: 'contact-exchange-${target.deviceId}',
          senderAccountId: me.accountId,
          senderDeviceId: me.deviceId,
          recipientDeviceId: target.deviceId,
          contact: target,
          plaintext: bare
              ? payload
              : jsonEncode({
                  'exchangeVersion': 2,
                  'invitePayload': payload,
                  'carrierAddresses': {'nostr': 'direct'},
                  'groupCarrierAddresses': {'nostr': 'shared'},
                }),
          createdAt: at,
        );
        final update = await copy(false);
        final bare = await copy(true);
        Future<int> receive(RelayEnvelope envelope) =>
            alice.processEnvelopesForTesting([
              envelope,
            ], failOnProcessingError: true);
        final before = vault.saveCount;
        final release = vault.barrier = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        final first = receive(update);
        await vault.started.future.timeout(const Duration(seconds: 5));
        final checking = Completer<void>();
        alice.beforeContactProfileSaveForTesting = checking.complete;
        var finished = false;
        final duplicate = receive(bare).whenComplete(() => finished = true);
        final saved = Future.wait([
          for (final delivery in [first, duplicate])
            expectLater(
              delivery,
              outcome == 'failure' ? throwsStateError : completion(1),
            ),
        ]);
        await checking.future.timeout(const Duration(seconds: 5));
        alice.beforeContactProfileSaveForTesting = null;
        await Future<void>.delayed(Duration.zero);
        expect(finished, isFalse);
        expect(vault.attempts, 1);
        expect(
          (await vault.load()).contacts.single.carrierAddress(
            TransportKind.nostr,
          ),
          isNull,
        );
        Future<void>? edited;
        if (outcome == 'local edit') {
          edited = alice.updateContactProfile(
            deviceId: me.deviceId,
            alias: 'Local edit',
            bio: 'Keep',
          );
          await vault.editStarted.future.timeout(const Duration(seconds: 5));
          expect(vault.attempts, 2);
        }
        vault.failSaves = outcome == 'failure';
        release.complete();
        await saved;
        if (vault.failSaves) {
          expect(vault.saveCount, before);
          vault.failSaves = false;
          vault.barrier = null;
          await receive(bare);
          expect(vault.saveCount, before + 1);
          await receive(update);
        }
        await edited;
        expect(vault.saveCount - before, edited == null ? 1 : 2);
        final durable = VaultSnapshot.fromJson(
          (await vault.load()).toJson(),
        ).contacts.single;
        expect(durable.alias, edited == null ? 'Bob' : 'Local edit');
        expect(durable.carrierAddress(TransportKind.nostr), 'direct');
        expect(durable.groupCarrierAddresses?[TransportKind.nostr], 'shared');
        expect(durable.groupCarrierAddressesAt, at);
      },
    );
  }

  test(
    'repeated authenticated contact updates save changes once and retry failed writes',
    () async {
      final relay = _FakeRelayClient();
      final vault = _DelayedVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      final bob = await _createController(relayClient: relay, displayName: 'Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final me = bob.identity!;
      final target = bob.contacts.single;
      final sender = CryptoService(identityProvider: () => me);
      final invite = await bob.buildInvite();
      Future<ContactInvite> withRoutes(List<int> ports) async {
        final next = ContactInvite.fromJson({
          ...invite.toJson(),
          'routeHints': [
            for (final port in ports)
              PeerEndpoint(
                kind: PeerRouteKind.relay,
                host: 'relay.example',
                port: port,
              ).toJson(),
          ],
        });
        return next.copyWithSignature(await sender.signContactInvite(next));
      }

      final at = DateTime.now().toUtc().add(const Duration(seconds: 10));
      var seq = 0;
      Future<RelayEnvelope> exchange(
        ContactInvite update, {
        int seconds = 0,
        bool bare = false,
        bool withdraw = false,
      }) => sender.encryptPayloadEnvelope(
        kind: 'contact_exchange',
        messageId: 'profile-${++seq}',
        conversationId: 'contact-exchange-${target.deviceId}',
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: target.deviceId,
        contact: target,
        plaintext: bare
            ? update.encodePayload()
            : jsonEncode({
                'exchangeVersion': 2,
                'invitePayload': update.encodePayload(),
                'carrierAddresses': {if (!withdraw) 'nostr': 'direct'},
                'groupCarrierAddresses': {if (!withdraw) 'nostr': 'shared'},
              }),
        createdAt: at.add(Duration(seconds: seconds)),
      );

      final first = await withRoutes([443, 444]);
      final next = await withRoutes([444, 443]);
      await alice.updateContactProfile(
        deviceId: me.deviceId,
        alias: 'Local alias',
        bio: 'Local note',
      );
      final before = vault.saveCount;
      await alice.processEnvelopesForTesting([await exchange(first)]);
      final contact = alice.contacts.single;
      expect(contact.alias, 'Local alias');
      expect(contact.bio, 'Local note');
      expect(contact.routeHints.first.port, 443);
      expect(contact.carrierAddress(TransportKind.nostr), 'direct');
      expect(contact.groupCarrierAddresses?[TransportKind.nostr], 'shared');
      expect(vault.saveCount - before, 1);
      final saved = vault.saveCount;
      await alice.processEnvelopesForTesting([
        await exchange(first, bare: true),
        await exchange(first),
        await exchange(first, bare: true),
        await exchange(next.copyWithSignature(first.signatureBase64!)),
      ]);
      expect(vault.saveCount, saved);
      expect(alice.contacts.single, same(contact));

      // A newer identical address still advances its freshness watermark.
      await alice.processEnvelopesForTesting([
        await exchange(first, seconds: 2),
        await exchange(first, seconds: 1, withdraw: true),
      ]);
      expect(vault.saveCount, saved + 1);
      final fresh = (await vault.load()).contacts.single;
      expect(fresh.groupCarrierAddressesAt, at.add(const Duration(seconds: 2)));
      expect(fresh.groupCarrierAddresses?[TransportKind.nostr], 'shared');
      expect(fresh.carrierAddress(TransportKind.nostr), 'direct');

      // A reordered list changes route priority even with the same keys.
      final change = await exchange(next, bare: true);
      vault.failSaves = true;
      await expectLater(
        alice.processEnvelopesForTesting([change], failOnProcessingError: true),
        throwsStateError,
      );
      vault.failSaves = false;
      expect((await vault.load()).contacts.single.routeHints.first.port, 443);
      await alice.processEnvelopesForTesting([change]);
      expect((await vault.load()).contacts.single.routeHints.first.port, 444);
      expect(alice.contacts.single.alias, 'Local alias');

      // An older write completing must not certify a later, unsaved contact
      // list. A retry preserves the local edit made while saving the route.
      final gate = vault.releaseWrite = Completer<void>();
      final started = vault.writeStarted = Completer<void>();
      final saving = alice.processEnvelopesForTesting([
        await exchange(first, bare: true),
      ]);
      try {
        await started.future.timeout(const Duration(seconds: 5));
        vault.failSaves = true;
        await expectLater(
          alice.updateContactProfile(
            deviceId: me.deviceId,
            alias: 'Edited locally',
            bio: 'Concurrent note',
          ),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        vault.failSaves = false;
        gate.complete();
      }
      await saving;
      expect((await vault.load()).contacts.single.alias, 'Local alias');
      await alice.processEnvelopesForTesting([await exchange(first, bare: true)]);
      final durable = (await vault.load()).contacts.single;
      expect(durable.alias, 'Edited locally');
      expect(durable.bio, 'Concurrent note');
      expect(durable.routeHints.first.port, 443);
    },
  );

  test(
    'contact profile bio can be stored and route checks are sorted',
    () async {
      final relayClient = _FakeRelayClient(
        allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
        failingHosts: <String>{'192.168.1.25:7667'},
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);

      await controller.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final contact = controller.contacts.single;
      expect(contact.bio, 'test peer');

      await controller.updateContactProfile(
        deviceId: contact.deviceId,
        alias: 'Bobby',
        bio: 'local profile note',
      );
      expect(controller.contacts.single.alias, 'Bobby');
      expect(controller.contacts.single.bio, 'local profile note');

      final checks = await controller.checkContactRoutes(
        controller.contacts.single,
      );
      expect(checks.first.route.kind, PeerRouteKind.relay);
      expect(checks.first.available, isTrue);
      expect(checks.last.route.kind, PeerRouteKind.lan);
      expect(checks.last.available, isFalse);
    },
  );

  test(
    'contact request stays queued when the pairing exchange cannot be sent',
    () async {
      final relayClient = _FakeRelayClient(
        allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
        failingHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);

      final result = await controller.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );

      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
      await _waitForIroh(
        () =>
            controller.contacts.single.pairingState ==
            ContactPairingState.queued,
        reason: 'an unsent request stays queued for automatic retry',
      );
      expect(controller.contacts.single.canSendOutbound, isFalse);
    },
  );

  test('sendMessage prefers LAN routes before relay routes', () async {
    final relayClient = _FakeRelayClient(
      allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final invite = _bobInvite();
    final payload = invite.encodePayload();
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: payload,
      codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
    );
    await controller.acceptContactPairingForTesting(
      controller.contacts.single.deviceId,
    );

    final contact = controller.contacts.single;
    relayClient.storeAttempts.clear();
    await controller.sendMessage(contact: contact, body: 'hello over LAN');

    expect(relayClient.storeAttempts, <String>['192.168.1.25:7667']);
    expect(
      controller.messagesFor(contact.deviceId).single.state,
      DeliveryState.local,
    );
    expect(
      controller.messagesFor(contact.deviceId).single.route,
      MessageRoute.lanDirect,
    );
  });

  test('sendMessage skips unavailable LAN and uses relay', () async {
    final relayClient = _FakeRelayClient(
      allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
      failingHosts: <String>{'192.168.1.25:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final invite = _bobInvite();
    final payload = invite.encodePayload();
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: payload,
      codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
    );
    await controller.acceptContactPairingForTesting(
      controller.contacts.single.deviceId,
    );

    final contact = controller.contacts.single;
    relayClient.storeAttempts.clear();
    await controller.sendMessage(contact: contact, body: 'hello via relay');

    expect(relayClient.storeAttempts, <String>['relay.example:7667']);
    expect(
      controller.messagesFor(contact.deviceId).single.state,
      DeliveryState.relayed,
    );
    expect(
      controller.messagesFor(contact.deviceId).single.route,
      MessageRoute.conestRelay,
    );
  });

  test(
    'sendMessage keeps using relay while a failed LAN route is still backed off',
    () async {
      final relayClient = _FakeRelayClient(
        allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
        storeFailingHosts: <String>{'192.168.1.25:7667'},
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);

      final invite = _bobInvite();
      final payload = invite.encodePayload();
      await controller.addContactFromInvite(
        alias: 'Bob',
        payload: payload,
        codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
      );
      await controller.acceptContactPairingForTesting(
        controller.contacts.single.deviceId,
      );

      final contact = controller.contacts.single;
      relayClient.storeAttempts.clear();
      await controller.sendMessage(contact: contact, body: 'direct then relay');

      expect(relayClient.storeAttempts, <String>['relay.example:7667']);
      expect(
        controller.messagesFor(contact.deviceId).single.state,
        DeliveryState.relayed,
      );
    },
  );

  test(
    'sendMessage can use a faster configured alias for the same relay',
    () async {
      final relayClient = _FakeRelayClient(
        storeFailingHosts: <String>{'public.example:21639'},
        relayInstanceIds: const <String, String>{
          'public.example:21639': 'relay-shared',
          '192.168.3.9:7667': 'relay-shared',
        },
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        internetRelayHost: null,
      );
      addTearDown(controller.dispose);
      await controller.addRelay(host: '192.168.3.9', port: defaultRelayPort);

      final invite = ContactInvite(
        version: 4,
        accountId: 'acc-bob',
        deviceId: 'dev-bob',
        displayName: 'Bob',
        bio: '',
        pairingNonce: 'bob-nonce',
        pairingEpochMs: 1760000000000,
        relayCapable: true,
        publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
        routeHints: const <PeerEndpoint>[
          PeerEndpoint(
            kind: PeerRouteKind.relay,
            host: 'public.example',
            port: 21639,
            protocol: PeerRouteProtocol.udp,
          ),
        ],
      );
      await controller.addContactFromInvite(
        alias: 'Bob',
        payload: invite.encodePayload(),
        codephrase: '',
      );
      await controller.acceptContactPairingForTesting(
        controller.contacts.single.deviceId,
      );

      final contact = controller.contacts.single;
      relayClient.inspectHealthAttempts.clear();
      relayClient.storeAttempts.clear();
      await controller.sendMessage(contact: contact, body: 'same relay alias');
      final aliasProbes = relayClient.inspectHealthAttempts.where(
        (key) => key.endsWith('://192.168.3.9:7667'),
      );
      expect(aliasProbes.toSet(), hasLength(aliasProbes.length));

      expect(
        relayClient.storeAttempts,
        contains('192.168.3.9:7667'),
        reason:
            'status=${controller.statusMessage}; '
            'debug=${controller.recentDebugLog.join(" || ")}; '
            'snapshot=${controller.buildDebugSnapshotText()}',
      );
      expect(
        controller.messagesFor(contact.deviceId).single.state,
        DeliveryState.relayed,
      );
    },
  );

  test('sendMessage stays pending when every route is unavailable', () async {
    final relayClient = _FakeRelayClient(
      allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
      failingHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final invite = _bobInvite();
    final payload = invite.encodePayload();
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: payload,
      codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
    );

    final contact = controller.contacts.single;
    relayClient.storeAttempts.clear();
    await controller.sendMessage(contact: contact, body: 'queue this');

    expect(relayClient.storeAttempts, isEmpty);
    expect(
      controller.messagesFor(contact.deviceId).single.state,
      DeliveryState.pending,
    );
  });

  test(
    'failed route backoff expires and delivery retries the LAN path',
    () async {
      var now = DateTime.utc(2026, 7, 13, 9);
      final relayClient = _FakeRelayClient(
        allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
        storeFailingHosts: <String>{'192.168.1.25:7667'},
      );
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      final invite = _bobInvite();
      final payload = invite.encodePayload();
      await controller.addContactFromInvite(
        alias: 'Bob',
        payload: payload,
        codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
      );
      await controller.acceptContactPairingForTesting(
        controller.contacts.single.deviceId,
      );

      final contact = controller.contacts.single;
      relayClient.storeAttempts.clear();
      await controller.sendMessage(contact: contact, body: 'after-backoff');
      expect(relayClient.storeAttempts, <String>['relay.example:7667']);

      now = now.add(const Duration(seconds: 6));
      relayClient.storeAttempts.clear();
      await controller.sendMessage(contact: contact, body: 'lan-again');

      expect(relayClient.storeAttempts.first, '192.168.1.25:7667');
    },
  );

  test('contact removal while preparing a preview retires the send', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(relayClient: relay, displayName: 'A');
    final bob = await _createController(relayClient: relay, displayName: 'B');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);

    final contact = alice.contacts.single;
    final url = Uri.parse('https://example.test/hello');
    final posting = alice.sendMessage(
      contact: contact,
      body: url.toString(),
      linkPreview: LinkPreview(url: url, fetchedAt: DateTime.utc(2026)),
    );
    final rejected = expectLater(posting, throwsStateError);
    await alice.removeContact(contact.deviceId, notifyPeer: false);
    await rejected;
    expect(alice.messagesFor(contact.deviceId), isEmpty);
    expect(alice.pendingOutboundCount, 0);
  });

  test('pending messages can be canceled before retry', () async {
    final relayClient = _FakeRelayClient(
      allowedHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
      failingHosts: <String>{'192.168.1.25:7667', 'relay.example:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    final invite = _bobInvite();
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: invite.encodePayload(),
      codephrase: '',
    );
    final contact = controller.contacts.single;
    await controller.sendMessage(contact: contact, body: 'cancel this');
    final pending = controller.messagesFor(contact.deviceId).single;

    await expectLater(
      controller.cancelPendingMessage(
        contact: contact.copyWith(publicKeyBase64: 'another key'),
        messageId: pending.id,
      ),
      throwsArgumentError,
    );
    expect(controller.messagesFor(contact.deviceId).single.id, pending.id);

    await controller.cancelPendingMessage(
      contact: contact,
      messageId: pending.id,
    );

    expect(controller.messagesFor(contact.deviceId), isEmpty);
    expect(controller.pendingOutboundCount, 0);
  });

  test('message edits update the remote copy', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
    );

    await _pairControllers(alice, bob);
    final bobContactForAlice = bob.contacts.single;
    final aliceContactForBob = alice.contacts.single;

    await alice.sendMessage(contact: aliceContactForBob, body: 'original');
    await bob.pollNow();
    final sent = alice.messagesFor(aliceContactForBob.deviceId).single;

    await alice.editMessage(
      contact: aliceContactForBob,
      messageId: sent.id,
      body: 'edited',
    );
    await bob.pollNow();

    final received = bob.messagesFor(bobContactForAlice.deviceId).single;
    expect(received.body, 'edited');
    expect(received.isEdited, isTrue);
  });

  test('an early deletion in another chat cannot veto a saved edit', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final saved = alice.savedMessagesContact!;
    await alice.sendMessage(
      contact: saved,
      body: 'note',
      outgoingMessageId: 'shared-id',
    );
    final crypto = CryptoService(identityProvider: () => bob.identity!);
    final control = await crypto.encryptPayloadEnvelope(
      kind: 'message_delete',
      messageId: 'early-delete',
      conversationId: crypto.conversationIdFor(saved.deviceId),
      senderDeviceId: bob.identity!.deviceId,
      senderAccountId: bob.identity!.accountId,
      recipientDeviceId: saved.deviceId,
      contact: bob.contacts.single,
      plaintext: jsonEncode({'targetMessageId': 'shared-id'}),
    );
    expect(await alice.processEnvelopesForTesting([control]), 1);
    await alice.editMessage(
      contact: saved,
      messageId: 'shared-id',
      body: 'updated',
    );
    expect(alice.messagesFor(saved.deviceId).single.body, 'updated');
  });

  for (final action in ['retain', 'delete', 'cancel']) {
    test('held retry with another peer deletion and local $action', () async {
      final localDelete = action != 'retain';
      final relay = _FakeRelayClient();
      var now = DateTime.now().toUtc();
      Future<MessengerController> make(String name) async {
        final c = await _createController(
          relayClient: relay,
          displayName: name,
          nowProvider: () => now,
        );
        addTearDown(c.dispose);
        return c;
      }
      final alice = await make('Alice');
      final bob = await make('Bob');
      final carol = await make('Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final destination = alice.contactByDeviceId(carol.identity!.deviceId)!;
      relay.shouldFailStore = (_, _, _, _, e) => e.kind == 'direct_message';
      await alice.sendMessage(contact: destination, body: 'still owed', outgoingMessageId: 'live-id');
      final original = alice.messagesFor(destination.deviceId).single;
      expect(original.state, DeliveryState.pending);
      final crypto = CryptoService(identityProvider: () => bob.identity!);
      final control = await crypto.encryptPayloadEnvelope(
        kind: 'message_delete', messageId: 'bob-delete',
        conversationId: crypto.conversationIdFor(alice.identity!.deviceId),
        senderDeviceId: bob.identity!.deviceId, senderAccountId: bob.identity!.accountId,
        recipientDeviceId: alice.identity!.deviceId, contact: bob.contacts.single,
        plaintext: jsonEncode({'targetMessageId': 'live-id'}),
      );
      relay.shouldFailStore = null;
      relay.storedEnvelopes.clear();
      final entered = Completer<void>();
      final release = Completer<void>();
      relay.storeGateFor = (envelope) {
        if (envelope.kind != 'direct_message') return null;
        if (!entered.isCompleted) entered.complete();
        return release.future;
      };
      // The first offline send put every candidate route in backoff.
      now = now.add(const Duration(seconds: 16));
      final retry = alice.retryUnacknowledgedMessagesNow();
      await entered.future.timeout(const Duration(seconds: 5));
      try {
        expect(await alice.processEnvelopesForTesting([control]), 1);
        expect(identical(alice.messagesFor(destination.deviceId).single, original), isTrue);
        if (localDelete) {
          if (action == 'cancel') {
            await alice.cancelPendingMessage(contact: destination, messageId: original.id);
          } else {
            await alice.deleteMessage(contact: destination, messageId: original.id);
          }
          expect(alice.messagesFor(destination.deviceId), isEmpty);
        }
      } finally {
        release.complete();
      }
      await retry;
      final sent = relay.storedEnvelopes.where((e) => e.recipientDeviceId == destination.deviceId);
      expect(sent.where((e) => e.kind == 'direct_message'), hasLength(1));
      expect(sent.where((e) => e.kind == 'message_delete'), hasLength(localDelete ? 1 : 0));
      if (!localDelete) {
        expect(alice.messagesFor(destination.deviceId).single.state, DeliveryState.pending);
      }
      await carol.pollNow();
      expect(carol.messagesFor(alice.identity!.deviceId).map((m) => m.body),
          localDelete ? isEmpty : ['still owed']);
      if (!localDelete) {
        // Only the old route completion was ambiguous. Carol's own
        // authenticated receipt still retires this pending send.
        await alice.pollNow();
        expect(
          alice.messagesFor(destination.deviceId).single.state,
          DeliveryState.delivered,
        );
      }
    });
  }

  test('a restored impossible edit date cannot block a new edit', () async {
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
    );
    final saved = owner.savedMessagesContact!;
    await owner.sendMessage(
      contact: saved,
      body: 'note',
      outgoingMessageId: 'note-id',
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final original = vault._snapshot.conversations.single;
    final limit = DateTime.fromMillisecondsSinceEpoch(
      8640000000000000,
      isUtc: true,
    );
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        original.copyWith(
          messages: [
            original.messages.single.copyWith(
              editedAt: limit,
              editClock: '${limit.millisecondsSinceEpoch}|${saved.deviceId}',
            ),
          ],
        ),
      ],
    );
    final now = DateTime.now().toUtc();
    final restored = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      createIdentity: false,
      vaultStore: vault,
      nowProvider: () => now,
    );
    addTearDown(restored.dispose);
    await restored.editMessage(
      contact: saved,
      messageId: 'note-id',
      body: 'new note',
    );
    final updated = restored.messagesFor(saved.deviceId).single;
    expect(updated.body, 'new note');
    expect(
      updated.editedAt?.millisecondsSinceEpoch,
      now.millisecondsSinceEpoch,
    );
  });

  test(
    'restored legacy edit times survive bad clocks and group ID collisions',
    () async {
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final now = DateTime.now().toUtc();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        nowProvider: () => now,
      );
      final saved = owner.savedMessagesContact!;
      await owner.sendMessage(
        contact: saved,
        body: 'note',
        outgoingMessageId: 'note-id',
      );
      await owner.flushPendingChanges();
      owner.dispose();
      final chat = vault._snapshot.conversations.single;
      final legacyAt = now.add(const Duration(seconds: 1));
      final legacy = chat.messages.single.copyWith(editedAt: legacyAt);
      vault._snapshot = vault._snapshot.copyWith(
        conversations: [
          ConversationRecord(
            id: saved.deviceId,
            kind: ConversationKind.group,
            peerDeviceId: saved.deviceId,
            messages: [legacy],
          ),
          chat.copyWith(
            messages: [
              legacy.copyWith(editClock: '${now.millisecondsSinceEpoch}|other'),
            ],
          ),
        ],
      );
      final restored = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => now,
      );
      addTearDown(restored.dispose);
      await restored.editMessage(
        contact: saved,
        messageId: 'note-id',
        body: 'new note',
      );
      final updated = restored.messagesFor(saved.deviceId).single;
      expect(updated.body, 'new note');
      expect(
        updated.editedAt?.millisecondsSinceEpoch,
        legacyAt.millisecondsSinceEpoch + 1,
      );
      expect(restored.messagesForGroup(saved.deviceId).single.body, 'note');
    },
  );

  test(
    'a three-hour clock correction preserves only a matching local edit',
    () async {
      final relay = _FakeRelayClient();
      final now = DateTime.now().toUtc();
      final vault = _MemoryVaultStore();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        nowProvider: () => now,
      );
      final saved = owner.savedMessagesContact!;
      const ids = ['local', 'legacy', 'wrong-device', 'wrong-time'];
      for (final id in ids) {
        await owner.sendMessage(
          contact: saved,
          body: 'note',
          outgoingMessageId: id,
        );
        await owner.editMessage(
          contact: saved,
          messageId: id,
          body: 'before restart',
        );
      }
      await owner.flushPendingChanges();
      owner.dispose();
      final raw =
          jsonDecode(jsonEncode(vault._snapshot.toJson()))
              as Map<String, dynamic>;
      final messages = raw['conversations'].single['messages'] as List;
      for (final m in messages) {
        switch (m['id']) {
          case 'legacy':
            m.remove('editClock');
          case 'wrong-device':
            m['editClock'] = '${now.millisecondsSinceEpoch}|other';
          case 'wrong-time':
            m['editClock'] =
                '${now.millisecondsSinceEpoch + 1}|${saved.deviceId}';
        }
      }
      vault._snapshot = VaultSnapshot.fromJson(raw);
      final corrected = now.subtract(const Duration(hours: 3));
      final restored = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        createIdentity: false,
        nowProvider: () => corrected,
      );
      addTearDown(restored.dispose);
      for (final id in ids) {
        await restored.editMessage(
          contact: restored.savedMessagesContact!,
          messageId: id,
          body: 'after restart',
        );
        final edited = restored
            .messagesFor(saved.deviceId)
            .singleWhere((m) => m.id == id);
        final expected = id == 'local'
            ? now.millisecondsSinceEpoch + 1
            : corrected.millisecondsSinceEpoch;
        expect(edited.editedAt?.millisecondsSinceEpoch, expected, reason: id);
        expect(edited.editClock, '$expected|${saved.deviceId}');
      }
    },
  );

  test(
    'successive local edits advance even when the clock stands still',
    () async {
      final relay = _FakeRelayClient();
      final now = DateTime.now().toUtc();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => now,
        vaultStore: vault,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      var aliceStopped = false;
      addTearDown(() {
        if (!aliceStopped) alice.dispose();
      });
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final contact = alice.contacts.single;
      await alice.sendMessage(contact: contact, body: 'original');
      final id = alice.messagesFor(contact.deviceId).single.id;
      await alice.editMessage(contact: contact, messageId: id, body: 'one');
      final first = alice.messagesFor(contact.deviceId).single;
      await alice.editMessage(contact: contact, messageId: id, body: 'two');
      final second = alice.messagesFor(contact.deviceId).single;
      expect(second.editedAt!.isAfter(first.editedAt!), isTrue);
      expect(second.editClock, isNot(first.editClock));
      await alice.flushPendingChanges();
      alice.dispose();
      aliceStopped = true;
      await alice.flushPendingChanges();
      vault._snapshot = VaultSnapshot.fromJson(
        jsonDecode(jsonEncode(vault._snapshot.toJson()))
            as Map<String, dynamic>,
      );
      final restored = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => now,
        vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(restored.dispose);
      expect(
        restored.messagesFor(contact.deviceId).single.editClock,
        second.editClock,
      );
      await restored.editMessage(
        contact: restored.contactByDeviceId(contact.deviceId)!,
        messageId: id,
        body: 'three',
      );
      expect(
        restored
            .messagesFor(contact.deviceId)
            .single
            .editedAt!
            .isAfter(second.editedAt!),
        isTrue,
      );
    },
  );

  test('direct reactions update both copies and can be toggled off', () async {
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
    final bobContactForAlice = bob.contacts.single;
    final aliceContactForBob = alice.contacts.single;
    await alice.sendMessage(contact: aliceContactForBob, body: 'react here');
    await bob.pollNow();
    final received = bob.messagesFor(bobContactForAlice.deviceId).single;

    await bob.toggleMessageReaction(
      contact: bobContactForAlice,
      messageId: received.id,
      emoji: '👍',
    );
    await alice.pollNow();
    final reacted = alice.messagesFor(aliceContactForBob.deviceId).single;
    expect(reacted.reactions['👍'], contains(bob.identity!.deviceId));

    await bob.toggleMessageReaction(
      contact: bobContactForAlice,
      messageId: received.id,
      emoji: '👍',
    );
    await alice.pollNow();
    expect(
      alice.messagesFor(aliceContactForBob.deviceId).single.reactions,
      isEmpty,
    );
  });

  test('message delete removes local and remote sent copies', () async {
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
    final bobContactForAlice = bob.contacts.single;
    final aliceContactForBob = alice.contacts.single;

    await alice.sendMessage(contact: aliceContactForBob, body: 'remove me');
    await bob.pollNow();
    final sent = alice.messagesFor(aliceContactForBob.deviceId).single;
    expect(bob.messagesFor(bobContactForAlice.deviceId), hasLength(1));

    await alice.deleteMessage(contact: aliceContactForBob, messageId: sent.id);
    await bob.pollNow();

    expect(alice.messagesFor(aliceContactForBob.deviceId), isEmpty);
    expect(bob.messagesFor(bobContactForAlice.deviceId), isEmpty);
  });

  test(
    'unacknowledged messages retry and duplicate receives replay the ack',
    () async {
      var blackholedAckCount = 0;
      final relayClient = _FakeRelayClient(
        shouldBlackholeStore:
            (host, port, protocol, recipientDeviceId, envelope) {
              final routeKey =
                  '$host:$port:${protocol.name}:$recipientDeviceId';
              if (routeKey.isEmpty) {
                return false;
              }
              if (envelope.kind == 'ack' && blackholedAckCount == 0) {
                blackholedAckCount++;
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

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'hello');
      await bob.pollNow();

      expect(bob.messagesFor(bobContactForAlice.deviceId), hasLength(1));
      expect(
        alice.messagesFor(aliceContactForBob.deviceId).single.state,
        DeliveryState.local,
      );

      await alice.retryUnacknowledgedMessagesNow();
      await bob.pollNow();
      await alice.pollNow();

      expect(
        alice.messagesFor(aliceContactForBob.deviceId).single.state,
        DeliveryState.delivered,
      );
      expect(blackholedAckCount, 1);
    },
  );

  test(
    'receiving an inbound message without a returned ack only marks seen recently',
    () async {
      var blackholedAckCount = 0;
      final relayClient = _FakeRelayClient(
        shouldBlackholeStore:
            (host, port, protocol, recipientDeviceId, envelope) {
              if (envelope.kind == 'ack' && blackholedAckCount == 0) {
                blackholedAckCount++;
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
      final bobContactForAlice = bob.contacts.single;

      await alice.sendMessage(contact: alice.contacts.single, body: 'hello');
      await bob.pollNow();

      expect(
        bob.reachabilityStateFor(bobContactForAlice.deviceId),
        ContactReachabilityState.seenRecently,
      );
      expect(
        bob
            .reachabilityRecordFor(bobContactForAlice.deviceId)
            ?.lastTwoWaySuccessAt,
        isNull,
      );
      expect(
        bob.reachabilityRecordFor(bobContactForAlice.deviceId)?.lastAnySignalAt,
        isNotNull,
      );
      expect(blackholedAckCount, 1);
    },
  );

  test('a late or mismatched echo cannot consume a heartbeat', () async {
    var now = DateTime.utc(2026, 7, 13, 12);
    String? capture;
    final held = <RelayEnvelope>[];
    final relay = _FakeRelayClient(
      shouldBlackholeStore: (_, _, _, _, packet) {
        if (packet.senderDeviceId != capture || packet.kind != 'route_update') {
          return false;
        }
        held.add(packet);
        return true;
      },
    );
    Future<MessengerController> member(String name) async {
      final member = await _createController(
        relayClient: relay,
        displayName: name,
        nowProvider: () => now,
      );
      addTearDown(member.dispose);
      return member;
    }

    final alice = await member('Alice');
    final bob = await member('Bob');
    await _pairControllers(alice, bob);
    final id = bob.identity!.deviceId;
    final target = bob.contacts.single;
    final peer = CryptoService(identityProvider: () => bob.identity!);
    final invite = (await bob.buildInvite()).encodePayload();
    DateTime? lastReply() =>
        alice.reachabilityRecordFor(id)?.lastHeartbeatReplyAt;
    final before = lastReply();
    now = now.add(const Duration(hours: 1));
    capture = alice.identity!.deviceId;
    await alice.runHeartbeatPassNow();
    capture = null;
    final requests = <Map<String, dynamic>>[];
    for (final envelope in held) {
      final body =
          jsonDecode(
                await peer.decryptMessage(contact: target, envelope: envelope),
              )
              as Map<String, dynamic>;
      if (body['reason'] == 'heartbeat' && body['requestReply'] == true) {
        requests.add(body);
      }
    }
    final probe = requests.last;
    var serial = 0;
    Future<void> reply(String reason, Object? sentAt) async {
      final answer = await peer.encryptPayloadEnvelope(
        kind: 'route_update',
        messageId: 'test-route-${serial++}',
        conversationId: 'route-update-${target.deviceId}',
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: id,
        recipientDeviceId: target.deviceId,
        contact: target,
        plaintext: jsonEncode({
          'invitePayload': invite,
          'reason': reason,
          'probeId': probe['probeId'],
          'sentAt': sentAt,
        }),
        createdAt: now,
      );
      await alice.processEnvelopesForTesting([
        answer,
      ], failOnProcessingError: true);
    }

    await reply('chat_resume', probe['sentAt']);
    await reply(
      'heartbeat',
      now.subtract(const Duration(minutes: 1)).toIso8601String(),
    );
    await reply('heartbeat', 'bad-date');
    expect(lastReply(), before);
    await reply('heartbeat', probe['sentAt']);
    expect(lastReply(), now);
    now = now.add(const Duration(seconds: 1));
    await reply('heartbeat', probe['sentAt']);
    expect(lastReply(), now.subtract(const Duration(seconds: 1)));
    await alice.removeContact(id, notifyPeer: false);
    await reply('heartbeat', probe['sentAt']);
    expect(alice.contacts, isEmpty);
  });

  test('heartbeat round-trip marks a contact online', () async {
    var now = DateTime.utc(2026, 7, 13, 12);
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      nowProvider: () => now,
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
      nowProvider: () => now,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    await _pairControllers(alice, bob);
    final aliceContactForBob = alice.contacts.single;

    await alice.runHeartbeatPassNow();
    await bob.pollNow();
    await alice.pollNow();

    expect(
      alice.reachabilityStateFor(aliceContactForBob.deviceId),
      ContactReachabilityState.online,
    );
    final record = alice.reachabilityRecordFor(aliceContactForBob.deviceId);
    expect(record?.lastHeartbeatAttemptAt, isNotNull);
    expect(record?.lastHeartbeatReplyAt, isNotNull);
  });

  test('outbound ack marks a contact online', () async {
    var now = DateTime.utc(2026, 7, 13, 13);
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      nowProvider: () => now,
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
      nowProvider: () => now,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);

    await _pairControllers(alice, bob);
    final aliceContactForBob = alice.contacts.single;

    await alice.sendMessage(contact: aliceContactForBob, body: 'ping');
    await bob.pollNow();
    await alice.pollNow();

    expect(
      alice.reachabilityStateFor(aliceContactForBob.deviceId),
      ContactReachabilityState.online,
    );
  });

  test(
    'reachability decays from online to seen recently to known to unknown',
    () async {
      var now = DateTime.utc(2026, 7, 13, 14);
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'fresh');
      await bob.pollNow();
      await alice.pollNow();

      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.online,
      );

      now = now.add(const Duration(minutes: 3));
      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.seenRecently,
      );

      now = now.add(const Duration(minutes: 8));
      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.known,
      );

      now = now.add(const Duration(hours: 24, minutes: 1));
      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.unknown,
      );
    },
  );

  test(
    'checking paths alone does not upgrade an unknown contact to seen recently',
    () async {
      var now = DateTime.utc(2026, 7, 13, 15);
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'hello');
      await bob.pollNow();
      await alice.pollNow();
      now = now.add(const Duration(hours: 24, minutes: 1));

      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.unknown,
      );

      await alice.checkContactRoutes(
        aliceContactForBob,
        persist: false,
        exchangeRouteUpdate: false,
        fast: true,
      );

      // A successful route probe must NOT promote the chip to "seen recently"
      // without a corresponding real-exchange signal.
      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.unknown,
      );
    },
  );

  test(
    'heartbeat failure does not falsely mark a known contact online',
    () async {
      var now = DateTime.utc(2026, 7, 13, 16);
      final failingRoutes = <String>{};
      final relayClient = _FakeRelayClient(
        failingHosts: failingRoutes,
        storeFailingHosts: failingRoutes,
      );
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'known');
      await bob.pollNow();
      await alice.pollNow();
      now = now.add(const Duration(hours: 1));

      failingRoutes.addAll(<String>{'192.168.1.25:7667', 'relay.example:7667'});
      await alice.runHeartbeatPassNow();

      // The test name says "does not falsely mark online" — the load-bearing
      // assertion is that the state did not get promoted to "online". Since
      // the last real exchange was an hour ago (outside the 10 min seen-recently
      // window) and the heartbeat failed (no fresh signal), the correct state
      // is "known", not "seen recently" or "online".
      expect(
        alice.reachabilityStateFor(aliceContactForBob.deviceId),
        ContactReachabilityState.known,
      );
      expect(
        alice
            .reachabilityRecordFor(aliceContactForBob.deviceId)
            ?.lastHeartbeatAttemptAt,
        isNotNull,
      );
      // Pairing may already have recorded a probe reply; the failed
      // heartbeat must not add a newer one.
      final lastReply = alice
          .reachabilityRecordFor(aliceContactForBob.deviceId)
          ?.lastHeartbeatReplyAt;
      expect(lastReply == null || lastReply.isBefore(now), isTrue);
    },
  );

  test(
    'heartbeat pass skips contacts with very recent two-way traffic',
    () async {
      var now = DateTime.utc(2026, 7, 13, 17);
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'fresh');
      await bob.pollNow();
      await alice.pollNow();

      relayClient.storedEnvelopes.clear();
      await alice.pollNow();

      expect(
        relayClient.storedEnvelopes.where((envelope) {
          if (envelope.kind != 'route_update' ||
              envelope.recipientDeviceId != aliceContactForBob.deviceId ||
              envelope.payloadBase64 == null) {
            return false;
          }
          final payload = String.fromCharCodes(
            base64Decode(envelope.payloadBase64!),
          );
          return payload.contains('"reason":"heartbeat"');
        }),
        isEmpty,
      );
    },
  );

  test(
    'legacy direct-message payload still decodes as a normal message',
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

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      final aliceContactForBob = alice.contacts.single;

      await alice.sendMessage(contact: aliceContactForBob, body: 'legacy body');
      await bob.pollNow();

      final received = bob.messagesFor(bobContactForAlice.deviceId).single;
      expect(received.body, 'legacy body');
      expect(received.replyToMessageId, isNull);
      expect(received.replySnippet, isNull);
    },
  );

  testWidgets('group details show role labels and scoped controls', (
    tester,
  ) async {
    late MessengerController alice;
    late MessengerController bob;
    late MessengerController carol;
    late GroupRecord group;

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
      carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
      );

      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final bobContact = alice.contacts.firstWhere(
        (contact) => contact.deviceId == bob.identity!.deviceId,
      );
      final carolContact = alice.contacts.firstWhere(
        (contact) => contact.deviceId == carol.identity!.deviceId,
      );
      group = await alice.createGroup(
        title: 'Role UI',
        members: [bobContact, carolContact],
        adminDeviceIds: [bob.identity!.deviceId],
        moderatorDeviceIds: [carol.identity!.deviceId],
      );
      await bob.pollNow();
    });

    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: app.GroupDetailsDialog(
            controller: alice,
            palette: app.ConestPalette(),
            group: group,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('Admin'), findsOneWidget);
    expect(find.text('Moderator'), findsOneWidget);
    expect(find.byTooltip('Change role'), findsNWidgets(2));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: app.GroupDetailsDialog(
            controller: bob,
            palette: app.ConestPalette(),
            group: bob.groups.single,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byTooltip('Change role'), findsNothing);
    expect(find.byTooltip('Remove member'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('reply-capable direct messages preserve quoted metadata', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
    );

    await _pairControllers(alice, bob);
    final bobContactForAlice = bob.contacts.single;
    final aliceContactForBob = alice.contacts.single;

    await bob.sendMessage(contact: bobContactForAlice, body: 'original line');
    await alice.pollNow();
    final inboundOriginal = alice
        .messagesFor(aliceContactForBob.deviceId)
        .single;

    await alice.sendMessage(
      contact: aliceContactForBob,
      body: 'reply line',
      replyTo: inboundOriginal,
    );
    await bob.pollNow();

    final receivedReply = bob.messagesFor(bobContactForAlice.deviceId).last;
    expect(receivedReply.body, 'reply line');
    expect(receivedReply.replyToMessageId, inboundOriginal.id);
    expect(receivedReply.replySenderDeviceId, bob.identity!.deviceId);
    expect(receivedReply.replySnippet, 'original line');
    expect(receivedReply.hasReplyPreview, isTrue);
  });

  test(
    'incoming messages stay unread until the conversation is marked read',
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

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      final aliceContactForBob = alice.contacts.single;

      await bob.sendMessage(contact: bobContactForAlice, body: 'unread text');
      await alice.pollNow();

      expect(alice.unreadCountFor(aliceContactForBob.deviceId), 1);
      expect(
        alice.isUnreadMessage(
          aliceContactForBob.deviceId,
          alice.messagesFor(aliceContactForBob.deviceId).single,
        ),
        isTrue,
      );

      await alice.markConversationRead(aliceContactForBob.deviceId);

      expect(alice.unreadCountFor(aliceContactForBob.deviceId), 0);
      expect(
        alice.isUnreadMessage(
          aliceContactForBob.deviceId,
          alice.messagesFor(aliceContactForBob.deviceId).single,
        ),
        isFalse,
      );
    },
  );

  test(
    'markConversationReadThroughMessage only clears unread messages through the visible cutoff',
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

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      final aliceContactForBob = alice.contacts.single;

      await bob.sendMessage(contact: bobContactForAlice, body: 'one');
      await bob.sendMessage(contact: bobContactForAlice, body: 'two');
      await bob.sendMessage(contact: bobContactForAlice, body: 'three');
      await alice.pollNow();
      await bob.pollNow();

      final aliceMessages = alice.messagesFor(aliceContactForBob.deviceId);
      expect(alice.unreadCountFor(aliceContactForBob.deviceId), 3);

      await alice.markConversationReadThroughMessage(
        aliceContactForBob.deviceId,
        aliceMessages[1],
      );

      expect(alice.unreadCountFor(aliceContactForBob.deviceId), 1);
      expect(
        alice.isUnreadMessage(aliceContactForBob.deviceId, aliceMessages[0]),
        isFalse,
      );
      expect(
        alice.isUnreadMessage(aliceContactForBob.deviceId, aliceMessages[1]),
        isFalse,
      );
      expect(
        alice.isUnreadMessage(aliceContactForBob.deviceId, aliceMessages[2]),
        isTrue,
      );
    },
  );

  test('read receipts upgrade delivered outbound messages to read', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
    );

    await _pairControllers(alice, bob);
    final bobContactForAlice = bob.contacts.single;
    final aliceContactForBob = alice.contacts.single;

    await alice.sendMessage(contact: aliceContactForBob, body: 'first');
    await alice.sendMessage(contact: aliceContactForBob, body: 'second');
    await bob.pollNow();
    await alice.pollNow();

    var aliceMessages = alice.messagesFor(aliceContactForBob.deviceId);
    expect(aliceMessages[0].state, DeliveryState.delivered);
    expect(aliceMessages[1].state, DeliveryState.delivered);

    final bobMessages = bob.messagesFor(bobContactForAlice.deviceId);
    await bob.markConversationReadThroughMessage(
      bobContactForAlice.deviceId,
      bobMessages.last,
    );
    await alice.pollNow();

    aliceMessages = alice.messagesFor(aliceContactForBob.deviceId);
    expect(aliceMessages[0].state, DeliveryState.read);
    expect(aliceMessages[1].state, DeliveryState.read);
  });

  test(
    "debug suppress-read-receipts toggle keeps sending only delivery acknowledgements",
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

      await _pairControllers(alice, bob);
      final bobContactForAlice = bob.contacts.single;
      final aliceContactForBob = alice.contacts.single;

      await bob.updateSuppressReadReceipts(true);

      await alice.sendMessage(contact: aliceContactForBob, body: 'no read');
      await bob.pollNow();
      await alice.pollNow();

      var aliceMessage = alice.messagesFor(aliceContactForBob.deviceId).single;
      expect(aliceMessage.state, DeliveryState.delivered);

      final bobMessage = bob.messagesFor(bobContactForAlice.deviceId).single;
      await bob.markConversationReadThroughMessage(
        bobContactForAlice.deviceId,
        bobMessage,
      );
      await alice.pollNow();

      aliceMessage = alice.messagesFor(aliceContactForBob.deviceId).single;
      expect(aliceMessage.state, DeliveryState.delivered);
    },
  );
}

/// The native device boundary only. Capture and playback never reach an OS
/// audio API, and received frames are retained only for this short test.
class _ToneBridge extends _VoiceRecordingBridge {
  String? target;
  final _active = <int>{};
  final _packets = <int, Map<int, Uint8List>>{};
  bool unexpected = false;
  Completer<void>? _ready;

  Future<void> expectFrame() {
    if (target == null || _ready != null) throw StateError('No free sink');
    _ready = Completer<void>();
    return _ready!.future;
  }

  @override
  Future<bool> openVoiceCallMedia({
    required String peerDeviceId,
    required bool outgoing,
  }) async {
    if (target != null) throw StateError('Concurrent media sessions');
    _packets.clear();
    target = peerDeviceId;
    return true;
  }

  @override
  Future<void> closeVoiceCallMedia() async {
    _active.clear();
    target = null;
  }

  @override
  void applyVoiceSettings(VoiceSettings settings) {}

  @override
  void setVoiceCallNetworkCongested(bool congested) {}

  @override
  bool setGroupCallParticipant(int participant, bool active) {
    if (active) {
      _active.add(participant);
    } else {
      _active.remove(participant);
    }
    return true;
  }

  @override
  double groupCallParticipantLevel(int participant) => 0;

  @override
  Future<void> playVoiceCallAudioFrame(
    Uint8List bytes, {
    required int sequence,
  }) async {
    _record(-1, sequence, bytes);
  }

  @override
  bool playGroupCallFrame(int participant, int sequence, Uint8List bytes) {
    return _record(participant, sequence, bytes);
  }

  bool _record(int participant, int sequence, Uint8List bytes) {
    if (target == null ||
        (participant == -1
            ? target!.startsWith('group:')
            : !target!.startsWith('group:') ||
                  !_active.contains(participant)) ||
        sequence < 1 ||
        sequence > SyntheticOpus.count ||
        bytes.isEmpty ||
        bytes.length > 1096 ||
        _packets[participant]?.containsKey(sequence) == true) {
      unexpected = true;
      return false;
    }
    (_packets[participant] ??= {})[sequence] = Uint8List.fromList(bytes);
    if (_packets.length == (target!.startsWith('group:') ? 2 : 1) &&
        _packets.values.every((packets) => packets.containsKey(sequence))) {
      _ready?.complete();
      _ready = null;
    }
    return true;
  }

  void verify(int participant, int hz) {
    expect(unexpected, isFalse);
    final packets = _packets[participant]!;
    final ordered = [
      for (var i = 1; i <= SyntheticOpus.count; i++) packets[i]!,
    ];
    expect(SyntheticOpus.energyAt(hz, ordered), greaterThan(.65));
    expect(SyntheticOpus.energyAt(hz + 100, ordered), lessThan(.05));
  }
}

Future<void> _syntheticCalls() async {
  final network = _InProcessIrohNetwork();
  final relay = _FakeRelayClient();
  final devices = <MessengerController>[];
  final audio = <_ToneBridge>[];
  final frequencies = <String, int>{};
  final tones = <List<Uint8List>>[];
  for (final hz in [450, 900, 1350]) {
    final sink = _ToneBridge();
    addTearDown(sink.frames.close);
    final device = await _createController(
      relayClient: relay,
      displayName: 'tone-$hz',
      platformBridge: sink,
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
    );
    addTearDown(device.dispose);
    await device.updateGlobalConnectivity(_irohOnlyConnectivity);
    devices.add(device);
    audio.add(sink);
    frequencies[device.identity!.deviceId] = hz;
    tones.add(SyntheticOpus.tone(hz));
  }

  for (var i = 0; i < devices.length; i++) {
    for (var j = i + 1; j < devices.length; j++) {
      await _pairControllers(devices[i], devices[j]);
    }
  }
  await _waitForIroh(
    () => devices.every(
      (device) =>
          device.contacts.length == 2 &&
          device.contacts.every(
            (c) =>
                c.featureCapabilities.contains(
                  ApplicationCapability.voiceCallsV1,
                ) &&
                c.featureCapabilities.contains(
                  ApplicationCapability.groupVoiceCallsV1,
                ),
          ),
    ),
  );
  final host = devices.first;
  final hostId = host.identity!.deviceId;

  Future<void> transmit(List<int> members) async {
    for (var i = 0; i < SyntheticOpus.count; i++) {
      // Each sink must get every speaker before the next 20 ms of PCM.
      // Keep at most one batch in flight even on a busy test machine.
      final frame = Future.wait([
        for (final member in members) audio[member].expectFrame(),
      ]);
      for (final member in members) {
        audio[member].frames.add(tones[member][i]);
      }
      await frame.timeout(const Duration(seconds: 5));
    }
  }

  for (final index in [1, 2]) {
    final other = devices[index];
    final peerId = other.identity!.deviceId;
    final call = await host.voiceCallService!.startOutgoing(peerId);
    await _waitForIroh(
      () => other.voiceCallService?.active?.callId == call.callId,
    );
    await other.acceptVoiceCall();
    await _waitForIroh(
      () => [host, other].every(
        (d) => d.voiceCallService?.active?.state == VoiceCallState.connected,
      ),
    );
    expect(audio.first.target, peerId);
    expect(audio[index].target, hostId);
    await transmit([0, index]);
    audio.first.verify(-1, frequencies[peerId]!);
    audio[index].verify(-1, frequencies[hostId]!);
    await host.voiceCallService!.end();
    await _waitForIroh(() => audio.every((sink) => sink.target == null));
  }

  final group = await host.createGroup(title: 'tones', members: host.contacts);
  final id = group.groupId;
  await _waitForIroh(
    () => devices.every((d) => d.groups.any((g) => g.groupId == id)),
  );
  await host.joinOrStartGroupCall(id);
  for (final device in devices.skip(1)) {
    await _waitForIroh(() => device.groupCallService?.roomFor(id) != null);
    await device.joinOrStartGroupCall(id);
  }
  await _waitForIroh(
    () => devices.every((d) {
      final room = d.groupCallService?.active;
      return room != null &&
          room.connected &&
          room.participants.length == 3 &&
          room.callId == host.groupCallService!.active!.callId &&
          room.cipher.epoch == host.groupCallService!.active!.cipher.epoch;
    }),
    timeout: const Duration(seconds: 15),
    reason: 'Three-way group media key not ready',
  );
  await transmit([0, 1, 2]);
  for (final (index, device) in devices.indexed) {
    final room = device.groupCallService!.active!;
    expect(audio[index].target, 'group:$id');
    for (final peer in room.participants) {
      if (peer.deviceId == device.identity!.deviceId) continue;
      audio[index].verify(peer.index, frequencies[peer.deviceId]!);
      expect(room.framesHeard[peer.deviceId], SyntheticOpus.count);
      expect(room.framesSent[peer.deviceId], SyntheticOpus.count);
    }
  }
  for (final device in devices.reversed) {
    await device.groupCallService!.leave();
  }
  expect(
    audio.every((sink) => sink.target == null && !sink.unexpected),
    isTrue,
  );
}
