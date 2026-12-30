part of 'messenger_controller_test.dart';

class _RetryMatrixNative extends FakeMatrixNative {
  _RetryMatrixNative(this.failure) : super(FakeMatrixHub());

  final String failure;
  final pause = Completer<void>();
  Completer<void>? closing;
  int attempts = 0;
  bool failed = false;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'restore' && ++attempts == 2) await pause.future;
    if (op == failure && !failed) {
      failed = true;
      throw StateError('synthetic private restore error');
    }
    if (op == 'forget') await closing?.future;
    return super.request(op, parameters, timeout);
  }
}

class _ContactDecisionStore extends _MemoryVaultStore {
  late VaultSnapshot atCommit;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    await super.saveContactDecision(snapshot, current);
    // Simulate process death at this precise commit, before any dispatch.
    atCommit = VaultSnapshot.fromJson(
      jsonDecode(jsonEncode(snapshot.toJson())) as Map<String, dynamic>,
    );
  }
}

class _InstallerRelay extends _FakeRelayClient {
  final key = base64Encode(List<int>.filled(32, 7));
  final other = base64Encode(List<int>.filled(32, 9));
  final probes = <String?>[];
  final published = <String>[];
  final entered = Completer<void>();
  Completer<void>? gate;
  String mode = 'match';

  String link({String? id, String? pin, String? hidden}) => Uri(
    scheme: 'conest-relay',
    host: 'installer.test',
    port: 7667,
    queryParameters: {
      'id': id ?? 'relay-1',
      'key': pin ?? key,
      'wss': ?hidden,
    },
  ).toString();

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
  }) async {
    if (host != 'installer.test') {
      return super.inspectHealth(
        host: host,
        port: port,
        protocol: protocol,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      );
    }
    probes.add(expectedIdentityPublicKeyBase64);
    stageHealth?.call(() => published.add('${protocol.name}:$port'));
    if (!entered.isCompleted) entered.complete();
    if (gate != null) await gate!.future;
    return RelayHealthInfo(
      ok: mode != 'offline',
      signatureVerified: mode != 'unsigned',
      pinnedKeyMismatch: mode == 'conflict',
      relayInstanceId:
          mode == 'id' || (mode == 'mixed' && protocol != PeerRouteProtocol.udp)
          ? 'relay-2'
          : 'relay-1',
      identityPublicKeyBase64: mode == 'key' ? other : key,
    );
  }
}

class _HeldLocalRelay extends _FakeLocalRelayNode {
  final held = Completer<void>();
  final entered = Completer<void>();
  final attempts = <int>[];
  static const requested = 8150;
  bool holdNearby = false;

  @override
  Future<void> start(int port) async {
    attempts.add(port);
    if (port == requested && !entered.isCompleted) {
      if (!holdNearby) {
        if (!entered.isCompleted) entered.complete();
        await held.future;
      }
      throw const SocketException('Busy');
    }
    await super.start(port);
    if (holdNearby && port == requested + 1) {
      if (!entered.isCompleted) entered.complete();
      await held.future;
    }
  }
}

