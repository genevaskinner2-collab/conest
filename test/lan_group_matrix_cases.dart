part of 'messenger_controller_test.dart';

// Synthetic control mailbox, three isolated profiles, real shared-port HTTP.
// CONEST_RUN_LAN_GROUP_MATRIX=1 flutter test --no-pub -r expanded \
//   test/messenger_controller_test.dart --plain-name 'real LAN group transfers'
Future<void> _runLanGroupMatrix(int mib) async {
  final oldOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  addTearDown(() => HttpOverrides.global = oldOverrides);
  final host = await _realPrivateLanHost();
  final root = await Directory(
    Platform.environment['CONEST_LAN_MATRIX_ROOT'] ?? Directory.systemTemp.path,
  ).absolute.createTemp('conest-lan-group-');
  addTearDown(() => root.delete(recursive: true));
  final bytes = mib * 1024 * 1024;
  final capacity = await lanMatrixCapacity(root.path);
  expect(capacity.canAllocate(7 * bytes + 32 * 1024 * 1024), isTrue);
  final relay = _FakeRelayClient();
  final channels = <HttpLanDirectChannel>[];
  Future<MessengerController> member(String name) async {
    final files = await Directory(p.join(root.path, name)).create();
    final channel = HttpLanDirectChannel();
    channels.add(channel);
    addTearDown(channel.stop);
    final node = _EphemeralLocalRelayNode();
    final controller = await _createController(
      displayName: name,
      debugBuildId: 'lan-group-matrix',
      relayClient: relay,
      lanAddresses: [host],
      lanDirectChannel: channel,
      localRelayNode: node,
      attachmentRootProvider: () async => files,
      storageCapacityProvider: lanMatrixCapacity,
    );
    addTearDown(controller.dispose);
    // Group members who have not paired directly learn the shared port
    // through the invite. This test node binds an OS-assigned port.
    await controller.updateLocalRelayPort(node.port!);
    expect(controller.identity!.localRelayPort, node.attachmentIngressPort);
    await controller.updateAutomaticDownloads(
      controller.defaultAutomaticDownloads.withLimit(
        DownloadCategory.file,
        50 * 1024 * 1024,
        group: true,
      ),
    );
    return controller;
  }

  final alice = await member('Alice');
  final bob = await member('Bob');
  final carol = await member('Carol');
  final members = [alice, bob, carol];
  final recipients = [bob, carol];
  for (final receiver in recipients) {
    await _pairControllers(alice, receiver);
  }
  final group = await alice.createGroup(
    title: 'LAN',
    members: alice.contacts.toList(),
  );
  var changed = Completer<void>();
  var mail = true;
  void wake() {
    if (!changed.isCompleted) changed.complete();
  }

  relay.onEnqueued = () {
    mail = true;
    wake();
  };
  for (final member in members) {
    member.addListener(wake);
  }
  addTearDown(() {
    relay.onEnqueued = null;
    for (final member in members) {
      member.removeListener(wake);
    }
  });
  Future<void> until(bool Function() ready, String stage) async {
    final clock = Stopwatch()..start();
    while (!ready()) {
      if (clock.elapsed > const Duration(seconds: 75)) {
        fail('Group timeout during $stage');
      }
      if (mail) {
        mail = false;
        await Future.wait(members.map((member) => member.pollNow()));
        if (ready()) return;
      }
      await changed.future.timeout(
        const Duration(seconds: 1),
        onTimeout: () {
          mail = true;
        },
      );
      changed = Completer<void>();
    }
  }

  await until(
    () => recipients.every(
      (m) => m.groups.any((g) => g.groupId == group.groupId),
    ),
    'join',
  );
  final source = File(p.join(root.path, 'source.bin'));
  await writeLanMatrixFixture(source, bytes);
  for (final m in members) {
    m.beginDebugFileTimingCapture();
  }
  final traces = [for (final m in recipients) m.beginReceiptDiagnostics()!];
  final watch = Stopwatch()..start();
  await alice.publishGroupFile(
    groupId: group.groupId,
    path: source.path,
    fileName: 'group.bin',
    mimeType: 'application/octet-stream',
  );
  final publishedUs = watch.elapsedMicroseconds;
  ChatMessage sent() => alice
      .messagesForGroup(group.groupId)
      .singleWhere((m) => m.groupFile != null);
  final id = sent().id;
  await until(
    () => recipients.every(
      (m) =>
          m.groupFileSession(id)?.download.state ==
          GroupFileDownloadState.complete,
    ),
    'download',
  );
  final deliveredUs = watch.elapsedMicroseconds;
  await until(
    () => recipients.every(
      (m) =>
          sent().recipientStates[m.identity!.deviceId] ==
          DeliveryState.delivered,
    ),
    'confirmations',
  );
  watch.stop();
  final pieces = alice.groupFileSession(id)!.manifest.pieceHashes.length;
  for (var i = 0; i < recipients.length; i++) {
    final controller = recipients[i];
    final trace = traces[i];
    controller.endReceiptDiagnostics(trace);
    final data = trace.toJson();
    final receipts = data['receipts'] as List;
    expect(data['attempts'], isNotEmpty);
    for (final attempt in data['attempts'] as List) {
      for (final ordinal in attempt['receipts'] as List) {
        expect(receipts[ordinal - 1]['queue'], attempt['queue']);
      }
    }
    expect(controller.debugGroupFileDataRoute(id, pieces), 'lanDirect');
    expect(
      channels[i + 1].acceptedAttachmentChunkCount,
      greaterThanOrEqualTo(pieces),
    );
    await verifyLanMatrixFixture(File(controller.groupFilePathFor(id)!), bytes);
  }
  final result = jsonEncode({
    'bytes': bytes,
    'recipients': recipients.length,
    'published_us': publishedUs,
    'delivered_us': deliveredUs,
    'completed_us': watch.elapsedMicroseconds,
    'pieces': pieces,
    'native_crypto': members.every((m) => m.nativeAttachmentCryptoAvailable),
    'content_verified': true,
  });
  stdout.writeln('LAN_GROUP $result');
}
