part of 'messenger_controller_test.dart';

class _ForwardVault extends _MemoryVaultStore {
  final queued = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (snapshot.pendingForwards.isNotEmpty && !queued.isCompleted) {
      queued.complete();
      await release.future;
    }
    await super.save(snapshot);
  }
}

class _HolderDecisionVault extends _MemoryVaultStore {
  final staged = Completer<void>();
  final release = Completer<void>();
  bool hold = false;
  bool failForward = false;
  int commits = 0;
  int refused = 0;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    if (failForward && snapshot.pendingForwards.isNotEmpty) {
      refused++;
      throw const FileSystemException('Cannot commit the forward');
    }
    if (hold && !staged.isCompleted) {
      staged.complete();
      await release.future;
    }
    await super.saveContactDecision(snapshot, current);
    if (hold) commits++;
  }

  void unblock() {
    if (!release.isCompleted) release.complete();
  }
}

class _ReplyVault extends _MemoryVaultStore {
  final queued = <String>{};

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    for (final entry in snapshot.pendingForwards) {
      if (entry.fromDeviceId.startsWith('iroh:')) {
        queued.add(entry.envelope.messageId);
      }
    }
    await super.save(snapshot);
  }
}

class _HeldMatrixLogin extends FakeMatrixNative {
  _HeldMatrixLogin() : super(FakeMatrixHub());
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'login_password' && !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    return super.request(op, parameters, timeout);
  }
}

class _IndependentMatrixLogin extends FakeMatrixNative {
  _IndependentMatrixLogin(super.hub, this.subject);
  final String subject;
  bool refuse = false;
  Completer<void>? wait;
  final restoreStarted = Completer<void>();
  Completer<void>? holdRestore;
  int attempts = 0;
  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'restore' && holdRestore != null) {
      if (!restoreStarted.isCompleted) restoreStarted.complete();
      await holdRestore!.future;
      throw StateError('Saved login unavailable');
    }
    if (op != 'login_password') return super.request(op, parameters, timeout);
    attempts++;
    expect(parameters['password'], 'local-$subject');
    expect(parameters, isNot(contains('accessToken')));
    expect(parameters, isNot(contains('session')));
    await wait?.future;
    if (refuse) throw StateError('Provider refused a new login');
    final session = await super.request(op, parameters, timeout);
    return {...session, 'accessToken': 'issued-for-$subject'};
  }
}

class _MatrixHintDevices {
  final hub = FakeMatrixHub();
  final sourceVault = _MemoryVaultStore();
  final targetVault = _MemoryVaultStore();
  final address = '@reader:fake.test';
  late final sourceApi = _IndependentMatrixLogin(hub, 'source');
  late final targetApi = _IndependentMatrixLogin(hub, 'target');
  late final MessengerController source;
  late final MessengerController target;
  late final FakeHomeserver server;
  late final Map<String, dynamic> original;
  var now = DateTime.now().toUtc();

  String get id => source.identity!.deviceId;
  PrivateMatrixLoginHint? review() =>
      target.privateHolderEditor(id)?.matrixLogin;

  Future<void> start() async {
    server = await FakeHomeserver.start();
    addTearDown(server.close);
    final relay = _FakeRelayClient();
    final network = _InProcessIrohNetwork();
    Future<MessengerController> create(
      _IndependentMatrixLogin api,
      _MemoryVaultStore vault,
    ) async {
      final device = await _createController(
        relayClient: relay,
        displayName: api.subject,
        vaultStore: vault,
        matrixCarrierEnabled: true,
        matrixNativeApi: api,
        nowProvider: () => now,
        transportRegistryFactory: network.registry,
      );
      addTearDown(device.dispose);
      return device;
    }

    source = await create(sourceApi, sourceVault);
    target = await create(targetApi, targetVault);
    expect(review(), isNull);
    final qr = await target.startLinkAsNewDevice();
    await source.startLinkFromQrCode(qr);
    await _waitForIroh(
      () => target.linkCode != null && source.linkCode != null,
    );
    await target.confirmLinkCode();
    await source.confirmLinkCode();
    await _waitForIroh(
      () =>
          target.linkState == LinkState.linked && target.ownDevices.length == 1,
    );
    expect(review(), isNull);
    now = now.add(const Duration(seconds: 1));
    await source.signInToMatrix(
      homeserver: server.url.toString(),
      user: address,
      password: 'local-source',
    );
    await source.flushPendingChanges();
    original = {...sourceVault._snapshot.matrixSession!};
    expect(original['accessToken'], 'issued-for-source');
    await _waitForIroh(() {
      unawaited(target.pollNow());
      return target.ownDevices.single.matrixAddress != null;
    }, reason: 'sibling did not advertise its Matrix address');
    expect(
      jsonEncode(targetVault._snapshot.toJson()),
      isNot(contains('issued-for-source')),
    );
    expect(review()?.userId, address);
  }
}

class _ForwardFixture {
  final relay = _FakeRelayClient();
  final network = _InProcessIrohNetwork();
  late final MessengerController holder;
  late final MessengerController client;
  late TransportRegistry registry;
  late TransportRegistry clientRegistry;
  var now = DateTime.now().toUtc();
  final entered = Completer<void>();
  final release = Completer<void>();
  final attempts = <String>[];
  static const first = 'first.example.org';
  static const second = 'second.example.org';
  static const target = 'dev-remote';
  final endpoint = 'a' * 64;
  int sequence = 0;

