part of 'messenger_controller_test.dart';

class _HeldPreviewStore extends _MemoryVaultStore {
  final opened = Completer<void>();
  final release = Completer<void>();
  int reads = 0;

  @override
  Future<({File file, List<int> key})> linkPreviewStore() async {
    if (++reads == 1) {
      opened.complete();
      await release.future;
    }
    return super.linkPreviewStore();
  }
}

void registerMessengerControllerShard15() {
  group('Bluetooth mesh carrier', () {
    registerBitchatHiddenControllerTests(
      create: (area, now) => _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
        nowProvider: now,
      ),
    );
    test(
      'desktop native connector drives the controller and adapter state',
      () async {
        final native = FakeDesktopBleNative();
        native.status['peripheral'] = false;
        native.status['problem'] = 'This Bluetooth adapter cannot advertise.';
        late DesktopBitchatLinks desktop;
        var starts = 0;
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Desktop',
          bitchatConnector: () async {
            starts++;
            desktop = await DesktopBitchatLinks.start(native: native);
            return desktop;
          },
        );
        addTearDown(controller.dispose);
        expect(controller.bitchatAvailable, isTrue);
        await controller.enableBitchatCarrier();
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (controller.bitchatChannel?.state !=
                BitchatCarrierState.running &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(starts, 1);
        expect(native.opened, isTrue);
        desktop.pollNow();
        await Future<void>.delayed(Duration.zero);
        expect(
          controller.bitchatChannel!.lastError,
          contains('cannot advertise'),
        );
        expect(
          controller.bitchatChannel!.adapterStatus,
          contains('Mock adapter'),
        );
        await controller.disableBitchatCarrier();
        expect(native.closes, 1);
      },
    );

    test('a contact is added over the mesh alone, through its inbox', () async {
      final area = FakeBleNeighbourhood()
        ..connect('alice', 'relay')
        ..connect('relay', 'bob')
        ..connect('relay', 'dave')
        ..connect('relay', 'carol');
      BitchatNode(
        links: area.node('relay'),
        onPrivate: (_, _) => BitchatPrivate.notMine,
      );
      final relay = _FakeRelayClient();
      Future<MessengerController> device(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          bitchatConnector: () async => area.node(name.toLowerCase()),
        );
        addTearDown(controller.dispose);
        // Every other route off: the request can only go by the mesh.
        // (Before the mesh starts: a policy change restarts it.)
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            lanEnabled: false,
            transportPolicies: {
              for (final kind in TransportKind.values)
                kind: kind == TransportKind.bitchat
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
            },
          ),
        );
        await controller.enableBitchatCarrier();
        return controller;
      }

      final alice = await device('Alice');
      final bob = await device('Bob');
      final dave = await device('Dave');
      final carol = await device('Carol');
      Future<void> until(bool Function() done, String what) async {
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (!done() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(done(), isTrue, reason: what);
      }

      await until(
        () => alice.bitchatChannel?.localAddress != null,
        'Alice is on the mesh',
      );
      final invite = (await alice.buildInvite()).encodePayload();
      // The mesh address, with the inbox secret for a first request.
      final hint = parseBitchatInviteHint(
        ContactInvite.decodePayload(
          invite,
        ).carrierHints[TransportKind.bitchat]!,
      )!;
      expect(hint.address, alice.bitchatChannel!.localAddress);
      expect(hint.inboxSecret, alice.bitchatCarrierConfig!.inboxSecret);
      // Two at once: their requests are kept apart (one sender id each).
      await Future.wait([
        bob.addContactFromInvite(
          alias: 'Alice',
          payload: invite,
          codephrase: '',
        ),
        dave.addContactFromInvite(
          alias: 'Alice',
          payload: invite,
          codephrase: '',
        ),
      ]);
      final bobId = bob.identity!.deviceId;
      final daveId = dave.identity!.deviceId;
      // Bob keeps the plain address, and the secret apart.
      expect(
        bob.contacts.single.carrierAddress(TransportKind.bitchat),
        hint.address,
      );
      expect(bob.contacts.single.bitchatInboxSecret, hint.inboxSecret);
      await until(
        () =>
            alice.pendingContactRequests.any(
              (r) => r.senderDeviceId == bobId,
            ) &&
            alice.pendingContactRequests.any((r) => r.senderDeviceId == daveId),
        'both requests reach Alice through her mesh inbox',
      );
      await alice.approvePendingContactRequest(
        alice.pendingContactRequests
            .firstWhere((r) => r.senderDeviceId == bobId)
            .id,
      );
      await until(
        () => bob.contacts.single.canSendOutbound,
        'Bob hears Alice accepted',
      );
      await bob.sendMessage(
        contact: bob.contacts.single,
        body: 'over the mesh',
      );
      await until(
        () => alice.messagesFor(bobId).any((m) => m.body == 'over the mesh'),
        'a message follows',
      );
      // Carol, on the same mesh, got nothing she could read.
      expect(carol.pendingContactRequests, isEmpty);
      expect(carol.contacts, isEmpty);
    });

    test(
      'a mesh request is not sent on an inbox secret likely expired',
      () async {
        final area = FakeBleNeighbourhood()..connect('alice', 'relay');
        BitchatNode(
          links: area.node('relay'),
          onPrivate: (_, _) => BitchatPrivate.notMine,
        );
        final relay = _FakeRelayClient();
        var bobBehind = Duration.zero;
        Future<MessengerController> device(
          String name, {
          DateTime Function()? now,
        }) async {
          final controller = await _createController(
            relayClient: relay,
            displayName: name,
            bitchatConnector: () async => area.node(name.toLowerCase()),
            nowProvider: now,
          );
          addTearDown(controller.dispose);
          await controller.updateGlobalConnectivity(
            controller.identity!.connectivity.copyWith(
              lanEnabled: false,
              transportPolicies: {
                for (final kind in TransportKind.values)
                  kind: kind == TransportKind.bitchat
                      ? TransportPolicy.automatic
                      : TransportPolicy.disabled,
              },
            ),
          );
          await controller.enableBitchatCarrier();
          return controller;
        }

        Future<void> until(bool Function() done, String what) async {
          final deadline = DateTime.now().add(const Duration(seconds: 15));
          while (!done() && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(done(), isTrue, reason: what);
        }

        final alice = await device('Alice');
        // Bob took Alice's invite 15 days ago, out of her range.
        final bob = await device(
          'Bob',
          now: () => DateTime.now().toUtc().subtract(bobBehind),
        );
        await until(
          () => alice.bitchatChannel?.localAddress != null,
          'Alice is on the mesh',
        );
        final invite = (await alice.buildInvite()).encodePayload();
        bobBehind = const Duration(days: 15);
        await bob.addContactFromInvite(
          alias: 'Alice',
          payload: invite,
          codephrase: '',
        );
        bobBehind = Duration.zero;
        // Now in range, and asking again: by now Alice no longer listens on
        // that secret (two rotations), so nothing goes to an inbox that may
        // be someone else's guess.
        area.connect('relay', 'bob');
        final aliceId = alice.identity!.deviceId;
        await bob.retryContactPairingNow(aliceId);
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(alice.pendingContactRequests, isEmpty);
        expect(bob.contacts.single.bitchatInboxSecret, isNotNull);
      },
    );

    test('two devices talk through a relaying phone', () async {
      final area = FakeBleNeighbourhood()
        ..connect('alice', 'relay')
        ..connect('relay', 'bob');
      // A bitchat phone between them that only relays.
      final relayNode = BitchatNode(
        links: area.node('relay'),
        onPrivate: (_, _) => BitchatPrivate.notMine,
      );
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        bitchatConnector: () async => area.node('bob'),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(() async {
        // Stop forwarding before the endpoint links close. Queue one final
        // frame so this ordering is exercised without a timer or sleep.
        final markerPayload = Uint8List.fromList(
          utf8.encode('queued final frame'),
        );
        final finalFrame = BitchatPacket(
          type: BitchatType.message,
          senderId: Uint8List.fromList(List.filled(8, 1)),
          timestamp: DateTime.now().toUtc().millisecondsSinceEpoch,
          payload: markerPayload,
        ).encode();
        unawaited(area.node('alice').broadcast(finalFrame));
        await relayNode.stop();
        await area.drain();
        final matchingFrames = area.airtime
            .map(BitchatPacket.decode)
            .where(
              (packet) =>
                  packet != null &&
                  packet.type == BitchatType.message &&
                  packet.payload.toString() == markerPayload.toString(),
            )
            .toList();
        expect(matchingFrames, hasLength(1));
        expect(matchingFrames.single!.ttl, bitchatDefaultTtl);
        await bob.disableBitchatCarrier();
        await alice.disableBitchatCarrier();
        await area.drain();
        await area.node('relay').close();
      });
      await _pairControllers(alice, bob);
      await alice.enableBitchatCarrier();
      await bob.enableBitchatCarrier();
      for (var round = 0; round < 6; round++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        bob.contacts.single.carrierAddress(TransportKind.bitchat),
        alice.bitchatChannel!.localAddress,
      );

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by bluetooth');
      final bobId = bob.identity!.deviceId;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!alice.messagesFor(bobId).any((m) => m.body == 'by bluetooth') &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by bluetooth');
      expect(received.route, MessageRoute.bitchat);
      expect(
        isValidBitchatAddress(alice.bitchatChannel!.localAddress!),
        isTrue,
      );
    });

    Future<void> until(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    test('bitchat users nearby chat with a reachable device', () async {
      final area = FakeBleNeighbourhood()..connect('alice', 'phone');
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
      );
      addTearDown(alice.dispose);
      await alice.enableBitchatCarrier();
      await until(
        () => alice.bitchatChannel?.state == BitchatCarrierState.running,
      );
      final phone = await _FakeBitchatPhone.start(area, 'phone');
      addTearDown(phone.stop);
      // Hidden by default: the phone never hears of Alice.
      expect(alice.bitchatReachable, isFalse);
      expect(alice.bitchatPeerId, isNull);
      await phone.say('anyone?');
      await until(() => alice.bitchatChats.mesh.isNotEmpty);
      expect(alice.bitchatChats.mesh.single.text, 'anyone?');
      expect(alice.bitchatChats.unread[BitchatChats.meshKey], 1);
      expect(phone.direct.peers, isEmpty);
      expect(() => alice.sendBitchatMeshMessage('hi'), throwsStateError);

      await alice.setBitchatNickname('ali');
      await alice.setBitchatReachable(true);
      final aliceId = alice.bitchatPeerId!;
      await until(() => phone.direct.peer(aliceId) != null);
      expect(phone.direct.peer(aliceId)!.nickname, 'ali');
      expect(alice.bitchatNearbyPeers.map((p) => p.peerId), [
        phone.direct.peerIdHex,
      ]);

      await phone.write(aliceId, 'hello from an iPhone');
      await until(() => alice.bitchatChats.direct.isNotEmpty);
      final chat = alice.bitchatChats.direct[phone.direct.peerIdHex]!;
      expect(chat.single.text, 'hello from an iPhone');
      expect(chat.single.nickname, 'iphone');
      // Delivered at once; read once Alice opens the chat.
      await until(() => phone.receipts.isNotEmpty);
      expect(phone.receipts.single.read, isFalse);
      await alice.markBitchatChatRead(phone.direct.peerIdHex);
      await until(() => phone.receipts.length == 2);
      expect(phone.receipts.last.read, isTrue);

      await alice.sendBitchatDirectMessage(phone.direct.peerIdHex, 'hi back');
      await until(() => phone.messages.isNotEmpty);
      expect(phone.messages.single.text, 'hi back');
      await until(
        () =>
            alice.bitchatChats.direct[phone.direct.peerIdHex]!.last.state ==
            BitchatMessageState.delivered,
      );
      await alice.sendBitchatMeshMessage('hello, mesh');
      await until(() => phone.publics.isNotEmpty);
      expect(phone.publics.single.text, 'hello, mesh');
      expect(alice.bitchatChats.mesh.last.outgoing, isTrue);

      // Going hidden again stops answering.
      await alice.setBitchatReachable(false);
      expect(alice.bitchatPeerId, isNull);
      await phone.write(aliceId, 'still there?');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        alice.bitchatChats.direct[phone.direct.peerIdHex]!.map((m) => m.text),
        isNot(contains('still there?')),
      );
    });

    test('a new bitchat identity does not answer for the old one', () async {
      final area = FakeBleNeighbourhood()..connect('alice', 'phone');
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
      );
      addTearDown(alice.dispose);
      await alice.enableBitchatCarrier();
      await until(
        () => alice.bitchatChannel?.state == BitchatCarrierState.running,
      );
      await alice.setBitchatReachable(true);
      final firstName = alice.bitchatNickname;
      final phone = await _FakeBitchatPhone.start(area, 'phone');
      addTearDown(phone.stop);
      final oldId = alice.bitchatPeerId!;
      await until(() => phone.direct.peer(oldId) != null);
      await phone.write(oldId, 'hello');
      await until(() => phone.receipts.isNotEmpty);
      expect(phone.receipts.single.read, isFalse);

      await alice.newBitchatIdentity();
      // The default name changes with the identity.
      expect(alice.bitchatNickname, isNot(firstName));
      // Reading the old chat now sends nothing that would tie the new
      // identity to the old one.
      await alice.markBitchatChatRead(phone.direct.peerIdHex);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(phone.receipts, hasLength(1));
      expect(alice.bitchatChats.unread, isEmpty);
    });

    test('a bitchat user writing too fast is cut off', () async {
      final area = FakeBleNeighbourhood()..connect('alice', 'phone');
      // One minute throughout: the limit is per minute.
      final fixed = DateTime.now().toUtc();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
        nowProvider: () => fixed,
      );
      addTearDown(alice.dispose);
      await alice.enableBitchatCarrier();
      await until(
        () => alice.bitchatChannel?.state == BitchatCarrierState.running,
      );
      final phone = await _FakeBitchatPhone.start(area, 'phone');
      addTearDown(phone.stop);
      await phone.say('message 0');
      for (var i = 1; i < 30; i++) {
        await phone.shout('message $i');
      }
      await until(() => alice.bitchatChats.mesh.length >= 20);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(alice.bitchatChats.mesh, hasLength(20));
    });

    test('phones nearby reach location channels through a gateway', () async {
      final area = FakeBleNeighbourhood()..connect('alice', 'phone');
      final nostr = FakeNostrRelays();
      const cell = 'u4pruy';
      final directory = BitchatGeoRelays.parse(bitchatBundledGeoRelays)!;
      final cellRelays = [
        for (final url in directory.closest(cell)) nostr.relay(url.toString()),
      ];
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
        nostrConnector: nostr.connect,
      );
      addTearDown(alice.dispose);
      await alice.enableBitchatCarrier();
      await until(
        () => alice.bitchatChannel?.state == BitchatCarrierState.running,
      );
      final phone = await _FakeBitchatPhone.start(area, 'phone');
      addTearDown(phone.stop);
      expect(() => alice.setBitchatGateway(true), throwsStateError);
      await alice.setBitchatReachable(true);
      await alice.setBitchatGateway(true);
      final aliceId = alice.bitchatPeerId!;
      // The phone learns that Alice is a gateway from her announce.
      await until(
        () =>
            phone.direct.peer(aliceId)?.capabilities ==
            bitchatGatewayCapability,
      );
      expect(
        phone.direct.peer(aliceId)?.capabilities,
        bitchatGatewayCapability,
      );

      // The iPhone has no internet: it hands its signed channel message to
      // Alice, who publishes it on the cell's relays.
      final authorKey = Uint8List.fromList(List.generate(32, (i) => i + 7));
      NostrEvent chat(String text) => NostrEvent.sign(
        secretKey: authorKey,
        kind: bitchatGeohashEventKind,
        tags: [
          ['g', cell],
        ],
        content: text,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      final up = chat('hello from a phone without internet');
      await phone.deposit(aliceId, cell, up);
      bool everywhere() =>
          cellRelays.every((r) => r.stored.any((e) => e.id == up.id));
      await until(everywhere);
      expect(everywhere(), isTrue);
      await until(() => alice.bitchatGatewayCells.isNotEmpty);
      expect(alice.bitchatGatewayCells, {cell});

      // Someone online writes in the cell, which reaches all its relays:
      // Alice passes it to the phone once.
      final down = chat('hello from the internet');
      for (final relay in cellRelays) {
        relay.inject(down);
      }
      await until(() => phone.carried.any((e) => e.id == down.id));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(phone.carried.where((e) => e.id == down.id), hasLength(1));
      // Its own deposit does not come back down.
      expect(phone.carried.map((e) => e.id), isNot(contains(up.id)));

      // Hiding closes every relay connection the gateway opened.
      await alice.setBitchatReachable(false);
      expect(alice.bitchatGateway, isFalse);
      expect(alice.bitchatGatewayCells, isEmpty);
      await until(() => nostr.openConnections == 0);
      expect(nostr.openConnections, 0);

      // So does Matrix-only mode, and back again the gateway returns.
      await alice.setBitchatReachable(true);
      expect(alice.bitchatGateway, isTrue);
      await alice.setAppMode(AppMode.matrixOnly);
      expect(alice.bitchatGatewayCells, isEmpty);
      await until(() => nostr.openConnections == 0);
      expect(nostr.openConnections, 0);
    });

    test('a bitchat identity is renewed after a week', () async {
      final area = FakeBleNeighbourhood();
      var offset = Duration.zero;
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        bitchatConnector: () async => area.node('alice'),
        nowProvider: () => DateTime.now().toUtc().add(offset),
      );
      addTearDown(alice.dispose);
      await alice.enableBitchatCarrier();
      await until(
        () => alice.bitchatChannel?.state == BitchatCarrierState.running,
      );
      await alice.setBitchatReachable(true);
      final first = alice.bitchatPeerId!;
      // Turning it off and on keeps the identity within the week.
      await alice.setBitchatReachable(false);
      await alice.setBitchatReachable(true);
      expect(alice.bitchatPeerId, first);
      offset = const Duration(days: 8);
      await alice.setBitchatReachable(false);
      await alice.setBitchatReachable(true);
      final second = alice.bitchatPeerId!;
      expect(second, isNot(first));
      await alice.newBitchatIdentity();
      expect(alice.bitchatPeerId, isNot(second));
    });

    test(
      'group members who are not contacts talk through a desktop mesh relay',
      () async {
        final area = FakeBleNeighbourhood()
          ..connect('bob', 'desktop')
          ..connect('desktop', 'carol');
        final desktopNative = FakeDesktopBleNative(links: area.node('desktop'));
        final desktop = await DesktopBitchatLinks.start(
          native: desktopNative,
          pollInterval: const Duration(milliseconds: 20),
        );
        desktop.pollNow();
        final meshRelay = BitchatNode(
          links: desktop,
          onPrivate: (_, _) => BitchatPrivate.notMine,
        );
        addTearDown(() async {
          await meshRelay.stop();
          await desktop.close();
        });
        final relay = _FakeRelayClient();
        final people = <MessengerController>[];
        for (final name in ['alice', 'bob', 'carol']) {
          final person = await _createController(
            relayClient: relay,
            displayName: name,
            bitchatConnector: () async => area.node(name),
          );
          addTearDown(person.dispose);
          people.add(person);
        }
        final [alice, bob, carol] = people;
        await bob.enableBitchatCarrier();
        await carol.enableBitchatCarrier();
        await _pairControllers(alice, bob);
        await _pairControllers(alice, carol);
        Future<void> settle() async {
          for (var round = 0; round < 4; round++) {
            for (final person in people) {
              await person.pollNow();
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }

        await settle();
        final group = await alice.createGroup(
          title: 'Three',
          members: alice.contacts,
        );
        await settle();
        final bobId = bob.identity!.deviceId;
        final carolId = carol.identity!.deviceId;
        expect(
          bob.groups.single
              .memberProfileFor(carolId)!
              .carrierAddresses[TransportKind.bitchat],
          carol.bitchatChannel!.localAddress,
        );
        // No relay between Bob and Carol, who only share the group.
        relay.shouldFailStore = (_, _, _, recipient, envelope) =>
            (envelope.senderDeviceId == carolId && recipient == bobId) ||
            (envelope.senderDeviceId == bobId && recipient == carolId);
        await carol.sendGroupMessage(groupId: group.groupId, body: 'nearby');
        await until(
          () => bob
              .messagesForGroup(group.groupId)
              .any((m) => m.body == 'nearby'),
        );
        expect(
          bob
              .messagesForGroup(group.groupId)
              .singleWhere((m) => m.body == 'nearby')
              .route,
          MessageRoute.bitchat,
        );
        expect(desktopNative.broadcasts, isNotEmpty);
      },
    );
  });

  testWidgets('links are cleaned in one-to-one and group message boxes', (
    tester,
  ) async {
    final relay = _FakeRelayClient();
    late MessengerController alice;
    late MessengerController bob;
    late GroupRecord group;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        // Previews come by themselves only outside battery saver.
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
      group = await alice.createGroup(
        title: 'Linkers',
        members: alice.contacts,
      );
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    LinkFilters.current = LinkFilters.fromJson(
      clearUrls: File(LinkFilters.clearUrlsAsset).readAsStringSync(),
      embedFixers: File(LinkFilters.embedFixersAsset).readAsStringSync(),
    );
    addTearDown(() => LinkFilters.current = null);
    final previews = _RecordingPreviewFetcher();
    alice.linkPreviewFetcherForTesting = previews;
    // Their kept file is opened with real I/O, outside the test's fake
    // time (as the app does it, on first use).
    await tester.runAsync(
      () => alice.loadLinkPreview(Uri.parse('https://warm.example/')),
    );
    // Wide: the chat list stays beside the open chat.
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final updates = _createUpdateService();
    final theme = app.ConestThemeController.memory();
    addTearDown(updates.dispose);
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LinkSettings(
          policy: () => alice.linkPolicy,
          onServiceFailed: (_) {},
          child: ListenableBuilder(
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
      ),
    );
    await tester.pump();
    final composer = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.maxLines != 1,
    );
    Future<void> send(String text) async {
      await tester.enterText(composer.first, text);
      await tester.pump();
      // Ctrl+Enter: the same send as the button, in either chat.
      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
    }

    await tester.tap(find.text('Bob').first);
    await tester.pump();
    await send('watch https://youtu.be/v?si=abc');
    expect(
      alice.messagesFor(bob.identity!.deviceId).map((m) => m.body),
      contains('watch https://youtu.be/v'),
    );
    // Its preview, under the message (the kept previews' file is real
    // I/O: real time, then the frames it schedules).
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await settle();
    expect(find.byKey(const ValueKey('link-preview-card')), findsOneWidget);
    expect(previews.asked.last, 'https://youtu.be/v');

    await tester.tap(find.text('Linkers').first);
    await tester.pump();
    await send('https://x.com/a/status/1?s=20');
    expect(
      alice.messagesForGroup(group.groupId).map((m) => m.body),
      contains('https://fixupx.com/a/status/1'),
    );
    await settle();
    expect(find.byKey(const ValueKey('link-preview-card')), findsOneWidget);
    expect(previews.asked, contains('https://fixupx.com/a/status/1'));
    // The group's history catch-up timer, started by opening it, and the
    // kept previews' write (5 s after the last).
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a preview written with the message goes with it, when this '
      'device sends previews', (tester) async {
    final relay = _FakeRelayClient();
    late MessengerController alice;
    late MessengerController bob;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
      await alice.setLinkPreviewMode('sender');
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    alice.linkPreviewFetcherForTesting = _RecordingPreviewFetcher();
    await tester.runAsync(
      () => alice.loadLinkPreview(Uri.parse('https://site.example/post')),
    );
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
    await tester.pump();
    final composer = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.maxLines != 1,
    );
    await tester.enterText(composer.first, 'see https://site.example/post');
    // The preview comes once the link has been still a moment.
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump();
    expect(find.byKey(const ValueKey('composer-link-preview')), findsOneWidget);
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump();
    final sent = alice
        .messagesFor(bob.identity!.deviceId)
        .singleWhere((m) => m.body.startsWith('see '));
    expect(sent.linkPreview?.title, 'Fetched');
    expect(sent.linkPreview?.url, Uri.parse('https://site.example/post'));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'link settings persist, and a failed service is skipped a day',
    () async {
      var now = DateTime.utc(2026, 10, 20, 12);
      final storage = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: storage,
        nowProvider: () => now,
      );
      expect(alice.linkPolicy.removeTracking, isTrue);
      expect(alice.linkPolicy.embedFriendly, isTrue);
      await alice.setCleansLinks(false);
      await alice.setEmbedFriendlyLinks(false);
      await alice.noteLinkFixerFailed('twitter:1');
      expect(alice.linkPolicy.failedServices, {'twitter:1'});
      await alice.flushPendingChanges();
      alice.dispose();

      final again = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: storage,
        nowProvider: () => now,
        createIdentity: false,
      );
      addTearDown(again.dispose);
      expect(again.linkPolicy.removeTracking, isFalse);
      expect(again.linkPolicy.embedFriendly, isFalse);
      expect(again.linkPolicy.failedServices, {'twitter:1'});
      now = now.add(const Duration(hours: 25));
      expect(again.linkPolicy.failedServices, isEmpty);
      // A failure noted "in the future" (the clock was set back) is ignored.
      await again.noteLinkFixerFailed('twitter:2');
      now = now.subtract(const Duration(days: 30));
      expect(again.linkPolicy.failedServices, isEmpty);
    },
  );

  test('a preview opening cannot outlive two profile reloads', () async {
    final store = _HeldPreviewStore();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: store,
    );
    addTearDown(alice.dispose);
    final fetcher = _RecordingPreviewFetcher();
    alice.linkPreviewFetcherForTesting = fetcher;
    final old = alice.loadLinkPreview(Uri.parse('https://old.example/'));
    await store.opened.future;
    await alice.initialize();
    final middle = alice.loadLinkPreview(Uri.parse('https://mid.example/'));
    await alice.initialize();
    final latest = alice.loadLinkPreview(Uri.parse('https://new.example/'));
    await Future<void>.delayed(Duration.zero);
    expect(store.reads, 1);
    expect(fetcher.asked, isEmpty);
    store.release.complete();
    expect(await old, isNull);
    expect(await middle, isNull);
    expect((await latest)?.title, 'Fetched');
    expect(store.reads, 2);
    expect(fetcher.asked, ['https://new.example/']);
  });

  test('link previews: off, saver, and fetched without tracking', () async {
    final fetcher = _RecordingPreviewFetcher();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    alice.linkPreviewFetcherForTesting = fetcher;
    LinkFilters.current = LinkFilters.fromJson(
      clearUrls: File(LinkFilters.clearUrlsAsset).readAsStringSync(),
      embedFixers: File(LinkFilters.embedFixersAsset).readAsStringSync(),
    );
    addTearDown(() => LinkFilters.current = null);

    expect(alice.linkPreviewsEnabled, isTrue);
    final preview = await alice.loadLinkPreview(
      Uri.parse('https://news.example/a?utm_source=x&id=3'),
    );
    expect(preview?.title, 'Fetched');
    // Fetched from the address without its tracking.
    expect(fetcher.asked, ['https://news.example/a?id=3']);
    expect(
      alice
          .cachedLinkPreview(
            Uri.parse('https://news.example/a?utm_source=x&id=3'),
          )
          ?.title,
      'Fetched',
    );

    await alice.setLinkPreviewsEnabled(false);
    expect(alice.linkPreviewsEnabled, isFalse);
    expect(alice.linkPreviewsAutomaticNow, isFalse);
    expect(
      await alice.loadLinkPreview(Uri.parse('https://other.example/')),
      isNull,
    );
    expect(fetcher.asked, hasLength(1));
  });

  test('a preview sent with a message reaches the contact and the group, '
      'checked', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final group = await alice.createGroup(title: 'P', members: alice.contacts);
    await _waitForIroh(() => bob.groups.isNotEmpty);
    await alice.setLinkPreviewMode('sender');
    final picture = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 300, height: 200)),
    );
    final preview = LinkPreview(
      // After redirects; it goes for the link as written.
      url: Uri.parse('https://site.example/final'),
      fetchedAt: DateTime.utc(2026, 10, 21),
      title: 'A post',
      image: picture,
    );
    await alice.sendMessage(
      contact: alice.contacts.single,
      body: 'see https://site.example/post',
      linkPreview: preview,
    );
    await alice.sendGroupMessage(
      groupId: group.groupId,
      body: 'and https://site.example/post',
      linkPreview: preview,
    );
    final aliceId = alice.identity!.deviceId;
    await _waitForIroh(
      () =>
          bob.messagesFor(aliceId).any((m) => m.linkPreview != null) &&
          bob.messagesForGroup(group.groupId).any((m) => m.linkPreview != null),
    );
    final direct = bob.messagesFor(aliceId).last.linkPreview!;
    expect(direct.url, Uri.parse('https://site.example/post'));
    expect(direct.title, 'A post');
    // Made again here: a small JPEG.
    expect(direct.image!.length, lessThanOrEqualTo(16 * 1024));
    expect(img.decodeJpg(direct.image!)!.width, lessThanOrEqualTo(160));
    final inGroup = bob.messagesForGroup(group.groupId).last.linkPreview!;
    expect(inGroup.title, 'A post');

    // Receivers-only (the default): nothing goes with the message.
    await alice.setLinkPreviewMode('receiver');
    await alice.sendMessage(
      contact: alice.contacts.single,
      body: 'again https://site.example/post',
      linkPreview: preview,
    );
    await _waitForIroh(
      () => bob.messagesFor(aliceId).any((m) => m.body.startsWith('again')),
    );
    expect(bob.messagesFor(aliceId).last.linkPreview, isNull);
  });

  test('a received preview for another link, or with a picture too big, '
      'is not kept as it came', () async {
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    LinkPreview preview(String url, {Uint8List? image}) => LinkPreview(
      url: Uri.parse(url),
      fetchedAt: DateTime.utc(2026, 10, 21),
      title: 'T',
      image: image,
    );
    const body = 'see https://site.example/post';
    expect(
      await alice.receivedPreviewForTesting(
        preview('https://elsewhere.example/'),
        body,
      ),
      isNull,
    );
    expect(
      await alice.receivedPreviewForTesting(
        preview('https://site.example/post'),
        'no link',
      ),
      isNull,
    );
    final big = await alice.receivedPreviewForTesting(
      preview(
        'https://site.example/post',
        // A real picture, but over the size one may come with.
        image: () {
          final noise = img.Image(width: 300, height: 300);
          var seed = 7;
          for (final pixel in noise) {
            seed = (seed * 1103515245 + 12345) & 0x7fffffff;
            pixel
              ..r = seed & 255
              ..g = (seed >> 8) & 255
              ..b = (seed >> 16) & 255;
          }
          final bytes = Uint8List.fromList(img.encodeJpg(noise, quality: 95));
          expect(
            bytes.length,
            greaterThan(MessengerController.attachedPreviewImageBytes),
          );
          return bytes;
        }(),
      ),
      body,
    );
    expect(big?.title, 'T');
    expect(big?.image, isNull);
    final notAPicture = await alice.receivedPreviewForTesting(
      preview('https://site.example/post', image: Uint8List.fromList([1, 2])),
      body,
    );
    expect(notAPicture?.image, isNull);
  });

  test('with previews off a sent one is not kept; an edit that changes the '
      'link drops it', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    await alice.setLinkPreviewMode('sender');
    final preview = LinkPreview(
      url: Uri.parse('https://site.example/post'),
      fetchedAt: DateTime.utc(2026, 10, 21),
      title: 'A post',
    );
    final aliceId = alice.identity!.deviceId;
    await bob.setLinkPreviewMode('off');
    await alice.sendMessage(
      contact: alice.contacts.single,
      body: 'one https://site.example/post',
      linkPreview: preview,
    );
    await _waitForIroh(
      () => bob.messagesFor(aliceId).any((m) => m.body.startsWith('one')),
    );
    expect(bob.messagesFor(aliceId).last.linkPreview, isNull);

    await bob.setLinkPreviewMode('receiver');
    await alice.sendMessage(
      contact: alice.contacts.single,
      body: 'two https://site.example/post',
      linkPreview: preview,
    );
    await _waitForIroh(
      () => bob
          .messagesFor(aliceId)
          .any((m) => m.body.startsWith('two') && m.linkPreview != null),
    );
    final sent = alice
        .messagesFor(bob.identity!.deviceId)
        .singleWhere((m) => m.body.startsWith('two'));
    await alice.editMessage(
      contact: alice.contacts.single,
      messageId: sent.id,
      body: 'two https://other.example/x',
    );
    await _waitForIroh(
      () =>
          bob.messagesFor(aliceId).any((m) => m.body.contains('other.example')),
    );
    expect(
      bob.messagesFor(aliceId).singleWhere((m) => m.id == sent.id).linkPreview,
      isNull,
    );
  });

  test('a relay that says "rate limit exceeded" is left alone for a while, '
      'not asked again at once', () async {
    var now = DateTime.utc(2026, 10, 21, 12);
    final relay = _FakeRelayClient();
    final network = _InProcessIrohNetwork();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      nowProvider: () => now,
      keepErrorHistory: true,
      transportRegistryFactory: network.registry,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      nowProvider: () => now,
      transportRegistryFactory: network.registry,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    // The relay alone (as the lab's relay-only run): the registry then has
    // no route of its own to offer.
    const relayOnly = GlobalConnectivityPreferences(
      lanEnabled: false,
      transportPolicies: {
        TransportKind.conestRelay: TransportPolicy.automatic,
        TransportKind.iroh: TransportPolicy.disabled,
      },
      autoDownloadPreset: AutoDownloadPreset.custom,
    );
    await alice.updateGlobalConnectivity(relayOnly);
    final bobContact = alice.contacts.single;
    // A message the relay took that Bob never confirmed (he is not
    // reading): the relay goes last from then on, after the registry.
    await alice.sendMessage(contact: bobContact, body: 'zero');
    now = now.add(const Duration(minutes: 1));
    relay.storeErrorFor = (_) => StateError('rate limit exceeded');
    await alice
        .sendMessage(contact: bobContact, body: 'one')
        .catchError((_) {});
    final afterFirst = relay.storeAttempts.length;
    expect(afterFirst, greaterThan(0));
    // Within the wait: nothing reaches the relay (no more violations).
    await alice
        .sendMessage(contact: bobContact, body: 'two')
        .catchError((_) {});
    expect(relay.storeAttempts.length, afterFirst);
    // What failed says why (not only that no route was left).
    final failures = alice.recentDebugLog
        .where((line) => line.contains('direct_message to Bob'))
        .join('\n');
    expect(failures, contains('rate limit'));
    expect(failures, isNot(contains('No eligible transport')));
    // After it, the relay is asked again.
    now = now.add(const Duration(seconds: 31));
    relay.storeErrorFor = null;
    await alice
        .sendMessage(contact: bobContact, body: 'three')
        .catchError((_) {});
    expect(relay.storeAttempts.length, greaterThan(afterFirst));
  });

  test('waiting out a relay\'s rate limit pauses fetches too, for just as '
      'long: sends refused meanwhile do not count as failures', () async {
    var now = DateTime.utc(2026, 10, 21, 12);
    final relay = _FakeRelayClient();
    final network = _InProcessIrohNetwork();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      nowProvider: () => now,
      transportRegistryFactory: network.registry,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      nowProvider: () => now,
      transportRegistryFactory: network.registry,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    await alice.updateGlobalConnectivity(
      const GlobalConnectivityPreferences(
        lanEnabled: false,
        transportPolicies: {
          TransportKind.conestRelay: TransportPolicy.automatic,
          TransportKind.iroh: TransportPolicy.disabled,
        },
        autoDownloadPreset: AutoDownloadPreset.custom,
      ),
    );
    final bobContact = alice.contacts.single;
    // A message Bob never confirmed: the relay is tried in the last pass,
    // which does not wait for backoffs.
    await alice.sendMessage(contact: bobContact, body: 'zero');
    now = now.add(const Duration(minutes: 1));
    relay.storeErrorFor = (_) => StateError('rate limit exceeded');
    await alice
        .sendMessage(contact: bobContact, body: 'one')
        .catchError((_) {});
    relay.storeErrorFor = null;
    // Sends during the pause are refused here, before the relay.
    for (final body in ['two', 'three', 'four']) {
      await alice
          .sendMessage(contact: bobContact, body: body)
          .catchError((_) {});
    }
    final fetches = relay.fetchAttempts.length;
    await alice.pollNow();
    expect(relay.fetchAttempts.length, fetches, reason: 'fetched in the pause');
    bool relayPreferred() => alice
        .preferredRoutesForTesting(alice.contacts.single)
        .any((route) => route.host == 'relay.example');
    // The relay's routes wait exactly as long as the pause (a failed route
    // would be tried again after 15 s).
    now = now.add(const Duration(seconds: 20));
    expect(relayPreferred(), isFalse);
    // Right after the pause (not minutes later), it is asked again: the
    // sends refused in it did not make the relay a failing route.
    now = now.add(const Duration(seconds: 11));
    expect(
      alice
          .preferredRoutesForTesting(alice.contacts.single)
          .where((route) => route.host == 'relay.example'),
      isNotEmpty,
    );
    await alice.pollNow();
    expect(relay.fetchAttempts.length, greaterThan(fetches));
  });

  test('an older successful fetch preserves a newer relay refusal', () async {
    final now = DateTime.utc(2026, 10, 22, 12);
    final inner = _BlockingFetchRelayClient();
    final scoring = scoringRelayClientForTesting(inner, () => now);
    final entered = inner.blockNextFetch();
    addTearDown(inner.releaseBlockedFetch);
    final pending = scoring.client.fetchEnvelopes(
      host: 'tunnel.example',
      port: 7667,
      recipientDeviceId: 'dev-b',
      expectedIdentityPublicKeyBase64: 'relay-a',
    );
    await entered.timeout(const Duration(seconds: 3));
    inner.storeErrorFor = (_) => StateError('rate limit exceeded');
    await expectLater(
      scoring.client.storeEnvelope(
        host: 'tunnel.example',
        port: 7667,
        recipientDeviceId: 'dev-b',
        envelope: RelayEnvelope(
          kind: 'direct_message',
          messageId: 'msg-1',
          conversationId: 'conv',
          senderAccountId: 'acc-a',
          senderDeviceId: 'dev-a',
          recipientDeviceId: 'dev-b',
          createdAt: now,
          payloadBase64: 'aGVsbG8=',
        ),
        expectedIdentityPublicKeyBase64: 'relay-a',
      ),
      throwsStateError,
    );
    inner.releaseBlockedFetch();
    await pending;
    expect(
      scoring.pausedUntil('tunnel.example', 7667, 'relay-a'),
      now.add(const Duration(seconds: 30)),
    );
  });

  test('a rate-limit pause covers one relay\'s addresses, not other relays '
      'on the same host', () async {
    final now = DateTime.utc(2026, 10, 22, 12);
    final inner = _FakeRelayClient()
      ..storeErrorFor = (_) => StateError('rate limit exceeded');
    final scoring = scoringRelayClientForTesting(inner, () => now);
    await expectLater(
      scoring.client.storeEnvelope(
        host: 'tunnel.example',
        port: 7667,
        recipientDeviceId: 'dev-b',
        envelope: RelayEnvelope(
          kind: 'direct_message',
          messageId: 'msg-1',
          conversationId: 'conv',
          senderAccountId: 'acc-a',
          senderDeviceId: 'dev-a',
          recipientDeviceId: 'dev-b',
          createdAt: now,
          payloadBase64: 'aGVsbG8=',
        ),
        expectedIdentityPublicKeyBase64: 'relay-a',
      ),
      throwsStateError,
    );
    // The same relay at another address waits too.
    expect(scoring.pausedUntil('tunnel.example', 443, 'relay-a'), isNotNull);
    expect(scoring.pausedUntil('tunnel.example', 7667), isNotNull);
    // Another relay behind the same host does not.
    expect(scoring.pausedUntil('tunnel.example', 8000, 'relay-b'), isNull);
    expect(scoring.pausedUntil('tunnel.example', 9000), isNull);
  });

  test('polls a relay answers at once and empty back off, up to 10 s', () {
    expect(
      [
        for (var count = 1; count <= 7; count++)
          MessengerController.instantEmptyPollWait(count).inSeconds,
      ],
      [1, 2, 4, 8, 10, 10, 10],
    );
  });

  test('link previews do not come by themselves in battery saver', () async {
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      energyPolicy: EnergyPolicy.fixed(EnergyMode.saver),
    );
    addTearDown(alice.dispose);
    expect(alice.linkPreviewsEnabled, isTrue);
    expect(alice.linkPreviewsAutomaticNow, isFalse);
  });

  testWidgets(
    'the composer empties as soon as a message is sent, before delivery',
    (tester) async {
      final relay = _FakeRelayClient();
      late MessengerController alice;
      late MessengerController bob;
      await tester.runAsync(() async {
        alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
      });
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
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
      await tester.pump();
      // Delivery takes a while: every relay store waits two seconds.
      relay
        ..latencyMin = const Duration(seconds: 2)
        ..latencyMax = const Duration(seconds: 2);
      final composer = find.byWidgetPredicate(
        (widget) => widget is TextField && widget.maxLines != 1,
      );
      await tester.enterText(composer.first, 'first while slow');
      // The first input frame replaces the microphone with Send.
      await tester.pump();
      expect(find.byTooltip('Send').hitTestable(), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('Send'));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      // Still being delivered, yet the composer is free for the next one.
      expect(
        relay.storedEnvelopes.where(
          (envelope) => envelope.kind == 'direct_message',
        ),
        isEmpty,
      );
      expect(
        tester.widget<TextField>(composer.first).controller!.text,
        isEmpty,
      );
      expect(
        alice
            .messagesFor(bob.identity!.deviceId)
            .map((message) => message.body),
        contains('first while slow'),
      );
      await tester.runAsync(() async {
        await _waitForIroh(
          () => relay.storedEnvelopes.any(
            (envelope) => envelope.kind == 'direct_message',
          ),
        );
      });
      relay
        ..latencyMin = Duration.zero
        ..latencyMax = Duration.zero;
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  _transferPollControllerTests();
  test(
    'transfer polling speeds up only for blocks that come by relay',
    () async {
      final shared = _FakeRelayClient();
      final aliceRelay = _GatedRelayClient(shared);
      final bobRelay = _GatedRelayClient(shared);
      final alice = await _createController(
        relayClient: aliceRelay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: bobRelay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      // Only the internet relay works, so transfer traffic must be polled.
      aliceRelay.reachable = {'relay.example'};
      bobRelay.reachable = {'relay.example'};
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List(300 * 1024),
        fileName: 'relayed.bin',
      );
      // A transfer is in flight but nothing came by relay yet: the normal
      // active cadence, not the 250 ms one.
      expect(alice.hasActiveTransfer, isTrue);
      expect(alice.relayTransferPollBoosted, isFalse);
      expect(alice.currentScheduledPollInterval, const Duration(seconds: 5));
      await bob.pollNow();
      final id = bob
          .messagesFor(alice.identity!.deviceId)
          .singleWhere((m) => m.attachment != null)
          .attachment!
          .id;
      await bob.acceptIncomingAttachment(id);
      await bob.pollNow();
      // Bob's block requests reach Alice by polling the relay: now it is fast.
      await alice.pollNow();
      expect(alice.relayTransferPollBoosted, isTrue);
      expect(
        alice.currentScheduledPollInterval,
        const Duration(milliseconds: 250),
      );
    },
  );

  registerForwardBrokerCases();
  group('forwarding through a contact', () {
    test('a message reaches C through B when A cannot reach C', () async {
      final shared = _FakeRelayClient();
      final aliceRelay = _GatedRelayClient(shared);
      final bobRelay = _GatedRelayClient(shared);
      final carolRelay = _GatedRelayClient(shared);
      final alice = await _createController(
        relayClient: aliceRelay,
        displayName: 'Alice',
        internetRelayHost: 'relay-a.example',
        lanAddresses: const ['10.0.1.1'],
      );
      final bob = await _createController(
        relayClient: bobRelay,
        displayName: 'Bob',
        internetRelayHost: 'relay-b.example',
        lanAddresses: const ['10.0.1.2'],
      );
      final carol = await _createController(
        relayClient: carolRelay,
        displayName: 'Carol',
        internetRelayHost: 'relay-c.example',
        lanAddresses: const ['10.0.9.3'],
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      // Alice knows Bob and Carol; Bob and Carol do not know each other.
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      Future<void> settle([int rounds = 6]) async {
        for (var round = 0; round < rounds; round++) {
          for (final peer in [alice, bob, carol]) {
            await peer.retryUnacknowledgedMessagesNow();
            await peer.pollNow();
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      // Now Alice can only reach her own and Bob's relay; Bob reaches all.
      aliceRelay.reachable = {'relay-a.example', 'relay-b.example'};
      bobRelay.reachable = {
        'relay-a.example',
        'relay-b.example',
        'relay-c.example',
      };
      carolRelay.reachable = {'relay-c.example'};
      final aliceId = alice.identity!.deviceId;
      final carolContact = alice.contacts.singleWhere(
        (contact) => contact.deviceId == carol.identity!.deviceId,
      );

      // Without Bob's consent nothing is carried.
      await alice.sendMessage(contact: carolContact, body: 'via bob');
      await settle();
      expect(carol.messagesFor(aliceId), isEmpty);
      expect(
        shared.storedEnvelopes.where((e) => e.kind == 'forward_request'),
        isEmpty,
      );

      // Bob agrees to carry for Alice; Alice learns it and retries.
      final aliceAtBob = bob.contacts.single;
      await bob.updateContactRoutingPreferences(
        aliceAtBob.deviceId,
        aliceAtBob.routing.copyWith(carryForContact: true),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!carol.messagesFor(aliceId).any((m) => m.body == 'via bob') &&
          DateTime.now().isBefore(deadline)) {
        await settle(1);
      }
      expect(
        alice.contacts
            .singleWhere((c) => c.deviceId == bob.identity!.deviceId)
            .featureCapabilities,
        contains(ApplicationCapability.forwardForContactsV1),
      );
      expect(
        carol.messagesFor(aliceId).map((message) => message.body),
        contains('via bob'),
      );
      // Bob saw only a sealed envelope for Carol, and nothing is left over.
      expect(bob.pendingForwardsForTesting, isEmpty);
      expect(
        bob.messagesFor(aliceId).map((m) => m.body),
        isNot(contains('via bob')),
      );
    });

    test('B passes a message on to C over Iroh using A\'s hints', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        transportRegistryFactory: network.registry,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      final carol = await device('Carol');
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(carol.dispose);
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      final aliceAtBob = bob.contacts.single;
      await bob.updateContactRoutingPreferences(
        aliceAtBob.deviceId,
        aliceAtBob.routing.copyWith(carryForContact: true),
      );
      final bobId = bob.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.contacts
            .singleWhere((c) => c.deviceId == bobId)
            .featureCapabilities
            .contains(ApplicationCapability.forwardForContactsV1);
      });
      // No relay works, and Alice's Iroh cannot reach Carol.
      relay.shouldFailStore = (_, _, _, _, _) => true;
      network.blockedPairs.add((
        alice.identity!.irohEndpointId!,
        carol.identity!.irohEndpointId!,
      ));
      final carolContact = alice.contacts.singleWhere(
        (c) => c.deviceId == carol.identity!.deviceId,
      );
      await alice.sendMessage(contact: carolContact, body: 'iroh via bob');
      final aliceId = alice.identity!.deviceId;
      await _waitForIroh(
        () => carol.messagesFor(aliceId).any((m) => m.body == 'iroh via bob'),
        reason: 'the message did not reach Carol through Bob',
      );
      expect(
        carol
            .messagesFor(aliceId)
            .singleWhere((m) => m.body == 'iroh via bob')
            .route,
        MessageRoute.viaContact,
      );
      // Carol cannot reach Alice either; her reply goes back through Bob.
      network.blockedPairs.add((
        carol.identity!.irohEndpointId!,
        alice.identity!.irohEndpointId!,
      ));
      final aliceAtCarol = carol.contacts.singleWhere(
        (c) => c.deviceId == aliceId,
      );
      await carol.sendMessage(contact: aliceAtCarol, body: 'reply via bob');
      final carolId = carol.identity!.deviceId;
      await _waitForIroh(
        () => alice.messagesFor(carolId).any((m) => m.body == 'reply via bob'),
        reason: 'the reply did not come back through Bob',
      );
      // Alice's message shows that it went through a contact.
      expect(
        alice
            .messagesFor(carolId)
            .singleWhere((m) => m.body == 'iroh via bob')
            .route,
        MessageRoute.viaContact,
      );
    });

    test(
      'a forwarder refuses envelopes that are not the sender\'s own',
      () async {
        final shared = _FakeRelayClient();
        final alice = await _createController(
          relayClient: shared,
          displayName: 'Alice',
        );
        final bob = await _createController(
          relayClient: shared,
          displayName: 'Bob',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        final aliceAtBob = bob.contacts.single;
        final bobContact = alice.contacts.single;
        final crypto = CryptoService(identityProvider: () => alice.identity!);
        final me = alice.identity!;
        Future<void> request(
          Map<String, dynamic> inner, {
          String? id,
          Map<String, dynamic> hints = const {},
        }) async {
          final envelope = await crypto.encryptPayloadEnvelope(
            kind: 'forward_request',
            messageId: id ?? 'fwd-${DateTime.now().microsecondsSinceEpoch}',
            conversationId: crypto.conversationIdFor(bobContact.deviceId),
            senderAccountId: me.accountId,
            senderDeviceId: me.deviceId,
            recipientDeviceId: bobContact.deviceId,
            contact: bobContact,
            plaintext: jsonEncode({
              'v': 1,
              'to': 'dev-someone',
              'envelope': inner,
              'hints': hints,
            }),
          );
          await shared.storeEnvelope(
            host: 'relay.example',
            port: defaultRelayPort,
            recipientDeviceId: bobContact.deviceId,
            envelope: envelope,
          );
          await bob.pollNow();
        }

        RelayEnvelope inner({
          required String sender,
          String? account,
          String kind = 'direct_message',
        }) => RelayEnvelope(
          kind: kind,
          messageId: 'inner-${DateTime.now().microsecondsSinceEpoch}',
          conversationId: 'c',
          senderAccountId: account ?? me.accountId,
          senderDeviceId: sender,
          recipientDeviceId: 'dev-someone',
          createdAt: DateTime.now().toUtc(),
          nonceBase64: base64Encode(Uint8List(12)),
          ciphertextBase64: base64Encode(Uint8List(4)),
          macBase64: base64Encode(Uint8List(16)),
        );
        final own = inner(sender: me.deviceId).toJson();
        final hints = {
          'iroh': 'not-an-endpoint',
          'direct': ['192.168.1.9:4433', '203.0.113.7:4433'],
          'routes': [
            const PeerEndpoint(
              kind: PeerRouteKind.relay,
              host: '127.0.0.1',
              port: 7667,
            ).toJson(),
            const PeerEndpoint(
              kind: PeerRouteKind.relay,
              host: 'relay.example.org',
              port: 7667,
            ).toJson(),
            const PeerEndpoint(
              kind: PeerRouteKind.lan,
              host: 'relay2.example.org',
              port: 7667,
            ).toJson(),
          ],
        };
        // The hinted relay is down, so what Bob accepts stays queued.
        shared.shouldFailStore = (host, _, _, _, _) =>
            host == 'relay.example.org';
        // Bob does not carry for Alice yet: refused, but not forgotten.
        await request(own, id: 'fwd-own', hints: hints);
        expect(bob.pendingForwardsForTesting, isEmpty);
        await bob.updateContactRoutingPreferences(
          aliceAtBob.deviceId,
          aliceAtBob.routing.copyWith(carryForContact: true),
        );
        // A different device, a different account on the same device, and
        // a kind that is never carried must each fail independently.
        await request(inner(sender: 'dev-mallory').toJson());
        await request(
          inner(sender: me.deviceId, account: 'acc-mallory').toJson(),
        );
        await request(
          inner(sender: me.deviceId, kind: 'group_message').toJson(),
        );
        expect(bob.pendingForwardsForTesting, isEmpty);
        // Alice's retry of her own message is now queued, with only public,
        // well-formed hints kept.
        await request(own, id: 'fwd-own', hints: hints);
        final queued = bob.pendingForwardsForTesting.single;
        expect(queued.hints['iroh'], isNull);
        expect(queued.hints['direct'], ['203.0.113.7:4433']);
        expect((queued.hints['routes'] as List).map((route) => route['host']), [
          'relay.example.org',
        ]);
        // Turning carrying off drops what was queued for Alice.
        await bob.updateContactRoutingPreferences(
          aliceAtBob.deviceId,
          bob.contacts.single.routing.copyWith(carryForContact: false),
        );
        expect(bob.pendingForwardsForTesting, isEmpty);
      },
    );
  });

  group('Tor carrier', () {
    test('link previews go through Tor when it is set up, and wait while it '
        'is not connected', () async {
      final tor = FakeTorNetwork()..blocked = true;
      final api = tor.device();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        torApi: api,
      );
      addTearDown(alice.dispose);
      final fetcher = _RoutePreviewFetcher();
      alice.linkPreviewFetcherForTesting = fetcher;
      await alice.enableTorCarrier();
      // Set up, not connected (blocked): nothing is fetched, not directly.
      expect(
        await alice.loadLinkPreview(Uri.parse('https://a.example/')),
        isNull,
      );
      expect(fetcher.routes, isEmpty);

      // Connected: through its local entrance, with credentials made here.
      tor.blocked = false;
      api.webProxyPort = 4321;
      await alice.setCarrierPaused(TransportKind.tor, true);
      await alice.setCarrierPaused(TransportKind.tor, false);
      for (
        var i = 0;
        i < 100 && alice.torChannel?.state != TorCarrierState.connected;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(alice.torChannel?.state, TorCarrierState.connected);
      await alice.loadLinkPreview(Uri.parse('https://b.example/'));
      expect(fetcher.routes.single?.port, 4321);
      final (user, password) = api.webProxyCredentials.single;
      expect(user.length, greaterThanOrEqualTo(16));
      expect(password, isNot(user));

      // Turned off here: directly.
      await alice.setLinkPreviewsThroughTor(false);
      await alice.loadLinkPreview(Uri.parse('https://c.example/'));
      expect(fetcher.routes.last, isNull);
    });

    test('a Tor that cannot start says why', () async {
      final tor = FakeTorNetwork()..blocked = true;
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        torApi: tor.device(),
        keepErrorHistory: true,
      );
      addTearDown(alice.dispose);
      await alice.enableTorCarrier();
      for (
        var i = 0;
        i < 50 && !alice.exportErrorHistory().contains('Tor did not start');
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // Not silence: the error history and the carrier's state say why.
      expect(alice.exportErrorHistory(), contains('Tor is blocked.'));
      // Tor's own words on where it got to.
      expect(alice.exportErrorHistory(), contains('connecting to a guard'));
      final status = alice.carrierStatuses.singleWhere(
        (status) => status.kind == TransportKind.tor,
      );
      expect(status.ready, isFalse);
      expect(status.lastError, contains('Tor is blocked.'));
    });

    testWidgets('a blocked Tor points to getting your own bridges', (
      tester,
    ) async {
      final tor = FakeTorNetwork()..blocked = true;
      late MessengerController alice;
      await tester.runAsync(() async {
        alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          torApi: tor.device(),
        );
        await alice.enableTorCarrier();
        for (
          var i = 0;
          i < 50 && alice.torChannel?.state != TorCarrierState.failed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      addTearDown(alice.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TorCarrierPanel(controller: alice),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('tor-blocked-hint')), findsOneWidget);
      // Opened by itself, with the Tor Project's ways to get bridges.
      expect(find.textContaining('@GetBridgesBot'), findsOneWidget);
      expect(find.textContaining('bridges@torproject.org'), findsOneWidget);
      expect(find.textContaining('bridges.torproject.org'), findsWidgets);
    });

    test('two devices talk through their onion services', () async {
      final tor = FakeTorNetwork();
      final relay = _FakeRelayClient();
      final aliceTor = tor.device();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        torApi: aliceTor,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        torApi: tor.device(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await alice.enableTorCarrier(
        bridges: [
          'Bridge 192.0.2.1:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413',
          '',
        ],
      );
      await bob.enableTorCarrier();
      expect(aliceTor.lastBridges, [
        '192.0.2.1:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413',
      ]);
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (bob.contacts.single.carrierAddress(TransportKind.tor) == null &&
          DateTime.now().isBefore(deadline)) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final aliceOnion = alice.torChannel!.localAddress!;
      expect(isValidTorAddress(aliceOnion), isTrue);
      expect(bob.contacts.single.carrierAddress(TransportKind.tor), aliceOnion);
      // The address is saved, so it is known before Tor connects next time.
      expect(alice.torCarrierConfig!.address, aliceOnion);

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by tor');
      final bobId = bob.identity!.deviceId;
      while (!alice.messagesFor(bobId).any((m) => m.body == 'by tor') &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by tor');
      expect(received.route, MessageRoute.torOnion);

      relay.shouldFailStore = null;
      await alice.disableTorCarrier();
      expect(alice.torCarrierConfig, isNull);
      for (var round = 0; round < 6; round++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(bob.contacts.single.carrierAddress(TransportKind.tor), isNull);
    });

    test('bridges that need a pluggable transport are refused', () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        torApi: FakeTorNetwork().device(),
      );
      addTearDown(controller.dispose);
      await expectLater(
        controller.enableTorCarrier(
          bridges: [
            'obfs4 192.0.2.2:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413 '
                'cert=abc iat-mode=0',
          ],
        ),
        throwsArgumentError,
      );
      await expectLater(
        controller.enableTorCarrier(bridges: ['not a bridge\u0007 x']),
        throwsArgumentError,
      );
      expect(controller.torCarrierConfig, isNull);
    });
  });
}
