part of 'messenger_controller_test.dart';

void registerMessengerControllerShard13() {
  _registerConversationCacheControllerTests();
  group('lab devices link into one account through files', () {
    Future<(Map, Map, MessengerController, MessengerController)> link({
      required bool sameCode,
    }) async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> device({required bool identity}) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: 'main',
          createIdentity: identity,
          transportRegistryFactory: network.registry,
          debugBuildId: 'test@abc',
        );
        addTearDown(controller.dispose);
        return controller;
      }

      // Both start from nothing, as on a fresh lab run.
      final main = await device(identity: false);
      final added = await device(identity: false);
      var polling = true;
      addTearDown(() => polling = false);
      unawaited(() async {
        while (polling) {
          await Future.wait([
            if (main.hasIdentity) main.pollNow(),
            if (added.hasIdentity) added.pollNow(),
          ]).catchError((_) => const <void>[]);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }());
      final root = Directory.systemTemp.createTempSync('conest_link_');
      addTearDown(() => root.deleteSync(recursive: true));
      final addedRun = runDebugRequest(
        added,
        const DebugRunRequest(
          what: 'none',
          name: 'added',
          linkNew: true,
          serve: Duration(seconds: 20),
          wait: Duration.zero,
        ),
        defaultReportPath: () async => '${root.path}/added.json',
      );
      Future<String> whenWritten(String path) async {
        final file = File(path);
        for (var i = 0; i < 400 && !file.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        return file.readAsStringSync();
      }

      final linkText = await whenWritten('${root.path}/added.json.link');
      final mainRun = runDebugRequest(
        main,
        DebugRunRequest(
          what: 'none',
          name: 'main',
          linkFrom: linkText,
          serve: const Duration(seconds: 20),
          wait: Duration.zero,
        ),
        defaultReportPath: () async => '${root.path}/main.json',
      );
      // The lab: each side gets the other's code (or a wrong one).
      final mainCode = await whenWritten('${root.path}/main.json.code');
      final addedCode = await whenWritten('${root.path}/added.json.code');
      File(
        '${root.path}/added.json.peer-code',
      ).writeAsStringSync(sameCode ? mainCode : '000000');
      File('${root.path}/main.json.peer-code').writeAsStringSync(addedCode);
      Map report(String path) =>
          jsonDecode(File(path).readAsStringSync()) as Map;
      return (report(await mainRun), report(await addedRun), main, added);
    }

    Map linkStep(Map report) =>
        (report['steps'] as List).firstWhere((step) => step['step'] == 'link')
            as Map;

    test('--debug-link-new and --debug-link-from parse', () {
      final parsed = DebugRunRequest.fromArgs(const [
        '--debug-run=none',
        '--debug-link-new',
        '--debug-link-from=cl1|a|b|c||d',
      ])!;
      expect(parsed.linkNew, isTrue);
      expect(parsed.linkFrom, 'cl1|a|b|c||d');
      expect(
        DebugRunRequest.fromArgs(const ['--debug-run=none'])!.linkFrom,
        isNull,
      );
    });

    test(
      'with the same code on both, they link',
      () async {
        final (mainReport, addedReport, main, added) = await link(
          sameCode: true,
        );
        expect(linkStep(mainReport)['ok'], isTrue, reason: '$mainReport');
        expect(linkStep(addedReport)['ok'], isTrue, reason: '$addedReport');
        expect(added.identity!.accountId, main.identity!.accountId);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'a different code is never confirmed',
      () async {
        final (_, addedReport, main, added) = await link(sameCode: false);
        expect(linkStep(addedReport)['ok'], isFalse);
        expect(
          '${linkStep(addedReport)['error']}',
          contains('different codes'),
        );
        expect(added.identity!.accountId, isNot(main.identity!.accountId));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });

  Future<(Map, Map)> labPair({
    required String laptopRun,
    Duration linger = const Duration(seconds: 60),
    List<int> burstFileSizes = const [64 * 1024],
    TransportKind? only = TransportKind.conestRelay,
    PlatformBridge Function()? bridge,
    Duration messageStoreDelay = Duration.zero,
    void Function(MessengerController laptop)? watchLaptop,
  }) async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final relayAddress = only == TransportKind.iroh
        ? null
        : 'relay.example:7667';
    if (messageStoreDelay > Duration.zero) {
      relay.storeDelayFor = (e) =>
          e.kind == 'direct_message' || e.kind == 'group_message'
          ? messageStoreDelay
          : Duration.zero;
    }
    Future<MessengerController> device() async {
      final controller = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        transportRegistryFactory: network.registry,
        debugBuildId: 'test@abc',
        platformBridge: bridge?.call(),
        groupCallMedia: bridge == null ? null : FakeCallMedia(),
        ratchetEngine: bridge == null ? null : FakeRatchetEngine(),
      );
      addTearDown(controller.dispose);
      if (laptopRun == 'burst') {
        controller.beginDebugFileTimingCapture();
        addTearDown(controller.endDebugFileTimingCapture);
      }
      return controller;
    }

    final phone = await device();
    final laptop = await device();
    watchLaptop?.call(laptop);
    var polling = true;
    var sentAudio = false;
    addTearDown(() => polling = false);
    unawaited(() async {
      while (polling) {
        await Future.wait([
          if (phone.hasIdentity) phone.pollNow(),
          if (laptop.hasIdentity) laptop.pollNow(),
        ]).catchError((_) => const <void>[]);
        if (laptopRun == 'calls' && !sentAudio) {
          final host = laptop.groupCallService?.active;
          final member = phone.groupCallService?.active;
          if (host != null &&
              member != null &&
              host.connected &&
              member.connected &&
              host.callId == member.callId &&
              host.cipher.epoch == member.cipher.epoch) {
            // Explicit Opus silence packet. Ping/pong cannot stand in for
            // this fixture's per-speaker media evidence.
            sentAudio = true;
            await laptop.groupCallService!.sendAudio(
              Uint8List.fromList([0xf8, 0xff, 0xfe]),
            );
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }());
    final root = Directory.systemTemp.createTempSync('conest_lab_t0_');
    addTearDown(() => root.deleteSync(recursive: true));
    final phoneRun = runDebugRequest(
      phone,
      DebugRunRequest(
        // As in the lab, the same run (calls: it answers and joins).
        what: laptopRun == 'calls' ? 'calls' : 'none',
        name: 'phone',
        approve: true,
        serve: const Duration(seconds: 30),
        expectContacts: 1,
        expectGroup: 'lab-all',
        wait: const Duration(seconds: 1),
        linger: linger,
        onlyTransport: only,
        relay: relayAddress,
      ),
      defaultReportPath: () async => '${root.path}/phone.json',
    );
    final inviteFile = File('${root.path}/phone.json.invite');
    for (var i = 0; i < 100 && !inviteFile.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final laptopPath = await runDebugRequest(
      laptop,
      DebugRunRequest(
        what: laptopRun,
        name: 'laptop',
        invites: [inviteFile.readAsStringSync()],
        serve: const Duration(seconds: 30),
        expectContacts: 1,
        group: 'lab-all',
        wait: const Duration(seconds: 1),
        onlyTransport: only,
        relay: relayAddress,
        burstFileSizes: burstFileSizes,
        callLength: const Duration(seconds: 3),
      ),
      defaultReportPath: () async => '${root.path}/laptop.json',
    );
    final phoneReport = jsonDecode(File(await phoneRun).readAsStringSync());
    final laptopReport = jsonDecode(File(laptopPath).readAsStringSync());
    if (laptopRun == 'burst' && messageStoreDelay == Duration.zero) {
      if (only == TransportKind.iroh) {
        expect(network.attachmentRanges, greaterThan(0));
        expect(network.groupFileHeaders, isNotEmpty);
      } else if (only == TransportKind.conestRelay) {
        expect(
          relay.storedEnvelopes.map((e) => e.kind),
          containsAll(['direct_message', 'group_message', 'attachment_chunk']),
        );
        expect(network.attachmentRanges, 0);
        expect(network.groupFileHeaders, isEmpty);
      }
    }
    return (phoneReport as Map, laptopReport as Map);
  }

  test(
    'a lab contacts run removes and adds back, and both sides time it',
    () async {
      final (phone, laptop) = await labPair(laptopRun: 'contacts');
      expect(laptop['onlyTransport'], 'conestRelay');
      expect((laptop['pairedAfterInviteMs'] as Map).values.single, isA<int>());
      final timings = {
        for (final timing in laptop['timings'] as List) timing['task']: timing,
      };
      expect(
        timings.keys,
        containsAll([
          'remove',
          'add-back',
          'message-after-add-back',
          'remove-member',
          'add-member',
        ]),
      );
      expect(timings['add-back']['ms'], isA<int>());
      expect(timings['message-after-add-back']['ms'], isA<int>());
      // The phone saw the laptop go and come back, and its membership too.
      final seen = [
        for (final event in phone['events'] as List) event['event'],
      ];
      expect(seen, containsAllInOrder(['contact', 'contact-gone', 'contact']));
      expect(seen, containsAllInOrder(['member', 'member-gone', 'member']));
      final steps = laptop['steps'] as List;
      expect(
        steps.where((step) => step['ok'] != true).map((step) => step['step']),
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Nostr-only contacts re-add stays approved while responder is serving',
    () async {
      final nostr = FakeNostrRelays()..relay(nostrRelayCandidates.first);
      final relay = _FakeRelayClient()
        ..shouldFailStore = (_, _, _, _, _) => true;
      Future<MessengerController> device(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          createIdentity: false,
          nostrConnector: nostr.connect,
          debugBuildId: 'test@abc',
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final phone = await device('phone');
      final laptop = await device('laptop');
      var polling = true;
      addTearDown(() => polling = false);
      unawaited(() async {
        while (polling) {
          await Future.wait([
            if (phone.hasIdentity) phone.pollNow(),
            if (laptop.hasIdentity) laptop.pollNow(),
          ]).catchError((_) => const <void>[]);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());

      final root = Directory.systemTemp.createTempSync(
        'conest_nostr_contacts_',
      );
      addTearDown(() => root.deleteSync(recursive: true));
      final phoneRun = runDebugRequest(
        phone,
        const DebugRunRequest(
          what: 'none',
          name: 'phone',
          approve: true,
          serve: Duration(seconds: 30),
          expectContacts: 1,
          expectGroup: 'lab-all',
          wait: Duration(seconds: 3),
          linger: Duration(seconds: 20),
          carriers: ['nostr'],
          onlyTransport: TransportKind.nostr,
          nostrRouteDiagnostics: true,
        ),
        defaultReportPath: () async => '${root.path}/phone.json',
      );
      final inviteFile = File('${root.path}/phone.json.invite');
      for (var i = 0; i < 400 && !inviteFile.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(inviteFile.existsSync(), isTrue, reason: 'Nostr invite is ready');

      final laptopPath = await runDebugRequest(
        laptop,
        DebugRunRequest(
          what: 'contacts',
          name: 'laptop',
          invites: [inviteFile.readAsStringSync()],
          serve: const Duration(seconds: 30),
          expectContacts: 1,
          group: 'lab-all',
          wait: const Duration(seconds: 1),
          carriers: const ['nostr'],
          onlyTransport: TransportKind.nostr,
          nostrRouteDiagnostics: true,
        ),
        defaultReportPath: () async => '${root.path}/laptop.json',
      );
      final phonePath = await phoneRun;
      final phoneReport = jsonDecode(File(phonePath).readAsStringSync()) as Map;
      final laptopReport =
          jsonDecode(File(laptopPath).readAsStringSync()) as Map;

      expect(phoneReport['onlyTransport'], 'nostr');
      expect(laptopReport['onlyTransport'], 'nostr');
      expect(
        (laptopReport['pairedAfterInviteMs'] as Map).values.single,
        isA<int>(),
      );
      final timings = {
        for (final timing in laptopReport['timings'] as List)
          timing['task']: timing,
      };
      expect(timings['add-back']['ms'], isA<int>());
      expect(timings['message-after-add-back']['ms'], isA<int>());
      final events = [
        for (final event in phoneReport['events'] as List) event['event'],
      ];
      expect(
        events,
        containsAllInOrder(['contact', 'contact-gone', 'contact']),
      );
      final chats = laptopReport['chats'] as List;
      final repaired = [
        for (final chat in chats)
          for (final message in (chat['messages'] as List))
            if ('${message['body']}'.startsWith('lab back from ')) message,
      ];
      expect(repaired, hasLength(1));
      expect(repaired.single['state'], anyOf('delivered', 'read'));
      expect(repaired.single['route'], 'nostrCarrier');
      for (final report in [phoneReport, laptopReport]) {
        final diagnostic = report['nostrRoutes'] as Map;
        expect(diagnostic['droppedEvents'], isNonNegative);
        expect(diagnostic['droppedMarkers'], 0);
        expect(diagnostic['relayOverflow'], 0);
        expect(diagnostic['peerOverflow'], 0);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  Future<void> nostrContactLinger({
    bool afterLinger = false,
    bool lateJoin = false,
    String kind = 'contacts',
  }) async {
    final nostr = FakeNostrRelays()..relay(nostrRelayCandidates.first);
    final relay = _FakeRelayClient()..shouldFailStore = (_, _, _, _, _) => true;
    Future<MessengerController> device(String name) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        createIdentity: false,
        nostrConnector: nostr.connect,
        debugBuildId: 'test@abc',
      );
      addTearDown(controller.dispose);
      return controller;
    }

    final phone = await device('phone');
    final laptop = await device('laptop');
    MessengerController? late;
    Future<String>? lateRun;
    final root = Directory.systemTemp.createTempSync('conest_nostr_cutoff_');
    addTearDown(() => root.deleteSync(recursive: true));
    var polling = true;
    addTearDown(() => polling = false);
    unawaited(() async {
      while (polling) {
        await Future.wait([
          if (phone.hasIdentity) phone.pollNow(),
          if (laptop.hasIdentity) laptop.pollNow(),
          if (late?.hasIdentity ?? false) late!.pollNow(),
        ]).catchError((_) => const <void>[]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }());
    Future<void> until(bool Function() ready) =>
        _waitForIroh(ready, timeout: const Duration(seconds: 10));
    var phoneFinished = false;
    final phoneRun =
        runDebugRequest(
          phone,
          DebugRunRequest(
            what: kind,
            name: 'phone',
            approve: true,
            serve: Duration(seconds: 10),
            expectContacts: 1,
            expectGroup: 'lab-all',
            wait: Duration(milliseconds: 100),
            linger: Duration(seconds: lateJoin ? 10 : 5),
            carriers: ['nostr'],
            onlyTransport: TransportKind.nostr,
          ),
          defaultReportPath: () async => '${root.path}/phone.json',
        ).then((path) {
          phoneFinished = true;
          return path;
        });
    final invite = File('${root.path}/phone.json.invite');
    await until(invite.existsSync);
    // Serve mode performs real cold setup but withholds the peer's done
    // handshake. The test controls when the normal re-invite is made.
    final laptopRun = runDebugRequest(
      laptop,
      DebugRunRequest(
        what: 'serve',
        name: 'laptop',
        invites: [invite.readAsStringSync()],
        serve: const Duration(seconds: 10),
        expectContacts: 1,
        group: 'lab-all',
        wait: Duration.zero,
        carriers: const ['nostr'],
        onlyTransport: TransportKind.nostr,
      ),
      defaultReportPath: () async => '${root.path}/laptop.json',
    );
    try {
      await until(
        () =>
            laptop.hasIdentity &&
            phone.hasIdentity &&
            laptop
                .messagesFor(phone.identity!.deviceId)
                .any(
                  (message) => !message.outbound && message.body == 'lab-done',
                ),
      );
      final phoneId = phone.identity!.deviceId;
      final laptopId = laptop.identity!.deviceId;
      if (lateJoin) {
        late = await device('late');
        lateRun = runDebugRequest(
          late,
          DebugRunRequest(
            what: 'serve',
            name: 'late',
            invites: [invite.readAsStringSync()],
            serve: const Duration(seconds: 10),
            expectContacts: 1,
            wait: Duration.zero,
            carriers: const ['nostr'],
            onlyTransport: TransportKind.nostr,
          ),
          defaultReportPath: () async => '${root.path}/late.json',
        );
        await until(() => late!.contacts.any((c) => c.canSendOutbound));
        await until(
          () => phone.contacts.any(
            (c) => c.deviceId == late!.identity!.deviceId && c.canSendOutbound,
          ),
        );
        // Let the completion loop observe the late participant, which has
        // not sent done. Its later removal retains the prior behavior.
        await Future<void>.delayed(const Duration(milliseconds: 650));
        await phone.removeContact(late.identity!.deviceId, notifyPeer: false);
      }
      // This matches the actual phased encoding, "lab-done <phase.id>";
      // it must not satisfy this non-phased contacts run's "lab-done".
      await laptop.sendMessage(
        contact: laptop.contacts.singleWhere((c) => c.deviceId == phoneId),
        body: 'lab-done old-phase',
      );
      await until(
        () => phone
            .messagesFor(laptopId)
            .any(
              (message) =>
                  !message.outbound && message.body == 'lab-done old-phase',
            ),
      );
      await laptop.removeContact(phoneId);
      await until(
        () => !phone.contacts.any(
          (contact) => contact.deviceId == laptopId && contact.canSendOutbound,
        ),
      );
      if (afterLinger) {
        final removedAt = DateTime.now();
        await phoneRun;
        final remaining = DateTime.now().difference(removedAt);
        expect(
          remaining,
          kind == 'contacts'
              ? greaterThanOrEqualTo(const Duration(seconds: 3))
              : lessThan(const Duration(seconds: 2)),
        );
      } else {
        // Longer than the final wait and one linger tick, still inside
        // the unchanged five-second linger. No peer done was sent.
        await Future.any([
          phoneRun,
          Future<void>.delayed(const Duration(seconds: 1)),
        ]);
        expect(
          phoneFinished,
          isFalse,
          reason: 'A removed peer has not sent done; approval must stay active',
        );
      }
      await laptop.addContactFromInvite(
        alias: 'lab-1',
        payload: invite.readAsStringSync(),
        codephrase: '',
      );
      if (afterLinger) {
        await until(() => phone.pendingContactRequests.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          laptop.contacts.any(
            (contact) => contact.deviceId == phoneId && contact.canSendOutbound,
          ),
          isFalse,
        );
        // Delivery is healthy: ordinary explicit approval completes it
        // after the debug run has stopped approving on its own.
        await phone.approvePendingContactRequest(
          phone.pendingContactRequests.single.id,
        );
      }
      await until(
        () => laptop.contacts.any(
          (contact) => contact.deviceId == phoneId && contact.canSendOutbound,
        ),
      );
      await laptop.sendMessage(
        contact: laptop.contacts.singleWhere((c) => c.deviceId == phoneId),
        body: 'lab-done',
      );
      final phonePath = lateJoin
          ? await phoneRun.timeout(const Duration(seconds: 2))
          : await phoneRun;
      final report = jsonDecode(File(phonePath).readAsStringSync()) as Map;
      expect(
        (report['events'] as List).map((e) => e['event']),
        containsAllInOrder(
          afterLinger
              ? ['contact', 'contact-gone']
              : ['contact', 'contact-gone', 'contact'],
        ),
      );
      expect(
        (report['steps'] as List)
            .where(
              (s) => '${s['step']}'.startsWith('approve ') && s['ok'] == true,
            )
            .length,
        afterLinger
            ? 1
            : lateJoin
            ? 3
            : 2,
      );
    } finally {
      File('${root.path}/laptop.json.cmd').writeAsStringSync('finish stop\n');
      if (lateRun != null) {
        File('${root.path}/late.json.cmd').writeAsStringSync('finish stop\n');
        await lateRun;
      }
      await laptopRun;
      await phoneRun;
    }
  }

  test(
    'Nostr responder keeps approval alive across a temporary empty contact list',
    () => nostrContactLinger(),
    timeout: const Timeout(Duration(seconds: 30)),
  );
  test(
    'Nostr contacts responder stops at linger bound when removed peer stays away',
    () => nostrContactLinger(afterLinger: true),
    timeout: const Timeout(Duration(seconds: 30)),
  );
  test(
    'Nostr non-contacts responder keeps existing empty-list completion',
    () => nostrContactLinger(afterLinger: true, kind: 'none'),
    timeout: const Timeout(Duration(seconds: 30)),
  );
  test(
    'Nostr contacts phase does not retain a peer that joined only during linger',
    () => nostrContactLinger(lateJoin: true),
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a lab calls run calls each contact, then the group, with statistics',
    () async {
      final (phone, laptop) = await labPair(
        laptopRun: 'calls',
        only: null,
        bridge: _StatsVoiceBridge.new,
      );
      final timings = laptop['timings'] as List;
      final call = timings.firstWhere((t) => t['task'] == 'call') as Map;
      expect(call['ms'], isA<int>(), reason: 'connected, and how fast');
      expect((call['stats'] as Map)['received'], 150);
      final groupCall =
          timings.firstWhere((t) => t['task'] == 'group-call') as Map;
      expect(groupCall['stats'], isNotNull);
      // The phone answered and joined, and wrote down its side of each.
      final phoneCalls = phone['calls'] as List;
      expect(phoneCalls.where((c) => c['call'] != null), isNotEmpty);
      expect(phoneCalls.where((c) => c['groupCall'] != null), isNotEmpty);
      expect(
        phoneCalls.map((c) => (c['stats'] as Map?)?['received']),
        everyElement(150),
      );
      // A member writes down its frames too, not only who started the call.
      final phoneGroup =
          phoneCalls.firstWhere((c) => c['groupCall'] != null) as Map;
      final frames = phoneGroup['frames'] as Map;
      expect((frames['heard'] as Map)[laptop['deviceId']], greaterThan(0));
      expect(frames['scope'], 'audio-payloads-v1');
      expect(frames['trouble'], isA<Map>());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  Future<void> checkBurst(TransportKind transport) async {
    final (phone, laptop) = await labPair(laptopRun: 'burst', only: transport);
    expect(phone['onlyTransport'], transport.name);
    expect(laptop['onlyTransport'], transport.name);
    final chats = laptop['chats'] as List;
    final direct = chats.firstWhere((chat) => chat['contact'] != null) as Map;
    final group = chats.firstWhere((chat) => chat['group'] == 'lab-all') as Map;
    List bursts(Map chat) => [
      for (final m in chat['messages'] as List)
        if ((m['body'] as String).startsWith('lab burst')) m,
    ];
    expect(bursts(direct), hasLength(20));
    expect(bursts(group), hasLength(20));
    // Each confirmed one says when, per member in the group.
    final confirmed = [
      for (final m in bursts(direct))
        for (final t in m['traces'] as List)
          if (t['mark'] == 'confirmed') t['ms'],
    ];
    expect(confirmed, hasLength(greaterThanOrEqualTo(20)));
    final groupConfirmed = [
      for (final m in bursts(group))
        for (final t in m['traces'] as List)
          if (t['mark'] == 'confirmed') t['device'],
    ];
    expect(groupConfirmed, isNotEmpty);
    expect(groupConfirmed, everyElement(phone['deviceId']));
    // The direct and group fixtures have the same name and size.
    // Match each to its original message so neither can hide a missing
    // manifest or a transfer that never finished.
    for (final sent in [direct, group]) {
      final isGroup = sent == group;
      final scope = isGroup ? 'group' : 'direct';
      final received =
          (phone['chats'] as List).singleWhere(
                (chat) => isGroup
                    ? chat['groupId'] == group['groupId']
                    : chat['deviceId'] == laptop['deviceId'],
              )
              as Map;
      Map file(Map chat, {required bool outbound}) {
        final files = (chat['messages'] as List).where(
          (m) => m['outbound'] == outbound && m['file'] != null,
        );
        expect(files, hasLength(1), reason: '$scope file, outbound=$outbound');
        return files.single as Map;
      }

      final source = file(sent, outbound: true);
      expect(source['file'], 'lab-65536.bin');
      expect(source['bytes'], 65536);
      // The relay can carry direct files and group texts. Group-file
      // provider admission in this fixture needs an Iroh path.
      if (isGroup && transport == TransportKind.conestRelay) {
        expect(source['groupFileReceipts'], isEmpty);
        continue;
      }
      final copy = file(received, outbound: false);
      expect(copy['id'], source['id']);
      expect(copy['file'], source['file']);
      expect(copy['bytes'], source['bytes']);
      expect(copy['available'], isTrue, reason: '$scope file');
      expect(copy['fileCompletionMs'], isNonNegative);
      if (isGroup) {
        expect(copy['verifiedDataRoute'], 'irohDirect');
        expect(source['fileConfirmationsMs'], hasLength(1));
        expect((source['groupFileReceipts'] as Map).keys, [phone['deviceId']]);
      }
    }
    // How long the app took with the messages that came in, for the gate.
    final handling = (phone['performance'] as Map)['handling'] as Map;
    expect(handling['count'], greaterThan(0));
    expect(handling['p95Ms'], isA<num>());
    expect(phone['events'], isNotEmpty);
  }

  test(
    'a lab burst sends twenty to each chat and group, and files, timed',
    () => checkBurst(TransportKind.iroh),
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'a relay-only lab burst confirms texts and completes the direct file',
    () => checkBurst(TransportKind.conestRelay),
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'a lab burst does not wait for a slow route to take each message',
    () async {
      final watch = Stopwatch()..start();
      Duration? allMade;
      final (_, laptop) = await labPair(
        laptopRun: 'burst',
        messageStoreDelay: const Duration(seconds: 10),
        watchLaptop: (laptop) => unawaited(() async {
          while (allMade == null &&
              watch.elapsed < const Duration(minutes: 8)) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
            if (!laptop.hasIdentity) continue;
            var made = 0;
            for (final contact in laptop.contacts) {
              made += laptop
                  .messagesFor(contact.deviceId)
                  .where((m) => m.outbound && m.body.startsWith('lab burst'))
                  .length;
            }
            for (final group in laptop.groups) {
              made += laptop
                  .messagesForGroup(group.groupId)
                  .where((m) => m.outbound && m.body.startsWith('lab burst'))
                  .length;
            }
            if (made >= 40) allMade = watch.elapsed;
          }
        }()),
      );
      expect(allMade, isNotNull);
      // (After the pairing, ~20 s, the burst is 20 rounds half a second apart.)
      expect(
        allMade!,
        lessThan(const Duration(seconds: 90)),
        reason: 'the burst waited for every send (40 x 10 s)',
      );
      final bursts = [
        for (final chat in laptop['chats'] as List)
          for (final m in chat['messages'] as List)
            if ((m['body'] as String).startsWith('lab burst')) m,
      ];
      expect(bursts, hasLength(40));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'lab interactions reach the other device, in chats and groups',
    () async {
      final relay = _FakeRelayClient();
      final root = Directory.systemTemp.createTempSync('conest_lab_do_');
      addTearDown(() => root.deleteSync(recursive: true));
      Future<MessengerController> device(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          debugBuildId: 'test@abc',
          keepErrorHistory: true,
          attachmentRootProvider: () async =>
              Directory('${root.path}/$name')..createSync(recursive: true),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await device('Alice');
      final bob = await device('Bob');
      await _pairControllers(alice, bob);
      var polling = true;
      addTearDown(() => polling = false);
      unawaited(() async {
        while (polling) {
          await Future.wait([
            alice.pollNow(),
            bob.pollNow(),
          ]).catchError((_) => const <void>[]);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }());
      Future<void> until(bool Function() ready, String what) async {
        for (var i = 0; i < 200 && !ready(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(ready(), isTrue, reason: what);
      }

      await alice.createGroup(
        title: 'lab-all',
        members: [alice.contacts.single],
      );
      await until(() => bob.groups.isNotEmpty, 'Bob is in the group');
      final groupId = bob.groups.single.groupId;
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      await bob.sendMessage(
        contact: bob.contacts.single,
        body: 'lab 1 from Bob',
      );
      await bob.sendGroupMessage(groupId: groupId, body: 'lab 1 from Bob to g');
      await until(
        () =>
            alice.messagesFor(bobId).any((m) => m.body == 'lab 1 from Bob') &&
            alice
                .messagesForGroup(groupId)
                .any((m) => m.body == 'lab 1 from Bob to g'),
        'Alice has both',
      );

      final path = await runDebugRequest(
        alice,
        const DebugRunRequest(what: 'interactions', wait: Duration(seconds: 1)),
        defaultReportPath: () async => '${root.path}/alice.json',
      );
      final report = jsonDecode(File(path).readAsStringSync()) as Map;
      final failed = [
        for (final step in report['steps'] as List)
          if (step['ok'] != true) step,
      ];
      expect(failed, isEmpty);

      ChatMessage? bobSees(Iterable<ChatMessage> messages, String body) =>
          messages.where((m) => m.body == body).firstOrNull;
      List<ChatMessage> direct() => bob.messagesFor(aliceId);
      List<ChatMessage> group() => bob.messagesForGroup(groupId);
      for (final (where, messages) in [('chat', direct), ('group', group)]) {
        await until(
          () => bobSees(messages(), 'lab edited from Alice')?.isEdited == true,
          'the edit reaches Bob ($where)',
        );
        await until(
          () => bobSees(messages(), 'lab delete-me from Alice') == null,
          'the deletion reaches Bob ($where)',
        );
        final mine = messages().firstWhere(
          (m) => m.outbound && m.body.startsWith('lab 1 from Bob'),
        );
        expect(
          bobSees(messages(), 'lab reply from Alice')?.replyToMessageId,
          mine.id,
          reason: 'the reply quotes Bob ($where)',
        );
        await until(
          () => messages()
              .firstWhere((m) => m.id == mine.id)
              .reactions
              .containsKey('👍'),
          'the reaction reaches Bob ($where)',
        );
      }
      await until(
        () =>
            bob
                .messagesFor(aliceId)
                .firstWhere((m) => m.body == 'lab 1 from Bob')
                .state ==
            DeliveryState.read,
        'Bob sees his message read',
      );
      final cancelled = alice
          .messagesFor(bobId)
          .lastWhere((m) => m.attachment?.fileName == 'lab-cancel.bin');
      expect(cancelled.state, DeliveryState.canceled);
      expect(bob.attachmentAvailableLocally(cancelled.attachment!.id), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'background upkeep slows down on battery and more in battery saver',
    () async {
      Future<MessengerController> device(EnergyMode mode) async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: mode.name,
          energyPolicy: EnergyPolicy.fixed(mode),
        );
        addTearDown(controller.dispose);
        controller.setAppForegroundState(false);
        return controller;
      }

      final mains = await device(EnergyMode.unconstrained);
      final battery = await device(EnergyMode.limited);
      final saver = await device(EnergyMode.saver);
      expect(
        battery.heartbeatIntervalForTesting(),
        mains.heartbeatIntervalForTesting() * 2,
      );
      expect(
        saver.heartbeatIntervalForTesting(),
        mains.heartbeatIntervalForTesting() * 8,
      );
      final mainsPoll = mains.pollIntervalForTesting;
      if (mainsPoll != null) {
        expect(saver.pollIntervalForTesting, mainsPoll * 8);
      }
      // In the foreground nothing slows down.
      saver.setAppForegroundState(true);
      mains.setAppForegroundState(true);
      expect(saver.pollIntervalForTesting, mains.pollIntervalForTesting);
      expect(
        saver.heartbeatIntervalForTesting(),
        mains.heartbeatIntervalForTesting(),
      );
    },
  );

  test('after a network change the usual contacts are re-checked, not in '
      'battery saver', () async {
    final relay = _FakeRelayClient();
    Future<MessengerController> device(String name, EnergyMode mode) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        energyPolicy: EnergyPolicy.fixed(mode),
      );
      addTearDown(controller.dispose);
      return controller;
    }

    final alice = await device('Alice', EnergyMode.limited);
    final saver = await device('Saver', EnergyMode.saver);
    final bob = await device('Bob', EnergyMode.limited);
    await _pairControllers(alice, bob);
    await _pairControllers(saver, bob);
    for (final sender in [alice, saver]) {
      await sender.sendMessage(contact: sender.contacts.single, body: 'hello');
    }
    alice.onConnectivityChanged(interfaceLabel: 'wifi');
    saver.onConnectivityChanged(interfaceLabel: 'wifi');
    await Future<void>.delayed(const Duration(seconds: 7));
    expect(alice.quietlyRecheckedForTesting, {bob.identity!.deviceId});
    expect(saver.quietlyRecheckedForTesting, isEmpty);
  });

  testWidgets('quiet network recheck follows the latest offline transition', (tester) async {
    final relay = _FakeRelayClient();
    var now = DateTime.utc(2026, 1, 1);
    final pair = (await tester.runAsync(() async {
      final alice = await _createController(relayClient: relay, displayName: 'Alice',
          nowProvider: () => now, energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained));
      final bob = await _createController(relayClient: relay, displayName: 'Bob',
          nowProvider: () => now, energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained));
      await _pairControllers(alice, bob);
      await alice.sendMessage(contact: alice.contacts.single, body: 'recent');
      return (alice, bob);
    }))!;
    final (alice, bob) = pair;
    var disposed = false;
    addTearDown(() {
      if (!disposed) {
        alice.dispose();
        bob.dispose();
      }
    });
    alice.onConnectivityChanged(interfaceLabel: 'wifi');
    alice.onConnectivityChanged(interfaceLabel: 'none');
    await tester.pump(const Duration(seconds: 5));
    expect(alice.quietlyRecheckedForTesting, isEmpty);
    now = now.add(const Duration(seconds: 6));
    alice.onConnectivityChanged(interfaceLabel: 'wifi');
    await tester.pump(const Duration(seconds: 4));
    expect(alice.quietlyRecheckedForTesting, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(alice.quietlyRecheckedForTesting, {bob.identity!.deviceId});
    int rechecks() => alice.recentDebugLog
        .where((line) => line.contains('network change (wifi)') && line.contains('Re-checking routes to ')).length;
    expect(rechecks(), 1);
    // Advancing beyond the per-peer cooldown without a new network event must
    // not schedule another network-change recheck.
    now = now.add(const Duration(hours: 1));
    await tester.pump(const Duration(seconds: 30));
    expect(rechecks(), 1);
    expect(alice.recentDebugLog.where((line) =>
        line.contains('Re-checking routes to ' ) &&
        line.contains('after periodic')).length, 1);
    debugPrint('M42_IDLE network_checks=${rechecks()} periodic_checks=1 peers=${alice.quietlyRecheckedForTesting.length}');
    alice.dispose();
    bob.dispose();
    disposed = true;
    await tester.pump(const Duration(seconds: 15));
  });

  testWidgets('the connection map shows links reported by group mates, and '
      'nobody else', (tester) async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    var now = DateTime.now().toUtc();
    final (alice, bob, carol, dan, group) = (await tester.runAsync(() async {
      Future<MessengerController> device(String name) => _createController(
        relayClient: relay,
        displayName: name,
        transportRegistryFactory: network.registry,
        nowProvider: () => now,
      );
      final alice = await device('Alice');
      final bob = await device('Bob');
      final carol = await device('Carol');
      final dan = await device('Dan');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await _pairControllers(alice, dan);
      final group = await alice.createGroup(
        title: 'Map',
        members: alice.contacts
            .where((c) => c.deviceId != dan.identity!.deviceId)
            .toList(),
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        unawaited(carol.pollNow());
        return bob.visibleGroups.isNotEmpty && carol.visibleGroups.isNotEmpty;
      });
      // Alice hears from everyone, then tells Bob how her links fare.
      for (final contact in alice.contacts) {
        await alice.checkContactRoutes(contact);
      }
      await Future.wait([bob.pollNow(), carol.pollNow(), dan.pollNow()]);
      await alice.pollNow();
      await alice.checkContactRoutes(
        alice.contacts.firstWhere((c) => c.deviceId == bob.identity!.deviceId),
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob
                .connectionMap
                .reported[alice.identity!.deviceId]
                ?.isNotEmpty ??
            false;
      }, reason: 'Bob never heard how Alice is linked');
      return (alice, bob, carol, dan, group);
    }))!;
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    addTearDown(dan.dispose);
    expect(group.groupId, isNotEmpty);
    // What Alice would tell Bob names only devices Bob knows from their
    // group (never Dan, whom she talks to as well).
    final shared = alice.linksToShareWithForTesting(
      alice.contacts.firstWhere((c) => c.deviceId == bob.identity!.deviceId),
    )!;
    expect(shared.keys, contains(carol.identity!.deviceId));
    expect(shared.keys, isNot(contains(dan.identity!.deviceId)));
    final reported = bob.connectionMap.reported[alice.identity!.deviceId]!;
    expect(reported.keys, contains(carol.identity!.deviceId));
    expect(reported.keys, isNot(contains(dan.identity!.deviceId)));
    // Whatever Alice sends, Bob keeps nothing about devices he does not
    // share a group with her (Dan): a report naming him is dropped.
    bob.receiveLinksForTesting(alice.identity!.deviceId, {
      dan.identity!.deviceId: 'twoWay',
      carol.identity!.deviceId: 'failing',
    });
    final kept = bob.connectionMap.reported[alice.identity!.deviceId]!;
    expect(kept.keys, isNot(contains(dan.identity!.deviceId)));
    expect(kept[carol.identity!.deviceId]?.status, LinkStatus.failing);
    await tester.runAsync(() => bob.noteNetwork('wifi'));
    await tester.pumpWidget(
      MaterialApp(home: ConnectionsScreen(controller: bob)),
    );
    expect(find.text('As Alice sees it'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('connections-networks')),
      200,
    );
    expect(find.text('In use now'), findsOneWidget);
    now = now.add(const Duration(days: 8));
    expect(bob.connectionMap.reported, isNot(contains(alice.identity!.deviceId)));
  });

  group('Clocks that are off', () {
    Future<(MessengerController, MessengerController, MessengerController)>
    threeWithBobBehind() async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(
        String name, {
        Duration behind = Duration.zero,
      }) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => DateTime.now().toUtc().subtract(behind),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob', behind: const Duration(hours: 2));
      final carol = await make('Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      return (alice, bob, carol);
    }

    test('a message from a device whose clock is behind still sorts after '
        'what it answers, in a group', () async {
      final (alice, bob, carol) = await threeWithBobBehind();
      final group = await alice.createGroup(
        title: 'Clocks',
        members: alice.contacts,
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        unawaited(carol.pollNow());
        return bob.visibleGroups.isNotEmpty && carol.visibleGroups.isNotEmpty;
      });
      // Two from Alice, so Bob's journal (which has neither) would place his
      // answer between them unless he counts what he has seen.
      await alice.sendGroupMessage(groupId: group.groupId, body: 'zero');
      await alice.sendGroupMessage(groupId: group.groupId, body: 'first');
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob
            .messagesForGroup(group.groupId)
            .any((m) => m.body == 'first');
      });
      await bob.sendGroupMessage(groupId: group.groupId, body: 'second');
      await _waitForIroh(() {
        unawaited(carol.pollNow());
        unawaited(alice.pollNow());
        return [alice, carol].every(
          (device) => device
              .messagesForGroup(group.groupId)
              .any((m) => m.body == 'second'),
        );
      }, reason: 'Bob\'s message did not arrive');
      for (final device in [alice, carol]) {
        final bodies = [
          for (final message in device.messagesForGroup(group.groupId))
            if (message.body == 'first' || message.body == 'second')
              message.body,
        ];
        expect(bodies, ['first', 'second']);
      }
    });

    test('times from a contact whose clock is behind are corrected once '
        'its route updates agree on it', () async {
      final (alice, bob, _) = await threeWithBobBehind();
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      for (var i = 0; i < 3; i++) {
        await bob.checkContactRoutes(
          bob.contacts.firstWhere((c) => c.deviceId == aliceId),
        );
        await alice.pollNow();
      }
      // Alice's own route checks come back with her time echoed: they say
      // nothing about Bob's clock and must not unsettle the estimate.
      await alice.checkContactRoutes(
        alice.contacts.firstWhere((c) => c.deviceId == bobId),
      );
      // Bob reads it and answers; Alice reads the answer.
      await bob.pollNow();
      for (var i = 0; i < 5; i++) {
        await alice.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final offset = alice.clockOffsetFor(bobId);
      expect(offset, isNotNull);
      expect(
        (offset! - const Duration(hours: 2)).abs(),
        lessThan(const Duration(seconds: 30)),
      );
      await bob.sendMessage(
        contact: bob.contacts.firstWhere((c) => c.deviceId == aliceId),
        body: 'now',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.messagesFor(bobId).any((m) => m.body == 'now');
      });
      final received = alice
          .messagesFor(bobId)
          .firstWhere((m) => m.body == 'now');
      expect(
        DateTime.now().toUtc().difference(received.createdAt).abs(),
        lessThan(const Duration(minutes: 1)),
      );
      await alice.removeContact(bobId, notifyPeer: false);
      expect(alice.clockOffsetFor(bobId), isNull);
    });
  });

  group('Route tests', () {
    test('a capability list that was lost arrives with the next route '
        'update', () async {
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
      await _pairControllers(alice, bob);
      final aliceId = alice.identity!.deviceId;
      // Alice's list reached Bob before an update (or was lost): he holds
      // one without route tests.
      bob.dropContactCapabilityForTesting(
        aliceId,
        ApplicationCapability.routeProbeV1,
      );
      expect(bob.canTestRoutes(bob.contacts.single), isFalse);
      // Any route update from Alice carries her capability digest.
      await alice.checkContactRoutes(alice.contacts.single);
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        return bob.canTestRoutes(bob.contacts.single);
      }, reason: 'Bob never learned Alice can take route tests');
    });

    test('a pending route report retires with its profile', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
      );
      addTearDown(bob.dispose);
      final replacement = _MemoryVaultStore();
      final fresh = await _createController(
        relayClient: relay,
        vaultStore: replacement,
        displayName: 'New profile',
      );
      addTearDown(fresh.dispose);
      await _pairControllers(alice, bob);
      final peer = alice.contacts.single;
      final sent = Completer<void>();
      network.holdEnvelope = (envelope) async {
        if (envelope.kind != 'route_probe') return false;
        if (!sent.isCompleted) sent.complete();
        return true;
      };
      final expected = expectLater(alice.testContactRoutes(peer), throwsStateError);
      await sent.future.timeout(const Duration(seconds: 5));
      await alice.flushPendingChanges();
      await fresh.flushPendingChanges();
      await vault.save(await replacement.load());
      await alice.initialize(requireUnlock: true);
      expect(alice.identity!.deviceId, fresh.identity!.deviceId);
      await expected.timeout(const Duration(seconds: 3));
      expect(alice.routeTestReportFor(peer.deviceId), isNull);
      expect(alice.askContactCapabilities(peer), isFalse);
    });

    test('an explicit probe measures a recently failed Iroh route', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      await _pairControllers(alice, bob);
      for (final controller in [alice, bob]) {
        await controller.updateContactRoutingPreferences(
          controller.contacts.single.deviceId,
          const ContactRoutingPreferences(lanEnabled: false),
        );
      }
      final contact = alice.contacts.single;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind == 'direct_message') throw StateError('Dial failed');
        return false;
      };
      await alice.sendMessage(contact: contact, body: 'offline');
      expect(alice.irohRestingForTesting(contact.deviceId), isTrue);
      network.holdEnvelope = null;
      final report = await alice.testContactRoutes(
        contact,
        replyTimeout: const Duration(seconds: 3),
      );
      final direct = report.results.singleWhere(
        (result) => result.route?.family == MessageRoute.irohDirect,
      );
      expect(direct.answered, isTrue);
      expect(alice.irohRestingForTesting(contact.deviceId), isFalse);
    });

    test(
      'each route is timed both ways, and a silent one is flagged',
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
        await _pairControllers(alice, bob);
        final contact = alice.contacts.single;
        expect(alice.canTestRoutes(contact), isTrue);
        // Both keep reading their queues, as running apps do.
        var polling = true;
        addTearDown(() => polling = false);
        unawaited(() async {
          while (polling) {
            await Future.wait([
              alice.pollNow(),
              bob.pollNow(),
            ]).catchError((_) => const <void>[]);
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }());

        final healthy = await alice.testContactRoutes(contact);
        final iroh = healthy.results.firstWhere(
          (result) => result.route?.family == MessageRoute.irohDirect,
        );
        expect(iroh.answered, isTrue);
        expect(alice.irohRestingForTesting(contact.deviceId), isFalse);
        expect(healthy.results.length, greaterThanOrEqualTo(2));
        expect(
          alice.routeTestReportFor(contact.deviceId)?.results,
          same(healthy.results),
        );

        // Bob's side now drops what Alice sends straight to him.
        network.droppedPairs.add((
          alice.identity!.irohEndpointId!,
          bob.identity!.irohEndpointId!,
        ));
        final broken = await alice.testContactRoutes(
          contact,
          replyTimeout: const Duration(seconds: 3),
        );
        final silent = broken.results.firstWhere(
          (result) => result.route?.family == MessageRoute.irohDirect,
        );
        expect(silent.answered, isFalse);
        expect(silent.stored, isFalse);
        expect(
          broken.results.where((result) => result.answered),
          isNotEmpty,
          reason: 'another route still answers',
        );
      },
    );
  });

  group('Energy policy', () {
    test(
      'the Connectivity setting sets the budget the controller uses',
      () async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Eco',
          energyPolicy: EnergyPolicy.fixed(EnergyMode.limited),
        );
        addTearDown(controller.dispose);
        expect(controller.energyBudgetForTesting.pollFactor, 2);
        await controller.setEnergyBudget(EnergyBudgetSetting.eco);
        expect(controller.energyBudgetForTesting.maxExtraCopies, 0);
        expect(controller.energyBudgetForTesting.hedgedBlocks, isFalse);
        expect(controller.energyBudgetForTesting.pollFactor, greaterThan(2));
        await controller.setEnergyBudget(EnergyBudgetSetting.fast);
        expect(controller.energyBudgetForTesting.pollFactor, 1);
        expect(
          controller.identity!.connectivity.energyBudget,
          EnergyBudgetSetting.fast,
        );
      },
    );

    test('mains power and unmetered networks send on every route', () {
      const plugged = PowerState(hasBattery: true, charging: true);
      const desktop = PowerState(hasBattery: false);
      const onBattery = PowerState(
        hasBattery: true,
        charging: false,
        batteryPercent: 80,
      );
      const low = PowerState(
        hasBattery: true,
        charging: false,
        batteryPercent: 12,
      );
      const saver = PowerState(charging: true, batterySaver: true);
      expect(
        EnergyPolicy.modeOf(desktop, NetworkCostClass.unmetered),
        EnergyMode.unconstrained,
      );
      expect(
        EnergyPolicy.modeOf(plugged, NetworkCostClass.unmetered),
        EnergyMode.unconstrained,
      );
      expect(
        EnergyPolicy.modeOf(plugged, NetworkCostClass.metered),
        EnergyMode.limited,
      );
      expect(
        EnergyPolicy.modeOf(onBattery, NetworkCostClass.unmetered),
        EnergyMode.limited,
      );
      expect(
        EnergyPolicy.modeOf(low, NetworkCostClass.unmetered),
        EnergyMode.saver,
      );
      expect(
        EnergyPolicy.modeOf(saver, NetworkCostClass.unmetered),
        EnergyMode.saver,
      );
      expect(
        EnergyPolicy.modeOf(PowerState.unknown, NetworkCostClass.unmetered),
        EnergyMode.limited,
      );
    });

    test('contacts on older apps and large groups get fewer copies', () {
      final policy = EnergyPolicy.fixed(EnergyMode.unconstrained);
      expect(
        policy.fanoutFor(NetworkCostClass.unmetered, copiesAllowed: false),
        isA<SingleRouteFanout>(),
      );
      expect(
        policy.fanoutFor(NetworkCostClass.unmetered, copiesAllowed: true),
        isA<AllRoutesFanout>(),
      );
      expect(
        policy.fanoutFor(
          NetworkCostClass.unmetered,
          copiesAllowed: true,
          groupSize: 20,
        ),
        isA<EscalatingFanout>(),
      );
    });

    test('Linux power supplies are read, device batteries ignored', () async {
      final root = await Directory.systemTemp.createTemp('conest_power-');
      addTearDown(() => root.delete(recursive: true));
      Future<void> supply(String name, Map<String, String> values) async {
        final dir = Directory('${root.path}/$name')..createSync();
        for (final entry in values.entries) {
          await File('${dir.path}/${entry.key}').writeAsString(entry.value);
        }
      }

      await supply('AC', {'type': 'Mains\n', 'online': '0\n'});
      await supply('BAT0', {
        'type': 'Battery\n',
        'status': 'Discharging\n',
        'capacity': '55\n',
      });
      await supply('hid-mouse', {
        'type': 'Battery\n',
        'scope': 'Device\n',
        'status': 'Charging\n',
        'capacity': '5\n',
      });
      final power = await LinuxPowerStateSource(root: root.path).read();
      expect(power.hasBattery, isTrue);
      expect(power.charging, isFalse);
      expect(power.batteryPercent, 55);
      await File('${root.path}/AC/online').writeAsString('1\n');
      expect(
        (await LinuxPowerStateSource(root: root.path).read()).charging,
        isTrue,
      );
    });

    test('a slow first route gets longer before the next copy', () {
      const base = Duration(milliseconds: 2500);
      expect(escalationInterval(base, null), base);
      expect(escalationInterval(base, 40), base);
      expect(escalationInterval(base, 4000), const Duration(seconds: 6));
      expect(escalationInterval(base, 90000), const Duration(seconds: 30));
    });

    test('Windows power status flags are read', () {
      final desktop = windowsPowerState(
        acLineStatus: 1,
        batteryFlag: 128,
        batteryLifePercent: 255,
        systemStatusFlag: 0,
      );
      expect(desktop.hasBattery, isFalse);
      expect(desktop.charging, isTrue);
      final laptop = windowsPowerState(
        acLineStatus: 0,
        batteryFlag: 1,
        batteryLifePercent: 70,
        systemStatusFlag: 1,
      );
      expect(laptop.hasBattery, isTrue);
      expect(laptop.charging, isFalse);
      expect(laptop.batteryPercent, 70);
      expect(laptop.batterySaver, isTrue);
    });
  });

  group('File privacy', () {
    /// A small JPEG carrying a GPS marker in an EXIF segment.
    Uint8List photoWithLocation() {
      final jpeg = img.encodeJpg(img.Image(width: 4, height: 4));
      final exif = [
        ...latin1.encode('Exif\u0000\u0000'),
        ...latin1.encode('MM\u0000*\u0000\u0000\u0000\u0008\u0000\u0000'),
        ...latin1.encode('GPSLatitude 52.52'),
      ];
      return Uint8List.fromList([
        0xff,
        0xd8,
        0xff,
        0xe1,
        (exif.length + 2) >> 8,
        (exif.length + 2) & 0xff,
        ...exif,
        ...jpeg.sublist(2),
      ]);
    }

    bool hasLocation(List<int> data) =>
        latin1.decode(data).contains('GPSLatitude');

    Future<(MessengerController, MessengerController, Directory)> pair() async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final roots = [
        await Directory.systemTemp.createTemp('conest_priv_a-'),
        await Directory.systemTemp.createTemp('conest_priv_b-'),
      ];
      addTearDown(() async {
        for (final root in roots) {
          if (await root.exists()) await root.delete(recursive: true);
        }
      });
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => roots[0],
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => roots[1],
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      return (alice, bob, roots[0]);
    }

    Future<(String, List<int>)> received(
      MessengerController alice,
      MessengerController bob,
      int count,
    ) async {
      ChatMessage? message;
      await _waitForIroh(() {
        final files = bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment != null)
            .toList();
        if (files.length < count) return false;
        message = files[count - 1];
        final id = message!.attachment!.id;
        if (bob.attachmentAwaitingAcceptance(id)) {
          unawaited(bob.acceptIncomingAttachment(id));
        }
        return bob.attachmentAvailableLocally(id);
      }, reason: 'the photo arrives');
      final path = await bob.attachmentCachePathFor(message!.attachment!.id);
      return (message!.attachment!.fileName, await File(path!).readAsBytes());
    }

    registerFilePrivacyControllerTests(pair: pair, received: received);

    test('a copy keeps its files in its own data folder, and copies the '
        'ones it still needs from the shared one', () async {
      final shared = await Directory.systemTemp.createTemp('conest_shared_');
      final own = await Directory.systemTemp.createTemp('conest_own_');
      addTearDown(() async {
        for (final root in [shared, own]) {
          if (await root.exists()) await root.delete(recursive: true);
        }
      });
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      // Before: its files went to the folder every copy shared.
      final before = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        attachmentRootProvider: () async => shared,
      );
      final me = before.identity!.deviceId;
      await before.sendAttachment(
        contact: before.savedMessagesContact!,
        bytes: Uint8List.fromList(List<int>.generate(4000, (i) => i % 251)),
        fileName: 'kept.pdf',
        mimeType: 'application/pdf',
      );
      final file = before
          .messagesFor(me)
          .singleWhere((m) => m.hasAttachment)
          .attachment!;
      final sharedPath = (await before.attachmentCachePathFor(file.id))!;
      before.dispose();

      final after = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: vault,
        dataRoot: () async => own,
        legacyAttachmentRoot: () async => shared,
      );
      addTearDown(after.dispose);
      expect(after.attachmentAvailableLocally(file.id), isTrue);
      final ownPath = (await after.attachmentCachePathFor(file.id))!;
      expect(p.isWithin(p.join(own.path, 'attachments'), ownPath), isTrue);
      expect(
        await File(ownPath).readAsBytes(),
        await File(sharedPath).readAsBytes(),
      );
      expect(await File(sharedPath).exists(), isTrue, reason: 'copied, kept');
    });

    test('a superseded startup cannot evict files after a capacity wait', () async {
      final root = _tempDirRemovedAfterTest('conest_sweep_owner_');
      const room = StorageCapacity(freeBytes: 800000, totalBytes: 1000000);
      const full = StorageCapacity(freeBytes: 0, totalBytes: 1000000);
      final entered = Completer<void>();
      final release = Completer<StorageCapacity>();
      var hold = false;
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: _MemoryVaultStore(),
        attachmentRootProvider: () async => root,
        storageCapacityProvider: (_) async {
          if (hold) {
            hold = false;
            entered.complete();
            return release.future;
          }
          return room;
        },
      );
      addTearDown(controller.dispose);
      final recent = File(p.join(root.path, 'cache', 'a' * 64));
      await recent.writeAsBytes([1, 2, 3]);
      hold = true;
      final older = controller.initialize(requireUnlock: true);
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        await controller.initialize(requireUnlock: true);
        await recent.writeAsBytes([4, 5, 6]);
      } finally {
        if (!release.isCompleted) release.complete(full);
        await older;
      }
      expect(await recent.exists(), isTrue);
      expect(await recent.readAsBytes(), [4, 5, 6]);
    });

    test('startup protects shared content and restores missing cache records', () async {
      final root = _tempDirRemovedAfterTest('conest_shared_content_');
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        attachmentRootProvider: () async => root,
      );
      await owner.flushPendingChanges();
      owner.dispose();
      final old = DateTime.utc(2019);
      final hashes = {
        'alias': 'shared',
        'wrong-size': 'shared',
        'keep': 'shared',
        'saved': 'saved',
        'expired': 'expired',
        'replaced': 'replaced',
        'missing': 'missing',
      };
      File target(String hash) => File(p.join(
        root.path, 'cache', attachmentStorageKey('sha256:$hash'),
      ));
      for (final hash in hashes.values.toSet()) {
        await target(hash).writeAsString(hash);
      }
      final messages = [
        for (final entry in hashes.entries)
          ChatMessage(
            id: 'm-${entry.key}',
            conversationId: 'peer',
            senderDeviceId: 'peer',
            recipientDeviceId: vault._snapshot.identity!.deviceId,
            body: '',
            state: DeliveryState.delivered,
            outbound: false,
            createdAt: old,
            attachment: AttachmentDescriptor(
              id: entry.key,
              fileName: '${entry.key}.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: entry.value.length + (entry.key == 'wrong-size' ? 1 : 0),
              chunkSize: 64,
              chunkHashes: const [],
              encryptionKeyBase64: '',
              fileHashBase64: entry.value,
              createdAt: old,
            ),
          ),
      ];
      vault._snapshot = vault._snapshot.copyWith(
        conversations: [
          ConversationRecord(
            id: 'peer', peerDeviceId: 'peer',
            kind: ConversationKind.direct, messages: messages,
          ),
        ],
        attachmentCacheReferences: [
          for (final entry in {...hashes, 'gone': 'unreferenced'}.entries)
            if (entry.key != 'missing')
              AttachmentCacheReference(
                attachmentId: entry.key, fileHashBase64: entry.value,
                lastAccessedAt: old, keepOffline: entry.key == 'keep',
                explicitlySaved: entry.key == 'saved',
              ),
        ],
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      var hold = false;
      var replace = true;
      final restored = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        createIdentity: false,
        attachmentRootProvider: () async => root,
        storageCapacityProvider: (_) async {
          if (hold) {
            hold = false;
            entered.complete();
            await release.future;
            return const StorageCapacity(freeBytes: 0, totalBytes: 1000000);
          }
          if (replace) {
            replace = false;
            await target('replaced').writeAsString('new file');
            await target('replaced').setLastModified(
              DateTime.now().add(const Duration(minutes: 1)),
            );
          }
          return const StorageCapacity(freeBytes: 800000, totalBytes: 1000000);
        },
      );
      addTearDown(restored.dispose);
      for (final id in ['alias', 'keep', 'saved', 'missing']) {
        expect(restored.attachmentAvailableLocally(id), isTrue, reason: id);
        expect(await target(hashes[id]!).readAsString(), hashes[id]);
      }
      expect(restored.attachmentAvailableLocally('wrong-size'), isFalse);
      expect(await restored.attachmentCachePathFor('wrong-size'), isNull);
      expect(await target('shared').readAsString(), 'shared');
      expect(restored.cacheReferenceFor('missing')?.fileHashBase64, 'missing');
      expect(restored.cacheReferenceFor('keep')?.keepOffline, isTrue);
      expect(restored.cacheReferenceFor('saved')?.explicitlySaved, isTrue);
      expect(restored.cacheReferenceFor('gone'), isNull);
      expect(restored.attachmentAvailableLocally('expired'), isFalse);
      expect(await target('expired').exists(), isFalse);
      expect(await target('replaced').readAsString(), 'new file');

      // Pin a formerly evictable file during the low-space observation.
      // The reference publication wins even when the owner is unchanged.
      hold = true;
      final reload = restored.initialize(requireUnlock: true);
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        await restored.setAttachmentKeepOffline('missing', true);
      } finally {
        release.complete();
        await reload;
      }
      expect(await target('missing').readAsString(), 'missing');
      expect(restored.attachmentKeptOffline('missing'), isTrue);
    });

    test('the startup sweep keeps a recent file no message names, for a '
        'while', () async {
      final root = await Directory.systemTemp.createTemp('conest_sweep_');
      addTearDown(() => root.delete(recursive: true));
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final first = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        attachmentRootProvider: () async => root,
      );
      first.dispose();
      final cache = Directory(p.join(root.path, 'cache'));
      await cache.create(recursive: true);
      final recent = File(p.join(cache.path, 'a' * 64))
        ..writeAsBytesSync([1, 2, 3]);
      final old = File(p.join(cache.path, 'b' * 64))
        ..writeAsBytesSync([4, 5, 6])
        ..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
      final unfinished = File(p.join(cache.path, '${'c' * 64}.tmp'))
        ..writeAsBytesSync([7]);
      final unknown = File(p.join(cache.path, 'notes.tmp'))
        ..writeAsBytesSync([8])
        ..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
      final other = File(p.join(root.path, 'note.txt'))
        ..writeAsBytesSync([9]);
      final restarted = await _createController(
        relayClient: relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: vault,
        attachmentRootProvider: () async => root,
      );
      addTearDown(restarted.dispose);
      expect(await recent.exists(), isTrue);
      expect(await old.exists(), isFalse);
      expect(await unfinished.exists(), isFalse);
      expect(await unknown.readAsBytes(), [8]);
      expect(await other.readAsBytes(), [9]);
    });

    test('received files are still there after a restart', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final roots = [
        await Directory.systemTemp.createTemp('conest_keep_a-'),
        await Directory.systemTemp.createTemp('conest_keep_b-'),
      ];
      addTearDown(() async {
        for (final root in roots) {
          if (await root.exists()) await root.delete(recursive: true);
        }
      });
      final bobVault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => roots[0],
      );
      addTearDown(alice.dispose);
      Future<MessengerController> startBob({bool create = true}) =>
          _createController(
            relayClient: relay,
            displayName: 'Bob',
            internetRelayHost: null,
            createIdentity: create,
            vaultStore: bobVault,
            transportRegistryFactory: network.registry,
            attachmentRootProvider: () async => roots[1],
          );
      final bob = await startBob();
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final contact = alice.contacts.single;
      StagedAttachment staged(String name, String mime, int size) {
        final file = File('${roots[0].path}/$name')
          ..writeAsBytesSync(List<int>.generate(size, (i) => (i * 7) % 251));
        return StagedAttachment(
          id: 'keep-$name',
          fileName: name,
          mimeType: mime,
          sizeBytes: size,
          filePath: file.path,
        );
      }

      await alice.sendAttachmentSource(
        contact: contact,
        source: staged('single.bin', 'application/octet-stream', 40 * 1024),
      );
      await alice.sendAttachmentSource(
        contact: contact,
        source: staged('large.bin', 'application/octet-stream', 3 << 20),
      );
      alice.stageAttachments(
        contact: contact,
        items: [
          staged('a1.png', 'image/png', 20 * 1024),
          staged('a2.png', 'image/png', 30 * 1024),
        ],
      );
      await alice.sendStagedBundle(contact: contact);
      List<ChatMessage> files(MessengerController controller) => controller
          .messagesFor(alice.identity!.deviceId)
          .where((m) => m.attachment != null)
          .toList();
      await _waitForIroh(() {
        final got = files(bob);
        for (final message in got) {
          final id = message.attachment!.id;
          if (bob.attachmentAwaitingAcceptance(id)) {
            unawaited(bob.acceptIncomingAttachment(id));
          }
        }
        return got.length == 4 &&
            got.every((m) => bob.attachmentAvailableLocally(m.attachment!.id));
      }, reason: 'all four files arrive');
      final before = {
        for (final message in files(bob))
          message.attachment!.fileName: await File(
            (await bob.attachmentCachePathFor(message.attachment!.id))!,
          ).readAsBytes(),
      };

      bob.dispose();
      final restarted = await startBob(create: false);
      addTearDown(restarted.dispose);
      final after = files(restarted);
      expect(after, hasLength(4));
      for (final message in after) {
        final id = message.attachment!.id;
        final name = message.attachment!.fileName;
        expect(
          restarted.attachmentAvailableLocally(id),
          isTrue,
          reason: '$name is still available',
        );
        final path = await restarted.attachmentCachePathFor(id);
        expect(path, isNotNull, reason: '$name has a file');
        expect(await File(path!).readAsBytes(), before[name], reason: name);
      }
    });

    test('a file records how much of it each route carried, on both '
        'sides', () async {
      final (alice, bob, root) = await pair();
      alice.beginDebugFileTimingCapture();
      bob.beginDebugFileTimingCapture();
      final data = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => i % 251),
      );
      final source = await File('${root.path}/data.bin').writeAsBytes(data);
      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'routes-${DateTime.now().microsecondsSinceEpoch}',
          fileName: 'data.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: data.length,
          filePath: source.path,
        ),
      );
      await received(alice, bob, 1);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final inbound = bob
          .messagesFor(aliceId)
          .singleWhere((m) => m.attachment != null);
      expect(bob.debugFileCompletionMs(inbound.id), isNotNull);
      final inboundBytes = inbound.routeTrace
          .where((trace) => trace.bytes != null)
          .fold<int>(0, (sum, trace) => sum + trace.bytes!);
      expect(inboundBytes, data.length);
      expect(
        inbound.routeTrace.map((trace) => trace.route.family),
        contains(MessageRoute.irohDirect),
      );
      await _waitForIroh(() {
        final outbound = alice
            .messagesFor(bobId)
            .singleWhere((m) => m.attachment != null);
        return outbound.routeTrace.any(
              (trace) =>
                  trace.bytes != null &&
                  trace.bytes! > 0 &&
                  trace.mark == MessageRouteMark.confirmed,
            ) &&
            alice.debugFileConfirmationMs(outbound.id).length == 1;
      }, reason: 'the sender did not record the file\'s routes');
      final outbound = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.attachment != null);
      expect(alice.debugFileConfirmationMs(outbound.id), hasLength(1));
      final routes = outbound.routeTrace.where((t) => (t.bytes ?? 0) > 0);
      expect(routes, isNotEmpty);
      for (final trace in routes) {
        expect(trace.mark, MessageRouteMark.confirmed);
        expect(trace.observedAt, trace.at);
        expect(trace.receiptDeviceId, bobId);
        final row = debugRouteTraceForTesting(trace, outbound);
        expect(row['device'], bobId);
        expect(
          row['senderReceiptMs'],
          alice.debugFileConfirmationMs(outbound.id).single,
        );
      }
    });

    test('photos go without their location unless the user keeps it, '
        'under random names when asked', () async {
      final (alice, bob, root) = await pair();
      expect(alice.removesFileMetadata, isTrue);
      final photo = photoWithLocation();
      final source = await File('${root.path}/holiday.jpg').writeAsBytes(photo);
      Future<void> send() => alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'photo-${DateTime.now().microsecondsSinceEpoch}',
          fileName: 'holiday.jpg',
          mimeType: 'image/jpeg',
          sizeBytes: photo.length,
          filePath: source.path,
        ),
      );

      await send();
      final (name, cleaned) = await received(alice, bob, 1);
      expect(name, 'holiday.jpg');
      expect(hasLocation(cleaned), isFalse);
      expect(
        hasLocation(await source.readAsBytes()),
        isTrue,
        reason: 'the user\'s own file is not changed',
      );

      await alice.setRandomizesFileNames(true);
      await send();
      final (randomName, _) = await received(alice, bob, 2);
      expect(randomName, matches(RegExp(r'^[a-z2-7]{16}\.jpg$')));

      await alice.setRemovesFileMetadata(false);
      await alice.setRandomizesFileNames(false);
      await send();
      final (_, kept) = await received(alice, bob, 3);
      expect(hasLocation(kept), isTrue);
    });

    test('agreeing to send a partly cleaned file sends what was cleaned, '
        'not the original', () async {
      final (alice, bob, root) = await pair();
      // An Info dictionary that can be blanked, and an author inside a
      // compressed object stream that cannot.
      final hidden = zlib.encode(latin1.encode('3 0 << /Author (Hidden) >>'));
      final pdf = <int>[
        ...latin1.encode(
          '%PDF-1.5\n1 0 obj\n<< /Author (Jane Private) >>\nendobj\n'
          '2 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Filter /FlateDecode '
          '/Length ${hidden.length} >>\nstream\n',
        ),
        ...hidden,
        ...latin1.encode(
          '\nendstream\nendobj\ntrailer\n<< /Info 1 0 R >>\n%%EOF\n',
        ),
      ];
      final source = await File('${root.path}/plan.pdf').writeAsBytes(pdf);
      StagedAttachment staged() => StagedAttachment(
        id: 'pdf-${DateTime.now().microsecondsSinceEpoch}',
        fileName: 'plan.pdf',
        mimeType: 'application/pdf',
        sizeBytes: pdf.length,
        filePath: source.path,
      );
      Object? error;
      try {
        await alice.sendAttachmentSource(
          contact: alice.contacts.single,
          source: staged(),
        );
      } catch (caught) {
        error = caught;
      }
      expect(error, isA<AttachmentSpoolException>());
      expect((error! as AttachmentSpoolException).partialMetadata, isTrue);

      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: staged(),
        allowOriginalFallback: true,
      );
      final (_, sent) = await received(alice, bob, 1);
      expect(latin1.decode(sent), isNot(contains('Jane Private')));

      final group = await alice.createGroup(
        title: 'Partly cleaned',
        members: [alice.contacts.single],
      );
      await expectLater(
        alice.publishGroupFile(
          groupId: group.groupId,
          path: source.path,
          fileName: 'plan.pdf',
          mimeType: 'application/pdf',
        ),
        throwsA(isA<FileMetadataException>()),
      );
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'plan.pdf',
        mimeType: 'application/pdf',
        acceptPartialMetadata: true,
      );
      final original = await hashGroupFile(
        path: source.path,
        fileName: 'plan.pdf',
        mimeType: 'application/pdf',
      );
      final shared = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .groupFile!;
      expect(shared.fileHash, isNot(original.fileHash));
      expect(shared.sizeBytes, pdf.length);
    });

    test(
      'a file whose details cannot be removed is not sent without asking',
      () async {
        final (alice, _, root) = await pair();
        // A JPEG damaged after its start: it cannot be cleaned.
        final broken = await File('${root.path}/broken.jpg').writeAsBytes([
          0xff,
          0xd8,
          0xff,
          0xe1,
          0x00,
          0x40,
          ...latin1.encode('GPSLatitude'),
        ]);
        Object? error;
        try {
          await alice.sendAttachmentSource(
            contact: alice.contacts.single,
            source: StagedAttachment(
              id: 'broken',
              fileName: 'broken.jpg',
              mimeType: 'image/jpeg',
              sizeBytes: await broken.length(),
              filePath: broken.path,
            ),
          );
        } catch (caught) {
          error = caught;
        }
        expect(error, isA<AttachmentSpoolException>());
        expect((error! as AttachmentSpoolException).keepsMetadata, isTrue);

        final group = await alice.createGroup(
          title: 'Damaged',
          members: [alice.contacts.single],
        );
        await expectLater(
          alice.publishGroupFile(
            groupId: group.groupId,
            path: broken.path,
            fileName: 'broken.jpg',
            mimeType: 'image/jpeg',
          ),
          throwsA(isA<FileMetadataException>()),
        );
        // With the user's consent it goes as it is.
        await alice.publishGroupFile(
          groupId: group.groupId,
          path: broken.path,
          fileName: 'broken.jpg',
          mimeType: 'image/jpeg',
          keepMetadata: true,
        );
        expect(
          alice
              .messagesForGroup(group.groupId)
              .where((message) => message.groupFile != null),
          hasLength(1),
        );
      },
    );

    test('Saved messages keep a photo as it is', () async {
      final (alice, _, root) = await pair();
      final photo = photoWithLocation();
      final source = await File('${root.path}/mine.jpg').writeAsBytes(photo);
      final saved = alice.savedMessagesContact!;
      await alice.sendAttachmentSource(
        contact: saved,
        source: StagedAttachment(
          id: 'mine',
          fileName: 'mine.jpg',
          mimeType: 'image/jpeg',
          sizeBytes: photo.length,
          filePath: source.path,
        ),
      );
      final message = alice
          .messagesFor(saved.deviceId)
          .singleWhere((m) => m.attachment != null);
      final path = await alice.attachmentCachePathFor(message.attachment!.id);
      expect(hasLocation(await File(path!).readAsBytes()), isTrue);
    });

    test('group photos go without their location too', () async {
      final (alice, bob, root) = await pair();
      final group = await alice.createGroup(
        title: 'Trip',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);
      final source = await File(
        '${root.path}/group.jpg',
      ).writeAsBytes(photoWithLocation());
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'group.jpg',
        mimeType: 'image/jpeg',
      );
      final eventId = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .id;
      await _waitForIroh(
        () => bob.groupFileSession(eventId)?.download.completedFile != null,
        reason: 'the group photo arrives',
      );
      final file = bob.groupFileSession(eventId)!.download.completedFile!;
      expect(hasLocation(await file.readAsBytes()), isFalse);
      expect(hasLocation(await source.readAsBytes()), isTrue);
    });
  });
}