  Future<void> start({
    bool sibling = false,
    VaultStore? vault,
    XmppNetwork? xmpp,
  }) async {
    holder = await _createController(
      relayClient: relay,
      displayName: 'Holder',
      vaultStore: vault,
      xmppNetwork: xmpp,
      nowProvider: () => now,
      transportRegistryFactory: (identity) async =>
          registry = (await network.registry(identity))!,
    );
    addTearDown(holder.dispose);
    client = await _createController(
      relayClient: relay,
      displayName: 'Client',
      xmppNetwork: xmpp,
      nowProvider: () => now,
      transportRegistryFactory: (identity) async =>
          clientRegistry = (await network.registry(identity))!,
    );
    addTearDown(client.dispose);
    if (sibling) {
      final qr = await client.startLinkAsNewDevice();
      await holder.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => holder.linkCode != null && client.linkCode != null,
      );
      await client.confirmLinkCode();
      await holder.confirmLinkCode();
      await _waitForIroh(
        () =>
            client.linkState == LinkState.linked &&
            holder.ownDevices.isNotEmpty &&
            client.ownDevices.isNotEmpty,
      );
    } else {
      await _pairControllers(client, holder);
      await consent(true);
    }
    addTearDown(unblock);
    relay.storeGateFor = (envelope) {
      if (envelope.recipientDeviceId != target || entered.isCompleted) {
        return null;
      }
      entered.complete();
      return release.future;
    };
    relay.shouldFailStore = (host, _, _, _, envelope) {
      if (envelope.recipientDeviceId != target) return false;
      attempts.add(host);
      return host == first;
    };
  }

  void unblock() {
    if (!release.isCompleted) release.complete();
  }

  Future<void> consent(bool value) {
    final peer = holder.contacts.single;
    return holder.updateContactRoutingPreferences(
      peer.deviceId,
      peer.routing.copyWith(carryForContact: value),
    );
  }

  RelayEnvelope replyEnvelope(
    String id, {
    String sender = target,
    String account = 'acc-remote',
  }) => RelayEnvelope(
    kind: 'direct_message',
    messageId: id,
    conversationId: 'c',
    senderAccountId: account,
    senderDeviceId: sender,
    recipientDeviceId: client.identity!.deviceId,
    createdAt: now,
    nonceBase64: base64Encode(Uint8List(12)),
    ciphertextBase64: base64Encode(Uint8List(4)),
    macBase64: base64Encode(Uint8List(16)),
  );

  PendingForward savedReply(
    String id, {
    String sender = target,
    String account = 'acc-remote',
  }) => PendingForward(
    fromDeviceId: 'iroh:$endpoint',
    toDeviceId: client.identity!.deviceId,
    envelope: replyEnvelope(id, sender: sender, account: account),
    hints: const {},
    receivedAt: now,
    lastAttemptAt: now,
    attempts: 1,
  );

  Future<void> reply(String id) async {
    final inner = replyEnvelope(id);
    final bridge = network.bridges[holder.identity!.irohEndpointId!]!;
    bridge._inbound.add(
      IrohBridgeInbound(
        senderEndpointId: endpoint,
        bytes: Uint8List.fromList(
          utf8.encode(
            jsonEncode({'conestForwarded': 1, 'envelope': inner.toJson()}),
          ),
        ),
        relayed: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await holder.flushPendingChanges();
  }

  Future<void> request({
    bool iroh = false,
    bool onlyFirst = false,
    String recipient = target,
    Map<String, dynamic>? hints,
    MessageRoute? route,
    String? claimedAccount,
    String messageId = 'held-forward',
    void Function(Map<String, dynamic>)? editInner,
  }) async {
    final me = client.identity!;
    final peer = client.ownDevices.isEmpty
        ? client.contacts.single
        : client.ownDevices.single;
    final crypto = CryptoService(identityProvider: () => me);
    final inner = RelayEnvelope(
      kind: 'direct_message',
      messageId: messageId,
      conversationId: 'c',
      senderAccountId: claimedAccount ?? me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: recipient,
      createdAt: now,
      nonceBase64: base64Encode(Uint8List(12)),
      ciphertextBase64: base64Encode(Uint8List(4)),
      macBase64: base64Encode(Uint8List(16)),
    );
    final request = inner.toJson();
    editInner?.call(request);
    final envelope = await crypto.encryptPayloadEnvelope(
      kind: 'forward_request',
      messageId: 'fwd-${++sequence}',
      conversationId: crypto.conversationIdFor(peer.deviceId),
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: peer.deviceId,
      contact: peer,
      createdAt: now,
      plaintext: jsonEncode({
        'v': 1,
        'to': recipient,
        'envelope': request,
        'hints':
            hints ??
            {
              if (iroh) 'iroh': endpoint,
              'routes': [
                for (final host in [first, if (!onlyFirst && !iroh) second])
                  PeerEndpoint(
                    kind: PeerRouteKind.relay,
                    host: host,
                    port: defaultRelayPort,
                  ).toJson(),
              ],
            },
      }),
    );
    if (route != null) {
      await holder.processEnvelopesForTesting([envelope], route: route);
      return;
    }
    relay.deliverDirectly(peer.deviceId, envelope);
    await holder.pollNow();
  }

  Future<void> startXmppSiblings(_MemoryVaultStore vault) async {
    final server = FakeXmppServer()
      ..addAccount('holder', 'one')
      ..addAccount('client', 'two')
      ..addAccount('other', 'three');
    await start(
      sibling: true,
      vault: vault,
      xmpp: XmppNetwork(
        connector: server.connect,
        webSocketConnector: server.connectWebSocket,
        webSocketLookup: null,
      ),
    );
    await holder.enableXmppCarrier(jid: 'holder@xmpp.test', password: 'one');
    await client.enableXmppCarrier(jid: 'client@xmpp.test', password: 'two');
    await holder.updateContactRoutingPreferences(
      client.identity!.deviceId,
      holder.ownDevices.single.routing.copyWith(carryForContact: true),
    );
    await _waitForIroh(() {
      unawaited(holder.pollNow());
      unawaited(client.pollNow());
      return holder.xmppChannel?.state == XmppCarrierState.connected &&
          client.xmppChannel?.state == XmppCarrierState.connected &&
          holder.ownDevices.single.carrierAddress(TransportKind.xmpp) ==
              client.xmppChannel!.localAddress;
    });
  }

  PrivateHolderReview? review(PrivateHolderMode mode) =>
      holder.reviewPrivateHolder(
        deviceId: client.identity!.deviceId,
        kind: TransportKind.xmpp,
        mode: mode,
      );
}

void registerForwardBrokerCases() {
  registerM45LocalSessionCases();
  group('forward broker', () {
    void fill(Map<String, dynamic> inner, int size) {
      inner['conversationId'] = 'чат-📍';
      inner['ciphertextBase64'] = '';
      final remaining = size - utf8.encode(jsonEncode(inner)).length;
      inner['ciphertextBase64'] = 'A' * remaining;
      expect(utf8.encode(jsonEncode(inner)), hasLength(size));
    }

    test(
      'M45 a sparse request cannot queue a larger normalized frame',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        const limit = 64 * 1024;
        Future<void> sparse(int size) => f.request(
          route: MessageRoute.conestRelay,
          onlyFirst: true,
          editInner: (inner) {
            fill(inner, size);
            inner.removeWhere((_, value) => value == null);
            expect(utf8.encode(jsonEncode(inner)).length, lessThan(limit));
          },
        );
        await sparse(limit + 1);
        await f.holder.flushPendingChanges();
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        expect(f.attempts, isEmpty);
        expect(vault._snapshot.forwardUsage, isNull);
        await sparse(limit);
        await _waitForIroh(() => f.attempts.isNotEmpty);
        await f.holder.flushPendingChanges();
        expect(f.attempts, [_ForwardFixture.first]);
        final sender = f.client.identity!.deviceId;
        expect(vault._snapshot.forwardUsage!.usageOf(sender), (1, limit));
      },
    );

    test('M45 ignored request fields cannot reduce the sender debit', () async {
      final vault = _MemoryVaultStore();
      final f = _ForwardFixture();
      await f.start(vault: vault);
      f.unblock();
      const limit = 64 * 1024;
      Future<void> extended(int size) => f.request(
        route: MessageRoute.conestRelay,
        onlyFirst: true,
        editInner: (inner) {
          inner['extra'] = '旧' * 24;
          fill(inner, size);
        },
      );
      await extended(limit + 1);
      await f.holder.flushPendingChanges();
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(f.attempts, isEmpty);
      expect(vault._snapshot.forwardUsage, isNull);
      await extended(limit);
      await _waitForIroh(() => f.attempts.isNotEmpty);
      await f.holder.flushPendingChanges();
      final stored = vault._snapshot.pendingForwards.single;
      expect(stored.envelope.toJson(), isNot(contains('extra')));
      final sender = f.client.identity!.deviceId;
      expect(vault._snapshot.forwardUsage!.usageOf(sender), (1, limit));
    });

    test(
      'M45 restored requests and replies honor the encoded byte limit',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final request = f.holder.pendingForwardsForTesting.single;
        final reply = f.savedReply('reply');
        final usage = vault._snapshot.forwardUsage;
        PendingForward sized(PendingForward original, int size) {
          final row = original.toJson();
          final inner = row['envelope'] as Map<String, dynamic>;
          inner['messageId'] = '${inner['messageId']}-$size';
          fill(inner, size);
          return PendingForward.tryFromJson(row)!;
        }

        const limit = 64 * 1024;
        final parked = [sized(request, limit + 1), sized(reply, limit + 1)];
        final due = [sized(request, limit), sized(reply, limit)];
        vault._snapshot = vault._snapshot.copyWith(
          pendingForwards: [...parked, ...due],
        );
        await f.holder.initialize(requireUnlock: true);
        await f.holder.pollNow();
        f.now = f.now.add(const Duration(seconds: 30));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => !due.any(f.holder.pendingForwardsForTesting.contains),
        );
        await f.holder.flushPendingChanges();
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting, [
          ...parked.map(same),
          isA<PendingForward>().having((r) => r.attempts, 'attempts', 2),
        ]);
        expect(vault._snapshot.forwardUsage, same(usage));
        f.now = f.now.add(const Duration(days: 8));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
      },
    );

    test(
      'link grants cannot import private holder choices or own peers',
      () async {
        final f = _ForwardFixture();
        await f.start();
        final contact = f.holder.contacts.single;
        final raw = contact.toJson();
        final routing = Map<String, dynamic>.from(raw['routing'] as Map)
          ..['privateHolder'] = const PrivateHolderSettings.off().toJson();
        final imported = {
          ...raw,
          'routing': routing,
          'transportIdentityVerifiedAt': '2026-10-10T00:00:00Z',
        };
        final self = f.holder.identity!.deviceId;
        final contacts = importLinkContacts([
          null,
          {'deviceId': 'malformed'},
          {...raw, 'deviceId': self},
          {...raw, 'ownDevice': true},
          {...raw, 'accountAnchorDeviceId': 'other'},
          {...raw, 'pendingVerification': true},
          {...raw, 'accountKeysDiffer': true},
          {...raw, 'replacedByDeviceId': 'other'},
          {...raw, 'pairingState': 'declined'},
          {...raw, 'pairingState': 'unrecognized'},
          imported,
        ], self);
        expect(contacts.single.deviceId, contact.deviceId);
        expect(contacts.single.routing.privateHolder.isLegacy, isTrue);
        expect(contacts.single.ownDevice, isFalse);
        expect(contacts.single.transportIdentityVerifiedAt, isNull);
        expect(imported, contains('transportIdentityVerifiedAt'));
        final legacy = Map.of(raw)..remove('pairingState');
        expect(importLinkContacts([legacy], self).single.canShareOnLink, isTrue);
        expect(routing, contains('privateHolder'));
        expect(
          importLinkContacts([...List.filled(4096, null), raw], self),
          isEmpty,
        );
        final forged = contact.copyWith(
          routing: contact.routing.copyWith(
            privateHolder: const PrivateHolderSettings.off(),
          ),
        );
        expect(forged.toJson()['routing'], isNot(contains('privateHolder')));
      },
    );

    test(
      'an authenticated requester cannot borrow another account id',
      () async {
        final f = _ForwardFixture();
        await f.start(sibling: true);
        f.unblock();
        await f.request(claimedAccount: 'someone-else');
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        expect(f.attempts, isEmpty);
        await f.request();
        await _waitForIroh(() => f.attempts.length == 2);
      },
    );

    test('M45 forwarding shares one durable charge and entry', () async {
      final f = _ForwardFixture();
      final vault = _HolderDecisionVault();
      addTearDown(vault.unblock);
      await f.start(vault: vault);
      final sender = f.client.identity!.deviceId;
      await f.holder.flushPendingChanges();
      vault.hold = true;
      final request = f.request(route: MessageRoute.viaContact);
      await vault.staged.future.timeout(const Duration(seconds: 5));
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(vault._snapshot.forwardUsage, isNull);
      expect(f.entered.isCompleted, isFalse);
      vault.unblock();
      await request;
      await f.entered.future.timeout(const Duration(seconds: 5));
      final row = vault._snapshot.pendingForwards.single;
      final size = utf8.encode(jsonEncode(row.envelope.toJson())).length;
      final charge = (1, size);
      expect(vault._snapshot.forwardUsage!.usageOf(sender), charge);
      final json = vault._snapshot.toJson();
      expect(
        VaultSnapshot.fromJson(json).forwardUsage!.usageOf(sender),
        charge,
      );
      json.remove('forwardUsageV1');
      expect(
        VaultSnapshot.fromJson(json).forwardUsage!.usageOf(sender),
        charge,
      );
      json['forwardUsageV1'] = null;
      expect(VaultSnapshot.fromJson(json).forwardUsage!.blocked, isTrue);
      await f.request(route: MessageRoute.viaContact);
      expect(vault._snapshot.forwardUsage!.usageOf(sender), charge);
      f.unblock();
      await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
      await f.holder.flushPendingChanges();
      await f.holder.initialize();
      expect(vault._snapshot.pendingForwards, isEmpty);
      expect(vault._snapshot.forwardUsage!.usageOf(sender), charge);
      await f.request(route: MessageRoute.viaContact);
      expect(vault._snapshot.forwardUsage!.usageOf(sender), (2, size * 2));
      await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
    });

    test('M45 failed forwarding write allows one clean retry', () async {
      final f = _ForwardFixture();
      final vault = _HolderDecisionVault();
      await f.start(vault: vault);
      vault.failForward = true;
      await f.request(route: MessageRoute.viaContact);
      expect(vault.refused, 1);
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(vault._snapshot.forwardUsage, isNull);
      await f.holder.retryUnacknowledgedMessagesNow();
      expect(f.entered.isCompleted, isFalse);
      vault.failForward = false;
      f.unblock();
      await f.request(route: MessageRoute.viaContact);
      await _waitForIroh(() => f.attempts.length == 2);
      final sender = f.client.identity!.deviceId;
      expect(vault._snapshot.forwardUsage!.usageOf(sender)!.$1, 1);
    });

    test(
      'M45 accepted direct traffic alone learns a fresh return route',
      () async {
        final f = _ForwardFixture();
        await f.start();
        final holder = f.holder;
        final me = f.client.identity!;
        final peer = f.client.contacts.single;
        final crypto = CryptoService(identityProvider: () => me);
        Future<RelayEnvelope> seal(String id, {bool receipt = false}) async {
          final envelope = await crypto.encryptPayloadEnvelope(
            kind: receipt ? 'ack' : 'direct_message',
            messageId: id,
            conversationId: crypto.conversationIdFor(peer.deviceId),
            senderAccountId: me.accountId,
            senderDeviceId: me.deviceId,
            recipientDeviceId: peer.deviceId,
            contact: peer,
            acknowledgedMessageId: receipt ? 'ack-target' : null,
            plaintext: receipt
                ? jsonEncode({
                    'receipt': 'delivered',
                    'acknowledgedMessageId': 'ack-target',
                  })
                : 'forwarded locally',
            createdAt: f.now,
          );
          return envelope.sealed();
        }

        Future<void> receive(
          Map<String, dynamic> inner,
          String endpoint,
        ) async {
          final accepted = await holder.handleForwardedForTesting(
            TransportInboundEnvelope(
              transport: TransportKind.iroh,
              path: TransportPathKind.relayed,
              senderTransportIdentity: endpoint,
              receivedAt: f.now,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({'conestForwarded': 1, 'envelope': inner}),
                ),
              ),
            ),
          );
          expect(accepted, isTrue);
        }

        String? route() => holder.forwardReturnForTesting(me.deviceId);
        final first = await seal('forwarded-first');
        final next = 'b' * 64;
        await receive(first.toJson(), f.endpoint);
        expect(route(), f.endpoint);
        await receive(first.toJson(), next);
        expect(route(), f.endpoint);
        final broken = (await seal('interrupted-copy')).toJson()
          ..['ciphertextBase64'] = '';
        await receive(broken, next);
        expect(route(), f.endpoint);
        final receipt = await seal('forwarded-receipt', receipt: true);
        await receive(receipt.toJson(), next);
        expect(route(), next);
        await receive(receipt.toJson(), f.endpoint);
        expect(route(), next);
      },
    );

    test('M45 delayed return routes retain arrival order and expiry', () async {
      final f = _ForwardFixture();
      await f.start();
      final holder = f.holder;
      final contact = holder.contacts.single;
      String? route() => holder.forwardReturnForTesting(contact.deviceId);
      bool Function() prepare(String value) =>
          holder.prepareForwardReturnForTesting(contact, value * 64)!;

      final older = prepare('a');
      final latest = prepare('b');
      expect(latest(), isTrue);
      expect(latest(), isFalse);
      expect(older(), isFalse);
      expect(route(), 'b' * 64);
      final start = f.now;
      final early = prepare('c');
      f.now = start.subtract(const Duration(microseconds: 1));
      expect(early(), isFalse);
      expect(route(), isNull);
      f.now = start;
      expect(early(), isFalse);
      final expired = prepare('d');
      final delayed = prepare('e');
      f.now = start.add(const Duration(days: 6));
      expect(delayed(), isTrue);
      expect(route(), 'e' * 64);
      f.now = start.add(const Duration(days: 7));
      expect(route(), isNull);
      expect(expired(), isFalse);
    });

    for (final revoke in [true, false]) {
      test(
        'a delayed return path cannot outlive its own-device grant, revoke=$revoke',
        () async {
          final f = _ForwardFixture();
          await f.start(sibling: true);
          final holder = f.holder;
          final sender = await _createController(
            relayClient: f.relay,
            displayName: 'External',
            transportRegistryFactory: f.network.registry,
          );
          addTearDown(sender.dispose);
          await _pairControllers(holder, sender);
          final peer = holder.contacts.singleWhere(
            (contact) => contact.deviceId == sender.identity!.deviceId,
          );
          final sibling = holder.ownDevices.single;
          final endpoint = sibling.irohEndpointId!;
          final delayed = holder.prepareForwardReturnForTesting(
            peer,
            endpoint,
          )!;
          expect(
            holder.prepareForwardReturnForTesting(peer, endpoint)!(),
            isTrue,
          );
          if (revoke) {
            await holder.revokeAccountDevice(sibling.deviceId);
          } else {
            expect(
              await holder.withdrawPrivateHolder(sibling.deviceId),
              isTrue,
            );
          }
          expect(delayed(), isFalse);
          final live = holder.contacts.singleWhere(
            (contact) => contact.deviceId == peer.deviceId,
          );
          // An unrelated external forwarder remains eligible for replies.
          expect(
            holder.prepareForwardReturnForTesting(live, f.endpoint)!(),
            isTrue,
          );
        },
      );
    }

    test(
      'withdrawal cancels a held sibling and survives a generic edit and restart',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(sibling: true, vault: vault);
        final id = f.client.identity!.deviceId;
        final stale = f.holder.ownDevices.single.routing;
        await f.request();
        await f.entered.future.timeout(const Duration(seconds: 5));
        final withdrawal = f.holder.withdrawPrivateHolder(id);
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        expect(await withdrawal, isTrue);
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        await f.holder.updateContactRoutingPreferences(
          id,
          stale.copyWith(carryForContact: true),
        );
        await f.request();
        await f.holder.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson())),
        );
        await f.holder.initialize(requireUnlock: true);
        expect(f.holder.ownDevices.single.routing.privateHolder.denied, isTrue);
        await f.request();
        await f.holder.retryUnacknowledgedMessagesNow();
        expect(f.attempts, [_ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting, isEmpty);
      },
    );

    test(
      'owner proof follows failed retries but never a replacement pairing',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final row = f.holder.pendingForwardsForTesting.single;
        expect(row.ownerBinding, matches(RegExp(r'^[0-9a-f]{64}$')));
        vault._snapshot = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson())),
        );
        await f.holder.initialize(requireUnlock: true);
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        await f.holder.flushPendingChanges();
        final second = f.holder.pendingForwardsForTesting.single;
        expect(second.ownerBinding, row.ownerBinding);
        vault._snapshot = vault._snapshot.copyWith(
          contacts: [
            vault._snapshot.contacts.single.copyWith(
              pairingRequestId: 'new-pairing',
            ),
          ],
        );
        await f.holder.initialize(requireUnlock: true);
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting.single.attempts, 2);
      },
    );

    test(
      'M45 a new confirmation time cannot inherit queued forwarding work',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final held = vault._snapshot;
        final peer = held.contacts.single;
        final usage = held.forwardUsage!.usageOf(peer.deviceId);
        final proof = held.pendingForwards.single.ownerBinding;
        final reply = PendingForward.tryFromJson({
          ...f.savedReply('paired-reply').toJson(),
          'ownerBinding': proof,
        })!;
        Future<void> reload(ContactRecord contact) async {
          final updated = held.copyWith(
            contacts: [contact],
            pendingForwards: [...held.pendingForwards, reply],
          );
          vault._snapshot = VaultSnapshot.fromJson(
            jsonDecode(jsonEncode(updated.toJson())),
          );
          await f.holder.initialize(requireUnlock: true);
          await f.holder.pollNow();
          await f.holder.retryUnacknowledgedMessagesNow();
          await Future<void>.delayed(Duration.zero);
        }

        f.now = f.now.add(const Duration(minutes: 20));
        for (final change in [-1, 1]) {
          final replacement = ContactRecord.fromJson({
            ...peer.toJson(),
            'trustedAt': peer.trustedAt
                .add(Duration(seconds: change))
                .toIso8601String(),
          });
          expect(replacement.pairingRequestId, peer.pairingRequestId);
          await reload(replacement);
          expect(f.attempts, [_ForwardFixture.first]);
          final rows = f.holder.pendingForwardsForTesting;
          expect(rows, hasLength(2));
          for (final row in rows) {
            expect(row.ownerBinding, proof);
            expect(row.attempts, 1);
          }
          await f.holder.flushPendingChanges();
          expect(vault._snapshot.forwardUsage!.usageOf(peer.deviceId), usage);
        }
        await reload(peer.copyWith(alias: 'Display only'));
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
      },
    );

    test(
      'M45 a reconfirmed destination cannot inherit a pending request',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        final remote = await _createController(
          relayClient: f.relay,
          displayName: 'Destination',
          nowProvider: () => f.now,
          transportRegistryFactory: f.network.registry,
        );
        addTearDown(remote.dispose);
        await _pairControllers(f.holder, remote);
        final destination = remote.identity!.deviceId;
        f.network.blockedPairs.add((
          f.holder.identity!.irohEndpointId!,
          remote.identity!.irohEndpointId!,
        ));
        f.relay.shouldFailStore = (_, _, _, target, _) => target == destination;
        await f.request(recipient: destination, onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final prior = vault._snapshot;
        final previous = prior.contacts.singleWhere(
          (contact) => contact.deviceId == destination,
        );
        final fresh = ContactRecord.fromJson({
          ...previous.toJson(),
          'trustedAt': previous.trustedAt
              .add(const Duration(seconds: 1))
              .toIso8601String(),
        });
        vault._snapshot = prior.copyWith(
          contacts: [
            for (final contact in prior.contacts)
              contact.deviceId == destination ? fresh : contact,
          ],
        );
        await f.holder.initialize(requireUnlock: true);
        await f.holder.pollNow();
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.holder.pendingForwardsForTesting.single.attempts, 1);
        await f.holder.flushPendingChanges();
        vault._snapshot = vault._snapshot.copyWith(contacts: prior.contacts);
        await f.holder.initialize(requireUnlock: true);
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
      },
    );

    test(
      'M45 an original owner proof survives upgrade with its queue untouched',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final held = vault._snapshot;
        final me = held.identity!;
        final peer = held.contacts.single;
        final row = held.pendingForwards.single;
        final legacy = hashes.sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  'forward-owner-v1',
                  me.accountId,
                  me.accountKeyPublicBase64,
                  me.deviceId,
                  me.publicKeyBase64,
                  me.signingPublicKeyBase64,
                  null,
                  [
                    peer.deviceId,
                    peer.accountId,
                    peer.publicKeyBase64,
                    peer.signingPublicKeyBase64,
                    peer.pairingRequestId,
                    peer.revivedAt?.microsecondsSinceEpoch,
                    peer.ownDevice,
                  ],
                  [row.toDeviceId],
                ]),
              ),
            )
            .toString();
        final prior = PendingForward.tryFromJson({
          ...row.toJson(),
          'ownerBinding': legacy,
        })!;
        vault._snapshot = held.copyWith(pendingForwards: [prior]);
        await f.holder.initialize(requireUnlock: true);
        await f.holder.pollNow();
        expect(f.holder.pendingForwardsForTesting.single.ownerBinding, legacy);
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        await f.holder.flushPendingChanges();
        final saved = vault._snapshot;
        expect(saved.pendingForwards.single.ownerBinding, legacy);
        expect(
          saved.forwardUsage!.usageOf(peer.deviceId),
          held.forwardUsage!.usageOf(peer.deviceId),
        );
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
      },
    );

    for (final withdraw in [false, true]) {
      test(
        'pending holder consent stays private until publication, withdraw=$withdraw',
        () async {
          final vault = _HolderDecisionVault();
          addTearDown(vault.unblock);
          final f = _ForwardFixture();
          await f.startXmppSiblings(vault);
          final holder = f.holder;
          final id = f.client.identity!.deviceId;
          expect(await holder.withdrawPrivateHolder(id), isTrue);
          final pending = f.review(PrivateHolderMode.relay)!;
          vault.hold = true;
          final commit = holder.confirmPrivateHolder(pending, consent: true);
          await vault.staged.future.timeout(const Duration(seconds: 5));
          expect(holder.ownDevices.single.routing.privateHolder.denied, isTrue);
          expect(f.review(PrivateHolderMode.merge), isNull);
          final withdrawal = withdraw ? holder.withdrawPrivateHolder(id) : null;
          if (!withdraw) f.now = f.now.add(const Duration(minutes: 2));
          vault.unblock();
          expect(await commit, isFalse);
          if (withdrawal != null) expect(await withdrawal, isTrue);
          expect(vault.commits, 0);
          await holder.flushPendingChanges();
          final stored = vault._snapshot.contacts.singleWhere(
            (contact) => contact.deviceId == id,
          );
          expect(stored.routing.privateHolder.denied, isTrue);
          expect(holder.ownDevices.single.routing.privateHolder.denied, isTrue);
          final fresh = f.review(PrivateHolderMode.merge)!;
          expect(
            await holder.confirmPrivateHolder(fresh, consent: true),
            isTrue,
          );
          expect(vault.commits, 1);
        },
      );
    }

    test(
      'a changed login invalidates a holder review before adapter disposal',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        final holder = f.holder;
        await holder.flushPendingChanges();
        final pending = f.review(PrivateHolderMode.relay)!;
        final active = holder.xmppChannel;
        final saved = vault._snapshot.carrierAccounts['xmpp']!;
        // Model the interval between a vault login update and disposal.
        // Leave the adapter, JID, resource, and limiter unchanged.
        final login = saved['password'];
        try {
          saved['password'] = 'updated';
          expect(holder.xmppCarrierConfig!.password, 'updated');
          expect(holder.xmppChannel, same(active));
          expect(
            await holder.confirmPrivateHolder(pending, consent: true),
            isFalse,
          );
          expect(f.review(PrivateHolderMode.relay), isNull);
          expect(
            holder.ownDevices.single.routing.privateHolder.isLegacy,
            isTrue,
          );
        } finally {
          saved['password'] = login;
        }
        expect(f.review(PrivateHolderMode.merge), isNotNull);
      },
    );

    test(
      'an account review is single use and bound to the exact live login',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        final id = f.client.identity!.deviceId;
        final holder = f.holder;
        expect(f.review(PrivateHolderMode.replace), isNull);
        final first = f.review(PrivateHolderMode.merge)!;
        final second = f.review(PrivateHolderMode.relay)!;
        expect(
          await holder.confirmPrivateHolder(first, consent: true),
          isFalse,
        );
        expect(
          await holder.confirmPrivateHolder(second, consent: false),
          isFalse,
        );
        expect(
          await holder.confirmPrivateHolder(second, consent: true),
          isFalse,
        );
        final expired = f.review(PrivateHolderMode.merge)!;
        f.now = f.now.add(const Duration(minutes: 2));
        expect(
          await holder.confirmPrivateHolder(expired, consent: true),
          isFalse,
        );
        final approved = f.review(PrivateHolderMode.relay)!;
        expect(
          await holder.confirmPrivateHolder(approved, consent: true),
          isTrue,
        );
        expect(
          holder.privateHolderMode(id, TransportKind.xmpp),
          PrivateHolderMode.relay,
        );
        final prefs = holder.ownDevices.single.routing;
        final stored = jsonEncode(prefs.privateHolder.toJson());
        expect(stored, isNot(contains('xmpp.test')));
        expect(stored, isNot(contains(id)));
        expect(stored, isNot(contains('password')));
        final stale = f.review(PrivateHolderMode.merge)!;
        await holder.enableXmppCarrier(
          jid: 'other@xmpp.test',
          password: 'three',
        );
        expect(
          await holder.confirmPrivateHolder(stale, consent: true),
          isFalse,
        );
        expect(
          holder.privateHolderMode(id, TransportKind.xmpp),
          PrivateHolderMode.off,
        );
        await f.request(route: MessageRoute.xmppCarrier);
        expect(f.attempts, isEmpty);
        expect(holder.pendingForwardsForTesting, isEmpty);
        await holder.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson())),
        );
        await holder.initialize(requireUnlock: true);
        expect(
          holder.privateHolderMode(id, TransportKind.xmpp),
          PrivateHolderMode.off,
        );
        expect(
          holder.ownDevices.single.routing.privateHolder.isLegacy,
          isFalse,
        );
      },
    );

    test(
      'a holder editor never selects or confirms for a replacement account',
      () async {
        const kind = TransportKind.xmpp;
        final f = _ForwardFixture();
        await f.startXmppSiblings(_MemoryVaultStore());
        final id = f.client.identity!.deviceId;
        final holder = f.holder;
        final editor = holder.privateHolderEditor(id)!;
        final account = editor.accounts.singleWhere((a) => a.kind == kind);
        expect(account.available, isTrue);
        expect(account.name, 'holder@xmpp.test');
        final confirm = editor.prepare(kind, PrivateHolderMode.relay)!;
        await holder.enableXmppCarrier(
          jid: 'other@xmpp.test',
          password: 'three',
        );
        expect(editor.current(), isFalse);
        expect(editor.prepare(kind, PrivateHolderMode.merge), isNull);
        expect(await confirm(), isFalse);
        expect(await editor.withdraw(), isFalse);
        expect(holder.ownDevices.single.routing.privateHolder.isLegacy, isTrue);
        await _waitForIroh(
          () => holder.xmppChannel?.state == XmppCarrierState.connected,
        );
        final next = holder.privateHolderEditor(id)!;
        expect(
          next.accounts.singleWhere((a) => a.kind == kind).name,
          'other@xmpp.test',
        );
        final pending = next.prepare(kind, PrivateHolderMode.relay)!;
        await holder.revokeAccountDevice(id);
        expect(next.current(), isFalse);
        expect(next.prepare(kind, PrivateHolderMode.merge), isNull);
        expect(await pending(), isFalse);
        expect(holder.privateHolderEditor(id), isNull);
      },
    );

    test(
      'M45 withdrawing XMPP preserves independent accepted work and charges',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        f.unblock();
        final holder = f.holder;
        final id = f.client.identity!.deviceId;
        await f.request(
          route: MessageRoute.conestRelay,
          onlyFirst: true,
          messageId: 'independent',
        );
        await _waitForIroh(
          () => holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        final kept = holder.pendingForwardsForTesting.single;
        expect(kept.ownerBinding, matches(RegExp(r'^[0-9a-f]{64}$')));
        await f.request(route: MessageRoute.xmppCarrier, onlyFirst: true);
        await _waitForIroh(() {
          final rows = holder.pendingForwardsForTesting;
          return rows.length == 2 && rows.every((row) => row.attempts == 1);
        });
        expect(
          holder.pendingForwardsForTesting.last.ownerBinding,
          matches(RegExp(r'^xmpp:[0-9a-f]{64}$')),
        );
        await holder.flushPendingChanges();
        final usage = vault._snapshot.forwardUsage!.usageOf(id)!;
        expect(usage.$1, 2);
        final review = f.review(PrivateHolderMode.off)!;
        final withdrawing = holder.confirmPrivateHolder(review, consent: true);
        expect(holder.pendingForwardsForTesting.single, same(kept));
        expect(await withdrawing, isTrue);
        await holder.flushPendingChanges();
        final record = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson())),
        );
        expect(record.pendingForwards.single.envelope.messageId, 'independent');
        expect(record.forwardUsage!.usageOf(id), usage);
        await f.request(route: MessageRoute.xmppCarrier, onlyFirst: true);
        expect(holder.pendingForwardsForTesting.single, same(kept));
        f.now = f.now.add(const Duration(minutes: 20));
        await holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        expect(f.attempts, List.filled(3, _ForwardFixture.first));
        expect(await holder.withdrawPrivateHolder(id), isTrue);
        expect(holder.pendingForwardsForTesting, isEmpty);
        expect(vault._snapshot.forwardUsage!.usageOf(id), usage);
      },
    );

    test(
      'a single reviewed carrier cannot reopen a withdrawn generic route',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        final id = f.client.identity!.deviceId;
        expect(await f.holder.withdrawPrivateHolder(id), isTrue);
        final review = f.review(PrivateHolderMode.merge)!;
        expect(
          await f.holder.confirmPrivateHolder(review, consent: true),
          isTrue,
        );
        f.unblock();
        await f.request();
        expect(f.attempts, isEmpty);
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        await f.request(route: MessageRoute.xmppCarrier, onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        final row = f.holder.pendingForwardsForTesting.single;
        expect(row.ownerBinding, matches(RegExp(r'^xmpp:[0-9a-f]{64}$')));
        await f.holder.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson())),
        );
        await f.holder.initialize(requireUnlock: true);
        expect(
          f.holder.privateHolderMode(id, TransportKind.xmpp),
          PrivateHolderMode.merge,
        );
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        expect(
          f.holder.pendingForwardsForTesting.single.ownerBinding,
          row.ownerBinding,
        );
        await f.holder.enableXmppCarrier(
          jid: 'other@xmpp.test',
          password: 'three',
        );
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        expect(f.holder.pendingForwardsForTesting.single.attempts, 2);
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
      },
    );

    test(
      'an XMPP adapter restart retires both the editor and reply permission',
      () async {
        const kind = TransportKind.xmpp;
        final vault = _ReplyVault();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        f.unblock();
        await f.request(route: MessageRoute.xmppCarrier);
        await _waitForIroh(
          () =>
              f.attempts.length == 2 &&
              f.holder.pendingForwardsForTesting.isEmpty,
        );
        final id = f.client.identity!.deviceId;
        final holder = f.holder;
        final editor = holder.privateHolderEditor(id)!;
        final approval = editor.prepare(kind, PrivateHolderMode.merge)!;
        final adapter = holder.carrierTransport(kind)!;
        final channel = holder.xmppChannel;
        final before = adapter.holderConnection;
        expect(before, isNotNull);
        await adapter.stop();
        expect(adapter.holderConnection, isNull);
        await adapter.start();
        await _waitForIroh(
          () => holder.xmppChannel?.state == XmppCarrierState.connected,
        );
        expect(holder.xmppChannel, same(channel));
        expect(adapter.holderConnection, isNot(before));
        expect(editor.current(), isFalse);
        expect(editor.prepare(kind, PrivateHolderMode.merge), isNull);
        expect(await approval(), isFalse);
        await f.reply('before-restart');
        expect(vault.queued, isEmpty);
        expect(holder.privateHolderEditor(id)!.current(), isTrue);
      },
    );

    test(
      'a restarted XMPP holder parks the interrupted forward until fresh retry',
      () async {
        const kind = TransportKind.xmpp;
        final vault = _ReplyVault();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        await f.request(route: MessageRoute.xmppCarrier);
        await f.entered.future.timeout(const Duration(seconds: 5));
        final adapter = f.holder.carrierTransport(kind)!;
        final pending = f.holder.pendingForwardsForTesting.single;
        await f.reply('premature');
        expect(vault.queued, isEmpty);
        await adapter.stop();
        await adapter.start();
        await _waitForIroh(
          () => f.holder.xmppChannel?.state == XmppCarrierState.connected,
        );
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        await f.holder.flushPendingChanges();
        expect(f.attempts, [_ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting.single, same(pending));
        f.now = f.now.add(const Duration(minutes: 20));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
        expect(f.attempts, [
          _ForwardFixture.first,
          _ForwardFixture.first,
          _ForwardFixture.second,
        ]);
        await f.reply('after-retry');
        expect(vault.queued, {'after-retry'});
      },
    );

    test(
      'a replacement XMPP account cannot inherit a return permission',
      () async {
        final vault = _ReplyVault();
        final f = _ForwardFixture();
        await f.startXmppSiblings(vault);
        f.unblock();
        await f.request(route: MessageRoute.xmppCarrier);
        await _waitForIroh(
          () =>
              f.attempts.length == 2 &&
              f.holder.pendingForwardsForTesting.isEmpty,
        );
        await f.reply('eligible');
        expect(vault.queued, {'eligible'});
        await f.holder.enableXmppCarrier(
          jid: 'other@xmpp.test',
          password: 'three',
        );
        await f.reply('retired');
        expect(vault.queued, {'eligible'});
      },
    );

    test('overlapping restores wait for the exact retiring carrier', () async {
      final vault = _MemoryVaultStore();
      final local = await _createController(
        relayClient: _FakeRelayClient(),
        vaultStore: vault,
        displayName: 'First',
      );
      addTearDown(local.dispose);
      final other = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Second',
      );
      addTearDown(other.dispose);
      final before = local.identity!.deviceId;
      final after = other.identity!.deviceId;
      final stopping = _HeldCarrierStop();
      final previous = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: local.carrierSealer,
        framing: CarrierFraming.nostr,
      )..attach(stopping);
      await local.registerCarrierTransport(previous, advertise: false);
      await local.flushPendingChanges();
      vault._snapshot = vault._snapshot.copyWith(identity: other.identity);
      final first = local.initialize();
      late final Future<void> last;
      try {
        await stopping.stopEntered.future.timeout(const Duration(seconds: 5));
        expect(previous.channel, isNull);
        expect(local.carrierTransport(TransportKind.nostr), isNull);
        last = local.initialize();
        // The memory vault load resolves in a microtask. Neither restore
        // should publish this identity until the old session has stopped.
        await Future<void>.delayed(Duration.zero);
        expect(local.identity!.deviceId, before);
      } finally {
        stopping.firstStop.complete();
      }
      await Future.wait([first, last]);
      expect(local.identity!.deviceId, after);
      expect(local.carrierTransport(TransportKind.nostr), isNull);
      expect(stopping.stops, 1);
    });

    test(
      'M45 Matrix ID review requires an independent empty-device login',
      () async {
        final f = _MatrixHintDevices();
        await f.start();
        final refused = f.review()!;
        expect(refused.userId, f.address);
        expect(refused.confirm(consent: false), isNull);
        expect(refused.confirm(consent: true), isNull);
        final expired = f.review()!;
        f.now = f.now.add(const Duration(minutes: 2));
        expect(expired.confirm(consent: true), isNull);
        final oldSession = f.review()!;
        await f.target.flushPendingChanges();
        await f.target.initialize();
        expect(oldSession.confirm(consent: true), isNull);
        expect(f.targetVault._snapshot.matrixSession, isNull);
        expect(f.targetApi.attempts, 0);
        expect(f.sourceApi.attempts, 1);
        final superseded = f.review()!;
        Future<void> independent() {
          final hint = f.review()!;
          final selected = hint.confirm(consent: true);
          expect(selected, f.address);
          expect(hint.confirm(consent: true), isNull);
          return f.target.signInToMatrix(
            homeserver: f.server.url.toString(),
            user: selected!,
            password: 'local-target',
          );
        }

        f.targetApi.refuse = true;
        final gate = f.targetApi.wait = Completer<void>();
        final failure = expectLater(independent(), throwsStateError);
        try {
          await _waitForIroh(() => f.targetApi.attempts == 1);
          expect(f.review(), isNull);
        } finally {
          gate.complete();
        }
        await failure;
        expect(superseded.confirm(consent: true), isNull);
        expect(f.targetVault._snapshot.matrixSession, isNull);
        expect(f.source.matrixClient!.signedIn, isTrue);
        expect(f.sourceVault._snapshot.matrixSession, f.original);
        expect(f.sourceApi.ops, isNot(contains('logout')));
        f.targetApi.refuse = false;
        final occupied = f.review()!;
        await independent();
        await f.target.flushPendingChanges();
        expect(occupied.confirm(consent: true), isNull);
        expect(f.review(), isNull);
        final fresh = f.targetVault._snapshot.matrixSession!;
        expect(fresh['userId'], f.address);
        expect(fresh['deviceId'], isNot(f.original['deviceId']));
        expect(fresh['accessToken'], 'issued-for-target');
        expect(f.targetApi.attempts, 2);
        expect(f.targetApi.ops, isNot(contains('restore')));
        expect(f.source.matrixClient!.signedIn, isTrue);
        expect(f.sourceVault._snapshot.matrixSession, f.original);
        expect(f.sourceApi.ops, isNot(contains('logout')));
        expect(
          f.target.reviewPrivateHolder(
            deviceId: f.id,
            kind: TransportKind.matrix,
            mode: PrivateHolderMode.replace,
          ),
          isNull,
        );
      },
    );

    test(
      'M45 Matrix ID review never replaces a pending or failed saved login',
      () async {
        final f = _MatrixHintDevices();
        await f.start();
        final old = f.review()!;
        await f.target.flushPendingChanges();
        final saved = {
          'homeserver': f.server.url.toString(),
          'userId': '@saved:fake.test',
          'deviceId': 'LOCAL',
          'accessToken': 'saved-here',
        };
        f.targetVault._snapshot = f.targetVault._snapshot.copyWith(
          matrixSession: saved,
        );
        final hold = f.targetApi.holdRestore = Completer<void>();
        final loading = f.target.initialize();
        try {
          await f.targetApi.restoreStarted.future.timeout(
            const Duration(seconds: 5),
          );
          expect(old.confirm(consent: true), isNull);
          expect(f.review(), isNull);
          expect(f.target.canPrefillMatrixId, isFalse);
        } finally {
          hold.complete();
        }
        await loading;
        await _waitForIroh(() => f.target.matrixClient!.canRetryRestore);
        expect(f.target.matrixClient!.signedIn, isFalse);
        expect(f.review(), isNull);
        expect(f.target.canPrefillMatrixId, isFalse);
        expect(f.targetApi.attempts, 0);
        expect(f.targetVault._snapshot.matrixSession, saved);
        expect(f.sourceVault._snapshot.matrixSession, f.original);
      },
    );

    test('M45 Matrix ID review retires with its sharing permission', () async {
      final f = _MatrixHintDevices();
      await f.start();
      final pending = f.review()!;
      final stop = f.target.withdrawPrivateHolder(f.id);
      expect(pending.confirm(consent: true), isNull);
      expect(f.review(), isNull);
      expect(await stop, isTrue);
      expect(f.review(), isNull);
      expect(f.targetApi.attempts, 0);
      expect(f.sourceVault._snapshot.matrixSession, f.original);
      expect(f.sourceApi.ops, isNot(contains('logout')));
    });

    testWidgets(
      'M45 linked Matrix ID fills only the reviewed field in Devices',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final f = (await tester.runAsync(() async {
          final devices = _MatrixHintDevices();
          await devices.start();
          return devices;
        }))!;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: DevicesPanel(
                  controller: f.target,
                  allowPrivateHolder: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        Future<void> open(String key) async {
          final button = find.byKey(ValueKey(key));
          await tester.ensureVisible(button);
          await tester.pumpAndSettle();
          await tester.tap(button);
          await tester.pumpAndSettle();
        }

        await open('private-holder-${f.id}');
        await open('holder-matrix-review');
        expect(find.text(f.address), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
          findsNothing,
        );
        await open('holder-matrix-continue');
        final form = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        );
        final fields = tester.widgetList<TextField>(form).toList();
        expect(fields.map((field) => field.controller!.text), [
          f.address,
          '',
          '',
        ]);
        expect(fields.last.obscureText, isTrue);
        await tester.enterText(form.last, 'entered-here');
        await tester.enterText(form.first, '@different:example.test');
        expect(fields.last.controller!.text, isEmpty);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(f.targetApi.attempts, 0);
        expect(f.targetVault._snapshot.matrixSession, isNull);
        expect(f.sourceVault._snapshot.matrixSession, f.original);
        expect(f.source.matrixClient!.signedIn, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test(
      'a reused Matrix adapter takes only its signed-in account wait',
      () async {
        const kind = TransportKind.matrix;
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Local',
          matrixCarrierEnabled: true,
          matrixNativeApi: FakeMatrixNative(FakeMatrixHub()),
        );
        addTearDown(local.dispose);
        Future<NetworkLimiter> choose(String user) async {
          await local.signInToMatrix(
            homeserver: server.url.toString(),
            user: user,
            password: 'unused',
          );
          return local.limiterForTesting(kind)!;
        }

        final original = await choose('local');
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        await local.signOutOfMatrix();
        final other = await choose('other');
        expect(other, isNot(same(original)));
        expect(other.isResting, isFalse);
        await local.signOutOfMatrix();
        expect(await choose('local'), same(original));
        expect(original.isResting, isTrue);
      },
    );

    test(
      'same Matrix account rotation replaces only the live session',
      () async {
        const kind = TransportKind.matrix;
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final vault = _MemoryVaultStore();
        final native = FakeMatrixNative(FakeMatrixHub());
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'Local',
          matrixCarrierEnabled: true,
          matrixNativeApi: native,
        );
        addTearDown(local.dispose);
        await local.signInToMatrix(
          homeserver: server.url.toString(),
          user: 'local',
          password: 'unused',
        );
        await local.flushPendingChanges();
        final first = local.matrixClient!;
        final budget = local.limiterForTesting(kind)!;
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        vault._snapshot = vault._snapshot.copyWith(matrixSyncToken: 'cursor');
        await local.initialize();
        expect(local.matrixClient, same(first));
        await local.flushPendingChanges();
        vault._snapshot = vault._snapshot.copyWith(
          matrixSession: {
            ...vault._snapshot.matrixSession!,
            'accessToken': 'rotated',
          },
        );
        await local.initialize();
        expect(local.matrixClient, isNot(same(first)));
        expect(first.signedIn, isFalse);
        await _waitForIroh(() => local.matrixClient!.signedIn);
        expect(local.matrixClient!.session?['accessToken'], 'rotated');
        expect(native.ops, isNot(contains('logout')));
        expect(local.limiterForTesting(kind), same(budget));
        expect(budget.isResting, isTrue);
      },
    );

    test('account churn cannot refill the first carrier burst early', () async {
      const kind = TransportKind.matrix;
      final server = await FakeHomeserver.start();
      addTearDown(server.close);
      final local = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Local',
        matrixCarrierEnabled: true,
        matrixNativeApi: FakeMatrixNative(FakeMatrixHub()),
      );
      addTearDown(local.dispose);
      local.limiterBudgetForTesting = (network, policy) => network == kind
          ? const LimiterBudget(
              name: 'local',
              gap: Duration(hours: 1),
              burst: 8,
            )
          : policy;
      Future<NetworkLimiter> choose(String user) async {
        await local.signInToMatrix(
          homeserver: server.url.toString(),
          user: user,
          password: 'unused',
        );
        final budget = local.limiterForTesting(kind)!;
        await local.signOutOfMatrix();
        return budget;
      }

      final first = await choose('primary');
      await first.acquire();
      expect(first.projectedWait, Duration.zero);
      expect(first.burstIsFull, isFalse);
      for (var i = 0; i < 16; i++) {
        await choose('other$i');
      }
      expect(await choose('primary'), same(first));
      expect(first.burstIsFull, isFalse);
    });

    test(
      'same mailbox keeps cursor callbacks until its session rotates',
      () async {
        const kind = TransportKind.deltaChat;
        const address = 'local@normal.test';
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        server.passwords[address] = 'one';
        final vault = _MemoryVaultStore();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Local',
          vaultStore: vault,
          mailConnector: server.connect,
        );
        addTearDown(local.dispose);
        await local.enableOwnEmailCarrier(
          mail: address,
          password: 'one',
          imapHost: 'normal.test',
          smtpHost: 'normal.test',
        );
        await local.flushPendingChanges();
        final first = local.emailChannel!;
        final budget = local.limiterForTesting(kind)!;
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        await local.initialize();
        expect(local.emailChannel, same(first));
        first.onCursor!(17, 91);
        expect(local.emailCarrierConfig?.lastUid, 91);
        await local.flushPendingChanges();
        server.passwords[address] = 'rotated';
        vault._snapshot = vault._snapshot.copyWith(
          carrierAccounts: {
            ...vault._snapshot.carrierAccounts,
            kind.name: {
              ...vault._snapshot.carrierAccounts[kind.name]!,
              'password': 'rotated',
            },
          },
        );
        await local.initialize();
        final rotated = local.emailChannel!;
        expect(rotated, isNot(same(first)));
        expect(rotated.config.password, 'rotated');
        rotated.onCursor!(17, 92);
        first.onCursor!(17, 93);
        expect(local.emailCarrierConfig?.lastUid, 92);
        expect(local.limiterForTesting(kind), same(budget));
        expect(budget.isResting, isTrue);
      },
    );

    test(
      'M45 the same mailbox updates its server quota without losing its wait',
      () async {
        const kind = TransportKind.deltaChat;
        const address = 'local@normal.test';
        final server = await FakeMailServer.start();
        addTearDown(server.close);
        server.passwords[address] = 'one';
        final vault = _MemoryVaultStore();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Local',
          vaultStore: vault,
          mailConnector: server.connect,
        );
        addTearDown(local.dispose);
        await local.enableOwnEmailCarrier(
          mail: address,
          password: 'one',
          imapHost: 'normal.test',
          smtpHost: 'normal.test',
          chatmail: true,
        );
        await local.flushPendingChanges();
        final channel = local.emailChannel!;
        final limiter = local.limiterForTesting(kind)!;
        expect(limiter.budget.window, const Duration(minutes: 1));
        await limiter.acquire();
        final charged = limiter.usedShare * limiter.budget.quota!;
        expect(charged, greaterThan(0));
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        vault._snapshot = vault._snapshot.copyWith(
          carrierAccounts: {
            ...vault._snapshot.carrierAccounts,
            kind.name: {
              ...vault._snapshot.carrierAccounts[kind.name]!,
              'chatmail': false,
            },
          },
        );
        await local.initialize();
        expect(local.emailChannel, isNot(same(channel)));
        expect(local.emailCarrierConfig?.chatmail, isFalse);
        expect(local.limiterForTesting(kind), same(limiter));
        expect(local.carrierTransport(kind)!.limiter, same(limiter));
        expect(limiter.budget.window, const Duration(hours: 1));
        expect(limiter.budget.quota, 150);
        expect(limiter.budget.burst, 10);
        expect(
          local.emailChannel!.currentSendSpacing,
          const Duration(milliseconds: 1200),
        );
        expect(limiter.usedShare, closeTo(charged / 150, 0.000001));
        expect(limiter.restRemaining, greaterThan(const Duration(minutes: 1)));
      },
    );

    test('changing a mailbox restores its own server quota and wait', () async {
      const kind = TransportKind.deltaChat;
      final server = await FakeMailServer.start();
      addTearDown(server.close);
      server.passwords['local@tarpit.fun'] = 'one';
      server.passwords['other@normal.test'] = 'two';
      final local = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Local',
        mailConnector: server.connect,
      );
      addTearDown(local.dispose);
      Future<NetworkLimiter> choose(String address, String password) async {
        final host = address.split('@').last;
        await local.enableOwnEmailCarrier(
          mail: address,
          password: password,
          imapHost: host,
          smtpHost: host,
        );
        final budget = local.limiterForTesting(kind)!;
        expect(local.carrierTransport(kind)!.limiter, same(budget));
        return budget;
      }

      final first = await choose('local@tarpit.fun', 'one');
      expect(first.budget.window, const Duration(minutes: 1));
      local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
      final second = await choose('other@normal.test', 'two');
      expect(second, isNot(same(first)));
      expect(second.budget.window, const Duration(hours: 1));
      expect(second.isResting, isFalse);
      expect(await choose('local@tarpit.fun', 'one'), same(first));
      expect(first.isResting, isTrue);
    });

    test(
      'a late Matrix login cannot attach to a replacement profile',
      () async {
        final server = await FakeHomeserver.start();
        addTearDown(server.close);
        final vault = _MemoryVaultStore();
        final native = _HeldMatrixLogin();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'First',
          matrixCarrierEnabled: true,
          matrixNativeApi: native,
        );
        addTearDown(local.dispose);
        final retired = local.matrixClient!;
        final login = local.signInToMatrix(
          homeserver: server.url.toString(),
          user: 'local',
          password: 'unused',
        );
        try {
          await native.entered.future.timeout(const Duration(seconds: 5));
          await local.resetIdentity();
          await local.createIdentity(displayName: 'Second');
        } finally {
          native.release.complete();
        }
        await login;
        await local.flushPendingChanges();
        expect(local.matrixClient, isNot(same(retired)));
        expect(local.matrixClient!.signedIn, isFalse);
        expect(local.matrixStatus!.signedIn, isFalse);
        expect(vault._snapshot.matrixSession, isNull);
        expect(native.ops, isNot(contains('start_sync')));
        expect(native.ops, isNot(contains('logout')));
        expect(local.limiterForTesting(TransportKind.matrix), isNull);
      },
    );

    for (final cancel in [false, true]) {
      test(
        'a late Matrix login cannot displace a ${cancel ? 'cancelled' : 'completed'} replacement',
        () async {
          final server = await FakeHomeserver.start();
          addTearDown(server.close);
          final vault = _MemoryVaultStore();
          final native = _HeldMatrixLogin();
          final local = await _createController(
            relayClient: _FakeRelayClient(),
            vaultStore: vault,
            displayName: 'Local',
            matrixCarrierEnabled: true,
            matrixNativeApi: native,
          );
          addTearDown(local.dispose);
          final base = server.url.toString();
          final old = local.signInToMatrix(
            homeserver: base,
            user: 'old',
            password: 'unused',
          );
          try {
            await native.entered.future.timeout(const Duration(seconds: 5));
            if (cancel) {
              final replacement = local.signInToMatrixWithBrowser(
                homeserver: base,
                openUrl: (_) async => fail('cancelled login opened'),
              );
              local.cancelMatrixBrowserSignIn();
              await replacement;
            } else {
              await local.signInToMatrix(
                homeserver: base,
                user: 'current',
                password: 'unused',
              );
            }
          } finally {
            native.release.complete();
          }
          await old;
          await local.flushPendingChanges();
          final expected = cancel ? null : '@current:fake.test';
          expect(local.matrixClient!.signedIn, !cancel);
          expect(local.matrixClient!.userId, expected);
          expect(local.matrixStatus!.userId, expected);
          expect(vault._snapshot.matrixSession?['userId'], expected);
          expect(
            native.ops.where((op) => op == 'start_sync'),
            hasLength(cancel ? 0 : 1),
          );
          expect(native.ops, isNot(contains('oauth_start')));
          expect(native.ops, isNot(contains('logout')));
        },
      );
    }

    test(
      'M45 restore switches a saved radio without resetting its airtime',
      () async {
        const kind = TransportKind.meshCore;
        final mesh = FakeMeshCoreMesh();
        final vault = _MemoryVaultStore();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'Local',
          meshCoreConnector: (config) async =>
              mesh.radio(config.host.endsWith('0') ? 1 : 2),
        );
        addTearDown(local.dispose);
        await local.enableMeshCoreCarrier(
          link: MeshCoreLink.serial,
          host: '/dev/ttyACM0',
        );
        await _waitForIroh(
          () => local.meshCoreChannel?.state == MeshCoreCarrierState.connected,
        );
        final old = local.meshCoreChannel!;
        final adapter = local.carrierTransport(kind)!;
        final firstKey = local.meshCoreCarrierConfig!.publicKeyHex;
        expect(firstKey, isNotNull);
        final turns = local.limiterForTesting(kind)!;
        await turns.acquire(cost: 120);
        Future<void> change(Map<String, Object?>? patch) async {
          await local.flushPendingChanges();
          final accounts = {...vault._snapshot.carrierAccounts};
          if (patch == null) {
            accounts.remove(kind.name);
          } else {
            accounts[kind.name] = {...accounts[kind.name]!, ...patch};
          }
          vault._snapshot = vault._snapshot.copyWith(carrierAccounts: accounts);
          await local.initialize();
        }

        await change({'appMessages': true});
        expect(local.meshCoreChannel, same(old));
        expect(old.appMessages, isTrue);
        await change({'host': '/dev/ttyACM1'});
        await _waitForIroh(
          () => local.meshCoreChannel?.state == MeshCoreCarrierState.connected,
        );
        expect(old.state, MeshCoreCarrierState.stopped);
        expect(adapter.channel, isNull);
        final current = local.meshCoreChannel!;
        expect(current.config.host, '/dev/ttyACM1');
        expect(current.appMessages, isTrue);
        expect(local.limiterForTesting(kind), same(turns));
        expect(turns.usedShare, greaterThan(0));
        final newKey = local.meshCoreCarrierConfig!.publicKeyHex;
        expect(newKey, isNot(equals(firstKey)));
        old.onPublicKey!(firstKey!);
        expect(local.meshCoreCarrierConfig!.publicKeyHex, newKey);
        await change(null);
        expect(current.state, MeshCoreCarrierState.stopped);
        expect(local.meshCoreChannel, isNull);
        expect(local.carrierTransport(kind), isNull);
      },
    );

    test(
      'M45 restore preserves a Nostr cursor update and replaces changed relays',
      () async {
        const kind = TransportKind.nostr;
        final relays = FakeNostrRelays()
          ..relay('wss://first.test')
          ..relay('wss://second.test');
        final vault = _MemoryVaultStore();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'Local',
          nostrConnector: relays.connect,
        );
        addTearDown(local.dispose);
        await local.enableNostrCarrier(relays: ['wss://first.test']);
        final original = local.nostrChannel!;
        final adapter = local.carrierTransport(kind)!;
        final cursor = local.nostrCarrierConfig!.since! + 1;
        Future<void> reload(List<String> urls) async {
          await local.flushPendingChanges();
          vault._snapshot = vault._snapshot.copyWith(
            carrierAccounts: {
              ...vault._snapshot.carrierAccounts,
              kind.name: {
                ...vault._snapshot.carrierAccounts[kind.name]!,
                'relays': urls,
                'since': cursor,
              },
            },
          );
          await local.initialize();
        }

        await reload(['wss://first.test']);
        expect(local.nostrChannel, same(original));
        expect(local.carrierTransport(kind), same(adapter));
        await reload(['wss://second.test']);
        expect(adapter.channel, isNull);
        expect(local.nostrChannel, isNot(same(original)));
        expect(local.nostrChannel!.relays.single.host, 'second.test');
        original.onCursor!(cursor + 10);
        expect(local.nostrCarrierConfig!.since, cursor);
      },
    );

    test(
      'reload keeps the XMPP owner and drops a replaced account on restore',
      () async {
        const kind = TransportKind.xmpp;
        final server = FakeXmppServer()
          ..addAccount('local', 'one')
          ..addAccount('second', 'two');
        final vault = _MemoryVaultStore();
        final local = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'Local',
          xmppNetwork: XmppNetwork(
            connector: server.connect,
            webSocketConnector: server.connectWebSocket,
            webSocketLookup: null,
          ),
        );
        addTearDown(local.dispose);
        await local.enableXmppCarrier(jid: 'local@xmpp.test', password: 'one');
        await _waitForIroh(
          () => local.xmppChannel?.state == XmppCarrierState.connected,
        );
        final original = local.xmppChannel!;
        final adapter = local.carrierTransport(kind)!;
        final firstTurns = local.limiterForTesting(kind)!;
        await local.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(
          jsonDecode(jsonEncode(vault._snapshot.toJson()))
              as Map<String, dynamic>,
        );
        await local.initialize();
        expect(local.xmppChannel, same(original));
        expect(local.carrierTransport(kind), same(adapter));
        expect(local.limiterForTesting(kind), same(firstTurns));
        await local.flushPendingChanges();
        server.addAccount('local', 'rotated');
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        vault._snapshot = vault._snapshot.copyWith(
          carrierAccounts: {
            ...vault._snapshot.carrierAccounts,
            kind.name: {
              ...vault._snapshot.carrierAccounts[kind.name]!,
              'password': 'rotated',
            },
          },
        );
        await local.initialize();
        await _waitForIroh(
          () => local.xmppChannel?.state == XmppCarrierState.connected,
        );
        expect(original.state, XmppCarrierState.stopped);
        expect(adapter.channel, isNull);
        final rotated = local.xmppChannel!;
        expect(rotated, isNot(same(original)));
        expect(rotated.config.password, 'rotated');
        expect(local.limiterForTesting(kind), same(firstTurns));
        expect(firstTurns.isResting, isTrue);
        await local.flushPendingChanges();
        vault._snapshot = vault._snapshot.copyWith(
          carrierAccounts: {
            ...vault._snapshot.carrierAccounts,
            kind.name: {
              ...vault._snapshot.carrierAccounts[kind.name]!,
              'jid': 'second@xmpp.test',
              'password': 'two',
            },
          },
        );
        await local.initialize();
        await _waitForIroh(
          () => local.xmppChannel?.state == XmppCarrierState.connected,
        );
        expect(rotated.state, XmppCarrierState.stopped);
        expect(local.carrierTransport(kind), isNot(same(adapter)));
        expect(local.xmppChannel!.config.jid, 'second@xmpp.test');
        expect(local.limiterForTesting(kind), isNot(same(firstTurns)));
        final second = local.xmppChannel!;
        await local.resetIdentity();
        expect(second.state, XmppCarrierState.stopped);
        expect(local.xmppChannel, isNull);
        expect(local.carrierTransport(kind), isNull);
        await local.createIdentity(displayName: 'New local identity');
        expect(local.xmppChannel, isNull);
        expect(local.carrierTransport(kind), isNull);
        expect(local.limiterForTesting(kind), isNull);
      },
    );

    test(
      'an XMPP legacy slot survives restart and budgets follow accounts',
      () async {
        const kind = TransportKind.xmpp;
        final server = FakeXmppServer()
          ..addAccount('local', 'one')
          ..addAccount('second', 'two');
        final vault = _MemoryVaultStore();
        Future<MessengerController> open({bool fresh = false}) =>
            _createController(
              relayClient: _FakeRelayClient(),
              vaultStore: vault,
              createIdentity: fresh,
              displayName: 'Local',
              xmppNetwork: XmppNetwork(
                connector: server.connect,
                webSocketConnector: server.connectWebSocket,
                webSocketLookup: null,
              ),
            );
        var local = await open(fresh: true);
        addTearDown(() => local.dispose());
        Future<NetworkLimiter> choose(String name, String password) async {
          await local.enableXmppCarrier(
            jid: '$name@xmpp.test',
            password: password,
          );
          final budget = local.limiterForTesting(kind)!;
          expect(local.carrierTransport(kind)!.limiter, same(budget));
          expect(
            vault._snapshot.carrierInstance(kind),
            defaultTransportInstance(kind),
          );
          return budget;
        }

        final original = await choose('local', 'one');
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        expect(original.isResting, isTrue);
        final second = await choose('second', 'two');
        expect(second, isNot(same(original)));
        expect(second.isResting, isFalse);
        await second.acquire(maxWait: Duration.zero);
        expect(await choose('local', 'one'), same(original));
        expect(original.isResting, isTrue);
        await local.flushPendingChanges();
        final resource = local.xmppCarrierConfig!.resource;
        final encoded = jsonEncode(vault._snapshot.toJson());
        final restored = VaultSnapshot.fromJson(
          jsonDecode(encoded) as Map<String, dynamic>,
        );
        expect(restored.carrierInstance(kind), (kind, 'legacy:xmpp'));
        expect(restored.carrierAccounts, vault._snapshot.carrierAccounts);
        expect(
          restored
              .copyWith(
                carrierAccounts: {
                  'xmppChats': restored.carrierAccounts[kind.name]!,
                },
              )
              .carrierInstance(kind),
          isNull,
        );
        local.dispose();
        await vault.closeGroupHistory();
        vault._snapshot = restored;
        local = await open();
        await _waitForIroh(() => local.xmppChannel != null);
        expect(local.xmppCarrierConfig?.resource, resource);
        final next = local.limiterForTesting(kind)!;
        expect(next, isNot(same(original)));
        expect(local.carrierTransport(kind)!.limiter, same(next));
        await local.resetIdentity();
        await expectLater(next.acquire(), throwsA(isA<LimiterRefused>()));
        expect(local.limiterForTesting(kind), isNull);
        expect(vault._snapshot.carrierInstance(kind), isNull);
      },
    );

    test(
      'a sibling request spends the normal XMPP budget once per frame',
      () async {
        const kind = TransportKind.xmpp;
        const quota = 250;
        final server = FakeXmppServer()
          ..addAccount('sender', 'one')
          ..addAccount('sibling', 'two');
        final f = _ForwardFixture();
        await f.start(
          sibling: true,
          xmpp: XmppNetwork(
            connector: server.connect,
            webSocketConnector: server.connectWebSocket,
            webSocketLookup: null,
          ),
        );
        final sender = f.holder;
        final sibling = f.client;
        final target = await _createController(
          relayClient: f.relay,
          displayName: 'Target',
          nowProvider: () => f.now,
          transportRegistryFactory: f.network.registry,
        );
        addTearDown(target.dispose);
        await _pairControllers(sender, target);
        sender.limiterBudgetForTesting = (network, ordinary) => network == kind
            ? const LimiterBudget(name: 'local', quota: quota)
            : ordinary;
        await sender.enableXmppCarrier(
          jid: 'sender@xmpp.test',
          password: 'one',
        );
        await sibling.enableXmppCarrier(
          jid: 'sibling@xmpp.test',
          password: 'two',
        );
        await sibling.updateContactRoutingPreferences(
          sender.identity!.deviceId,
          sibling.ownDevices.single.routing.copyWith(carryForContact: true),
        );
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          unawaited(sibling.pollNow());
          final peer = sender.ownDevices.single;
          return sender.xmppChannel?.state == XmppCarrierState.connected &&
              sibling.xmppChannel?.state == XmppCarrierState.connected &&
              peer.featureCapabilities.contains(
                ApplicationCapability.forwardForContactsV1,
              ) &&
              peer.carrierAddress(kind) == sibling.xmppChannel!.localAddress &&
              sibling.ownDevices.single.carrierAddress(kind) ==
                  sender.xmppChannel!.localAddress;
        });
        final senderEndpoint = sender.identity!.irohEndpointId!;
        final siblingEndpoint = sibling.identity!.irohEndpointId!;
        final targetEndpoint = target.identity!.irohEndpointId!;
        f.network.blockedPairs.addAll([
          (senderEndpoint, siblingEndpoint),
          (senderEndpoint, targetEndpoint),
          (siblingEndpoint, targetEndpoint),
        ]);
        f.relay.shouldFailStore = (_, _, _, _, _) => true;
        final turns = sender.limiterForTesting(kind)!;
        expect(sender.carrierTransport(kind)!.limiter, same(turns));
        final peer = sibling.xmppCarrierConfig!.address.fullJid;
        int frames() => server.received
            .where(
              (stanza) =>
                  stanza.name == 'message' &&
                  stanza.attr('to') == peer &&
                  stanza.child('conest') != null,
            )
            .length;
        final issued = frames();
        final paid = turns.usedShare;
        final targetId = target.identity!.deviceId;
        await sender.sendMessage(
          contact: sender.contacts.singleWhere((c) => c.deviceId == targetId),
          body: 'carry via the linked device',
        );
        await _waitForIroh(
          () => sibling.pendingForwardsForTesting.any(
            (row) => row.toDeviceId == targetId,
          ),
        );
        final row = sibling.pendingForwardsForTesting.firstWhere(
          (row) => row.toDeviceId == targetId,
        );
        expect(row.fromDeviceId, sender.identity!.deviceId);
        expect(row.envelope.senderDeviceId, sender.identity!.deviceId);
        expect(frames(), greaterThan(issued));
        expect(((turns.usedShare - paid) * quota).round(), frames() - issued);
      },
    );

    test(
      'a sibling uses the live local holder for the original sealed bytes',
      () async {
        final f = _ForwardFixture();
        await f.start(sibling: true);
        f.network.bridges[f.endpoint] = _InProcessIrohBridge(
          f.network,
          f.endpoint,
        );
        final received = <RelayEnvelope>[];
        f.network.holdEnvelope = (envelope) async {
          if (envelope.recipientDeviceId != _ForwardFixture.target) {
            return false;
          }
          received.add(envelope);
          return true;
        };
        await f.request(iroh: true);
        await f.entered.future.timeout(const Duration(seconds: 5));
        final queued = f.holder.pendingForwardsForTesting.single;
        final adapter = f.registry.adapterFor(TransportKind.iroh)!;
        f.registry.register(adapter);
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        expect(received, isEmpty);
        expect(f.holder.pendingForwardsForTesting.single, same(queued));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
        expect(received.single.toJson(), queued.envelope.toJson());
        expect(received.single.senderDeviceId, f.client.identity!.deviceId);
        expect(
          received.single.senderDeviceId,
          isNot(f.holder.identity!.deviceId),
        );
      },
    );

    void privatePath({bool cancel = false, bool third = false}) => test(
      cancel
          ? 'M45 private path cancels a waiting carrier turn on withdrawal'
          : third
          ? 'M45 private path prefers two edges and proves all three on retry'
          : 'M45 private path negotiates a single carry and charges the origin',
      () async {
        const kind = TransportKind.xmpp;
        final server = FakeXmppServer()
          ..addAccount('source', 'one')
          ..addAccount('middle', 'two')
          ..addAccount('extra', 'four')
          ..addAccount('terminal', 'three');
        final network = XmppNetwork(
          connector: server.connect,
          webSocketConnector: server.connectWebSocket,
          webSocketLookup: null,
        );
        final f = _ForwardFixture();
        await f.start(sibling: true, xmpp: network);
        f.unblock();
        final source = f.holder;
        final middle = f.client;
        final vault = _MemoryVaultStore();
        Future<MessengerController> create(
          String name, [
          VaultStore? store,
        ]) async {
          final device = await _createController(
            relayClient: f.relay,
            displayName: name,
            vaultStore: store,
            nowProvider: () => f.now,
            xmppNetwork: network,
            transportRegistryFactory: f.network.registry,
          );
          addTearDown(device.dispose);
          return device;
        }

        final terminal = await create('Terminal', vault);
        final extra = third ? await create('Extra') : null;
        final target = await create('Target');
        await _pairControllers(source, target);
        for (final linked in [terminal, ?extra]) {
          final qr = await linked.startLinkAsNewDevice();
          await source.startLinkFromQrCode(qr);
          await _waitForIroh(
            () => linked.linkCode != null && source.linkCode != null,
          );
          await linked.confirmLinkCode();
          await source.confirmLinkCode();
          await _waitForIroh(() => linked.linkState == LinkState.linked);
        }
        final devices = [source, middle, ?extra, terminal];
        void pump() {
          for (final device in devices) {
            unawaited(device.pollNow());
          }
        }

        await _waitForIroh(() {
          pump();
          return devices.every(
            (d) => d.ownDevices.length == devices.length - 1,
          );
        }, reason: 'signed account list did not arrive');
        String id(MessengerController d) => d.identity!.deviceId;
        final via = [
          for (final peer in source.ownDevices)
            if (peer.deviceId != id(terminal))
              devices.singleWhere((d) => id(d) == peer.deviceId),
        ];
        String path(List<MessengerController> hops) =>
            [source, ...hops, terminal].map(id).join('/');
        final key = path(via);
        const quota = 250;
        if (third) {
          via.last.limiterBudgetForTesting = (transport, ordinary) =>
              transport == kind
              ? const LimiterBudget(name: 'local', quota: quota)
              : ordinary;
        }
        Future<void> connect(
          MessengerController d,
          String name,
          String password,
        ) async {
          await d.enableXmppCarrier(jid: '$name@xmpp.test', password: password);
        }

        await connect(source, 'source', 'one');
        await connect(middle, 'middle', 'two');
        if (extra != null) await connect(extra, 'extra', 'four');
        await connect(terminal, 'terminal', 'three');
        bool ready(MessengerController d) =>
            d.xmppChannel?.state == XmppCarrierState.connected &&
            d.ownDevices.every(
              (peer) =>
                  !d.isOwnDeviceUnconfirmed(peer) &&
                  peer.carrierAddress(kind) != null &&
                  peer.carrierAddress(kind) ==
                      devices
                          .singleWhere((other) => id(other) == peer.deviceId)
                          .xmppChannel
                          ?.localAddress &&
                  peer.featureCapabilities.contains(
                    ApplicationCapability.forwardForContactsV1,
                  ),
            );
        await _waitForIroh(() {
          pump();
          return devices.every(ready);
        }, reason: 'certified siblings did not exchange XMPP addresses');
        bool known(MessengerController a, MessengerController b) =>
            a.privatePathKnownForTesting(id(b), kind);
        for (final device in devices) {
          expect(device.privatePathsForTesting(), isEmpty);
          for (final other in devices) {
            expect(known(device, other), isFalse);
          }
        }
        Future<void> choose(
          MessengerController from,
          MessengerController to, {
          bool relay = false,
        }) async {
          f.now = f.now.add(const Duration(seconds: 1));
          final review = from.reviewPrivateHolder(
            deviceId: id(to),
            kind: kind,
            mode: relay ? PrivateHolderMode.relay : PrivateHolderMode.merge,
          );
          expect(review, isNotNull);
          expect(
            await from.confirmPrivateHolder(review!, consent: true),
            isTrue,
          );
        }

        // Keep ordinary device sync independent of the reviewed XMPP
        // path, while private forwarding to this holder is XMPP only.
        expect(await source.withdrawPrivateHolder(id(terminal)), isTrue);
        bool offers(MessengerController from, MessengerController to) => to
            .ownDevices
            .singleWhere((c) => c.deviceId == id(from))
            .featureCapabilities
            .contains(ApplicationCapability.forwardForContactsV1);
        await _waitForIroh(() {
          pump();
          return !offers(source, terminal);
        }, reason: 'terminal retained the default holder grant');
        for (final next in via) {
          for (final d in devices) {
            if (next != d) await choose(next, d);
          }
          await choose(terminal, next);
          await choose(source, next);
        }
        await choose(terminal, source);
        final enabled = source.supportsPrivatePathsForTesting;
        bool mutual(MessengerController a, MessengerController b) =>
            known(a, b) && known(b, a);
        if (enabled) {
          await _waitForIroh(() {
            pump();
            return via.every(
              (m) => devices.every((d) => m == d || mutual(m, d)),
            );
          }, reason: 'confirmed carriers did not return private offers');
        }
        expect(source.privatePathsForTesting(), isEmpty);
        await choose(source, terminal, relay: true);
        await _waitForIroh(() {
          pump();
          return offers(source, terminal);
        }, reason: 'terminal did not receive the reviewed carrier choice');
        if (enabled) {
          await _waitForIroh(() {
            pump();
            return mutual(source, terminal);
          }, reason: 'terminal did not answer the reviewed relay');
          Future<void> proven(List<MessengerController> hops) async {
            final route = path(hops);
            await _waitForIroh(
              () {
                pump();
                return [
                  source,
                  ...hops,
                  terminal,
                ].every((d) => d.privatePathsForTesting()[route] == 'ready');
              },
              reason:
                  'origin did not receive the signed reply via ${hops.length} intermediaries',
            );
            expect(source.privatePathsForTesting(), {route: 'ready'});
          }

          await proven([via.first]);
          if (third) {
            for (final hops in [
              [via.last],
              via,
            ]) {
              await source.probePrivatePathForTesting(id(terminal), kind);
              expect(source.privatePathsForTesting().values, ['ready']);
              f.now = f.now.add(const Duration(minutes: 2));
              expect(source.privatePathsForTesting(), isEmpty);
              await source.probePrivatePathForTesting(id(terminal), kind);
              await proven(hops);
            }
          }
        }
        expect(known(source, target), isFalse);
        expect(known(target, source), isFalse);
        expect(
          source.privatePathKnownForTesting(id(terminal), TransportKind.matrix),
          isFalse,
        );
        final targetId = id(target);
        if (!third && !cancel) {
          // Inspect the authenticated payload itself. Ignoring an accidental
          // offer on the receiving side would still disclose it on the wire.
          final start = f.network.envelopes.length;
          final peer = source.contacts.singleWhere(
            (c) => c.deviceId == targetId,
          );
          await source.updateContactRoutingPreferences(
            targetId,
            peer.routing.copyWith(carryForContact: true),
          );
          Iterable<RelayEnvelope> profiles(String recipient, int after) => f
              .network
              .envelopes
              .skip(after)
              .where(
                (row) =>
                    row.senderDeviceId == id(source) &&
                    row.recipientDeviceId == recipient &&
                    row.kind == 'contact_exchange' &&
                    row.protocolVersion == 2,
              );
          await _waitForIroh(
            () => profiles(targetId, start).isNotEmpty,
            reason: 'ordinary contact profile did not arrive',
          );
          Future<Map<String, dynamic>> opened(
            MessengerController reader,
            ContactRecord sender,
            int after,
          ) async {
            final crypto = CryptoService(
              identityProvider: () => reader.identity!,
            );
            for (final row in profiles(id(reader), after).toList().reversed) {
              final body = await crypto.decryptMessage(
                contact: sender,
                envelope: row,
              );
              // Older peers also receive the signed bare invite.
              if (!body.startsWith('{')) {
                expect(body, isNot(contains('privatePathV1')));
                continue;
              }
              return jsonDecode(body) as Map<String, dynamic>;
            }
            throw StateError('Expected an authenticated structured profile.');
          }

          final ordinary = await opened(
            target,
            target.contacts.singleWhere((c) => c.deviceId == id(source)),
            start,
          );
          final own = await opened(
            terminal,
            terminal.ownDevices.singleWhere((c) => c.deviceId == id(source)),
            0,
          );
          expect(ordinary, isNot(contains('privatePathV1')));
          expect(own['privatePathV1'], enabled ? 1 : isNull);
          expect(
            ordinary['featureCapabilities'],
            contains(ApplicationCapability.forwardForContactsV1.name),
          );
          expect(own['featureCapabilities'], isNot(contains('privatePathV1')));
        }
        f.relay.shouldFailStore = (_, _, _, _, _) => true;
        for (final device in devices) {
          f.network.blockedPairs.add((
            device.identity!.irohEndpointId!,
            target.identity!.irohEndpointId!,
          ));
        }
        if (enabled) {
          f.registry.noteRoundTrip(
            id(terminal),
            kind,
            const Duration(milliseconds: 40),
          );
          f.registry
              .statsFor(id(terminal), kind)!
              .recordFailure(f.now, cooldown: const Duration(minutes: 5));
          expect(f.registry.statsFor(id(terminal), kind)!.failureStreak, 1);
          expect(source.limiterForTesting(kind)!.nearLimit, isFalse);
        }
        int frames(MessengerController device) => server.received
            .where(
              (stanza) =>
                  stanza.name == 'message' &&
                  stanza.attr('to') ==
                      device.xmppCarrierConfig!.address.fullJid &&
                  stanza.child('conest') != null,
            )
            .length;
        final sent = [for (final d in devices) frames(d)];
        final lastBudget = via.last.limiterForTesting(kind)!;
        final charged = lastBudget.usedShare;
        if (enabled && cancel) {
          middle.noteServerSlowDownForTesting(
            kind,
            const Duration(seconds: 20),
          );
        }
        await source.sendMessage(
          contact: source.contacts.singleWhere((c) => c.deviceId == targetId),
          body: 'private once',
        );
        bool pending(MessengerController d) => d.pendingForwardsForTesting.any(
          (row) => row.toDeviceId == targetId,
        );
        final sentMessage = source
            .messagesFor(targetId)
            .singleWhere((message) => message.body == 'private once');
        expect(sentMessage.state.awaitsRecipientAck, isTrue);
        if (enabled && cancel) {
          final budget = middle.limiterForTesting(kind)!;
          await _waitForIroh(
            () =>
                budget.queueLength > 0 &&
                middle.privatePathsForTesting()[key] == 'spent',
            reason: 'second handoff did not wait for the account',
          );
          // Source is neither the queued turn's next hop nor its terminal.
          // Losing it must still free that account slot immediately.
          final withdrawal = middle.withdrawPrivateHolder(id(source));
          expect(budget.queueLength, 0);
          expect(middle.privatePathsForTesting(), isEmpty);
          expect(await withdrawal, isTrue);
          expect(frames(terminal), sent.last);
          expect(terminal.privatePathsForTesting()[key], 'ready');
          await terminal.flushPendingChanges();
          await terminal.initialize(deferNetwork: true);
          expect(terminal.privatePathsForTesting(), isEmpty);
          expect(known(terminal, source), isFalse);
          expect(devices.any(pending), isFalse);
          expect(vault._snapshot.forwardUsage?.usageOf(id(source)), isNull);
          expect(vault._snapshot.forwardUsage?.usageOf(id(middle)), isNull);
          return;
        }
        await _waitForIroh(
          () => pending(terminal) || pending(middle),
          reason: 'terminal never reserved a sealed envelope',
        );
        expect(via.any(pending), isFalse);
        final row = terminal.pendingForwardsForTesting.singleWhere(
          (entry) => entry.toDeviceId == targetId,
        );
        expect(row.fromDeviceId, id(source));
        expect(row.ownerBinding, startsWith('xmpp:'));
        expect(row.envelope.senderDeviceId, id(source));
        expect(row.envelope.recipientDeviceId, targetId);
        expect(row.envelope.messageId, sentMessage.id);
        await terminal.flushPendingChanges();
        expect(vault._snapshot.forwardUsage!.usageOf(id(source))!.$1, 1);
        for (final hop in via) {
          expect(vault._snapshot.forwardUsage!.usageOf(id(hop)), isNull);
        }
        expect(frames(terminal), greaterThan(sent.last));
        if (third && enabled) {
          expect(via.last.carrierTransport(kind)!.limiter, same(lastBudget));
          expect(
            ((lastBudget.usedShare - charged) * quota).round(),
            frames(terminal) - sent.last,
          );
        }
        for (final device in devices) {
          expect(
            device.privatePathsForTesting(),
            enabled ? {key: 'spent'} : isEmpty,
          );
        }
        if (!third && !cancel) {
          // Only the terminal regains a path. A handoff to either sibling
          // cannot acknowledge the original text at the destination.
          await _waitForIroh(
            () => terminal.pendingForwardsForTesting.any(
              (entry) => entry.toDeviceId == targetId && entry.attempts == 1,
            ),
          );
          expect(
            target.messagesFor(id(source)).where((m) => m.id == sentMessage.id),
            isEmpty,
          );
          f.now = f.now.add(const Duration(seconds: 45));
          f.network.blockedPairs.remove((
            terminal.identity!.irohEndpointId!,
            target.identity!.irohEndpointId!,
          ));
          await terminal.retryUnacknowledgedMessagesNow();
          await _waitForIroh(
            () =>
                !pending(terminal) &&
                target
                    .messagesFor(id(source))
                    .any(
                      (m) =>
                          !m.outbound &&
                          m.id == sentMessage.id &&
                          m.body == 'private once',
                    ),
            reason:
                'original text did not reach its recipient through the terminal',
          );
          await _waitForIroh(
            () =>
                source
                    .messagesFor(targetId)
                    .singleWhere((m) => m.id == sentMessage.id)
                    .state ==
                DeliveryState.delivered,
            reason: 'original sender did not receive a delivery receipt',
          );
          expect(vault._snapshot.forwardUsage!.usageOf(id(source))!.$1, 1);
        }
        if (enabled) {
          for (final hop in via) {
            expect(frames(hop), greaterThan(sent[devices.indexOf(hop)]));
          }
          expect(await source.withdrawPrivateHolder(id(middle)), isTrue);
          expect(source.privatePathsForTesting(), isEmpty);
          f.now = f.now.add(const Duration(minutes: 2));
          expect(terminal.privatePathsForTesting(), isEmpty);
          for (final hop in via) {
            expect(hop.privatePathsForTesting(), isEmpty);
          }
        }
      },
    );

    privatePath();
    privatePath(cancel: true);
    privatePath(third: true);

    void busySibling({required bool emptyLan, bool cooling = false}) => test(
      cooling
          ? 'M45 a cooling XMPP path yields despite unrelated Iroh success'
          : emptyLan
          ? 'M45 LAN enabled without an endpoint cannot promote a busy sibling'
          : 'a fresh sibling with only busy XMPP yields to a willing contact',
      () async {
        const kind = TransportKind.xmpp;
        const quota = 250;
        final server = FakeXmppServer()
          ..addAccount('sender', 'one')
          ..addAccount('sibling', 'two');
        final network = XmppNetwork(
          connector: server.connect,
          webSocketConnector: server.connectWebSocket,
          webSocketLookup: null,
        );
        final f = _ForwardFixture();
        await f.start(xmpp: network);
        f.unblock();
        final sender = f.client;
        final volunteer = f.holder;
        Future<MessengerController> create(String name) async {
          final device = await _createController(
            relayClient: f.relay,
            displayName: name,
            lanAddresses: emptyLan ? const [] : const ['192.168.1.20'],
            nowProvider: () => f.now,
            xmppNetwork: network,
            transportRegistryFactory: f.network.registry,
          );
          addTearDown(device.dispose);
          return device;
        }

        final target = await create('Target');
        await _pairControllers(sender, target);
        final sibling = await create('Sibling');
        final invite = await sibling.startLinkAsNewDevice();
        await sender.startLinkFromQrCode(invite);
        await _waitForIroh(
          () => sender.linkCode != null && sibling.linkCode != null,
        );
        await sibling.confirmLinkCode();
        await sender.confirmLinkCode();
        await _waitForIroh(
          () =>
              sibling.linkState == LinkState.linked &&
              sender.ownDevices.isNotEmpty,
        );
        final senderId = sender.identity!.deviceId;
        final siblingId = sibling.identity!.deviceId;
        final volunteerId = volunteer.identity!.deviceId;
        final targetId = target.identity!.deviceId;
        sender.limiterBudgetForTesting = (transport, ordinary) =>
            transport == kind
            ? const LimiterBudget(name: 'local', quota: quota)
            : ordinary;
        await sender.enableXmppCarrier(
          jid: 'sender@xmpp.test',
          password: 'one',
        );
        await sibling.enableXmppCarrier(
          jid: 'sibling@xmpp.test',
          password: 'two',
        );
        await sibling.updateContactRoutingPreferences(
          senderId,
          sibling.ownDevices.single.routing.copyWith(carryForContact: true),
        );
        bool carries(ContactRecord device) => device.featureCapabilities
            .contains(ApplicationCapability.forwardForContactsV1);
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          unawaited(sibling.pollNow());
          final peer = sender.ownDevices.single;
          return sender.xmppChannel?.state == XmppCarrierState.connected &&
              sibling.xmppChannel?.state == XmppCarrierState.connected &&
              peer.carrierAddress(kind) == sibling.xmppChannel!.localAddress &&
              sibling.ownDevices.single.carrierAddress(kind) ==
                  sender.xmppChannel!.localAddress &&
              carries(peer) &&
              carries(
                sender.contacts.singleWhere((c) => c.deviceId == volunteerId),
              );
        });
        if (emptyLan) {
          final peer = sender.ownDevices.single;
          expect(peer.lanRouteHints, isEmpty);
          await sender.updateContactRoutingPreferences(
            siblingId,
            peer.routing.copyWith(
              transportPolicies: {
                for (final transport in TransportKind.values)
                  transport: transport == kind || transport == TransportKind.lan
                      ? TransportPolicy.automatic
                      : TransportPolicy.disabled,
              },
            ),
          );
        } else {
          expect(await sender.withdrawPrivateHolder(siblingId), isTrue);
        }
        final review = sender.reviewPrivateHolder(
          deviceId: siblingId,
          kind: kind,
          mode: PrivateHolderMode.relay,
        );
        expect(
          await sender.confirmPrivateHolder(review!, consent: true),
          isTrue,
        );
        expect(
          sender.ownDevices.single.routing.privateHolder.permitsUnscoped,
          emptyLan,
        );
        await sibling.sendAccountSyncForTesting(senderId, {
          'type': 'reach',
          'heard': {targetId: 2},
        });
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          return sender.ownReachForTesting(siblingId)?[targetId] == 2;
        });
        final turns = sender.limiterForTesting(kind)!;
        expect(turns.nearLimit, isFalse);
        if (cooling) {
          final registry = f.clientRegistry;
          const sample = Duration(milliseconds: 40);
          registry.noteRoundTrip(siblingId, TransportKind.iroh, sample);
          registry.noteRoundTrip(siblingId, kind, sample);
          final path = registry.statsFor(siblingId, kind)!;
          path.recordFailure(f.now, cooldown: const Duration(minutes: 5));
          expect(path.coolingAt(f.now), isTrue);
          expect(registry.failingToReach(siblingId), isFalse);
        } else {
          await turns.acquire(cost: 200);
          expect(turns.nearLimit, isTrue);
        }
        f.relay.shouldFailStore = (_, _, _, _, _) => true;
        f.network.blockedPairs.addAll([
          (sender.identity!.irohEndpointId!, target.identity!.irohEndpointId!),
          (sibling.identity!.irohEndpointId!, target.identity!.irohEndpointId!),
        ]);
        var asked = false;
        f.network.holdEnvelope = (envelope) async {
          if (envelope.kind != 'forward_request' ||
              envelope.senderDeviceId != senderId ||
              envelope.recipientDeviceId != volunteerId) {
            return false;
          }
          asked = true;
          return true;
        };
        bool queued() => sibling.pendingForwardsForTesting.any(
          (row) => row.toDeviceId == targetId,
        );
        await sender.sendMessage(
          contact: sender.contacts.singleWhere((c) => c.deviceId == targetId),
          body: 'prefer a route with capacity',
        );
        await _waitForIroh(() => asked || queued());
        expect(asked, isTrue);
        expect(queued(), isFalse);
      },
    );
    busySibling(emptyLan: false);
    busySibling(emptyLan: true);
    busySibling(emptyLan: false, cooling: true);

    test(
      'a fresh private reach report selects a confirmed sibling first',
      () async {
        final f = _ForwardFixture();
        await f.start();
        final sender = f.client;
        final volunteer = f.holder;
        Future<MessengerController> create(String name) async {
          final device = await _createController(
            relayClient: f.relay,
            displayName: name,
            nowProvider: () => f.now,
            transportRegistryFactory: f.network.registry,
          );
          addTearDown(device.dispose);
          return device;
        }

        final target = await create('Target');
        await _pairControllers(sender, target);
        final sibling = await create('Sibling');
        final invite = await sibling.startLinkAsNewDevice();
        await sender.startLinkFromQrCode(invite);
        await _waitForIroh(
          () => sender.linkCode != null && sibling.linkCode != null,
        );
        await sibling.confirmLinkCode();
        await sender.confirmLinkCode();
        await _waitForIroh(
          () =>
              sibling.linkState == LinkState.linked &&
              sender.ownDevices.isNotEmpty,
        );

        final senderId = sender.identity!.deviceId;
        final siblingId = sibling.identity!.deviceId;
        final targetId = target.identity!.deviceId;
        await sibling.updateContactRoutingPreferences(
          senderId,
          sibling.ownDevices.single.routing.copyWith(carryForContact: true),
        );
        await sibling.sendAccountSyncForTesting(senderId, {
          'type': 'reach',
          'heard': {targetId: 2},
        });
        bool carries(ContactRecord device) => device.featureCapabilities
            .contains(ApplicationCapability.forwardForContactsV1);
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          return sender.ownReachForTesting(siblingId)?[targetId] == 2 &&
              carries(sender.ownDevices.single) &&
              carries(
                sender.contacts.singleWhere(
                  (c) => c.deviceId == volunteer.identity!.deviceId,
                ),
              );
        }, reason: 'The sender did not receive both capability advertisements');

        f.relay.shouldFailStore = (_, _, _, _, _) => true;
        f.network.blockedPairs.add((
          sender.identity!.irohEndpointId!,
          target.identity!.irohEndpointId!,
        ));
        final asked = <String>[];
        f.network.holdEnvelope = (envelope) async {
          if (envelope.kind != 'forward_request' ||
              envelope.senderDeviceId != senderId) {
            return false;
          }
          asked.add(envelope.recipientDeviceId);
          return true;
        };
        await sender.sendMessage(
          contact: sender.contacts.singleWhere((c) => c.deviceId == targetId),
          body: 'private holder first',
        );
        await _waitForIroh(() => asked.isNotEmpty);
        expect(asked.first, siblingId);
        await sender.revokeAccountDevice(siblingId);
        asked.clear();
        await sender.sendMessage(
          contact: sender.contacts.singleWhere((c) => c.deviceId == targetId),
          body: 'use the consenting fallback',
        );
        await _waitForIroh(() => asked.isNotEmpty);
        expect(asked, everyElement(volunteer.identity!.deviceId));
      },
    );

    test(
      'a holder that knows the target cannot bypass text refusals',
      () async {
        final f = _ForwardFixture();
        await f.start();
        final sender = f.client;
        final target = await _createController(
          relayClient: f.relay,
          displayName: 'Target',
          nowProvider: () => f.now,
          transportRegistryFactory: f.network.registry,
        );
        addTearDown(target.dispose);
        await _pairControllers(sender, target);
        await _pairControllers(f.holder, target);
        final targetId = target.identity!.deviceId;
        final holderId = f.holder.identity!.deviceId;
        ContactRecord peer(String id) =>
            sender.contacts.singleWhere((c) => c.deviceId == id);
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          return peer(holderId).featureCapabilities.contains(
            ApplicationCapability.forwardForContactsV1,
          );
        });
        final prefs = peer(targetId).routing;
        await sender.updateContactRoutingPreferences(
          targetId,
          prefs.copyWith(
            contentRefusals: prefs.contentRefusals
                .withRefused(TransportKind.iroh, ContentClass.text, true)
                .withRefused(
                  TransportKind.conestRelay,
                  ContentClass.text,
                  true,
                ),
          ),
        );
        f.relay.shouldFailStore = (_, _, _, _, _) => true;
        f.network.blockedPairs.add((
          sender.identity!.irohEndpointId!,
          target.identity!.irohEndpointId!,
        ));
        final asked = <String>[];
        f.network.holdEnvelope = (envelope) async {
          if (envelope.kind != 'forward_request' ||
              envelope.senderDeviceId != sender.identity!.deviceId) {
            return false;
          }
          asked.add(envelope.recipientDeviceId);
          return true;
        };
        await sender.sendMessage(contact: peer(targetId), body: 'hold this');
        await sender.retryUnacknowledgedMessagesNow();
        expect(asked, isEmpty);
        await sender.updateContactRoutingPreferences(targetId, prefs);
        await sender.sendMessage(
          contact: peer(targetId),
          body: 'can carry now',
        );
        await _waitForIroh(() => asked.isNotEmpty);
        expect(asked, everyElement(holderId));
      },
    );

    test('malformed hint shapes never reserve a new row', () async {
      final f = _ForwardFixture();
      await f.start();
      f.unblock();
      for (final hints in [
        {'routes': 'bad'},
        {'direct': {}},
        {'routes': List.filled(5, {})},
        {'direct': List.filled(9, 'example.org')},
      ]) {
        await f.request(hints: hints);
      }
      await f.holder.flushPendingChanges();
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(f.attempts, isEmpty);
      // The malformed envelopes did not block the rest of the inbox.
      await f.request();
      await _waitForIroh(() => f.attempts.length == 2);
    });

    test(
      'M45 a listed sibling cannot fall back to ordinary forwarding consent',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(sibling: true, vault: vault);
        f.unblock();
        final holder = f.holder;
        final device = f.client.identity!.deviceId;
        await holder.flushPendingChanges();
        // Startup reconciles the role from the device list. Model a stale
        // contact row after reconciliation while the list still names it.
        holder.clearOwnDeviceRoleForTesting(device);
        await f.consent(true);
        final known = holder.contacts.singleWhere((c) => c.deviceId == device);
        expect(known.canSendOutbound, isTrue);
        expect(known.routing.carryForContact, isTrue);
        expect(known.ownDevice, isFalse);
        expect(holder.accountDevices?.deviceFor(device), isNotNull);
        await f.request(route: MessageRoute.conestRelay);
        await holder.flushPendingChanges();
        expect(holder.pendingForwardsForTesting, isEmpty);
        expect(vault._snapshot.forwardUsage?.usageOf(device), isNull);
        expect(f.attempts, isEmpty);
      },
    );

    test('a removed destination cannot become an unknown relay hint', () async {
      final vault = _MemoryVaultStore();
      final f = _ForwardFixture();
      await f.start(vault: vault);
      f.unblock();
      await f.holder.flushPendingChanges();
      vault._snapshot = vault._snapshot.copyWith(
        contactRemovalTombstones: {
          _ForwardFixture.target: ContactRemovalTombstone(
            deviceId: _ForwardFixture.target,
            removedAt: f.now,
          ),
        },
      );
      await f.holder.initialize(requireUnlock: true);
      await f.request();
      await f.holder.retryUnacknowledgedMessagesNow();
      await f.holder.flushPendingChanges();
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(f.attempts, isEmpty);
    });

    test(
      'M45 revocation removes queued replies from the retired destination',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault, sibling: true);
        f.unblock();
        await f.holder.flushPendingChanges();
        final retired = f.savedReply('retired');
        final kept = f.savedReply('kept', sender: 'dev-independent');
        vault._snapshot = vault._snapshot.copyWith(
          pendingForwards: [retired, kept],
        );
        await f.holder.initialize(requireUnlock: true);
        expect(f.holder.pendingForwardsForTesting, [same(retired), same(kept)]);
        await f.holder.revokeAccountDevice(_ForwardFixture.target);
        await f.holder.flushPendingChanges();
        expect(
          f.holder.accountDevices!.revoked,
          contains(_ForwardFixture.target),
        );
        expect(f.holder.pendingForwardsForTesting, [same(kept)]);
        expect(vault._snapshot.pendingForwards, [same(kept)]);
      },
    );

    test(
      'M45 restored replies recheck the remote party before retry',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.holder.flushPendingChanges();
        final retired = f.savedReply('retired');
        final kept = f.savedReply('kept', sender: 'dev-independent');
        vault._snapshot = vault._snapshot.copyWith(
          pendingForwards: [retired, kept],
          contactRemovalTombstones: {
            _ForwardFixture.target: ContactRemovalTombstone(
              deviceId: _ForwardFixture.target,
              removedAt: f.now,
            ),
          },
        );
        await f.holder.initialize(requireUnlock: true);
        await f.holder.pollNow();
        expect(f.holder.pendingForwardsForTesting, [same(retired), same(kept)]);
        f.now = f.now.add(const Duration(seconds: 30));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => !f.holder.pendingForwardsForTesting.contains(kept),
        );
        await f.holder.flushPendingChanges();
        expect(f.holder.pendingForwardsForTesting, [same(retired)]);
        expect(vault._snapshot.pendingForwards, [same(retired)]);
      },
    );

    test(
      'M45 a known reply sender must still belong to the same account',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        final remote = await _createController(
          relayClient: f.relay,
          displayName: 'Remote',
          nowProvider: () => f.now,
          transportRegistryFactory: f.network.registry,
        );
        addTearDown(remote.dispose);
        await _pairControllers(f.holder, remote);
        await f.holder.flushPendingChanges();
        final sender = remote.identity!.deviceId;
        final stale = f.savedReply('stale', sender: sender);
        final current = f.savedReply(
          'current',
          sender: sender,
          account: remote.identity!.accountId,
        );
        vault._snapshot = vault._snapshot.copyWith(
          pendingForwards: [stale, current],
        );
        await f.holder.initialize(requireUnlock: true);
        await f.holder.pollNow();
        f.now = f.now.add(const Duration(seconds: 30));
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => !f.holder.pendingForwardsForTesting.contains(current),
        );
        expect(f.holder.pendingForwardsForTesting, [same(stale)]);
        await f.holder.removeContact(sender, notifyPeer: false);
        await f.holder.flushPendingChanges();
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        expect(vault._snapshot.pendingForwards, isEmpty);
      },
    );

    test('an expired request cannot continue to a second store', () async {
      final f = _ForwardFixture();
      await f.start();
      await f.request();
      await f.entered.future.timeout(const Duration(seconds: 5));
      f.now = f.now.add(const Duration(days: 7, microseconds: 1));
      await f.holder.retryUnacknowledgedMessagesNow();
      await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
      f.unblock();
      await _waitForIroh(() => f.attempts.isNotEmpty);
      expect(f.attempts, [_ForwardFixture.first]);
    });

    test('a clock correction during dispatch holds the next hint', () async {
      final f = _ForwardFixture();
      await f.start();
      await f.request();
      await f.entered.future.timeout(const Duration(seconds: 5));
      final original = f.holder.pendingForwardsForTesting.single;
      f.now = f.now.subtract(const Duration(minutes: 2));
      f.unblock();
      await _waitForIroh(() => f.attempts.isNotEmpty);
      await f.holder.retryUnacknowledgedMessagesNow();
      await Future<void>.delayed(Duration.zero);
      expect(f.holder.pendingForwardsForTesting.single, same(original));
      expect(f.attempts, [_ForwardFixture.first]);
      f.now = original.receivedAt;
      await f.holder.retryUnacknowledgedMessagesNow();
      await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
      expect(f.attempts, [
        _ForwardFixture.first,
        _ForwardFixture.first,
        _ForwardFixture.second,
      ]);
    });

    for (final mode in ['disabled', 'ask', 'text refused']) {
      test('a relay hint respects current $mode policy on retry', () async {
        final f = _ForwardFixture();
        await f.start();
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        final original = f.holder.pendingForwardsForTesting.single;
        final prefs = f.holder.identity!.connectivity;
        const relay = TransportKind.conestRelay;
        await f.holder.updateGlobalConnectivity(
          mode == 'text refused'
              ? prefs.copyWith(
                  contentRefusals: prefs.contentRefusals.withRefused(
                    relay,
                    ContentClass.text,
                    true,
                  ),
                )
              : prefs.copyWith(
                  transportPolicies: {
                    ...prefs.transportPolicies,
                    relay: mode == 'ask'
                        ? TransportPolicy.askBeforeUse
                        : TransportPolicy.disabled,
                  },
                ),
        );
        f.now = f.now.add(const Duration(minutes: 30));
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.attempts, [_ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting.single, same(original));
        await f.holder.updateGlobalConnectivity(prefs);
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 2,
        );
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
      });
    }

    test('opt-out during the vault write prevents the first store', () async {
      final f = _ForwardFixture();
      final vault = _ForwardVault();
      await f.start(vault: vault);
      f.unblock();
      final request = f.request();
      await vault.queued.future.timeout(const Duration(seconds: 5));
      final off = f.consent(false);
      vault.release.complete();
      await Future.wait([off, request]);
      await Future<void>.delayed(Duration.zero);
      expect(f.holder.pendingForwardsForTesting, isEmpty);
      expect(f.entered.isCompleted, isFalse);
    });

    test(
      'only one attempt owns a held request across the scheduled drain',
      () async {
        final f = _ForwardFixture();
        await f.start();
        await f.request();
        await f.entered.future.timeout(const Duration(seconds: 5));
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.attempts, isEmpty);
        f.unblock();
        await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.second]);
      },
    );

    test(
      'opt-out stops the next hinted store even after consent returns',
      () async {
        final f = _ForwardFixture();
        await f.start();
        await f.request();
        await f.entered.future.timeout(const Duration(seconds: 5));
        await f.consent(false);
        await f.consent(true);
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        expect(f.attempts, [_ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting, isEmpty);
      },
    );

    test('a held completion cannot settle a new same-id request', () async {
      final f = _ForwardFixture();
      await f.start();
      await f.request();
      await f.entered.future.timeout(const Duration(seconds: 5));
      await f.consent(false);
      await f.consent(true);
      await f.request(onlyFirst: true);
      await _waitForIroh(
        () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
      );
      final replacement = f.holder.pendingForwardsForTesting.single;
      f.unblock();
      await _waitForIroh(() => f.attempts.length >= 2);
      expect(f.holder.pendingForwardsForTesting.single, same(replacement));
      expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
    });

    test('revocation retires a confirmed sibling during a store', () async {
      final f = _ForwardFixture();
      await f.start(sibling: true);
      await f.request();
      await f.entered.future.timeout(const Duration(seconds: 5));
      await f.holder.revokeAccountDevice(f.client.identity!.deviceId);
      f.unblock();
      await _waitForIroh(() => f.attempts.isNotEmpty);
      f.now = f.now.add(const Duration(minutes: 20));
      await f.holder.retryUnacknowledgedMessagesNow();
      await Future<void>.delayed(Duration.zero);
      expect(f.attempts, [_ForwardFixture.first]);
      expect(f.holder.pendingForwardsForTesting, isEmpty);
    });

    test(
      'a revoked destination never becomes an unknown hint target',
      () async {
        final f = _ForwardFixture();
        await f.start(sibling: true);
        await f.request();
        await f.entered.future.timeout(const Duration(seconds: 5));
        await f.holder.revokeAccountDevice(_ForwardFixture.target);
        expect(
          f.holder.accountDevices!.revoked,
          contains(_ForwardFixture.target),
        );
        expect(f.holder.pendingForwardsForTesting, isEmpty);
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        await f.request();
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.attempts, [_ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting, isEmpty);
      },
    );

    for (final change in ['opt-out', 'profile reload', 'none']) {
      test('return permission after $change', () async {
        final vault = _ReplyVault();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request();
        await _waitForIroh(
          () =>
              f.attempts.isNotEmpty &&
              f.holder.pendingForwardsForTesting.isEmpty,
        );
        await f.holder.flushPendingChanges();
        if (change == 'opt-out') {
          await f.consent(false);
          await f.consent(true);
        } else if (change == 'profile reload') {
          await f.holder.initialize(requireUnlock: true);
        }
        await f.reply('return');
        expect(vault.queued, change == 'none' ? {'return'} : isEmpty);
        expect(f.holder.contacts.single.routing.carryForContact, isTrue);
      });
    }

    test(
      'M45 an expired duplicate yields atomically on admission before a drain',
      () async {
        final vault = _HolderDecisionVault();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        Future<void> request() =>
            f.request(onlyFirst: true, route: MessageRoute.viaContact);
        await request();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final old = f.holder.pendingForwardsForTesting.single;
        final charge = vault._snapshot.forwardUsage!;
        f.now = old.receivedAt.add(const Duration(days: 7));
        await request();
        expect(f.holder.pendingForwardsForTesting.single, same(old));
        expect(f.attempts, hasLength(1));

        f.now = f.now.add(const Duration(microseconds: 1));
        vault.failForward = true;
        await request();
        expect(vault.refused, 1);
        expect(f.holder.pendingForwardsForTesting.single, same(old));
        expect(vault._snapshot.pendingForwards.single, same(old));
        expect(vault._snapshot.forwardUsage, same(charge));
        expect(f.attempts, hasLength(1));

        vault.failForward = false;
        await request();
        await _waitForIroh(
          () =>
              f.attempts.length == 2 &&
              f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final fresh = f.holder.pendingForwardsForTesting.single;
        expect(fresh.envelope.messageId, old.envelope.messageId);
        expect(fresh.receivedAt, f.now);
        expect(vault._snapshot.pendingForwards.single, same(fresh));
        final usage = vault._snapshot.forwardUsage!;
        expect(usage.day, ForwardUsage.dayOf(f.now));
        expect(usage.usageOf(old.fromDeviceId)!.$1, 1);
      },
    );

    test(
      'an expired row cannot discard a fresh same-id row on restore',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final fresh = f.holder.pendingForwardsForTesting.single;
        final expired = PendingForward(
          fromDeviceId: fresh.fromDeviceId,
          toDeviceId: fresh.toDeviceId,
          envelope: fresh.envelope,
          hints: fresh.hints,
          receivedAt: f.now.subtract(const Duration(days: 8)),
        );
        vault._snapshot = vault._snapshot.copyWith(
          pendingForwards: [expired, fresh],
        );
        await f.holder.initialize(requireUnlock: true);
        await f.holder.retryUnacknowledgedMessagesNow();
        await Future<void>.delayed(Duration.zero);
        expect(f.holder.pendingForwardsForTesting, [same(fresh)]);
      },
    );

    test('malformed restored hints remain parked until expiry', () async {
      final vault = _MemoryVaultStore();
      final f = _ForwardFixture();
      await f.start(vault: vault);
      f.unblock();
      await f.request(onlyFirst: true);
      await _waitForIroh(
        () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
      );
      await f.holder.flushPendingChanges();
      final saved = f.holder.pendingForwardsForTesting.single;
      final damaged = PendingForward(
        fromDeviceId: saved.fromDeviceId,
        toDeviceId: saved.toDeviceId,
        envelope: saved.envelope,
        hints: {...saved.hints, 'direct': 'bad'},
        receivedAt: saved.receivedAt,
      );
      vault._snapshot = vault._snapshot.copyWith(pendingForwards: [damaged]);
      await f.holder.initialize(requireUnlock: true);
      await f.holder.retryUnacknowledgedMessagesNow();
      await Future<void>.delayed(Duration.zero);
      expect(f.holder.pendingForwardsForTesting, [same(damaged)]);
      expect(f.attempts, [_ForwardFixture.first]);
      f.now = f.now.add(const Duration(days: 8));
      await f.holder.retryUnacknowledgedMessagesNow();
      await _waitForIroh(() => f.holder.pendingForwardsForTesting.isEmpty);
    });

    test(
      'a parked batch yields to the next row and reload resets its cursor',
      () async {
        final vault = _MemoryVaultStore();
        final f = _ForwardFixture();
        await f.start(vault: vault);
        f.unblock();
        await f.request(onlyFirst: true);
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.singleOrNull?.attempts == 1,
        );
        await f.holder.flushPendingChanges();
        final eligible = f.holder.pendingForwardsForTesting.single;
        final parked = [
          for (var i = 0; i < 20; i++)
            PendingForward(
              fromDeviceId: eligible.fromDeviceId,
              toDeviceId: eligible.toDeviceId,
              envelope: RelayEnvelope.fromJson({
                ...eligible.envelope.toJson(),
                'messageId': 'parked-$i',
              }),
              hints: {...eligible.hints, 'direct': 'bad'},
              receivedAt: eligible.receivedAt,
              lastAttemptAt: eligible.lastAttemptAt,
              attempts: eligible.attempts,
            ),
        ];
        final restored = [...parked, eligible];
        vault._snapshot = vault._snapshot.copyWith(pendingForwards: restored);
        final at = f.now;
        for (var profile = 0; profile < 2; profile++) {
          f.now = at;
          await f.holder.initialize(requireUnlock: true);
          // Join the automatic startup poll while every retry is still
          // parked. Advancing the clock before it finishes would issue
          // two valid drains instead of the single one under test.
          await f.holder.pollNow();
          expect(f.holder.pendingForwardsForTesting, restored);
          f.now = at.add(const Duration(seconds: 30));
          await f.holder.retryUnacknowledgedMessagesNow();
          await Future<void>.delayed(Duration.zero);
          expect(f.attempts, [_ForwardFixture.first], reason: 'load $profile');
          expect(f.holder.pendingForwardsForTesting, restored);
        }
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(
          () => f.holder.pendingForwardsForTesting.last.attempts == 2,
        );
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
        expect(f.holder.pendingForwardsForTesting.take(20), parked);
      },
    );

    for (final issued in [true, false]) {
      test(
        'Iroh retirement preserves issued acceptance $issued without redial',
        () async {
          final f = _ForwardFixture();
          await f.start();
          f.network.bridges[f.endpoint] = _InProcessIrohBridge(
            f.network,
            f.endpoint,
          );
          final dial = Completer<void>();
          final finish = Completer<void>();
          addTearDown(() {
            if (!finish.isCompleted) finish.complete();
          });
          f.network.holdEnvelope = (envelope) async {
            if (envelope.recipientDeviceId != _ForwardFixture.target) {
              return false;
            }
            if (!dial.isCompleted) dial.complete();
            await finish.future;
            if (!issued) throw StateError('First stream refused.');
            return true;
          };
          f.unblock();
          await f.request(iroh: true);
          await dial.future.timeout(const Duration(seconds: 5));
          final original = f.holder.pendingForwardsForTesting.single;
          f.registry.register(f.registry.adapterFor(TransportKind.iroh)!);
          finish.complete();
          await Future<void>.delayed(Duration.zero);
          if (issued) {
            expect(f.holder.pendingForwardsForTesting, isEmpty);
          } else {
            expect(f.holder.pendingForwardsForTesting, [same(original)]);
            expect(original.attempts, 0);
            expect(original.lastAttemptAt, isNull);
          }
          expect(
            f.network.hintsSent.where((hint) => hint.$2 == f.endpoint),
            hasLength(1),
          );
        },
      );
    }

    test(
      'Iroh replacement retires fallback, a fresh retry uses the current default',
      () async {
        final f = _ForwardFixture();
        await f.start();
        await f.request(iroh: true);
        await f.entered.future.timeout(const Duration(seconds: 5));
        final iroh = f.registry.adapterFor(TransportKind.iroh)!;
        f.registry.register(iroh);
        f.unblock();
        await _waitForIroh(() => f.attempts.isNotEmpty);
        Iterable<Object> issued() =>
            f.network.hintsSent.where((hint) => hint.$2 == f.endpoint);
        expect(issued(), isEmpty);
        final retained = f.holder.pendingForwardsForTesting.single;
        expect(retained.attempts, 0);
        expect(retained.lastAttemptAt, isNull);
        await f.holder.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() => issued().isNotEmpty);
        expect(f.holder.pendingForwardsForTesting.single.attempts, 1);
        expect(f.attempts, [_ForwardFixture.first, _ForwardFixture.first]);
      },
    );
  });
}
