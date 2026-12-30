part of 'messenger_controller_test.dart';

/// Contacts found on a cable (M54a): a beacon is only a candidate until the
/// contact answers a probe, the cable address is used for delivery, Iroh
/// hints and LAN-direct files, and it never reaches the vault, an invite or
/// a message to a contact.
void _cableLinkControllerTests() {
  for (final direct in [true, false]) {
    test(
      'a future LAN ${direct ? 'endpoint' : 'probe'} cannot authorize an oversized file',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        var now = DateTime.now().toUtc();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(alice.dispose);
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          lanAddresses: direct ? [] : ['192.168.1.25'],
          transportRegistryFactory: network.registry,
        );
        addTearDown(bob.dispose);
        for (final controller in [alice, bob]) {
          await controller.updateGlobalConnectivity(_lanAndIroh);
          controller.irohTransferLimitBytesForTesting = 1024 * 1024;
        }
        await _pairControllers(alice, bob);
        final peer = alice.contacts.single;
        if (direct) {
          alice.cachePeerLanDirectHintForTesting(peer.deviceId, {
            'senderLanDirectPort': 43210,
            'senderLanAddresses': ['192.168.1.25'],
          });
          alice.peerLanDirectEndpointForTesting(peer.deviceId)!.cachedAt = now
              .add(const Duration(hours: 1));
        } else {
          await alice.checkContactRoutes(
            peer,
            persist: false,
            exchangeRouteUpdate: false,
          );
          expect(
            peer.lanRouteHints.any(
              (route) => alice.routeHealthFor(route)?.available == true,
            ),
            isTrue,
          );
          expect(alice.peerLanDirectEndpointForTesting(peer.deviceId), isNull);
          now = now.subtract(const Duration(seconds: 1));
        }
        await expectLater(
          alice.sendAttachmentSource(
            contact: peer,
            source: StagedAttachment(
              id: 'clock-correction',
              fileName: 'large.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: 1024 * 1024 + 1,
              filePath: '/does-not-exist',
            ),
          ),
          throwsA(isA<IrohTransferLimitException>()),
        );
        expect(
          alice.messagesFor(peer.deviceId).where((m) => m.attachment != null),
          isEmpty,
        );
      },
    );
  }

  group('cable links', () {
    late StrictBeaconNetwork cable;
    late StrictHost aliceHost;
    late StrictHost bobHost;
    late StrictInterfaceSource aliceInterfaces;
    late StrictInterfaceSource bobInterfaces;
    late _FakeRelayClient relay;
    late _InProcessIrohNetwork iroh;
    late MessengerController alice;
    late MessengerController bob;
    late String bobId;
    late String aliceId;
    var pingsBobSaw = 0;
    var aliceClockOffset = Duration.zero;

    /// Starts Alice (on the cable at 169.254.10.1) and Bob (169.254.20.2)
    /// and pairs them. Bob's side answers a cable ping as an old build does,
    /// with a route beacon to the ping's own address and port, unless
    /// [bobAnswers] is false; with [bobSeesPings] he is also told of the
    /// ping, as his own listener would be.
    Future<void> rig({
      Set<String> failingHosts = const {},
      bool bobAnswers = true,
      bool bobSeesPings = false,
      bool pair = true,
      bool aliceDirect = false,
      bool strictAddresses = false,
      List<String>? irohAddresses,
      LanDirectChannel? aliceChannel,
      LanDirectChannel? bobChannel,
      List<String> bobLanAddresses = const ['192.168.1.20'],
    }) async {
      pingsBobSaw = 0;
      aliceClockOffset = Duration.zero;
      cable = StrictBeaconNetwork();
      aliceHost = cable.addHost('169.254.10.1');
      bobHost = cable.addHost(
        '169.254.20.2',
        onListenerDatagram: (host, data, from, fromPort) {
          final message = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
          if (message['kind'] != 'pairing_ping') return;
          pingsBobSaw++;
          if (bobSeesPings) {
            bob.receivePairingBeaconForTesting(
              Datagram(data, InternetAddress(from), fromPort),
            );
          }
          if (!bobAnswers) return;
          host.bind(host.address)
            ..send(
              utf8.encode(
                jsonEncode({
                  'app': 'conest',
                  'kind': 'pairing_route',
                  'version': 2,
                  'deviceId': bobId,
                  'relayPort': bob.identity!.localRelayPort,
                }),
              ),
              from,
              fromPort,
            )
            ..close();
        },
      );
      aliceInterfaces = StrictInterfaceSource([
        RawInterface(name: 'enp3s0', index: 7, addresses: ['169.254.10.1']),
      ]);
      bobInterfaces = StrictInterfaceSource([
        RawInterface(name: 'enp4s0', index: 8, addresses: ['169.254.20.2']),
      ]);
      relay = _FakeRelayClient(failingHosts: failingHosts);
      iroh = _InProcessIrohNetwork()
        ..directAddresses =
            irohAddresses ?? ['192.168.1.20:41234', '[fd00::20]:42345'];
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => DateTime.now().add(aliceClockOffset),
        transportRegistryFactory: iroh.registry,
        lanDirectChannel:
            aliceChannel ??
            (aliceDirect
                ? _InProcessLanDirectChannel(host: '192.168.1.20')
                : null),
        cableLinkEnvironment: CableLinkEnvironment(
          interfaceSource: aliceInterfaces.call,
          pingSockets: (local) async => aliceHost.bind(local),
          pingListens: const Duration(milliseconds: 300),
        ),
      );
      bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: bobLanAddresses,
        lanDirectChannel: bobChannel,
        transportRegistryFactory: iroh.registry,
        cableLinkEnvironment: CableLinkEnvironment(
          interfaceSource: bobInterfaces.call,
          pingSockets: (local) async => bobHost.bind(local),
          pingListens: const Duration(milliseconds: 300),
        ),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      bobId = bob.identity!.deviceId;
      aliceId = alice.identity!.deviceId;
      if (pair) await _pairControllers(alice, bob);
      if (strictAddresses) {
        // From here on a store to a LAN address reaches only its owner.
        relay.reachableAddresses = {
          '169.254.20.2:${bob.identity!.localRelayPort}': bobId,
          '169.254.10.1:${alice.identity!.localRelayPort}': aliceId,
        };
      }
    }

    /// Everything the cable address could be found in: contacts, groups,
    /// the identity (invites are built from it).
    String savedState() => jsonEncode({
      'contacts': [for (final c in alice.contacts) c.toJson()],
      'groups': [for (final g in alice.groups) g.toJson()],
      'identity': alice.identity!.toJson(),
    });

    // Random hexadecimal IDs can contain the four digits fe80. Look
    // for an address separator, including encoded URLs, and cover fe80::/10.
    final linkLocalV6 = RegExp(r'fe[89ab][0-9a-f](?::|%3a)', caseSensitive: false);
    bool leaksLinkLocal(String text) =>
        text.contains('169.254') ||
        linkLocalV6.hasMatch(text) ||
        text.contains('%25') ||
        RegExp(r'"host":"[^"]*%').hasMatch(text);

    test('link-local leak check distinguishes addresses from opaque IDs', () {
      expect(leaksLinkLocal('{"deviceId":"dev-012fe802ab"}'), isFalse);
      for (final host in [
        '169.254.2.3', 'fe80::1', '[FE9A::1]', 'fea0%3A%3A1',
        'febf::1%25usb0', 'example%usb',
      ]) {
        expect(leaksLinkLocal(jsonEncode({'host': host})), isTrue);
      }
    });

    /// Enter through the authenticated reply boundary so the proof retains
    /// the current contact authorization alongside its interface binding.
    LinkEntry confirmBob() {
      final links = alice.cableLinks!;
      expect(links.observeBeacon(
        deviceId: bobId,
        ifIndex: 7,
        address: '169.254.20.2',
        relayPort: 7667,
      ), isTrue);
      final probe = links.pendingProbeIdsForTesting
          .singleWhere((id) => links.awaitingReply(id, bobId));
      expect(links.onProbeReply(probe, bobId), isTrue);
      return links.table.confirmedAddress(bobId, '169.254.20.2')!;
    }

    test('a raw table confirmation cannot authorize cable delivery', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      final entry = links.table.confirm(
        deviceId: bobId, ifIndex: 7, ifName: 'enp3s0',
        address: '169.254.20.2', relayPort: 7667,
      );
      links.onConfirmed?.call(entry);
      expect(links.candidateRoutes(bobId), isEmpty);
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    Future<void> foundBob() => _waitForIroh(
      () => alice.cableLinks!.table.all.any((e) => e.deviceId == bobId),
      reason: 'the ping was answered',
    );

    test('a contact on the cable is found by a ping; its beacon is only a '
        'candidate: no saved route, one probe to that address alone', () async {
      await rig();
      await alice.cableLinks!.pingNow();
      await foundBob();
      final bobPort = bob.identity!.localRelayPort;
      await _waitForIroh(
        () => relay.storeAttempts.contains('169.254.20.2:$bobPort'),
        reason: 'the probe went to the cable address',
      );
      final entry = alice.cableLinks!.table.unconfirmedFor(bobId).single;
      expect(entry.address, '169.254.20.2');
      expect(alice.cableLinks!.candidateRoutes(bobId), isEmpty);
      expect(leaksLinkLocal(savedState()), isFalse);
      // The only thing sent to that address is the probe.
      expect(
        relay.storeAttempts.where((a) => a.startsWith('169.254.')),
        hasLength(1),
      );
    });

    test('a device that is no contact changes nothing', () async {
      await rig();
      await alice.cableLinks!.pingNow();
      await foundBob();
      final before = alice.cableLinks!.table.all.length;
      alice.receivePairingBeaconForTesting(
        Datagram(
          utf8.encode(
            jsonEncode({
              'app': 'conest',
              'kind': 'pairing_route',
              'deviceId': 'dev-stranger',
              'relayPort': 7667,
            }),
          ),
          InternetAddress('169.254.99.9'),
          7668,
        ),
      );
      expect(alice.cableLinks!.table.all.length, before);
    });

    test('a link-local beacon is never saved as a contact route; a DHCP '
        'address keeps the route it always made', () async {
      await rig(bobAnswers: false);
      Datagram beacon(String from) => Datagram(
        utf8.encode(
          jsonEncode({
            'app': 'conest',
            'kind': 'pairing_route',
            'deviceId': bobId,
            'relayPort': 7667,
          }),
        ),
        InternetAddress(from),
        7668,
      );
      // The DHCP address first: once it is saved, the beacon path has run
      // and nothing else is still rewriting the contact.
      alice.receivePairingBeaconForTesting(beacon('192.168.77.5'));
      await _waitForIroh(
        () => alice
            .contactByDeviceId(bobId)!
            .routeHints
            .any((r) => r.host == '192.168.77.5'),
        reason: 'a DHCP address is saved as it always was',
      );
      alice.receivePairingBeaconForTesting(beacon('169.254.20.3'));
      // Saved at once or not at all (a later route update may rewrite the
      // contact's routes either way: look now, and later).
      expect(
        alice.contactByDeviceId(bobId)!.routeHints.map((r) => r.host),
        isNot(contains('169.254.20.3')),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        alice.contactByDeviceId(bobId)!.routeHints.map((r) => r.host),
        isNot(contains('169.254.20.3')),
      );
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    test('a confirmed cable route is tried first and delivers; nothing '
        'link-local is saved after it did', () async {
      await rig(bobAnswers: false);
      confirmBob();
      // Iroh cannot reach Bob here: the message has to go over LAN routes.
      iroh.blockedPairs.add((
        alice.identity!.irohEndpointId!,
        bob.identity!.irohEndpointId!,
      ));
      relay.storeAttempts.clear();
      await alice.sendMessage(
        contact: alice.contactByDeviceId(bobId)!,
        body: 'over the cable',
      );
      expect(relay.storeAttempts, isNotEmpty);
      expect(relay.storeAttempts.first, '169.254.20.2:7667');
      expect(
        relay.storedEnvelopes.any((e) => e.kind == 'direct_message'),
        isTrue,
      );
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    test('the Iroh dial carries the cable address first, with the port the '
        'contact told us, and the stored hints behind', () async {
      await rig(bobAnswers: false, failingHosts: {'169.254.20.2:7667'});
      confirmBob();
      alice.cableLinks!.notePorts(bobId, {'iroh4': 41234});
      iroh.hintsSent.clear();
      await alice.sendMessage(
        contact: alice.contactByDeviceId(bobId)!,
        body: 'over Iroh on the cable',
      );
      final aliceEndpoint = alice.identity!.irohEndpointId;
      await _waitForIroh(
        () => iroh.hintsSent.any(
          (sent) => sent.$1 == aliceEndpoint && sent.$3.isNotEmpty,
        ),
        reason: 'an Iroh send with hints',
      );
      final hints = iroh.hintsSent
          .where((sent) => sent.$1 == aliceEndpoint && sent.$3.isNotEmpty)
          .first
          .$3;
      expect(hints.first, '169.254.20.2:41234');
      // Bob's own address is behind it, as the invite gave it.
      expect(hints, contains('192.168.1.20:41234'));
      expect(hints.length, lessThanOrEqualTo(8));
      expect(iroh.refusedHints, isEmpty);
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    test(
      'with nothing found on a cable the Iroh hints are as they were',
      () async {
        await rig(bobAnswers: false);
        final peer = alice.transportPeerForTesting(
          alice.contactByDeviceId(bobId)!,
        );
        expect(peer.directAddresses, [
          '192.168.1.20:41234',
          '[fd00::20]:42345',
        ]);
      },
    );

    test('an invite and a route update carry nothing link-local while a '
        'cable is up', () async {
      await rig(bobAnswers: false);
      confirmBob();
      final invite = await alice.buildInvite();
      expect(leaksLinkLocal(jsonEncode(invite.toJson())), isFalse);
      await alice.checkContactRoutes(alice.contactByDeviceId(bobId)!);
      await bob.pollNow();
      expect(
        leaksLinkLocal(jsonEncode(bob.contactByDeviceId(aliceId)!.toJson())),
        isFalse,
      );
    });

    test('a route update tells the contact our ports, encrypted; both '
        'sides keep each other\'s', () async {
      await rig(bobAnswers: false, aliceDirect: true);
      await alice.checkContactRoutes(alice.contactByDeviceId(bobId)!);
      await bob.pollNow();
      final ports = bob.cableLinks!.hints.portsFor(aliceId);
      expect(ports, isNotNull);
      expect(ports!.iroh4, 41234);
      expect(ports.iroh6, 42345);
      expect(ports.direct, isNotNull);
      expect(ports.binary, 1);
    });

    test('a cable probe reply after unplug cannot resurrect a file endpoint', () async {
      await rig();
      await alice.cableLinks!.pingNow();
      await foundBob();
      final cable = alice.cableLinks!;
      final id = cable.pendingProbeIdsForTesting.single;
      cable.notePorts(bobId, {'direct': 7667, 'binary': 1});
      aliceInterfaces.interfaces = [];
      await cable.onLinksChanged();
      expect(cable.onProbeReply(id, bobId), isFalse);
      expect(cable.candidateRoutes(bobId), isEmpty);
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
    });

    test('an authenticated answer to the probe confirms the entry, makes it '
        'a route and seeds the LAN-direct endpoint; unplugging removes '
        'both', () async {
      await rig();
      await alice.cableLinks!.pingNow();
      await foundBob();
      alice.cableLinks!.notePorts(bobId, {'direct': 7667, 'binary': 1});
      final probeId = alice.cableLinks!.pendingProbeIdsForTesting.single;
      expect(alice.cableLinks!.onProbeReply(probeId, bobId), isTrue);
      expect(
        alice.cableLinks!.candidateRoutes(bobId).first.host,
        '169.254.20.2',
      );
      final endpoint = alice.peerLanDirectEndpointForTesting(bobId);
      expect(endpoint, isNotNull);
      expect(endpoint!.host, '169.254.20.2');
      expect(endpoint.port, 7667);
      expect(endpoint.binaryBlockVersion, 1);
      aliceInterfaces.interfaces = [];
      await alice.cableLinks!.onLinksChanged();
      expect(alice.cableLinks!.candidateRoutes(bobId), isEmpty);
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
    });

    /// Alice learns Bob's LAN-direct address from a route update, then a
    /// probe answer confirms the cable address.
    void confirmCableAfter(String lanDirectHost) {
      if (lanDirectHost.isNotEmpty) {
        alice.cachePeerLanDirectHintForTesting(bobId, {
          'senderLanDirectPort': 7000,
          'senderLanAddresses': [lanDirectHost],
        });
      }
      alice.cableLinks!.notePorts(bobId, {'direct': 7667, 'binary': 1});
      confirmBob();
    }

    test('a reused cable index retires the file endpoint until proved again', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      await links.onLinksChanged();
      confirmCableAfter('');
      expect(alice.peerLanDirectEndpointForTesting(bobId)!.host, bobHost.address);
      aliceInterfaces.interfaces = [
        RawInterface(name: 'usb0', index: 7, addresses: [aliceHost.address]),
      ];
      await links.onLinksChanged();
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
      expect(links.candidateRoutes(bobId), isEmpty);
      expect(links.observeBeacon(deviceId: bobId, address: bobHost.address,
          relayPort: 7667, ifIndex: 7), isTrue);
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
      expect(links.onProbeReply(links.pendingProbeIdsForTesting.single, bobId), isTrue);
      expect(alice.peerLanDirectEndpointForTesting(bobId)!.host, bobHost.address);
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    Future<void> testCableReplug({
      bool pause = false,
      bool holdRetry = false,
      bool holdProbe = false,
      bool burst = false,
      bool mixed = false,
      bool lateProof = false,
      bool requestFailover = false,
    }) async {
      const oldHost = '169.254.20.2';
      const newHost = '169.254.30.2';
      const wifi = '192.168.1.30';
      const replacementLocal = '169.254.30.1';
      const senderWifi = '192.168.1.20';
      const senderCable = '169.254.10.1';
      final sender = _RecordingCableBlockChannel(
        host: requestFailover ? senderCable : senderWifi,
      );
      final receiver = _RecordingCableBlockChannel(
        host: requestFailover ? wifi : oldHost,
      );
      addTearDown(sender.stop);
      addTearDown(receiver.stop);
      await rig(
        bobAnswers: false,
        aliceChannel: sender,
        bobChannel: receiver,
        bobLanAddresses: mixed || requestFailover
            ? const [wifi]
            : const ['192.168.99.20'],
      );
      for (final side in [alice, bob]) {
        final connectivity = side.identity!.connectivity;
        await side.updateGlobalConnectivity(
          connectivity.copyWith(
            transportPolicies: {
              ...connectivity.transportPolicies,
              TransportKind.iroh: TransportPolicy.disabled,
            },
          ),
        );
      }
      final links = alice.cableLinks!;
      await links.onLinksChanged();
      final port = (await receiver.start())!;
      final relayPort = bob.identity!.localRelayPort;
      void confirmAddress(String address) {
        expect(
          links.observeBeacon(
            deviceId: bobId,
            address: address,
            relayPort: relayPort,
            ifIndex: 7,
          ),
          isTrue,
        );
        links.notePorts(bobId, {'direct': port, 'binary': 1});
        expect(
          links.onProbeReply(
            links.pendingProbeIdsForTesting.single,
            bobId,
            replyPorts: mixed && !lateProof
                ? links.hints.portsFor(bobId)
                : null,
          ),
          isTrue,
        );
      }

      confirmAddress(oldHost);
      expect(alice.peerLanDirectEndpointForTesting(bobId)?.host, oldHost);
      final root = _tempDirRemovedAfterTest('conest-cable-replug-');
      final contents = burst
          ? Uint8List((4 << 20) + 1)
          : Uint8List.fromList(List.generate(2048, (index) => index % 251));
      // Suppress legacy block fallback. Control envelopes can still travel.
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk';
      Future<String> offerFile(String name) async {
        final source = await File('${root.path}/$name').writeAsBytes(contents);
        await alice.sendAttachmentSource(
          contact: alice.contacts.single,
          forceLanOnly: true,
          source: StagedAttachment(
            id: 'cable-source-$name',
            fileName: name,
            mimeType: 'application/octet-stream',
            sizeBytes: contents.length,
            filePath: source.path,
          ),
        );
        String? incomingId;
        for (var attempt = 0; attempt < 50 && incomingId == null; attempt++) {
          await bob.pollNow();
          incomingId = bob
              .messagesFor(aliceId)
              .where((message) => message.attachment?.fileName == name)
              .firstOrNull
              ?.attachment
              ?.id;
          if (incomingId == null) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }
        expect(incomingId, isNotNull, reason: 'The file offer reached Bob');
        final attachmentId = incomingId!;
        if (bob.attachmentAwaitingAcceptance(attachmentId)) {
          await bob.acceptIncomingAttachment(attachmentId);
        }
        unawaited(alice.pollNow());
        return attachmentId;
      }

      if (requestFailover) {
        final receiving = bob.cableLinks!;
        await receiving.onLinksChanged();
        final senderPort = (await sender.start())!;
        expect(
          receiving.observeBeacon(
            deviceId: aliceId,
            address: senderCable,
            relayPort: alice.identity!.localRelayPort,
            ifIndex: 8,
          ),
          isTrue,
        );
        receiving.notePorts(aliceId, {'direct': senderPort, 'binary': 1});
        expect(
          receiving.onProbeReply(
            receiving.pendingProbeIdsForTesting.single,
            aliceId,
            replyPorts: receiving.hints.portsFor(aliceId)!,
          ),
          isTrue,
        );
        bob.cachePeerLanDirectHintForTesting(aliceId, {
          'senderLanDirectPort': senderPort,
          'senderLanAddresses': [senderWifi],
          'senderLanBinaryVersion': 1,
        });
        expect(bob.peerLanDirectEndpointForTesting(aliceId)?.host, senderWifi);
        final id = await offerFile('request.bin');
        await _waitForIroh(() => bob.attachmentAvailableLocally(id));
        expect(receiver.requestDestinations, [senderWifi, senderCable]);
        final path = await bob.attachmentCachePathFor(id);
        expect(await File(path!).readAsBytes(), contents);
        return;
      }

      if (mixed) {
        void hint() => alice.cachePeerLanDirectHintForTesting(bobId, {
          'senderLanDirectPort': port,
          'senderLanAddresses': [wifi],
          'senderLanBinaryVersion': 1,
        });
        hint();
        final primary = alice.peerLanDirectEndpointForTesting(bobId)!;
        expect(primary.host, wifi);
        final probe = Completer<bool>();
        if (lateProof) {
          primary.consecutiveFailures = 1;
          sender.heldProbe = probe.future;
          addTearDown(() {
            if (!probe.isCompleted) probe.complete(false);
          });
        }
        final original = await offerFile('failed.bin');
        if (lateProof) {
          // A peer-wide legacy port alone could not redirect a block.
          // A signed reply now binds the alternate during the TCP probe.
          await sender.probeStarted.future.timeout(const Duration(seconds: 5));
          aliceClockOffset = const Duration(seconds: 31);
          links.reprobeConfirmed();
          expect(
            links.onProbeReply(
              links.pendingProbeIdsForTesting.single,
              bobId,
              replyPorts: links.hints.portsFor(bobId)!,
            ),
            isTrue,
          );
          expect(alice.peerLanDirectEndpointForTesting(bobId), same(primary));
          probe.complete(false);
        }
        await _waitForIroh(
          () => alice.peerLanDirectEndpointForTesting(bobId)?.host == oldHost,
          reason: 'failed Wi-Fi did not yield to the live cable',
        );
        expect(
          sender.blockDestinations.take(2),
          [wifi, lateProof ? wifi : oldHost],
        );
        hint();
        expect(alice.peerLanDirectEndpointForTesting(bobId)?.host, oldHost);
        final recovered = lateProof
            ? await offerFile('recovered.bin')
            : original;
        await _waitForIroh(() => bob.attachmentAvailableLocally(recovered));
        expect(sender.blockDestinations.last, oldHost);
        final path = await bob.attachmentCachePathFor(recovered);
        expect(await File(path!).readAsBytes(), contents);
        aliceClockOffset += const Duration(seconds: 11);
        hint();
        expect(alice.peerLanDirectEndpointForTesting(bobId)?.host, wifi);
        return;
      }

      if (holdProbe) {
        final endpoint = alice.peerLanDirectEndpointForTesting(bobId)!;
        // Simulate prior established failure history. Deny both PUTs for
        // this block, then make the reachability probe return after recovery.
        endpoint.consecutiveFailures = burst ? 2 : 1;
        sender.blockPutOverride = () async => false;
        final probe = Completer<bool>();
        sender.heldProbe = probe.future;
        addTearDown(() {
          if (!probe.isCompleted) probe.complete(false);
        });
        await offerFile('failed.bin');
        await sender.probeStarted.future.timeout(
          Duration(seconds: burst ? 15 : 5),
        );
        if (burst) {
          await _waitForIroh(() => endpoint.consecutiveFailures >= 4);
          expect(sender.heldProbeCount, 1);
          // Both failures matter even when the TCP probe succeeds.
          probe.complete(true);
          await _waitForIroh(() => endpoint.demotedUntil != null);
          expect(sender.heldProbeCount, 1);
          return;
        }
        sender.blockPutOverride = null;
        final recovered = await offerFile('recovered.bin');
        await _waitForIroh(
          () =>
              bob.attachmentAvailableLocally(recovered) &&
              endpoint.consecutiveFailures == 0,
        );
        probe.complete(false);
        await Future<void>.delayed(Duration.zero);
        expect(alice.peerLanDirectEndpointForTesting(bobId), same(endpoint));
        expect(endpoint.demotedUntil, isNull);
        return;
      }

      final heldPut = Completer<void>();
      final release = Completer<void>();
      sender.beforeBlockPut = (_) async {
        if (holdRetry && sender.blockDestinations.length == 1) {
          sender.blockPutOverride = () async {
            sender.blockPutOverride = null;
            return false;
          };
          return;
        }
        if (sender.blockDestinations.length != (holdRetry ? 2 : 1)) return;
        heldPut.complete();
        await release.future;
      };
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        _InProcessLanDirectChannel._registry.remove('$newHost:$port');
      });
      final attachmentId = await offerFile('replug.bin');
      await heldPut.future.timeout(const Duration(seconds: 5));
      expect(sender.blockDestinations, [oldHost, if (holdRetry) oldHost]);

      aliceInterfaces.interfaces = [
        const RawInterface(
          name: 'usb0',
          index: 7,
          addresses: [replacementLocal],
        ),
      ];
      await links.onLinksChanged();
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
      confirmAddress(newHost);
      expect(alice.peerLanDirectEndpointForTesting(bobId)?.host, newHost);
      _InProcessLanDirectChannel._registry
        ..remove('$oldHost:$port')
        ..['$newHost:$port'] = receiver;
      release.complete();

      if (pause) {
        // The failure is returned before the next event turn, when Pause
        // takes effect during the existing retry delay.
        await Future<void>.delayed(Duration.zero);
        await alice.pauseAttachment(attachmentId);
        await sender.secondPut.future.timeout(
          const Duration(milliseconds: 400),
          onTimeout: () {},
        );
        expect(sender.blockDestinations, [oldHost]);
        expect(receiver.acceptedBlocks, 0);
        return;
      }
      if (holdRetry) {
        await _waitForIroh(
          () =>
              alice.transferSnapshotFor(attachmentId)?.phase ==
              TransferPhase.reconnecting,
        );
        final endpoint = alice.peerLanDirectEndpointForTesting(bobId)!;
        expect(endpoint.host, newHost);
        expect(endpoint.consecutiveFailures, 0);
        expect(receiver.acceptedBlocks, 0);
        return;
      }
      await sender.secondPut.future.timeout(const Duration(seconds: 5));
      expect(sender.blockDestinations, [oldHost, newHost]);
      await _waitForIroh(() => bob.attachmentAvailableLocally(attachmentId));
      final cache = await bob.attachmentCachePathFor(attachmentId);
      expect(await File(cache!).readAsBytes(), contents);
    }

    test(
      'failed Wi-Fi yields to the proven cable while both are listed',
      () async {
        await testCableReplug(mixed: true, lateProof: true);
      },
    );

    test(
      'a failed Wi-Fi request refills once through the proven cable',
      () async {
        await testCableReplug(requestFailover: true);
      },
    );

    test(
      'one failed Wi-Fi block retries on the proven binary cable',
      () async {
        await testCableReplug(mixed: true);
      },
    );

    test(
      'a held binary file block retries on the freshly proved cable address',
      () async {
        await testCableReplug();
      },
    );

    test('a paused binary cable transfer cannot retry after replug', () async {
      await testCableReplug(pause: true);
    });

    test(
      'a late binary cable failure cannot penalize the replacement endpoint',
      () async {
        await testCableReplug(holdRetry: true);
      },
    );

    test(
      'a failed cable probe cannot demote an endpoint after a successful PUT',
      () async {
        await testCableReplug(holdProbe: true);
      },
    );

    test('a failed USB file window shares one reachability probe', () async {
      await testCableReplug(holdProbe: true, burst: true);
    });

    test('a LAN-direct endpoint on one of our own subnets is not replaced by '
        'the cable one', () async {
      await rig(bobAnswers: false);
      // Alice is on 192.168.1.x: this one is on her network.
      confirmCableAfter('192.168.1.30');
      expect(
        alice.peerLanDirectEndpointForTesting(bobId)!.host,
        '192.168.1.30',
      );
    });

    test('an address from another private network does not keep the cable '
        'endpoint out: Alice cannot reach it', () async {
      await rig(bobAnswers: false);
      confirmCableAfter('10.9.9.9');
      final endpoint = alice.peerLanDirectEndpointForTesting(bobId)!;
      expect(endpoint.host, '169.254.20.2');
      expect(endpoint.port, 7667);
    });

    test('a route update with no address on our subnets does not take the '
        'cable endpoint back; one with an address on them does', () async {
      await rig(bobAnswers: false);
      confirmCableAfter('');
      expect(
        alice.peerLanDirectEndpointForTesting(bobId)!.host,
        '169.254.20.2',
      );
      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 7000,
        'senderLanAddresses': ['10.9.9.9'],
      });
      expect(
        alice.peerLanDirectEndpointForTesting(bobId)!.host,
        '169.254.20.2',
      );
      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 7000,
        'senderLanAddresses': ['10.9.9.9', '192.168.1.40'],
      });
      expect(
        alice.peerLanDirectEndpointForTesting(bobId)!.host,
        '192.168.1.40',
      );
    });

    test('a cable endpoint whose entry is gone is replaced by what the '
        'contact says', () async {
      await rig(bobAnswers: false);
      confirmCableAfter('');
      // The contact has another confirmed address; the one the endpoint
      // was seeded from is the one that goes.
      alice.cableLinks!.table.confirm(
        deviceId: bobId,
        ifIndex: 7,
        ifName: 'enp3s0',
        address: '169.254.20.7',
        relayPort: 7667,
      );
      alice.cableLinks!.table.evict(bobId, '169.254.20.2');
      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 7000,
        'senderLanAddresses': ['10.9.9.9'],
      });
      expect(alice.peerLanDirectEndpointForTesting(bobId)!.host, '10.9.9.9');
    });

    const usbA = RawInterface(
      name: 'usb0',
      index: 7,
      addresses: ['192.168.42.1'],
    );
    const usbB = RawInterface(
      name: 'usb1',
      index: 8,
      addresses: ['192.168.43.1'],
    );

    void proveUsb(RawInterface link, String host, int? port) {
      final links = alice.cableLinks!;
      expect(
        links.observeBeacon(
          deviceId: bobId,
          address: host,
          relayPort: bob.identity!.localRelayPort,
          ifIndex: link.index,
        ),
        isTrue,
      );
      links.notePorts(bobId, {
        'iroh4': 41234,
        'direct': ?port,
        if (port != null) 'binary': 1,
      });
      expect(
        links.onProbeReply(
          links.pendingProbeIdsForTesting.single,
          bobId,
          replyPorts: links.hints.portsFor(bobId)!,
        ),
        isTrue,
      );
    }

    for (final survivor in ['fresh', 'no file port', 'expired']) {
      test('unplug with a second USB proof ($survivor)', () async {
        await rig(bobAnswers: false);
        final links = alice.cableLinks!;
        aliceInterfaces.interfaces = const [usbA, usbB];
        await links.onLinksChanged();
        proveUsb(usbA, '192.168.42.2', 6767);
        proveUsb(
          usbB,
          '192.168.43.2',
          survivor == 'no file port' ? null : 6868,
        );
        final selected = alice.peerLanDirectEndpointForTesting(bobId)!;
        expect(selected.host, '192.168.42.2');
        expect(selected.port, 6767);
        expect(links.isFreshFileEndpoint(bobId, selected.host, 6767), isTrue);
        // A later peer-wide port must never be attached to a different
        // address without proof from that interface.
        links.notePorts(bobId, {'direct': 6969, 'binary': 1});
        if (survivor == 'expired') {
          aliceClockOffset = const Duration(minutes: 11);
        }
        aliceInterfaces.interfaces = const [usbB];
        await links.onLinksChanged();
        expect(links.isConfirmedAddress(bobId, selected.host), isFalse);
        final current = alice.peerLanDirectEndpointForTesting(bobId);
        if (survivor != 'fresh') {
          expect(current, isNull);
          return;
        }
        expect(current!.host, '192.168.43.2');
        expect(current.port, 6868);
        expect(current.binaryBlockVersion, 1);
        expect(links.isFreshFileEndpoint(bobId, current.host, 6868), isTrue);
        alice.cachePeerLanDirectHintForTesting(bobId, {
          'senderLanDirectPort': 7000,
          'senderLanAddresses': ['10.0.0.2'],
        });
        expect(alice.peerLanDirectEndpointForTesting(bobId), same(current));
      });
    }

    test('renewing a selected cable keeps the live endpoint', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      aliceInterfaces.interfaces = const [usbA];
      await links.onLinksChanged();
      proveUsb(usbA, '192.168.42.2', 6767);
      final before = alice.peerLanDirectEndpointForTesting(bobId)!;
      aliceClockOffset = const Duration(seconds: 31);
      links.reprobeConfirmed();
      expect(
        links.onProbeReply(
          links.pendingProbeIdsForTesting.single,
          bobId,
          replyPorts: links.hints.portsFor(bobId)!,
        ),
        isTrue,
      );
      expect(alice.peerLanDirectEndpointForTesting(bobId), same(before));
    });

    test('a LAN hint received before USB proof follows its expiry', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      aliceInterfaces.interfaces = const [usbA, usbB];
      await links.onLinksChanged();
      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 6767,
        'senderLanAddresses': ['192.168.42.2'],
        'senderLanBinaryVersion': 1,
      });
      final hint = alice.peerLanDirectEndpointForTesting(bobId)!;
      proveUsb(usbA, '192.168.42.2', 6767);
      expect(alice.peerLanDirectEndpointForTesting(bobId), same(hint));
      aliceClockOffset = const Duration(minutes: 11);
      // An ordinary hint is fresh for thirty minutes. On the cable this
      // address now requires another authenticated proof.
      proveUsb(usbB, '192.168.43.2', 6868);
      final current = alice.peerLanDirectEndpointForTesting(bobId)!;
      expect(current.host, '192.168.43.2');
      expect(current.port, 6868);
    });

    test('withdrawing a USB file port selects a survivor', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      aliceInterfaces.interfaces = const [usbA, usbB];
      await links.onLinksChanged();
      proveUsb(usbA, '192.168.42.2', 6767);
      aliceClockOffset = const Duration(seconds: 20);
      proveUsb(usbB, '192.168.43.2', 6868);
      expect(alice.peerLanDirectEndpointForTesting(bobId)?.port, 6767);
      aliceClockOffset = const Duration(seconds: 31);
      links.reprobeConfirmed();
      links.notePorts(bobId, {'iroh4': 41234});
      expect(
        links.onProbeReply(
          links.pendingProbeIdsForTesting.single,
          bobId,
          replyPorts: links.hints.portsFor(bobId)!,
        ),
        isTrue,
      );
      final selected = alice.peerLanDirectEndpointForTesting(bobId)!;
      expect(selected.host, '192.168.43.2');
      expect(selected.port, 6868);
      expect(links.isConfirmedAddress(bobId, '192.168.42.2'), isTrue);
      expect(links.isFreshFileEndpoint(bobId, '192.168.42.2', 6767), isFalse);
    });

    test('a fresh USB proof can move the selected file port', () async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      aliceInterfaces.interfaces = const [usbA];
      await links.onLinksChanged();
      proveUsb(usbA, '192.168.42.2', 6767);
      aliceClockOffset = const Duration(seconds: 31);
      links.reprobeConfirmed();
      links.notePorts(bobId, {'direct': 6868, 'binary': 1});
      expect(
        links.onProbeReply(
          links.pendingProbeIdsForTesting.single,
          bobId,
          replyPorts: links.hints.portsFor(bobId)!,
        ),
        isTrue,
      );
      final current = alice.peerLanDirectEndpointForTesting(bobId)!;
      expect(current.host, '192.168.42.2');
      expect(current.port, 6868);
      expect(links.isFreshFileEndpoint(bobId, current.host, 6767), isFalse);
      expect(links.isFreshFileEndpoint(bobId, current.host, 6868), isTrue);
    });

    Future<void> testPrivateUsbHint({String? proofChange}) async {
      await rig(bobAnswers: false);
      final links = alice.cableLinks!;
      aliceInterfaces.interfaces = const [
        RawInterface(name: 'usb0', index: 7, addresses: ['192.168.42.1']),
        RawInterface(name: 'wlan0', index: 9, addresses: ['192.168.1.20']),
      ];
      await links.onLinksChanged();
      expect(
        links.observeBeacon(
          deviceId: bobId,
          address: '192.168.42.2',
          relayPort: bob.identity!.localRelayPort,
          ifIndex: 7,
        ),
        isTrue,
      );
      links.notePorts(bobId, {'direct': 6767, 'binary': 1});
      expect(
        links.onProbeReply(links.pendingProbeIdsForTesting.single, bobId),
        isTrue,
      );
      final cableEndpoint = alice.peerLanDirectEndpointForTesting(bobId)!;
      expect(cableEndpoint.host, '192.168.42.2');
      expect(cableEndpoint.port, 6767);
      switch (proofChange) {
        case 'proof expiry':
          aliceClockOffset = const Duration(minutes: 11);
        case 'a backward clock step':
          aliceClockOffset = const Duration(minutes: -1);
        case 'demotion':
          cableEndpoint.demotedUntil = DateTime.now().toUtc().add(
            const Duration(minutes: 1),
          );
        case 'a port change':
          links.notePorts(bobId, {'direct': 6768, 'binary': 1});
      }

      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 7000,
        'senderLanAddresses': ['10.0.0.2'],
      });
      final selected = alice.peerLanDirectEndpointForTesting(bobId);
      if (proofChange != null) {
        expect(selected?.host, '10.0.0.2');
        return;
      }
      expect(selected, same(cableEndpoint));

      alice.cachePeerLanDirectHintForTesting(bobId, {
        'senderLanDirectPort': 7000,
        'senderLanAddresses': ['192.168.1.40'],
      });
      expect(
        alice.peerLanDirectEndpointForTesting(bobId)?.host,
        '192.168.1.40',
      );
    }

    test(
      'an off-subnet Wi-Fi hint leaves a verified private USB endpoint',
      () async {
        await testPrivateUsbHint();
      },
    );
    for (final change in [
      'proof expiry',
      'a backward clock step',
      'demotion',
      'a port change',
    ]) {
      test(
        'an off-subnet hint can replace the private USB endpoint after $change',
        () async {
          await testPrivateUsbHint(proofChange: change);
        },
      );
    }

    test('after a connectivity change, which forgets the LAN-direct '
        'endpoints, the cable one is seeded again', () async {
      await rig(bobAnswers: false);
      confirmCableAfter('');
      expect(alice.peerLanDirectEndpointForTesting(bobId), isNotNull);
      alice.onConnectivityChanged(interfaceLabel: 'wifi');
      final endpoint = alice.peerLanDirectEndpointForTesting(bobId);
      expect(endpoint, isNotNull);
      expect(endpoint!.host, '169.254.20.2');
      expect(endpoint.binaryBlockVersion, 1);
    });

    test('the probe is answered over the cable, and the answer confirms '
        'both sides', () async {
      await rig(bobSeesPings: true);
      // Both have listed their cable (the first listing follows the start).
      await _waitForIroh(
        () =>
            alice.cableLinks!.links.isNotEmpty &&
            bob.cableLinks!.links.isNotEmpty,
        reason: 'both cables listed',
      );
      // The pings of the start are over: look again, Bob is told of it.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      aliceClockOffset = const Duration(seconds: 30);
      await alice.cableLinks!.pingNow();
      await _waitForIroh(
        () => alice.cableLinks!.table.unconfirmedFor(bobId).isNotEmpty,
        reason: 'found',
      );
      // Alice's probe waits in the relay for Bob; his answer goes to the
      // address he heard Alice's ping from.
      for (var i = 0; i < 100; i++) {
        await bob.pollNow();
        await alice.pollNow();
        if (alice.cableLinks!.candidateRoutes(bobId).isNotEmpty &&
            bob.cableLinks!.candidateRoutes(aliceId).isNotEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(alice.cableLinks!.candidateRoutes(bobId), isNotEmpty);
      expect(bob.cableLinks!.candidateRoutes(aliceId), isNotEmpty);
      expect(leaksLinkLocal(savedState()), isFalse);
      // Each side sent its own probe and an answer to the other's probe to
      // the other's cable address: two stores each way, nothing more needed.
      final toBob = relay.storeAttempts
          .where((a) => a.startsWith('169.254.20.2:'))
          .length;
      final toAlice = relay.storeAttempts
          .where((a) => a.startsWith('169.254.10.1:'))
          .length;
      expect(toBob, greaterThanOrEqualTo(2));
      expect(toAlice, greaterThanOrEqualTo(2));
    });

    test(
      'a contact\'s invite with link-local hints does not bring them in',
      () async {
        await rig(bobAnswers: false);
        final invite = ContactInvite(
          version: 4,
          accountId: 'acc-carol',
          deviceId: 'dev-carol',
          displayName: 'Carol',
          bio: '',
          pairingNonce: 'carol-nonce',
          pairingEpochMs: 1760000000000,
          relayCapable: true,
          publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
          routeHints: const <PeerEndpoint>[
            PeerEndpoint(
              kind: PeerRouteKind.lan,
              host: '169.254.9.9',
              port: 7667,
            ),
            PeerEndpoint(kind: PeerRouteKind.lan, host: 'fe80::5', port: 7667),
            PeerEndpoint(
              kind: PeerRouteKind.lan,
              host: '192.168.1.99',
              port: 7667,
            ),
          ],
        );
        await alice.addContactFromInvite(
          alias: 'Carol',
          payload: invite.encodePayload(),
          codephrase: '',
        );
        final carol = alice.contactByDeviceId('dev-carol')!;
        expect(carol.routeHints.map((r) => r.host), ['192.168.1.99']);
      },
    );

    test('a group member reached over the cable is not given a link-local '
        'route in the group record', () async {
      await rig(bobAnswers: false);
      confirmBob();
      iroh.blockedPairs.add((
        alice.identity!.irohEndpointId!,
        bob.identity!.irohEndpointId!,
      ));
      final group = await alice.createGroup(
        title: 'Cable group',
        members: alice.contacts,
      );
      relay.storeAttempts.clear();
      await alice.sendGroupMessage(groupId: group.groupId, body: 'over it');
      await _waitForIroh(
        () => relay.storedEnvelopes.any((e) => e.kind == 'group_message'),
        reason: 'the group message was stored somewhere',
      );
      expect(relay.storeAttempts, contains('169.254.20.2:7667'));
      expect(leaksLinkLocal(savedState()), isFalse);
    });

    Datagram forgedBeaconFor(String from) => Datagram(
      utf8.encode(
        jsonEncode({
          'app': 'conest',
          'kind': 'pairing_route',
          'deviceId': bobId,
          'relayPort': 7667,
        }),
      ),
      InternetAddress(from),
      7668,
    );

    Future<void> bothCablesListed() => _waitForIroh(
      () =>
          alice.cableLinks!.links.isNotEmpty &&
          bob.cableLinks!.links.isNotEmpty,
      reason: 'both cables listed',
    );

    test(
      'group-only peers prove cable delivery without exchanging invites',
      () async {
        final aliceLan = _InProcessLanDirectChannel(host: '169.254.10.1');
        final bobLan = _InProcessLanDirectChannel(host: '169.254.20.2');
        addTearDown(aliceLan.stop);
        addTearDown(bobLan.stop);
        await rig(
          bobAnswers: false,
          pair: false,
          aliceChannel: aliceLan,
          bobChannel: bobLan,
        );
        await bothCablesListed();
        final owner = await _createController(
          relayClient: relay,
          displayName: 'Owner',
          transportRegistryFactory: iroh.registry,
        );
        addTearDown(owner.dispose);
        await _pairControllers(owner, alice);
        await _pairControllers(owner, bob);
        final group = await owner.createGroup(
          title: 'Cable group',
          members: owner.contacts,
        );
        await _waitForIroh(
          () {
            unawaited(owner.pollNow());
            unawaited(alice.pollNow());
            unawaited(bob.pollNow());
            return alice.groups.isNotEmpty &&
                bob.groups.isNotEmpty &&
                owner.pendingGroupMembershipDeliveries.isEmpty;
          },
          reason: 'signed membership did not arrive',
        );
        final a = alice.cableLinks!;
        final b = bob.cableLinks!;
        expect(alice.contacts.any((c) => c.deviceId == bobId), isFalse);
        expect(bob.contacts.any((c) => c.deviceId == aliceId), isFalse);
        relay.reachableAddresses = {
          '169.254.20.2:${bob.identity!.localRelayPort}': bobId,
          '169.254.10.1:${alice.identity!.localRelayPort}': aliceId,
        };
        final start = relay.storedEnvelopes.length;
        expect(
          a.observeBeacon(
            deviceId: bobId,
            address: bobHost.address,
            relayPort: bob.identity!.localRelayPort,
            ifIndex: 7,
          ),
          isTrue,
        );
        expect(
          b.observeBeacon(
            deviceId: aliceId,
            address: aliceHost.address,
            relayPort: alice.identity!.localRelayPort,
            ifIndex: 8,
          ),
          isTrue,
        );
        expect(a.candidateRoutes(bobId), isEmpty);
        for (var i = 0; i < 100; i++) {
          await bob.pollNow();
          await alice.pollNow();
          if (a.candidateRoutes(bobId).isNotEmpty &&
              b.candidateRoutes(aliceId).isNotEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(a.candidateRoutes(bobId).first.host, bobHost.address);
        expect(b.candidateRoutes(aliceId).first.host, aliceHost.address);
        final exchanged = relay.storedEnvelopes
            .skip(start)
            .where(
              (e) =>
                  {aliceId, bobId}.contains(e.senderDeviceId) &&
                  {aliceId, bobId}.contains(e.recipientDeviceId),
            );
        expect(exchanged.where((e) => e.kind == 'group_history'), isNotEmpty);
        expect(exchanged.where((e) => e.kind == 'route_update'), isEmpty);
        expect(alice.contacts.any((c) => c.deviceId == bobId), isFalse);
        expect(leaksLinkLocal(savedState()), isFalse);

        // Bob answers a second challenge through his relay, but only
        // his first address has a working binary attachment listener.
        const second = '169.254.20.3';
        bobInterfaces.interfaces.add(
          RawInterface(name: 'usb0', index: 9, addresses: [second]),
        );
        await b.onLinksChanged();
        expect(b.ownV4Addresses, contains(second));
        relay.reachableAddresses!['$second:${bob.identity!.localRelayPort}'] =
            bobId;
        expect(
          a.observeBeacon(
            deviceId: bobId,
            address: second,
            relayPort: bob.identity!.localRelayPort,
            ifIndex: 7,
          ),
          isTrue,
        );
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          unawaited(alice.pollNow());
          return a.groupFileEndpoint(bobId)?.host == second;
        }, reason: 'second binary cable proof');
        expect(b.groupFileEndpoint(aliceId)?.host, aliceHost.address);
        await owner.updateAutomaticDownloads(
          owner.defaultAutomaticDownloads.withLimit(
            DownloadCategory.file,
            0,
            group: true,
          ),
        );
        final aliceEndpoint = alice.identity!.irohEndpointId!;
        final bobEndpoint = bob.identity!.irohEndpointId!;
        iroh.blockedPairs.addAll([
          (aliceEndpoint, bobEndpoint),
          (bobEndpoint, aliceEndpoint),
        ]);
        final attempts = <String, int>{};
        aliceLan.beforeBlockPut = (block) async {
          attempts.update(block.attachmentId, (n) => n + 1, ifAbsent: () => 1);
        };
        final dir = _tempDirRemovedAfterTest('conest-group-cable-');
        final content = Uint8List(129 * 1024)..last = 123;
        final file = await File(
          '${dir.path}/cable.bin',
        ).writeAsBytes(content);
        bob.beginDebugFileTimingCapture();
        final eventId = await alice.publishGroupFile(
          groupId: group.groupId,
          path: file.path,
          fileName: 'cable.bin',
          mimeType: 'application/octet-stream',
        );
        await _waitForIroh(
          () {
            unawaited(bob.pollNow());
            unawaited(alice.pollNow());
            return bob.groupFileSession(eventId)?.download.state ==
                GroupFileDownloadState.complete;
          },
          reason: 'group file over the surviving cable',
          timeout: const Duration(seconds: 20),
        );
        expect(await File(bob.groupFilePathFor(eventId)!).readAsBytes(), content);
        final pieces = bob.groupFileSession(eventId)!.manifest.pieceHashes.length;
        expect(bob.debugGroupFileDataRoute(eventId, pieces), 'lanDirect');
        expect(attempts.values, contains(2));
        expect(attempts.values, everyElement(lessThanOrEqualTo(2)));
        expect(alice.contacts.any((c) => c.deviceId == bobId), isFalse);
        expect(leaksLinkLocal(savedState()), isFalse);
        await alice.leaveGroup(group.groupId);
        expect(a.groupFileEndpoint(bobId), isNull);
        expect(a.candidateRoutes(bobId), isEmpty);
        expect(a.freshHostsFor(bobId), isEmpty);
        expect(
          a.observeBeacon(
            deviceId: bobId,
            address: bobHost.address,
            relayPort: bob.identity!.localRelayPort,
            ifIndex: 7,
          ),
          isFalse,
        );
      },
    );

    test('a probe that reaches the contact is answered with proof and '
        'confirms the address it was sent to', () async {
      await rig(bobSeesPings: true, strictAddresses: true);
      await bothCablesListed();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      aliceClockOffset = const Duration(seconds: 30);
      await alice.cableLinks!.pingNow();
      for (var i = 0; i < 100; i++) {
        await bob.pollNow();
        await alice.pollNow();
        if (alice.cableLinks!.candidateRoutes(bobId).isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        alice.cableLinks!.candidateRoutes(bobId).first.host,
        '169.254.20.2',
      );
    });

    test('a forged address nobody answers at stays unconfirmed', () async {
      await rig(bobAnswers: false, strictAddresses: true);
      await bothCablesListed();
      alice.receivePairingBeaconForTesting(forgedBeaconFor('169.254.99.9'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        alice.cableLinks!.table.unconfirmedFor(bobId).map((e) => e.address),
        contains('169.254.99.9'),
      );
      for (var i = 0; i < 10; i++) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(alice.cableLinks!.candidateRoutes(bobId), isEmpty);
    });

    test('a probe that a forger passed on to the contact does not confirm '
        'the forger\'s address', () async {
      await rig(bobAnswers: false, strictAddresses: true);
      await bothCablesListed();
      // The forger owns 169.254.99.9: what is stored there stays there.
      relay.reachableAddresses!['169.254.99.9:7667'] = 'forger';
      alice.receivePairingBeaconForTesting(forgedBeaconFor('169.254.99.9'));
      await _waitForIroh(
        () => relay.storeAttempts.contains('169.254.99.9:7667'),
        reason: 'the probe went to the forged address',
      );
      final probe = relay.storedEnvelopes.lastWhere(
        (e) => e.kind == 'route_update' && e.recipientDeviceId == bobId,
      );
      // The forger hands the sealed probe to Bob, who answers it.
      relay.deliverDirectly(bobId, probe);
      for (var i = 0; i < 50; i++) {
        await bob.pollNow();
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(alice.cableLinks!.candidateRoutes(bobId), isEmpty);
      expect(
        alice.cableLinks!.table.unconfirmedFor(bobId).map((e) => e.address),
        contains('169.254.99.9'),
      );
      expect(alice.cableLinks!.table.confirmedFor(bobId), isEmpty);
    });

    test('the lines a route test sends the contact name no link-local '
        'route', () async {
      await rig(bobAnswers: false);
      confirmBob();
      final lines = alice.transportInventoryForTesting(
        alice.contactByDeviceId(bobId)!,
      );
      expect(lines.any((line) => line.startsWith('route ')), isTrue);
      expect(leaksLinkLocal(lines.join('\n')), isFalse);
    });

    test('the Iroh port we tell is that of a private address, not of a '
        'public one a NAT showed', () async {
      await rig(
        bobAnswers: false,
        irohAddresses: [
          '203.0.113.7:55555',
          '192.168.1.20:41234',
          '[fd00::20]:42345',
        ],
      );
      await alice.checkContactRoutes(alice.contactByDeviceId(bobId)!);
      await bob.pollNow();
      expect(bob.cableLinks!.hints.portsFor(aliceId)!.iroh4, 41234);
    });

    test(
      'what listens for link changes is stopped with the controller',
      () async {
        var stopped = 0;
        final plain = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Plain',
        );
        plain.attachLinkEvents(() async => stopped++);
        plain.dispose();
        expect(stopped, 1);
      },
    );

    for (final scope in ['peer', 'device']) {
      test('revoking $scope LAN access retires cable proof before regrant',
          () async {
        await rig(bobAnswers: false);
        final links = alice.cableLinks!;
        await links.onLinksChanged();
        confirmCableAfter('');
        final contact = alice.contactByDeviceId(bobId)!;
        final settings = alice.identity!.connectivity;
        expect(alice.peerLanDirectEndpointForTesting(bobId)?.host,
            bobHost.address);
        // The helper now completes a real challenge. A second challenge
        // observes the existing probe cooldown before revocation is tested.
        aliceClockOffset += const Duration(seconds: 31);
        links.reprobeConfirmed();
        final pending = links.pendingProbeIdsForTesting.single;
        if (scope == 'peer') {
          await alice.updateContactRoutingPreferences(
            bobId,
            contact.routing.copyWith(lanEnabled: false),
          );
        } else {
          await alice.updateGlobalConnectivity(
            settings.copyWith(lanEnabled: false),
          );
        }
        expect(links.candidateRoutes(bobId), isEmpty);
        expect(links.hints.portsFor(bobId), isNull);
        expect(links.probesInFlight, 0);
        expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
        expect(links.observeBeacon(
          deviceId: bobId,
          address: bobHost.address,
          relayPort: 7667,
          ifIndex: 7,
        ), isFalse);
        if (scope == 'peer') {
          await alice.updateContactRoutingPreferences(bobId, contact.routing);
        } else {
          await alice.updateGlobalConnectivity(settings);
        }
        expect(links.onProbeReply(pending, bobId), isFalse);
        expect(links.candidateRoutes(bobId), isEmpty);
        expect(alice.peerLanDirectEndpointForTesting(bobId), isNull);
      });
    }

    test('switching cable links off forgets what was found and stops the '
        'pings', () async {
      await rig();
      await alice.cableLinks!.pingNow();
      await foundBob();
      final pings = pingsBobSaw;
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(cableLinksEnabled: false),
      );
      expect(alice.cableLinks!.table.all, isEmpty);
      await alice.cableLinks!.onLinksChanged();
      await alice.cableLinks!.pingNow();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(pingsBobSaw, pings);
    });

    test('a new contact gets a ping on the cable that is already up', () async {
      await rig(bobAnswers: false);
      await alice.cableLinks!.onLinksChanged();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final carol = await _createController(
        relayClient: relay,
        displayName: 'Carol',
      );
      addTearDown(carol.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final before = pingsBobSaw;
      // The gap between two pings is over after a while; a contact added
      // after that is looked for at once.
      aliceClockOffset = const Duration(seconds: 30);
      await _pairControllers(alice, carol);
      await _waitForIroh(
        () => pingsBobSaw > before,
        reason: 'a ping after the new contact was accepted',
      );
    });

    test('a vault reset forgets the table and the ports', () async {
      await rig(bobAnswers: false);
      confirmBob();
      alice.cableLinks!.notePorts(bobId, {'iroh4': 1234});
      await alice.resetIdentity();
      expect(alice.cableLinks!.table.all, isEmpty);
      expect(alice.cableLinks!.hints.portsFor(bobId), isNull);
    });

    test('a controller that was not given cable links has none', () async {
      final plain = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Plain',
      );
      addTearDown(plain.dispose);
      expect(plain.cableLinks, isNull);
    });
  });
}