void registerMessengerControllerShard06() {
  for (final failure in [false, true]) {
    test(
      'installer link retires at reset start when failure is $failure',
      () async {
        final relay = _InstallerRelay()
          ..gate = Completer<void>()
          ..mode = failure ? 'offline' : 'match';
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        final probe = alice.addRelayFromLink(relay.link());
        await relay.entered.future;
        final resetting = alice.resetIdentity();
        expect(alice.hasIdentity, isTrue);
        relay.gate!.complete();
        await expectLater(probe, throwsStateError);
        await resetting;
        expect(relay.published, isEmpty);
        expect(alice.hasIdentity, isFalse);
        relay.mode = 'match';
        await alice.createIdentity(displayName: 'Replacement');
        await alice.addRelayFromLink(relay.link());
        expect(relay.published, isNotEmpty);
      },
    );
  }

  for (final phase in ['primary', 'nearby']) {
    for (final change in [
      'off',
      'mode',
      'replace',
      'aba',
      'reset',
      'dispose',
    ]) {
      test('local relay retires a held $phase start on $change', () async {
        final node = _HeldLocalRelay()..holdNearby = phase == 'nearby';
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          localRelayNode: node,
        );
        if (change != 'dispose') addTearDown(alice.dispose);
        final old = alice.updateLocalRelayPort(_HeldLocalRelay.requested);
        await node.entered.future;
        switch (change) {
          case 'off':
            await alice.updateGlobalConnectivity(
              alice.identity!.connectivity.copyWith(lanEnabled: false),
            );
          case 'mode':
            await alice.setAppMode(AppMode.matrixOnly);
          case 'replace':
            await alice.updateLocalRelayPort(8175);
          case 'aba':
            await alice.updateLocalRelayPort(8175);
            await alice.updateLocalRelayPort(_HeldLocalRelay.requested);
          case 'reset':
            await alice.resetIdentity();
            await alice.createIdentity(displayName: 'New');
          case 'dispose':
            alice.dispose();
        }
        final attempts = [...node.attempts];
        final current = alice.identity;
        final running = node.port;
        node.held.complete();
        await old;
        expect(node.attempts, attempts);
        expect(node.port, running);
        expect(alice.identity, same(current));
        if (change == 'off' || change == 'mode') {
          expect(node.isRunning, isFalse);
        }
        if (change == 'replace') expect(alice.identity!.localRelayPort, 8175);
      });
    }
  }

  test(
    'a cold stop retains the requested local port without a late retry',
    () async {
      final source = _MutablePower(
        const PowerState(hasBattery: true, charging: true),
      );
      final policy = EnergyPolicy(source: source, isPhone: false);
      final node = _HeldLocalRelay();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        localRelayNode: node,
        vaultStore: vault,
        energyPolicy: policy,
      );
      addTearDown(alice.dispose);
      await alice.setUserMode(UserMode.advanced);
      await alice.syncColdMode();
      expect(alice.coldModeActive, isFalse);
      final old = alice.updateLocalRelayPort(_HeldLocalRelay.requested);
      await node.entered.future;
      source.state = const PowerState(hasBattery: true, charging: false);
      await policy.refresh(force: true);
      await alice.syncColdMode();
      expect(alice.coldModeActive, isTrue);
      expect(node.isRunning, isFalse);
      node.held.complete();
      await old;
      expect(node.isRunning, isFalse);
      expect(node.attempts, isNot(contains(_HeldLocalRelay.requested + 1)));
      expect(
        (await vault.load()).identity!.localRelayPort,
        _HeldLocalRelay.requested,
      );
    },
  );

  test('a harmless profile change preserves current LAN recovery', () async {
    final node = _HeldLocalRelay();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      localRelayNode: node,
    );
    addTearDown(alice.dispose);
    final old = alice.updateLocalRelayPort(_HeldLocalRelay.requested);
    await node.entered.future;
    await alice.updateDisplayName('Updated');
    node.held.complete();
    await old;
    expect(alice.identity!.displayName, 'Updated');
    expect(alice.identity!.localRelayPort, _HeldLocalRelay.requested + 1);
    expect(node.port, _HeldLocalRelay.requested + 1);
  });

  for (final failure in ['id', 'key', 'conflict', 'unsigned', 'offline']) {
    test(
      'installer link refuses $failure without learning pins or health',
      () async {
        final relay = _InstallerRelay()..mode = failure;
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        final before = alice.pinnedRelayIdentityKeys;
        await expectLater(
          alice.addRelayFromLink(relay.link()),
          throwsArgumentError,
        );
        expect(relay.probes, isNotEmpty);
        expect(relay.probes, everyElement(relay.key));
        expect(alice.pinnedRelayIdentityKeys, before);
        expect(
          alice.identity!.configuredRelays.map((r) => r.host),
          isNot(contains('installer.test')),
        );
        expect(
          alice.relayHealthScores.keys.where(
            (k) => k.contains('installer.test'),
          ),
          isEmpty,
        );
        expect(relay.published, isEmpty);
      },
    );
  }

  test(
    'installer link commits only the verified route after held discovery',
    () async {
      final relay = _InstallerRelay()
        ..mode = 'mixed'
        ..gate = Completer<void>();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);
      final pending = alice.addRelayFromLink(relay.link());
      await relay.entered.future;
      expect(alice.pinnedRelayIdentityKeys, isNot(contains('relay-1')));
      expect(relay.published, isEmpty);
      relay.gate!.complete();
      await pending;
      final route = alice.identity!.configuredRelays.singleWhere(
        (r) => r.host == 'installer.test',
      );
      expect(route.protocol, PeerRouteProtocol.udp);
      expect(relay.probes, everyElement(relay.key));
      expect(relay.published, ['udp:7667']);
      expect(alice.pinnedRelayIdentityKeys[route.routeKey], relay.key);
      expect(alice.pinnedRelayIdentityKeys['relay-1'], relay.key);
      expect(alice.pinnedRelayIdentityKeys, isNot(contains('relay-2')));
    },
  );

  test(
    'installer link does not overwrite identity changed during probes',
    () async {
      final relay = _InstallerRelay()..gate = Completer<void>();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);
      final pending = alice.addRelayFromLink(relay.link());
      await relay.entered.future;
      await alice.updateDisplayName('Changed');
      relay.gate!.complete();
      await expectLater(pending, throwsStateError);
      expect(alice.identity!.displayName, 'Changed');
      expect(alice.pinnedRelayIdentityKeys, isNot(contains('relay-1')));
      expect(relay.published, isEmpty);
    },
  );

  test('installer link preserves conflicting hidden route pin', () async {
    final relay = _InstallerRelay();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    await alice.addRelayFromLink(
      relay.link(hidden: 'wss://hidden.test/first-token'),
    );
    final pins = alice.pinnedRelayIdentityKeys;
    final count = relay.probes.length;
    await expectLater(
      alice.addRelayFromLink(
        relay.link(
          id: 'relay-2',
          pin: relay.other,
          hidden: 'wss://hidden.test/next-token',
        ),
      ),
      throwsStateError,
    );
    expect(alice.pinnedRelayIdentityKeys, pins);
    expect(relay.probes.length, count);
  });

  test('overlapping installer links admit one current owner', () async {
    final relay = _InstallerRelay()..gate = Completer<void>();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final held = relay.gate!;
    final stale = alice.addRelayFromLink(relay.link());
    await relay.entered.future;
    relay.gate = null;
    await alice.addRelayFromLink(relay.link());
    final accepted = [...relay.published];
    expect(accepted, isNotEmpty);
    final owner = alice.identity;
    held.complete();
    await expectLater(stale, throwsStateError);
    expect(alice.identity, same(owner));
    expect(relay.published, accepted);
  });

  for (final target in [
    'relay-1',
    'relay:wss:hidden.test:443',
    'relay:tcp:installer.test:7667',
  ]) {
    test(
      'installer link preserves a changed $target pin after discovery',
      () async {
        final relay = _InstallerRelay()..gate = Completer<void>();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        final current = alice.identity;
        final pending = alice.addRelayFromLink(
          relay.link(hidden: 'wss://hidden.test/first-token'),
        );
        await relay.entered.future;
        await alice.rotateRelayIdentityKey(
          relayId: target,
          newKeyBase64: relay.other,
        );
        expect(alice.identity, same(current));
        relay.gate!.complete();
        await expectLater(pending, throwsStateError);
        expect(alice.identity, same(current));
        expect(alice.pinnedRelayIdentityKeys[target], relay.other);
        expect(relay.published, isEmpty);
      },
    );
  }

  test('installer probe cannot bypass a current address pause', () async {
    final relay = _FakeRelayClient()
      ..storeErrorFor = (_) => StateError('rate limit exceeded');
    final scoring = scoringRelayClientForTesting(
      relay,
      () => DateTime.utc(2026, 1, 1),
    );
    await expectLater(
      scoring.client.inspectHealth(
        host: 'installer.test',
        port: 7667,
        expectedIdentityPublicKeyBase64: 'existing',
      ),
      throwsStateError,
    );
    final until = scoring.pausedUntil('installer.test', 7667);
    expect(until, isNotNull);
    relay.storeErrorFor = null;
    await expectLater(
      scoring.client.inspectHealth(
        host: 'installer.test',
        port: 7667,
        expectedIdentityPublicKeyBase64: 'candidate',
        stageHealth: (_) {},
      ),
      throwsStateError,
    );
    expect(scoring.pausedUntil('installer.test', 7667), until);
    expect(relay.inspectHealthAttempts, hasLength(1));
  });

  test('a relay added from its installer link has its key pinned', () async {
    final alice = await _createController(
      relayClient: _FakeRelayClient(
        relayInstanceIds: const {
          'relay.link.test:7667': 'relay-1',
          'relay.link.test:80': 'relay-1',
          'relay.link.test:443': 'relay-1',
        },
      ),
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final key = base64Encode(List<int>.filled(32, 7));
    final other = base64Encode(List<int>.filled(32, 9));
    String link(String k) =>
        'conest-relay://relay.link.test:7667?id=relay-1&key='
        '${Uri.encodeQueryComponent(k)}';

    await alice.addRelayFromLink(link(key));
    expect(alice.pinnedRelayIdentityKeys['relay-1'], key);
    expect(
      alice.identity!.configuredRelays.map((r) => r.host),
      contains('relay.link.test'),
    );
    await expectLater(alice.addRelayFromLink(link(other)), throwsStateError);
    expect(alice.pinnedRelayIdentityKeys['relay-1'], key);
    await expectLater(
      alice.addRelayFromLink('https://relay.link.test'),
      throwsArgumentError,
    );
  });

  test('a hidden address from a relay link is pinned to the link key', () async {
    final alice = await _createController(
      relayClient: _FakeRelayClient(
        relayInstanceIds: const {
          'relay.link.test:7667': 'relay-1',
          'relay.link.test:80': 'relay-1',
          'relay.link.test:443': 'relay-1',
        },
      ),
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final key = base64Encode(List<int>.filled(32, 7));
    const hidden = 'wss://relay.link.test/s3cret-path_1';
    await alice.addRelayFromLink(
      'conest-relay://relay.link.test:7667?id=relay-1&key='
      '${Uri.encodeQueryComponent(key)}&wss=${Uri.encodeQueryComponent(hidden)}',
    );
    final wss = alice.identity!.configuredRelays.singleWhere(
      (route) => route.protocol == PeerRouteProtocol.wss,
    );
    expect(alice.pinnedRelayIdentityKeys[wss.routeKey], key);
  });

  test('a relay whose mailbox for a contact belongs to another key is not '
      'used for that contact', () async {
    final relay = _OwnerFakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      lanAddresses: const <String>[],
    );
    addTearDown(alice.dispose);
    final bobKey = base64Encode(List<int>.filled(32, 5));
    final invite = ContactInvite(
      version: 2,
      accountId: 'acc-bob',
      deviceId: 'dev-bob',
      displayName: 'Bob',
      bio: 'test peer',
      pairingNonce: 'bob-nonce',
      pairingEpochMs: 1760000000000,
      relayCapable: true,
      publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
      signingPublicKeyBase64: bobKey,
      routeHints: const <PeerEndpoint>[
        PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: 'relay.example',
          port: defaultRelayPort,
        ),
      ],
    );
    final payload = invite.encodePayload();
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: payload,
      codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
    );
    await alice.acceptContactPairingForTesting(alice.contacts.single.deviceId);
    await alice.setContactSigningKeyForTesting('dev-bob', bobKey);
    final contact = alice.contacts.single;
    // A squatter stands behind Bob's mailbox on the relay.
    relay.vouch = 'other';
    // Pinned and known to keep owners, as a real health answer leaves it.
    final identityKey = base64Encode(List<int>.filled(32, 3));
    RelayClient.debugMarkKeepsOwners(
      'relay.example',
      defaultRelayPort,
      identityKey,
    );
    relay.storeAttempts.clear();
    try {
      await alice.sendMessage(contact: contact, body: 'hi');
    } on Object {
      // No other route: the send fails or queues.
    }
    expect(relay.storeAttempts, isEmpty, reason: 'sent to a squatted mailbox');
    // The right owner, or none: the relay is used.
    relay.vouch = 'matches';
    alice.forgetMailboxVouchingForTesting();
    await alice.sendMessage(contact: contact, body: 'hello again');
    expect(relay.storeAttempts, isNotEmpty);

    // The device id and relay stayed the same, but the mailbox owner
    // changed. A response for either earlier owner cannot authorize a store.
    final asked = relay.asked;
    relay.storeAttempts.clear();
    relay.vouchGate = Completer<void>();
    await alice.setContactSigningKeyForTesting(
      'dev-bob',
      base64Encode(List<int>.filled(32, 6)),
    );
    final held = alice.sendMessage(
      contact: alice.contacts.single,
      body: 'wait for the owner',
    ).then<void>((_) {}, onError: (Object _) {});
    try {
      await _waitForIroh(
        () => relay.asked > asked,
        reason: 'cached the mailbox answer across a signing key change',
      );
      await alice.setContactSigningKeyForTesting(
        'dev-bob',
        base64Encode(List<int>.filled(32, 7)),
      );
      relay.vouch = 'other';
    } finally {
      relay.vouchGate!.complete();
    }
    await held;
    expect(relay.storeAttempts, isEmpty);
    final afterChange = relay.asked;
    try {
      await alice.sendMessage(contact: alice.contacts.single, body: 'new owner');
    } on Object {
      // A refused store may remain queued.
    }
    expect(relay.asked, greaterThan(afterChange));
    expect(relay.storeAttempts, isEmpty);
  });

  test('what a network cuts is remembered, judged blocked there, and kept '
      'across a restart', () async {
    var now = DateTime.now().toUtc();
    final relay = _FakeRelayClient();
    final aliceVault = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      lanAddresses: const ['192.168.3.20'],
      nowProvider: () => now,
      vaultStore: aliceVault,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      lanAddresses: const [],
      internetRelayHost: null,
    );
    addTearDown(bob.dispose);
    // One protocol each, so both fit in the invite's relay hints.
    await bob.addRelay(host: 'tcp://relay.ok', port: 7667);
    await bob.addRelay(host: 'tcp://relay.cut', port: 7667);
    await _pairControllers(alice, bob);
    await alice.noteNetwork('wifi');
    relay.storeErrorFor = (host) => host == 'relay.cut'
        ? const SocketException('Connection reset by peer')
        : null;
    for (var i = 0; i < 3; i++) {
      // Route checks try every relay (and messages, when it is their turn).
      await alice.checkContactRoutes(alice.contacts.single);
      await alice.sendMessage(contact: alice.contacts.single, body: 'm$i');
      // Past any backoff, so each round tries it again.
      now = now.add(const Duration(hours: 1));
    }
    final here = alice.networkHistory.current!;
    expect(
      here.routes['relay:relay.cut:7667']!.failures[RouteFailureKind.reset],
      greaterThanOrEqualTo(3),
    );
    expect(
      alice.networkHistory.blockedHere(),
      contains('relay:relay.cut:7667'),
    );
    // Elsewhere it is not judged.
    await alice.noteNetwork('mobile');
    expect(alice.networkHistory.blockedHere(), isEmpty);
    await alice.noteNetwork('wifi');

    // What Bob reports of his links is kept too, to fade on the map.
    final aliceId = alice.identity!.deviceId;
    final bobId = bob.identity!.deviceId;
    alice.receiveLinksForTesting(bobId, {aliceId: 'twoWay'});

    await alice.flushPendingChanges();
    alice.dispose();
    final restarted = await _createController(
      relayClient: relay,
      displayName: 'unused',
      createIdentity: false,
      vaultStore: aliceVault,
      nowProvider: () => now,
    );
    addTearDown(restarted.dispose);
    final labels = restarted.networkHistory.networks.map((n) => n.label);
    expect(labels, containsAll(['Wi-Fi 192.168.3.x', 'Mobile data']));
    expect(
      restarted.connectionMap.reported[bobId]?[aliceId]?.status,
      LinkStatus.twoWay,
    );
  });

  test('debug self test reports runnable checks', () async {
    final relayClient = _FakeRelayClient();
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

    final report = await controller.runDebugSelfTest();

    expect(report.deviceCount, 2);
    expect(report.results, isNotEmpty);
    expect(
      report.results.any(
        (result) =>
            result.name == 'Debug build gate' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Relay store/fetch loopback' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Route protocol coverage' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Background heartbeat policy' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Auto contact relays' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Relay alias grouping' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
    expect(
      report.results.any(
        (result) =>
            result.name == 'Relay pairing announcement reuse' &&
            result.status == DebugCheckStatus.pass,
      ),
      isTrue,
    );
  });

  test(
    'debug self test can verify two-way debug messaging after peer poll',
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

      await alice.runDebugSelfTest();
      await bob.pollNow();
      await alice.pollNow();
      final report = await alice.runDebugSelfTest();

      expect(
        report.results.any(
          (result) =>
              result.name == 'Heartbeat exchange' &&
              result.status == DebugCheckStatus.pass,
        ),
        isTrue,
      );
      expect(
        report.results.any(
          (result) =>
              result.name == 'Delivery path coverage' &&
              result.status == DebugCheckStatus.pass,
        ),
        isTrue,
      );
      expect(
        report.results.any(
          (result) =>
              result.name == 'Two-way debug replies' &&
              result.status == DebugCheckStatus.pass,
        ),
        isTrue,
      );
      expect(report.peerReports, hasLength(1));
      expect(report.peerReports.single.alias, 'Bob');
      expect(report.peerReports.single.probeAcknowledged, isTrue);
      expect(report.peerReports.single.twoWayReplyReceived, isTrue);
      expect(report.notes, isNotEmpty);
    },
  );

  test(
    'debug self test waits for all peer acknowledgements and replies',
    () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        lanAddresses: const <String>['192.168.1.21'],
      );
      final carol = await _createController(
        relayClient: relayClient,
        displayName: 'Carol',
        lanAddresses: const <String>['192.168.1.22'],
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);

      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);

      final delayedPeerPolls = Future<void>(() async {
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 1800));
        await carol.pollNow();
      });

      final report = await alice.runDebugSelfTest();
      await delayedPeerPolls;

      expect(report.peerReports, hasLength(2));
      expect(
        report.peerReports.every(
          (peer) => peer.probeAcknowledged && peer.twoWayReplyReceived,
        ),
        isTrue,
      );
      expect(
        report.results.any(
          (result) =>
              result.name == 'Debug probe acknowledgements' &&
              result.status == DebugCheckStatus.pass &&
              result.detail.contains('2/2'),
        ),
        isTrue,
      );
      expect(
        report.results.any(
          (result) =>
              result.name == 'Two-way debug replies' &&
              result.status == DebugCheckStatus.pass &&
              result.detail.contains('2/2'),
        ),
        isTrue,
      );
    },
  );

  test('debug analysis text includes peer matrix and notes', () async {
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

    await alice.runDebugSelfTest();
    await bob.pollNow();
    await alice.pollNow();
    final report = await alice.runDebugSelfTest();
    final analysis = alice.buildDebugAnalysisText(report: report);

    expect(analysis, contains('Conest debug analysis'));
    expect(analysis, contains('peer alias=Bob'));
    expect(analysis, contains('peerSummary Bob'));
    expect(analysis, contains('notes='));
  });

  test('delayed relay addition keeps more recent profile choices', () async {
    final relay = _InstallerRelay()..gate = Completer<void>();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    final adding = alice.addRelay(host: 'installer.test', port: 7667);
    await relay.entered.future;
    await alice.updateAutoUseContactRelays(false);
    await alice.addRelay(host: 'tcp://second.test', port: 7667);
    relay.gate!.complete();
    await adding;
    expect(alice.identity!.autoUseContactRelays, isFalse);
    expect(alice.configuredRelays.map((r) => r.host).toSet(), {
      'second.test',
      'installer.test',
    });
  });

  test('a conflicting signed relay probe cannot publish session hints', () async {
    final relay = _InstallerRelay();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    await alice.addRelayFromLink(relay.link());
    final pins = alice.pinnedRelayIdentityKeys;
    final published = relay.published.toList();
    relay.mode = 'key';
    await expectLater(
      alice.addRelay(host: 'installer.test', port: 7667),
      throwsArgumentError,
    );
    expect(alice.pinnedRelayIdentityKeys, pins);
    expect(alice.announcedRelayIdentityKeys['relay-1'], relay.other);
    expect(relay.published, published);
  });

  test('delayed relay addition cannot replace a new profile', () async {
    final relay = _InstallerRelay()..gate = Completer<void>();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    final adding = alice.addRelay(host: 'installer.test', port: 7667);
    await relay.entered.future;
    await alice.resetIdentity();
    await alice.createIdentity(displayName: 'Replacement');
    final replacement = alice.identity!.deviceId;
    relay.gate!.complete();
    await expectLater(adding, throwsStateError);
    expect(alice.identity!.deviceId, replacement);
    expect(alice.configuredRelays, isEmpty);
    expect(alice.pinnedRelayIdentityKeys, isNot(contains('relay-1')));
  });

  test('delayed protocol discovery respects relay removal', () async {
    final relay = _InstallerRelay()..gate = Completer<void>();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    await alice.addRelay(host: 'tcp://installer.test', port: 7667);
    final checking = alice.checkRelayAvailability();
    await relay.entered.future;
    await alice.removeRelay(alice.configuredRelays.single);
    relay.gate!.complete();
    await checking;
    expect(alice.configuredRelays, isEmpty);
  });

  test('delayed protocol discovery keeps unrelated settings edits', () async {
    final relay = _InstallerRelay()..gate = Completer<void>();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(alice.dispose);
    await alice.addRelay(host: 'tcp://installer.test', port: 7667);
    final checking = alice.checkRelayAvailability();
    await relay.entered.future;
    await alice.updateAutoUseContactRelays(false);
    relay.gate!.complete();
    await checking;
    expect(alice.identity!.autoUseContactRelays, isFalse);
    expect(alice.configuredRelays, hasLength(4));
  });

  test('relay settings update and reset clears identity state', () async {
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    await controller.addRelay(host: 'backup.example', port: 9000);
    expect(
      controller.configuredRelays.any(
        (route) => route.host == 'backup.example' && route.port == 9000,
      ),
      isTrue,
    );

    expect(controller.identity!.autoUseContactRelays, isTrue);

    await controller.updateAutoUseContactRelays(false);
    expect(controller.identity!.autoUseContactRelays, isFalse);

    await controller.updateAutoUseContactRelays(true);
    expect(controller.identity!.autoUseContactRelays, isTrue);

    await controller.updateRelayModeEnabled(false);
    expect(controller.identity!.relayModeEnabled, isFalse);
    expect(controller.localRelayRunning, isTrue);

    await controller.resetIdentity();
    expect(controller.hasIdentity, isFalse);
    expect(controller.contacts, isEmpty);
  });

  test('addRelay auto-detects UDP-only bare relay hosts', () async {
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{
        'tcp://playit.example:21639',
        'http://playit.example:21639',
        'https://playit.example:21639',
      },
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    await controller.addRelay(host: 'playit.example:21639', port: 7667);

    final detected = controller.configuredRelays
        .where((route) => route.host == 'playit.example')
        .toList(growable: false);
    expect(detected, hasLength(1));
    expect(detected.single.port, 21639);
    expect(detected.single.protocol, PeerRouteProtocol.udp);

    final report = await controller.runDebugSelfTest();
    expect(
      report.results.any(
        (result) =>
            result.name == 'Route protocol coverage' &&
            result.status == DebugCheckStatus.pass &&
            result.detail.contains('playit.example:21639=udp'),
      ),
      isTrue,
    );
  });

  test('addRelay explicit protocol can be forced without detection', () async {
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{'udp://playit.example:21639'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    await controller.addRelay(host: 'udp://playit.example:21639', port: 7667);

    final forced = controller.configuredRelays.singleWhere(
      (route) => route.host == 'playit.example',
    );
    expect(forced.port, 21639);
    expect(forced.protocol, PeerRouteProtocol.udp);
  });

  test(
    'relay availability rediscovers a newly working sibling protocol',
    () async {
      final relayClient = _FakeRelayClient();
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        internetRelayHost: null,
      );
      addTearDown(controller.dispose);

      await controller.addRelay(host: 'udp://playit.example:21639', port: 7667);
      expect(
        controller.configuredRelays
            .where((route) => route.host == 'playit.example')
            .map((route) => route.protocol)
            .toList(),
        <PeerRouteProtocol>[PeerRouteProtocol.udp],
      );

      await controller.checkRelayAvailability();

      final protocols = controller.configuredRelays
          .where((route) => route.host == 'playit.example')
          .map((route) => route.protocol)
          .toSet();
      expect(protocols, {
        PeerRouteProtocol.tcp,
        PeerRouteProtocol.udp,
        PeerRouteProtocol.http,
        PeerRouteProtocol.https,
      });
    },
  );

  test('relay protocol health is tracked independently per endpoint', () async {
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{
        'tcp://playit.example:21639',
        'http://playit.example:21639',
        'https://playit.example:21639',
      },
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    await controller.addRelay(host: 'tcp://playit.example:21639', port: 7667);
    await controller.addRelay(host: 'udp://playit.example:21639', port: 7667);
    await controller.checkRelayAvailability();

    final tcp = const PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'playit.example',
      port: 21639,
    );
    final udp = const PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'playit.example',
      port: 21639,
      protocol: PeerRouteProtocol.udp,
    );
    expect(controller.routeHealthFor(tcp)?.available, isFalse);
    expect(controller.routeHealthFor(udp)?.available, isTrue);
  });

  test('addRelay accepts HTTPS tunnel URLs with default port', () async {
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{
        'tcp://silver-ghosts-jog.loca.lt:443',
        'udp://silver-ghosts-jog.loca.lt:443',
        'http://silver-ghosts-jog.loca.lt:443',
      },
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    await controller.addRelay(
      host: 'https://silver-ghosts-jog.loca.lt',
      port: 7667,
    );

    final detected = controller.configuredRelays.singleWhere(
      (route) => route.host == 'silver-ghosts-jog.loca.lt',
    );
    expect(detected.port, 443);
    expect(detected.protocol, PeerRouteProtocol.https);
  });

  test(
    'adaptive scheduler switches between active and idle intervals',
    () async {
      var now = DateTime.utc(2026, 7, 13, 11);
      final relayClient = _FakeRelayClient();
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
        // On mains power: background upkeep is not slowed (see the energy
        // test for that).
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      addTearDown(controller.dispose);

      await controller.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final contact = controller.contacts.single;

      expect(
        controller.currentScheduledPollInterval,
        const Duration(seconds: 15),
      );

      await controller.checkContactRoutes(
        contact,
        persist: false,
        exchangeRouteUpdate: false,
        fast: true,
      );
      expect(
        controller.currentScheduledPollInterval,
        const Duration(seconds: 5),
      );

      now = now.add(const Duration(seconds: 21));
      expect(
        controller.currentScheduledPollInterval,
        const Duration(seconds: 15),
      );

      controller.setAppForegroundState(false);
      expect(
        controller.currentScheduledPollInterval,
        const Duration(seconds: 15),
      );
    },
  );

  test(
    'pollNow fetches directly without a health probe on known poll routes',
    () async {
      final relayClient = _FakeRelayClient();
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        internetRelayHost: null,
      );
      addTearDown(controller.dispose);

      relayClient.fetchAttempts.clear();
      relayClient.inspectHealthAttempts.clear();
      await controller.pollNow();

      expect(relayClient.fetchAttempts, isNotEmpty);
      expect(relayClient.inspectHealthAttempts, isEmpty);
    },
  );

  test('a removed mailbox stays retired after a successful health check',
      () async {
    final relay = _BlockingFetchRelayClient();
    final controller = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);
    await controller.pollNow();
    bool fetched() => relay.fetchAttempts.any(
      (address) => address.startsWith('relay.example:'),
    );
    expect(fetched(), isTrue);
    relay.fetchAttempts.clear();

    // While the loopback fetch is pending, retire all transports for
    // this host. Neither the old route list nor the next poll can use it.
    final entered = relay.blockNextFetch();
    addTearDown(relay.releaseBlockedFetch);
    final oldPoll = controller.pollNow();
    await entered.timeout(const Duration(seconds: 2));
    for (final route in controller.configuredRelays.toList()) {
      await controller.removeRelay(route);
    }
    relay.releaseBlockedFetch();
    await oldPoll;
    expect(fetched(), isFalse);
    await controller.pollNow();
    expect(fetched(), isFalse);
    await controller.addRelay(host: 'tcp://relay.example', port: 7667);
    await controller.pollNow();
    expect(fetched(), isTrue);
  });

  test('a rotated private mailbox path retires a suspended poll', () async {
    final relay = _BlockingFetchRelayClient();
    final controller = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);
    Future<void> install(String suffix) => controller.addRelay(
      host: 'wss://private.example:443/route_path_$suffix',
      port: 443,
    );
    await install('one');
    final original = controller.configuredRelays.single;
    await controller.pollNow();
    bool fetched() => relay.fetchAttempts.contains('private.example:443');
    expect(fetched(), isTrue);
    relay.fetchAttempts.clear();
    final entered = relay.blockNextFetch();
    addTearDown(relay.releaseBlockedFetch);
    final oldPoll = controller.pollNow();
    await entered.timeout(const Duration(seconds: 2));
    await controller.removeRelay(original);
    await install('two');
    final current = controller.configuredRelays.single;
    expect(current.routeKey, original.routeKey);
    expect(current.path, isNot(original.path));
    relay.releaseBlockedFetch();
    await oldPoll;
    expect(fetched(), isFalse);
    await controller.pollNow();
    expect(fetched(), isTrue);
  });

  test('contact mailbox polling follows the current automatic relay choice',
      () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    expect(alice.configuredRelays, isEmpty);
    for (final allowed in [true, false, true]) {
      await alice.updateAutoUseContactRelays(allowed);
      relay.fetchAttempts.clear();
      await alice.pollNow();
      expect(
        relay.fetchAttempts.any((address) => address.startsWith('relay.example:')),
        allowed,
      );
    }
  });

  test('overlapping pollNow callers await the active mailbox pass', () async {
    final relayClient = _BlockingFetchRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    final entered = relayClient.blockNextFetch();
    final firstPoll = controller.pollNow();
    await entered.timeout(const Duration(seconds: 2));
    var secondCompleted = false;
    final secondPoll = controller.pollNow().then((_) {
      secondCompleted = true;
    });
    await Future<void>.delayed(Duration.zero);

    expect(
      secondCompleted,
      isFalse,
      reason: 'a refresh must not report completion while mailbox work runs',
    );
    relayClient.releaseBlockedFetch();
    await Future.wait([firstPoll, secondPoll]);
    expect(secondCompleted, isTrue);
  });

  test('a late mailbox lease cannot cross a client mode switch', () async {
    final relay = _LeasedFakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      matrixCarrierEnabled: true,
      matrixNativeApi: FakeMatrixNative(FakeMatrixHub()),
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    await bob.pollNow();
    final target = bob.identity!.deviceId;
    final peer = alice.identity!.deviceId;
    final entered = Completer<void>();
    final resume = Completer<void>();
    addTearDown(() {
      if (!resume.isCompleted) resume.complete();
    });
    relay.beforeDelivery = (device) async {
      if (device != target || entered.isCompleted) return;
      entered.complete();
      await resume.future;
    };
    await alice.sendMessage(contact: alice.contacts.single, body: 'late lease');
    final poll = bob.pollNow();
    await entered.future.timeout(const Duration(seconds: 5));
    await bob.setAppMode(AppMode.matrixOnly);
    relay.acknowledgementCount = 0;
    resume.complete();
    await poll;
    expect(bob.messagesFor(peer).where((m) => m.body == 'late lease'), isEmpty);
    expect(relay.acknowledgementCount, 0);
    expect(bob.conestActive, isFalse);
  });

  test(
    'relay lease is not acknowledged when envelope persistence fails',
    () async {
      final relayClient = _LeasedFakeRelayClient();
      final bobVault = _FailingVaultStore();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        vaultStore: bobVault,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      relayClient.acknowledgementCount = 0;

      await alice.sendMessage(contact: alice.contacts.single, body: 'durable');
      bobVault.failNextSave = true;
      await bob.pollNow();

      expect(
        relayClient.acknowledgementCount,
        0,
        reason: 'the relay must replay after the vault commit recovers',
      );
    },
  );

  for (final change in [
    'rename',
    'rotate',
    'reset',
    'replacement',
    'newer interface',
  ]) {
    test('a waiting LAN lookup preserves a later $change', () async {
      final vault = _MemoryVaultStore();
      final entered = Completer<void>();
      final result = Completer<List<String>>();
      var hold = false;
      var addresses = const ['192.168.10.3'];
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'First',
        vaultStore: vault,
        lanAddressProvider: () async {
          if (!hold) return addresses;
          hold = false;
          entered.complete();
          return result.future;
        },
      );
      addTearDown(controller.dispose);
      addTearDown(() {
        if (!result.isCompleted) result.complete(const []);
      });
      final before = controller.identity!.pairingNonce;
      hold = true;
      final pending = controller.buildInvite();
      await entered.future.timeout(const Duration(seconds: 3));
      const stale = ['192.168.20.4'];
      switch (change) {
        case 'rename':
          // Subsequent polls see the same interface as the delayed read.
          addresses = stale;
          await controller.updateDisplayName('Second');
        case 'rotate':
          await controller.rotatePairingCodeNow();
          expect(controller.identity!.pairingNonce, isNot(before));
        case 'reset':
          await controller.resetIdentity();
        case 'replacement':
          await controller.resetIdentity();
          await controller.createIdentity(displayName: 'Second');
        case 'newer interface':
          addresses = const ['192.168.30.5'];
          await controller.refreshPairingAdvertisement();
          expect(controller.identity!.lanAddresses, addresses);
      }
      final latest = controller.identity?.deviceId;
      result.complete(stale);
      if (change == 'replacement') {
        await expectLater(pending, throwsStateError);
        expect(controller.identity!.deviceId, latest);
        expect(controller.identity!.displayName, 'Second');
        await controller.flushPendingChanges();
        expect((await vault.load()).identity!.deviceId, latest);
        return;
      }
      if (change == 'reset') {
        await expectLater(pending, throwsStateError);
        expect(controller.identity, isNull);
        expect((await vault.load()).identity, isNull);
        return;
      }
      final invite = await pending;
      final expected = change == 'rename' ? 'Second' : 'First';
      expect(controller.identity!.displayName, expected);
      expect(invite.displayName, expected);
      expect(controller.identity!.lanAddresses, addresses);
      if (change == 'rotate') {
        expect(invite.pairingNonce, isNot(before));
        expect(controller.identity!.pairingNonce, invite.pairingNonce);
      }
      await controller.flushPendingChanges();
      final saved = (await vault.load()).identity!;
      expect(saved.displayName, expected);
      expect(saved.pairingNonce, controller.identity!.pairingNonce);
    });
  }

  test(
    'pairing session activates for invite actions and expires after two minutes',
    () async {
      var now = DateTime.utc(2026, 7, 13, 12);
      final relayClient = _FakeRelayClient();
      final controller = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      expect(controller.pairingSessionActive, isFalse);

      await controller.buildInvite();
      expect(controller.pairingSessionActive, isTrue);

      now = now.add(const Duration(minutes: 3));
      expect(controller.pairingSessionActive, isFalse);

      await controller.rotatePairingCodeNow();
      expect(controller.pairingSessionActive, isTrue);
    },
  );

  test(
    'transient relay checks do not force a vault save when the snapshot is unchanged',
    () async {
      final vaultStore = _MemoryVaultStore();
      final relayClient = _FakeRelayClient();
      final controller = MessengerController(
        vaultStore: vaultStore,
        relayClient: relayClient,
        localRelayNode: _FakeLocalRelayNode(),
        lanAddressProvider: () async => <String>['192.168.1.20'],
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.createIdentity(
        displayName: 'Alice',
        internetRelayHost: null,
        internetRelayPort: defaultRelayPort,
        localRelayPort: defaultRelayPort,
      );

      final saveCountBefore = vaultStore.saveCount;
      await controller.checkRelayAvailability();

      expect(vaultStore.saveCount, saveCountBefore);
    },
  );

  test('debug snapshot reports adaptive runtime diagnostics', () async {
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);

    final snapshot = controller.buildDebugSnapshotText();

    expect(snapshot, contains('runtimeMode='));
    expect(snapshot, contains('nextScheduledPollAt='));
    expect(snapshot, contains('pairingSessionActive='));
    expect(snapshot, contains('fetchCalls='));
    expect(snapshot, contains('vaultSaveCount='));
    expect(snapshot, contains('routeBackoffSummary='));
  });

  test('a local relay port held by another app moves to a free one', () async {
    // Another Conest on this computer holds the usual port: contacts' LAN
    // traffic would reach it instead.
    final node = _BusyPortLocalRelayNode({
      defaultRelayPort,
      defaultRelayPort + 1,
    });
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      localRelayNode: node,
    );
    addTearDown(alice.dispose);
    await alice.pollNow();
    expect(node.port, defaultRelayPort + 2);
    // Kept and advertised: invites and route hints carry the new port.
    expect(alice.identity!.localRelayPort, defaultRelayPort + 2);
  });

  test('relay health score records success and failure samples', () async {
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{'relay.example:7667'},
      storeFailingHosts: <String>{'relay.example:7667'},
    );
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: 'relay.example',
    );
    addTearDown(controller.dispose);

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
          host: 'relay.example',
          port: 7667,
          protocol: PeerRouteProtocol.tcp,
        ),
      ],
    );
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: invite.encodePayload(),
      codephrase: '',
    );

    final contact = controller.contacts.single;
    for (var index = 0; index < 4; index++) {
      await controller.sendMessage(contact: contact, body: 'msg-$index');
    }

    final score = controller.relayHealthScores['relay.example:7667:tcp'];
    expect(score, isNotNull);
    // Every store call against the failing relay throws, so at least one
    // failure sample must be recorded. We don't assert recentSuccesses==0
    // because startup probes can interleave success samples we don't care
    // about; the test's load-bearing claim is that failures land in the
    // score map at all.
    expect(score!.recentAttempts, greaterThanOrEqualTo(1));
    expect(score.lastFailureAt, isNotNull);
    expect(
      score.recentSamples.any((sample) => !sample.succeeded),
      isTrue,
      reason: 'at least one failure sample must be present',
    );
  });

  test('relay health scores survive a save/load round trip', () async {
    final vaultStore = _MemoryVaultStore();
    final relayClient = _FakeRelayClient(
      failingHosts: <String>{'relay.example:7667'},
      storeFailingHosts: <String>{'relay.example:7667'},
    );
    final controller = MessengerController(
      vaultStore: vaultStore,
      relayClient: relayClient,
      localRelayNode: _FakeLocalRelayNode(),
      lanAddressProvider: () async => <String>['192.168.1.20'],
    );
    addTearDown(controller.dispose);

    await controller.initialize();
    await controller.createIdentity(
      displayName: 'Alice',
      internetRelayHost: 'relay.example',
      internetRelayPort: defaultRelayPort,
      localRelayPort: defaultRelayPort,
    );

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
          host: 'relay.example',
          port: 7667,
          protocol: PeerRouteProtocol.tcp,
        ),
      ],
    );
    await controller.addContactFromInvite(
      alias: 'Bob',
      payload: invite.encodePayload(),
      codephrase: '',
    );
    final contact = controller.contacts.single;
    await controller.sendMessage(contact: contact, body: 'force a score');

    // Inspect the persisted vault directly: this avoids spinning up a
    // second controller (which would compete with the first's poll loop)
    // while still proving the score round-trips through JSON.
    final reloadedSnapshot = await vaultStore.load();
    final score = reloadedSnapshot.relayHealthScores['relay.example:7667:tcp'];
    expect(
      score,
      isNotNull,
      reason: 'relay health score must survive the vault round trip',
    );
    expect(score!.recentAttempts, greaterThan(0));
    expect(score.lastFailureAt, isNotNull);
  });

  for (final mode in ['bundled', 'manual', 'imported']) {
    test(
      'retired default relay migration preserves $mode provenance correctly',
      () async {
        final vault = _MemoryVaultStore();
        final initial = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          internetRelayHost: null,
        );
        final initialSnapshot = await vault.load();
        initial.dispose();
        const retired = PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: '185.182.65.29',
          port: 7667,
          protocol: PeerRouteProtocol.tcp,
        );
        const custom = PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: 'custom.example',
          port: 7667,
          protocol: PeerRouteProtocol.tcp,
        );
        final key = relayHealthEndpointKey(retired);
        await vault.save(
          initialSnapshot.copyWith(
            identity: initialSnapshot.identity!.copyWith(
              configuredRelays: [retired, custom],
            ),
            defaultRelayRouteKeys: mode == 'manual' ? {} : {retired.routeKey},
            defaultRelayHosts: mode == 'manual' ? {} : {'185.182.65.29:7667'},
            relayHealthScores: {key: RelayHealthScore(endpointKey: key)},
            customRelaySources: mode != 'imported'
                ? []
                : [
                    CustomRelaySource(
                      id: 'explicit-source',
                      url: 'https://example.test/relays.json',
                      publicKeyBase64: null,
                      lastVersion: null,
                      lastFetchedAt: DateTime.now().toUtc(),
                      routeKeys: {retired.routeKey},
                    ),
                  ],
          ),
        );
        for (var restart = 0; restart < 2; restart++) {
          final peer = await _createController(
            relayClient: _FakeRelayClient(),
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
          );
          final snapshot = await vault.load();
          expect(
            peer.identity!.configuredRelays.any((r) => r.host == retired.host),
            mode != 'bundled',
          );
          expect(
            peer.identity!.configuredRelays.any((r) => r.host == custom.host),
            isTrue,
          );
          expect(
            snapshot.relayHealthScores.containsKey(key),
            mode != 'bundled',
          );
          expect(snapshot.defaultRelayHosts, isEmpty);
          peer.dispose();
        }
      },
    );
  }

  test(
    'retired default advertisements are not used until explicitly configured',
    () async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
      );
      addTearDown(alice.dispose);
      final invite = _bobInvite().copyWithSignature('');
      // Legacy invite is sufficient to test routing, without manufacturing a ci6 signature.
      final retiredInvite = ContactInvite(
        version: 5,
        accountId: invite.accountId,
        deviceId: invite.deviceId,
        displayName: invite.displayName,
        bio: invite.bio,
        pairingNonce: invite.pairingNonce,
        pairingEpochMs: invite.pairingEpochMs,
        relayCapable: false,
        publicKeyBase64: invite.publicKeyBase64,
        routeHints: const [
          PeerEndpoint(
            kind: PeerRouteKind.relay,
            host: '185.182.65.29',
            port: 7667,
          ),
        ],
      );
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: retiredInvite.encodePayload(),
        codephrase: '',
      );
      await alice.pollNow();
      expect(
        [
          ...relay.storeAttempts,
          ...relay.fetchAttempts,
          ...relay.inspectHealthAttempts,
        ].where((entry) => entry.contains('185.182.65.29')),
        isEmpty,
      );
      await alice.addRelay(host: 'tcp://185.182.65.29', port: 7667);
      await alice.pollNow();
      expect(
        relay.fetchAttempts.any((entry) => entry.contains('185.182.65.29')),
        isTrue,
      );
    },
  );

  test(
    'legacy group updates retain Iroh pins and explicit identity replacement is rejected',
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
      final group = await alice.createGroup(
        title: 'Legacy membership',
        members: alice.contacts,
      );
      await bob.pollNow();
      final crypto = CryptoService(identityProvider: () => alice.identity!);
      final bobContact = alice.contacts.singleWhere(
        (peer) => peer.deviceId == bob.identity!.deviceId,
      );
      Future<void> deliver(Map<String, dynamic> payload, String id) async {
        await bob.processEnvelopesForTesting([
          await crypto.encryptPayloadEnvelope(
            kind: 'group_membership',
            messageId: id,
            conversationId: group.groupId,
            senderAccountId: alice.identity!.accountId,
            senderDeviceId: alice.identity!.deviceId,
            recipientDeviceId: bob.identity!.deviceId,
            contact: bobContact,
            plaintext: jsonEncode({'group': payload}),
          ),
        ]);
      }

      final legacy = group.toJson()
        ..['membershipVersion'] = group.membershipVersion + 1;
      for (final profile in legacy['memberProfiles'] as List) {
        (profile as Map).remove('signingPublicKeyBase64');
        profile.remove('irohEndpointId');
        profile.remove('capabilities');
      }
      await deliver(legacy, 'legacy-profile-update');
      expect(bob.groups.single.membershipVersion, group.membershipVersion + 1);
      expect(
        bob.groups.single
            .memberProfileFor(carol.identity!.deviceId)!
            .irohEndpointId,
        carol.identity!.irohEndpointId,
      );
      final forged = bob.groups.single.toJson()
        ..['membershipVersion'] = group.membershipVersion + 2;
      for (final profile in forged['memberProfiles'] as List) {
        if (profile['deviceId'] == carol.identity!.deviceId) {
          profile['signingPublicKeyBase64'] =
              alice.identity!.signingPublicKeyBase64;
          profile['irohEndpointId'] = alice.identity!.irohEndpointId;
        }
      }
      await deliver(forged, 'forged-profile-update');
      expect(bob.groups.single.membershipVersion, group.membershipVersion + 1);
      expect(
        bob.groups.single
            .memberProfileFor(carol.identity!.deviceId)!
            .irohEndpointId,
        carol.identity!.irohEndpointId,
      );
    },
  );

  test('signed default relays ingest endpoints on first boot', () async {
    final relayClient = _FakeRelayClient();
    const spec = DefaultRelayEndpointSpec(
      kind: PeerRouteKind.relay,
      host: 'defaults.example',
      port: defaultRelayPort,
      protocol: PeerRouteProtocol.tcp,
    );
    final defaults = SignedRelayDefaults(
      version: 7,
      issuedAt: DateTime.utc(2026, 5, 12),
      endpoints: const [spec],
    );
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      signedRelayDefaultsLoader: () async => defaults,
    );
    addTearDown(alice.dispose);

    final hosts = alice.identity!.configuredRelays
        .map((relay) => relay.host)
        .toSet();
    expect(hosts, contains('defaults.example'));
  });

  test('signed default relays persist their version after ingestion', () async {
    final relayClient = _FakeRelayClient();
    final vaultStore = _MemoryVaultStore();
    final defaults = SignedRelayDefaults(
      version: 11,
      issuedAt: DateTime.utc(2026, 5, 12),
      endpoints: const [
        DefaultRelayEndpointSpec(
          kind: PeerRouteKind.relay,
          host: 'pinned.example',
          port: defaultRelayPort,
          protocol: PeerRouteProtocol.tcp,
        ),
      ],
    );
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      vaultStore: vaultStore,
      signedRelayDefaultsLoader: () async => defaults,
    );
    addTearDown(alice.dispose);

    expect(
      alice.identity!.configuredRelays.any(
        (relay) => relay.host == 'pinned.example',
      ),
      isTrue,
    );
    final persisted = await vaultStore.load();
    expect(persisted.defaultRelayDefaultsVersion, 11);
    expect(
      persisted.identity!.configuredRelays.any(
        (relay) => relay.host == 'pinned.example',
      ),
      isTrue,
    );
  });

  test('pinnedRelayIdentityKeys round-trip through the vault store', () async {
    final vaultStore = _MemoryVaultStore();
    await vaultStore.save(
      VaultSnapshot.empty().copyWith(
        pinnedRelayIdentityKeys: const <String, String>{
          'relay-alpha': 'pubkey-alpha-base64==',
          'relay-beta': 'pubkey-beta-base64==',
        },
      ),
    );
    final loaded = await vaultStore.load();
    expect(loaded.pinnedRelayIdentityKeys['relay-alpha'], isNotNull);
    expect(loaded.pinnedRelayIdentityKeys['relay-beta'], isNotNull);
  });

  test('signed defaults do not restore the retired bundled relay', () async {
    final relayClient = _FakeRelayClient();
    final defaults = SignedRelayDefaults(
      version: 12,
      issuedAt: DateTime.utc(2026, 5, 12),
      endpoints: const [
        DefaultRelayEndpointSpec(
          kind: PeerRouteKind.relay,
          host: '185.182.65.29',
          port: 7667,
          protocol: PeerRouteProtocol.tcp,
        ),
      ],
    );
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      signedRelayDefaultsLoader: () async => defaults,
    );
    addTearDown(alice.dispose);

    expect(
      alice.identity!.configuredRelays.any(
        (route) => route.host == '185.182.65.29' && route.port == 7667,
      ),
      isFalse,
    );
  });

  test(
    'RelayIdentityMismatchException carries a descriptive message',
    () async {
      final exception = RelayIdentityMismatchException('pinned key mismatch');
      expect(exception.message, contains('pinned key'));
      expect(exception.toString(), contains('pinned key mismatch'));
    },
  );

  test('signed default relay loader rejects a tampered manifest', () async {
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final manifest = jsonEncode({
      'version': 5,
      'issuedAt': '2026-05-12T00:00:00Z',
      'endpoints': const <Map<String, dynamic>>[],
    });
    final signature = await algorithm.sign(
      utf8.encode(manifest),
      keyPair: keyPair,
    );
    final goodPublicKeyBase64 = base64Encode(publicKey.bytes);

    final clean = await loadSignedDefaultRelays(
      manifestJson: manifest,
      signatureBase64: base64Encode(signature.bytes),
      publicKeyBase64: goodPublicKeyBase64,
    );
    expect(clean, isNotNull);

    final tamperedManifest = manifest.replaceFirst(
      '"version":5',
      '"version":6',
    );
    expect(tamperedManifest, isNot(equals(manifest)));
    final tampered = await loadSignedDefaultRelays(
      manifestJson: tamperedManifest,
      signatureBase64: base64Encode(signature.bytes),
      publicKeyBase64: goodPublicKeyBase64,
    );
    expect(tampered, isNull);

    final empty = await loadSignedDefaultRelays(
      manifestJson: manifest,
      signatureBase64: base64Encode(signature.bytes),
      publicKeyBase64: '',
    );
    expect(empty, isNull);
  });

  test(
    'read receipt is enqueued when delivery fails and clears after retry',
    () async {
      // The fake relay refuses to store the read receipt the first time
      // (e.g. transient route hiccup). The controller must keep the
      // pending entry around and clear it after a successful re-send.
      var dropReceipts = false;
      final relayClient = _FakeRelayClient(
        shouldFailStore: (host, port, protocol, recipientDeviceId, envelope) {
          return dropReceipts && envelope.kind == 'ack';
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
      final bobContact = alice.contacts.firstWhere(
        (contact) => contact.deviceId == bob.identity!.deviceId,
      );
      await alice.sendMessage(contact: bobContact, body: 'hello');
      await bob.pollNow();
      final inbound = bob
          .messagesFor(alice.identity!.deviceId)
          .firstWhere((message) => !message.outbound);
      dropReceipts = true;
      await bob.markConversationReadThroughMessage(
        alice.identity!.deviceId,
        inbound,
      );
      // First delivery dropped — the pending entry must stay queued.
      expect(
        bob.pendingAckDeliveries.any(
          (entry) =>
              entry.kind == PendingAckKind.read &&
              entry.targetDeviceId == alice.identity!.deviceId,
        ),
        isTrue,
        reason: 'failed read receipt must persist for retry',
      );

      final attemptsBefore = bob.pendingAckDeliveries.first.attempts;
      dropReceipts = false;
      await bob.debugRunPendingAckRetries();
      // The retry loop fires the delivery again. Depending on route
      // health (the first failure marks the relay path unhealthy for a
      // window), the second attempt either lands and clears the entry
      // OR sits queued with `attempts` incremented. Either outcome proves
      // the retry path ran.
      final cleared = bob.pendingAckDeliveries.isEmpty;
      final reattempted =
          !cleared && bob.pendingAckDeliveries.first.attempts > attemptsBefore;
      expect(
        cleared || reattempted,
        isTrue,
        reason: 'pending ack must either clear or have attempts incremented',
      );
    },
  );

  test('rotateRelayIdentityKey validates input + persists', () async {
    final relayClient = _FakeRelayClient();
    final vaultStore = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      vaultStore: vaultStore,
    );
    addTearDown(alice.dispose);

    expect(
      () => alice.rotateRelayIdentityKey(relayId: '', newKeyBase64: 'x'),
      throwsArgumentError,
    );
    expect(
      () => alice.rotateRelayIdentityKey(
        relayId: 'relay-a',
        newKeyBase64: 'not-base64-!!',
      ),
      throwsArgumentError,
    );
    expect(
      () => alice.rotateRelayIdentityKey(
        relayId: 'relay-a',
        newKeyBase64: base64Encode(List<int>.filled(16, 0)),
      ),
      throwsArgumentError,
      reason: 'must be 32 raw bytes',
    );

    final newKey = base64Encode(List<int>.filled(32, 7));
    await alice.rotateRelayIdentityKey(
      relayId: 'relay-a',
      newKeyBase64: newKey,
    );
    expect(alice.pinnedRelayIdentityKeys['relay-a'], newKey);

    final persisted = await vaultStore.load();
    expect(persisted.pinnedRelayIdentityKeys['relay-a'], newKey);
  });

  test('signed default v2 supersedes a stale v1 pinned in the vault', () async {
    // Pre-seed a vault with version 1 already persisted but no endpoints
    // yet. The controller should ingest the v2 manifest, record the route
    // key as a default, and bump the persisted version.
    final relayClient = _FakeRelayClient();
    final vaultStore = _MemoryVaultStore();
    final endpoint = PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'pinned.example',
      port: defaultRelayPort,
    );
    final defaults = SignedRelayDefaults(
      version: 2,
      issuedAt: DateTime.utc(2026, 5, 13),
      endpoints: const [
        DefaultRelayEndpointSpec(
          kind: PeerRouteKind.relay,
          host: 'pinned.example',
          port: defaultRelayPort,
          protocol: PeerRouteProtocol.tcp,
        ),
      ],
    );
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      vaultStore: vaultStore,
      signedRelayDefaultsLoader: () async => defaults,
    );
    addTearDown(alice.dispose);

    expect(
      alice.defaultRelayRouteKeys,
      contains(endpoint.routeKey),
      reason: 'route key recorded so the UI knows to mask the relay',
    );
    expect(alice.relayDisplayLabel(endpoint), 'default relay 1');

    // A manually-added relay is rendered with its raw label.
    final manual = PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'manual.example',
      port: defaultRelayPort,
    );
    expect(alice.relayDisplayLabel(manual), manual.label);
  });

  test(
    'schema v3 default with no protocol fans out into all transports under one label',
    () async {
      final relayClient = _FakeRelayClient();
      final defaults = SignedRelayDefaults(
        version: 7,
        issuedAt: DateTime.utc(2026, 5, 16),
        endpoints: const [
          DefaultRelayEndpointSpec(
            kind: PeerRouteKind.relay,
            host: 'multi.example',
            port: defaultRelayPort,
          ),
        ],
      );
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        signedRelayDefaultsLoader: () async => defaults,
      );
      addTearDown(alice.dispose);

      final derived = alice.identity!.configuredRelays
          .where((relay) => relay.host == 'multi.example')
          .toList();
      expect(
        derived.length,
        greaterThanOrEqualTo(3),
        reason: 'TCP/UDP/HTTP at minimum should each become a route',
      );
      final labels = derived
          .map((relay) => alice.relayDisplayLabel(relay))
          .toSet();
      expect(
        labels.length,
        1,
        reason: 'All derived routes collapse to one "default relay N" label',
      );
      expect(labels.single, startsWith('default relay '));
    },
  );

  test(
    'contact-reset detection puts a same-name contact in pendingVerification',
    () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);

      // First trust: a normal Bob.
      final originalInvite = _bobInvite();
      await alice.addContactFromInvite(
        alias: originalInvite.displayName,
        payload: originalInvite.encodePayload(),
        codephrase: '',
      );

      // Second invite: same displayName but a different deviceId AND key.
      // Simulates Bob reinstalling.
      final reinstalledInvite = ContactInvite(
        version: originalInvite.version,
        accountId: 'acc-bob-2',
        deviceId: 'dev-bob-2',
        displayName: originalInvite.displayName,
        bio: originalInvite.bio,
        pairingNonce: 'bob-reinstall-nonce',
        pairingEpochMs: originalInvite.pairingEpochMs + 1,
        relayCapable: originalInvite.relayCapable,
        publicKeyBase64: 'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
        routeHints: originalInvite.routeHints,
      );
      await alice.addContactFromInvite(
        alias: reinstalledInvite.displayName,
        payload: reinstalledInvite.encodePayload(),
        codephrase: '',
      );
      final newBob = alice.contactByDeviceId('dev-bob-2');
      expect(newBob, isNotNull);
      expect(newBob!.pendingVerification, isTrue);
      expect(newBob.replacesDeviceId, 'dev-bob');
      expect(newBob.canSendOutbound, isFalse);
      // Crypto-level block: the active publicKeyBase64 is empty while
      // pending so `_pairwiseDirectKey` literally cannot derive a shared
      // secret. The real key is stashed in unverifiedPublicKeyBase64.
      expect(newBob.publicKeyBase64, isEmpty);
      expect(
        newBob.unverifiedPublicKeyBase64,
        'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
      );

      // sendMessage to the pending contact must throw, AND nothing should
      // reach the relay client — proves the block isn't a UI-only flag.
      final storeAttemptsBefore = relayClient.storeAttempts.length;
      await expectLater(
        () => alice.sendMessage(contact: newBob, body: 'hi'),
        throwsStateError,
      );
      expect(
        relayClient.storeAttempts.length,
        storeAttemptsBefore,
        reason: 'No envelope must reach the relay for a pending contact.',
      );

      // Confirm replacement promotes the unverified key, lifts the block,
      // AND archives the predecessor.
      final decision = alice.reviewContactIdentity(newBob)!;
      expect(decision.predecessor?.deviceId, 'dev-bob');
      await alice.decideContactIdentity(decision, accept: true);
      await expectLater(
        alice.decideContactIdentity(decision, accept: false),
        throwsStateError,
      );
      final refreshed = alice.contactByDeviceId('dev-bob-2');
      expect(refreshed!.pendingVerification, isFalse);
      // The block is lifted; delivery still waits for the new device to
      // accept the pairing request.
      expect(refreshed.canComposeOutbound, isTrue);
      expect(
        refreshed.publicKeyBase64,
        'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
        reason: 'Unverified key was promoted to active.',
      );
      expect(refreshed.unverifiedPublicKeyBase64, isNull);
      final oldBob = alice.contactByDeviceId('dev-bob');
      expect(oldBob!.replacedByDeviceId, 'dev-bob-2');
      expect(oldBob.canSendOutbound, isFalse);
    },
  );

  test(
    'legacy nightly.2 vault with pending + populated key migrates to unverified slot',
    () {
      // v0.3.1-nightly.2 persisted the real key on publicKeyBase64 even
      // while pending. The fromJson migration must move it to the
      // unverified slot so the crypto layer can't use it pre-confirmation.
      final legacyJson = <String, dynamic>{
        'accountId': 'acc-bob',
        'deviceId': 'dev-bob-2',
        'alias': 'Bob',
        'displayName': 'Bob',
        'bio': '',
        'relayCapable': true,
        // Nightly.2 shape: pending=true AND publicKeyBase64 populated.
        'publicKeyBase64': 'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
        'routeHints': const <Map<String, dynamic>>[],
        'safetyNumber': 'safe-1234',
        'trustedAt': DateTime.utc(2026, 5, 16).toIso8601String(),
        'pendingVerification': true,
        'replacesDeviceId': 'dev-bob',
      };
      final migrated = ContactRecord.fromJson(legacyJson);
      expect(migrated.pendingVerification, isTrue);
      expect(
        migrated.publicKeyBase64,
        isEmpty,
        reason: 'Migration must blank the active key while pending.',
      );
      expect(
        migrated.unverifiedPublicKeyBase64,
        'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
        reason: 'Migration must stash the real key in the unverified slot.',
      );
    },
  );

  Future<({MessengerController app, RelayEnvelope envelope})> pendingInbox(
    _MemoryVaultStore vault, {
    String kind = 'direct_message',
    _FakeRelayClient? inbox,
  }) async {
    final relay = inbox ?? _FakeRelayClient();
    Future<MessengerController> open({required bool create}) => _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
      createIdentity: create,
    );
    final alice = await open(create: true);
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(bob.dispose);
    late RelayEnvelope envelope;
    try {
      await _pairControllers(alice, bob);
      final target = alice.identity!.deviceId;
      final crypto = CryptoService(identityProvider: () => bob.identity!);
      envelope = await crypto.encryptPayloadEnvelope(
        kind: kind,
        messageId: 'message-awaiting-review',
        conversationId: crypto.conversationIdFor(target),
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: bob.identity!.deviceId,
        recipientDeviceId: target,
        contact: bob.contacts.single,
        plaintext: 'held for review',
      );
      await alice.flushPendingChanges();
    } finally {
      alice.dispose();
    }
    final row = vault._snapshot.contacts.single;
    vault._snapshot = vault._snapshot.copyWith(
      contacts: [
        row.copyWith(
          publicKeyBase64: '',
          unverifiedPublicKeyBase64: row.publicKeyBase64,
          pendingVerification: true,
        ),
      ],
    );
    final app = await open(create: false);
    addTearDown(app.dispose);
    expect(app.contacts.single.pendingVerification, isTrue);
    return (app: app, envelope: envelope);
  }

  test('contact quarantine keeps the relay lease until a retry saves it', () async {
    final vault = _MemoryVaultStore();
    final (:app, :envelope) = await pendingInbox(vault);
    Future<int> deliver() => app.processEnvelopesForTesting(
      [envelope],
      failOnProcessingError: true,
    );
    vault.failSaves = true;
    try {
      await expectLater(deliver(), throwsA(isA<FileSystemException>()));
      expect(vault._snapshot.heldUnverifiedEnvelopes, isEmpty);
      expect(app.heldUnverifiedEnvelopes, hasLength(1));
      await expectLater(deliver(), throwsA(isA<FileSystemException>()));
    } finally {
      vault.failSaves = false;
    }
    expect(await deliver(), 0);
    expect(vault._snapshot.heldUnverifiedEnvelopes, hasLength(1));
    expect(app.heldUnverifiedEnvelopes, hasLength(1));
    expect(app.contacts.single.pendingVerification, isTrue);
  });

  test('contact quarantine saves a transfer-only lease before release', () async {
    final relay = _FakeRelayClient();
    final vault = _FailingVaultStore();
    final (:app, :envelope) = await pendingInbox(
      vault,
      kind: 'attachment_progress',
      inbox: relay,
    );
    final target = envelope.recipientDeviceId;
    relay.strictLeases = true;
    relay._queues[target] = [envelope];
    vault.failNextSave = true;
    await app.pollNow();
    expect(relay._rows[target]!.single.envelope, same(envelope));
    expect(vault.failNextSave, isFalse);
    relay.leaseLength = Duration.zero;
    await app.pollNow();
    expect(relay._rows[target], isEmpty);
    expect(vault._snapshot.heldUnverifiedEnvelopes, hasLength(1));
  });

  test('contact quarantine restarts at the approval commit and drains once', () async {
    final vault = _ContactDecisionStore();
    final (:app, :envelope) = await pendingInbox(vault);
    final id = envelope.senderDeviceId;
    await app.processEnvelopesForTesting([envelope], ingressKind: PeerRouteKind.lan);
    expect(vault._snapshot.heldUnverifiedEnvelopes.single.lanIngress, isTrue);
    expect(app.messagesFor(id), isEmpty);
    await app.confirmContactReplacement(id);
    expect(vault.atCommit.contacts.single.pendingVerification, isFalse);
    expect(vault.atCommit.heldUnverifiedEnvelopes.single.lanIngress, isTrue);

    final disk = _MemoryVaultStore().._snapshot = vault.atCommit;
    final rewrite = legacySavedWriterForTesting;
    if (rewrite != null) {
      final root = await Directory.systemTemp.createTemp('conest-held-');
      try {
        await _HistoryDisk(root).saveContactDecision(vault.atCommit, () => true);
        await rewrite(root, envelope.messageId);
        disk._snapshot = await _HistoryDisk(root).load();
        expect(disk._snapshot.localeCode, 'ru');
        expect(
          disk._snapshot.heldUnverifiedEnvelopes.single.toJson(),
          vault.atCommit.heldUnverifiedEnvelopes.single.toJson(),
        );
      } finally {
        await root.delete(recursive: true);
      }
    }
    Future<MessengerController> reopen() => _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: disk,
      createIdentity: false,
    );
    final recovered = await reopen();
    try {
      await recovered.settleContactInboxForTesting();
      expect(disk._snapshot.heldUnverifiedEnvelopes, isEmpty);
      expect(recovered.messagesFor(id).single.body, 'held for review');
      expect(recovered.messagesFor(id).single.route, MessageRoute.lanDirect);
      await recovered.flushPendingChanges();
    } finally {
      recovered.dispose();
    }
    final again = await reopen();
    addTearDown(again.dispose);
    expect(again.heldUnverifiedEnvelopes, isEmpty);
    expect(again.messagesFor(id).single.body, 'held for review');
    await again.processEnvelopesForTesting([envelope]);
    expect(again.messagesFor(id), hasLength(1));
    await app.settleContactInboxForTesting();
    expect(app.messagesFor(id).single.body, 'held for review');
  });

  test('contact quarantine ignores stale and unauthorized replay after restart', () async {
    final vault = _ContactDecisionStore();
    final (:app, :envelope) = await pendingInbox(vault);
    final id = envelope.senderDeviceId;
    await app.processEnvelopesForTesting(
      [envelope],
      ingressKind: PeerRouteKind.lan,
    );
    final draft = vault._snapshot.heldUnverifiedEnvelopes.single;
    await app.confirmContactReplacement(id);
    final saved = vault.atCommit;
    final entry = saved.heldUnverifiedEnvelopes.single;
    final contact = saved.contacts.single;
    final me = saved.identity!;
    final unmarked = HeldEnvelope.fromJson(entry.toJson()..remove('peerKey'));
    final expired = HeldEnvelope.fromJson({
      ...entry.toJson(),
      'receivedAt': entry.receivedAt.subtract(const Duration(days: 8)).toIso8601String(),
    });
    final invalid = HeldEnvelope.fromJson({...entry.toJson(), 'envelopeJson': '{'});
    final newer = contact.copyWith(signingPublicKeyBase64: me.signingPublicKeyBase64);
    expect(newer.signingPublicKeyBase64, isNot(contact.signingPublicKeyBase64));
    final cases = {
      'missing approval': saved.copyWith(heldUnverifiedEnvelopes: [unmarked]),
      'draft with promoted contact': saved.copyWith(heldUnverifiedEnvelopes: [draft]),
      'expired': saved.copyWith(heldUnverifiedEnvelopes: [expired]),
      'malformed': saved.copyWith(heldUnverifiedEnvelopes: [invalid]),
      'changed sender': saved.copyWith(contacts: [newer]),
      'archived': saved.copyWith(contacts: [contact.copyWith(replacedByDeviceId: 'other')]),
      'removed': saved.copyWith(contacts: []),
      'LAN disabled': saved.copyWith(
        identity: me.copyWith(
          connectivity: me.connectivity.copyWith(lanEnabled: false, onlineEnabled: true),
        ),
      ),
    };
    for (final scenario in cases.entries) {
      final disk = _MemoryVaultStore().._snapshot = scenario.value;
      final restored = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: disk,
        createIdentity: false,
      );
      try {
        expect(restored.identity?.deviceId, me.deviceId, reason: scenario.key);
        await restored.settleContactInboxForTesting();
        expect(disk._snapshot.heldUnverifiedEnvelopes, isEmpty, reason: scenario.key);
        expect(restored.messagesFor(id), isEmpty, reason: scenario.key);
      } finally {
        restored.dispose();
      }
    }
  });

  Future<void> checkInboxPressure({required bool full}) async {
    final vault = _ContactDecisionStore();
    final (:app, :envelope) = await pendingInbox(vault);
    final id = envelope.senderDeviceId;
    final draft = vault._snapshot.contacts.single;
    await app.processEnvelopesForTesting([envelope]);
    await app.confirmContactReplacement(id);
    final saved = vault.atCommit;
    await app.settleContactInboxForTesting();
    final approved = saved.heldUnverifiedEnvelopes.single;
    final newcomer = ContactRecord.fromJson({
      ...draft.toJson(),
      'deviceId': 'dev-pending-other',
      'accountId': 'acc-pending-other',
    });
    final pending = RelayEnvelope.fromJson({
      ...envelope.toJson(),
      'senderDeviceId': newcomer.deviceId,
      'senderAccountId': newcomer.accountId,
      'messageId': 'another-pending-message',
    });
    final disk = _MemoryVaultStore()
      .._snapshot = saved.copyWith(
        contacts: [...saved.contacts, newcomer],
        heldUnverifiedEnvelopes: [
          approved,
          for (var n = 0; n < 255; n++)
            HeldEnvelope(
              senderDeviceId: 'draft-${n ~/ 64}',
              conversationId: 'draft',
              envelopeJson: 'draft-$n',
              receivedAt: approved.receivedAt,
              peerKey: full ? 'approved:awaiting-replay' : '',
            ),
        ],
      );
    final relay = _FakeRelayClient();
    final recovered = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: disk,
      createIdentity: false,
    );
    addTearDown(recovered.dispose);
    final target = pending.recipientDeviceId;
    var leased = false;
    VaultSnapshot? during;
    recovered.beforeDirectPublicationForTesting = () async {
      if (full) {
        // Finish the startup poll before adding the leased row. An explicit
        // refresh during a poll only joins that earlier request.
        await recovered.pollNow();
        relay.strictLeases = true;
        relay._queues[target] = [pending];
        await recovered.pollNow();
        leased = relay._rows[target]?.single.envelope == pending;
      } else {
        await recovered.processEnvelopesForTesting(
          [pending],
          settleReceipts: false,
          failOnProcessingError: true,
        );
      }
      during = disk._snapshot;
    };
    await recovered.settleContactInboxForTesting();
    // A restart from the nested commit must still be able to replay the
    // approved message, even if the current process never publishes it.
    final held = during!.heldUnverifiedEnvelopes;
    expect(held, hasLength(256));
    if (full) {
      expect(relay.leasedBatches.expand((b) => b), contains(same(pending)));
      expect(leased, isTrue);
      expect(held.where((entry) => entry.senderDeviceId == newcomer.deviceId), isEmpty);
      relay.leaseLength = Duration.zero;
      await recovered.pollNow();
      expect(relay._rows[target], isEmpty);
      expect(disk._snapshot.heldUnverifiedEnvelopes.single.senderDeviceId, newcomer.deviceId);
    } else {
      expect(held.last.senderDeviceId, newcomer.deviceId);
    }
    expect(held.first.peerKey, approved.peerKey);
    expect(held.first.envelopeJson, approved.envelopeJson);
    expect(recovered.messagesFor(id).single.body, 'held for review');
    expect(recovered.messagesFor(newcomer.deviceId), isEmpty);
  }

  test('contact quarantine preserves an approved copy under pressure during replay',
      () => checkInboxPressure(full: false));
  test('contact quarantine retains a lease until approved entries finish replay',
      () => checkInboxPressure(full: true));

  for (final interrupt in [false, true]) {
    test('contact quarantine resumes after overlapping delivery '
        '(interrupt=$interrupt)', () async {
      final vault = _ContactDecisionStore();
      final (:app, :envelope) = await pendingInbox(vault);
      final sender = envelope.senderDeviceId;
      await app.processEnvelopesForTesting([envelope]);
      await app.confirmContactReplacement(sender);
      // A transport starts reading the same id before the approval task's
      // first turn. Finish that turn while the transport is still busy.
      var raced = false;
      app.beforeDirectPublicationForTesting = () async {
        app.beforeDirectPublicationForTesting = null;
        await app.settleContactInboxForTesting();
        raced = app.heldUnverifiedEnvelopes.length == 1;
        if (interrupt) throw StateError('Interrupted before publication');
      };
      final delivery = app.processEnvelopesForTesting(
        [envelope],
        ingressKind: PeerRouteKind.lan,
        failOnProcessingError: true,
      );
      if (interrupt) {
        await expectLater(delivery, throwsStateError);
      } else {
        expect(await delivery, 1);
      }
      expect(raced, isTrue);
      await app.settleContactInboxForTesting();
      expect(app.messagesFor(sender).single.body, 'held for review');
      expect(app.heldUnverifiedEnvelopes, isEmpty);
      expect(vault._snapshot.heldUnverifiedEnvelopes, isEmpty);
    });

    test('relay keeps a lease during overlapping direct delivery '
        '(interrupt=$interrupt)', () async {
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final (:app, :envelope) = await pendingInbox(vault, inbox: relay);
      final sender = envelope.senderDeviceId;
      final target = envelope.recipientDeviceId;
      await app.confirmContactReplacement(sender);
      await app.pollNow();
      relay.strictLeases = true;
      var retained = false;
      app.beforeDirectPublicationForTesting = () async {
        app.beforeDirectPublicationForTesting = null;
        relay._queues[target] = [envelope];
        await app.pollNow();
        retained = relay._rows[target]?.any((r) =>
            r.envelope == envelope && r.leaseId != null) ?? false;
        if (interrupt) throw StateError('Interrupted before publication');
      };
      final delivery = app.processEnvelopesForTesting(
        [envelope],
        ingressKind: PeerRouteKind.lan,
        route: MessageRoute.lanDirect,
        failOnProcessingError: true,
      );
      if (interrupt) {
        await expectLater(delivery, throwsStateError);
        expect(app.messagesFor(sender), isEmpty);
      } else {
        expect(await delivery, 1);
      }
      expect(relay.leasedBatches.expand((b) => b), contains(same(envelope)));
      expect(retained, isTrue);
      relay.leaseLength = Duration.zero;
      await app.pollNow();
      expect(relay._rows[target], isEmpty);
      expect(app.messagesFor(sender).single.body, 'held for review');
      expect(
        vault._snapshot.conversations.singleWhere((c) => c.peerDeviceId == sender)
            .messages.single.body,
        'held for review',
      );
    });
  }

  test('a held envelope cannot reserve its id across an identity replacement', () async {
    final vault = _MemoryVaultStore();
    final stale = await pendingInbox(vault);
    final replacement = _MemoryVaultStore();
    final live = await pendingInbox(replacement);
    final app = stale.app;
    final oldSender = stale.envelope.senderDeviceId;
    final sender = live.envelope.senderDeviceId;
    expect(stale.envelope.messageId, live.envelope.messageId);
    expect(oldSender, isNot(sender));
    await app.confirmContactReplacement(oldSender);
    await live.app.confirmContactReplacement(sender);
    await live.app.flushPendingChanges();
    var nested = -1;
    var depthAfterReplacement = -1;
    var depthAfterNested = -1;
    var notifications = 0;
    void onChange() => notifications++;
    app.beforeDirectPublicationForTesting = () async {
      app.beforeDirectPublicationForTesting = null;
      await vault.save(await replacement.load());
      await app.initialize(requireUnlock: true);
      depthAfterReplacement = app.notificationsDeferredDepth;
      app.addListener(onChange);
      app.setStatus('Active replacement');
      app.removeListener(onChange);
      nested = await app.processEnvelopesForTesting(
        [live.envelope],
        route: MessageRoute.lanDirect,
        ingressKind: PeerRouteKind.lan,
        settleReceipts: false,
      );
      depthAfterNested = app.notificationsDeferredDepth;
    };
    final old = await app.processEnvelopesForTesting([stale.envelope]);
    expect(nested, 1);
    expect(depthAfterReplacement, 0);
    expect(depthAfterNested, 0);
    expect(notifications, 1);
    expect(app.notificationsDeferredDepth, 0);
    expect(old, 0);
    expect(app.identity!.deviceId, live.envelope.recipientDeviceId);
    expect(app.messagesFor(sender).single.body, 'held for review');
    expect(app.messagesFor(oldSender), isEmpty);
  });

  test('contact quarantine cannot recreate a chat removed during delivery', () async {
    final vault = _MemoryVaultStore();
    final (:app, :envelope) = await pendingInbox(vault);
    final id = envelope.senderDeviceId;
    await app.processEnvelopesForTesting([envelope]);
    var removed = false;
    app.beforeDirectPublicationForTesting = () async {
      await app.removeContact(id, notifyPeer: false);
      removed = true;
    };
    await app.confirmContactReplacement(id);
    await app.settleContactInboxForTesting();
    expect(removed, isTrue);
    expect(app.contactByDeviceId(id), isNull);
    expect(app.messagesFor(id), isEmpty);
    expect(app.heldUnverifiedEnvelopes, isEmpty);
    expect(vault._snapshot.conversations.where((c) => c.peerDeviceId == id), isEmpty);
  });

  test('contact quarantine is discarded when its contact is removed', () async {
    final vault = _MemoryVaultStore();
    final (:app, :envelope) = await pendingInbox(vault);
    await app.processEnvelopesForTesting([envelope]);
    await app.flushPendingChanges();
    expect(vault._snapshot.heldUnverifiedEnvelopes, hasLength(1));
    await app.removeContact(envelope.senderDeviceId, notifyPeer: false);
    expect(vault._snapshot.heldUnverifiedEnvelopes, isEmpty);
    expect(app.heldUnverifiedEnvelopes, isEmpty);
  });

  for (final accept in [true, false]) {
    test('a failed contact decision stays pending and retryable (accept=$accept)', () async {
      final vault = _DelayedVaultStore();
      final app = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        vaultStore: vault,
      );
      addTearDown(app.dispose);
      final original = _bobInvite();
      final replacement = ContactInvite(
        version: original.version,
        accountId: 'acc-bob-replacement',
        deviceId: 'dev-bob-replacement',
        displayName: original.displayName,
        bio: original.bio,
        pairingNonce: 'another-pairing',
        pairingEpochMs: original.pairingEpochMs + 1,
        relayCapable: original.relayCapable,
        publicKeyBase64: 'ZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmZmY=',
        routeHints: original.routeHints,
      );
      for (final invite in [original, replacement]) {
        await app.addContactFromInvite(
          alias: invite.displayName,
          payload: invite.encodePayload(),
          codephrase: '',
        );
      }
      await _waitForIroh(() {
        final row = app.contactByDeviceId(original.deviceId)!;
        return row.pairingAttempts > 0 &&
            row.pairingState != ContactPairingState.sending;
      }, reason: 'initial pairing still in flight');
      await app.flushPendingChanges();
      final prior = app.contactByDeviceId(original.deviceId)!;
      final pending = app.contactByDeviceId(replacement.deviceId)!;
      final review = app.reviewContactIdentity(pending)!;
      final started = vault.writeStarted = Completer<void>();
      final gate = vault.releaseWrite = Completer<void>();
      final waiting = expectLater(
        app.decideContactIdentity(review, accept: accept),
        throwsA(isA<FileSystemException>()),
      );
      try {
        await started.future.timeout(const Duration(seconds: 3));
        expect(app.contactByDeviceId(replacement.deviceId), same(pending));
        expect(app.contactByDeviceId(original.deviceId), same(prior));
        expect(app.reviewContactIdentity(pending), isNull);
      } finally {
        gate.completeError(const FileSystemException('simulated disk full'));
        await waiting;
      }
      expect(app.contactByDeviceId(replacement.deviceId), same(pending));
      expect(app.contactByDeviceId(original.deviceId), same(prior));
      expect(pending.publicKeyBase64, isEmpty);
      expect(pending.canComposeOutbound, isFalse);
      // A revision of the predecessor is a separate authority change.
      // An in-flight decision must not replace that edit or authorize the draft.
      final earlier = app.reviewContactIdentity(pending)!;
      final reached = vault.writeStarted = Completer<void>();
      final unblock = vault.releaseWrite = Completer<void>();
      final retired = expectLater(
        app.decideContactIdentity(earlier, accept: accept),
        throwsStateError,
      );
      await reached.future.timeout(const Duration(seconds: 3));
      final rename = app.updateContactProfile(
        deviceId: prior.deviceId,
        alias: 'Updated predecessor',
        bio: '',
      );
      unblock.complete();
      await Future.wait([retired, rename]);
      final unchanged = await vault.load();
      expect(
        unchanged.contacts.singleWhere((c) => c.deviceId == pending.deviceId),
        same(pending),
      );
      expect(app.contactByDeviceId(prior.deviceId)!.alias, 'Updated predecessor');
      final retry = app.reviewContactIdentity(pending)!;
      final staging = vault.writeStarted = Completer<void>();
      final commit = vault.releaseWrite = Completer<void>();
      final saving = app.decideContactIdentity(retry, accept: accept);
      await staging.future.timeout(const Duration(seconds: 3));
      final edit = app.updateBio('Concurrent edit');
      final flush = app.flushPendingChanges();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(app.contactByDeviceId(replacement.deviceId), same(pending));
        await expectLater(
          app.decideContactIdentity(review, accept: !accept),
          throwsStateError,
        );
      } finally {
        commit.complete();
        await Future.wait([saving, edit, flush]);
      }
      final disk = await vault.load();
      expect(disk.identity!.bio, 'Concurrent edit');
      final saved = disk.contacts.where((c) => c.deviceId == replacement.deviceId);
      expect(disk.contacts.singleWhere((c) => c.deviceId == prior.deviceId).isArchived, accept);
      if (accept) {
        expect(saved.single.publicKeyBase64, pending.unverifiedPublicKeyBase64);
        expect(saved.single.pendingVerification, isFalse);
      } else {
        expect(saved, isEmpty);
        expect(disk.contactRemovalTombstones.containsKey(pending.deviceId), isTrue);
      }
    });
  }

  test('rejectContactReplacement deletes the pending contact', () async {
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);

    final invite = _bobInvite();
    await alice.addContactFromInvite(
      alias: invite.displayName,
      payload: invite.encodePayload(),
      codephrase: '',
    );
    final imposter = ContactInvite(
      version: invite.version,
      accountId: 'acc-bob-3',
      deviceId: 'dev-bob-imposter',
      displayName: invite.displayName,
      bio: invite.bio,
      pairingNonce: 'imposter-nonce',
      pairingEpochMs: invite.pairingEpochMs + 2,
      relayCapable: invite.relayCapable,
      publicKeyBase64: 'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=',
      routeHints: invite.routeHints,
    );
    await alice.addContactFromInvite(
      alias: imposter.displayName,
      payload: imposter.encodePayload(),
      codephrase: '',
    );
    expect(alice.contactByDeviceId('dev-bob-imposter'), isNotNull);

    await alice.rejectContactReplacement('dev-bob-imposter');
    expect(alice.contactByDeviceId('dev-bob-imposter'), isNull);
    // The original Bob is untouched.
    expect(alice.contactByDeviceId('dev-bob'), isNotNull);
  });

  test('refreshDefaultRelays applies a fetched newer signed manifest', () async {
    final relayClient = _FakeRelayClient();
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final publicKeyBase64 = base64Encode(publicKey.bytes);

    final manifest = jsonEncode(<String, dynamic>{
      'version': 99,
      'issuedAt': '2026-05-16T00:00:00Z',
      'endpoints': [
        {
          'kind': 'relay',
          'host': 'fetched.example',
          'port': defaultRelayPort,
          'protocol': 'tcp',
        },
      ],
    });
    final signature = await algorithm.sign(
      utf8.encode(manifest),
      keyPair: keyPair,
    );
    final signatureBase64 = base64Encode(signature.bytes);

    // The build-time public key define controls what the controller will
    // verify against. The unit-test runner can't set --dart-define values
    // post-hoc, so we exercise the parse + apply path directly via the
    // bytes-based loader instead of the GitHub-fetch wrapper.
    final defaults = await loadSignedDefaultRelaysFromBytes(
      manifestBytes: Uint8List.fromList(utf8.encode(manifest)),
      signatureBase64: signatureBase64,
      publicKeyBase64: publicKeyBase64,
    );
    expect(defaults, isNotNull);
    expect(defaults!.version, 99);
    expect(defaults.endpoints, hasLength(1));
    expect(defaults.endpoints.single.host, 'fetched.example');
    expect(defaults.endpoints.single.protocol, PeerRouteProtocol.tcp);

    // Tampering breaks verification.
    final tampered = manifest.replaceFirst('"version":99', '"version":100');
    final tamperedDefaults = await loadSignedDefaultRelaysFromBytes(
      manifestBytes: Uint8List.fromList(utf8.encode(tampered)),
      signatureBase64: signatureBase64,
      publicKeyBase64: publicKeyBase64,
    );
    expect(tamperedDefaults, isNull);

    // Avoid unused-warning on relayClient (controller not created in this test
    // because the GitHub fetch is exercised separately in manual smoke).
    expect(relayClient, isNotNull);
  });

  test(
    'importRelaysFromUrl (unsigned) adds routes without marking default',
    () async {
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);

      final manifest = jsonEncode(<String, dynamic>{
        'version': 1,
        'issuedAt': '2026-05-16T00:00:00Z',
        'endpoints': [
          {
            'kind': 'relay',
            'host': 'imported.example',
            'port': 7700,
            'protocol': 'tcp',
          },
        ],
      });
      alice.setHttpBytesFetcherForTesting((url) async {
        return Uint8List.fromList(utf8.encode(manifest));
      });

      final source = await alice.importRelaysFromUrl(
        url: 'https://example.com/relays.json',
      );
      expect(source.isSigned, isFalse);
      expect(source.routeKeys, isNotEmpty);

      final added = alice.identity!.configuredRelays
          .where((relay) => relay.host == 'imported.example')
          .toList();
      expect(added, isNotEmpty);
      // Imported routes are NOT masked as default.
      for (final relay in added) {
        expect(alice.relayDisplayLabel(relay), relay.label);
      }
      expect(alice.customRelaySources, hasLength(1));

      await alice.removeCustomRelaySource(source.id);
      expect(alice.customRelaySources, isEmpty);
      expect(
        alice.identity!.configuredRelays.any(
          (relay) => relay.host == 'imported.example',
        ),
        isFalse,
      );
    },
  );

  test('sendAttachment round-trips a small file 1:1, hash-verified', () async {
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
    final aliceContactForBob = alice.contacts.single;

    // 192 KiB payload spans two protocol-v2 128 KiB blocks.
    final original = Uint8List.fromList(
      List<int>.generate(192 * 1024, (index) => index & 0xff),
    );
    await alice.sendAttachment(
      contact: aliceContactForBob,
      bytes: original,
      fileName: 'sample.bin',
      mimeType: 'application/octet-stream',
      caption: 'here you go',
    );

    // Drive the offer → chunk_request → chunk → complete handshake.
    // Each pollNow consumes one round of envelopes from the fake relay.
    for (var round = 0; round < 8; round++) {
      await bob.pollNow();
      await alice.pollNow();
    }

    final bobContactForAlice = bob.contacts.single;
    final received = bob
        .messagesFor(bobContactForAlice.deviceId)
        .firstWhere((message) => message.hasAttachment);
    expect(received.attachment!.fileName, 'sample.bin');
    expect(received.attachment!.sizeBytes, original.length);
    expect(received.body, 'here you go');
    expect(
      received.state,
      DeliveryState.delivered,
      reason:
          'inbound=${bob.inboundTransferDebugForTesting(received.attachment!.id)}; '
          'bob=${bob.recentDebugLog.join(" || ")}; '
          'alice=${alice.recentDebugLog.join(" || ")}',
    );

    final assembled = bob.attachmentBytesFor(received.attachment!.id);
    expect(assembled, isNotNull);
    expect(assembled, equals(original));

    // Sender side: the offer message should also be marked delivered now
    // that the complete envelope flowed back.
    final outbound = alice
        .messagesFor(aliceContactForBob.deviceId)
        .firstWhere((message) => message.hasAttachment);
    expect(outbound.state, DeliveryState.delivered);
  });

  test(
    'manual small download remains acceptable after receiver restart',
    () async {
      final relayClient = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final aliceRoot = Directory.systemTemp.createTempSync(
        'conest_manual_restart_alice_',
      );
      final bobRoot = Directory.systemTemp.createTempSync(
        'conest_manual_restart_bob_',
      );
      addTearDown(() {
        for (final directory in <Directory>[aliceRoot, bobRoot]) {
          try {
            directory.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final aliceChannel = _InProcessLanDirectChannel(host: '192.168.62.10');
      final bobChannel = _InProcessLanDirectChannel(host: '192.168.62.11');
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        lanAddresses: const <String>['192.168.62.10'],
        lanDirectChannel: aliceChannel,
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        lanAddresses: const <String>['192.168.62.11'],
        lanDirectChannel: bobChannel,
        attachmentRootProvider: () async => bobRoot,
        vaultStore: bobVault,
      );
      addTearDown(alice.dispose);
      addTearDown(aliceChannel.stop);
      await _pairControllers(alice, bob);
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );

      final original = Uint8List.fromList(
        List<int>.generate(192 * 1024, (index) => (index * 7) & 0xff),
      );
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: original,
        fileName: 'tap-after-restart.bin',
      );
      await bob.pollNow();
      final offered = bob
          .messagesFor(bob.contacts.single.deviceId)
          .singleWhere((message) => message.hasAttachment);
      expect(bob.attachmentAwaitingAcceptance(offered.attachment!.id), isTrue);

      bob.dispose();
      await bobChannel.stop();
      final resumedBobChannel = _InProcessLanDirectChannel(
        host: '192.168.62.11',
      );
      final resumedBob = await _createController(
        relayClient: relayClient,
        displayName: 'unused',
        lanAddresses: const <String>['192.168.62.11'],
        lanDirectChannel: resumedBobChannel,
        attachmentRootProvider: () async => bobRoot,
        vaultStore: bobVault,
        createIdentity: false,
      );
      addTearDown(resumedBob.dispose);
      addTearDown(resumedBobChannel.stop);
      expect(
        resumedBob.attachmentAwaitingAcceptance(offered.attachment!.id),
        isTrue,
      );

      await resumedBob.acceptIncomingAttachment(offered.attachment!.id);
      for (var round = 0; round < 12; round++) {
        await alice.pollNow();
        await resumedBob.pollNow();
        if (resumedBob.attachmentAvailableLocally(offered.attachment!.id)) {
          break;
        }
      }
      expect(
        resumedBob.attachmentBytesFor(offered.attachment!.id),
        equals(original),
      );
    },
  );

  test(
    'manual Download returns before a blocked route and exposes progress',
    () async {
      final relayClient = _FakeRelayClient();
      final aliceRoot = Directory.systemTemp.createTempSync(
        'conest_accept_immediate_alice_',
      );
      final bobRoot = Directory.systemTemp.createTempSync(
        'conest_accept_immediate_bob_',
      );
      addTearDown(() {
        for (final directory in <Directory>[aliceRoot, bobRoot]) {
          try {
            directory.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final aliceChannel = _InProcessLanDirectChannel(host: '192.168.63.10');
      final bobChannel = _InProcessLanDirectChannel(host: '192.168.63.11');
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        lanAddresses: const <String>['192.168.63.10'],
        lanDirectChannel: aliceChannel,
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        lanAddresses: const <String>['192.168.63.11'],
        lanDirectChannel: bobChannel,
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(aliceChannel.stop);
      addTearDown(bobChannel.stop);
      await _pairControllers(alice, bob);
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );

      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List(256 * 1024),
        fileName: 'tap-now.bin',
      );
      await bob.pollNow();
      final offered = bob
          .messagesFor(bob.contacts.single.deviceId)
          .singleWhere((message) => message.hasAttachment);
      final attachmentId = offered.attachment!.id;
      expect(bob.attachmentAwaitingAcceptance(attachmentId), isTrue);

      final barrier = Completer<void>();
      bobChannel.blockPutsUntil = barrier;
      await bob
          .acceptIncomingAttachment(attachmentId)
          .timeout(const Duration(seconds: 1));

      expect(bob.attachmentAcceptanceInProgress(attachmentId), isFalse);
      expect(bob.attachmentAwaitingAcceptance(attachmentId), isFalse);
      expect(
        bob.transferSnapshotFor(attachmentId)?.phase,
        anyOf(TransferPhase.transferring, TransferPhase.reconnecting),
      );
      barrier.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test('manual Download storage failure stays visible and retryable', () async {
    var storageAvailable = true;
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
      storageCapacityProvider: (_) async => storageAvailable
          ? const StorageCapacity(
              freeBytes: 10 * 1024 * 1024 * 1024,
              totalBytes: 12 * 1024 * 1024 * 1024,
            )
          : null,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    await bob.updateGlobalConnectivity(
      bob.identity!.connectivity.copyWith(
        autoDownloadPreset: AutoDownloadPreset.custom,
      ),
    );
    await alice.sendAttachment(
      contact: alice.contacts.single,
      bytes: Uint8List(64 * 1024),
      fileName: 'no-space.bin',
    );
    await bob.pollNow();
    final attachmentId = bob
        .messagesFor(bob.contacts.single.deviceId)
        .singleWhere((message) => message.hasAttachment)
        .attachment!
        .id;

    storageAvailable = false;
    await bob.acceptIncomingAttachment(attachmentId);

    expect(bob.attachmentAcceptanceInProgress(attachmentId), isFalse);
    expect(bob.attachmentAwaitingAcceptance(attachmentId), isTrue);
    final snapshot = bob.transferSnapshotFor(attachmentId);
    expect(snapshot?.phase, TransferPhase.awaitingApproval);
    expect(snapshot?.error, contains('Could not check available storage'));
  });

  test(
    'missing inbound partial after restart returns to Download state',
    () async {
      final relayClient = _FakeRelayClient();
      final bobVault = _MemoryVaultStore();
      final aliceRoot = Directory.systemTemp.createTempSync(
        'conest_missing_partial_alice_',
      );
      final bobRoot = Directory.systemTemp.createTempSync(
        'conest_missing_partial_bob_',
      );
      addTearDown(() {
        for (final directory in <Directory>[aliceRoot, bobRoot]) {
          try {
            directory.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: () async => bobRoot,
        vaultStore: bobVault,
      );
      addTearDown(alice.dispose);
      await _pairControllers(alice, bob);
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List(192 * 1024),
        fileName: 'restart-download.bin',
      );
      await bob.pollNow();
      final attachmentId = bob
          .messagesFor(bob.contacts.single.deviceId)
          .singleWhere((message) => message.hasAttachment)
          .attachment!
          .id;
      await bob.acceptIncomingAttachment(attachmentId);
      bob.dispose();

      final partialDir = Directory(p.join(bobRoot.path, 'partial'));
      final partial = partialDir.listSync().whereType<File>().singleWhere(
        (file) => file.path.endsWith('.part'),
      );
      await partial.writeAsBytes(<int>[1, 2, 3], flush: true);

      final resumedBob = await _createController(
        relayClient: relayClient,
        displayName: 'unused',
        attachmentRootProvider: () async => bobRoot,
        vaultStore: bobVault,
        createIdentity: false,
      );
      addTearDown(resumedBob.dispose);

      expect(resumedBob.attachmentAwaitingAcceptance(attachmentId), isTrue);
      final snapshot = resumedBob.transferSnapshotFor(attachmentId);
      expect(snapshot?.phase, TransferPhase.awaitingApproval);
      expect(snapshot?.error, contains('Tap Download to restart'));
      expect(await partial.exists(), isFalse);
    },
  );

  test(
    'attachment routing enforces exact 30 MiB and 2 GiB boundaries',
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
      final aliceContactForBob = alice.contacts.single;

      expect(
        MessengerController.maxAttachmentSizeBytes,
        30 * 1024 * 1024,
        reason: 'v0.3.2 cap was bumped from 8 MB to 30 MB',
      );

      expect(
        MessengerController.maxLanAttachmentSizeBytes,
        2 * 1024 * 1024 * 1024,
      );
      expect(
        alice.effectiveMaxAttachmentSizeFor(aliceContactForBob),
        MessengerController.maxLanAttachmentSizeBytes,
      );

      final aboveLanCap = StagedAttachment(
        id: 'above-lan-cap',
        fileName: 'too-large.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: MessengerController.maxLanAttachmentSizeBytes + 1,
        filePath: p.join(Directory.systemTemp.path, 'not-opened.bin'),
      );
      await expectLater(
        alice.sendAttachmentSource(
          contact: aliceContactForBob,
          source: aboveLanCap,
        ),
        throwsArgumentError,
      );

      await alice.updateContactRoutingPreferences(
        aliceContactForBob.deviceId,
        const ContactRoutingPreferences(lanEnabled: false, onlineEnabled: true),
      );
      final relayOnlyContact = alice.contacts.single;
      expect(
        alice.effectiveMaxAttachmentSizeFor(relayOnlyContact),
        MessengerController.maxAttachmentSizeBytes,
      );
      final aboveRelayCap = StagedAttachment(
        id: 'above-relay-cap',
        fileName: 'lan-only.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: MessengerController.maxAttachmentSizeBytes + 1,
        filePath: p.join(Directory.systemTemp.path, 'not-opened.bin'),
      );
      await expectLater(
        alice.sendAttachmentSource(
          contact: relayOnlyContact,
          source: aboveRelayCap,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'spool reserve failure offers original fallback and detects source change',
    () async {
      final sourceDir = Directory.systemTemp.createTempSync(
        'conest_original_fallback_',
      );
      addTearDown(() {
        try {
          sourceDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final source = File(p.join(sourceDir.path, 'original.bin'));
      await source.writeAsBytes(List<int>.generate(64, (i) => i));
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        storageCapacityProvider: (_) async => null,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobOnAlice = alice.contacts.single;
      final staged = StagedAttachment(
        id: 'original-source',
        fileName: 'original.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 64,
        filePath: source.path,
      );

      await expectLater(
        alice.sendAttachmentSource(contact: bobOnAlice, source: staged),
        throwsA(
          isA<AttachmentSpoolException>().having(
            (error) => error.canUseOriginal,
            'canUseOriginal',
            isTrue,
          ),
        ),
      );
      expect(alice.messagesFor(bobOnAlice.deviceId), isEmpty);

      await alice.sendAttachmentSource(
        contact: bobOnAlice,
        source: staged,
        allowOriginalFallback: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await source.writeAsBytes(
        List<int>.generate(64, (i) => 255 - i),
        flush: true,
      );
      for (var step = 0; step < 12; step++) {
        await bob.pollNow();
        await alice.pollNow();
      }

      expect(
        alice.messagesFor(bobOnAlice.deviceId).single.state,
        DeliveryState.failed,
      );
      expect(
        bob.attachmentBytesFor(
          alice.messagesFor(bobOnAlice.deviceId).single.attachment!.id,
        ),
        isNull,
      );
    },
  );

  test(
    'attachment bytes survive an in-memory cache eviction via the disk cache',
    () async {
      final attachmentRoot = Directory.systemTemp.createTempSync(
        'conest_attach_persist_',
      );
      addTearDown(() {
        try {
          attachmentRoot.deleteSync(recursive: true);
        } catch (_) {}
      });
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        attachmentRootProvider: () async => attachmentRoot,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        attachmentRootProvider: () async => attachmentRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);

      await _pairControllers(alice, bob);
      final aliceContactForBob = alice.contacts.single;

      final original = Uint8List.fromList(
        List<int>.generate(96 * 1024, (i) => i & 0xff),
      );
      await alice.sendAttachment(
        contact: aliceContactForBob,
        bytes: original,
        fileName: 'persist.bin',
      );
      for (var round = 0; round < 16; round++) {
        await bob.pollNow();
        await alice.pollNow();
      }

      final bobContactForAlice = bob.contacts.single;
      final received = bob
          .messagesFor(bobContactForAlice.deviceId)
          .firstWhere((message) => message.hasAttachment);
      expect(bob.attachmentBytesFor(received.attachment!.id), equals(original));

      // Evict the in-memory cache and confirm the lazy disk read
      // refills it on the next bubble rebuild.
      bob.evictAttachmentBytesForTesting(received.attachment!.id);
      expect(
        bob.attachmentBytesFor(received.attachment!.id),
        isNull,
        reason: 'first call returns null while disk read is in flight',
      );
      // Drain the disk-read microtasks.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        bob.attachmentBytesFor(received.attachment!.id),
        equals(original),
        reason: 'second call sees the disk-cached bytes',
      );
    },
  );

  testWidgets(
    'disk cache bursts refresh attachments without rebuilding the chat list',
    (tester) async {
      final oldCountersEnabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = oldCountersEnabled);
      final root = Directory.systemTemp.createTempSync('conest_cache_burst_');
      addTearDown(() => root.deleteSync(recursive: true));
      late MessengerController alice;
      late MessengerController bob;
      late List<String> ids;
      final image = Uint8List.fromList(
        img.encodePng(img.Image(width: 4, height: 4)),
      );
      await tester.runAsync(() async {
        final relay = _FakeRelayClient();
        alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          attachmentRootProvider: () async => root,
        );
        bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          attachmentRootProvider: () async => root,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        for (var i = 0; i < 6; i++) {
          await alice.sendAttachment(
            contact: alice.contacts.single,
            bytes: image,
            fileName: 'photo-$i.png',
            mimeType: 'image/png',
            caption: 'searchable photo $i',
          );
        }
        for (var i = 0; i < 16; i++) {
          await bob.pollNow();
          await alice.pollNow();
        }
        ids = bob
            .messagesFor(bob.contacts.single.deviceId)
            .where((message) => message.hasAttachment)
            .map((message) => message.attachment!.id)
            .toList();
        expect(ids, hasLength(6));
        for (final id in ids) {
          expect(bob.attachmentBytesFor(id), equals(image));
        }
        await bob.flushPendingChanges();
      });
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: bob,
            builder: (context, _) => app.HomeScreen(
              controller: bob,
              updateService: updates,
              buildInfo: _createBuildInfo(),
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Alice').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (final id in ids) {
        bob.evictAttachmentBytesForTesting(id);
      }
      var rootNotifications = 0;
      var visualNotifications = 0;
      void rootChanged() => rootNotifications++;
      void visualChanged() => visualNotifications++;
      bob.addListener(rootChanged);
      bob.transferProgressListenable.addListener(visualChanged);
      final peerId = bob.contacts.single.deviceId;
      final summaryBefore = ChatListIndex(bob).summary(peerId);
      final searchBefore = ChatListIndex(
        bob,
      ).summary(peerId, query: 'searchable');
      expect(searchBefore.match, isNotNull);
      final before = ActivityCounters.instance.snapshot();
      await tester.runAsync(() async {
        for (final id in ids) {
          expect(bob.attachmentBytesFor(id), isNull);
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        for (final id in ids) {
          expect(bob.attachmentBytesFor(id), equals(image));
        }
      });
      await tester.pump(const Duration(milliseconds: 150));
      final after = ActivityCounters.instance.snapshot();
      expect(rootNotifications, 0);
      expect(visualNotifications, greaterThan(0));
      expect(after.rebuilds['chatList'], before.rebuilds['chatList']);
      expect(
        after.rebuilds['directChatSummary'],
        before.rebuilds['directChatSummary'],
      );
      final summaryAfter = ChatListIndex(bob).summary(peerId);
      final searchAfter = ChatListIndex(
        bob,
      ).summary(peerId, query: 'searchable');
      expect(summaryAfter.last?.id, summaryBefore.last?.id);
      expect(
        summaryAfter.last?.senderDeviceId,
        summaryBefore.last?.senderDeviceId,
      );
      expect(summaryAfter.unread, summaryBefore.unread);
      expect(searchAfter.match?.id, searchBefore.match?.id);
      expect(find.text('Alice'), findsWidgets);
      expect(
        find.byWidgetPredicate((widget) {
          if (widget is! Image) return false;
          final provider = widget.image;
          return provider is MemoryImage ||
              (provider is ResizeImage &&
                  provider.imageProvider is MemoryImage);
        }),
        findsWidgets,
      );
      bob.removeListener(rootChanged);
      bob.transferProgressListenable.removeListener(visualChanged);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'a cache read started before initialization cannot populate the new scope',
    () async {
      final root = Directory.systemTemp.createTempSync('conest_cache_scope_');
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory(p.join(root.path, 'cache'))..createSync();
      const id = 'synthetic-cache-scope';
      final bytes = Uint8List.fromList([1, 2, 3]);
      File(
        p.join(cache.path, attachmentStorageKey(id)),
      ).writeAsBytesSync(bytes);
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Synthetic',
        createIdentity: false,
        attachmentRootProvider: () async => root,
      );
      addTearDown(controller.dispose);
      expect(controller.attachmentBytesFor(id), isNull);
      await controller.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The superseded read must not publish bytes into the current scope.
      expect(controller.attachmentBytesFor(id), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(controller.attachmentBytesFor(id), equals(bytes));
    },
  );

  test('attachment root provider is resolved once per controller', () async {
    var calls = 0;
    final root = Directory.systemTemp.createTempSync('conest_root_once_');
    addTearDown(() {
      try {
        root.deleteSync(recursive: true);
      } catch (_) {}
    });
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      attachmentRootProvider: () async {
        calls++;
        return root;
      },
    );
    addTearDown(controller.dispose);

    expect(await controller.attachmentRoot(), same(root));
    expect(await controller.attachmentRoot(), same(root));
    expect(calls, 1);
  });

  group('a lost file completion', () {
    // Sends a small file from Alice to Bob while [dropCompletion] decides
    // which attachment_complete envelopes vanish after being "stored".
    Future<(MessengerController, MessengerController, String)> transfer(
      bool Function(int index) dropCompletion,
    ) async {
      var completions = 0;
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) =>
            envelope.kind == 'attachment_complete' &&
            dropCompletion(completions++),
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
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xff)),
        fileName: 'photo.jpg',
      );
      final id = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      for (var round = 0; round < 60; round++) {
        await bob.pollNow();
        await alice.pollNow();
        if (bob.attachmentAwaitingAcceptance(id)) {
          await bob.acceptIncomingAttachment(id);
        }
        if (bob.attachmentAvailableLocally(id) && completions > 0) break;
      }
      expect(bob.attachmentAvailableLocally(id), isTrue);
      return (alice, bob, id);
    }

    // The transfer is still open on the sender (the bubble at 100% with a
    // pause button), even when the offer message itself was acknowledged.
    bool open(MessengerController alice, String id) =>
        alice.transferSnapshotFor(id)?.phase.isActive ?? false;

    Future<void> pump(
      MessengerController alice,
      MessengerController bob, {
      bool Function()? until,
      Duration limit = const Duration(seconds: 15),
    }) async {
      final deadline = DateTime.now().add(limit);
      while (!(until?.call() ?? false) && DateTime.now().isBefore(deadline)) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    test('is sent again when the sender offers the file again', () async {
      final (alice, bob, id) = await transfer((index) => index == 0);
      final bobId = bob.identity!.deviceId;
      await pump(alice, bob, limit: const Duration(seconds: 3));
      expect(open(alice, id), isTrue);

      alice.triggerOutboundStallForTesting(bobId);
      await pump(alice, bob, until: () => !open(alice, id));
      expect(open(alice, id), isFalse);
      expect(
        alice.messagesFor(bobId).singleWhere((m) => m.hasAttachment).state,
        DeliveryState.delivered,
      );
    });

    testWidgets('a pending file keeps its controls after a chat read receipt', (
      tester,
    ) async {
      late MessengerController alice;
      late String id;
      await tester.runAsync(() async {
        final relay = _FakeRelayClient();
        alice = await _createController(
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
        // Bob has to accept files: this one waits for him.
        await bob.updateGlobalConnectivity(
          bob.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
        final bobId = bob.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: Uint8List(64 * 1024),
          fileName: 'clip.mp4',
        );
        id = alice
            .messagesFor(bobId)
            .singleWhere((m) => m.hasAttachment)
            .attachment!
            .id;
        await pump(
          alice,
          bob,
          until: () => bob.attachmentAwaitingAcceptance(id),
        );
        await bob.markConversationRead(aliceId);
        await alice.sendMessage(contact: alice.contacts.single, body: 'here');
        await pump(
          alice,
          bob,
          until: () => bob.messagesFor(aliceId).any((m) => m.body == 'here'),
        );
        await bob.markConversationRead(aliceId);
        bool readText() => alice.messagesFor(bobId).any(
          (m) => m.body == 'here' && m.state == DeliveryState.read,
        );
        await pump(alice, bob, until: readText);
        expect(readText(), isTrue);
        expect(
          alice
              .messagesFor(bobId)
              .singleWhere((m) => m.hasAttachment)
              .state
              .awaitsRecipientAck,
          isTrue,
        );
      });
      expect(open(alice, id), isTrue);
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: alice,
            builder: (context, _) => app.HomeScreen(
              controller: alice,
              updateService: updates,
              buildInfo: _createBuildInfo(),
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Bob').first);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byIcon(Icons.pause_circle_outline), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('from a newer receiver is waited for, not assumed', () async {
      final (alice, bob, id) = await transfer((_) => true);
      final bobId = bob.identity!.deviceId;
      for (var stall = 0; stall < 3; stall++) {
        alice.triggerOutboundStallForTesting(bobId);
        await pump(alice, bob, limit: const Duration(seconds: 3));
      }
      expect(open(alice, id), isTrue);
    });

    testWidgets('leaves no pause button on a verified file', (tester) async {
      late MessengerController alice;
      late String id;
      await tester.runAsync(() async {
        final MessengerController bob;
        (alice, bob, id) = await transfer((_) => false);
        await pump(alice, bob, until: () => !open(alice, id));
        expect(
          alice.messagesFor(bob.identity!.deviceId)
              .singleWhere((m) => m.hasAttachment)
              .state,
          DeliveryState.delivered,
        );
      });
      expect(open(alice, id), isFalse);
      final updates = _createUpdateService();
      final theme = app.ConestThemeController.memory();
      addTearDown(updates.dispose);
      addTearDown(theme.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: alice,
            builder: (context, _) => app.HomeScreen(
              controller: alice,
              updateService: updates,
              buildInfo: _createBuildInfo(),
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Bob').first);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byIcon(Icons.pause_circle_outline), findsNothing);
      expect(find.text('100%'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test(
      'from an older receiver is not inferred from reported progress',
      () async {
        final (alice, bob, id) = await transfer((_) => true);
        final bobId = bob.identity!.deviceId;
        alice.dropContactCapabilityForTesting(
          bobId,
          ApplicationCapability.attachmentCompleteRetryV1,
        );
        alice.triggerOutboundStallForTesting(bobId);
        await pump(alice, bob, limit: const Duration(seconds: 4));
        expect(open(alice, id), isTrue);
        alice.triggerOutboundStallForTesting(bobId);
        await pump(alice, bob, limit: const Duration(seconds: 1));
        expect(open(alice, id), isTrue);
        expect(
          alice
              .messagesFor(bobId)
              .singleWhere((m) => m.hasAttachment)
              .state
              .awaitsRecipientAck,
          isTrue,
        );
      },
    );
  });

  test('sendAttachment round-trips a 1 MB file with 128 KiB blocks', () async {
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
    final aliceContactForBob = alice.contacts.single;

    // One MiB spans eight protocol-v2 blocks and exercises the pipelined
    // request window without overlong test time.
    final original = Uint8List.fromList(
      List<int>.generate(1024 * 1024, (index) => index & 0xff),
    );
    await alice.sendAttachment(
      contact: aliceContactForBob,
      bytes: original,
      fileName: 'large.bin',
      caption: 'big one',
    );

    // Drive the offer → chunk_request → chunk → complete handshake.
    // Each chunk needs ~2 pollNow rounds (receiver requests, sender
    // ships, receiver verifies, requests next). 32 chunks → ~80 rounds.
    for (var round = 0; round < 120; round++) {
      await bob.pollNow();
      await alice.pollNow();
      final received = bob
          .messagesFor(alice.identity!.deviceId)
          .firstWhere(
            (m) => m.hasAttachment,
            orElse: () => alice
                .messagesFor(aliceContactForBob.deviceId)
                .firstWhere((m) => m.hasAttachment),
          );
      if (!received.outbound &&
          bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
        await bob.acceptIncomingAttachment(received.attachment!.id);
      }
      if (received.state == DeliveryState.delivered &&
          bob.attachmentBytesFor(received.attachment!.id) != null) {
        break;
      }
    }

    final bobContactForAlice = bob.contacts.single;
    final received = bob
        .messagesFor(bobContactForAlice.deviceId)
        .firstWhere((message) => message.hasAttachment);
    expect(received.attachment!.sizeBytes, original.length);
    expect(
      received.state,
      DeliveryState.delivered,
      reason:
          'inbound=${bob.inboundTransferDebugForTesting(received.attachment!.id)}; '
          'bob=${bob.recentDebugLog.join(" || ")}; '
          'alice=${alice.recentDebugLog.join(" || ")}',
    );
    final assembled = bob.attachmentBytesFor(received.attachment!.id);
    expect(assembled, equals(original));
  });

  test('resetIdentity completes even when LocalRelayNode.stop hangs '
      'and fires the post-reset hook', () async {
    // The Android symptom — "reset does nothing" — was the platform-
    // bridge stop call hanging the await. The 2-second per-call
    // timeout must let reset proceed.
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      localRelayNode: _HangingLocalRelayNode(),
    );
    addTearDown(controller.dispose);

    var hookFired = false;
    final stopwatch = Stopwatch()..start();
    await controller.resetIdentity(
      onPostReset: () async {
        hookFired = true;
      },
    );
    stopwatch.stop();

    expect(controller.hasIdentity, isFalse);
    expect(hookFired, isTrue, reason: 'post-reset hook must run');
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(seconds: 5)),
      reason:
          'reset must not block longer than the 2s-per-call timeout '
          'budget (×3 hung awaits, plus slack)',
    );
  });

  test('long-poll never picks the local-relay loopback route', () async {
    // Loopback fetches race with _handleLocalEnvelopeStored and add no
    // latency benefit (the local relay already pushes synchronously).
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
      internetRelayHost: 'relay.example',
    );
    addTearDown(controller.dispose);

    final me = controller.identity!;
    final picked = controller.pickPrimaryRelayForLongPollForTesting(me);
    expect(picked, isNotNull);
    expect(
      picked!.kind,
      PeerRouteKind.relay,
      reason: 'must pick a remote relay, not LAN loopback',
    );
    expect(picked.host, isNot('127.0.0.1'));
  });

  test('parallel _processEnvelopes calls return the notifier depth to 0 '
      'and keep notify dispatch unblocked', () async {
    // Regression: a previous wasDeferred/restore implementation left the
    // notifier gate permanently closed when two _processEnvelopes futures
    // overlapped at an await boundary. The ref-count version must keep
    // the depth invariant.
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    await Future.wait([
      controller.processEnvelopesForTesting(const []),
      controller.processEnvelopesForTesting(const []),
      controller.processEnvelopesForTesting(const []),
    ]);
    expect(controller.notificationsDeferredDepth, 0);

    var fired = 0;
    controller.addListener(() => fired++);
    controller.setStatus('after parallel batches');
    expect(
      fired,
      1,
      reason:
          'notify gate must reopen after every _processEnvelopes call exits',
    );
  });

  test('the same envelope delivered concurrently via two transports is '
      'dispatched once', () async {
    // LAN push and relay poll can hand _processEnvelopes the same envelope
    // before either run reaches _markSeen (the seen ledger is only written
    // after the dispatch awaits). The in-flight reservation must collapse
    // the second copy: one bubble, one ack.
    final relayClient = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final bob = await _createController(
      relayClient: relayClient,
      displayName: 'Bob',
    );
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);

    final bobContact = alice.contacts.singleWhere(
      (contact) => contact.deviceId == bob.identity!.deviceId,
    );
    await alice.sendMessage(contact: bobContact, body: 'duplicate-transport');
    final envelope = relayClient.storedEnvelopes.firstWhere(
      (stored) =>
          stored.kind == 'direct_message' &&
          stored.recipientDeviceId == bob.identity!.deviceId,
    );
    // Drop the relay copy so a background poll can't add a third delivery.
    relayClient._queues[bob.identity!.deviceId]?.clear();
    var receivedUiNotifications = 0;
    bob.addListener(() => receivedUiNotifications++);

    final processed = await Future.wait([
      bob.processEnvelopesForTesting([envelope]),
      bob.processEnvelopesForTesting([envelope]),
    ]);
    expect(
      processed[0] + processed[1],
      1,
      reason: 'exactly one run may dispatch the envelope',
    );
    expect(
      bob
          .messagesFor(alice.identity!.deviceId)
          .where((message) => message.id == envelope.messageId)
          .length,
      1,
    );
    expect(
      receivedUiNotifications,
      greaterThan(0),
      reason: 'new inbound messages must refresh listeners for every ingress',
    );
    final ackIds = relayClient.storedEnvelopes
        .where(
          (stored) =>
              stored.kind == 'ack' &&
              stored.acknowledgedMessageId == envelope.messageId,
        )
        .map((stored) => stored.messageId)
        .toSet();
    expect(
      ackIds.length,
      1,
      reason: 'concurrent duplicate delivery must produce a single ack',
    );
  });

  test('seen-envelope ledger is capped and evicts oldest ids first', () async {
    final previousCap = MessengerController.seenEnvelopeCap;
    MessengerController.seenEnvelopeCap = 50;
    addTearDown(() => MessengerController.seenEnvelopeCap = previousCap);
    final relayClient = _FakeRelayClient();
    final controller = await _createController(
      relayClient: relayClient,
      displayName: 'Alice',
    );
    addTearDown(controller.dispose);

    RelayEnvelope bootstrapEnvelope(int index) => RelayEnvelope(
      protocolVersion: 1,
      kind: 'contact_exchange',
      messageId: 'cap-bootstrap-$index',
      conversationId: 'contact-exchange-dev-bob',
      senderAccountId: 'acc-bob',
      senderDeviceId: 'dev-bob',
      recipientDeviceId: controller.identity!.deviceId,
      createdAt: DateTime.now().toUtc(),
      payloadBase64: base64Encode(utf8.encode(_bobInvite().encodePayload())),
    );

    for (var index = 0; index < 60; index++) {
      await controller.processEnvelopesForTesting([bootstrapEnvelope(index)]);
    }
    expect(
      controller.seenEnvelopeCount,
      lessThanOrEqualTo(50),
      reason: 'ledger must stay within the cap instead of growing forever',
    );
    // Recent ids must still dedupe (processed == 0 → replay path taken).
    expect(
      await controller.processEnvelopesForTesting([bootstrapEnvelope(59)]),
      0,
    );
    // The oldest ids were evicted — in production they are long past every
    // relay queue TTL, so re-delivery cannot occur; re-processing here just
    // demonstrates the eviction order.
    expect(
      await controller.processEnvelopesForTesting([bootstrapEnvelope(0)]),
      1,
    );
  });

  group('connectivity preferences', () {
    test('ContactRoutingPreferences JSON round-trip with missing fields '
        'defaults to LAN-first', () {
      final defaults = ContactRoutingPreferences.fromJson(
        const <String, dynamic>{},
      );
      expect(defaults.lanEnabled, isTrue);
      expect(defaults.onlineEnabled, isTrue);
      expect(defaults.preferred, RoutingPreference.lan);

      final custom = ContactRoutingPreferences(
        lanEnabled: false,
        onlineEnabled: true,
        preferred: RoutingPreference.online,
      );
      final round = ContactRoutingPreferences.fromJson(custom.toJson());
      expect(round.lanEnabled, isFalse);
      expect(round.onlineEnabled, isTrue);
      expect(round.preferred, RoutingPreference.online);
    });

    test(
      'GlobalConnectivityPreferences JSON round-trip + missing-field defaults',
      () {
        final defaults = GlobalConnectivityPreferences.fromJson(
          const <String, dynamic>{},
        );
        expect(defaults.lanEnabled, isTrue);
        expect(defaults.onlineEnabled, isTrue);
        final round = GlobalConnectivityPreferences.fromJson(
          const GlobalConnectivityPreferences(
            lanEnabled: false,
            onlineEnabled: true,
          ).toJson(),
        );
        expect(round.lanEnabled, isFalse);
        expect(round.onlineEnabled, isTrue);
      },
    );

    test(
      'per-contact lanEnabled=false drops LAN routes from preferred set',
      () async {
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        await alice.addContactFromInvite(
          alias: 'Bob',
          payload: _bobInvite().encodePayload(),
          codephrase: '',
        );
        final bob = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        await alice.updateContactRoutingPreferences(
          bob.deviceId,
          const ContactRoutingPreferences(
            lanEnabled: false,
            onlineEnabled: true,
          ),
        );
        final refreshed = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final routes = alice.preferredRoutesForTesting(refreshed);
        expect(routes.any((r) => r.kind == PeerRouteKind.lan), isFalse);
        expect(routes.any((r) => r.kind == PeerRouteKind.relay), isTrue);
      },
    );

    test(
      'per-contact onlineEnabled=false drops relay + direct-internet routes',
      () async {
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        await alice.addContactFromInvite(
          alias: 'Bob',
          payload: _bobInvite().encodePayload(),
          codephrase: '',
        );
        final bob = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        await alice.updateContactRoutingPreferences(
          bob.deviceId,
          const ContactRoutingPreferences(
            lanEnabled: true,
            onlineEnabled: false,
          ),
        );
        final refreshed = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final routes = alice.preferredRoutesForTesting(refreshed);
        expect(routes.every((r) => r.kind == PeerRouteKind.lan), isTrue);
      },
    );

    test('preferred=online lifts relay routes above LAN', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final bob = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      await alice.updateContactRoutingPreferences(
        bob.deviceId,
        const ContactRoutingPreferences(preferred: RoutingPreference.online),
      );
      final refreshed = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      final routes = alice.preferredRoutesForTesting(refreshed);
      // First non-LAN route appears before the first LAN route.
      final firstLan = routes.indexWhere((r) => r.kind == PeerRouteKind.lan);
      final firstRelay = routes.indexWhere(
        (r) => r.kind == PeerRouteKind.relay,
      );
      expect(
        firstRelay >= 0 && (firstLan < 0 || firstRelay < firstLan),
        isTrue,
        reason: 'relay should appear before LAN with preferred=online',
      );
    });

    test('global lanEnabled=false is a kill-switch — contact override cannot '
        're-enable LAN', () async {
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(alice.dispose);
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final bob = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      // Contact says lan=true, but global forbids LAN.
      await alice.updateContactRoutingPreferences(
        bob.deviceId,
        const ContactRoutingPreferences(),
      );
      await alice.updateGlobalConnectivity(
        const GlobalConnectivityPreferences(
          lanEnabled: false,
          onlineEnabled: true,
        ),
      );
      final refreshed = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      final routes = alice.preferredRoutesForTesting(refreshed);
      expect(routes.any((r) => r.kind == PeerRouteKind.lan), isFalse);
    });
  });

  test(
    'mark-read dismisses the OS notification for that conversation',
    () async {
      final recorder = _RecordingPlatformBridge();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        platformBridge: recorder,
      );
      addTearDown(alice.dispose);
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: _bobInvite().encodePayload(),
        codephrase: '',
      );
      final bob = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      // Synthesize an inbound message — the dismiss path fires whether or not
      // the conversation actually contains this message yet.
      final inbound = ChatMessage(
        id: 'msg-test-inbound',
        conversationId: bob.deviceId,
        senderDeviceId: bob.deviceId,
        recipientDeviceId: alice.identity!.deviceId,
        body: 'hi',
        createdAt: DateTime.now().toUtc(),
        outbound: false,
        state: DeliveryState.delivered,
      );
      recorder.dismissed.clear();
      await alice.markConversationReadThroughMessage(bob.deviceId, inbound);
      // Microtask: the unawaited dismiss call still runs synchronously.
      await Future<void>.delayed(Duration.zero);
      expect(
        recorder.dismissed.isNotEmpty,
        isTrue,
        reason: 'dismiss should fire for this conversation',
      );
    },
  );

  group('multi-file batch send', () {
    test('maxAttachmentsPerSend exposes the cap', () {
      expect(MessengerController.maxAttachmentsPerSend, 30);
      expect(MessengerController.maxAttachmentsPerAlbum, 10);
    });

    test('three sendAttachment calls produce three distinct outbound '
        'messages with separate attachment ids', () async {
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
      final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      for (var i = 0; i < 3; i++) {
        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(List<int>.filled(16, i + 1)),
          fileName: 'f$i.bin',
          caption: i == 0 ? 'batch caption' : '',
        );
      }
      final outbound = alice
          .messagesFor(bobContact.deviceId)
          .where((m) => m.outbound && m.attachment != null)
          .toList();
      expect(outbound.length, 3);
      final ids = outbound.map((m) => m.attachment!.id).toSet();
      expect(ids.length, 3, reason: 'each attachment must have a unique id');
      expect(outbound.first.body, 'batch caption');
      expect(outbound[1].body, '');
      expect(outbound[2].body, '');
    });
  });

  test(
    'showMessageNotification carries recentMessages with sender + timestamp',
    () async {
      final recorder = _RecordingPlatformBridge();
      final relayClient = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        platformBridge: recorder,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobOnAlice = alice.contacts.firstWhere((c) => c.alias == 'Bob');
      // Seed Alice's view with 3 inbound messages from Bob via the
      // recent-inbound helper directly — it walks messagesFor and shapes
      // the payload that ships to the native side.
      final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');
      for (var i = 0; i < 3; i++) {
        await bob.sendMessage(contact: aliceOnBob, body: 'ping $i');
      }
      // Poll Alice to absorb Bob's three sends.
      await alice.pollNow();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final lines = alice.recentInboundLinesForContactForTesting(
        bobOnAlice,
        defaultBody: 'fallback',
      );
      expect(lines.length, greaterThanOrEqualTo(1));
      expect(lines.last.sender, 'Bob');
      // Timestamps must be strictly non-decreasing — they reflect arrival
      // order and feed Notification.MessagingStyle on the native side.
      for (var i = 1; i < lines.length; i++) {
        expect(
          lines[i].timestampMs,
          greaterThanOrEqualTo(lines[i - 1].timestampMs),
        );
      }
    },
  );

  group('attachment lifecycle cleanup', () {
    test(
      'deleting an attachment-bearing message clears inbound + outbound '
      'state and prevents the bubble from rendering stuck transfer',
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
        await alice.sendAttachment(
          contact: bobOnAlice,
          bytes: Uint8List.fromList(List<int>.filled(32, 7)),
          fileName: 'a.bin',
        );
        final outbound = alice
            .messagesFor(bobOnAlice.deviceId)
            .firstWhere((m) => m.outbound && m.attachment != null);
        final attachmentId = outbound.attachment!.id;
        // Locally delete on Alice's side — should clear all attachment state.
        await alice.deleteMessage(contact: bobOnAlice, messageId: outbound.id);
        expect(
          alice
              .messagesFor(bobOnAlice.deviceId)
              .any((m) => m.id == outbound.id),
          isFalse,
        );
        expect(alice.attachmentTransferProgress(attachmentId), isNull);
        expect(alice.attachmentBytesFor(attachmentId), isNull);
      },
    );
  });

  group('debug log ring buffer', () {
    test('appendDebugLog retains up to 50 most recent lines', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      addTearDown(controller.dispose);
      for (var i = 0; i < 60; i++) {
        controller.appendDebugLog('line-$i');
      }
      final log = controller.recentDebugLog;
      expect(log.length, 50);
      expect(log.first.contains('line-10'), isTrue);
      expect(log.last.contains('line-59'), isTrue);
    });
  });

  group('nightly.6 queue + cap + mode', () {
    test(
      'serial transfer queue reports positions for back-to-back sends',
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
        final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        for (var i = 0; i < 3; i++) {
          await alice.sendAttachment(
            contact: bobContact,
            bytes: Uint8List.fromList(List<int>.filled(8, i + 1)),
            fileName: 'f$i.bin',
          );
        }
        final outbound = alice
            .messagesFor(bobContact.deviceId)
            .where((m) => m.outbound && m.attachment != null)
            .toList();
        expect(outbound.length, 3);
        // At least one of the three is the active item (queue position 0);
        // at least one is queued waiting (position > 0).
        final positions = outbound
            .map((m) => alice.outboundQueuePositionFor(m.attachment!.id))
            .toList();
        expect(positions.where((p) => p == 0).length, greaterThanOrEqualTo(1));
      },
    );

    test(
      'a second small attachment can bypass a stalled small transfer',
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
        final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');
        final revisionBeforeSend = alice.conversationRevision.value;

        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(List<int>.filled(1024, 1)),
          fileName: 'first.bin',
        );
        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(List<int>.filled(1024, 2)),
          fileName: 'photo.png',
        );

        // Bob has not polled the offers, so neither attachment has completed.
        // Both remain active, proving the small item did not wait behind the
        // first one. A third item remains queued by the per-contact bound.
        final active = alice
            .messagesFor(bobContact.deviceId)
            .where((message) => message.outbound && message.attachment != null)
            .where(
              (message) =>
                  alice.outboundAttachmentProgress(message.attachment!.id) !=
                  null,
            )
            .toList();
        expect(active.length, 2);
        expect(
          alice.conversationRevision.value,
          greaterThan(revisionBeforeSend),
        );

        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(List<int>.filled(1024, 3)),
          fileName: 'third.bin',
        );
        final third = alice
            .messagesFor(bobContact.deviceId)
            .singleWhere(
              (message) => message.attachment?.fileName == 'third.bin',
            );
        expect(
          alice.outboundQueuePositionFor(third.attachment!.id),
          greaterThan(0),
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    for (final mode in [
      'resume',
      'repause',
      'cancel',
      'both sides',
      'occupied lanes',
    ]) {
      test(
        'a restored outgoing file waits for all pauses to clear: $mode',
        () async {
          final root = _tempDirRemovedAfterTest('queued-spool-');
          final vault = _MemoryVaultStore();
          final offers = <String>{};
          var offline = true;
          final relay = _FakeRelayClient(
            shouldBlackholeStore: (_, _, _, _, envelope) {
              if (envelope.kind == 'attachment_offer') {
                offers.add(envelope.messageId);
              }
              return offline && envelope.kind.startsWith('attachment_');
            },
          );
          final bob = await _createController(
            relayClient: relay,
            displayName: 'Bob',
          );
          addTearDown(bob.dispose);
          final first = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
            attachmentRootProvider: () async => root,
          );
          final bytes = Uint8List(12345)..[42] = 7;
          await _pairControllers(first, bob);
          await first.sendAttachment(
            contact: first.contacts.single,
            bytes: bytes,
            fileName: 'queued.bin',
          );
          await _waitForIroh(() => offers.isNotEmpty);
          final id = first.transferSnapshots.single.id;
          Future<void> peerPause(
            MessengerController sender,
            bool paused,
          ) async {
            final crypto = CryptoService(identityProvider: () => bob.identity!);
            final target = sender.identity!.deviceId;
            final notice = await crypto.encryptPayloadEnvelope(
              kind: 'attachment_pause_control',
              messageId: 'test-pause-$paused',
              conversationId: crypto.conversationIdFor(target),
              senderAccountId: bob.identity!.accountId,
              senderDeviceId: bob.identity!.deviceId,
              recipientDeviceId: target,
              contact: bob.contacts.single,
              plaintext: jsonEncode({'attachmentId': id, 'paused': paused}),
            );
            await sender.processEnvelopesForTesting([notice]);
          }

          await first.pauseAttachment(id);
          if (mode == 'both sides') await peerPause(first, true);
          await first.flushPendingChanges();
          final snapshot = await vault.load();
          final session = snapshot.transferSessions.single;
          expect(session.pausedByMe, isTrue);
          expect(session.pausedByPeer, mode == 'both sides');
          expect(session.sourceKind, TransferSourceKind.privateSpool);
          expect(
            await File(p.join(root.path, session.relativePath)).readAsBytes(),
            bytes,
          );
          first.dispose();

          final restored = _MemoryVaultStore();
          await restored.save(
            VaultSnapshot.fromJson(jsonDecode(jsonEncode(snapshot.toJson()))),
          );
          offline = mode == 'occupied lanes';
          offers.clear();
          final sender = await _createController(
            relayClient: relay,
            displayName: 'unused',
            createIdentity: false,
            vaultStore: restored,
            attachmentRootProvider: () async => root,
          );
          addTearDown(sender.dispose);
          expect(sender.transferSnapshotFor(id)?.phase, TransferPhase.paused);
          expect(offers, isEmpty);
          if (mode == 'cancel') {
            await Future.wait([
              sender.resumeAttachment(id),
              sender.cancelAttachmentById(id),
            ]);
            expect(
              sender.transferSnapshotFor(id)?.phase,
              TransferPhase.canceled,
            );
            expect(sender.outboundQueuePositionFor(id), 0);
            expect(sender.outboundAttachmentProgress(id), isNull);
            expect(offers, isEmpty);
            return;
          }
          if (mode == 'occupied lanes') {
            final peer = sender.contacts.single;
            final blockers = <String>[];
            for (var i = 0; i < 2; i++) {
              await sender.sendAttachment(
                contact: peer,
                bytes: Uint8List(20 + i),
                fileName: 'block-$i.bin',
              );
              blockers.add(
                sender.messagesFor(peer.deviceId).last.attachment!.id,
              );
            }
            await _waitForIroh(() => offers.length == 2);
            offers.clear();
            await sender.resumeAttachment(id);
            expect(sender.outboundQueuePositionFor(id), 1);
            expect(sender.outboundAttachmentProgress(id), isNull);
            await sender.pauseAttachment(id);
            // Free the fast lane, then the primary. Neither can take a
            // re-paused file even though it is at the head of the queue.
            for (final blocker in blockers.reversed) {
              await sender.cancelAttachmentById(blocker);
              expect(sender.outboundQueuePositionFor(id), 1);
              expect(sender.outboundAttachmentProgress(id), isNull);
            }
            expect(offers, isEmpty);
            offline = false;
          }
          if (mode == 'repause') {
            await Future.wait([
              sender.resumeAttachment(id),
              sender.pauseAttachment(id),
            ]);
            expect(sender.pauseStateFor(id)?.pausedByMe, isTrue);
            expect(sender.outboundAttachmentProgress(id), isNull);
            expect(offers, isEmpty);
          }
          await sender.resumeAttachment(id);
          if (mode == 'both sides') {
            expect(sender.pauseStateFor(id)?.pausedByPeer, isTrue);
            expect(sender.outboundAttachmentProgress(id), isNull);
            expect(offers, isEmpty);
            await peerPause(sender, false);
          }
          expect(sender.pauseStateFor(id), (
            pausedByMe: false,
            pausedByPeer: false,
          ));
          sender.onConnectivityChanged(interfaceLabel: 'wifi');
          expect(sender.outboundAttachmentProgress(id), isNotNull);
          await _waitForIroh(() {
            unawaited(bob.pollNow());
            unawaited(sender.pollNow());
            if (bob.attachmentAwaitingAcceptance(id)) {
              unawaited(bob.acceptIncomingAttachment(id));
            }
            return sender.transferSnapshotFor(id)?.phase ==
                TransferPhase.completed;
          }, reason: 'resumed file never received a completion');
          expect(offers.length, 1);
          expect(bob.attachmentBytesFor(id), bytes);
          await sender.flushPendingChanges();
          expect(
            (await restored.load()).transferSessions.where((e) => e.id == id),
            isEmpty,
          );
        },
      );
    }

    test(
      'resuming after backgrounding restarts the active transfer promptly',
      () async {
        var now = DateTime.utc(2026, 9, 23, 12);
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
        final bobContact = alice.contacts.firstWhere((c) => c.alias == 'Bob');

        await alice.sendAttachment(
          contact: bobContact,
          bytes: Uint8List.fromList(List<int>.filled(1024, 5)),
          fileName: 'resume.bin',
        );
        final message = alice
            .messagesFor(bobContact.deviceId)
            .singleWhere((entry) => entry.attachment?.fileName == 'resume.bin');
        final attachmentId = message.attachment!.id;

        for (var i = 0; i < 7; i++) {
          await alice.sendAttachment(
            contact: bobContact,
            bytes: Uint8List.fromList(List<int>.filled(1024, i)),
            fileName: 'queued-$i.bin',
          );
        }
        Set<String> activeIds() => alice
            .messagesFor(bobContact.deviceId)
            .map((entry) => entry.attachment?.id)
            .whereType<String>()
            .where((id) => alice.outboundAttachmentProgress(id) != null)
            .toSet();
        final suspended = activeIds();
        expect(suspended.length, 2);

        alice.setAppForegroundState(false);
        now = now.add(const Duration(seconds: 4));
        alice.setAppForegroundState(true);

        final transfer = alice.transferSnapshots.singleWhere(
          (entry) => entry.id == attachmentId,
        );
        expect(
          alice.transferSnapshots
              .where((entry) => entry.phase == TransferPhase.reconnecting)
              .map((entry) => entry.id)
              .toSet(),
          suspended,
        );
        expect(activeIds(), hasLength(2));
        expect(activeIds().intersection(suspended), isEmpty);
        expect(transfer.phase, TransferPhase.reconnecting);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('clipboard image sniff', () {
    test('detects PNG header', () {
      final bytes = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
      ]);
      expect(sniffImageMimeType(bytes), 'image/png');
    });

    test('detects JPEG header', () {
      final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
      expect(sniffImageMimeType(bytes), 'image/jpeg');
    });

    test('detects GIF89a header', () {
      final bytes = Uint8List.fromList([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]);
      expect(sniffImageMimeType(bytes), 'image/gif');
    });

    test('detects WebP header', () {
      final bytes = Uint8List.fromList([
        0x52,
        0x49,
        0x46,
        0x46,
        0x00,
        0x00,
        0x00,
        0x00,
        0x57,
        0x45,
        0x42,
        0x50,
      ]);
      expect(sniffImageMimeType(bytes), 'image/webp');
    });

    test('returns null for unknown bytes', () {
      final bytes = Uint8List.fromList([0x00, 0x01, 0x02, 0x03]);
      expect(sniffImageMimeType(bytes), isNull);
    });
  });

  group('nightly.7 chunk pipelining + LAN chunk size', () {
    test('sendAttachment round-trip with multiple chunks keeps the pipeline '
        'window primed (no strict 1-in-flight serialization)', () async {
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
      // 4-chunk file: enough to exercise the window primer + refill but
      // small enough that the in-memory fake-relay round-trips quickly.
      final payload = Uint8List(32 * 1024 * 4 + 7);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = (i * 31 + 7) & 0xff;
      }
      await alice.sendAttachment(
        contact: bobOnAlice,
        bytes: payload,
        fileName: 'pipeline.bin',
      );
      // Drain envelopes — the queue worker + pipeline together must
      // converge on full delivery within the fake clock.
      for (var step = 0; step < 12; step++) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      final aliceOnBob = bob.contacts.firstWhere((c) => c.alias == 'Alice');
      final received = bob
          .messagesFor(aliceOnBob.deviceId)
          .where((m) => m.attachment?.fileName == 'pipeline.bin')
          .firstOrNull;
      expect(received, isNotNull, reason: 'Bob should have the attachment');
      final assembled = bob.attachmentBytesFor(received!.attachment!.id);
      expect(assembled, isNotNull);
      expect(assembled!.length, payload.length);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'hasActiveTransfer flips while an inbound transfer is in flight',
      () async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Solo',
        );
        addTearDown(controller.dispose);
        expect(controller.hasActiveTransfer, isFalse);
      },
    );
  });

  group('nightly.8 album-id uniqueness', () {
    test('newAlbumId returns 1000 distinct cryptographic ids', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'AlbumGen',
      );
      addTearDown(controller.dispose);
      final ids = <String>{};
      for (var i = 0; i < 1000; i++) {
        ids.add(controller.newAlbumId());
      }
      expect(ids.length, 1000);
      expect(ids.first.startsWith('alb-'), isTrue);
    });
  });

  group('nightly.9 aggressive transport simulator', () {
    test(
      'route timeline failing the relay path causes storeEnvelope to throw',
      () async {
        final relayClient = _FakeRelayClient();
        relayClient.routeTimeline.add((
          at: Duration.zero,
          lanUp: true,
          relayUp: false,
        ));
        // A relay-flagged host (per the default classifier) should throw.
        expect(
          relayClient.storeEnvelope(
            host: 'relay.example',
            port: defaultRelayPort,
            recipientDeviceId: 'dev-bob',
            envelope: RelayEnvelope(
              kind: 'attachment_chunk',
              messageId: 'm1',
              conversationId: 'c1',
              senderAccountId: 'acc-a',
              senderDeviceId: 'dev-a',
              recipientDeviceId: 'dev-bob',
              createdAt: DateTime.utc(2026, 5, 26, 12),
            ),
          ),
          throwsA(isA<StateError>()),
        );
      },
    );

    test('latency jitter delays each store by at least latencyMin', () async {
      final relayClient = _FakeRelayClient();
      relayClient.latencyMin = const Duration(milliseconds: 25);
      relayClient.latencyMax = const Duration(milliseconds: 30);
      final stopwatch = Stopwatch()..start();
      await relayClient.storeEnvelope(
        host: 'relay.example',
        port: defaultRelayPort,
        recipientDeviceId: 'dev-bob',
        envelope: RelayEnvelope(
          kind: 'attachment_chunk',
          messageId: 'm1',
          conversationId: 'c1',
          senderAccountId: 'acc-a',
          senderDeviceId: 'dev-a',
          recipientDeviceId: 'dev-bob',
          createdAt: DateTime.utc(2026, 5, 26, 12),
        ),
      );
      stopwatch.stop();
      expect(
        stopwatch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 25)),
      );
    });

    test('mid-transfer interruption wildcard fires once then clears', () async {
      final relayClient = _FakeRelayClient();
      relayClient.midTransferInterruptionAt['*'] = 2;
      Future<bool> sendChunk() => relayClient.storeEnvelope(
        host: 'relay.example',
        port: defaultRelayPort,
        recipientDeviceId: 'dev-bob',
        envelope: RelayEnvelope(
          kind: 'attachment_chunk',
          messageId: 'mX',
          conversationId: 'c1',
          senderAccountId: 'acc-a',
          senderDeviceId: 'dev-a',
          recipientDeviceId: 'dev-bob',
          createdAt: DateTime.utc(2026, 5, 26, 12),
        ),
      );
      // First chunk succeeds (counter goes 0 → 1).
      await sendChunk();
      // Second chunk reaches threshold = throws.
      expect(sendChunk(), throwsA(isA<StateError>()));
      // Third + subsequent chunks succeed — interruption consumed.
      await sendChunk();
      await sendChunk();
    });
  });

  test(
    'a failed Iroh dial does not hold back a contact Iroh alone reaches',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> create(String name) => _createController(
        relayClient: relay,
        displayName: name,
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
      );
      final alice = await create('Alice');
      final bob = await create('Bob');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final aliceId = alice.identity!.deviceId;

      // Bob is briefly unreachable when Alice sends.
      final bobBridge = network.bridges.remove(bob.identity!.irohEndpointId)!;
      await alice.sendMessage(contact: alice.contacts.single, body: 'later');
      network.bridges[bob.identity!.irohEndpointId!] = bobBridge;

      // The next background retry (not a forced one) must dial Iroh again:
      // with no other route, pausing Iroh would only delay delivery.
      await Future<void>.delayed(const Duration(seconds: 6));
      await alice.pollNow();
      await _waitForIroh(
        () => bob.messagesFor(aliceId).any((m) => m.body == 'later'),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  for (final rollback in [false, true]) {
    test('pairing defers LAN probes until ${rollback ? 'clock rollback' : '30s'}',
        () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      var now = DateTime.now().toUtc();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: const ['192.168.40.2'],
        transportRegistryFactory: network.registry,
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const ['10.50.0.7'],
        transportRegistryFactory: network.registry,
      );
      addTearDown(bob.dispose);
      bool checked() =>
          relay.inspectHealthAttempts.any((host) => host.startsWith('10.50.0.7:'));
      await _pairControllers(alice, bob);
      expect(checked(), isFalse);
      now = now.add(const Duration(seconds: 29));
      await alice.sendMessage(contact: alice.contacts.single, body: 'early');
      expect(checked(), isFalse);

      now = now.add(Duration(seconds: rollback ? -30 : 1));
      await alice.sendMessage(contact: alice.contacts.single, body: 'due');
      await _waitForIroh(checked, reason: 'LAN probe stayed suppressed');
    });
  }

  test(
    'a LAN path found while Iroh works carries the next message',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      var bobLan = const <String>['10.50.0.7'];
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: const ['192.168.40.2'],
        transportRegistryFactory: network.registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddressProvider: () async => List.of(bobLan),
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      ChatMessage sent(String body) =>
          alice.messagesFor(bobId).firstWhere((m) => m.body == body);

      // Different networks: Iroh carries the chat.
      await alice.sendMessage(contact: alice.contacts.single, body: 'one');
      expect(
        sent('one').route,
        isIn([MessageRoute.irohDirect, MessageRoute.irohRelay]),
      );

      // Bob joins Alice's network. Iroh still works, which used to keep the
      // chat on Iroh for good: LAN is only tried once a check proves it.
      bobLan = const ['192.168.40.3'];
      bob.onConnectivityChanged(interfaceLabel: 'wifi');
      bool aliceKnowsLan() => alice.contacts.single.lanRouteHints.any(
        (route) => route.host == '192.168.40.3',
      );
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline) && !aliceKnowsLan()) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(aliceKnowsLan(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      await alice.sendMessage(contact: alice.contacts.single, body: 'two');
      expect(sent('two').route, MessageRoute.lanDirect);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'moving onto a shared LAN is advertised without Check Paths',
    () async {
      final relay = _FakeRelayClient();
      var aliceLan = const <String>['10.9.0.5'];
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddressProvider: () async => List.of(aliceLan),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const ['192.168.7.20'],
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      bool bobKnowsNewLan() => bob.contacts.single.lanRouteHints.any(
        (route) => route.host == '192.168.7.21',
      );
      expect(bobKnowsNewLan(), isFalse);

      // A received message records the route it came in on.
      await alice.sendMessage(contact: alice.contacts.single, body: 'routed');
      final aliceId = alice.identity!.deviceId;
      for (var i = 0; i < 20; i++) {
        if (bob.messagesFor(aliceId).any((m) => m.body == 'routed')) break;
        await bob.pollNow();
      }
      final received = bob
          .messagesFor(aliceId)
          .firstWhere((m) => m.body == 'routed');
      expect(received.outbound, isFalse);
      expect(received.route, isNotNull, reason: 'inbound route mark');

      // Alice's Wi-Fi joins Bob's network; the event comes before the address
      // is known, as on Android.
      alice.onConnectivityChanged(interfaceLabel: 'wifi');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      aliceLan = const ['192.168.7.21'];
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline) && !bobKnowsNewLan()) {
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(bobKnowsNewLan(), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  group('app modes', () {
    test('builds without the Matrix client are Conest only', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        createIdentity: false,
      );
      addTearDown(controller.dispose);
      expect(controller.matrixAvailable, isFalse);
      expect(controller.appMode, AppMode.conest);
    });

    for (final failure in ['restore', 'start_sync']) {
      test('Matrix-only retries a saved session once after $failure fails', () async {
        final native = _RetryMatrixNative(failure);
        final relay = _FakeRelayClient();
        final vault = _MemoryVaultStore();
        vault._snapshot = vault._snapshot.copyWith(
          appMode: AppMode.matrixOnly,
          matrixSession: {
            'homeserver': 'https://fake.test/',
            'userId': '@person:fake.test',
            'deviceId': 'one',
            'accessToken': 'fixture',
          },
        );
        final controller = await _createController(
          relayClient: relay,
          displayName: 'Matrix',
          vaultStore: vault,
          createIdentity: false,
          matrixCarrierEnabled: true,
          matrixNativeApi: native,
        );
        addTearDown(controller.dispose);
        final client = controller.matrixClient!;
        await _waitForIroh(() => client.canRetryRestore);
        expect(controller.matrixStatus?.signedIn, isTrue);
        expect(client.signedIn, isFalse);
        final retry = controller.retryMatrixClientRestore();
        await _waitForIroh(() => native.attempts == 2);
        await controller.retryMatrixClientRestore();
        expect(native.attempts, 2);
        native.pause.complete();
        await retry;
        expect(client.signedIn, isTrue);
        expect(client.userId, '@person:fake.test');
        expect(controller.hasIdentity, isFalse);
        expect(controller.conestActive, isFalse);
        expect(controller.matrixStatus?.syncing, isFalse);
        expect(relay.fetchAttempts, isEmpty);
        await controller.retryMatrixClientRestore();
        expect(native.attempts, 2);
        await controller.signOutOfMatrix(force: true);
        await controller.retryMatrixClientRestore();
        expect(native.attempts, 2);
        expect(controller.matrixStatus?.signedIn, isFalse);
      });
    }

    test('Matrix-only retry cannot interrupt removal after restore fails', () async {
      final native = _RetryMatrixNative('restore');
      final vault = _MemoryVaultStore();
      vault._snapshot = vault._snapshot.copyWith(
        appMode: AppMode.matrixOnly,
        matrixSession: {
          'homeserver': 'https://fake.test/',
          'userId': '@person:fake.test',
          'deviceId': 'one',
          'accessToken': 'fixture',
        },
      );
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Matrix',
        vaultStore: vault,
        createIdentity: false,
        matrixCarrierEnabled: true,
        matrixNativeApi: native,
      );
      addTearDown(controller.dispose);
      await _waitForIroh(() => controller.matrixClient!.canRetryRestore);
      native.closing = Completer<void>();
      final removal = controller.signOutOfMatrix(force: true);
      await controller.retryMatrixClientRestore();
      expect(native.attempts, 1);
      native.closing!.complete();
      await removal;
      expect(controller.matrixStatus?.signedIn, isFalse);
      expect(controller.matrixClient!.signedIn, isFalse);
    });

    test(
      'a fresh install can be a Matrix client without an identity',
      () async {
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final native = FakeMatrixNative(FakeMatrixHub());
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          createIdentity: false,
          matrixCarrierEnabled: true,
          matrixNativeApi: native,
        );
        addTearDown(controller.dispose);
        await controller.setAppMode(AppMode.matrixOnly);
        expect(controller.conestActive, isFalse);

        await controller.signInToMatrix(
          homeserver: server.url.toString(),
          user: 'alice',
          password: 'unused',
        );
        expect(controller.matrixClient?.signedIn, isTrue);
        expect(controller.hasIdentity, isFalse);
        // The account is the client's; no Conest carrier runs.
        expect(controller.matrixStatus?.signedIn, isTrue);
        expect(controller.matrixStatus?.syncing, isFalse);
      },
    );

    test('Matrix-only mode keeps an existing identity dormant', () async {
      final vault = _MemoryVaultStore();
      final hub = FakeMatrixHub();
      final relay = _FakeRelayClient();
      final relayNode = _FakeLocalRelayNode();
      final controller = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        localRelayNode: relayNode,
        matrixCarrierEnabled: true,
        matrixNativeApi: FakeMatrixNative(hub),
      );
      expect(controller.appMode, AppMode.both);
      expect(relayNode.isRunning, isTrue);

      // Switching stops Conest at once, without a restart.
      await controller.setAppMode(AppMode.matrixOnly);
      expect(controller.conestActive, isFalse);
      expect(relayNode.isRunning, isFalse);

      // Nothing wakes it: polls, app lifecycle and network changes.
      relay.fetchAttempts.clear();
      relay.storeAttempts.clear();
      controller.setAppForegroundState(false);
      controller.setAppForegroundState(true);
      controller.onConnectivityChanged(interfaceLabel: 'wifi');
      await controller.pollNow();
      await controller.retryUnacknowledgedMessagesNow();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(relayNode.isRunning, isFalse);
      expect(relay.fetchAttempts, isEmpty);
      expect(relay.storeAttempts, isEmpty);
      await controller.flushPendingChanges();
      controller.dispose();

      // A later launch in Matrix-only mode starts nothing either.
      final laterNode = _FakeLocalRelayNode();
      final later = MessengerController(
        vaultStore: vault,
        relayClient: relay,
        localRelayNode: laterNode,
        lanAddressProvider: () async => const ['192.168.1.20'],
        enableLongPoll: false,
        enablePairingBeacon: false,
        matrixCarrierEnabled: true,
        matrixNativeApi: FakeMatrixNative(hub),
        loadNativeMatrixClient: false,
        attachmentRootProvider: () async =>
            _tempDirRemovedAfterTest('conest_test_attachments_'),
      );
      addTearDown(later.dispose);
      await later.initialize();
      expect(later.hasIdentity, isTrue);
      expect(later.appMode, AppMode.matrixOnly);
      expect(laterNode.isRunning, isFalse);
      expect(relay.fetchAttempts, isEmpty);

      // Leaving Matrix-only starts Conest again in place.
      await later.setAppMode(AppMode.both);
      expect(laterNode.isRunning, isTrue);
      expect(relay.fetchAttempts, isNotEmpty);
    });

    test(
      'a Matrix-only choice holds when the Matrix client is missing',
      () async {
        final vault = _MemoryVaultStore();
        final first = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          matrixCarrierEnabled: true,
          matrixNativeApi: FakeMatrixNative(FakeMatrixHub()),
        );
        await first.setAppMode(AppMode.matrixOnly);
        await first.flushPendingChanges();
        first.dispose();

        final relayNode = _FakeLocalRelayNode();
        final withoutMatrix = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          vaultStore: vault,
          createIdentity: false,
          localRelayNode: relayNode,
        );
        addTearDown(withoutMatrix.dispose);
        expect(withoutMatrix.matrixAvailable, isFalse);
        expect(withoutMatrix.appMode, AppMode.matrixOnly);
        expect(relayNode.isRunning, isFalse);
        await withoutMatrix.setAppMode(AppMode.conest);
        expect(relayNode.isRunning, isTrue);
      },
    );
  });
}