class _RecordingCableBlockChannel extends _InProcessLanDirectChannel {
  _RecordingCableBlockChannel({required super.host});

  final blockDestinations = <String>[];
  final requestDestinations = <String>[];
  final secondPut = Completer<void>();
  final probeStarted = Completer<void>();
  int heldProbeCount = 0;
  Future<bool>? heldProbe;

  @override
  Future<bool> putEnvelope({
    required String host,
    required int port,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (envelope.kind == 'attachment_chunk_request') {
      requestDestinations.add(host);
    }
    return super.putEnvelope(
      host: host,
      port: port,
      envelope: envelope,
      timeout: timeout,
    );
  }

  @override
  Future<bool> probeReachable({
    required String host,
    required int port,
    Duration timeout = const Duration(milliseconds: 500),
  }) {
    final pending = heldProbe;
    if (pending == null) {
      return super.probeReachable(host: host, port: port, timeout: timeout);
    }
    heldProbeCount++;
    if (!probeStarted.isCompleted) probeStarted.complete();
    return pending;
  }

  @override
  Future<bool> putAttachmentBlock({
    required String host,
    required int port,
    required LanAttachmentBlock block,
    Duration timeout = const Duration(seconds: 10),
  }) {
    blockDestinations.add(host);
    if (blockDestinations.length == 2) secondPut.complete();
    return super.putAttachmentBlock(
      host: host,
      port: port,
      block: block,
      timeout: timeout,
    );
  }
}
