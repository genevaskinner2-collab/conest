part of 'messenger_controller_test.dart';

const _historyIdsEnabledForTest = bool.fromEnvironment(
  'CONEST_M33_HISTORY_IDS',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);
const _historyWindowEnabledForTest = bool.fromEnvironment(
  'CONEST_M33_HISTORY_WINDOW',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);
const _contactRepairEnabledForTest = bool.fromEnvironment(
  'CONEST_M33_CONTACT_TRIAL',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);

// Set only by the isolated historical-reader harness.
Future<void> Function(Directory,String)? legacySavedWriterForTesting;
Future<Map<String, dynamic>> Function(
  Directory,
  String,
  Map<String, dynamic>,
  DateTime?,
  Future<Map<String, dynamic>> Function(String, Map<String, dynamic>),
)? legacyHistoryForTesting;

class _HistoryDisk extends VaultStore {
  static const defaultAccounting = bool.fromEnvironment(
    'CONEST_M33_ACCOUNTING_TRIAL',
    defaultValue: true,
  );

  _HistoryDisk(
    this.folder, {
    bool trial = false,
    bool fresh = false,
    bool accounting = defaultAccounting,
  }) : super(
          enableSavedDeletionTrial: trial,
          enableSyncAccountingTrial: accounting,
          enrollFreshSavedProfiles: fresh,
          vaultFileProvider: () async => File('${folder.path}/vault'),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File('${folder.path}/key'),
          ),
        );

  final Directory folder;
  final durations = <int>[];
  final captureUs = <int>[];
  final reused = <int>[];
  final encoded = <int>[];
  Future<void> Function(VaultSnapshot)? before;
  Future<void> Function(VaultSnapshot)? after;

  @override
  Future<void> save(VaultSnapshot snapshot) => _measuredSave(snapshot);

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) => _measuredSave(snapshot, current: current);

  Future<void> _measuredSave(
    VaultSnapshot snapshot, {
    bool Function()? current,
  }) async {
    await before?.call(snapshot);
    final timer = Stopwatch()..start();
    final pending = current == null
        ? super.save(snapshot)
        : super.saveContactDecision(snapshot, current);
    captureUs.add(timer.elapsedMicroseconds);
    await pending;
    durations.add(timer.elapsedMicroseconds);
    reused.add(reusedBackupBytes);
    encoded.add(reusedEncodeBytes);
    await after?.call(snapshot);
  }
}

class _HeldStatusRead extends _MemoryVaultStore {
  Completer<void>? release;

  @override
  Future<VaultSnapshot> load() async {
    await release?.future;
    return super.load();
  }
}

class _HeldFileCheckpoint extends _MemoryVaultStore {
  final partial = Completer<void>();
  final release = Completer<void>();
  TransferSession? full;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    await super.save(snapshot);
    for (final session in snapshot.transferSessions) {
      if (session.direction != TransferDirection.inbound || session.completedChunks.isEmpty) continue;
      if (session.completedChunks.length == session.attachment.effectiveChunkCount) {
        full = session;
      } else if (!partial.isCompleted) {
        partial.complete();
        await release.future;
      }
    }
  }
}

class _HeldRelayRegistration extends _MemoryVaultStore {
  final entered = Completer<void>();
  final release = Completer<void>();
  int attempts = 0;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    if (snapshot.relayTokens.isNotEmpty) {
      attempts++;
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    await super.saveContactDecision(snapshot, current);
  }
}

class _HeldRelayOwnership extends _MemoryVaultStore {
  final entered = Completer<VaultSnapshot>();
  final release = Completer<void>();
  bool failPublication = false;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    if (!entered.isCompleted &&
        snapshot.transferSessions.any((s) => s.relayBlobOffer != null)) {
      entered.complete(snapshot);
      await release.future;
      if (failPublication) {
        throw const FileSystemException('Interrupted relay publication');
      }
    }
    await super.saveContactDecision(snapshot, current);
  }
}

class _HeldFilePublication extends _MemoryVaultStore {
  String? target;
  final entered = Completer<VaultSnapshot>();
  final release = Completer<void>();
  bool failPublication = false;
  final failed = Completer<void>();

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (target != null &&
        !entered.isCompleted &&
        snapshot.transferSessions.every((s) => s.id != target)) {
      entered.complete(snapshot);
      await release.future;
      if (failPublication) {
        failed.complete();
        throw const FileSystemException('Interrupted publication');
      }
    }
    await super.save(snapshot);
  }
}

class _SettingsRelay extends _FakeLocalRelayNode {
  int stops = 0;

  @override
  Future<void> stop() {
    stops++;
    return super.stop();
  }
}

class _LocalSettingsWrite extends _MemoryVaultStore {
  final staged = Completer<VaultSnapshot>();
  final release = Completer<void>();
  bool failFirst = true;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (snapshot.identity?.connectivity.storageReserveEnabled == false &&
        !release.isCompleted) {
      if (failFirst) {
        failFirst = false;
        throw const FileSystemException('Interrupted local setting');
      }
      if (!staged.isCompleted) staged.complete(snapshot);
      await release.future;
    }
    await super.save(snapshot);
  }
}

class _PendingSettingsWrite extends _MemoryVaultStore {
  final entered = Completer<VaultSnapshot>();
  final release = Completer<void>();
  bool failPublication = false;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    if (!entered.isCompleted &&
        snapshot.identity?.connectivity.autoDownloadPreset == AutoDownloadPreset.low) {
      entered.complete(snapshot);
      await release.future;
      if (failPublication) throw const FileSystemException('Interrupted settings publication');
    }
    await super.saveContactDecision(snapshot, current);
  }
}

class _HeldSettingsWrite extends _MemoryVaultStore {
  final written = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    await super.save(snapshot);
    if (!written.isCompleted &&
        snapshot.identity?.connectivity.autoDownloadPreset == AutoDownloadPreset.low) {
      written.complete();
      await release.future;
    }
  }
}

class _HistoryReadProbe extends ChatMessage {
  _HistoryReadProbe({
    required super.id,
    required super.senderDeviceId,
    required super.recipientDeviceId,
    required super.createdAt,
  }) : super(
         conversationId: 'existing',
         body: 'retained',
         outbound: true,
         state: DeliveryState.delivered,
       );

  int reads = 0;

  @override
  String get id {
    reads++;
    return super.id;
  }
}

void registerMessengerControllerShard10() {
  _attachmentCheckpointControllerTests();
  registerProviderControllerCases();
  registerMatrixCacheControllerCases();
  registerRetainedEmailCleanupCases();
  final mode = Platform.environment['CONEST_CHECK_MODE'];
  if (mode != null) {
    test('M33 loaded library identity', () async {
      final native = NativeAttachmentCrypto.tryCreate();
      // A pinned release image may have a revision suffix. Count every
      // image so a second copy cannot hide behind an alternate filename.
      final paths = File('/proc/self/maps').readAsLinesSync()
          .where((line) => line.contains('/libconest_native'))
          .map((line) => line.split(RegExp(r'\s+')).skip(5).join(' '))
          .toSet();
      if (mode == 'fallback') {
        expect(native, isNull);
        expect(paths, isEmpty);
        return;
      }
      expect(native, isNotNull);
      final file = File(Platform.environment['CONEST_NATIVE_LIBRARY']!);
      expect(paths, {file.resolveSymbolicLinksSync()});
      final hash = await hashes.sha256.bind(file.openRead()).single;
      expect(hash.toString(),
          Platform.environment['CONEST_CHECK_DIGEST']);
      final lib = ffi.DynamicLibrary.open(paths.single);
      if (mode == 'legacy') {
        expect(lib.providesSymbol('conest_build_identity_v1'), isFalse);
      } else {
        final read = lib.lookupFunction<ffi.Uint8 Function(ffi.Uint32), int Function(int)>(
            'conest_build_identity_v1');
        final stamp = Platform.environment['CONEST_CHECK_ID']!;
        expect(stamp, hasLength(64));
        expect(String.fromCharCodes(List.generate(64, read)), stamp);
      }
    });
  }
  if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
    test('isolated fixture file uses measured headroom only for paired peers', () async {
      const capacity = StorageCapacity(
        freeBytes: 3 * 1024 * 1024 * 1024,
        totalBytes: 512 * 1024 * 1024 * 1024,
      );
      final nodes = <String, _FakeLocalRelayNode>{};
      RelayEnvelope? heldCompletion;
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, recipient, envelope) {
          final node = nodes[recipient];
          if (node == null) return false;
          if (envelope.kind == 'attachment_complete') {
            heldCompletion = envelope;
            return true;
          }
          node.onEnvelopeStored!(recipient, envelope);
          return true;
        },
      );
      var nextHost = 20;
      Future<MessengerController> make(String name) async {
        final channel = _InProcessLanDirectChannel(host: '192.168.56.${nextHost++}');
        addTearDown(channel.stop);
        final mailbox = _FakeLocalRelayNode();
        final controller = await _createController(
          lanAddresses: [channel.host],
          lanDirectChannel: channel,
          localRelayNode: mailbox,
          relayClient: relay,
          debugBuildId: 'test@files',
          displayName: name,
          internetRelayHost: null,
          storageCapacityProvider: (_) async => capacity,
        );
        addTearDown(controller.dispose);
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            lanEnabled: true,
            transportPolicies: const {TransportKind.lan: TransportPolicy.automatic},
          ),
        );
        nodes[controller.identity!.deviceId] = mailbox;
        // Refresh the fake LAN routes before creating contact invites.
        await controller.pollNow();
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final third = await make('Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, third);
      await _pairControllers(bob, third);
      for (final controller in [alice, bob]) {
        Map<String, String> peers() => {
          for (final c in controller.contacts)
            if (c.canSendOutbound) c.deviceId: c.signingPublicKeyBase64!,
        };
        controller.beginDebugFileTimingCapture();
        final owner = controller.beginReceiptDiagnostics()!;
        expect(controller.isolatedFileReturns(owner), isNull);
        controller.isolatedLabFiles = IsolatedLabFiles.afterPairing(
          'files', peers(), currentPeers: peers,
        )!;
      }
      final peer = alice.contacts.singleWhere((c) => c.deviceId == bob.identity!.deviceId);
      const size = 65536;
      const name = 'lab-$size.bin';
      final bytes = Uint8List(size);
      expect(capacity.canAllocate(size), isFalse);
      await expectLater(
        alice.sendAttachment(contact: peer, bytes: bytes, fileName: name),
        throwsA(isA<AttachmentSpoolException>()),
      );
      final grant = alice.isolatedLabFiles!;
      await alice.checkLabStaging(name, size);
      await alice.sendAttachmentSource(
        contact: peer,
        labSource: grant,
        source: StagedAttachment(
          id: 'lab-$size',
          fileName: name,
          mimeType: 'application/octet-stream',
          bytes: bytes,
          sizeBytes: size,
        ),
      );
      final aliceId = alice.identity!.deviceId;
      final owner = alice.activeReceiptDiagnosticsForTesting!;
      ChatMessage received() => bob.messagesFor(aliceId).singleWhere(
        (m) => m.attachment?.fileName == name,
      );
      await _waitForIroh(() => heldCompletion != null);
      await _waitForIroh(
        () => bob.debugFileReturnControls(received())?.single['accepted'] == 1,
      );
      final sent = bob.debugFileReturnControls(received())!.single;
      expect(sent['attempts'], 1);
      expect(sent['tag'], matches(RegExp(r'^[0-9a-f]{24}$')));
      final messageId = alice.messagesFor(peer.deviceId)
          .singleWhere((m) => m.attachment?.fileName == name).id;
      List inbound() => alice.isolatedFileReturns(owner)!['incoming'] as List;
      expect(inbound().any((row) => row['tag'] == sent['tag']), isFalse);
      expect(alice.debugFileConfirmationMs(messageId), isEmpty);
      // Transport success alone cannot prove application. Release two
      // copies and check that only one reaches the completion handler.
      for (var i = 0; i < 2; i++) {
        nodes[aliceId]!.onEnvelopeStored!(aliceId, heldCompletion!);
      }
      await _waitForIroh(() => alice.messagesFor(peer.deviceId).any(
        (m) => m.attachment?.fileName == name && m.state == DeliveryState.delivered,
      ), reason: 'isolated file delivery did not finish');
      expect(inbound().singleWhere((row) => row['tag'] == sent['tag']), {
        'tag': sent['tag'], 'received': 2, 'dispatch': 1, 'opened': 1,
      });
      expect(alice.debugFileConfirmationMs(messageId), hasLength(1));
      for (final controller in [alice, bob]) {
        expect(controller.identity!.connectivity.storageReserveEnabled, isTrue);
        expect(controller.isolatedLabFiles!.report, isNotNull);
      }
      alice.isolatedLabFiles = null;
      expect(alice.isolatedFileReturns(owner), isNull);
      bob.endDebugFileTimingCapture();
      expect(bob.debugFileReturnControls(received()), isNull);
      expect(grant.active, isFalse);
      await expectLater(alice.checkLabStaging(name, size), throwsStateError);
    });
  }

  test('fresh lab fixture starts with every route disabled', () async {
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'lab-linux',
      internetRelayHost: null,
    );
    addTearDown(controller.dispose);
    final identity = controller.identity!;
    final connectivity = identity.connectivity;
    if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
      expect(identity.relayModeEnabled, isFalse);
      expect(connectivity.onlineEnabled, isFalse);
      expect(connectivity.cableLinksEnabled, isFalse);
      expect(connectivity.irohRelayEnabled, isFalse);
      for (final route in TransportKind.values) {
        expect(connectivity.policyFor(route), TransportPolicy.disabled);
      }
      await controller.updateGlobalConnectivity(
        connectivity.copyWith(
          lanEnabled: true,
          transportPolicies: const {TransportKind.lan: TransportPolicy.automatic},
        ),
      );
      expect(
        controller.identity!.connectivity.policyFor(TransportKind.lan),
        TransportPolicy.automatic,
      );
      expect(controller.identity!.connectivity.onlineEnabled, isFalse);
      expect(controller.nativeIrohStartedForDiagnostics, isFalse);
    } else {
      expect(connectivity.lanEnabled, isTrue);
      expect(connectivity.irohRelayEnabled, isTrue);
    }
  });

  group('Accounts with several devices', () {
    Future<
      (
        MessengerController,
        MessengerController,
        MessengerController,
        void Function(Duration),
      )
    >
    threeDevices() async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final phone = await make('New phone');
      await _pairControllers(alice, bob);
      return (alice, bob, phone, (Duration by) => now = now.add(by));
    }

    test('a large link derives numbers for valid primary contacts only', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final seed = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
      );
      await seed.flushPendingChanges();
      seed.dispose();
      await seed.flushPendingChanges();
      final checked = DateTime.utc(2026, 11, 12);
      ContactRecord record(int i, String key) => ContactRecord(
        deviceId: 'peer-$i',
        accountId: 'account-$i',
        alias: 'Peer $i',
        displayName: 'Peer $i',
        bio: '',
        relayCapable: false,
        routeHints: const [],
        publicKeyBase64: key,
        safetyNumber: 'sender only',
        trustedAt: checked,
        transportIdentityVerifiedAt: checked,
      );
      vault._snapshot = vault._snapshot.copyWith(
        contacts: [
          record(0, 'bad-base64!'),
          record(1, 'AAAA'),
          for (var i = 2; i < 36; i++)
            record(i, base64Encode(List.filled(32, i))),
        ],
      );
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        transportRegistryFactory: network.registry,
        vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(alice.dispose);
      final phone = await _createController(
        relayClient: relay,
        displayName: 'Phone',
        transportRegistryFactory: network.registry,
      );
      addTearDown(phone.dispose);
      await alice.startLinkFromQrCode(await phone.startLinkAsNewDevice());
      await _waitForIroh(() => phone.linkCode != null && alice.linkCode != null);
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() => phone.linkState == LinkState.linked);
      expect(phone.contacts, hasLength(34));
      final local = CryptoService(identityProvider: () => phone.identity!);
      for (var i = 2; i < 36; i++) {
        final imported = phone.contactByDeviceId('peer-$i')!;
        expect(imported.transportIdentityVerifiedAt, isNull);
        expect(
          imported.safetyNumber,
          await local.deriveSafetyNumber([
            base64Decode(phone.identity!.publicKeyBase64),
            List.filled(32, i),
          ]),
        );
      }
    });

    test('a new device is linked after both confirm the same code', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;

      final qr = await phone.startLinkAsNewDevice();
      expect(phone.linkState, LinkState.showingQrCode);
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
        reason: 'the codes did not show',
      );
      expect(phone.linkCode, alice.linkCode, reason: 'both show the same code');

      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(
        () => phone.linkState == LinkState.linked,
        reason: 'the phone was not linked',
      );
      expect(phone.identity!.accountId, alice.identity!.accountId);
      expect(phone.identity!.displayName, 'Alice');
      expect(
        phone.identity!.accountKeyPublicBase64,
        alice.identity!.accountKeyPublicBase64,
      );
      expect(phone.contacts.map((c) => c.displayName), contains('Bob'));
      final imported = phone.contactByDeviceId(bob.identity!.deviceId)!;
      final local = CryptoService(identityProvider: () => phone.identity!);
      expect(
        imported.safetyNumber,
        await local.deriveSafetyNumber([
          base64Decode(phone.identity!.publicKeyBase64),
          base64Decode(bob.identity!.publicKeyBase64),
        ]),
      );
      expect(
        imported.safetyNumber,
        isNot(alice.contactByDeviceId(bob.identity!.deviceId)!.safetyNumber),
      );
      expect(
        alice.accountDevices!.devices.map((d) => d.deviceId),
        containsAll([aliceId, phoneId]),
      );
      // Bob learns the phone is Alice's.
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).any((d) => d.deviceId == phoneId);
      }, reason: 'Bob did not learn the phone');
      expect(bob.contacts.length, 1);
    });

    test('the account\'s first device links and removes devices at once, '
        'even on a new identity; a device it linked waits a day', () async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final phone = await make('New phone');
      final tablet = await make('Tablet');
      Future<void> link(MessengerController added) async {
        final qr = await added.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () => added.linkCode != null && alice.linkCode != null,
          reason: 'the codes did not show',
        );
        await added.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(
          () => added.linkState == LinkState.linked,
          reason: '${added.identity!.displayName} was not linked',
        );
      }

      await link(phone);
      expect(alice.mayManageAccountDevices, isTrue);
      expect(phone.mayManageAccountDevices, isFalse);
      final tabletQr = await tablet.startLinkAsNewDevice();
      await expectLater(phone.startLinkFromQrCode(tabletQr), throwsStateError);
      tablet.cancelLink();

      await link(tablet);
      final tabletId = tablet.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        return phone.accountDevices?.deviceFor(tabletId) != null;
      }, reason: 'the phone did not learn the tablet');
      // The first device's removal counts on the phone at once.
      await alice.revokeAccountDevice(tabletId);
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        return phone.accountDevices?.revoked.containsKey(tabletId) ?? false;
      }, reason: 'the phone did not take the removal');
    });

    test('someone who photographed the QR code cannot pass for the real '
        'device', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final qr = await phone.startLinkAsNewDevice();
      // Bob (any stranger with the QR code) offers first.
      await bob.startLinkFromQrCode(qr);
      await _waitForIroh(() => phone.linkState == LinkState.compareCode);
      await alice.startLinkFromQrCode(qr);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // The phone answered Bob only: Alice shows no code at all, so the
      // user sees that the devices do not match.
      expect(alice.linkCode, isNull);
      expect(alice.linkState, LinkState.connecting);
      await _waitForIroh(() => bob.linkCode != null);
      expect(bob.linkCode, phone.linkCode);
    });

    test('messages reach every device of the account, and one chat shows '
        'them all', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return phone.linkState == LinkState.linked &&
            bob.linkedDevicesOf(aliceId).isNotEmpty;
      }, reason: 'the phone was not linked and known');

      // Bob writes to Alice: both her devices get it.
      await bob.sendMessage(contact: bob.contacts.single, body: 'hi both');
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return alice.messagesFor(bobId).any((m) => m.body == 'hi both') &&
            phone.messagesFor(bobId).any((m) => m.body == 'hi both');
      }, reason: 'not every device of Alice got it');

      // Alice answers from her phone: Bob sees it in Alice's chat, and the
      // phone gets his receipt.
      await phone.sendMessage(
        contact: phone.contacts.firstWhere((c) => c.deviceId == bobId),
        body: 'from my phone',
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        unawaited(phone.pollNow());
        final mine = phone
            .messagesFor(bobId)
            .where((m) => m.body == 'from my phone')
            .firstOrNull;
        return bob.messagesFor(aliceId).any((m) => m.body == 'from my phone') &&
            mine != null &&
            {DeliveryState.delivered, DeliveryState.read}.contains(mine.state);
      }, reason: 'the phone\'s message did not reach Alice\'s chat at Bob');
      expect(bob.contacts.length, 1);
    });

    test('what one device sends, reads and saves shows on the others, '
        'and only the sending device sends it', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return phone.linkState == LinkState.linked &&
            bob.linkedDevicesOf(aliceId).isNotEmpty;
      }, reason: 'the phone was not linked and known');
      // Each knows the other as its own device, never as a contact.
      expect(alice.ownDevices.map((d) => d.deviceId), [phoneId]);
      expect(phone.ownDevices.map((d) => d.deviceId), [aliceId]);
      expect(alice.contacts.map((c) => c.deviceId), [bobId]);
      expect(phone.contacts.map((c) => c.deviceId), [bobId]);

      // Sent from the phone: the laptop shows it in the chat with Bob, and
      // its receipt once the phone gets it.
      await phone.sendMessage(
        contact: phone.contacts.single,
        body: 'from my phone',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        unawaited(phone.pollNow());
        final copy = alice
            .messagesFor(bobId)
            .where((m) => m.body == 'from my phone')
            .firstOrNull;
        return copy != null &&
            copy.outbound &&
            copy.senderDeviceId == phoneId &&
            {DeliveryState.delivered, DeliveryState.read}.contains(copy.state);
      }, reason: 'the laptop did not show the phone\'s message as delivered');
      // The laptop never sends it itself.
      await alice.pollNow();
      await bob.pollNow();
      expect(
        bob.messagesFor(aliceId).where((m) => m.body == 'from my phone'),
        hasLength(1),
      );

      // Read on the phone: read on the laptop too.
      advance(const Duration(minutes: 1));
      await bob.sendMessage(contact: bob.contacts.single, body: 'did you?');
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return alice.unreadCountFor(bobId) == 1 &&
            phone.messagesFor(bobId).any((m) => m.body == 'did you?');
      }, reason: 'Bob\'s message did not reach both devices');
      await phone.markConversationReadThroughMessage(
        bobId,
        phone.messagesFor(bobId).firstWhere((m) => m.body == 'did you?'),
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.unreadCountFor(bobId) == 0;
      }, reason: 'reading on the phone did not reach the laptop');

      // Saved on the phone: in the laptop's Saved messages.
      await phone.sendMessage(
        contact: phone.savedMessagesContact!,
        body: 'note to self',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.messagesFor(aliceId).any((m) => m.body == 'note to self');
      }, reason: 'the saved note did not reach the laptop');

      // A receipt that overtakes its message is kept until the message
      // comes.
      await phone.sendAccountSyncForTesting(aliceId, {
        'type': 'state',
        'chat': bobId,
        'id': 'msg-late',
        'state': 'delivered',
      });
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return phone.ownDevices.isNotEmpty;
      });
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await alice.pollNow();
      await phone.sendAccountSyncForTesting(aliceId, {
        'type': 'sent',
        'chat': bobId,
        'id': 'msg-late',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'payload': 'came late',
      });
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice
                .messagesFor(bobId)
                .where((m) => m.id == 'msg-late')
                .firstOrNull
                ?.state ==
            DeliveryState.delivered;
      }, reason: 'the early receipt was lost');
    });

    test('a message sent from another own device is never sent again from '
        'this one', () async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      now = now.add(const Duration(hours: 25));
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() => phone.linkState == LinkState.linked);
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      // What the phone sends Bob is lost on the way, so it stays unreceipted.
      network.droppedPairs.add((
        phone.identity!.irohEndpointId!,
        bob.identity!.irohEndpointId!,
      ));
      await phone.sendMessage(
        contact: phone.contacts.single,
        body: 'lost on the way',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.messagesFor(bobId).any((m) => m.body == 'lost on the way');
      }, reason: 'the laptop did not get the phone\'s message');
      final id = alice
          .messagesFor(bobId)
          .firstWhere((m) => m.body == 'lost on the way')
          .id;
      now = now.add(const Duration(hours: 1));
      await alice.retryUnacknowledgedMessagesNow();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        [
          ...network.envelopes,
          ...relay.storedEnvelopes,
        ].where((e) => e.senderDeviceId == aliceId && e.messageId == id),
        isEmpty,
        reason: 'the laptop sent the phone\'s message itself',
      );

      // Read on the phone: the laptop marks it read and tells Bob nothing.
      now = now.add(const Duration(minutes: 1));
      await bob.sendMessage(contact: bob.contacts.single, body: 'seen it?');
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return alice.unreadCountFor(bobId) == 1 &&
            phone.messagesFor(bobId).any((m) => m.body == 'seen it?');
      });
      final receiptsBefore = alice.readReceiptsSent;
      await phone.markConversationReadThroughMessage(
        bobId,
        phone.messagesFor(bobId).firstWhere((m) => m.body == 'seen it?'),
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.unreadCountFor(bobId) == 0;
      }, reason: 'the read did not reach the laptop');
      // Long enough for a receipt to have gone out after the read.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await alice.pollNow();
      expect(
        alice.readReceiptsSent,
        receiptsBefore,
        reason: 'the laptop sent Bob a read receipt',
      );
    });

    test('only the account\'s own devices sync, and a list that takes '
        'over a device is refused', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() => phone.linkState == LinkState.linked);

      // A contact cannot make a message appear as sent by Alice.
      await bob.sendAccountSyncForTesting(aliceId, {
        'type': 'sent',
        'chat': bobId,
        'id': 'forged-1',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'payload': 'forged text',
      });
      await bob.sendMessage(contact: bob.contacts.single, body: 'after it');
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.messagesFor(bobId).any((m) => m.body == 'after it');
      });
      expect(alice.messagesFor(bobId).any((m) => m.id == 'forged-1'), isFalse);

      final me = phone.identity!;
      final account = AccountKeys(
        publicKeyBase64: me.accountKeyPublicBase64!,
        privateKeyBase64: me.accountKeyPrivateBase64!,
      );
      final current = alice.accountDevices!;
      Future<Map<String, Object?>> statement({
        List<DeviceCert>? devices,
        Map<String, DateTime> revoked = const {},
        int? version,
      }) async => {
        'devices': (await AccountDeviceList.issue(
          account: account,
          accountId: me.accountId,
          version: version ?? current.version + 1,
          devices: devices ?? current.devices,
          revoked: revoked,
          issuedAt: DateTime.now().toUtc(),
        )).toJson(),
      };
      Future<DeviceCert> certWithKeysOf(
        String deviceId,
        IdentityRecord keys, {
        DateTime? linkedAt,
      }) async => DeviceCert.issue(
        account: account,
        accountId: me.accountId,
        deviceId: deviceId,
        encryptionKeyBase64: keys.publicKeyBase64,
        signingKeyBase64: keys.signingPublicKeyBase64!,
        irohEndpointId: keys.irohEndpointId,
        name: 'Swapped',
        linkedAt: linkedAt ?? DateTime.now().toUtc(),
        proofSignatureBase64: await signEd25519(
          DeviceCert.proofBytes(
            accountId: me.accountId,
            accountKeyBase64: account.publicKeyBase64,
            deviceId: deviceId,
            encryptionKeyBase64: keys.publicKeyBase64,
            signingKeyBase64: keys.signingPublicKeyBase64!,
            irohEndpointId: keys.irohEndpointId,
          ),
          publicKeyBase64: keys.signingPublicKeyBase64!,
          privateKeyBase64: keys.signingPrivateKeyBase64!,
        ),
      );
      final aliceCert = current.deviceFor(aliceId)!;
      final phoneCert = current.deviceFor(phoneId)!;

      // Linked minutes ago: the phone's revocations do not count yet.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(revoked: {'dev-gone': DateTime.now().toUtc()}),
      );
      expect(alice.accountDevices!.version, current.version);
      // Nor can it add a device that claims to be a year old.
      final yearAgo = DateTime.now().toUtc().subtract(
        const Duration(days: 365),
      );
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          devices: [
            ...current.devices,
            await certWithKeysOf(
              'dev-puppet',
              bob.identity!,
              linkedAt: yearAgo,
            ),
          ],
        ),
      );
      expect(alice.accountDevices!.deviceFor('dev-puppet'), isNull);
      advance(const Duration(hours: 25));
      // Revoking this (the original) device, or swapping its keys or the
      // phone's for someone else's: refused.
      for (final forged in [
        await statement(
          devices: [phoneCert],
          revoked: {aliceId: DateTime.now().toUtc()},
        ),
        // Still listed, and revoked too.
        await statement(revoked: {aliceId: DateTime.now().toUtc()}),
        await statement(
          devices: [await certWithKeysOf(aliceId, me), phoneCert],
        ),
        await statement(
          devices: [aliceCert, await certWithKeysOf(phoneId, bob.identity!)],
        ),
        // Its own keys, but linked long ago.
        await statement(
          devices: [
            aliceCert,
            await certWithKeysOf(phoneId, me, linkedAt: yearAgo),
          ],
        ),
      ]) {
        await alice.receiveOwnDeviceListForTesting(phoneId, forged);
        expect(alice.accountDevices!.version, current.version);
        expect(
          alice.accountDevices!.deviceFor(aliceId)!.encryptionKeyBase64,
          alice.identity!.publicKeyBase64,
        );
        expect(
          alice.ownDevices.single.publicKeyBase64,
          phone.identity!.publicKeyBase64,
        );
      }
      // A revocation dated in the future (to keep its place in the bounded
      // table over real ones): left out, and the list is not taken.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(revoked: {'dev-made-up': DateTime.utc(2099)}),
      );
      expect(alice.accountDevices!.version, current.version);
      // Nor can other devices fill the places kept for this one's own
      // revocations, or add many devices in a day.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          revoked: {
            for (var i = 0; i < 961; i++) 'dev-junk-$i': DateTime.now().toUtc(),
          },
        ),
      );
      expect(alice.accountDevices!.revoked, isEmpty);
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          devices: [
            aliceCert,
            phoneCert,
            for (var i = 0; i < 5; i++)
              await certWithKeysOf('dev-many-$i', bob.identity!),
          ],
        ),
      );
      expect(alice.accountDevices!.version, current.version);
      // A newer list that adds devices: taken.
      final devA = await certWithKeysOf('dev-a', bob.identity!);
      final devB = await certWithKeysOf('dev-b', bob.identity!);
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(devices: [aliceCert, phoneCert, devA, devB]),
      );
      expect(alice.accountDevices!.version, current.version + 1);
      expect(
        alice.ownDevices.map((d) => d.deviceId),
        unorderedEquals([phoneId, 'dev-a', 'dev-b']),
      );
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          version: current.version + 2,
          devices: [aliceCert, phoneCert, devB],
          revoked: {'dev-a': DateTime.utc(2099)},
        ),
      );
      expect(alice.accountDevices!.version, current.version + 1);
      // Revoking one: taken.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          version: current.version + 2,
          devices: [aliceCert, phoneCert, devB],
          revoked: {'dev-a': DateTime.now().toUtc()},
        ),
      );
      expect(alice.accountDevices!.version, current.version + 2);
      expect(alice.accountDevices!.revoked.keys, contains('dev-a'));
      // The phone revoked the other one without seeing that list: the laptop
      // signs one with both, a version above.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          version: current.version + 2,
          devices: [aliceCert, phoneCert, devA],
          revoked: {'dev-b': DateTime.now().toUtc()},
        ),
      );
      final merged = alice.accountDevices!;
      expect(merged.version, current.version + 3);
      expect(merged.revoked.keys, containsAll(['dev-a', 'dev-b']));
      expect(merged.devices.map((d) => d.deviceId), [aliceId, phoneId]);
      expect(await merged.verify(account.publicKeyBase64), isTrue);
      // A higher version that only leaves a device out is not taken.
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          version: current.version + 6,
          devices: [aliceCert],
          revoked: merged.revoked,
        ),
      );
      expect(alice.accountDevices!.version, current.version + 3);
      expect(alice.ownDevices.single.deviceId, phoneId);
      // A device added through the phone counts as new here, whatever date
      // its certificate says: its revocations wait a day.
      final latest = alice.accountDevices!;
      await alice.receiveOwnDeviceListForTesting(
        phoneId,
        await statement(
          version: latest.version + 1,
          devices: [
            ...latest.devices,
            await certWithKeysOf(
              'dev-puppet',
              bob.identity!,
              linkedAt: yearAgo,
            ),
          ],
          revoked: latest.revoked,
        ),
      );
      expect(alice.accountDevices!.deviceFor('dev-puppet'), isNotNull);
      Future<Map<String, Object?>> revokePhone() => statement(
        version: alice.accountDevices!.version + 1,
        devices: [
          for (final d in alice.accountDevices!.devices)
            if (d.deviceId != phoneId) d,
        ],
        revoked: {
          ...alice.accountDevices!.revoked,
          phoneId: DateTime.now().toUtc(),
        },
      );
      await alice.receiveOwnDeviceListForTesting(
        'dev-puppet',
        await revokePhone(),
      );
      expect(alice.accountDevices!.revoked.keys, isNot(contains(phoneId)));
      advance(const Duration(hours: 25));
      await alice.receiveOwnDeviceListForTesting(
        'dev-puppet',
        await revokePhone(),
      );
      expect(alice.accountDevices!.revoked.keys, contains(phoneId));
      // A real revocation always gets through, even in a list padded with
      // made-up ones (which are left out).
      final before = alice.accountDevices!;
      await alice.receiveOwnDeviceListForTesting(
        'dev-puppet',
        await statement(
          version: before.version + 1,
          devices: [
            for (final d in before.devices)
              if (d.deviceId != 'dev-puppet') d,
          ],
          revoked: {
            ...before.revoked,
            'dev-puppet': DateTime.now().toUtc(),
            for (var i = 0; i < 900; i++)
              'dev-padding-$i': DateTime.now().toUtc(),
          },
        ),
      );
      expect(alice.accountDevices!.revoked.keys, contains('dev-puppet'));
      expect(
        alice.accountDevices!.revoked.keys.where(
          (id) => id.startsWith('dev-padding'),
        ),
        isEmpty,
      );
    });

    test(
      'a device long out of touch syncs nothing until confirmed on both',
      () async {
        final (alice, bob, phone, advance) = await threeDevices();
        advance(const Duration(hours: 25));
        final aliceId = alice.identity!.deviceId;
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        final qr = await phone.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () =>
              phone.linkState == LinkState.compareCode &&
              alice.linkState == LinkState.compareCode,
        );
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() => phone.linkState == LinkState.linked);
        expect(alice.unconfirmedOwnDevices, isEmpty);

        // Eight days with no word between them.
        advance(const Duration(days: 8));
        expect(alice.unconfirmedOwnDevices.map((d) => d.deviceId), [phoneId]);
        expect(phone.unconfirmedOwnDevices.map((d) => d.deviceId), [aliceId]);
        await phone.sendMessage(contact: phone.contacts.single, body: 'unsure');
        for (var i = 0; i < 10; i++) {
          await Future.wait([alice.pollNow(), phone.pollNow(), bob.pollNow()]);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          alice.messagesFor(bobId).any((m) => m.body == 'unsure'),
          isFalse,
          reason: 'an unconfirmed device synced',
        );
        // Even one that sends anyway (it may not follow the rules) is not
        // listened to.
        await phone.sendAccountSyncForTesting(aliceId, {
          'type': 'sent',
          'chat': bobId,
          'id': 'msg-forced',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'payload': 'forced',
        });
        for (var i = 0; i < 10; i++) {
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          alice.messagesFor(bobId).any((m) => m.id == 'msg-forced'),
          isFalse,
        );

        // Confirmed on the phone first: what it held back goes to the
        // laptop, which keeps it until confirmed there too.
        await phone.confirmOwnDevice(aliceId);
        for (var i = 0; i < 20; i++) {
          await Future.wait([alice.pollNow(), phone.pollNow()]);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          alice.messagesFor(bobId).any((m) => m.body == 'unsure'),
          isFalse,
        );
        await alice.confirmOwnDevice(phoneId);
        expect(alice.unconfirmedOwnDevices, isEmpty);
        expect(
          alice.messagesFor(bobId).any((m) => m.body == 'unsure'),
          isTrue,
          reason: 'what was sent while unconfirmed was lost',
        );
        await phone.sendMessage(contact: phone.contacts.single, body: 'sure');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.messagesFor(bobId).any((m) => m.body == 'sure');
        }, reason: 'syncing did not resume');
      },
    );

    test('a contact device its account lost touch with is flagged', () async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      now = now.add(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return phone.linkState == LinkState.linked &&
            bob.linkedDevicesOf(aliceId).isNotEmpty;
      });
      ContactRecord bobAt(MessengerController device) =>
          device.contacts.firstWhere((c) => c.deviceId == bobId);
      Future<void> bobReads() async {
        for (var i = 0; i < 10; i++) {
          await bob.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      // The laptop tells Bob it counts the phone as Alice's.
      await alice.checkContactRoutes(bobAt(alice));
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).single.siblingsHeardAt != null;
      }, reason: 'Bob never heard the laptop vouch for the phone');
      expect(bob.contactDeviceOutOfTouchSince(phoneId), isNull);

      // Nine days later the laptop no longer counts the phone (they have
      // not been in touch): the phone is flagged.
      now = now.add(const Duration(days: 9));
      await alice.checkContactRoutes(bobAt(alice));
      await bobReads();
      expect(bob.contactDeviceOutOfTouchSince(phoneId), isNotNull);

      // Then the laptop goes in a drawer (gone from the network) and only
      // the phone talks: the laptop is flagged, the active phone (which no
      // other device has reported on lately) is not.
      final laptopIroh = alice.identity!.irohEndpointId!;
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.senderDeviceId == aliceId;
      for (final other in [bob, phone]) {
        network.blockedPairs
          ..add((laptopIroh, other.identity!.irohEndpointId!))
          ..add((other.identity!.irohEndpointId!, laptopIroh));
      }
      now = now.add(const Duration(days: 3));
      await phone.checkContactRoutes(bobAt(phone));
      await bobReads();
      expect(bob.contactDeviceOutOfTouchSince(aliceId), isNotNull);
      expect(bob.contactDeviceOutOfTouchSince(phoneId), isNull);
    });

    test('own devices carry for each other: a message the laptop cannot '
        'deliver goes through the phone', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      var now = DateTime.now().toUtc();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      now = now.add(const Duration(hours: 25));
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      final phoneId = phone.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        unawaited(bob.pollNow());
        return phone.linkState == LinkState.linked &&
            alice.ownDevices.any(
              (d) =>
                  d.deviceId == phoneId &&
                  d.featureCapabilities.contains(
                    ApplicationCapability.forwardForContactsV1,
                  ),
            ) &&
            bob.linkedDevicesOf(alice.identity!.deviceId).isNotEmpty;
      }, reason: 'the phone never offered to carry');
      // The laptop reaches neither Bob nor any relay; the phone reaches Bob.
      relay.shouldFailStore = (_, _, _, _, _) => true;
      network.blockedPairs
        ..add((alice.identity!.irohEndpointId!, bob.identity!.irohEndpointId!))
        ..add((bob.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'via my phone',
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        unawaited(bob.pollNow());
        return bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'via my phone');
      }, reason: 'the phone did not carry it');
    });

    group('a contact\'s messages reach every device of the account', () {
      Future<
        (
          MessengerController,
          MessengerController,
          MessengerController,
          _InProcessIrohNetwork,
          _FakeRelayClient,
          void Function(Duration),
        )
      >
      linkedPair({
        bool useRatchet = false,
        bool confirmBeforeLink = false,
        bool oldSaved = false,
        PlatformBridge? phoneBridge,
        PlatformBridge? aliceBridge,
        LocalRelayNode? aliceRelay,
        _InProcessLanDirectChannel? aliceLan,
        _InProcessLanDirectChannel? phoneLan,
        VaultStore? aliceVault,
        VaultStore? phoneVault,
        Future<Directory> Function()? aliceAttachmentRoot,
        StorageCapacityProvider? aliceStorageCapacity,
        EnergyPolicy? aliceEnergyPolicy,
        bool Function()? aliceStopped,
        void Function()? onClock,
        DateTime Function()? syncClock,
      }) async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        var now = DateTime.now().toUtc();
        Future<MessengerController> make(
          String name, [
          PlatformBridge? bridge,
        ]) async {
          final lan = name == 'Alice'
              ? aliceLan
              : name == 'Phone'
              ? phoneLan
              : null;
          final controller = await _createController(
            ratchetEngine: useRatchet ? FakeRatchetEngine() : null,
            relayClient: relay,
            displayName: name,
            localRelayNode: name == 'Alice' ? aliceRelay : null,
            lanDirectChannel: lan,
            lanAddresses: [lan?.host ?? '192.168.1.20'],
            transportRegistryFactory: network.registry,
            nowProvider: () { onClock?.call(); return syncClock?.call() ?? now; },
            platformBridge: bridge,
            vaultStore: name == 'Alice' ? aliceVault : name == 'Phone' ? phoneVault : null,
            attachmentRootProvider: name == 'Alice'
                ? aliceAttachmentRoot
                : null,
            storageCapacityProvider: name == 'Alice'
                ? aliceStorageCapacity
                : null,
            energyPolicy: name == 'Alice' ? aliceEnergyPolicy : null,
          );
          addTearDown(() async {
            if (name != 'Alice' || aliceStopped?.call() != true) {
              if (name == 'Alice' && aliceVault != null) {
                await controller.pollNow();
              }
              controller.dispose();
              if (name == 'Alice' && aliceVault != null) {
                await controller.flushPendingChanges();
              }
            }
          });
          return controller;
        }

        final alice = await make('Alice', aliceBridge);
        final bob = await make('Bob');
        final phone = await make('Phone', phoneBridge);
        await _pairControllers(alice, bob);
        if (oldSaved) {
          now = now.subtract(const Duration(days: 10));
          await alice.sendMessage(contact: alice.savedMessagesContact!, body: 'Older saved note');
          now = now.add(const Duration(days: 10));
          await phone.updateGlobalConnectivity(phone.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy.withWindowDays(7)
                .withCategory(SyncCategory.saved, SyncAmount.recent)));
        }
        if (confirmBeforeLink) {
          await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          expect(phone.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        }
        final qr = await phone.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () => phone.linkCode != null && alice.linkCode != null,
        );
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        final phoneId = phone.identity!.deviceId;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          unawaited(bob.pollNow());
          return phone.linkState == LinkState.linked &&
              alice.ownDevices.any((d) => d.deviceId == phoneId) &&
              bob.linkedDevicesOf(alice.identity!.deviceId).isNotEmpty;
        }, reason: 'the phone was not linked');
        return (
          alice,
          bob,
          phone,
          network,
          relay,
          (Duration by) {
            now = now.add(by);
          },
        );
      }

      test(
        'M33 serving survives a vault reload across midnight and expires by age',
        () async {
          final oldLimit = MessengerController.historyPagesPerHour;
          addTearDown(() => MessengerController.historyPagesPerHour = oldLimit);
          final vault = _MemoryVaultStore();
          var now = DateTime.utc(2026, 12, 27, 21, 35);
          final (alice, _, phone, _, _, _) = await linkedPair(
            aliceVault: vault,
            syncClock: () => now,
          );
          final peer = phone.identity!.deviceId;
          final me = alice.identity!.deviceId;
          // Let the initial handshake finish. Age the resulting page debits out.
          for (var i = 0; i < 4; i++) {
            await alice.pollNow();
            await phone.pollNow();
          }
          now = now.add(const Duration(hours: 2));
          MessengerController.historyPagesPerHour = 1;
          Future<void> ask(String tag) async {
            await phone.sendAccountSyncBatchForTesting(me, [
              {
                'type': 'history_req',
                'chats': [
                  {'chat': 'saved'},
                ],
              },
              {
                'type': 'reach',
                'heard': {tag: 1},
              },
            ]);
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return alice.ownReachForTesting(peer)?[tag] == 1;
            }, reason: 'history service did not process $tag');
            await alice.flushPendingChanges();
          }

          await ask('first');
          expect(alice.historyPagesServedForTesting(peer), 1);
          final initial = jsonEncode(vault._snapshot.historyService);
          expect(initial, isNot('null'));
          now = now.add(const Duration(minutes: 30));
          vault._snapshot = VaultSnapshot.fromJson(
            jsonDecode(jsonEncode(vault._snapshot.toJson())),
          );
          await alice.initialize(requireUnlock: true);
          expect(alice.historyPagesServedForTesting(peer), 1);
          await ask('refused');
          expect(jsonEncode(vault._snapshot.historyService), initial);
          now = now.add(const Duration(minutes: 30));
          await ask('renewed');
          expect(alice.historyPagesServedForTesting(peer), 1);
          expect(jsonEncode(vault._snapshot.historyService), isNot(initial));
        },
      );

      for (final change in [
        'none',
        'forced retry',
        'forced retry then delete',
        'cancel',
        'delete',
        'edit',
        'replace',
        'anchor key',
        'phone key',
        'reset',
        'reset after handoff',
        'revoke',
        'receipt',
      ]) {
        test('held linked text checks the current chat ($change)', () async {
          final (alice, bob, phone, network, relay, advance) = await linkedPair();
          advance(const Duration(hours: 25));
          await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final aliceId = alice.identity!.deviceId;
          final bobId = bob.identity!.deviceId;
          final phoneId = phone.identity!.deviceId;
          // Keep the main delivery unconfirmed unless testing its receipt.
          // The linked stream fails only after the change, exercising the
          // adapter's own retry without returning to the route selector.
          final held = Completer<void>();
          final release = Completer<void>();
          addTearDown(() {
            if (!release.isCompleted) release.complete();
          });
          final forceRetry = change.startsWith('forced retry');
          final mainHeld = Completer<void>();
          var forceStarted = false;
          var attempts = 0;
          network.holdEnvelope = (envelope) async {
            if (envelope.kind != 'direct_message' ||
                envelope.senderDeviceId != bobId) {
              return false;
            }
            if (envelope.recipientDeviceId == aliceId) {
              if (change == 'cancel') {
                mainHeld.complete();
                await release.future;
              }
              return change != 'receipt';
            }
            if (envelope.recipientDeviceId != phoneId) return false;
            if (forceRetry && !forceStarted) return true;
            attempts++;
            if (!held.isCompleted) {
              held.complete();
              await release.future;
              if (change == 'reset after handoff') return true;
              throw StateError('First stream failed');
            }
            return change == 'replace';
          };
          const id = 'linked-text';
          Future<void> send() => bob.sendMessage(
            contact: bob.contacts.single,
            body: 'original',
            outgoingMessageId: id,
          );
          final sending = send();
          if (change == 'cancel') {
            await _waitForIroh(() => mainHeld.isCompleted);
          } else {
            await sending;
          }
          if (forceRetry) {
            await _waitForIroh(() => !bob.sendingLinkedTextForTesting);
            forceStarted = true;
            await bob.retryUnacknowledgedMessagesNow();
          }
          await _waitForIroh(() => held.isCompleted);
          final original = bob.messagesFor(aliceId).singleWhere((m) => m.id == id);
          switch (change) {
            case 'cancel':
              await bob.cancelPendingMessage(
                contact: bob.contacts.single,
                messageId: id,
              );
            case 'forced retry then delete':
            case 'delete':
              await bob.deleteMessage(contact: bob.contacts.single, messageId: id);
            case 'edit':
              await bob.editMessage(
                contact: bob.contacts.single,
                messageId: id,
                body: 'edited',
              );
            case 'replace':
              await send();
              await _waitForIroh(() => attempts == 2);
              final next = bob.messagesFor(aliceId).singleWhere((m) => m.id == id);
              expect(identical(original, next), isFalse);
              expect(next.createdAt, original.createdAt);
              expect(next.body, original.body);
            case 'anchor key':
              await bob.setContactSigningKeyForTesting(aliceId, 'AAAA');
            case 'phone key':
              await bob.setContactSigningKeyForTesting(phoneId, 'AAAA');
            case 'reset after handoff':
            case 'reset':
              await bob.resetIdentity();
            case 'revoke':
              await alice.revokeAccountDevice(phoneId);
              await _waitForIroh(() {
                unawaited(bob.pollNow());
                return bob.linkedDevicesOf(aliceId).isEmpty;
              });
            case 'receipt':
              await _waitForIroh(() {
                unawaited(bob.pollNow());
                return bob
                    .messagesFor(aliceId)
                    .any((m) => m.id == id && !m.state.awaitsRecipientAck);
              });
          }
          expect(attempts, change == 'replace' ? 2 : 1);
          release.complete();
          await sending;
          await _waitForIroh(() => !bob.sendingLinkedTextForTesting);
          final valid = change == 'none' || change == 'forced retry';
          expect(attempts, change == 'replace' || valid ? 2 : 1);
          if (valid) {
            await _waitForIroh(
              () => phone.messagesFor(bobId).any((m) => m.body == 'original'),
            );
          }
        });
      }

      // Check dispatch independently of reach markers, which require
      // both a current link and consent to sync contacts.
      Completer<void> syncDispatch(MessengerController receiver, String first) {
        final done = Completer<void>();
        receiver.afterOwnSyncDispatchForTesting = (type) {
          if (type != first) return;
          receiver.afterOwnSyncDispatchForTesting = null;
          done.complete();
        };
        return done;
      }

      for (final (label, prefs) in [
        (
          'independent',
          OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
        ),
        (
          'contacts only',
          OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.contactsOnly),
        ),
        (
          'messages off',
          OwnDeviceSyncPrefs.legacy.withCategory(
            SyncCategory.messages,
            SyncAmount.off,
          ),
        ),
        (
          'saved off',
          OwnDeviceSyncPrefs.legacy.withCategory(
            SyncCategory.saved,
            SyncAmount.off,
          ),
        ),
        ('legacy default', OwnDeviceSyncPrefs.legacy),
      ]) {
        test(
          'stored $label scopes sibling message and history imports',
          () async {
            final vault = _MemoryVaultStore();
            var stopped = false;
            final (alice, bob, phone, network, relay, _) = await linkedPair(
              aliceVault: vault,
              aliceStopped: () => stopped,
            );
            final aliceId = alice.identity!.deviceId;
            final bobId = bob.identity!.deviceId;
            final phoneId = phone.identity!.deviceId;
            await alice.updateGlobalConnectivity(
              alice.identity!.connectivity.copyWith(ownDeviceSync: prefs),
            );
            await alice.pollNow();
            await alice.flushPendingChanges();
            alice.dispose();
            stopped = true;
            await alice.flushPendingChanges();
            final contact = vault._snapshot.contacts.firstWhere(
              (c) => c.deviceId == bobId,
            );
            vault._snapshot = vault._snapshot.copyWith(
              contacts: [
                ...vault._snapshot.contacts,
                ContactRecord.fromJson({
                  ...contact.toJson(),
                  'deviceId': 'group:probe',
                }),
              ],
            );
            vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
            final again = await _createController(
              relayClient: relay,
              displayName: 'Alice',
              vaultStore: vault,
              createIdentity: false,
              transportRegistryFactory: network.registry,
            );
            addTearDown(() async {
              again.dispose();
              await again.flushPendingChanges();
            });
            expect(again.identity!.connectivity.ownDeviceSync, prefs);
            // Give allowed categories a real request. Keep the provider's
            // automatic empty reply from racing the authenticated fixture.
            network.blockedPairs.add((
              again.identity!.irohEndpointId!, phone.identity!.irohEndpointId!,
            ));
            relay.shouldFailStore = (_, _, _, target, _) => target == phoneId;
            again.askHistoryForTesting(phoneId);
            final asksBefore = again.historyAsksForTesting;
            final now = DateTime.now().toUtc();
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'sent',
              'chat': bobId,
              'id': 'optout-sent',
              'createdAt': now.toIso8601String(),
              'payload': 'must not import',
            });
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'rx',
              'chat': bobId,
              'from': bobId,
              'id': 'optout-rx',
              'createdAt': now.toIso8601String(),
              'payload': 'must not import',
            });
            final history = ChatMessage(
              id: 'optout-history',
              conversationId: 'history',
              senderDeviceId: phoneId,
              recipientDeviceId: bobId,
              body: 'must not import',
              outbound: true,
              state: DeliveryState.relayed,
              createdAt: now,
            );
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'history_page',
              'chat': bobId,
              'messages': [jsonEncode(history.toJson())],
              'more': false,
            });
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'sent',
              'chat': 'saved',
              'id': 'optout-saved',
              'createdAt': now.toIso8601String(),
              'payload': 'must not import',
            });
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'sent',
              'chat': aliceId,
              'id': 'optout-saved-id',
              'createdAt': now.toIso8601String(),
              'payload': 'saved alias',
            });
            final dispatched = syncDispatch(again, 'seen');
            await phone.sendAccountSyncBatchForTesting(aliceId, [
              {'type': 'seen', 'ids': <String>[]},
              {
                'type': 'sent',
                'chat': bobId,
                'id': 'mixed-message',
                'payload': 'message',
              },
              {
                'type': 'sent',
                'chat': 'group:probe',
                'id': 'prefix-message',
                'payload': 'message',
              },
              {
                'type': 'sent',
                'chat': 'saved',
                'id': 'mixed-saved',
                'payload': 'saved',
              },
              {
                'type': 'reach',
                'heard': {'category-sentinel': 123},
              },
            ]);
            if (!prefs.allows(SyncCategory.messages)) {
              final file = AttachmentDescriptor(
                id: 'optout-file',
                fileName: 'test.txt',
                mimeType: 'text/plain',
                sizeBytes: 3,
                chunkSize: 128 * 1024,
                chunkCount: 1,
                chunkHashes: const [],
                fileHashBase64: base64Encode(List<int>.filled(32, 7)),
                encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
                noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
                createdAt: now,
              );
              await phone.sendAccountSyncForTesting(aliceId, {
                'type': 'rx',
                'chat': bobId,
                'from': bobId,
                'id': 'optout-file-message',
                'payload': 'file',
                'attachment': {'descriptor': file.toJson()},
              });
            }
            await _waitForIroh(() {
              unawaited(again.pollNow());
              unawaited(phone.pollNow());
              return dispatched.isCompleted;
            }, reason: 'authenticated sibling mixed bundle was not processed');
            expect(
              again.ownReachForTesting(phoneId)?['category-sentinel'],
              prefs.allows(SyncCategory.contacts) ? 123 : null,
            );
            for (var i = 0; i < 10; i++) {
              await again.pollNow();
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            final ids = {
              ...again.messagesFor(bobId).map((m) => m.id),
              ...again.messagesFor(aliceId).map((m) => m.id),
              ...again.messagesFor('group:probe').map((m) => m.id),
            };
            final messages = {
              'optout-sent',
              'optout-rx',
              'optout-history',
              'mixed-message',
              'prefix-message',
            };
            final saved = {'optout-saved', 'optout-saved-id', 'mixed-saved'};
            expect(
              ids.intersection(messages),
              prefs.allows(SyncCategory.messages) ? messages : isEmpty,
            );
            expect(
              ids.intersection(saved),
              prefs.allows(SyncCategory.saved) ? saved : isEmpty,
            );
            expect(ids, isNot(contains('optout-file-message')));
            expect(again.attachmentTransferProgress('optout-file'), isNull);
            if (!prefs.allows(SyncCategory.messages) &&
                !prefs.allows(SyncCategory.saved)) {
              expect(
                again.historyAsksForTesting,
                asksBefore,
                reason: 'opted-out chats must not trigger history requests',
              );
            }
          },
        );
      }

      for (final optOut in [false, true]) {
        test(
          'parked sibling message respects current opt-out $optOut on confirmation',
          () async {
            final (alice, bob, phone, _, _, advance) = await linkedPair();
            final aliceId = alice.identity!.deviceId;
            final bobId = bob.identity!.deviceId;
            final phoneId = phone.identity!.deviceId;
            advance(const Duration(days: 8));
            expect(
              alice.isOwnDeviceUnconfirmed(alice.ownDevices.single),
              isTrue,
            );
            await phone.sendAccountSyncForTesting(aliceId, {
              'type': 'sent',
              'chat': bobId,
              'id': 'parked-optout',
              'payload': 'parked',
            });
            for (var i = 0; i < 10; i++) {
              await alice.pollNow();
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            expect(
              alice.messagesFor(bobId).any((m) => m.id == 'parked-optout'),
              isFalse,
            );
            if (optOut) {
              await alice.updateGlobalConnectivity(
                alice.identity!.connectivity.copyWith(
                  ownDeviceSync: OwnDeviceSyncPrefs.forMode(
                    OwnDeviceSyncMode.independent,
                  ),
                ),
              );
            }
            await alice.confirmOwnDevice(phoneId);
            for (var i = 0; i < 10; i++) {
              await alice.pollNow();
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            expect(
              alice.isOwnDeviceUnconfirmed(alice.ownDevices.single),
              isFalse,
            );
            expect(
              alice.messagesFor(bobId).any((m) => m.id == 'parked-optout'),
              !optOut,
            );
          },
        );
      }

      for (final change in ['held reset', 'new profile', 'vault reload']) {
        test('history digest follows profile after $change', () async {
          final vault = _MemoryVaultStore();
          final bridge = _HeldResetBridge();
          final now = DateTime.utc(2026, 12, 1);
          Future<MessengerController> make(_MemoryVaultStore store) =>
              _createController(
                relayClient: _FakeRelayClient(),
                displayName: 'Owner',
                platformBridge: bridge,
                vaultStore: store,
                nowProvider: () => now,
              );
          Future<void> save(MessengerController controller, String id) async {
            await controller.sendMessage(
              contact: controller.savedMessagesContact!,
              body: 'Note',
              outgoingMessageId: id,
            );
            await controller.flushPendingChanges();
          }

          final alice = await make(vault);
          addTearDown(alice.dispose);
          await save(alice, 'prior');
          final cached = alice.chatDigestsForTesting();
          expect(cached, {'saved': ChatDigest.of(['prior'])});
          expect(alice.chatDigestsForTesting(), same(cached));
          final old = alice.identity!.deviceId;
          if (change == 'vault reload') {
            final replacement = _MemoryVaultStore();
            final other = await make(replacement);
            await save(other, 'current');
            final id = other.identity!.deviceId;
            other.dispose();
            vault._snapshot = VaultSnapshot.fromJson(
              replacement._snapshot.toJson(),
            );
            await alice.initialize();
            expect(alice.identity!.deviceId, id);
          } else {
            final entered = bridge.started = Completer<void>();
            final release = bridge.release = Completer<void>();
            final reset = alice.resetIdentity();
            try {
              await entered.future.timeout(const Duration(seconds: 5));
              expect(alice.identity!.deviceId, old);
              if (change == 'held reset') {
                expect(alice.chatDigestsForTesting(), isEmpty);
              }
            } finally {
              release.complete();
              await reset;
            }
            await alice.createIdentity(displayName: 'Replacement');
            expect(alice.identity!.deviceId, isNot(old));
            expect(alice.chatDigestsForTesting(), isEmpty);
            await save(alice, 'current');
          }
          final fresh = alice.chatDigestsForTesting();
          expect(fresh, {'saved': ChatDigest.of(['current'])});
          expect(alice.chatDigestsForTesting(), same(fresh));
        });
      }

      // These fixtures deliberately replay untagged legacy pages. Once both
      // linked peers advertise IDs, dropping one correctly rejects a page
      // before it can consume a cursor or a legacy row allowance.
      Future<void> legacyHistoryPeer(
        MessengerController receiver,
        VaultStore store,
        String peer,
      ) async {
        bool supported(ApplicationCapability c) =>
            c != ApplicationCapability.ownHistoryRequestV1 &&
            c != ApplicationCapability.ownHistoryWindowV1;
        ContactRecord sibling() => receiver.ownDevices.singleWhere((c) => c.deviceId == peer);
        if (sibling().featureCapabilities.every(supported)) return;
        await receiver.flushPendingChanges();
        final image = await store.load();
        await store.save(image.copyWith(
          contacts: [
            for (final contact in image.contacts)
              if (contact.deviceId == peer)
                contact.copyWith(featureCapabilityVersion: 1,
                    featureCapabilities: contact.featureCapabilities.where(supported).toList())
              else
                contact,
          ],
          historyRecovery: const [],
        ));
        await receiver.initialize();
        expect(sibling().featureCapabilities.every(supported), isTrue);
      }

      test('history continuation advances only past the current direct or Saved cursor', () async {
        final vault = _MemoryVaultStore();
        final (alice, bob, phone, network, relay, advance) = await linkedPair(aliceVault: vault);
        final me = alice.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        final direct = bob.identity!.deviceId;
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, _, _) => true;
        await legacyHistoryPeer(alice, vault, peer);
        alice.forgetHistoryAsksForTesting();
        alice.askHistoryForTesting(peer);
        expect(alice.historyRequestIdForTesting(peer, direct), isNull);
        final asked = alice.historyAsksForTesting;
        const at = '2026-01-02T00:00:00Z';
        const start = {'at': at, 'id': 'middle'};
        Map<String, Object?> page(String chat, Map cursor) => {
          'type': 'history_page', 'chat': chat, 'messages': [],
          'more': true, 'cursor': cursor,
        };
        Future<void> round(int number, List<Map<String, Object?>> events) async {
          await phone.sendAccountSyncBatchForTesting(me, [
            ...events,
            {'type': 'reach', 'heard': {'cursor-round': number}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['cursor-round'] == number;
          }, reason: 'cursor bundle not processed');
        }
        await round(1, [
          page('saved', {...start, 'extra': 'do not echo'}),
          page(direct, start),
        ]);
        expect(alice.historyAsksForTesting, asked + 2);
        await round(2, [
          page('saved', start),
          page('saved', {'at': '2026-01-02T01:00:00+01:00', 'id': 'middle'}),
          page(direct, {'at': at, 'id': 'newer'}),
          page(direct, {'at': '2026-01-03T00:00:00Z', 'id': 'a'}),
        ]);
        expect(alice.historyAsksForTesting, asked + 2);
        await round(3, [
          page('saved', {'at': 'bad'}),
          page('saved', {'at': at, 'id': 42}),
          page(direct, {'at': at, 'id': 'a' * 161}),
          page(direct, {'at': 'a' * 65}),
        ]);
        expect(alice.historyAsksForTesting, asked + 2);
        advance(MessengerController.historyAskTimeout);
        alice.expireHistoryAsksForTesting(peer);
        expect(alice.historyAsksForTesting, asked + 4);
        await round(4, [
          page('saved', {'at': at, 'id': 'earlier'}),
          page(direct, {'at': '2026-01-01T00:00:00Z'}),
        ]);
        expect(alice.historyAsksForTesting, asked + 6);
        await _waitForIroh(() {
          final cursors = alice.queuedSyncEventsForTesting('history_req', peer)
              .expand((event) => event['chats'] as List)
              .map((item) => item['cursor']).whereType<Map>().toList();
          return cursors.any((c) => c['id'] == 'middle') &&
              cursors.any((c) => c['id'] == 'earlier') &&
              cursors.every((c) => !c.containsKey('extra'));
        }, reason: 'history cursor was not normalized');
      });

      for (final clock in [1, 2, 3]) {
        test('history continuation retires on request change at clock $clock', () async {
          late MessengerController owner;
          var armed = false;
          var calls = 0;
          final (alice, _, phone, _, _, _) = await linkedPair(onClock: () {
            if (armed && ++calls == clock) {
              armed = false;
              owner.forgetHistoryAsksForTesting();
            }
          });
          owner = alice;
          final peer = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          alice.forgetHistoryAsksForTesting();
          final before = alice.historyAsksForTesting;
          armed = true;
          alice.importHistoryPageForTesting(peer, {
            'chat': 'saved', 'messages': [], 'more': true,
            'cursor': {'at': '2026-01-02T00:00:00Z', 'id': 'skipped'},
          });
          expect(armed, isFalse);
          expect(alice.historyAsksForTesting, before);
        });
      }

      test('history continuation preserves the direct raw cap across replays', () async {
        final vault = _MemoryVaultStore();
        final (alice, bob, phone, _, _, advance) = await linkedPair(aliceVault: vault);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await legacyHistoryPeer(alice, vault, phone.identity!.deviceId);
        final chat = bob.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        alice.forgetHistoryAsksForTesting();
        final row = jsonEncode(ChatMessage(
          id: 'existing', conversationId: 'conv', senderDeviceId: chat,
          recipientDeviceId: alice.identity!.deviceId, body: 'already imported',
          outbound: false, state: DeliveryState.delivered,
          createdAt: alice.identity!.createdAt).toJson());
        final bound = alice.identity!.createdAt.add(const Duration(seconds: 1));
        void page(String id, int count) {
          alice.importHistoryPageForTesting(peer, {
            'chat': chat, 'messages': List.filled(count, row), 'more': true,
            'cursor': {'at': bound.toIso8601String(), 'id': id},
          });
        }
        final asks = alice.historyAsksForTesting;
        page('b', 1);
        expect(alice.historyRequestIdForTesting(peer, chat), isNull);
        for (var i = 0; i < 9; i++) {
          page('b', 50);
        }
        expect(alice.historyAsksForTesting, asks + 1);
        advance(MessengerController.historyAskTimeout);
        alice.expireHistoryAsksForTesting(peer);
        expect(alice.historyAsksForTesting, asks + 2);
        page('a', 1);
        expect(alice.historyAsksForTesting, asks + 3);
        page('a', 48);
        advance(MessengerController.historyAskTimeout);
        alice.expireHistoryAsksForTesting(peer);
        expect(alice.historyAsksForTesting, asks + 3);
        expect(alice.messagesFor(chat).where((m) => m.id == 'existing'), hasLength(1));
      });

      test('history continuation preserves a useful row and legacy no-cursor completion', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final peer = phone.identity!.deviceId;
        final chat = bob.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        alice.forgetHistoryAsksForTesting();
        final asks = alice.historyAsksForTesting;
        final row = jsonEncode(ChatMessage(
          id: 'legacy-row', conversationId: 'conv', senderDeviceId: chat,
          recipientDeviceId: alice.identity!.deviceId, body: 'legacy', outbound: false,
          state: DeliveryState.delivered, createdAt: DateTime.now().toUtc()).toJson());
        expect(alice.importHistoryPageForTesting(peer, {
          'chat': chat, 'messages': [row], 'more': true,
        }), isTrue);
        expect(alice.historyAsksForTesting, asks);
        expect(alice.messagesFor(chat).where((m) => m.id == 'legacy-row'), hasLength(1));
      });

      for (final change in ['completion', 'replacement', 'during timeout']) {
        test('ordinary history retry ownership after $change', () async {
          void Function()? interrupt;
          final (alice, bob, phone, _, _, advance) = await linkedPair(onClock: () {
            final callback = interrupt;
            interrupt = null;
            callback?.call();
          });
          final peer = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          alice.forgetHistoryAsksForTesting();
          alice.expireHistoryAsksForTesting(peer);
          final timers = <Timer>[];
          final callbacks = <void Function()>[];
          void request() => runZoned(
            () => alice.askHistoryForTesting(peer),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, delay, callback) {
                final created = parent.createTimer(zone, delay, callback);
                if (delay == MessengerController.historyAskTimeout) {
                  timers.add(created);
                  callbacks.add(callback);
                }
                return created;
              },
            ),
          );
          request();
          expect(timers, hasLength(1));
          final first = timers.single;
          final original = alice.historyAsksForTesting;
          final count = alice.ownSyncStatus().peers.single.asked;
          expect(count, 2);
          if (change == 'completion') {
            for (final chat in ['saved', bob.identity!.deviceId]) {
              alice.importHistoryPageForTesting(peer, {
                'chat': chat, 'messages': [], 'more': false,
              });
              expect(first.isActive, chat == 'saved');
            }
            expect(alice.ownSyncStatus().peers.single.asked, 0);
          }
          advance(MessengerController.historyAskTimeout);
          if (change == 'during timeout') {
            interrupt = request;
            alice.expireHistoryAsksForTesting(peer);
          } else {
            request();
          }
          expect(first.isActive, isFalse);
          expect(timers, hasLength(2));
          expect(alice.historyAsksForTesting, original + count);
          advance(MessengerController.historyAskTimeout);
          callbacks.first();
          expect(alice.historyAsksForTesting, original + count);
          expect(timers.last.isActive, isTrue);
          alice.expireHistoryAsksForTesting(peer);
          expect(alice.historyAsksForTesting, original + count * 2);
        });
      }

      test('ordinary history retry keeps the original deadline after a partial wait', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final peer = phone.identity!.deviceId;
        alice.forgetHistoryAsksForTesting();
        alice.askHistoryForTesting(peer);
        final sent = alice.historyAsksForTesting;
        final timeout = MessengerController.historyAskTimeout;
        final elapsed = timeout ~/ 3;
        advance(elapsed);
        final remaining = timeout - elapsed;
        final timers = <Timer>[];
        runZoned(
          () => alice.expireHistoryAsksForTesting(peer),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, callback) {
              final timer = parent.createTimer(zone, delay, callback);
              if (delay == remaining) timers.add(timer);
              return timer;
            },
          ),
        );
        expect(alice.historyAsksForTesting, sent);
        expect(timers, hasLength(1));
        advance(remaining);
        alice.expireHistoryAsksForTesting(peer);
        expect(timers.single.isActive, isFalse);
        expect(alice.historyAsksForTesting, sent + 2);
      });

      test('ordinary history retry preserves another linked peer', () async {
        final (alice, _, phone, network, relay, advance) = await linkedPair();
        final tablet = await _createController(
          relayClient: relay,
          displayName: 'Tablet',
          transportRegistryFactory: network.registry,
        );
        addTearDown(tablet.dispose);
        final qr = await tablet.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(() => tablet.linkCode != null && alice.linkCode != null);
        await tablet.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() => tablet.linkState == LinkState.linked);
        final kept = phone.identity!.deviceId;
        final removed = tablet.identity!.deviceId;
        expect(alice.linkedHistoryEditor!.savedSource, isNull);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        alice.forgetHistoryAsksForTesting();
        for (final peer in [kept, removed]) {
          alice.expireHistoryAsksForTesting(peer);
          alice.askHistoryForTesting(peer);
        }
        await alice.revokeAccountDevice(removed);
        final after = alice.historyAsksForTesting;
        advance(MessengerController.historyAskTimeout);
        alice.expireHistoryAsksForTesting(removed);
        expect(alice.historyAsksForTesting, after);
        alice.expireHistoryAsksForTesting(kept);
        expect(alice.historyAsksForTesting, greaterThan(after));
      });

      for (final change in [
        'held reset', 'revoked', 'active', 'same profile', 'different profile',
      ]) {
        test('ordinary history retry timer after $change', () async {
          final gate = _HeldResetBridge();
          final vault = change.endsWith('profile') ? _MemoryVaultStore() : null;
          final (alice, _, phone, _, _, advance) = await linkedPair(
            aliceBridge: gate,
            aliceVault: vault,
          );
          final peer = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          alice.forgetHistoryAsksForTesting();
          alice.expireHistoryAsksForTesting(peer);
          late Timer timer;
          runZoned(
            () => alice.askHistoryForTesting(peer),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, delay, callback) {
                final created = parent.createTimer(zone, delay, callback);
                if (delay == MessengerController.historyAskTimeout) {
                  timer = created;
                }
                return created;
              },
            ),
          );
          expect(timer.isActive, isTrue);
          final count = alice.historyAsksForTesting;
          final expected = alice.queuedSyncEventsForTesting('history_req', peer);
          expect(expected, isNotEmpty);
          if (vault != null) {
            await alice.flushPendingChanges();
            final before = alice.identity!.deviceId;
            if (change == 'different profile') {
              final fresh = _MemoryVaultStore();
              final other = await _createController(
                relayClient: _FakeRelayClient(),
                displayName: 'Owner',
                vaultStore: fresh,
              );
              await other.flushPendingChanges();
              other.dispose();
              vault._snapshot = fresh._snapshot;
            }
            vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
            await alice.initialize();
            expect(alice.identity!.deviceId == before, change == 'same profile');
          }
          advance(MessengerController.historyAskTimeout);
          if (change == 'different profile') {
            expect(timer.isActive, isFalse);
            alice.expireHistoryAsksForTesting(peer);
            expect(alice.historyAsksForTesting, count);
            return;
          }
          if (change == 'active' || change == 'same profile') {
            expect(timer.isActive, isTrue);
            alice.expireHistoryAsksForTesting(peer);
            expect(alice.historyAsksForTesting, greaterThan(count));
            return;
          }
          if (change == 'revoked') {
            await alice.revokeAccountDevice(peer);
            expect(alice.ownDevices, isEmpty);
            expect(timer.isActive, isFalse);
            alice.expireHistoryAsksForTesting(peer);
            expect(alice.historyAsksForTesting, count);
            return;
          }
          final entered = gate.started = Completer<void>();
          final release = gate.release = Completer<void>();
          final reset = alice.resetIdentity();
          try {
            await entered.future.timeout(const Duration(seconds: 5));
            expect(alice.identity, isNotNull);
            expect(timer.isActive, isFalse);
            alice.expireHistoryAsksForTesting(peer);
            expect(alice.historyAsksForTesting, count);
            expect(
              alice.queuedSyncEventsForTesting('history_req', peer),
              expected,
            );
          } finally {
            release.complete();
            await reset;
          }
        });
      }

      test(
        'message opt-out preserves sibling read and delivery controls',
        () async {
          final (alice, bob, phone, _, _, advance) = await linkedPair();
          final aliceId = alice.identity!.deviceId;
          final bobId = bob.identity!.deviceId;
          await alice.sendMessage(
            contact: alice.contacts.firstWhere((c) => c.deviceId == bobId),
            body: 'digest before opt-out',
          );
          expect(alice.chatDigestsForTesting(), contains(bobId));
          await alice.updateGlobalConnectivity(
            alice.identity!.connectivity.copyWith(
              ownDeviceSync: OwnDeviceSyncPrefs.forMode(
                OwnDeviceSyncMode.independent,
              ),
            ),
          );
          expect(alice.chatDigestsForTesting(), isNot(contains(bobId)));
          advance(const Duration(minutes: 1));
          await bob.sendMessage(
            contact: bob.contacts.single,
            body: 'direct unread',
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.unreadCountFor(bobId) > 0;
          }, reason: 'direct incoming message was not unread');
          final incoming = alice.messagesFor(bobId).last;
          await alice.sendMessage(
            contact: alice.contacts.firstWhere((c) => c.deviceId == bobId),
            body: 'direct outbound',
          );
          final outgoing = alice
              .messagesFor(bobId)
              .lastWhere((m) => m.body == 'direct outbound');
          final dispatched = syncDispatch(alice, 'read');
          await phone.sendAccountSyncBatchForTesting(aliceId, [
            {'type': 'read', 'chat': bobId, 'id': incoming.id},
            {
              'type': 'state',
              'chat': bobId,
              'id': outgoing.id,
              'state': 'read',
            },
            {
              'type': 'reach',
              'heard': {'control-sentinel': 123},
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'control bundle was not processed');
          expect(
            alice.ownReachForTesting(phone.identity!.deviceId)?['control-sentinel'],
            isNull,
          );
          expect(alice.unreadCountFor(bobId), 0);
          expect(
            alice
                .messagesFor(bobId)
                .firstWhere((m) => m.id == outgoing.id)
                .state,
            DeliveryState.read,
          );
        },
      );

      for (final saved in [false, true]) {
        test('history participant lookups stay page-local saved=$saved', () async {
          final vault = _MemoryVaultStore();
          final relay = _FakeRelayClient();
          final now = DateTime.utc(2026, 12, 1);
          final owner = await _createController(
            relayClient: relay,
            displayName: 'Owner',
            vaultStore: vault,
            nowProvider: () => now,
          );
          await owner.flushPendingChanges();
          owner.dispose();
          final me = vault._snapshot.identity!.deviceId;
          final key = _bobInvite().publicKeyBase64;
          ContactRecord contact(String id, {
            bool own = false, String? anchor, DateTime? revived,
          }) => ContactRecord(
            accountId: 'account-$id',
            deviceId: id,
            alias: id,
            displayName: id,
            bio: '',
            relayCapable: false,
            publicKeyBase64: key,
            routeHints: const [],
            safetyNumber: '',
            trustedAt: now,
            ownDevice: own,
            accountAnchorDeviceId: anchor,
            revivedAt: revived,
          );
          final contacts = _ReadCountList([
            contact('source', own: true),
            for (var i = 0; i < 500; i++) contact('c$i'),
            contact('target', revived: now),
            contact('target'),
            contact('linked', anchor: 'target'),
            contact('foreign', anchor: 'c2'),
          ]);
          vault._snapshot = vault._snapshot.copyWith(contacts: contacts);
          final controller = await _createController(
            relayClient: relay,
            displayName: 'Owner',
            vaultStore: vault,
            createIdentity: false,
            nowProvider: () => now,
          );
          addTearDown(controller.dispose);
          final chat = saved ? 'saved' : 'target';
          final peer = saved ? me : chat;
          String encode(String id, String from, bool outbound, {bool old = false}) =>
              jsonEncode(ChatMessage(
                id: id,
                conversationId: 'existing',
                senderDeviceId: from,
                recipientDeviceId: outbound ? peer : me,
                body: id,
                outbound: outbound,
                state: DeliveryState.delivered,
                createdAt: old ? now.subtract(const Duration(hours: 1)) : now,
              ).toJson());
          bool importRows(List<String> rows) =>
              controller.importHistoryPageForTesting('source', {
                'type': 'history_page',
                'chat': chat,
                'messages': rows,
                'more': false,
              });
          contacts.reads = 0;
          expect(importRows([
            for (var i = 0; i < 10; i++) ...[
              encode('from$i', 'target', false),
              encode('linked$i', 'linked', false),
              encode('own$i', 'source', true),
              encode('local$i', me, true),
            ],
            encode('old', 'target', false, old: true),
            encode('foreign', 'foreign', false),
            encode('not-owned', 'target', true),
          ]), isTrue);
          final reads = contacts.reads;
          expect(controller.messagesFor(peer).map((m) => m.id), unorderedEquals([
            for (var i = 0; i < 10; i++) ...[
              if (!saved) 'from$i',
              if (!saved) 'linked$i',
              'own$i',
              'local$i',
            ],
            if (saved) 'not-owned',
          ]));
          if (!saved) {
            contacts[503] = contact('linked', anchor: 'c2');
            expect(importRows([encode('stale-linked', 'linked', false)]), isFalse);
            // Do not truncate otherwise recognized old profile data.
            for (var i = 0; i <= maxAccountDevices; i++) {
              contacts.items.add(contact('own-$i', own: true));
              contacts.items.add(contact('other-$i', anchor: 'target'));
            }
            expect(importRows([
              encode('late-owner', 'own-$maxAccountDevices', true),
              encode('late-linked', 'other-$maxAccountDevices', false),
              encode('still-foreign', 'foreign', false),
              encode('still-not-owned', 'target', true),
            ]), isTrue);
            final ids = controller.messagesFor(peer).map((m) => m.id);
            expect(ids, containsAll(['late-owner', 'late-linked']));
            expect(ids, isNot(contains('still-foreign')));
            expect(ids, isNot(contains('still-not-owned')));
          }
          expect(reads, lessThan(contacts.length * 8));
        });
      }

      for (final scenario in ['direct', 'saved', 'duplicate']) {
        test('history append keeps order and bounds ID visits $scenario', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final saved = scenario == 'saved';
          final duplicate = scenario == 'duplicate';
          final chat = saved ? me : bob.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final now = DateTime.now().toUtc().subtract(const Duration(minutes: 5));
          final probes = [
            for (var i = 0; i < 1000; i++)
              _HistoryReadProbe(
                id: 'existing-$i',
                senderDeviceId: me,
                recipientDeviceId: chat,
                createdAt: now,
              ),
          ];
          ChatMessage row(String id, String body) => ChatMessage(
            id: id,
            conversationId: 'existing',
            senderDeviceId: saved ? peer : chat,
            recipientDeviceId: saved ? peer : me,
            body: body,
            outbound: saved,
            state: DeliveryState.delivered,
            createdAt: now.subtract(const Duration(seconds: 1)),
          );
          final prior = [
            ...probes,
            if (!saved) row('unread', 'still unread').copyWith(receivedAt: now),
          ];
          await alice.flushPendingChanges();
          vault._snapshot = vault._snapshot.copyWith(conversations: [
            ConversationRecord(
              id: 'existing',
              kind: ConversationKind.direct,
              peerDeviceId: chat,
              messages: prior,
              draft: 'unchanged',
              pinned: true,
            ),
          ]);
          await alice.initialize();
          alice.forgetHistoryAsksForTesting();
          alice.askHistoryForTesting(peer);
          final unread = alice.unreadCountFor(chat);
          expect(unread, saved ? 0 : 1);
          final beforeRevision = alice.conversationRevision.value;
          final beforeDigest = alice.chatDigestsForTesting();
          final count = duplicate ? 2 : 48;
          for (final probe in probes) {
            probe.reads = 0;
          }
          await phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'history_page',
              'chat': saved ? 'saved' : chat,
              'messages': [
                jsonEncode(row('existing-1', 'do not replace').toJson()),
                for (var i = 0; i < count; i++)
                  jsonEncode(row('page-$i', 'item $i').toJson()),
                if (duplicate) jsonEncode(row('page-0', 'last copy').toJson()),
              ],
              'more': false,
            },
            {
              'type': 'reach',
              'heard': {'append-sentinel': 123},
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['append-sentinel'] == 123 &&
                alice.conversationRevision.value > beforeRevision;
          }, reason: 'page not applied');
          final visits = probes.fold<int>(0, (n, row) => n + row.reads);
          await alice.flushPendingChanges();
          final current = vault._snapshot.conversations.firstWhere(
            (c) => c.peerDeviceId == chat,
          );
          expect(prior, hasLength(saved ? 1000 : 1001));
          expect(current.pinned, isTrue);
          expect(current.draft, 'unchanged');
          expect(current.messages[1].body, 'retained');
          expect(current.messages.length, prior.length + count);
          expect(current.messages.skip(prior.length).map((m) => m.body),
              duplicate ? ['item 1', 'last copy'] : [
                for (var i = 0; i < count; i++) 'item $i',
              ]);
          expect(current.messages.last.receivedAt, now.subtract(const Duration(seconds: 1)));
          expect(alice.unreadCountFor(chat), unread);
          expect(identical(alice.chatDigestsForTesting(), beforeDigest), isFalse);
          if (!duplicate) expect(visits, lessThan(12000));
        });
      }

      for (final change in ['reload', 'revoke', 'revoke and reload']) {
        test('live sync after decrypt and $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, _, _, _) = await linkedPair(
            aliceVault: vault,
          );
          final me = alice.identity!.deviceId;
          final chat = bob.identity!.deviceId;
          final peer = phone.identity!;
          final crypto = CryptoService(identityProvider: () => peer);
          final target = phone.ownDevices.singleWhere((d) => d.deviceId == me);
          await alice.flushPendingChanges();
          final snapshot = vault._snapshot.toJson();

          const all = ['saved', 'sent', 'rx'];
          final kinds = change == 'revoke' ? ['saved'] : all;
          Future<void> deliver(String batch) async {
            final envelope = await crypto.encryptPayloadEnvelope(
              kind: 'account_sync',
              messageId: 'live-$batch',
              conversationId: crypto.conversationIdFor(me),
              senderAccountId: peer.accountId,
              senderDeviceId: peer.deviceId,
              recipientDeviceId: me,
              contact: target,
              plaintext: jsonEncode({
                'events': [
                  for (final kind in kinds)
                    {
                      'type': kind == 'rx' ? 'rx' : 'sent',
                      'chat': kind == 'saved' ? 'saved' : chat,
                      'id': '$batch-$kind',
                      'payload': kind,
                    },
                ],
              }),
            );
            await alice.processEnvelopesForTesting([
              envelope,
            ], failOnProcessingError: true);
          }

          var interrupted = false;
          alice.afterOwnSyncDecryptionForTesting = (type) async {
            if (type != 'sent') return;
            alice.afterOwnSyncDecryptionForTesting = null;
            if (change != 'reload') {
              await alice.revokeAccountDevice(peer.deviceId);
              expect(alice.accountDevices!.deviceFor(peer.deviceId), isNull);
            }
            if (change != 'revoke') {
              vault._snapshot = VaultSnapshot.fromJson(snapshot);
              await alice.initialize();
              expect(alice.accountDevices!.deviceFor(peer.deviceId), isNotNull);
            }
            interrupted = true;
          };
          await deliver('pending');
          expect(interrupted, isTrue);
          List<String> rows(String batch) => [
            for (final kind in kinds)
              if (alice
                  .messagesFor(kind == 'saved' ? me : chat)
                  .any((m) => m.id == '$batch-$kind'))
                kind,
          ];
          expect(rows('pending'), change == 'reload' ? all : isEmpty);
          if (change != 'revoke') {
            await deliver('fresh');
            expect(rows('fresh'), all);
          }
        });
      }

      for (final change in ['same profile', 'revoke then restore']) {
        test('history dispatch after decrypt and $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          await alice.flushPendingChanges();
          final snapshot = vault._snapshot.toJson();
          final decrypt = Completer<void>();
          final release = Completer<void>();
          alice.afterOwnSyncDecryptionForTesting = (type) async {
            if (type == 'history_req') {
              alice.afterOwnSyncDecryptionForTesting = null;
              decrypt.complete();
              await release.future;
            }
          };
          Future<void> send(String id) =>
              phone.sendAccountSyncBatchForTesting(me, [
                {
                  'type': 'history_req',
                  'chats': [{'chat': 'saved'}],
                },
                {
                  'type': 'reach',
                  'heard': {id: 123},
                },
              ]);
          Future<void> received(String id) => _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?[id] == 123;
          }, reason: 'control after $id not processed');
          late int before;
          final dispatched = syncDispatch(alice, 'history_req');
          final pending = send('old');
          try {
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return decrypt.isCompleted;
            }, reason: 'no held history request');
            if (change == 'revoke then restore') {
              await alice.revokeAccountDevice(peer);
              expect(alice.accountDevices!.deviceFor(peer), isNull);
            }
            vault._snapshot = VaultSnapshot.fromJson(snapshot);
            await alice.initialize();
            expect(alice.accountDevices!.deviceFor(peer), isNotNull);
            before = alice.historyPagesServedForTesting(peer);
          } finally {
            release.complete();
          }
          await pending;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'initial history dispatch did not finish');
          expect(
            alice.ownReachForTesting(peer)?['old'],
            change == 'same profile' ? 123 : null,
          );
          final count = alice.historyPagesServedForTesting(peer);
          expect(count - before, change == 'same profile' ? 1 : 0);
          await send('fresh');
          await received('fresh');
          expect(alice.historyPagesServedForTesting(peer), count + 1);
        });
      }

      for (final revoke in [false, true]) {
        test('history dispatch after mixed wait revoke=$revoke', () async {
          final root = await Directory.systemTemp.createTemp('history-wait-');
          addTearDown(() => root.delete(recursive: true));
          Future<void> Function()? duringWait;
          final (alice, _, phone, network, relay, _) = await linkedPair(
            aliceAttachmentRoot: () async => root,
            aliceStorageCapacity: (_) async {
              final action = duringWait;
              duringWait = null;
              await action?.call();
              return const StorageCapacity(
                freeBytes: 100 * 1024 * 1024 * 1024,
                totalBytes: 200 * 1024 * 1024 * 1024,
              );
            },
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final now = DateTime.now().toUtc();
          final file = AttachmentDescriptor(
            id: 'history-wait-file',
            fileName: 'test.jpg',
            mimeType: 'image/jpeg',
            sizeBytes: 3,
            chunkSize: 128 * 1024,
            chunkCount: 1,
            chunkHashes: const [],
            fileHashBase64: base64Encode(List<int>.filled(32, 7)),
            encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
            noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
            createdAt: now,
          );
          final note = ChatMessage(
            id: 'after-wait-note',
            conversationId: 'history',
            senderDeviceId: peer,
            recipientDeviceId: peer,
            body: 'Saved after wait',
            outbound: true,
            state: DeliveryState.delivered,
            createdAt: now,
          );
          var waited = false;
          final dispatched = syncDispatch(alice, 'sent');
          alice.forgetHistoryAsksForTesting();
          alice.askHistoryForTesting(peer);
          duringWait = () async {
            if (revoke) await alice.revokeAccountDevice(peer);
            waited = true;
          };
          await phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'sent',
              'chat': 'saved',
              'id': 'before-wait',
              'payload': 'file',
              'attachment': {'descriptor': file.toJson()},
            },
            {
              'type': 'sent',
              'chat': me,
              'id': 'live-after-wait',
              'payload': 'Saved after wait',
            },
            {
              'type': 'history_page',
              'chat': 'saved',
              'messages': [jsonEncode(note.toJson())],
              'more': false,
            },
            {
              'type': 'reach',
              'heard': {'history-sentinel': 123},
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'mixed history dispatch did not finish');
          expect(
            alice.ownReachForTesting(peer)?['history-sentinel'],
            revoke ? null : 123,
          );
          expect(waited, isTrue);
          expect(alice.accountDevices!.deviceFor(peer) == null, revoke);
          final rows = alice.messagesFor(me);
          expect(rows.any((m) => m.id == 'before-wait'), isTrue);
          expect(rows.any((m) => m.id == 'live-after-wait'), !revoke);
          expect(rows.any((m) => m.id == note.id), !revoke);
        });
      }

      for (final scenario in ['large direct', 'saved', 'route loss', 'default limit']) {
      test(
        scenario == 'default limit'
            ? 'mixed bundle leaves a 31 MiB photo manual at the default private limit'
            : 'mixed bundle rechecks preference after an attachment wait $scenario',
        () async {
          final saved = scenario == 'saved';
          final routeLoss = scenario == 'route loss';
          final manual = scenario == 'default limit';
          final largePhoto = routeLoss || manual;
          const photoBytes = 31 * 1024 * 1024;
          final root = await Directory.systemTemp.createTemp('category-wait-');
          addTearDown(() async {
            if (await root.exists()) await root.delete(recursive: true);
          });
          MessengerController? receiver;
          var armed = false;
          var changed = false;
          var stopped = false;
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
            aliceAttachmentRoot: () async => root,
            aliceStorageCapacity: (_) async {
              if (armed) {
                armed = false;
                final prefs = receiver!.identity!.connectivity;
                await receiver.updateGlobalConnectivity(routeLoss
                    ? prefs.copyWith(lanEnabled: false, onlineEnabled: false)
                    : prefs.copyWith(ownDeviceSync: OwnDeviceSyncPrefs.forMode(
                        OwnDeviceSyncMode.independent)));
                changed = true;
              }
              return const StorageCapacity(
                freeBytes: 100 * 1024 * 1024 * 1024,
                totalBytes: 200 * 1024 * 1024 * 1024,
              );
            },
          );
          receiver = alice;
          if (largePhoto) {
            // The legacy high preset alone cannot override the private photo
            // limit. Only the route-loss case should start preparing bytes.
            await alice.updateGlobalConnectivity(alice.identity!.connectivity.copyWith(
              autoDownloadPreset: AutoDownloadPreset.high,
            ));
            if (routeLoss) {
              await alice.updateAutomaticDownloads(
                alice.identity!.connectivity.automaticDownloads!.withLimit(
                  DownloadCategory.photo,
                  photoBytes,
                  group: false,
                ),
              );
            }
          }
          final aliceId = alice.identity!.deviceId;
          final bobId = bob.identity!.deviceId;
          final chat = saved ? aliceId : bobId;
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final haveBefore = alice.queuedSyncForTesting('have_q', phone.identity!.deviceId);
          final file = AttachmentDescriptor(
            id: 'category-wait-file',
            fileName: 'test.jpg',
            mimeType: 'image/jpeg',
            sizeBytes: saved ? 3 : largePhoto ? photoBytes : 512 * 1024,
            chunkSize: largePhoto ? 1024 * 1024 : 128 * 1024,
            chunkCount: saved ? 1 : largePhoto ? 31 : 4,
            chunkHashes: const [],
            fileHashBase64: base64Encode(List<int>.filled(32, 7)),
            encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
            noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
            createdAt: DateTime.now().toUtc(),
          );
          armed = true;
          final dispatched = syncDispatch(alice, saved ? 'sent' : 'rx');
          await phone.sendAccountSyncBatchForTesting(aliceId, [
            {
              'type': saved ? 'sent' : 'rx',
              'chat': chat,
              if (!saved) 'from': bobId,
              'id': 'before-wait',
              'payload': 'file',
              'attachment': {'descriptor': file.toJson()},
            },
            {
              'type': 'sent',
              'chat': chat,
              'id': 'after-wait',
              'payload': 'must not import',
            },
            {
              'type': 'reach',
              'heard': {'wait-sentinel': 123},
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'mixed bundle did not finish');
          expect(
            alice.ownReachForTesting(phone.identity!.deviceId)?['wait-sentinel'],
            routeLoss || manual ? 123 : null,
          );
          expect(
            alice.messagesFor(chat).any((m) => m.id == 'before-wait'),
            isTrue,
          );
          if (manual) {
            expect(armed, isTrue, reason: 'manual admission must skip storage preparation');
            expect(changed, isFalse);
          } else {
            expect(
              changed,
              isTrue,
              reason: 'attachment preparation must perform the policy change',
            );
          }
          expect(
            network.envelopes.where((e) => e.kind == 'attachment_chunk_request' && e.senderDeviceId == aliceId),
            isEmpty,
          );
          expect(alice.queuedSyncForTesting('have_q', phone.identity!.deviceId), haveBefore);
          expect(
            alice.attachmentAwaitingAcceptance('category-wait-file'),
            isTrue,
            reason: manual ? 'manual admission must wait for consent' :
                'opt-out during preparation must stop automatic handoff',
          );
          expect(
            alice.messagesFor(chat).any((m) => m.id == 'after-wait'),
            largePhoto ? isTrue : isFalse,
          );
          await alice.retryUnacknowledgedMessagesNow();
          expect(alice.queuedSyncForTesting('have_q', phone.identity!.deviceId), haveBefore);
          await alice.flushPendingChanges();
          final session = vault._snapshot.transferSessions.singleWhere((s) => s.id == file.id);
          expect(session.relativePath, isEmpty);
          expect(session.state, TransferState.pending);
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          final again = await _createController(
            relayClient: relay, displayName: 'Alice', vaultStore: vault,
            createIdentity: false, transportRegistryFactory: network.registry,
            attachmentRootProvider: () async => root,
          );
          addTearDown(() async { again.dispose(); await again.flushPendingChanges(); });
          expect(again.attachmentAwaitingAcceptance(file.id), isTrue);
          expect(vault._snapshot.transferSessions.singleWhere((s) => s.id == file.id).relativePath, isEmpty);
        },
      );
      }

      for (final (optOut, seed) in [(true, true), (false, true), (false, false)]) {
      test(
        optOut ? 'opt-out during preparation preserves an existing partial file' :
          seed ? 'authorized collision preserves an existing partial file' :
          'authorized fresh linked attachment is accepted',
        () async {
          final root = await Directory.systemTemp.createTemp('category-wait-');
          addTearDown(() async {
            if (await root.exists()) await root.delete(recursive: true);
          });
          MessengerController? receiver;
          var armed = false;
          var changed = false;
          var duplicateChecked = false;
          String? senderId;
          String? sourceChat;
          final (alice, bob, phone, _, _, _) = await linkedPair(
            aliceAttachmentRoot: () async => root,
            aliceStorageCapacity: (_) async {
              if (armed && optOut) {
                armed = false;
                await receiver!.updateGlobalConnectivity(
                  receiver.identity!.connectivity.copyWith(
                    ownDeviceSync: OwnDeviceSyncPrefs.forMode(
                      OwnDeviceSyncMode.independent,
                    ),
                  ),
                );
                changed = true;
              }
              if (armed && !optOut && !seed) {
                armed = false;
                await receiver!.fetchOwnAttachmentForTesting(
                  senderId!, sourceChat!, 'before-wait', detailsOnly: true,
                );
                expect(receiver.attachmentAwaitingAcceptance('category-wait-file'), isFalse);
                duplicateChecked = true;
              }
              return const StorageCapacity(
                freeBytes: 100 * 1024 * 1024 * 1024,
                totalBytes: 200 * 1024 * 1024 * 1024,
              );
            },
          );
          receiver = alice;
          final aliceId = alice.identity!.deviceId;
          final bobId = bob.identity!.deviceId;
          senderId = phone.identity!.deviceId;
          sourceChat = bobId;
          final file = AttachmentDescriptor(
            id: 'category-wait-file',
            fileName: 'test.jpg',
            mimeType: 'image/jpeg',
            sizeBytes: 3,
            chunkSize: 128 * 1024,
            chunkCount: 1,
            chunkHashes: const [],
            fileHashBase64: base64Encode(List<int>.filled(32, 7)),
            encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
            noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
            createdAt: DateTime.now().toUtc(),
          );
          final existing = File(p.join(root.path, 'partial', '${attachmentStorageKey(file.id)}.part'));
          await existing.parent.create(recursive: true);
          if (seed) await existing.writeAsBytes([1, 2, 3, 4, 5]);
          armed = true;
          final dispatched = syncDispatch(alice, 'rx');
          await phone.sendAccountSyncBatchForTesting(aliceId, [
            {
              'type': 'rx',
              'chat': bobId,
              'from': bobId,
              'id': 'before-wait',
              'payload': 'file',
              'attachment': {'descriptor': file.toJson()},
            },
            {
              'type': 'sent',
              'chat': bobId,
              'id': 'after-wait',
              'payload': 'must not import',
            },
            {
              'type': 'reach',
              'heard': {'wait-sentinel': 123},
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'mixed bundle did not finish');
          expect(
            alice.ownReachForTesting(phone.identity!.deviceId)?['wait-sentinel'],
            optOut ? null : 123,
          );
          expect(
            alice.messagesFor(bobId).any((m) => m.id == 'before-wait'),
            isTrue,
          );
          expect(changed, optOut);
          if (!optOut && !seed) expect(duplicateChecked, isTrue);
          expect(await existing.readAsBytes(), seed ? [1, 2, 3, 4, 5] : [0, 0, 0]);
          expect(alice.attachmentAwaitingAcceptance(file.id), seed);
          if (seed) {
            // An explicit choice authorizes a transfer, never truncation
            // of a partial which belongs to a different journal.
            await alice.acceptIncomingAttachment(file.id);
            expect(alice.attachmentAwaitingAcceptance(file.id), isTrue);
            expect(await existing.readAsBytes(), [1, 2, 3, 4, 5]);
            if (!optOut) {
              await existing.rename('${existing.path}.preserved');
              await alice.acceptIncomingAttachment(file.id);
              expect(alice.attachmentAwaitingAcceptance(file.id), isFalse);
              expect(await existing.readAsBytes(), [0, 0, 0]);
            }
          }
          expect(
            alice.messagesFor(bobId).any((m) => m.id == 'after-wait'),
            optOut ? isFalse : isTrue,
          );
        },
      );
      }

      Future<void> outboundPrefs(
        MessengerController sender,
        OwnDeviceSyncPrefs prefs,
      ) => sender.updateGlobalConnectivity(
        sender.identity!.connectivity.copyWith(ownDeviceSync: prefs),
      );

      for (final disabled in [SyncCategory.messages, SyncCategory.saved]) {
        test(
          'outbound opt-out for ${disabled.name} applies before paused queueing',
          () async {
            final (alice, bob, phone, network, relay, advance) =
                await linkedPair();
            final bobId = bob.identity!.deviceId;
            final device = phone.identity!.deviceId;
            final messages = disabled != SyncCategory.messages;
            // Only the laptop receives Bob's copy.
            network.blockedPairs.add((
              bob.identity!.irohEndpointId!,
              phone.identity!.irohEndpointId!,
            ));
            relay.shouldFailStore = (_, _, _, to, envelope) =>
                to == device && envelope.senderDeviceId == bobId;
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
            await outboundPrefs(
              alice,
              OwnDeviceSyncPrefs.legacy.withCategory(disabled, SyncAmount.off),
            );
            await alice.sendMessage(
              contact: alice.contacts.single,
              body: 'direct note',
            );
            await alice.sendMessage(
              contact: alice.savedMessagesContact!,
              body: 'saved note',
            );
            await bob.sendMessage(
              contact: bob.contacts.single,
              body: 'from Bob',
            );
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              unawaited(bob.pollNow());
              return alice
                      .messagesFor(bobId)
                      .any((m) => m.body == 'from Bob') &&
                  bob
                      .messagesFor(alice.identity!.deviceId)
                      .any((m) => m.body == 'direct note');
            }, reason: 'ordinary direct delivery must continue');
            expect(
              alice.messagesFor(alice.identity!.deviceId).single.body,
              'saved note',
            );
            expect(alice.queuedSyncForTesting('sent', device), 1);
            expect(alice.queuedSyncForTesting('rx', device), messages ? 1 : 0);
            advance(const Duration(minutes: 1));
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
            await _waitForIroh(() {
              unawaited(phone.pollNow());
              return alice.queuedSyncForTesting('sent', device) == 0 &&
                  alice.queuedSyncForTesting('rx', device) == 0 &&
                  (messages
                      ? phone.messagesFor(bobId).length == 2
                      : phone.messagesFor(device).length == 1);
            }, reason: 'the permitted category must still flush');
            expect(
              phone.messagesFor(device).map((m) => m.body),
              messages ? isEmpty : ['saved note'],
            );
            expect(
              phone.messagesFor(bobId).map((m) => m.body),
              messages ? unorderedEquals(['from Bob', 'direct note']) : isEmpty,
            );
          },
        );
      }

      for (final saved in [true, false]) {
        test(
          'explicit deletion cancels only matching paused sent event, saved=$saved',
          () async {
            final (alice, bob, phone, _, _, _) = await linkedPair();
            final device = phone.identity!.deviceId;
            final local = alice.savedMessagesContact!;
            final direct = alice.contacts.single;
            final target = saved ? local : direct;
            final other = saved ? direct : local;
            const id = 'same-id';
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
            for (final chat in [target, other]) {
              await alice.sendMessage(
                contact: chat,
                body: 'same text',
                outgoingMessageId: id,
              );
            }
            await alice.sendMessage(contact: target, body: 'survives');
            expect(alice.queuedSyncForTesting('sent', device), 3);
            await alice.deleteMessage(contact: target, messageId: id);
            final events = alice.queuedSyncEventsForTesting('sent', device);
            expect(events.where((e) => e['id'] == id).map((e) => e['chat']), [
              saved ? bob.identity!.deviceId : 'saved',
            ]);
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
            await alice.retryUnacknowledgedMessagesNow();
            final removed = saved ? device : bob.identity!.deviceId;
            final kept = saved ? bob.identity!.deviceId : device;
            await _waitForIroh(() {
              unawaited(phone.pollNow());
              return phone.messagesFor(kept).any((m) => m.id == id) &&
                  phone.messagesFor(removed).any((m) => m.body == 'survives');
            });
            expect(phone.messagesFor(removed).any((m) => m.id == id), isFalse);
          },
        );
      }

      test('explicit deletion keeps nonmatching queued originals', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        final target = alice.savedMessagesContact!;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        for (final body in ['older', 'replacement']) {
          await alice.sendMessage(
            contact: target,
            body: body,
            outgoingMessageId: 'reuse',
          );
        }
        await alice.deleteMessage(contact: target, messageId: 'reuse');
        final events = alice.queuedSyncEventsForTesting(
          'sent',
          phone.identity!.deviceId,
        );
        expect(events.map((e) => e['payload']), ['older']);
      });

      for (final change in ['keep', 'delete', 'new profile', 'saturated']) {
        test(
          'explicit deletion while sent encryption waits, $change',
          () async {
            final (alice, _, phone, _, _, _) = await linkedPair();
            final device = phone.identity!.deviceId;
            final target = alice.savedMessagesContact!;
            final entered = Completer<void>();
            final release = Completer<void>();
            addTearDown(() {
              if (!release.isCompleted) release.complete();
            });
            alice.sentTrackingLimitForTesting = 1;
            alice.afterSentEncryptionForTesting = () async {
              entered.complete();
              await release.future;
            };
            const id = 'in-flight-note';
            await alice.sendMessage(
              contact: target,
              body: 'pending',
              outgoingMessageId: id,
            );
            await entered.future.timeout(const Duration(seconds: 5));
            expect(alice.queuedSyncForTesting('sent', device), 0);
            expect(alice.encryptingSentForTesting, 1);
            alice.afterSentEncryptionForTesting = null;
            if (change == 'new profile') {
              await alice.resetIdentity();
              await alice.createIdentity(displayName: 'Fresh profile');
              expect(alice.encryptingSentForTesting, 0);
              await alice.sendMessage(
                contact: alice.savedMessagesContact!,
                body: 'replacement',
                outgoingMessageId: id,
              );
            } else if (change == 'delete' || change == 'saturated') {
              if (change == 'saturated') {
                await alice.sendMessage(contact: target, body: 'second');
                await _waitForIroh(() {
                  unawaited(phone.pollNow());
                  return phone
                      .messagesFor(device)
                      .any((m) => m.body == 'second');
                }, reason: 'untracked envelope missing');
                expect(alice.encryptingSentForTesting, 1);
              }
              await alice.deleteMessage(contact: target, messageId: id);
              expect(alice.encryptingSentForTesting, 0);
            }
            release.complete();
            await _waitForIroh(() => alice.encryptingSentForTesting == 0);
            if (change == 'delete' || change == 'saturated') {
              await alice.sendMessage(contact: target, body: 'after release');
              await _waitForIroh(() {
                unawaited(phone.pollNow());
                return phone
                    .messagesFor(device)
                    .any((m) => m.body == 'after release');
              });
            }
            if (change == 'keep') {
              await _waitForIroh(() {
                unawaited(phone.pollNow());
                return phone.messagesFor(device).any((m) => m.id == id);
              });
            }
            await phone.pollNow();
            expect(
              phone.messagesFor(device).any((m) => m.id == id),
              change == 'keep',
            );
            if (change == 'new profile') {
              expect(
                alice.messagesFor(alice.identity!.deviceId).single.body,
                'replacement',
              );
            }
          },
        );
      }

      test('explicit deletion retires accepted sent replay only', () async {
        final (alice, _, phone, _, _, _) = await linkedPair(useRatchet: true);
        final target = alice.savedMessagesContact!;
        final device = phone.identity!.deviceId;
        await alice.sendMessage(contact: target, body: 'accepted');
        final id = alice.messagesFor(target.deviceId).single.id;
        await alice.sendMessage(contact: target, body: 'unrelated');
        await _waitForIroh(
          () => alice.recentSentForTesting(device).length == 2,
          reason: 'recent cache missing',
        );
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.messagesFor(device).length == 2;
        }, reason: 'peer missing');
        await alice.deleteMessage(contact: target, messageId: id);
        expect(alice.recentSentForTesting(device), [
          alice.messagesFor(target.deviceId).single.id,
        ]);
        expect(phone.messagesFor(device).any((m) => m.id == id), isTrue);
      });

      test('explicit deletion persists cancellation across restart', () async {
        final vault = _MemoryVaultStore();
        var stopped = false;
        final (alice, _, phone, network, relay, _) = await linkedPair(
          aliceVault: vault,
          aliceStopped: () => stopped,
        );
        final device = phone.identity!.deviceId;
        final target = alice.savedMessagesContact!;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(contact: target, body: 'deleted');
        final id = alice.messagesFor(target.deviceId).single.id;
        await alice.sendMessage(contact: target, body: 'unrelated');
        await alice.deleteMessage(contact: target, messageId: id);
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
        final again = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: vault,
          createIdentity: false,
          transportRegistryFactory: network.registry,
        );
        addTearDown(() async {
          again.dispose();
          await again.flushPendingChanges();
        });
        expect(
          again.queuedSyncEventsForTesting('sent', device).single['payload'],
          'unrelated',
        );
        await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await again.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() => phone.messagesFor(device).isNotEmpty);
        expect(phone.messagesFor(device).single.body, 'unrelated');
      });

      for (final action in [
        'keep',
        'sender delete',
        'local delete',
        'contact replaced',
        'reset starts',
      ]) {
        test('direct pass-on after $action', () async {
          final bridge = action == 'reset starts' ? _HeldResetBridge() : null;
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceBridge: bridge,
          );
          final device = phone.identity!.deviceId;
          final bobId = bob.identity!.deviceId;
          final aliceId = alice.identity!.deviceId;
          // Bob reaches Alice, never her other device.
          network.blockedPairs.add((
            bob.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, to, envelope) =>
              to == device && envelope.senderDeviceId == bobId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          const id = 'shared-id';
          await bob.sendMessage(
            contact: bob.contacts.single,
            body: 'pass on',
            outgoingMessageId: id,
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.queuedSyncForTesting('rx', device) == 1;
          });
          expect(phone.messagesFor(bobId), isEmpty);
          expect(alice.messagesFor(bobId).single.body, 'pass on');
          await alice.sendMessage(
            contact: alice.savedMessagesContact!,
            body: 'other chat',
            outgoingMessageId: id,
          );
          var replaced = false;
          if (action == 'contact replaced') {
            alice.afterDeleteDecryptionForTesting = () async {
              final original = alice.contacts.single;
              await alice.updateContactProfile(
                deviceId: bobId,
                alias: 'Changed alias',
                bio: '',
              );
              replaced = !identical(original, alice.contacts.single);
            };
          }
          Future<void>? reset;
          if (bridge != null) {
            final entered = bridge.started = Completer<void>();
            final release = bridge.release = Completer<void>();
            addTearDown(() async {
              if (!release.isCompleted) release.complete();
              await reset;
            });
            alice.afterDeleteDecryptionForTesting = () async {
              reset = alice.resetIdentity();
              await entered.future.timeout(const Duration(seconds: 1));
            };
          }
          if (action == 'sender delete' ||
              action == 'contact replaced' ||
              bridge != null) {
            await bob.deleteMessage(
              contact: bob.contacts.single,
              messageId: id,
            );
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return !alice.messagesFor(bobId).any((m) => m.id == id);
            });
          } else if (action == 'local delete') {
            await alice.deleteMessage(
              contact: alice.contacts.single,
              messageId: id,
            );
          }
          expect(
            alice.queuedSyncForTesting('rx', device),
            action == 'sender delete' ? 0 : 1,
          );
          expect(alice.queuedSyncForTesting('sent', device), 1);
          expect(alice.messagesFor(aliceId).single.body, 'other chat');
          if (bridge != null) {
            expect(bridge.started!.isCompleted, isTrue);
            expect(alice.identity!.deviceId, aliceId);
            await alice.deleteMessage(
              contact: alice.savedMessagesContact!,
              messageId: id,
            );
            expect(alice.queuedSyncForTesting('sent', device), 1);
            return;
          }
          if (action == 'contact replaced') {
            // The old authority cannot cancel a different record's work.
            expect(replaced, isTrue);
            return;
          }
          advance(const Duration(minutes: 1));
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await alice.retryUnacknowledgedMessagesNow();
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return phone
                    .messagesFor(device)
                    .any((m) => m.body == 'other chat') &&
                (action == 'sender delete' ||
                    phone.messagesFor(bobId).any((m) => m.body == 'pass on'));
          });
          await phone.pollNow();
          expect(
            phone.messagesFor(bobId).any((m) => m.id == id),
            action != 'sender delete',
          );
        });
      }

      for (final scenario in [
        'recent',
        'old',
        'receiver off',
        'restore',
        'edit then delete',
        'same ID',
        'sender off',
      ]) {
        test('paused Saved intent follows edit, $scenario', () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final device = phone.identity!.deviceId;
          final target = alice.savedMessagesContact!;
          final disabled = OwnDeviceSyncPrefs.legacy.withCategory(
            SyncCategory.saved,
            SyncAmount.off,
          );
          if (scenario == 'receiver off') await outboundPrefs(phone, disabled);
          if (scenario == 'old') {
            await alice.setOwnDeviceTouchDays(30);
            await phone.setOwnDeviceTouchDays(30);
          }
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          const id = 'same-note';
          await alice.sendMessage(
            contact: target,
            body: 'old note',
            outgoingMessageId: id,
          );
          if (scenario == 'same ID') {
            await alice.sendMessage(
              contact: alice.contacts.single,
              body: 'old note',
              outgoingMessageId: id,
            );
          }
          if (scenario == 'old') {
            advance(const Duration(days: 8));
          }
          if (scenario == 'sender off') await outboundPrefs(alice, disabled);
          PendingAckDelivery original(MessengerController c) =>
              c.pendingAckDeliveriesForTesting.singleWhere(
                (e) =>
                    e.targetDeviceId == device &&
                    (e.payload?.plaintext.contains(
                          '"type":"sent","chat":"saved"',
                        ) ??
                        false),
              );
          final before = original(alice);
          expect(before.attempts, 0);
          var sender = alice;
          final saved = sender.savedMessagesContact!;
          if (scenario == 'recent') {
            await sender.editMessage(
              contact: saved,
              messageId: id,
              body: 'old note',
            );
            expect(
              original(sender).acknowledgedMessageId,
              before.acknowledgedMessageId,
            );
          }
          for (final body in ['first edit', 'last edit']) {
            final previous = original(sender);
            await sender.editMessage(contact: saved, messageId: id, body: body);
            final after = original(sender);
            if (scenario == 'sender off') {
              expect(after.payload!.plaintext, before.payload!.plaintext);
              expect(after.acknowledgedMessageId, before.acknowledgedMessageId);
              return;
            }
            expect(after.payload!.createdAt, before.payload!.createdAt);
            expect(after.lastAttemptedAt, before.lastAttemptedAt);
            expect(after.attempts, 0);
            expect(after.payload!.messageId, after.acknowledgedMessageId);
            expect(
              after.acknowledgedMessageId,
              isNot(previous.acknowledgedMessageId),
            );
            final queued = sender.queuedSyncEventsForTesting('sent', device);
            expect(
              queued.singleWhere((e) => e['chat'] == 'saved')['payload'],
              body,
            );
            if (scenario == 'same ID') {
              expect(
                queued.singleWhere(
                  (e) => e['chat'] == bob.identity!.deviceId,
                )['payload'],
                'old note',
              );
            }
          }
          if (scenario == 'restore') {
            await alice.flushPendingChanges();
            alice.dispose();
            stopped = true;
            await alice.flushPendingChanges();
            vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
            sender = await _createController(
              relayClient: relay,
              displayName: 'Alice',
              vaultStore: vault,
              createIdentity: false,
              transportRegistryFactory: network.registry,
            );
            addTearDown(() async {
              sender.dispose();
              await sender.flushPendingChanges();
            });
          }
          expect(phone.messagesFor(device), isEmpty);
          if (scenario == 'edit then delete') {
            await sender.deleteMessage(contact: saved, messageId: id);
            expect(sender.queuedSyncForTesting('sent', device), 0);
            await sender.sendMessage(contact: saved, body: 'barrier');
          }
          final attempted = <String>[];
          sender.onOwnSyncRetrySendForTesting = (event) {
            if (event?['type'] == 'sent' && event?['chat'] == 'saved') {
              attempted.add(event!['payload'] as String);
            }
          };
          await sender.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await sender.retryUnacknowledgedMessagesNow();
          final expected = scenario == 'edit then delete'
              ? 'barrier'
              : 'last edit';
          expect(attempted, contains(expected));
          expect(attempted, isNot(contains('old note')));
          if (scenario != 'receiver off') {
            await _waitForIroh(() {
              unawaited(phone.pollNow());
              unawaited(sender.pollNow());
              return phone.messagesFor(device).any((m) => m.body == expected);
            });
          }
          await phone.pollNow();
          expect(
            phone.messagesFor(device).any((m) => m.body == 'old note'),
            isFalse,
          );
          if (scenario == 'receiver off') {
            expect(phone.messagesFor(device), isEmpty);
          }
        });
      }

      test('paused Saved edit only rewrites unambiguous text', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        final device = phone.identity!.deviceId;
        final target = alice.savedMessagesContact!;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        const structured =
            '{"version":2,"body":"inner","replyToMessageId":"other"}';
        const plain = '{"version":1,"body":"ordinary text"}';
        const cases = [
          ('same', plain, plain, plain),
          ('ordinary', 'note', plain, plain),
          ('reply', 'note', structured, 'note'),
          ('old reply', structured, 'edited', structured),
          ('invalid', 'note', '{"broken":', 'note'),
          ('bad wrapper', 'note', '{"version":2,"body":5}', 'note'),
        ];
        for (final (id, before, edit, expected) in cases) {
          await alice.sendMessage(
            contact: target,
            body: before,
            outgoingMessageId: id,
          );
          PendingAckDelivery queued() =>
              alice.pendingAckDeliveriesForTesting.singleWhere(
                (entry) =>
                    entry.targetDeviceId == device &&
                    entry.payload?.plaintext.contains('"id":"$id"') == true,
              );
          final first = queued();
          await alice.editMessage(contact: target, messageId: id, body: edit);
          expect(
            alice
                .messagesFor(target.deviceId)
                .singleWhere((m) => m.id == id)
                .body,
            edit,
          );
          expect(
            alice
                .queuedSyncEventsForTesting('sent', device)
                .singleWhere((event) => event['id'] == id)['payload'],
            expected,
            reason: id,
          );
          expect(identical(queued(), first), expected == before, reason: id);
        }
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await alice.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone
              .messagesFor(device)
              .any((m) => m.id == 'ordinary' && m.body == plain);
        });
      });

      test('paused Saved edit preserves a full sibling queue', () async {
        final vault = _MemoryVaultStore();
        var stopped = false;
        final (alice, _, phone, network, relay, _) = await linkedPair(
          aliceVault: vault,
          aliceStopped: () => stopped,
        );
        final device = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(
          contact: alice.savedMessagesContact!,
          body: 'seed',
        );
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        final seed = vault._snapshot.pendingAckDeliveries.singleWhere(
          (e) =>
              e.targetDeviceId == device &&
              (e.payload?.plaintext.contains('"type":"sent"') ?? false),
        );
        vault._snapshot = vault._snapshot.copyWith(
          pendingAckDeliveries: [
            for (var i = 0; i < 499; i++)
              PendingAckDelivery(
                targetDeviceId: device,
                acknowledgedMessageId: 'prior-$i',
                conversationId: seed.conversationId,
                kind: seed.kind,
                lastAttemptedAt: seed.lastAttemptedAt,
                attempts: 0,
                payload: QueuedEnvelopePayload(
                  kind: 'account_sync',
                  messageId: 'prior-$i',
                  conversationId: seed.conversationId,
                  plaintext: jsonEncode({
                    'events': [
                      {'type': 'state', 'id': 'prior-$i', 'chat': 'saved'},
                    ],
                  }),
                  createdAt: seed.payload!.createdAt,
                ),
              ),
          ],
        );
        final sender = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: vault,
          createIdentity: false,
          transportRegistryFactory: network.registry,
        );
        addTearDown(() async {
          sender.dispose();
          await sender.flushPendingChanges();
        });
        final target = sender.savedMessagesContact!;
        await sender.sendMessage(
          contact: target,
          body: 'fresh',
          outgoingMessageId: 'fresh',
        );
        List<PendingAckDelivery> pending() => sender
            .pendingAckDeliveriesForTesting
            .where(
              (e) =>
                  e.targetDeviceId == device &&
                  e.kind == PendingAckKind.accountSync,
            )
            .toList();
        final before = pending();
        expect(before, hasLength(500));
        await sender.editMessage(
          contact: target,
          messageId: 'fresh',
          body: 'new',
        );
        final after = pending();
        expect(after, hasLength(500));
        expect(after.take(499), orderedEquals(before.take(499)));
        expect(
          sender.queuedSyncEventsForTesting('sent', device).single['payload'],
          'new',
        );
      });

      test('paused Saved edit does not rebind a resumed retry', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        final target = alice.savedMessagesContact!;
        final device = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(
          contact: target,
          body: 'original',
          outgoingMessageId: 'pending',
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        alice.beforeOwnSyncRetryForTesting = (type) async {
          if (type == 'sent') {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
        };
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await entered.future.timeout(const Duration(seconds: 5));
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.editMessage(
          contact: target,
          messageId: 'pending',
          body: 'late',
        );
        expect(
          alice.queuedSyncEventsForTesting('sent', device).single['payload'],
          'original',
        );
        release.complete();
      });

      test('paused Saved edit during reset retires prior intent', () async {
        final bridge = _HeldResetBridge();
        final (alice, _, phone, _, _, _) = await linkedPair(
          aliceBridge: bridge,
        );
        final target = alice.savedMessagesContact!;
        final device = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(
          contact: target,
          body: 'original',
          outgoingMessageId: 'pending',
        );
        final entered = bridge.started = Completer<void>();
        final release = bridge.release = Completer<void>();
        final reset = alice.resetIdentity();
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(alice.identity, isNotNull);
          await alice.editMessage(
            contact: target,
            messageId: 'pending',
            body: 'late',
          );
          expect(
            alice.queuedSyncEventsForTesting('sent', device).single['payload'],
            'original',
          );
        } finally {
          release.complete();
          await reset;
        }
      });

      for (final prior in ['queued', 'encrypting', 'overflow', 'accepted']) {
        test('paused Saved edit rejects a conflicting $prior copy', () async {
          final (alice, _, phone, _, _, _) = await linkedPair(
            useRatchet: prior == 'accepted',
          );
          final device = phone.identity!.deviceId;
          final target = alice.savedMessagesContact!;
          final entered = Completer<void>();
          final release = Completer<void>();
          addTearDown(() {
            if (!release.isCompleted) release.complete();
          });
          if (prior == 'overflow') alice.sentTrackingLimitForTesting = 0;
          if (prior == 'encrypting' || prior == 'overflow') {
            alice.afterSentEncryptionForTesting = () async {
              entered.complete();
              await release.future;
            };
          }
          if (prior == 'queued') {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          }
          const id = 'same-note';
          await alice.sendMessage(
            contact: target,
            body: 'prior',
            outgoingMessageId: id,
          );
          if (prior == 'encrypting' || prior == 'overflow') {
            await entered.future.timeout(const Duration(seconds: 5));
          }
          if (prior == 'accepted') {
            await _waitForIroh(
              () => alice.recentSentForTesting(device).contains(id),
            );
          }
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          await alice.sendMessage(
            contact: target,
            body: 'another',
            outgoingMessageId: id,
          );
          final original = alice.queuedSyncEventsForTesting('sent', device);
          expect(original.last['payload'], 'another');
          await alice.editMessage(
            contact: target,
            messageId: id,
            body: 'changed',
          );
          expect(alice.queuedSyncEventsForTesting('sent', device), original);
          release.complete();
          if (prior == 'overflow') {
            await _waitForIroh(
              () => alice.queuedSyncForTesting('sent', device) == 2,
            );
            expect(
              alice.queuedSyncEventsForTesting('sent', device).last['payload'],
              'prior',
            );
            await alice.sendMessage(
              contact: target,
              body: 'fresh',
              outgoingMessageId: 'distinct',
            );
            await alice.editMessage(
              contact: target,
              messageId: 'distinct',
              body: 'updated',
            );
            expect(
              alice.queuedSyncEventsForTesting('sent', device).last['payload'],
              'updated',
            );
          }
        });
      }

      test(
        'issued Saved note can restore with pristine metadata after failed saves',
        () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, _, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final device = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          await alice.sendMessage(
            contact: alice.savedMessagesContact!,
            body: 'went out',
          );
          await alice.flushPendingChanges();
          final entry = vault._snapshot.pendingAckDeliveries.singleWhere(
            (e) =>
                e.targetDeviceId == device &&
                (e.payload?.plaintext.contains('"type":"sent"') ?? false),
          );
          vault.failSaves = true;
          try {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          } on FileSystemException {
            // A failed post-resume save cannot recall a handoff.
          }
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return phone.messagesFor(device).any((m) => m.body == 'went out');
          });
          expect(alice.queuedSyncForTesting('sent', device), 0);
          alice.dispose();
          stopped = true;
          try {
            await alice.flushPendingChanges();
          } on FileSystemException {
            // Keep the last successfully saved snapshot.
          }
          vault.failSaves = false;
          vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
          final again = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
            transportRegistryFactory: network.registry,
          );
          addTearDown(() async {
            again.dispose();
            await again.flushPendingChanges();
          });
          final restored = again.pendingAckDeliveriesForTesting.singleWhere(
            (e) => e.acknowledgedMessageId == entry.acknowledgedMessageId,
          );
          expect(restored.attempts, 0);
          expect(restored.lastAttemptedAt.millisecondsSinceEpoch, 0);
          expect(restored.envelopeJson, isNull);
          expect(restored.requiresPeerUpdate, isFalse);
          expect(restored.payload!.plaintext, entry.payload!.plaintext);
          expect(again.recentSentForTesting(device), isEmpty);
          final id = again.messagesFor(again.identity!.deviceId).single.id;
          await again.editMessage(
            contact: again.savedMessagesContact!,
            messageId: id,
            body: 'edited after restore',
          );
          final unchanged = again.pendingAckDeliveriesForTesting.singleWhere(
            (e) => e.acknowledgedMessageId == entry.acknowledgedMessageId,
          );
          expect(unchanged.payload!.plaintext, entry.payload!.plaintext);
        },
      );

      test(
        'outbound opt-out holds persisted notes until an allowed retry',
        () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final bobId = bob.identity!.deviceId;
          final device = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          await alice.sendMessage(
            contact: alice.contacts.single,
            body: 'queued direct',
          );
          await alice.sendMessage(
            contact: alice.savedMessagesContact!,
            body: 'queued saved',
          );
          expect(alice.queuedSyncForTesting('sent', device), 2);
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
          );
          await alice.flushPendingChanges();
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
          final again = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
            transportRegistryFactory: network.registry,
          );
          addTearDown(() async {
            again.dispose();
            await again.flushPendingChanges();
          });
          expect(again.queuedSyncForTesting('sent', device), 2);
          final attempted = <String>[];
          again.onOwnSyncRetrySendForTesting = (event) {
            if (event?['type'] == 'sent') {
              attempted.add(event!['chat'] as String);
            }
          };
          await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await again.retryUnacknowledgedMessagesNow();
          expect(attempted, isEmpty);
          expect(again.queuedSyncForTesting('sent', device), 2);
          expect(phone.messagesFor(device), isEmpty);
          expect(phone.messagesFor(bobId), isEmpty);
          await outboundPrefs(again, OwnDeviceSyncPrefs.legacy);
          await again.retryUnacknowledgedMessagesNow();
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return phone.messagesFor(device).isNotEmpty &&
                phone.messagesFor(bobId).isNotEmpty;
          }, reason: 'stored events did not survive opt-out');
          expect(phone.messagesFor(device).single.body, 'queued saved');
          expect(phone.messagesFor(bobId).single.body, 'queued direct');
          expect(again.queuedSyncForTesting('sent', device), 0);
        },
      );

      test('outbound opt-out keeps the existing queue lifetime', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        final device = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(
          contact: alice.savedMessagesContact!,
          body: 'old note',
        );
        await outboundPrefs(
          alice,
          OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
        );
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await alice.retryUnacknowledgedMessagesNow();
        expect(alice.queuedSyncForTesting('sent', device), 1);
        advance(const Duration(days: 15));
        await alice.confirmOwnDevice(device);
        await alice.retryUnacknowledgedMessagesNow();
        expect(alice.queuedSyncForTesting('sent', device), 0);
        expect(phone.messagesFor(device), isEmpty);
        expect(
          alice.messagesFor(alice.identity!.deviceId).single.body,
          'old note',
        );
      });

      test('outbound opt-out at dispatch cancels the last handoff', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        final device = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(
          contact: alice.savedMessagesContact!,
          body: 'at handoff',
        );
        expect(alice.queuedSyncForTesting('sent', device), 1);
        Future<void>? changed;
        final finished = Completer<void>();
        alice.onOwnSyncRetrySendForTesting = (event) {
          if (event?['type'] != 'sent') return;
          changed ??= outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.saved,
              SyncAmount.off,
            ),
          );
        };
        alice.onOwnSyncRetryPassDoneForTesting = () {
          if (changed != null && !finished.isCompleted) finished.complete();
        };
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await finished.future.timeout(const Duration(seconds: 5));
        await changed!;
        alice.onOwnSyncRetrySendForTesting = null;
        alice.onOwnSyncRetryPassDoneForTesting = null;
        expect(alice.queuedSyncForTesting('sent', device), 1);
        expect(phone.messagesFor(device), isEmpty);
        await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
        await alice.retryUnacknowledgedMessagesNow();
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.messagesFor(device).isNotEmpty;
        });
        expect(phone.messagesFor(device).single.body, 'at handoff');
        expect(alice.queuedSyncForTesting('sent', device), 0);
      });

      test('explicit deletion cancels a held sent carrier frame', () async {
        final (alice, _, phone, network, relay, advance) = await linkedPair();
        final carrier = _FakeCarrierNetwork();
        const address = 'npub-alice|wss://relay.one';
        final device = phone.identity!.deviceId;
        advance(const Duration(seconds: 10));
        await carrier.join(alice, address);
        await carrier.join(phone, 'npub-phone|wss://relay.two');
        await _waitForIroh(
          () =>
              alice.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                  null &&
              phone.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                  null,
        );
        network.blockedPairs.add((
          alice.identity!.irohEndpointId!,
          phone.identity!.irohEndpointId!,
        ));
        relay.shouldFailStore = (_, _, _, to, _) => to == device;
        final channel = _DelayedSyncChannel(carrier, address);
        addTearDown(() {
          if (!channel.release.isCompleted) channel.release.complete();
        });
        alice.carrierTransport(TransportKind.nostr)!.attach(channel);
        await alice.sendMessage(
          contact: alice.savedMessagesContact!,
          body: 'waiting at carrier',
        );
        await _waitForIroh(
          () =>
              alice.queuedSyncForTesting('sent', device) == 1 &&
              channel.waiting.isNotEmpty,
        );
        final entry = alice.pendingAckDeliveriesForTesting.singleWhere(
          (e) =>
              e.targetDeviceId == device &&
              e.kind == PendingAckKind.accountSync &&
              (e.payload?.plaintext.contains('"type":"sent"') ?? false),
        );
        final target = carrierSendId(device, entry.payload!.messageId);
        await _waitForIroh(
          () => channel.waiting.contains(target),
          reason: 'note never reached carrier wait',
        );
        await alice.deleteMessage(
          contact: alice.savedMessagesContact!,
          messageId: alice.messagesFor(alice.identity!.deviceId).single.id,
        );
        channel.release.complete();
        await _waitForIroh(
          () =>
              channel.cancelled.contains(target) ||
              channel.sent.contains(target),
        );
        expect(channel.cancelled, contains(target));
        expect(channel.sent, isNot(contains(target)));
        expect(alice.queuedSyncForTesting('sent', device), 0);
        expect(phone.messagesFor(device), isEmpty);
      });

      test(
        'outbound opt-out during a first carrier wait holds the frame',
        () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
          );
          final carrier = _FakeCarrierNetwork();
          const address = 'npub-alice|wss://relay.one';
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          await carrier.join(alice, address);
          await carrier.join(phone, 'npub-phone|wss://relay.two');
          await _waitForIroh(
            () =>
                alice.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null &&
                phone.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null,
          );
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          final channel = _DelayedSyncChannel(carrier, address);
          addTearDown(() {
            if (!channel.release.isCompleted) channel.release.complete();
          });
          alice.carrierTransport(TransportKind.nostr)!.attach(channel);
          await alice.sendMessage(
            contact: alice.savedMessagesContact!,
            body: 'waiting at carrier',
          );
          await _waitForIroh(
            () =>
                alice.queuedSyncForTesting('sent', device) == 1 &&
                channel.waiting.isNotEmpty,
          );
          // The preference save includes the asynchronous send now awaiting a turn.
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.saved,
              SyncAmount.off,
            ),
          );
          await alice.flushPendingChanges();
          final entry = (await vault.load()).pendingAckDeliveries.singleWhere(
            (e) =>
                e.targetDeviceId == device &&
                e.kind == PendingAckKind.accountSync &&
                (e.payload?.plaintext.contains('"type":"sent"') ?? false),
          );
          final target = carrierSendId(device, entry.payload!.messageId);
          await _waitForIroh(
            () => channel.waiting.contains(target),
            reason: 'note never reached carrier wait',
          );
          channel.release.complete();
          await _waitForIroh(
            () =>
                channel.cancelled.contains(target) ||
                channel.sent.contains(target),
          );
          expect(channel.cancelled, contains(target));
          expect(channel.sent, isNot(contains(target)));
          expect(alice.queuedSyncForTesting('sent', device), 1);
          expect(phone.messagesFor(device), isEmpty);
          await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          await alice.retryUnacknowledgedMessagesNow();
          await _waitForIroh(() => phone.messagesFor(device).isNotEmpty);
          expect(channel.sent, contains(target));
          expect(phone.messagesFor(device).single.body, 'waiting at carrier');
        },
      );

      test(
        'outbound opt-out blocks a captioned Saved note but keeps the local file',
        () async {
          final (alice, _, phone, _, _, _) = await linkedPair();
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.saved,
              SyncAmount.off,
            ),
          );
          await alice.sendAttachment(
            contact: alice.savedMessagesContact!,
            bytes: Uint8List.fromList([1, 2, 3]),
            fileName: 'local.bin',
            caption: 'local caption',
          );
          final note = alice.messagesFor(alice.identity!.deviceId).single;
          expect(note.body, 'local caption');
          expect(alice.attachmentAvailableLocally(note.attachment!.id), isTrue);
          expect(
            alice.queuedSyncForTesting('sent', phone.identity!.deviceId),
            0,
          );
        },
      );

      for (final change in [
        'edit',
        'delete',
        'unchanged',
        'waveform',
        'voice',
        'preview',
        'preview changed',
        'window',
      ]) {
        test('queued history page at carrier handoff after $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
          );
          final carrier = _FakeCarrierNetwork();
          const address = 'npub-alice|wss://relay.one';
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          await carrier.join(alice, address);
          await carrier.join(phone, 'npub-phone|wss://relay.two');
          await _waitForIroh(
            () =>
                alice.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null &&
                phone.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null,
          );
          final me = alice.identity!.deviceId;
          final preview = change.startsWith('preview');
          final target = preview
              ? alice.contacts.single
              : alice.savedMessagesContact!;
          final body = preview ? 'see https://site.example/post' : 'held page';
          final waveform = [2, 3];
          if (preview) {
            network.blockedPairs.add((
              alice.identity!.irohEndpointId!,
              target.irohEndpointId!,
            ));
            relay.shouldFailStore = (_, _, _, to, _) => to == target.deviceId;
            await alice.setLinkPreviewMode('sender');
            await alice.sendMessage(
              contact: target,
              body: body,
              linkPreview: LinkPreview(
                url: Uri.parse('https://site.example/post'),
                fetchedAt: DateTime.utc(2026, 10, 21),
                title: 'Preview',
                image: Uint8List.fromList(
                  img.encodeJpg(img.Image(width: 40, height: 40)),
                ),
              ),
            );
          } else if (change == 'waveform' || change == 'voice') {
            await alice.sendAttachmentSource(
              contact: target,
              source: StagedAttachment(
                id: 'voice',
                fileName: 'voice.ogg',
                mimeType: 'audio/ogg',
                sizeBytes: 3,
                bytes: Uint8List.fromList([1, 2, 3]),
              ),
              caption: 'held page',
              voiceMetadata: VoiceMessageMetadata(
                durationMs: 200,
                waveform: waveform,
              ),
            );
          } else {
            await alice.sendMessage(contact: target, body: 'held page');
          }
          final message = alice
              .messagesFor(target.deviceId)
              .singleWhere((m) => m.body == body);
          if (change == 'window') {
            advance(const Duration(days: 8));
            await alice.confirmOwnDevice(device);
            await phone.confirmOwnDevice(me);
          }
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          final channel = _DelayedSyncChannel(carrier, address);
          addTearDown(() {
            if (!channel.release.isCompleted) channel.release.complete();
          });
          alice.carrierTransport(TransportKind.nostr)!.attach(channel);
          await phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'history_req',
              'chats': [
                {'chat': preview ? target.deviceId : 'saved'},
              ],
            },
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.queuedSyncForTesting('history_page', device) == 1 &&
                channel.waiting.isNotEmpty;
          });
          await alice.flushPendingChanges();
          final entry = (await vault.load()).pendingAckDeliveries.singleWhere(
            (e) =>
                e.targetDeviceId == device &&
                (e.payload?.plaintext.contains('"type":"history_page"') ??
                    false),
          );
          List<ChatMessage> source() => vault._snapshot.conversations
              .singleWhere((c) => c.peerDeviceId == target.deviceId)
              .messages;
          final original = source();
          final id = carrierSendId(device, entry.payload!.messageId);
          await _waitForIroh(() => channel.waiting.contains(id));
          if (change == 'edit') {
            await alice.editMessage(
              contact: target,
              messageId: message.id,
              body: 'new text',
            );
          } else if (change == 'delete') {
            await alice.deleteMessage(contact: target, messageId: message.id);
          } else if (change == 'window') {
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy
                .withCategory(SyncCategory.saved, SyncAmount.recent).withWindowDays(7));
          } else if (change == 'preview changed') {
            message.linkPreview!.image![0] ^= 1;
          } else if (change == 'waveform') {
            waveform[0]++;
            expect(message.attachment!.voiceMetadata!.waveform.first, 3);
          }
          await alice.flushPendingChanges();
          expect(
            identical(original, source()),
            change != 'delete' && change != 'edit',
          );
          channel.release.complete();
          await _waitForIroh(
            () => channel.cancelled.contains(id) || channel.sent.contains(id),
          );
          final valid =
              change == 'unchanged' || change == 'voice' || change == 'preview';
          expect(channel.sent.contains(id), valid);
          expect(channel.cancelled.contains(id), !valid);
          if (change == 'preview changed') {
            var retried = false;
            alice.onOwnSyncRetrySendForTesting = (event) {
              if (event?['type'] == 'history_page') retried = true;
            };
            await alice.retryUnacknowledgedMessagesNow();
            expect(retried, isFalse);
            expect(channel.sent, isNot(contains(id)));
          }
          if (!valid) {
            expect(alice.queuedSyncForTesting('history_page', device), 1);
          }
        });
      }

      for (final change in [
        'current',
        'edit',
        'delete',
        'restore edit',
        'restore receipt',
        'restore full queue',
      ]) {
        test('queued history page after pause and $change', () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final device = phone.identity!.deviceId;
          final direct = change == 'edit';
          final chat = direct ? bob.identity!.deviceId : 'saved';
          final target = direct
              ? alice.contacts.single
              : alice.savedMessagesContact!;
          final me = alice.identity!.deviceId;
          await alice.sendMessage(contact: target, body: 'before the hold');
          final message = alice
              .messagesFor(target.deviceId)
              .singleWhere((m) => m.body == 'before the hold');
          final route = (
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          );
          network.blockedPairs.add(route);
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          await phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'history_req',
              'chats': [
                {'chat': chat},
              ],
            },
          ]);
          bool matches(Map<String, dynamic>? event) =>
              event?['type'] == 'history_page' &&
              event?['chat'] == chat &&
              (event!['messages'] as List).any(
                (row) => jsonDecode(row)['id'] == message.id,
              );
          bool pending(MessengerController c) =>
              c.queuedSyncEventsForTesting('history_page', device).any(matches);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return pending(alice);
          }, reason: 'initial page never queued');
          await alice.retryUnacknowledgedMessagesNow();
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final valid = change == 'current' || change == 'restore receipt';
          if (change == 'delete') {
            await alice.deleteMessage(contact: target, messageId: message.id);
          } else if (!valid) {
            await alice.editMessage(
              contact: target,
              messageId: message.id,
              body: 'replacement',
            );
          }
          var sender = alice;
          if (change.startsWith('restore')) {
            await alice.flushPendingChanges();
            alice.dispose();
            stopped = true;
            await alice.flushPendingChanges();
            if (change == 'restore full queue') {
              final page = vault._snapshot.pendingAckDeliveries.firstWhere(
                (e) =>
                    e.targetDeviceId == device &&
                    (e.payload?.plaintext.contains('"type":"history_page"') ??
                        false),
              );
              final payload = page.payload!;
              vault._snapshot = vault._snapshot.copyWith(
                pendingAckDeliveries: [
                  for (var i = 0; i < 500; i++)
                    PendingAckDelivery(
                      targetDeviceId: device,
                      acknowledgedMessageId: 'old-$i',
                      conversationId: page.conversationId,
                      kind: page.kind,
                      lastAttemptedAt: page.lastAttemptedAt,
                      attempts: page.attempts,
                      payload: QueuedEnvelopePayload(
                        kind: payload.kind,
                        messageId: 'old-$i',
                        conversationId: payload.conversationId,
                        plaintext: payload.plaintext,
                        createdAt: payload.createdAt,
                      ),
                    ),
                ],
              );
            } else if (change == 'restore receipt') {
              vault._snapshot = vault._snapshot.copyWith(
                conversations: [
                  for (final conversation in vault._snapshot.conversations)
                    conversation.copyWith(
                      messages: [
                        for (final row in conversation.messages)
                          if (row.id == message.id)
                            row.copyWith(state: DeliveryState.read)
                          else
                            row,
                      ],
                    ),
                ],
              );
            }
            vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
            sender = await _createController(
              relayClient: relay,
              displayName: 'Alice',
              vaultStore: vault,
              createIdentity: false,
              transportRegistryFactory: network.registry,
            );
            addTearDown(() async {
              sender.dispose();
              await sender.flushPendingChanges();
            });
          }
          expect(pending(sender), isTrue);
          final attempts = <String>[];
          sender.onOwnSyncRetrySendForTesting = (event) {
            if (matches(event)) attempts.add('page');
            if (event?['type'] == 'read' && event?['chat'] == 'barrier') {
              attempts.add('control');
            }
          };
          sender.queueOwnSyncForTesting(device, {
            'type': 'read',
            'chat': 'barrier',
            'at': message.createdAt.toIso8601String(),
          });
          network.blockedPairs.remove(route);
          relay.shouldFailStore = null;
          await sender.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await sender.retryUnacknowledgedMessagesNow();
          expect(attempts.contains('page'), valid);
          expect(pending(sender), !valid);
          expect(attempts, contains('control'));
        });
      }

      for (final disabled in [SyncCategory.messages, SyncCategory.saved]) {
        test('queued metadata holds only disabled ${disabled.name}', () async {
          final (alice, bob, phone, _, _, _) = await linkedPair();
          final device = phone.identity!.deviceId;
          final direct = bob.identity!.deviceId;
          final off = disabled == SyncCategory.saved ? 'saved' : direct;
          final on = disabled == SyncCategory.saved ? direct : 'saved';
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final events = [
            {
              'type': 'digest',
              'chats': {
                off: [1, '0123456789abcdef'],
              },
            },
            for (final chat in [off, on])
              {
                'type': 'history_req',
                'chats': [
                  {'chat': chat},
                ],
              },
          ];
          for (final event in events) {
            alice.queueOwnSyncForTesting(device, event);
          }
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.legacy.withCategory(disabled, SyncAmount.off),
          );
          final attempted = <String>[];
          alice.onOwnSyncRetrySendForTesting = (event) {
            if (event?['type'] == 'digest' || event?['type'] == 'history_req') {
              attempted.add(jsonEncode(event));
            }
          };
          final done = Completer<void>();
          alice.onOwnSyncRetryPassDoneForTesting = () {
            if (!done.isCompleted) done.complete();
          };
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await done.future.timeout(const Duration(seconds: 10));
          alice.onOwnSyncRetryPassDoneForTesting = null;
          await alice.retryPendingAckDeliveriesForTesting();
          expect(attempted, contains(jsonEncode(events.last)));
          expect(attempted, isNot(contains(jsonEncode(events.first))));
          expect(attempted, isNot(contains(jsonEncode(events[1]))));
          expect(alice.queuedSyncEventsForTesting('digest', device), [
            events.first,
          ]);
          expect(alice.queuedSyncEventsForTesting('history_req', device), [
            events[1],
          ]);
          await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          await alice.retryPendingAckDeliveriesForTesting();
          expect(attempted, containsAll(events.map(jsonEncode)));
          expect(alice.queuedSyncForTesting('history_req', device), 0);
        });
      }

      // Exercise both wire contracts even when the two live test binaries
      // advertise the new capability by default. Keep the receiver's relay
      // and route open while freezing the sender's view of its sibling.
      Future<(
        MessengerController,
        MessengerController,
        MessengerController,
        void Function(Duration),
      )> metadataPair(bool negotiated) async {
        final vault = _MemoryVaultStore();
        final (alice, bob, phone, network, relay, advance) = await linkedPair(
          aliceVault: vault,
        );
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final me = alice.identity!;
        network.blockedPairs.add((phone.identity!.irohEndpointId!, me.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, target, _) => target == me.deviceId;
        await alice.flushPendingChanges();
        final snapshot = await vault.load();
        await vault.save(snapshot.copyWith(
          contacts: [
            for (final c in snapshot.contacts)
              if (c.ownDevice)
                c.copyWith(
                  featureCapabilityVersion: 1,
                  featureCapabilities: [
                    if (negotiated) ApplicationCapability.ownHistoryRequestV1,
                    if (negotiated) ApplicationCapability.ownHistoryWindowV1,
                  ],
                )
              else
                c,
          ],
        ));
        await alice.initialize();
        expect(alice.ownDevices.single.featureCapabilities.contains(
          ApplicationCapability.ownHistoryWindowV1,
        ), negotiated);
        return (alice, bob, phone, advance);
      }

      for (final negotiated in [
        false,
        if (_historyIdsEnabledForTest && _historyWindowEnabledForTest) true,
      ]) {
        final mode = negotiated ? 'negotiated' : 'legacy';
        for (final enabled in [SyncCategory.messages, SyncCategory.saved]) {
          test(
            'queued metadata resumes mixed events with ${enabled.name} ($mode)',
            () async {
              final (alice, bob, phone, _) = await metadataPair(negotiated);
              final device = phone.identity!.deviceId;
              final direct = bob.identity!.deviceId;
              final ids = enabled == SyncCategory.saved
                  ? [direct, 'saved']
                  : [alice.identity!.deviceId, direct];
              final events = [
                {
                  'type': 'digest',
                  'chats': {
                    for (final id in ids) id: [1, '0123456789abcdef'],
                  },
                },
                {
                  'type': 'history_req',
                  'chats': [
                    for (final id in ids.reversed) {'chat': id},
                  ],
                },
              ];
              for (final event in events) {
                alice.queueOwnSyncForTesting(device, event);
              }
              final off = OwnDeviceSyncPrefs.forMode(
                OwnDeviceSyncMode.independent,
              );
              await outboundPrefs(alice, off);
              final attempted = <String>[];
              alice.onOwnSyncRetrySendForTesting = (event) {
                attempted.add(jsonEncode(event));
              };
              final done = Completer<void>();
              alice.onOwnSyncRetryPassDoneForTesting = () {
                if (!done.isCompleted) done.complete();
              };
              await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
              await done.future.timeout(const Duration(seconds: 10));
              alice.onOwnSyncRetryPassDoneForTesting = null;
              await alice.retryPendingAckDeliveriesForTesting();
              for (final event in events) {
                expect(attempted, isNot(contains(jsonEncode(event))));
                expect(
                  alice.queuedSyncEventsForTesting(
                    event['type'] as String,
                    device,
                  ),
                  [event],
                );
              }
              await outboundPrefs(
                alice,
                off.withCategory(enabled, SyncAmount.all),
              );
              await alice.retryPendingAckDeliveriesForTesting();
              if (negotiated) {
                final eligible = enabled == SyncCategory.saved ? 'saved' : direct;
                final projected = {
                  'type': 'digest',
                  'chats': {eligible: [1, '0123456789abcdef']},
                };
                expect(attempted, contains(jsonEncode(projected)));
                for (final event in events) {
                  expect(attempted, isNot(contains(jsonEncode(event))));
                }
                expect(alice.queuedSyncEventsForTesting('history_req', device), [events.last]);
                await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
                await alice.retryPendingAckDeliveriesForTesting();
                expect(attempted, contains(jsonEncode(events.last)));
              } else {
                expect(attempted, containsAll(events.map(jsonEncode)));
              }
            },
          );
        }

        test(
          'queued metadata excludes group, legacy and malformed requests ($mode)',
          () async {
            final (alice, bob, phone, advance) = await metadataPair(negotiated);
            final device = phone.identity!.deviceId;
            final direct = bob.identity!.deviceId;
            final self = alice.identity!.deviceId;
            final held = [
              [
                {'chat': 'saved'},
              ],
              [
                {'chat': self},
              ],
              [
                {'chat': 'dev-aaaaaaaaaaaaaaaaaaaa'},
              ],
              [
                {
                  'chat': direct,
                  'cursor': {
                    'at': '2026-01-01T00:00:00.000Z',
                    'id': 'history-id',
                  },
                },
              ],
              [
                {'chat': direct},
                {'chat': 'saved'},
              ],
            ];
            final allowed = [
              [
                {'chat': direct},
                {'chat': 'saved'},
                {'chat': 'group:example'},
              ],
              [
                {'chat': 'group:example'},
              ],
              [
                {'chat': 'legacy'},
              ],
              [
                {'chat': 'dev-123'},
              ],
              [
                {
                  'chat': direct,
                  'cursor': {'at': 'invalid'},
                },
              ],
              [
                {'chat': direct, 'other': 1},
              ],
              List.generate(9, (i) => {'chat': 'dev-aaaaaaaaaaaaaaaaaaa$i'}),
            ];
            for (final chats in [...held, ...allowed]) {
              alice.queueOwnSyncForTesting(device, {
                'type': 'history_req',
                'chats': chats,
              });
            }
            await outboundPrefs(
              alice,
              OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
            );
            final attempted = <String>[];
            alice.onOwnSyncRetrySendForTesting = (event) {
              if (event?['type'] == 'history_req') {
                attempted.add(jsonEncode(event!['chats']));
              }
            };
            final done = Completer<void>();
            alice.onOwnSyncRetryPassDoneForTesting = () {
              if (!done.isCompleted) done.complete();
            };
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
            await done.future.timeout(const Duration(seconds: 10));
            alice.onOwnSyncRetryPassDoneForTesting = null;
            await alice.retryPendingAckDeliveriesForTesting();
            if (!negotiated) expect(attempted, containsAll(allowed.map(jsonEncode)));
            final blocked = [...held, if (negotiated) ...allowed];
            for (final chats in blocked) {
              expect(attempted, isNot(contains(jsonEncode(chats))));
            }
            expect(
              alice.queuedSyncForTesting('history_req', device),
              blocked.length,
            );
            advance(const Duration(days: 15));
            await alice.confirmOwnDevice(device);
            await alice.retryPendingAckDeliveriesForTesting();
            expect(alice.queuedSyncForTesting('history_req', device), 0);
          },
        );
      }

      test(
        'queued metadata persists across restart without blocking fresh controls',
        () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final device = phone.identity!.deviceId;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final chat = bob.identity!.deviceId;
          for (var i = 0; i < 16; i++) {
            alice.queueOwnSyncForTesting(device, {
              'type': 'history_req',
              'chats': [
                {
                  'chat': chat,
                  'cursor': {'at': '2026-01-01T00:00:00.000Z', 'id': 'page$i'},
                },
              ],
            });
          }
          alice.queueOwnSyncForTesting(device, {
            'type': 'read',
            'chat': chat,
            'id': 'fresh',
          });
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.messages,
              SyncAmount.off,
            ),
          );
          await alice.flushPendingChanges();
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
          final again = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
            transportRegistryFactory: network.registry,
          );
          addTearDown(() async {
            again.dispose();
            await again.flushPendingChanges();
          });
          expect(again.queuedSyncForTesting('history_req', device), 16);
          final sent = <String>[];
          again.onOwnSyncRetrySendForTesting = (event) {
            if (event != null) sent.add(event['type'] as String);
          };
          await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await again.retryPendingAckDeliveriesForTesting();
          expect(sent, isNot(contains('history_req')));
          expect(sent, contains('read'));
          expect(again.queuedSyncForTesting('history_req', device), 16);
        },
      );

      test(
        'queued metadata at a delayed carrier handoff observes current choices',
        () async {
          final (alice, bob, phone, network, relay, advance) =
              await linkedPair();
          final carrier = _FakeCarrierNetwork();
          const address = 'npub-alice|wss://relay.one';
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          await carrier.join(alice, address);
          await carrier.join(phone, 'npub-phone|wss://relay.two');
          await _waitForIroh(
            () =>
                alice.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null &&
                phone.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null,
          );
          await alice.sendMessage(
            contact: alice.contacts.single,
            body: 'fresh status',
          );
          advance(const Duration(seconds: 21));
          final digest = {
            'type': 'digest',
            'chats': {
              for (final entry in alice.chatDigestsForTesting().entries)
                entry.key: entry.value.toJson(),
            },
          };
          expect((digest['chats'] as Map).keys, [bob.identity!.deviceId]);
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          final channel = _DelayedSyncChannel(carrier, address);
          addTearDown(() {
            if (!channel.release.isCompleted) channel.release.complete();
          });
          alice.carrierTransport(TransportKind.nostr)!.attach(channel);
          final request = {
            'type': 'history_req',
            'chats': [
              {'chat': bob.identity!.deviceId},
            ],
          };
          final mixed = {
            'type': 'history_req',
            'chats': [
              {'chat': bob.identity!.deviceId},
              {'chat': 'saved'},
            ],
          };
          alice.queueOwnSyncForTesting(device, request);
          alice.queueOwnSyncForTesting(device, mixed);
          alice.sendSyncStatusForTesting(device);
          final targets = <String>{};
          await _waitForIroh(() {
            for (final entry in alice.pendingAckDeliveriesForTesting) {
              final payload = entry.payload;
              if (entry.targetDeviceId != device || payload == null) continue;
              if (payload.plaintext.contains(jsonEncode(request)) ||
                  payload.plaintext.contains(jsonEncode(mixed)) ||
                  payload.plaintext.contains(jsonEncode(digest))) {
                targets.add(carrierSendId(device, payload.messageId));
              }
            }
            return targets.length == 3 && channel.waiting.containsAll(targets);
          });
          await outboundPrefs(
            alice,
            OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
          );
          channel.release.complete();
          await _waitForIroh(
            () => targets.every(
              (target) =>
                  channel.cancelled.contains(target) ||
                  channel.sent.contains(target),
            ),
          );
          expect(channel.cancelled, containsAll(targets));
          expect(channel.sent.intersection(targets), isEmpty);
          expect(alice.queuedSyncEventsForTesting('digest', device), [digest]);
          expect(alice.queuedSyncEventsForTesting('history_req', device), [
            request,
            mixed,
          ]);
        },
      );

      test(
        'outbound opt-out before retry holds only direct history content',
        () async {
          final (alice, bob, phone, network, relay, _) = await linkedPair();
          final device = phone.identity!.deviceId;
          final blocked = (
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          );
          network.blockedPairs.add(blocked);
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          final chat = bob.identity!.deviceId;
          await alice.sendMessage(
            contact: alice.contacts.single,
            body: 'held history',
          );
          final message = alice
              .messagesFor(chat)
              .singleWhere((m) => m.body == 'held history');
          alice.queueOwnSyncForTesting(device, {
            'type': 'history_page',
            'chat': chat,
            'messages': [jsonEncode(message.toJson(forSync: true))],
            'more': false,
          });
          await _waitForIroh(
            () => alice.queuedSyncForTesting('history_page', device) == 1,
          );
          await alice.retryUnacknowledgedMessagesNow();
          network.blockedPairs.remove(blocked);
          relay.shouldFailStore = null;
          var changed = false;
          alice.beforeOwnSyncRetryForTesting = (type) async {
            if (type == 'history_page' && !changed) {
              changed = true;
              await outboundPrefs(
                alice,
                OwnDeviceSyncPrefs.legacy.withCategory(
                  SyncCategory.messages,
                  SyncAmount.off,
                ),
              );
            }
          };
          final sent = <String?>[];
          alice.onOwnSyncRetrySendForTesting = (event) =>
              sent.add(event?['type'] as String?);
          await alice.retryUnacknowledgedMessagesNow();
          expect(changed, isTrue);
          expect(sent, isNot(contains('history_page')));
          expect(alice.queuedSyncForTesting('history_page', device), 1);
          alice.beforeOwnSyncRetryForTesting = null;
          await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          await alice.retryUnacknowledgedMessagesNow();
          expect(sent, contains('history_page'));
          expect(alice.queuedSyncForTesting('history_page', device), 0);
        },
      );

      test(
        'strict carrier refuses then delivers paused notes in reverse order',
        () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
          );
          final carrier = _SyncCarrier();
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          await carrier.join(alice, 'npub-alice|wss://relay.one');
          await carrier.join(phone, 'npub-phone|wss://relay.two');
          await _waitForIroh(
            () =>
                alice.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null &&
                phone.ownDevices.single.carrierAddress(TransportKind.nostr) !=
                    null,
            reason: 'no carrier addresses',
          );
          // The fake channel has no Nostr relay client to pace its frames.
          // Install the adapter's real limiter with an injectable clock.
          var clock = DateTime.now().toUtc();
          final limiter = NetworkLimiter(
            const LimiterBudget(name: 'test', maxWait: Duration.zero),
            now: () => clock,
          );
          addTearDown(limiter.close);
          alice.carrierTransport(TransportKind.nostr)!.limiter = limiter;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, recipient, _) =>
              recipient == device;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          for (final body in ['first', 'second']) {
            await alice.sendMessage(
              contact: alice.savedMessagesContact!,
              body: body,
            );
            advance(const Duration(seconds: 1));
          }
          await alice.flushPendingChanges();
          for (final entry in (await vault.load()).pendingAckDeliveries) {
            final payload = entry.payload;
            if (entry.targetDeviceId != device ||
                payload == null ||
                payload.kind != 'account_sync') {
              continue;
            }
            final events = jsonDecode(payload.plaintext)['events'] as List;
            if (events.single['type'] == 'sent') {
              carrier.target.add(carrierSendId(device, payload.messageId));
            }
          }
          expect(carrier.target, hasLength(2));
          List<String> notes() =>
              phone.messagesFor(device).map((m) => m.body).toList();
          await alice.retryUnacknowledgedMessagesNow();
          expect(notes(), isEmpty);
          expect(carrier.refused, isFalse);
          expect(carrier.held, isEmpty);
          expect(alice.queuedSyncForTesting('sent', device), 2);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await _waitForIroh(
            () => limiter.isResting,
            reason: 'refusal did not rest sender',
          );
          expect(limiter.restRemaining, const Duration(minutes: 1));
          await alice.retryUnacknowledgedMessagesNow();
          expect(carrier.held, isEmpty);
          expect(notes(), isEmpty);
          expect(alice.queuedSyncForTesting('sent', device), 2);
          advance(const Duration(minutes: 1));
          clock = clock.add(const Duration(minutes: 1));
          await alice.retryUnacknowledgedMessagesNow();
          await _waitForIroh(
            () => carrier.held.length == 2,
            reason: 'notes did not reach carrier',
          );
          expect(notes(), isEmpty);
          carrier.releaseLast();
          await _waitForIroh(
            () => notes().length == 1,
            reason: 'second note absent',
          );
          expect(notes(), ['second']);
          carrier.releaseLast();
          await _waitForIroh(
            () => notes().length == 2,
            reason: 'first note absent',
          );
          expect(notes(), ['first', 'second']);
          expect(alice.queuedSyncForTesting('sent', device), 0);
        },
      );

      // Exercise the real linked request and outgoing queue, but release
      // the paced callback only after the mutation has finished.
      Future<void Function()> holdPage(
        MessengerController alice,
        MessengerController phone,
        Map<String, Object?> request,
      ) async {
        final turns = <void Function()>[];
        alice.historyPageTimerForTesting = (wait, fire) {
          final timer = Timer(const Duration(days: 1), fire);
          turns.add(() {
            if (!timer.isActive) return;
            timer.cancel();
            fire();
            // A stale callback must not spend the same charged slot again.
            fire();
          });
          return timer;
        };
        final id = phone.identity!.deviceId;
        final served = alice.historyPagesServedForTesting(id);
        await phone.sendAccountSyncBatchForTesting(alice.identity!.deviceId, [
          {
            'type': 'history_req',
            'chats': [
              // Prime the real pacer with a large Saved message.
              {'chat': 'saved'},
              request,
            ],
          },
          {'type': 'reach', 'heard': {'held-page': 123}},
        ]);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.ownReachForTesting(id)?['held-page'] == 123;
        }, reason: 'paced request not handled');
        expect(turns, isNotEmpty);
        expect(alice.historyPagesServedForTesting(id), served + 2);
        return () {
          final charged = alice.historyPagesServedForTesting(id);
          turns.last();
          expect(alice.historyPagesServedForTesting(id), charged);
        };
      }

      Future<void> queueBarrier(MessengerController alice, String id) async {
        alice.queueOwnSyncForTesting(id, {
          'type': 'reach',
          'heard': {'barrier': 1},
        });
        await _waitForIroh(() => alice.queuedSyncEventsForTesting('reach', id)
            .any((event) => event['heard']?['barrier'] == 1),
            reason: 'control did not reach blocked outbound queue');
      }

      for (final change in ['unchanged', 'edit', 'delete', 'opt out', 'grow']) {
        test('paced history page regenerates after $change', () async {
          final (alice, _, phone, network, relay, _) = await linkedPair();
          final aliceId = alice.identity!.deviceId;
          final id = phone.identity!.deviceId;
          final saved = alice.savedMessagesContact!;
          final body = 'x' * 32000;
          await alice.sendMessage(contact: saved, body: body);
          final msg = alice.messagesFor(aliceId).singleWhere((m) => m.body == body);
          final cursor = {
            'at': msg.createdAt.toUtc().toIso8601String(),
            'id': '${msg.id}z',
          };
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final request = {'chat': 'saved', 'cursor': cursor};
          final resume = await holdPage(alice, phone, request);
          List<Map<String, dynamic>> pages() => alice
              .queuedSyncEventsForTesting('history_page', id)
              .where((e) => e['chat'] == 'saved')
              .toList();
          await _waitForIroh(() => pages().isNotEmpty, reason: 'immediate control not queued');
          final before = pages().length;
          final reserved = utf8.encode(jsonEncode(pages().last)).length;
          final updated = change == 'grow' ? 'Ж' * 30000 : 'replacement';
          if (change == 'delete') {
            await alice.deleteMessage(contact: saved, messageId: msg.id);
            expect(alice.messagesFor(aliceId).any((m) => m.id == msg.id && !m.deleted), isFalse);
          } else if (change != 'unchanged') {
            await alice.editMessage(contact: saved, messageId: msg.id, body: updated);
            expect(alice.messagesFor(aliceId).singleWhere((m) => m.id == msg.id).body, updated);
          }
          if (change == 'opt out') {
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.saved, SyncAmount.off));
          }
          resume();
          expect(alice.historyPageTimersForTesting, 0);
          if (change == 'opt out') {
            await queueBarrier(alice, id);
            expect(pages(), hasLength(before));
            return;
          }
          if (change == 'grow') {
            await _waitForIroh(() => alice.queuedSyncEventsForTesting('history_wait', id)
                .any((e) => (e['chats'] as List).any((c) => c['chat'] == 'saved' && c['cursor']?['id'] == cursor['id'] && c['cursor']?['at'] == cursor['at'])),
                reason: 'UTF-8 growth must defer at the original cursor');
            expect(pages(), hasLength(before));
            return;
          }
          await _waitForIroh(() => pages().length > before, reason: 'current page missing');
          await queueBarrier(alice, id);
          expect(pages(), hasLength(before + 1));
          final page = pages().last;
          expect(utf8.encode(jsonEncode(page)).length, lessThanOrEqualTo(reserved));
          expect(page['more'], isFalse);
          if (change == 'delete') {
            expect(page['messages'], isEmpty);
            expect(page.containsKey('cursor'), isFalse);
          } else {
            expect(page['cursor'], {'at': cursor['at'], 'id': msg.id});
            final row = jsonDecode((page['messages'] as List).single as String);
            expect(row['id'], msg.id);
            expect(row['body'] == (change == 'unchanged' ? body : updated), isTrue);
          }
        });
      }

      test('paced history page trims growth and resumes at a tied cursor', () async {
        final (alice, _, phone, network, relay, _) = await linkedPair();
        final me = alice.identity!.deviceId;
        final id = phone.identity!.deviceId;
        final saved = alice.savedMessagesContact!;
        for (final marker in ['a', 'b', 'c']) {
          await alice.sendMessage(contact: saved, body: marker * 12000);
        }
        final rows = alice.messagesFor(me).where((m) => m.body.length == 12000).toList()
          ..sort((a, b) => b.id.compareTo(a.id));
        expect(rows.map((m) => m.createdAt).toSet(), hasLength(1));
        final at = rows.first.createdAt.toUtc().toIso8601String();
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, _, _) => true;
        final resume = await holdPage(alice, phone, {
          'chat': 'saved', 'cursor': {'at': at, 'id': rows.first.id},
        });
        await alice.editMessage(contact: saved, messageId: rows[1].id, body: 'y' * 18000);
        resume();
        List<Map<String, dynamic>> pages() => alice.queuedSyncEventsForTesting('history_page', id);
        await _waitForIroh(() => pages().any((e) => e['more'] == true),
            reason: 'must trim before exceeding reservation');
        final part = pages().singleWhere((e) => e['more'] == true);
        expect(part['cursor'], {'at': at, 'id': rows[1].id});
        expect(jsonDecode((part['messages'] as List).single as String)['id'], rows[1].id);
        alice.historyPageTimerForTesting = null;
        await phone.sendAccountSyncForTesting(me, {
          'type': 'history_req',
          'chats': [{'chat': 'saved', 'cursor': part['cursor']}],
        });
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return pages().any((e) => e['more'] == false &&
              (e['messages'] as List).length == 1 &&
              jsonDecode(e['messages'][0] as String)['id'] == rows.last.id);
        }, reason: 'the remaining tied row must still be served');
      });

      test('paced history page is not sent after leaving a group', () async {
        final (alice, bob, phone, network, relay, _) = await linkedPair();
        final id = phone.identity!.deviceId;
        final group = await bob.createGroup(title: 'History', members: [bob.contacts.single]);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.groups.any((g) => g.groupId == group.groupId);
        }, reason: 'Alice not in group');
        await alice.sendGroupMessage(groupId: group.groupId, body: 'before leaving');
        await alice.sendMessage(contact: alice.savedMessagesContact!, body: 'x' * 32000);
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, _, _) => true;
        final chat = 'group:${group.groupId}';
        final resume = await holdPage(alice, phone, {'chat': chat});
        await alice.leaveGroup(group.groupId);
        expect(alice.isActiveInGroup(alice.groups.firstWhere((g) => g.groupId == group.groupId)), isFalse);
        resume();
        expect(alice.historyPageTimersForTesting, 0);
        await queueBarrier(alice, id);
        expect(alice.queuedSyncEventsForTesting('history_page', id).where((e) => e['chat'] == chat), isEmpty);
      });

      Future<RelayEnvelope> historyEnvelope(
        MessengerController sender,
        String target,
        String id,
        Map<String, Object?> event, {
        DateTime? sentAt,
      }) {
        final identity = sender.identity!;
        final crypto = CryptoService(identityProvider: () => identity);
        return crypto.encryptPayloadEnvelope(
          kind: 'account_sync', messageId: id,
          conversationId: crypto.conversationIdFor(target),
          senderAccountId: identity.accountId, senderDeviceId: identity.deviceId,
          recipientDeviceId: target,
          contact: sender.ownDevices.singleWhere((c) => c.deviceId == target),
          plaintext: jsonEncode({'events': [event]}),
          createdAt: sentAt ?? identity.createdAt,
        );
      }

      for (final scenario in ['direct', 'saved', 'unaccepted', 'opt-out',
          'expiry', 'new ask', 'cap', 'revoke', 'reset', 'more', 'empty',
          'clock', 'in flight', 'in flight saved']) {
        test('deferred history response after ordinary timeout: $scenario', () async {
          void Function()? interrupt;
          final (alice, bob, phone, network, relay, advance) = await linkedPair(onClock: () {
            final callback = interrupt;
            interrupt = null;
            callback?.call();
          });
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final inFlight = scenario.startsWith('in flight');
          final saved = scenario == 'saved' || scenario == 'in flight saved';
          final direct = saved ? 'saved' : bob.identity!.deviceId;
          final local = saved ? me : direct;
          final outbound = (alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!);
          network.blockedPairs.add(outbound);
          relay.shouldFailStore = (_, _, _, _, _) => true;
          alice.forgetHistoryAsksForTesting();
          alice.askHistoryForTesting(peer);
          const id = 'deferred-row';
          final now = DateTime.now().toUtc();
          final row = jsonEncode(ChatMessage(
            id: id, conversationId: 'conv', senderDeviceId: saved ? peer : direct,
            recipientDeviceId: peer, body: 'deferred', outbound: saved,
            state: DeliveryState.delivered, createdAt: now.subtract(const Duration(days: 9))).toJson());
          expect(phone.importHistoryPageForTesting(me, {
            'chat': direct, 'messages': [row], 'more': false,
          }), isTrue);
          void Function()? fire;
          alice.historyWaitTimerForTesting = (delay, callback) {
            expect(delay, const Duration(hours: 1));
            final timer = Timer(delay, callback);
            fire = () { timer.cancel(); callback(); };
            return timer;
          };
          await phone.sendAccountSyncForTesting(me, {
            'type': 'history_wait', 'seconds': 3600,
            'chats': [{'chat': direct}],
          });
          await _waitForIroh(() => fire != null, reason: 'wait not scheduled');
          for (var i = 0; i < 3; i++) {
            advance(MessengerController.historyAskTimeout);
            alice.expireHistoryAsksForTesting(peer);
          }
          expect(alice.ownSyncStatus().peers.single.asked, 0);
          await _waitForIroh(() => alice.queuedSyncEventsForTesting('history_req', peer)
              .where((event) => (event['chats'] as List).single['chat'] == direct).length == 3,
            reason: 'ordinary attempts not finished');
          advance(const Duration(minutes: 51));
          expect(alice.messagesFor(local).map((m) => m.id), isNot(contains(id)));
          expect(phone.chatDigestsForTesting().containsKey(direct), isFalse);
          final before = alice.historyAsksForTesting;
          final served = phone.historyPagesServedForTesting(me);
          if (scenario == 'cap') {
            for (var n = 0; n < 10; n++) {
              alice.importHistoryPageForTesting(peer, {
                'chat': direct, 'messages': List.filled(50, 'invalid'), 'more': false,
              });
            }
          }
          final positive = scenario == 'direct' || saved && !inFlight;
          final reverse = (outbound.$2, outbound.$1);
          if (!positive) network.droppedPairs.add(reverse);
          if (scenario != 'unaccepted') network.blockedPairs.remove(outbound);
          if (inFlight) {
            // Begin decoding before the wait fires. A later successful
            // handoff cannot turn this envelope into its own reply.
            Future<RelayEnvelope> terminal(String key) =>
                historyEnvelope(phone, me, key, {
                  'type': 'history_page',
                  'chat': direct,
                  'messages': [row],
                  'more': false,
                });
            var fired = false;
            alice.afterOwnSyncDecryptionForTesting = (type) async {
              if (type != 'history_page') return;
              alice.afterOwnSyncDecryptionForTesting = null;
              fire!();
              fired = true;
              await _waitForIroh(() => phone.historyPagesServedForTesting(me) > served,
                  reason: 'deferred request was not served during decryption');
            };
            await alice.processEnvelopesForTesting([
              await terminal('early-terminal'),
            ], failOnProcessingError: true);
            expect(fired, isTrue);
            expect(alice.messagesFor(local).map((m) => m.id), isNot(contains(id)));
            await alice.processEnvelopesForTesting([
              await terminal('current-terminal'),
            ], failOnProcessingError: true);
            expect(alice.messagesFor(local).map((m) => m.id), contains(id));
            expect(alice.historyAsksForTesting, before);
            return;
          }
          fire!();
          fire!();
          if (scenario == 'unaccepted') {
            await _waitForIroh(() => alice.queuedSyncEventsForTesting('history_req', peer)
                .where((event) => (event['chats'] as List).single['chat'] == direct).length == 4);
          } else {
            await _waitForIroh(() => phone.historyPagesServedForTesting(me) > served,
                reason: 'actual deferred request was not served');
          }
          expect(alice.historyAsksForTesting, before);
          if (positive) {
            await _waitForIroh(() => alice.messagesFor(local).any((m) => m.id == id),
                timeout: const Duration(seconds: 3), reason: 'deferred page was discarded');
            expect(alice.historyAsksForTesting, before);
            expect(alice.ownSyncStatus().peers.single.asked, 0);
            expect(phone.historyPagesServedForTesting(me), served + 1);
            return;
          }
          network.blockedPairs.add(outbound);
          if (scenario == 'opt-out') {
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.messages, SyncAmount.off));
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          } else if (scenario == 'expiry') {
            advance(MessengerController.historyAskTimeout);
          } else if (scenario == 'new ask') {
            alice.askHistoryForTesting(peer);
            for (var i = 0; i < 3; i++) {
              advance(MessengerController.historyAskTimeout);
              alice.expireHistoryAsksForTesting(peer);
            }
          }
          network.droppedPairs.remove(reverse);
          final attempts = alice.historyAsksForTesting;
          Future<void>? changed;
          if (scenario == 'clock') {
            alice.afterOwnSyncDecryptionForTesting = (type) async {
              if (type == 'history_page') {
                interrupt = () {
                  final prefs = OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.messages, SyncAmount.off);
                  changed = alice.updateGlobalConnectivity(alice.identity!.connectivity.copyWith(ownDeviceSync: prefs));
                };
              }
            };
          }
          final entered = Completer<void>();
          final release = Completer<void>();
          if (scenario == 'revoke' || scenario == 'reset') {
            alice.afterOwnSyncDecryptionForTesting = (type) async {
              if (type != 'history_page' || entered.isCompleted) return;
              entered.complete();
              await release.future;
            };
          }
          await phone.sendAccountSyncBatchForTesting(me, [
            if (scenario == 'empty')
              {'type': 'history_page', 'chat': direct, 'messages': [], 'more': false},
            {
              'type': 'history_page', 'chat': direct, 'messages': [row],
              'more': scenario == 'more',
              'cursor': {'at': now.toIso8601String(), 'id': id},
            },
            {'type': 'reach', 'heard': {'deferred-done': 1}},
          ]);
          if (scenario == 'revoke' || scenario == 'reset') {
            try {
              await entered.future.timeout(const Duration(seconds: 3));
              if (scenario == 'reset') {
                await alice.resetIdentity();
              } else {
                await alice.revokeAccountDevice(peer);
              }
            } finally {
              release.complete();
            }
            await alice.pollNow();
          } else {
            await _waitForIroh(() => alice.ownReachForTesting(peer)?['deferred-done'] == 1);
          }
          if (scenario == 'clock') {
            expect(changed, isNotNull);
            await changed;
          }
          if (scenario == 'reset') {
            expect(alice.identity, isNull);
            await alice.createIdentity(displayName: 'Replacement');
          }
          expect(alice.messagesFor(local).map((m) => m.id), isNot(contains(id)));
          expect(alice.historyAsksForTesting, attempts);
        });
      }

      for (final change in [
        'finish', 'advance', 'new run', 'expiry', 'pause', 'category',
        'revoke', 'reset', 'dispose',
      ]) {
        test('owned history wait respects $change', () async {
          var stopped = false;
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceStopped: () => stopped,
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final direct = bob.identity!.deviceId;
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          alice.forgetHistoryAsksForTesting();
          alice.askHistoryForTesting(peer);
          final next = <void Function()>[];
          alice.historyWaitTimerForTesting = (delay, callback) {
            expect(delay, const Duration(hours: 1));
            final timer = Timer(delay, callback);
            next.add(() {
              timer.cancel();
              // Even a retired callback must not consume a newer owner.
              callback();
            });
            return timer;
          };
          final at = alice.identity!.createdAt.toUtc().toIso8601String();
          Map<String, String> cursor(String chat) => {'at': at, 'id': 'probe-$chat'};
          Map<String, Object?> page(String chat) => {
            'type': 'history_page', 'chat': chat, 'messages': [],
            'more': true, 'cursor': cursor(chat),
          };
          final wait = {
            'type': 'history_wait', 'seconds': 3600, 'chats': [
              for (final chat in ['saved', direct])
                {'chat': chat, 'cursor': cursor(chat)},
            ],
          };
          // The cursor requests are created while processing the first
          // envelope. No event in that envelope can answer either request.
          await phone.sendAccountSyncBatchForTesting(me, [
            page('saved'), page(direct),
            wait,
            if (change == 'finish')
              {'type': 'history_page', 'chat': 'saved', 'messages': [], 'more': false},
            if (change == 'advance')
              {...page('saved'), 'cursor': {'at': at, 'id': 'older'}},
            {'type': 'reach', 'heard': {'cursor-ready': 122}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['cursor-ready'] == 122;
          }, reason: 'initial cursor bundle not processed');
          expect(next, isEmpty);
          expect(alice.pendingHistoryWaitsForTesting, 0);
          expect(alice.ownSyncStatus().peers.single.asked, 2);
          await phone.sendAccountSyncBatchForTesting(me, [
            // Neither a mismatched echo nor a duplicate can own another timer.
            {'type': 'history_wait', 'seconds': 10, 'chats': [
              {'chat': direct, 'cursor': cursor('wrong')},
            ]},
            wait, {...wait, 'seconds': 12},
            if (change == 'finish')
              {'type': 'history_page', 'chat': 'saved', 'messages': [], 'more': false},
            if (change == 'advance')
              {...page('saved'), 'cursor': {'at': at, 'id': 'older'}},
            {'type': 'reach', 'heard': {'wait-ready': 123}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['wait-ready'] == 123;
          }, reason: 'wait bundle not processed');
          expect(next, hasLength(1));
          final superseded = change == 'finish' || change == 'advance';
          expect(alice.pendingHistoryWaitsForTesting, superseded ? 1 : 2);
          expect(alice.ownSyncStatus().peers.single.deferred, superseded ? 1 : 2);
          int requests(String chat) => alice.queuedSyncEventsForTesting('history_req', peer)
              .expand((e) => e['chats'] as List)
              .where((item) => item['chat'] == chat && item['cursor']?['at'] == at &&
                  item['cursor']?['id'] == cursor(chat)['id']).length;
          await _waitForIroh(() => requests('saved') == 1 && requests(direct) == 1,
              reason: 'missing cursor control');
          if (change == 'expiry') {
            final initial = alice.historyAsksForTesting;
            for (var i = 0; i < 3; i++) {
              advance(const Duration(minutes: 3));
              alice.expireHistoryAsksForTesting(peer);
            }
            expect(alice.historyAsksForTesting - initial, 4);
            expect(alice.ownSyncStatus().peers.single.asked, 0);
            expect(alice.ownSyncStatus().peers.single.deferred, 2);
            expect(alice.pendingHistoryWaitsForTesting, 2);
            await _waitForIroh(() => requests('saved') == 3 && requests(direct) == 3,
                reason: 'ordinary attempts must remain bounded at three');
            advance(const Duration(minutes: 51));
          } else if (change == 'new run') {
            alice.askHistoryForTesting(peer);
          } else if (change == 'pause') {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          } else if (change == 'category') {
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.saved, SyncAmount.off));
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          } else if (change == 'revoke') {
            final cert = alice.accountDevices!.deviceFor(peer)!;
            await alice.revokeAccountDevice(peer);
            await expectLater(alice.addAccountDevice(
              deviceId: peer,
              encryptionKeyBase64: cert.encryptionKeyBase64,
              signingKeyBase64: cert.signingKeyBase64,
              irohEndpointId: cert.irohEndpointId,
              name: cert.name,
              proofSignatureBase64: cert.proofSignatureBase64,
            ), throwsStateError);
          } else if (change == 'reset') {
            await alice.resetIdentity();
          } else if (change == 'dispose') {
            alice.dispose();
            stopped = true;
          }
          final retired = ['new run', 'revoke', 'reset', 'dispose'].contains(change);
          if (retired) expect(alice.pendingHistoryWaitsForTesting, 0);
          final savedBefore = requests('saved');
          final directBefore = requests(direct);
          next.single();
          next.single();
          expect(alice.pendingHistoryWaitsForTesting, 0);
          if (!retired) {
            expect(alice.ownSyncStatus().peers.single.deferred, 0);
            await _waitForIroh(() => requests(direct) > directBefore,
                reason: 'active cursor was not retried');
          }
          if (change == 'new run' || !retired) await queueBarrier(alice, peer);
          expect(requests(direct), directBefore + (retired ? 0 : 1));
          expect(requests('saved'), savedBefore + (retired || superseded || change == 'category' ? 0 : 1));
          if (change == 'pause') {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
            expect(requests(direct), directBefore + 1);
          }
        });
      }

      test('owned history wait cap preserves ordinary progress', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final me = alice.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        final chats = ['saved', bob.identity!.deviceId];
        for (var i = 0; i < 7; i++) {
          final group = await alice.createGroup(
            title: 'Group $i',
            members: [alice.contacts.single],
          );
          chats.add('group:${group.groupId}');
        }
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, _, _) => true;
        alice.forgetHistoryAsksForTesting();
        alice.askHistoryForTesting(peer);
        for (var turn = 1; turn <= 3; turn++) {
          await phone.sendAccountSyncBatchForTesting(me, [
            {'type': 'history_wait', 'seconds': 3600, 'chats': [
              for (final chat in chats) {'chat': chat},
            ]},
            {'type': 'reach', 'heard': {'cap': turn}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['cap'] == turn;
          }, reason: 'cap request not processed');
          expect(alice.pendingHistoryWaitsForTesting, min(8, turn * 4));
          final initial = alice.historyAsksForTesting;
          final active = turn == 3 ? 1 : 4;
          final status = alice.ownSyncStatus();
          expect(status.peers.single.asked, active);
          final progress = status.historyFor(0);
          expect(progress.partial, isFalse);
          expect(progress.active, turn == 3 ? 1 : 0);
          expect(progress.waiting, [5, 1, 0][turn - 1]);
          expect(
            status.peers.single.deferred + progress.active + progress.waiting,
            chats.length,
          );
          for (var i = 0; i < 3; i++) {
            advance(const Duration(minutes: 3));
            alice.expireHistoryAsksForTesting(peer);
            if (i == 0) expect(alice.historyAsksForTesting - initial, active);
          }
        }
        expect(alice.pendingHistoryWaitsForTesting, 8);
        expect(alice.ownSyncStatus().peers.single.asked, 0);
        alice.askHistoryForTesting(peer);
        expect(alice.pendingHistoryWaitsForTesting, 0);
      });

      test('paced history page preserves cursor on bounded pause refusal', () async {
        final (alice, _, phone, network, relay, _) = await linkedPair();
        final aliceId = alice.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        await alice.sendMessage(contact: alice.savedMessagesContact!, body: List.filled(32000, 'x').join());
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, _, _) => true;
        final servedBefore = alice.historyPagesServedForTesting(phoneId);
        final cursor = {'at': DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String(), 'id': 'cursor-marker'};
        await phone.sendAccountSyncBatchForTesting(aliceId, [
          {'type': 'history_req', 'chats': [for (var i = 0; i < 32; i++) {'chat': 'saved', 'cursor': cursor}]},
          {'type': 'reach', 'heard': {'page-test': 123}},
        ]);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.ownReachForTesting(phoneId)?['page-test'] == 123;
        }, reason: 'history request bundle not received');
        expect(alice.historyPageTimersForTesting, inInclusiveRange(1, 8));
        expect(alice.historyPagesServedForTesting(phoneId) - servedBefore, lessThanOrEqualTo(9));
        final refused = alice.queuedSyncEventsForTesting('history_wait', phoneId);
        expect(refused, isNotEmpty);
        final chats = refused.expand((e) => e['chats'] as List).whereType<Map>();
        expect(chats.any((item) => item['chat'] == 'saved' && item['cursor'] is Map &&
            (item['cursor'] as Map)['id'] == 'cursor-marker' && (item['cursor'] as Map)['at'] == cursor['at']), isTrue);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final before = alice.queuedSyncForTesting('history_wait', phoneId);
        await _waitForIroh(() => alice.queuedSyncForTesting('history_wait', phoneId) > before, reason: 'paced page was not refused after pause');
      });

      for (final revoke in [false, true]) {
        test('paced history page ${revoke ? 'stops on revocation' : 'continues when eligible'}', () async {
          final (alice, _, phone, network, relay, _) = await linkedPair();
          final aliceId = alice.identity!.deviceId;
          final phoneId = phone.identity!.deviceId;
          await alice.sendMessage(contact: alice.savedMessagesContact!, body: List.filled(32000, 'x').join());
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          await phone.sendAccountSyncBatchForTesting(aliceId, [
            {'type': 'history_req', 'chats': [for (var i = 0; i < 32; i++) {'chat': 'saved'}]},
            {'type': 'reach', 'heard': {'page-control': 123}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(phoneId)?['page-control'] == 123;
          }, reason: 'history request bundle not received');
          expect(alice.historyPageTimersForTesting, inInclusiveRange(1, 8));
          final before = alice.queuedSyncForTesting('history_page', phoneId);
          if (revoke) {
            await alice.revokeAccountDevice(phoneId);
            expect(alice.historyPageTimersForTesting, 0);
          }
          if (revoke) {
            expect(alice.queuedSyncForTesting('history_page', phoneId), lessThanOrEqualTo(before));
          } else {
            await _waitForIroh(() => alice.queuedSyncForTesting('history_page', phoneId) > before, reason: 'eligible paced page was not queued');
          }
        });
      }

      for (final reset in [true, false]) {
        test('paced history page cancels on ${reset ? 'reset' : 'dispose'}', () async {
          var stopped = false;
          final (alice, _, phone, network, relay, _) = await linkedPair(
            aliceStopped: () => stopped,
          );
          final aliceId = alice.identity!.deviceId;
          final phoneId = phone.identity!.deviceId;
          await alice.sendMessage(contact: alice.savedMessagesContact!, body: List.filled(32000, 'x').join());
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          await phone.sendAccountSyncBatchForTesting(aliceId, [
            {'type': 'history_req', 'chats': [for (var i = 0; i < 32; i++) {'chat': 'saved'}]},
            {'type': 'reach', 'heard': {'page-lifecycle': 123}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(phoneId)?['page-lifecycle'] == 123;
          }, reason: 'history request bundle not received');
          expect(alice.historyPageTimersForTesting, inInclusiveRange(1, 8));
          if (reset) {
            await alice.resetIdentity();
          } else {
            alice.dispose();
            stopped = true;
          }
          expect(alice.historyPageTimersForTesting, 0);
        });
      }

      test('read on one device, its notification goes on the other', () async {
        final recorder = _RecordingPlatformBridge();
        final (alice, bob, phone, _, _, advance) = await linkedPair(
          phoneBridge: recorder,
        );
        phone.setAppForegroundState(false);
        final bobId = bob.identity!.deviceId;
        await bob.sendMessage(contact: bob.contacts.single, body: 'see me');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          advance(const Duration(seconds: 5));
          return recorder.shown.any((call) => call.body == 'see me');
        }, reason: 'the phone never notified');
        final notified = recorder.shown
            .firstWhere((call) => call.body == 'see me')
            .conversationId;
        final message = alice
            .messagesFor(bobId)
            .firstWhere((m) => m.body == 'see me');
        await alice.markConversationReadThroughMessage(bobId, message);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return recorder.dismissed.contains(notified);
        }, reason: 'the phone kept the notification');
      });

      test('one that reached only the laptop shows on the phone, once, '
          'from the contact', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        // Bob reaches the laptop, not the phone.
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == phoneId;
        network.blockedPairs
          ..add((
            bob.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ))
          ..add((
            phone.identity!.irohEndpointId!,
            bob.identity!.irohEndpointId!,
          ));
        await bob.sendMessage(contact: bob.contacts.single, body: 'to both');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.messagesFor(bobId).any((m) => m.body == 'to both');
        }, reason: 'the laptop did not get it');
        // Passed on once its wait is over.
        advance(const Duration(seconds: 20));
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.messagesFor(bobId).any((m) => m.body == 'to both');
        }, reason: 'the phone never got it');
        final onPhone = phone
            .messagesFor(bobId)
            .where((m) => m.body == 'to both')
            .toList();
        expect(onPhone, hasLength(1));
        expect(onPhone.single.outbound, isFalse);
        expect(onPhone.single.senderDeviceId, bobId);
        expect(onPhone.single.route, MessageRoute.viaOwnDevice);
        // The phone does not pass it back.
        await phone.pollNow();
        await alice.pollNow();
        expect(
          alice.messagesFor(bobId).where((m) => m.body == 'to both'),
          hasLength(1),
        );
        expect(phone.queuedReceivedSyncForTesting, 0);
      });

      test(
        'what waits for a device out of reach is bounded, newest kept',
        () async {
          final saved = MessengerController.maxQueuedReceived;
          MessengerController.maxQueuedReceived = 3;
          addTearDown(() => MessengerController.maxQueuedReceived = saved);
          final (alice, bob, phone, network, relay, _) = await linkedPair();
          final bobId = bob.identity!.deviceId;
          final phoneId = phone.identity!.deviceId;
          final phoneIroh = phone.identity!.irohEndpointId!;
          // The phone is out of reach of both.
          relay.shouldFailStore = (_, _, _, _, envelope) =>
              envelope.recipientDeviceId == phoneId;
          for (final other in [alice, bob]) {
            network.blockedPairs
              ..add((other.identity!.irohEndpointId!, phoneIroh))
              ..add((phoneIroh, other.identity!.irohEndpointId!));
          }
          for (var i = 0; i < 5; i++) {
            await bob.sendMessage(contact: bob.contacts.single, body: 'm$i');
          }
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice
                    .messagesFor(bobId)
                    .where((m) => m.body.startsWith('m'))
                    .length ==
                5;
          }, reason: 'the laptop did not get them');
          expect(alice.queuedReceivedSyncForTesting, 3);
        },
      );

      test('a device does not take a contact\'s message by another device '
          'that it would refuse from the contact itself', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        // On the phone, Bob is reached over the local network only.
        final bobOnPhone = phone.contacts.firstWhere(
          (c) => c.deviceId == bobId,
        );
        await phone.updateContactRoutingPreferences(
          bobId,
          bobOnPhone.routing.copyWith(onlineEnabled: false),
        );
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == phoneId;
        network.blockedPairs
          ..add((
            bob.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ))
          ..add((
            phone.identity!.irohEndpointId!,
            bob.identity!.irohEndpointId!,
          ));
        await bob.sendMessage(contact: bob.contacts.single, body: 'not here');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.messagesFor(bobId).any((m) => m.body == 'not here');
        }, reason: 'the laptop did not get it');
        advance(const Duration(seconds: 20));
        // Passed on and taken in (acknowledged), yet not shown.
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.queuedReceivedSyncForTesting == 0;
        }, reason: 'it was never passed on');
        expect(
          phone.messagesFor(bobId).where((m) => m.body == 'not here'),
          isEmpty,
        );
      });

      for (final scope in ['Saved', 'direct']) {
      test('narrowed $scope page holds old retry and permits a fresh page', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final saved = scope == 'Saved';
        final target = saved ? alice.savedMessagesContact! : alice.contacts.single;
        final chat = saved ? 'saved' : bob.identity!.deviceId;
        await alice.sendMessage(contact: target, body: 'old-window');
        advance(const Duration(days: 8));
        final device = phone.identity!.deviceId;
        final owner = alice.identity!.deviceId;
        await alice.confirmOwnDevice(device);
        await phone.confirmOwnDevice(owner);
        await alice.sendMessage(contact: target, body: 'new-window');
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, to, _) => to == device;
        Future<void> request() => phone.sendAccountSyncBatchForTesting(owner, [
          {'type': 'history_req', 'chats': [{'chat': chat}]},
        ]);
        bool containsBody(Map<String, dynamic>? event, String body) =>
            event?['type'] == 'history_page' && (event!['messages'] as List)
                .any((row) => jsonDecode(row)['body'] == body);
        await request();
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.queuedSyncEventsForTesting('history_page', device)
              .any((event) => containsBody(event, 'old-window') && containsBody(event, 'new-window'));
        }, reason: 'initial mixed page was not queued');
        await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy
            .withCategory(saved ? SyncCategory.saved : SyncCategory.messages, SyncAmount.recent).withWindowDays(7));
        await request();
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          final pages = alice.queuedSyncEventsForTesting('history_page', device);
          return pages.any((event) => containsBody(event, 'new-window') && !containsBody(event, 'old-window'));
        }, reason: 'fresh permitted page was not queued');
        final dispatched = <Map<String, dynamic>?>[];
        alice.onOwnSyncRetrySendForTesting = dispatched.add;
        network.blockedPairs.clear();
        relay.shouldFailStore = null;
        await alice.retryUnacknowledgedMessagesNow();
        expect(dispatched.any((event) => containsBody(event, 'old-window')), isFalse);
        expect(dispatched.any((event) => containsBody(event, 'new-window')), isTrue);
      });
      }

      test('history admission rechecks settings after the clock callback', () async {
        var armed = false;
        var calls = 0;
        late MessengerController phone;
        Future<void>? changed;
        final (alice, bob, target, _, _, _) = await linkedPair(onClock: () {
          if (armed && ++calls == 2) {
            armed = false;
            final prefs = phone.identity!.connectivity.ownDeviceSync
                .withCategory(SyncCategory.messages, SyncAmount.recent).withWindowDays(7);
            changed = phone.updateGlobalConnectivity(phone.identity!.connectivity.copyWith(ownDeviceSync: prefs));
          }
        });
        phone = target;
        final chat = bob.identity!.deviceId;
        final now = DateTime.now().toUtc();
        String row(String id, int days) => jsonEncode(ChatMessage(
          id: id, conversationId: 'conv', senderDeviceId: chat,
          recipientDeviceId: phone.identity!.deviceId, body: id, outbound: false,
          state: DeliveryState.delivered, createdAt: now.subtract(Duration(days: days))).toJson());
        armed = true;
        phone.importHistoryPageForTesting(alice.identity!.deviceId, {
          'chat': chat, 'messages': [row('clock-new', 1), row('clock-old', 8)], 'more': false,
        });
        expect(changed, isNotNull);
        await changed;
        final ids = phone.messagesFor(chat).map((m) => m.id).toSet();
        expect(ids, contains('clock-new'));
        expect(ids, isNot(contains('clock-old')));
      });

      for (final saved in [false, true]) {
        test('history controls keep queued ${saved ? "Saved" : "direct"} pages narrow during a held save', () async {
          final vault = _DelayedVaultStore();
          final (alice, bob, phone, network, relay, advance) = await linkedPair(aliceVault: vault);
          final target = saved ? alice.savedMessagesContact! : alice.contacts.single;
          final chat = saved ? 'saved' : bob.identity!.deviceId;
          await alice.sendMessage(contact: target, body: 'old-held');
          advance(const Duration(days: 8));
          final device = phone.identity!.deviceId;
          final owner = alice.identity!.deviceId;
          await alice.confirmOwnDevice(device);
          await phone.confirmOwnDevice(owner);
          network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, to, _) => to == device;
          await phone.sendAccountSyncBatchForTesting(owner, [
            {'type': 'history_req', 'chats': [{'chat': chat}]},
          ]);
          bool hasOld(Map<String, dynamic>? event) =>
              event?['type'] == 'history_page' && (event!['messages'] as List)
                  .any((row) => jsonDecode(row)['body'] == 'old-held');
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.queuedSyncEventsForTesting('history_page', device).any(hasOld);
          }, reason: 'older page was not queued');
          expect(await alice.linkedHistoryEditor!.save(7, false), isTrue);
          final gate = vault.releaseWrite = Completer<void>();
          final started = vault.writeStarted = Completer<void>();
          final saving = alice.linkedHistoryEditor!.save(30, true, confirmed: true);
          await started.future;
          final sent = <Map<String, dynamic>?>[];
          alice.onOwnSyncRetrySendForTesting = sent.add;
          network.blockedPairs.clear();
          relay.shouldFailStore = null;
          try {
            await alice.retryUnacknowledgedMessagesNow();
            expect(sent.any(hasOld), isFalse);
            expect(alice.queuedSyncEventsForTesting('history_page', device).any(hasOld), isTrue);
          } finally {
            gate.complete();
          }
          expect(await saving, isTrue);
          await alice.retryUnacknowledgedMessagesNow();
          expect(sent.any(hasOld), isTrue);
        });
      }

      Future<void> idleHistory(MessengerController alice, MessengerController phone) =>
          _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            return phone.ownSyncStatus().peers.single.asked == 0 &&
                phone.ownSyncStatus().peers.single.queued == 0;
          }, reason: 'initial history incomplete');

      registerHistoryRecoveryResumeCases(linkedPair, idleHistory);

      test('short Saved history preserves all ties across three linked pages', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, phone, network, relay, advance) = await linkedPair(
          aliceVault: vault,
        );
        await idleHistory(alice, phone);
        await alice.flushPendingChanges();
        final me = alice.identity!;
        final peer = phone.identity!.deviceId;
        final base = me.createdAt.toUtc();
        final rows = List.generate(123, (n) => ChatMessage(
          id: 'short-${n.toString().padLeft(3, '0')}',
          conversationId: 'notes',
          senderDeviceId: me.deviceId,
          recipientDeviceId: me.deviceId,
          body: 'note $n',
          outbound: true,
          state: DeliveryState.delivered,
          createdAt: base.subtract(Duration(seconds: (122 - n) ~/ 7)),
        ));
        final notes = ConversationRecord(
          id: 'notes', kind: ConversationKind.direct, peerDeviceId: me.deviceId,
          messages: [...rows]..shuffle(Random(152)),
        );
        vault._snapshot = VaultSnapshot.fromJson(
          vault._snapshot.copyWith(conversations: [notes]).toJson(),
        );
        expect(vault._snapshot.conversations.single.hasDecodedHistory, isTrue);
        await alice.initialize();
        network.blockedPairs.add((alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, target, _) => target == peer;
        List<Map<String, dynamic>> pages() => alice
            .queuedSyncEventsForTesting('history_page', peer)
            .where((event) => event['chat'] == 'saved')
            .toList();
        final ids = <String>[];
        Object? cursor;
        for (var n = 0; n < 3; n++) {
          advance(const Duration(seconds: 5));
          final request = await historyEnvelope(phone, me.deviceId, 'short-page-$n', {
            'type': 'history_req',
            'chats': [{'chat': 'saved', 'cursor': ?cursor}],
          });
          await alice.processEnvelopesForTesting([request], failOnProcessingError: true);
          await _waitForIroh(() => pages().length == n + 1,
              reason: 'short Saved page $n did not reach the queue');
          final page = pages().last;
          final messages = page['messages'] as List;
          expect(messages.length, n < 2 ? 50 : 23);
          expect(page['more'], n < 2);
          ids.addAll(messages.map((row) => jsonDecode(row as String)['id'] as String));
          cursor = page['cursor'];
          expect((cursor as Map)['id'], ids.last);
        }
        expect(ids, rows.reversed.map((row) => row.id));
      });

      test('M29 concurrent revocations retain settings and all signed removals', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, phone, _, _, _) = await linkedPair(aliceVault: vault);
        await idleHistory(alice, phone);
        final id = phone.identity!.deviceId;
        final initial = alice.accountDevices!;
        final first = alice.revokeAccountDevice(id);
        final second = alice.revokeAccountDevice('dev-lost');
        final prefs = alice.identity!.connectivity;
        final disabled = prefs.ownDeviceSync.withCategory(
          SyncCategory.contacts,
          SyncAmount.off,
        );
        await Future.wait([
          first,
          second,
          alice.updateGlobalConnectivity(prefs.copyWith(ownDeviceSync: disabled)),
        ]);
        await alice.flushPendingChanges();
        for (final me in [alice.identity!, (await vault.load()).identity!]) {
          final signed = AccountDeviceList.fromJson(me.accountDeviceList)!;
          expect(signed.version, initial.version + 2);
          expect(signed.deviceFor(id), isNull);
          expect(signed.revoked.keys, containsAll([id, 'dev-lost']));
          expect(await signed.verify(me.accountKeyPublicBase64!), isTrue);
          expect(me.connectivity.ownDeviceSync.allows(SyncCategory.contacts), isFalse);
        }
        expect(alice.ownDevices, isEmpty);
      });

      test('M29 parallel signed lists preserve independent revocations', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        await idleHistory(alice, phone);
        advance(const Duration(hours: 25));
        final me = phone.identity!;
        final keys = AccountKeys(
          publicKeyBase64: me.accountKeyPublicBase64!,
          privateKeyBase64: me.accountKeyPrivateBase64!,
        );
        final initial = alice.accountDevices!;
        final lists = [
          for (final id in ['dev-left', 'dev-right'])
            await AccountDeviceList.issue(
              account: keys,
              accountId: me.accountId,
              version: initial.version + 1,
              devices: initial.devices,
              revoked: {id: DateTime.now().toUtc()},
              issuedAt: DateTime.now().toUtc(),
            ),
        ];
        await Future.wait([
          for (final list in lists)
            alice.receiveOwnDeviceListForTesting(me.deviceId, {'devices': list.toJson()}),
        ]);
        final merged = alice.accountDevices!;
        expect(merged.version, initial.version + 2);
        expect(merged.revoked.keys, containsAll(['dev-left', 'dev-right']));
        expect(await merged.verify(keys.publicKeyBase64), isTrue);
      });

      for (final change in ['paused', 'unconfirmed', 'restart', 'clock', 'cap', 'off', 'pending', 'queued', 'replay', 'reset']) {
        test('explicit Saved request refuses $change without disturbing other asks', () async {
          late MessengerController current;
          var armed = false;
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            oldSaved: true, useRatchet: change == 'replay', onClock: () {
              if (armed) {
                armed = false;
                current.forgetHistoryAsksForTesting();
              }
            });
          current = phone;
          final peer = alice.identity!.deviceId;
          await idleHistory(alice, phone);
          final source = phone.linkedHistoryEditor!.savedSource!;
          if (change == 'paused') {
            await phone.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          } else if (change == 'unconfirmed') {
            advance(const Duration(days: 31));
          } else if (change == 'restart') {
            phone.forgetHistoryAsksForTesting();
            expect(phone.linkedHistoryEditor!.savedSource, isNull);
          } else if (change == 'clock') {
            armed = true;
          } else if (change == 'cap') {
            for (var n = 0; n < 50; n++) {
              phone.importHistoryPageForTesting(peer, {
                'chat':'saved','messages':List.filled(100,null),'more':false,
              });
            }
          } else if (change == 'off') {
            await phone.updateGlobalConnectivity(phone.identity!.connectivity.copyWith(
              ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.saved, SyncAmount.off)));
          } else if (change == 'reset') {
            await phone.resetIdentity();
          } else if (change == 'queued') {
            network.blockedPairs.add((phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
            relay.shouldFailStore = (_, _, _, _, _) => true;
            phone.sendSyncStatusForTesting(peer);
            await _waitForIroh(() => phone.queuedSyncEventsForTesting('reach', peer).isNotEmpty,
                reason: 'control already pending');
          } else if (change == 'pending') {
            network.blockedPairs.add((phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
            relay.shouldFailStore = (_, _, _, _, _) => true;
            phone.askHistoryForTesting(peer);
            await _waitForIroh(() => phone.queuedSyncEventsForTesting('history_req', peer).isNotEmpty,
                reason: 'pending request missing');
          }
          final before = phone.historyAsksForTesting;
          final queued = phone.queuedSyncEventsForTesting('history_req', peer);
          expect(source.start(), isFalse);
          expect(armed, isFalse);
          expect(phone.historyAsksForTesting, before);
          expect(phone.queuedSyncEventsForTesting('history_req', peer), queued);
          if (change == 'replay') {
            advance(const Duration(minutes: 31));
            expect(source.start(), isTrue);
          }
          if (change == 'pending') {
            expect(phone.linkedHistoryEditor!.savedSource!.start(), isFalse);
            expect(phone.historyAsksForTesting, before);
          }
        });
      }

      final runLegacy = legacyHistoryForTesting;
      if (runLegacy != null) {
        Future<void> mixedHistory(Duration? outage) async {
          final root = await Directory.systemTemp.createTemp('mixed-history-');
          addTearDown(() => root.delete(recursive: true));
          final left = _MemoryVaultStore();
          final right = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceVault: left,
            phoneVault: right,
          );
          await idleHistory(alice, phone);
          final group = await alice.createGroup(
            title: 'Mixed version history',
            members: [alice.contacts.single],
          );
          final mirror = 'group:${group.groupId}';
          final direct = bob.identity!.deviceId;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(bob.pollNow());
            unawaited(phone.pollNow());
            return phone.groups.any((g) =>
                g.groupId == group.groupId &&
                g.mirroredVia == alice.identity!.deviceId);
          }, reason: 'Missing initial group mirror');
          final a = alice.identity!;
          final b = phone.identity!;
          network.blockedPairs.addAll([
            (a.irohEndpointId!, b.irohEndpointId!),
            (b.irohEndpointId!, a.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, target, _) =>
              target == a.deviceId || target == b.deviceId;
          // Start with a real link but no advertised support for request ids.
          // Only the historical controller runs on the other side from here.
          await alice.flushPendingChanges();
          await phone.flushPendingChanges();
          final seed = await left.load();
          await left.save(seed.copyWith(
            contacts: [
              for (final c in seed.contacts)
                if (c.ownDevice)
                  c.copyWith(
                    featureCapabilityVersion: 1,
                    featureCapabilities: const [],
                  )
                else
                  c,
            ],
            pendingAckDeliveries: const [],
            historyRecovery: const [],
          ));
          await alice.initialize();
          final old = _HistoryDisk(root);
          await old.save((await right.load()).copyWith(
            pendingAckDeliveries: const [],
            historyRecovery: const [],
          ));
          await alice.sendMessage(
            contact: alice.savedMessagesContact!,
            body: 'Saved by current controller',
          );
          await alice.sendMessage(
            contact: alice.contacts.single,
            body: 'Mixed direct message',
          );
          await alice.sendGroupMessage(
            groupId: group.groupId,
            body: 'Mixed group message',
          );
          DateTime? resumedAt;
          if (outage != null) {
            // Exceed the default confirmation limit while retaining the
            // direct and group messages within the 30-day recent window.
            await alice.flushPendingChanges();
            advance(outage);
            resumedAt = DateTime.now().toUtc().add(outage);
            await alice.initialize();
            expect(alice.unconfirmedOwnDevices.single.deviceId, b.deviceId);
            expect(alice.queuedSyncForTesting('history_req', b.deviceId), 0);
            await alice.confirmOwnDevice(b.deviceId);
            expect(alice.unconfirmedOwnDevices, isEmpty);
          }
          alice.askHistoryForTesting(b.deviceId);
          Future<Map<String, dynamic>> take(String type, String chat) async {
            List<Map<String, dynamic>> pending() => alice
                .queuedSyncEventsForTesting(type, b.deviceId)
                .where((event) => type == 'history_req'
                    ? (event['chats'] as List).single['chat'] == chat
                    : event['chat'] == chat)
                .toList();
            await _waitForIroh(() => pending().isNotEmpty, reason: 'current $type');
            return pending().single;
          }

          final ask = await take('history_req', 'saved');
          expect((ask['chats'] as List).single, {'chat': 'saved'});
          final outgoing = await historyEnvelope(
            alice, b.deviceId, 'ask-current', ask, sentAt: resumedAt,
          );
          final served = <String>{};
          final reply = await runLegacy(root, a.deviceId, outgoing.toJson(), resumedAt, (chat, request) async {
            expect(['saved', direct, mirror], contains(chat));
            expect(served.add(chat), isTrue);
            await alice.processEnvelopesForTesting([
              RelayEnvelope.fromJson(request),
            ], failOnProcessingError: true);
            final page = await take('history_page', chat);
            expect(page.containsKey('rid'), isFalse);
            expect(page['more'], isFalse);
            final texts = (page['messages'] as List)
                .map((item) => jsonDecode(item as String)['body']);
            expect(texts, contains(chat == mirror
                ? 'Mixed group message'
                : chat == direct
                ? 'Mixed direct message'
                : 'Saved by current controller'));
            return (await historyEnvelope(
              alice, b.deviceId, 'page-current-${served.length}', page,
              sentAt: resumedAt,
            )).toJson();
          });
          expect(served, {'saved', direct, mirror});
          final received = RelayEnvelope.fromJson(reply);
          final initial = alice.ownSyncStatus().peers.single.asked;
          expect(initial, 3);
          await alice.processEnvelopesForTesting([received], failOnProcessingError: true);
          expect(alice.ownSyncStatus().peers.single.asked, initial - 1);
          await alice.flushPendingChanges();
          if (outage != null) {
            await alice.initialize();
            await alice.processEnvelopesForTesting(
              [received], failOnProcessingError: true,
            );
            await alice.flushPendingChanges();
          }
          for (final image in [await left.load(), await old.load()]) {
            final groups = image.conversations.where((c) => c.kind == ConversationKind.group);
            final directs = image.conversations.where((c) => c.peerDeviceId == direct);
            expect(groups.expand((c) => c.messages)
                .where((m) => m.body == 'Mixed group message'), hasLength(1));
            expect(directs.expand((c) => c.messages)
                .where((m) => m.body == 'Mixed direct message'), hasLength(1));
            final notes = image.conversations.expand((c) => c.messages)
                .where((m) => m.body.startsWith('Saved by '));
            expect(notes.map((m) => m.body), unorderedEquals([
              'Saved by public controller',
              'Saved by current controller',
            ]));
          }
        }

        test(
          'M33 public history exchanges Saved, direct and mirrored group pages',
          () => mixedHistory(null),
        );
        test(
          'M33 public history resumes after 21 days and both confirmations',
          () => mixedHistory(const Duration(days: 21)),
        );
      }

      const profileSamples = int.fromEnvironment('CONEST_PAGE_SAMPLES');
      if (Platform.environment['CONEST_CHECK_MODE'] != null || profileSamples > 0) {
        Future<void> benchmark(
          int pages,
          int sample, {
          bool accounting = _HistoryDisk.defaultAccounting,
        }) async {
          final root = await Directory.systemTemp.createTemp('m33-pages-');
          addTearDown(() => root.delete(recursive: true));
          final disk = _HistoryDisk(root, accounting: accounting);
          final (alice, _, phone, network, relay, _) = await linkedPair(aliceVault: disk);
          await idleHistory(alice, phone);
          final a = alice.identity!;
          final b = phone.identity!;
          network.blockedPairs.addAll([
            (a.irohEndpointId!, b.irohEndpointId!),
            (b.irohEndpointId!, a.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, to, _) => to == b.deviceId;
          alice.askHistoryForTesting(b.deviceId);
          await _waitForIroh(() =>
              alice.queuedSyncEventsForTesting('history_req', b.deviceId).length == 2);
          final envelopes = <RelayEnvelope>[];
          for (var n = 0; n < pages; n++) {
            final rows = List.generate(50, (j) {
              final i = 50 * n + j;
              return ChatMessage(id: 'row-$i', conversationId: 'conv',
                  senderDeviceId: a.deviceId, recipientDeviceId: a.deviceId,
                  body: 'Linked history benchmark row $i', outbound: true,
                  state: DeliveryState.delivered,
                  createdAt: a.createdAt.subtract(Duration(seconds: i + 1)));
            });
            envelopes.add(await historyEnvelope(phone, a.deviceId, 'page-$n', {
              'type': 'history_page', 'chat': 'saved',
              'messages': rows.map((r) => jsonEncode(r.toJson())).toList(),
              'more': n != pages - 1,
              if (n != pages - 1) 'cursor': {
                'id': rows.last.id, 'at': rows.last.createdAt.toIso8601String(),
              },
            }));
          }
          await alice.flushPendingChanges();
          final initial = alice.historyAsksForTesting;
          final start = alice.historyCoreForTesting;
          int cpu() {
            final fields = File('/proc/self/stat').readAsStringSync().split(') ').last.split(' ');
            return int.parse(fields[11]) + int.parse(fields[12]);
          }
          disk.durations.clear();
          disk.captureUs.clear();
          disk.reused.clear();
          disk.encoded.clear();
          const compare = bool.fromEnvironment('CONEST_VERIFY_PAGE_JSON');
          late VaultSnapshot last;
          if (compare) disk.before = (snapshot) async { last = snapshot; };
          var notifications = 0;
          alice.addListener(() => notifications++);
          final ticks = cpu();
          final pagesUs = <int>[];
          final time = Stopwatch()..start();
          for (final page in envelopes) {
            final at = time.elapsedMicroseconds;
            await alice.processEnvelopesForTesting([page], failOnProcessingError: true);
            pagesUs.add(time.elapsedMicroseconds - at);
          }
          await alice.flushPendingChanges();
          time.stop();
          final used = cpu() - ticks;
          final rss = ProcessInfo.currentRss;
          final read = Stopwatch()..start();
          final data = await _HistoryDisk(root, accounting: accounting).load();
          read.stop();
          final messages = data.conversations.expand((c) => c.messages)
              .where((m) => m.id.startsWith('row-'));
          expect(messages.length, pages * 50);
          expect(messages.map((m) => m.id).toSet(), hasLength(pages * 50));
          expect(alice.historyAsksForTesting - initial, pages - 1);
          expect(alice.ownSyncStatus().peers.single.asked, 1);
          final core = alice.historyCoreForTesting;
          final mode = Platform.environment['CONEST_CHECK_MODE'];
          if (mode != null) expect(core.$1, mode == 'native' || mode == 'full');
          expect(core.$3 - start.$3, pages);
          expect(core.$4 - start.$4, pages);
          final codec = Platform.environment['CONEST_ENVELOPE_NATIVE'];
          if (codec != null) expect(VaultEnvelope.isNative, codec == '1');
          expect(disk.durations, hasLength(pages));
          if (compare) {
            // Diagnostics run separately from timing comparisons. Compare
            // both encoders on exactly the snapshot given to the writer,
            // then check the authenticated bytes actually stored.
            final direct = last.toJson();
            final expected = jsonEncode(direct);
            final deferred = jsonEncode(last.captureForVaultWorker());
            expect(expected == deferred, isTrue, reason: 'Captured rows differ');
            final key = FileVaultKeyProvider(
              fileProvider: () async => File('${root.path}/key'),
            );
            final raw = await VaultEnvelope.decode(
              await File('${root.path}/vault').readAsBytes(),
              key: await key.readOrCreateKey(),
            );
            if (disk.enableSyncAccountingTrial) {
              // VaultStore adds the authenticated generation after capture.
              final marker = data.syncAccountingMarker as List;
              expect(marker[0], 2);
              expect(marker[6], hashes.sha256.convert(utf8.encode(jsonEncode([
                direct['syncQuotaV1'], direct['historyServiceV1'],
              ]))).toString());
              direct['syncAccountingV2'] = marker;
            }
            expect(utf8.decode(raw) == jsonEncode(direct), isTrue, reason: 'Stored rows differ');
            // Emit lengths only, never actual vault contents.
            // ignore: avoid_print
            print('M33_LENGTHS ${jsonEncode({
              for (final entry in direct.entries)
                entry.key: utf8.encode(jsonEncode(entry.value)).length,
            })}');
          }
          // ignore: avoid_print
          print('M33_BENCH ${jsonEncode({
            'sample': sample, 'notifications': notifications,
            'accounting': disk.enableSyncAccountingTrial,
            'envelope': VaultEnvelope.isNative,
            'worker_rows': const bool.fromEnvironment('CONEST_VAULT_WORKER_ROWS'),
            'parallel': const bool.fromEnvironment('CONEST_VAULT_PARALLEL'),
            'capture_us': disk.captureUs,
            'row_checks': VaultStore.rowChecksEnabled,
            'reused_bytes': disk.reused,
            'rotate_2m': VaultStore.buffersBackup(2 * 1024 * 1024),
            'append': VaultStore.appendRowsEnabled,
            'append_native': VaultStore.nativeAppendAvailable,
            'encoded_reuse': disk.encoded,
            'vault_bytes': await File('${root.path}/vault').length(),
            'rows': messages.length, 'pages': envelopes.length,
            'native': core.$1, 'commands': core.$2 - start.$2,
            'page_us': pagesUs, 'save_samples_us': disk.durations,
            'elapsed_us': time.elapsedMicroseconds, 'cpu_ticks': used, 'rss': rss,
            'max_rss': ProcessInfo.maxRss, 'reopen_us': read.elapsedMicroseconds,
            'writes': disk.durations.length,
            'save_us': disk.durations.fold<int>(0, (a, b) => a + b),
          })}');
        }

        if (Platform.environment['CONEST_CHECK_MODE'] != null) {
          test('M33 encrypted page benchmark', () => benchmark(10, 0));
        }
        if (profileSamples > 0) {
          const pages = int.fromEnvironment('CONEST_PAGE_COUNT', defaultValue: 10);
          RangeError.checkValueInInterval(profileSamples, 1, 32);
          RangeError.checkValueInInterval(pages, 1, 40);
          for (var n = 0; n < profileSamples; n++) {
            if (const bool.fromEnvironment('CONEST_PAGE_PAIRED')) {
              // Keep both arms on one compilation and alternate their order.
              for (final on in n.isEven ? [false, true] : [true, false]) {
                test(
                  'M33 repeated encrypted pages $n accounting=$on',
                  () => benchmark(pages, n, accounting: on),
                );
              }
            } else {
              test('M33 repeated encrypted pages $n', () => benchmark(pages, n));
            }
          }
        }
      }

      for (final saved in [false, true]) {
        final scope = saved ? 'Saved' : 'direct';
        test('history range rejects crossed $scope replies before import', () async {
          final vault = _DelayedVaultStore();
          final (alice, bob, phone, network, relay, advance) =
              await linkedPair(aliceVault: vault);
          await idleHistory(alice, phone);
          final self = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final chat = saved ? 'saved' : bob.identity!.deviceId;
          final id = saved ? self : chat;
          network.blockedPairs.addAll([
            (alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!),
            (phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, to, _) => to == peer;
          await legacyHistoryPeer(alice, vault, peer);
          alice.askHistoryForTesting(peer);
          expect(alice.historyRequestIdForTesting(peer, chat), isNull);
          await _waitForIroh(
            () => alice.queuedSyncEventsForTesting('history_req', peer).length == 2,
            reason: 'initial requests not held',
          );
          await alice.flushPendingChanges();
          final start = alice.historyAsksForTesting;
          final at = alice.identity!.createdAt.toUtc().add(
            saved ? const Duration(hours: 1) : const Duration(minutes: -1),
          );
          String row(String key, {int offset = 0}) => jsonEncode(ChatMessage(
            id: key, conversationId: 'conv', senderDeviceId: id,
            recipientDeviceId: self, body: key, outbound: saved,
            state: DeliveryState.delivered,
            createdAt: at.add(Duration(microseconds: offset)),
          ).toJson());
          Future<void> page(List<String> rows, {String? tail, bool more = false}) async {
            final offset = relay.storedEnvelopes.length;
            await phone.sendAccountSyncBatchForTesting(self, [
              {
                'type': 'history_page', 'chat': chat, 'messages': rows, 'more': more,
                if (tail != null) 'cursor': {'at': at.toIso8601String(), 'id': tail},
              },
            ]);
            final reply = relay.storedEnvelopes.skip(offset).firstWhere(
              (e) => e.kind == 'account_sync' && e.senderDeviceId == peer,
            );
            await alice.processEnvelopesForTesting([reply], failOnProcessingError: true);
          }
          int active() => alice.ownSyncStatus().peers.single.asked;
          Iterable<String> ids() => alice.messagesFor(id).map((m) => m.id);
          await page([row('middle')], tail: 'middle', more: true);
          expect(alice.historyAsksForTesting, start + 1);
          expect(ids(), contains('middle'));
          if (saved) {
            // A future timestamp must be compared before local clamping.
            await page([row('early'), row('ahead', offset: 1)], tail: 'early', more: true);
          } else {
            // Even a duplicate row can close a later slot.
            await page([row('middle')]);
          }
          expect(active(), 2);
          expect(alice.historyAsksForTesting, start + 1);
          expect(ids(), isNot(contains('early')));
          expect(ids(), isNot(contains('ahead')));
          advance(MessengerController.historyAskTimeout);
          alice.expireHistoryAsksForTesting(peer);
          expect(alice.historyAsksForTesting, start + 3);
          await page([], tail: 'middle');
          expect(active(), 2);
          await page([row('early'), row('newer')]);
          expect(active(), 2);
          expect(ids(), isNot(contains('early')));
          expect(ids(), isNot(contains('newer')));
          await page([row('earlier'), row('z', offset: -1)]);
          expect(active(), 1);
          expect(ids(), containsAll(['middle', 'earlier', 'z']));
          expect(vault._snapshot.conversations.expand((c) => c.messages)
              .where((m) => m.id == 'earlier'), hasLength(1));
        });
      }

      test('history range charges rejected replays until the direct cap', () async {
        final vault = _MemoryVaultStore();
        final (alice, bob, phone, _, _, _) = await linkedPair(aliceVault: vault);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await legacyHistoryPeer(alice, vault, phone.identity!.deviceId);
        final chat = bob.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        alice.forgetHistoryAsksForTesting();
        final row = jsonEncode(ChatMessage(
          id: 'outside', conversationId: 'conv', senderDeviceId: chat,
          recipientDeviceId: alice.identity!.deviceId, body: 'late',
          outbound: false, state: DeliveryState.delivered,
          createdAt: alice.identity!.createdAt,
        ).toJson());
        final bound = alice.identity!.createdAt.subtract(const Duration(seconds: 1));
        alice.importHistoryPageForTesting(peer, {
          'chat': chat, 'messages': [], 'more': true,
          'cursor': {'at': bound.toIso8601String(), 'id': 'b'},
        });
        expect(alice.historyRequestIdForTesting(peer, chat), isNull);
        for (var n = 1; n <= 10; n++) {
          expect(alice.importHistoryPageForTesting(peer, {
            'chat': chat, 'messages': List.filled(50, row), 'more': false,
          }), isFalse);
          expect(alice.ownSyncStatus().peers.single.asked, n < 10 ? 1 : 0);
        }
        expect(alice.messagesFor(chat).where((m) => m.id == 'outside'), isEmpty);
      });

      test('history range drops a page when a retry takes its slot during parsing', () async {
        void Function()? interrupt;
        final vault = _MemoryVaultStore();
        final (alice, _, phone, _, _, advance) = await linkedPair(aliceVault: vault, onClock: () {
          final callback = interrupt;
          interrupt = null;
          callback?.call();
        });
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await legacyHistoryPeer(alice, vault, phone.identity!.deviceId);
        final peer = phone.identity!.deviceId;
        alice.forgetHistoryAsksForTesting();
        alice.importHistoryPageForTesting(peer, {
          'chat': 'saved', 'messages': [], 'more': true,
          'cursor': {'at': '2026-01-02T00:00:00Z', 'id': 'b'},
        });
        final asks = alice.historyAsksForTesting;
        advance(MessengerController.historyAskTimeout);
        interrupt = () => alice.expireHistoryAsksForTesting(peer);
        alice.importHistoryPageForTesting(peer, {
          'chat': 'saved', 'messages': [], 'more': false,
        });
        expect(alice.historyAsksForTesting, asks + 1);
        expect(alice.ownSyncStatus().peers.single.asked, 1);
        // No proof of the range when the bounded parser cannot see all rows.
        alice.importHistoryPageForTesting(peer, {
          'chat': 'saved',
          'messages': List.filled(MessengerController.historyPageMessages * 2 + 1, null),
          'more': false,
        });
        expect(alice.ownSyncStatus().peers.single.asked, 1);
      });

      test(
        'M33 missing metered evidence preserves direct messages and Wi-Fi history',
        () async {
          final root = _tempDirRemovedAfterTest('m33-metered-');
          const plugged = PowerState(hasBattery: true, charging: true);
          final power = _MutablePower(plugged);
          final energy = EnergyPolicy(source: power, isPhone: false);
          final disk = VaultStore(
            vaultFileProvider: () async => File('${root.path}/vault'),
            keyProvider: FileVaultKeyProvider(
              fileProvider: () async => File('${root.path}/key'),
            ),
          );
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: disk,
            aliceEnergyPolicy: energy,
          );
          await idleHistory(alice, phone);
          final me = alice.identity!;
          final sibling = phone.identity!;
          final peer = sibling.deviceId;
          network.blockedPairs.addAll([
            (me.irohEndpointId!, sibling.irohEndpointId!),
            (sibling.irohEndpointId!, me.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, target, _) => target == peer;
          Future<void> deliver(String id) async {
            alice.forgetHistoryAsksForTesting();
            alice.askHistoryForTesting(peer);
            final row = ChatMessage(
              id: id,
              conversationId: 'self',
              body: id,
              senderDeviceId: me.deviceId,
              recipientDeviceId: me.deviceId,
              outbound: true,
              state: DeliveryState.delivered,
              createdAt: me.createdAt,
            );
            final page = await historyEnvelope(phone, me.deviceId, id, {
              'type': 'history_page',
              'chat': 'saved',
              'more': false,
              'rid': ?alice.historyRequestIdForTesting(peer, 'saved'),
              'messages': [jsonEncode(row.toJson())],
            });
            await alice.processEnvelopesForTesting(
              [page], failOnProcessingError: true,
            );
            await alice.flushPendingChanges();
          }

          await deliver('before-loss');
          final marker = (await disk.load()).syncAccountingMarker as List;
          await File('${root.path}/vault.sync-bound/${marker[1]}').delete();
          await alice.initialize();
          alice.onConnectivityChanged(interfaceLabel: 'mobile');
          expect(alice.ownSyncStatus().history.allowed, isFalse);
          expect(alice.ownSyncStatus().history.limit, SyncLimit.historyAccounting);
          expect(alice.ownDeviceSyncPermission.limit, SyncLimit.historyAccounting);
          expect(alice.ownSyncStatus().quota!.historyLimit, isNull);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          expect(alice.ownSyncStatus().history.limit, SyncLimit.paused);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          alice.setAppForegroundState(true);
          power.state = const PowerState(
            hasBattery: true,
            charging: false,
            batteryPercent: 5,
          );
          await energy.refresh(force: true);
          expect(alice.ownSyncStatus().history.limit, SyncLimit.lowBattery);
          power.state = const PowerState(
            hasBattery: true,
            charging: false,
            batterySaver: true,
          );
          await energy.refresh(force: true);
          expect(alice.ownSyncStatus().history.limit, SyncLimit.batterySaver);
          power.state = plugged;
          await energy.refresh(force: true);
          expect(alice.ownSyncStatus().history.limit, SyncLimit.historyAccounting);
          await deliver('held-on-mobile');
          expect(alice.messagesFor(me.deviceId).map((m) => m.id),
              isNot(contains('held-on-mobile')));
          await alice.sendMessage(
            contact: alice.contactByDeviceId(bob.identity!.deviceId)!,
            body: 'ordinary direct while held',
          );
          await _waitForIroh(() {
            unawaited(bob.pollNow());
            return bob.messagesFor(me.deviceId)
                .any((m) => m.body == 'ordinary direct while held');
          });
          alice.onConnectivityChanged(interfaceLabel: 'wifi');
          expect(alice.ownSyncStatus().history.allowed, isTrue);
          expect(alice.ownDeviceSyncPermission.allowed, isTrue);
          await deliver('restored-on-wifi');
          final ids = alice.messagesFor(me.deviceId).map((m) => m.id);
          expect(ids, containsAll(['before-loss', 'restored-on-wifi']));
          expect(ids, isNot(contains('held-on-mobile')));
          alice.onConnectivityChanged(interfaceLabel: 'mobile');
          expect(alice.ownSyncStatus().history.allowed, isFalse);
        },
      );

      test(
        'M33 authenticated history quota survives restart and rolls over only once',
        () async {
          final root = await Directory.systemTemp.createTemp('m33-daily-');
          addTearDown(() => root.delete(recursive: true));
          final disk = _HistoryDisk(root);
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: disk,
          );
          await idleHistory(alice, phone);
          final me = alice.identity!;
          final other = phone.identity!;
          final peer = other.deviceId;
          network.blockedPairs.addAll([
            (me.irohEndpointId!, other.irohEndpointId!),
            (other.irohEndpointId!, me.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, target, _) => target == peer;
          Future<void> deliver(String key) async {
            alice.askHistoryForTesting(peer);
            final row = ChatMessage(
              id: key,
              conversationId: 'self',
              body: key,
              senderDeviceId: me.deviceId,
              recipientDeviceId: me.deviceId,
              outbound: true,
              state: DeliveryState.delivered,
              createdAt: me.createdAt,
            );
            final page = await historyEnvelope(phone, me.deviceId, key, {
              'type': 'history_page',
              'chat': 'saved',
              'more': false,
              'rid': ?alice.historyRequestIdForTesting(peer, 'saved'),
              'messages': [jsonEncode(row.toJson())],
            });
            await alice.processEnvelopesForTesting([
              page,
            ], failOnProcessingError: true);
            await alice.flushPendingChanges();
          }

          await deliver('day-one');
          final snapshot = await disk.load();
          final record = snapshot.syncQuota as List;
          final row = (record[3] as List).single as List;
          expect(row[1], greaterThan(0));
          expect(alice.ownSyncStatus().quota!.receivedHistory, row[1]);
          expect(row[0], isNot(peer));
          expect(
            alice.messagesFor(me.deviceId).any((m) => m.id == 'day-one'),
            isTrue,
          );
          // Keep the first peer's actual charge. A second sibling has
          // exhausted the remaining bytes of the shared account ceiling.
          final exhausted = [
            1,
            record[1],
            record[2],
            [
              row,
              ['a' * 64, (32 << 20) - (row[1] as int), 0, 0, 0],
            ],
          ];
          await disk.save(snapshot.copyWith(syncQuota: exhausted));
          await alice.initialize();
          await deliver('blocked');
          final usage = alice.ownSyncStatus().quota!;
          expect(usage.receivedHistory, 32 << 20);
          expect(usage.historyLimit, usage.receivedHistory);
          expect(
            alice.messagesFor(me.deviceId).any((m) => m.id == 'blocked'),
            isFalse,
          );
          expect(alice.ownSyncStatus().peers.single.asked, 2);
          final locked = await disk.load();
          expect(locked.syncQuota, exhausted);
          advance(const Duration(days: 1));
          expect(alice.ownSyncStatus().quota!.receivedHistory, 0);
          await deliver('day-two');
          expect(
            alice.messagesFor(me.deviceId).any((m) => m.id == 'day-two'),
            isTrue,
          );
          final next = (await disk.load()).syncQuota as List;
          expect(next[2], record[2] + 1);
          expect((next[3] as List).single[0], row[0]);
          advance(const Duration(days: -1));
          await deliver('adjusted');
          final adjusted = (await disk.load()).syncQuota as List;
          expect(adjusted[2], next[2]);
          expect(
            (adjusted[3] as List).single[1],
            greaterThan((next[3] as List).single[1]),
          );
        },
      );

      if (_historyIdsEnabledForTest && _historyWindowEnabledForTest) {
        for (final enabled in [SyncCategory.messages, SyncCategory.saved]) {
          test('M33 negotiated digest retains only ${enabled.name} after restart', () async {
            final vault = _MemoryVaultStore();
            final (alice, bob, phone, network, relay, advance) = await linkedPair(
              aliceVault: vault,
            );
            await idleHistory(alice, phone);
            final device = phone.identity!.deviceId;
            final direct = bob.identity!.deviceId;
            final kept = enabled == SyncCategory.saved ? 'saved' : direct;
            final off = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent);
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
            const summary = [1, '0123456789abcdef'];
            final request = {
              'type': 'history_req',
              'chats': [{'chat': direct}, {'chat': 'saved'}],
            };
            alice.queueOwnSyncForTesting(device, {
              'type': 'digest',
              'chats': {
                direct: summary,
                'saved': summary,
                'dev-aaaaaaaaaaaaaaaaaaaa': summary,
                'group:grp-former': summary,
              },
            });
            alice.queueOwnSyncForTesting(device, request);
            await outboundPrefs(alice, off);
            await alice.flushPendingChanges();
            final snapshot = await vault.load();
            PendingAckDelivery digest(VaultSnapshot state) =>
                state.pendingAckDeliveries.singleWhere((entry) =>
                    entry.targetDeviceId == device &&
                    entry.payload?.plaintext.contains('"type":"digest"') == true);
            final original = digest(snapshot);
            await vault.save(snapshot.copyWith(
              contacts: [
                for (final c in snapshot.contacts)
                  if (c.ownDevice)
                    c.copyWith(
                      featureCapabilityVersion: 1,
                      featureCapabilities: [
                        ApplicationCapability.ownHistoryRequestV1,
                        ApplicationCapability.ownHistoryWindowV1,
                      ],
                    )
                  else
                    c,
              ],
            ));
            await alice.initialize();
            final attempted = <Map<String, dynamic>>[];
            alice.onOwnSyncRetrySendForTesting = (event) {
              if (event?['type'] == 'digest' || event?['type'] == 'history_req') {
                attempted.add(event!);
              }
            };
            final done = Completer<void>();
            alice.onOwnSyncRetryPassDoneForTesting = () {
              if (!done.isCompleted) done.complete();
            };
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
            await done.future.timeout(const Duration(seconds: 10));
            alice.onOwnSyncRetryPassDoneForTesting = null;
            await alice.retryPendingAckDeliveriesForTesting();
            expect(attempted, isEmpty);
            expect(digest(await vault.load()).payload!.messageId,
                original.payload!.messageId);
            final route = (alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!);
            network.blockedPairs.add(route);
            relay.shouldFailStore = (_, _, _, target, _) => target == device;
            advance(const Duration(minutes: 1));
            await outboundPrefs(alice, off.withCategory(enabled, SyncAmount.all));
            await alice.retryPendingAckDeliveriesForTesting();
            await alice.flushPendingChanges();
            final projected = {
              'type': 'digest',
              'chats': {kept: summary},
            };
            expect(attempted, isNotEmpty);
            expect(attempted, everyElement(equals(projected)));
            final retry = digest(await vault.load());
            expect(retry.payload!.messageId, isNot(original.payload!.messageId));
            expect(retry.payload!.createdAt, original.payload!.createdAt);
            expect(retry.attempts, greaterThan(original.attempts));
            expect(alice.queuedSyncEventsForTesting('digest', device), [projected]);
            expect(alice.queuedSyncEventsForTesting('history_req', device), [request]);
            network.blockedPairs.remove(route);
            relay.shouldFailStore = null;
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
            await alice.retryPendingAckDeliveriesForTesting();
            expect(attempted, contains(equals(request)));
            expect(alice.queuedSyncForTesting('history_req', device), 0);
          });
        }
      }

      if (_historyIdsEnabledForTest) {
        for (final scenario in [
          'legacy',
          'negotiated',
          'malformed range',
          'inbound frame',
          'inclusive cursor',
          'overlapping scopes',
          if (_historyWindowEnabledForTest) ...[
            'window with older sibling',
            'window after restart',
            'window withdrawn',
          ],
          'wait replacement',
          'wait cursor',
          'wait delete',
          'restart',
          'retry',
          'withdrawn',
        ]) {
          test('M33 history token $scenario over authenticated sync', () async {
            final root = await Directory.systemTemp.createTemp('m33-request-');
            addTearDown(() => root.delete(recursive: true));
            final left = _HistoryDisk(
              await Directory('${root.path}/left').create(),
            );
            final right = _HistoryDisk(
              await Directory('${root.path}/right').create(),
            );
            final (alice, _, phone, network, relay, advance) = await linkedPair(
              aliceVault: left,
              phoneVault: right,
            );
            await idleHistory(alice, phone);
            final me = alice.identity!;
            final peer = phone.identity!;
            final from = peer.deviceId;
            final to = me.deviceId;
            network.blockedPairs.addAll([
              (me.irohEndpointId!, peer.irohEndpointId!),
              (peer.irohEndpointId!, me.irohEndpointId!),
            ]);
            relay.shouldFailStore = (_, _, _, target, _) =>
                target == to || target == from;
            final windowCase = scenario.startsWith('window ');
            final window = windowCase && scenario != 'window with older sibling';
            if (windowCase) {
              await alice.updateGlobalConnectivity(me.connectivity.copyWith(
                ownDeviceSync: OwnDeviceSyncPrefs.legacy.withWindowDays(7)
                    .withCategory(SyncCategory.saved, SyncAmount.recent),
              ));
              advance(const Duration(days: -8));
              await phone.sendMessage(contact: phone.savedMessagesContact!, body: 'before the requested window');
              advance(const Duration(days: 8));
              await phone.sendMessage(contact: phone.savedMessagesContact!, body: 'inside the requested window');
            }
            Future<void> configure(
              _HistoryDisk store,
              MessengerController app,
              bool enabled,
            ) async {
              await app.flushPendingChanges();
              final snapshot = await store.load();
              List<ConversationRecord>? conversations;
              if (scenario == 'inbound frame' && identical(app, phone)) {
                final seed = ChatMessage(
                  id: 'full-frame',
                  conversationId: 'self',
                  senderDeviceId: from,
                  recipientDeviceId: from,
                  body: '',
                  outbound: true,
                  state: DeliveryState.delivered,
                  createdAt: peer.createdAt.toUtc(),
                );
                final size = 48 * 1024 - jsonEncode(seed.toJson(forSync: true)).length;
                conversations = [
                  for (final c in snapshot.conversations)
                    if (c.peerDeviceId != from) c,
                  ConversationRecord(
                    id: 'self',
                    kind: ConversationKind.direct,
                    peerDeviceId: from,
                    messages: [seed.copyWith(body: 'Я${'x' * (size - 1)}')],
                  ),
                ];
              }
              await store.save(
                snapshot.copyWith(
                  conversations: conversations,
                  contacts: [
                    for (final c in snapshot.contacts)
                      if (c.ownDevice)
                        c.copyWith(
                          featureCapabilityVersion: 1,
                          featureCapabilities: [
                            if (enabled) ApplicationCapability.ownHistoryRequestV1,
                            if (enabled && window) ApplicationCapability.ownHistoryWindowV1,
                          ],
                        )
                      else
                        c,
                  ],
                ),
              );
              await app.initialize();
            }

            final tagged = scenario != 'legacy';
            await configure(left, alice, tagged);
            await configure(right, phone, tagged);
            List<Map<String, dynamic>> asks() => [
              for (final event in alice.queuedSyncEventsForTesting(
                'history_req',
                from,
              ))
                if ((event['chats'] as List).single['chat'] == 'saved') event,
            ];
            Future<Map<String, dynamic>> issue({bool retry = false}) async {
              final prior = asks().length;
              if (retry) {
                advance(MessengerController.historyAskTimeout);
                alice.expireHistoryAsksForTesting(from);
              } else {
                alice.askHistoryForTesting(from);
              }
              await _waitForIroh(() => asks().length > prior);
              return asks().last;
            }

            String? rid(Map<String, dynamic> event) =>
                (event['chats'] as List).single['rid'] as String?;
            final first = await issue();
            final id = rid(first);
            if (tagged) {
              expect(id, matches(RegExp(r'^req-[0-9a-f]{20}$')));
            } else {
              expect((first['chats'] as List).single, {'chat': 'saved'});
            }
            if (windowCase) {
              final request = (first['chats'] as List).single as Map;
              expect(request['windowDays'], window ? 7 : null);
              final charged = phone.historyPagesServedForTesting(to);
              await phone.processEnvelopesForTesting([
                await historyEnvelope(alice, from, 'ask-bad-window', {
                  'type': 'history_req',
                  'chats': [
                    {...request, 'windowDays': window ? 8 : 7},
                  ],
                }),
              ], failOnProcessingError: true);
              expect(phone.historyPagesServedForTesting(to), charged);
            }
            if (scenario == 'malformed range') {
              final charged = phone.historyPagesServedForTesting(to);
              final at = me.createdAt.toUtc().toIso8601String();
              final request = {'chat': 'saved', 'rid': id};
              final cursors = [
                null,
                0,
                {'id': 'missing-time'},
                {'at': 'invalid'},
                {'at': at, 'id': 42},
                {'at': at, 'id': null},
                {'at': at, 'id': 'x' * 161},
              ];
              await phone.processEnvelopesForTesting([
                await historyEnvelope(alice, from, 'ask-malformed', {
                  'type': 'history_req',
                  'chats': [
                    for (final cursor in cursors) {...request, 'cursor': cursor},
                  ],
                }),
              ], failOnProcessingError: true);
              expect(phone.historyPagesServedForTesting(to), charged);
              await phone.processEnvelopesForTesting([
                await historyEnvelope(alice, from, 'ask-duplicate', {
                  'type': 'history_req',
                  'chats': [
                    {...request, 'cursor': {'at': at, 'id': 'older'}},
                    request,
                  ],
                }),
              ], failOnProcessingError: true);
              expect(phone.historyPagesServedForTesting(to), charged + 1);
              return;
            }
            await phone.processEnvelopesForTesting([
              await historyEnvelope(alice, from, 'ask-original', first),
            ], failOnProcessingError: true);
            List<Map<String, dynamic>> replies() => phone
                .queuedSyncEventsForTesting('history_page', to)
                .where((p) => p['chat'] == 'saved')
                .toList();
            await _waitForIroh(() => replies().isNotEmpty);
            final original = replies().last;
            expect(original['rid'], id);
            expect(original['more'], isFalse);
            var app = alice;
            var serial = 0;
            Future<void> receive(Map<String, Object?> event) async {
              final envelope = await historyEnvelope(
                phone,
                to,
                'reply-${serial++}',
                event,
              );
              await app.processEnvelopesForTesting([
                envelope,
              ], failOnProcessingError: true);
            }

            int active() => app.ownSyncStatus().peers.single.asked;
            expect(active(), 2);
            if (!tagged) {
              expect(original.containsKey('rid'), isFalse);
              await receive({...original, 'rid': 'req-${'0' * 20}'});
              expect(active(), 2);
              await receive(original);
              expect(active(), 1);
              return;
            }
            if (windowCase) {
              expect(original['windowDays'], window ? 7 : null);
              expect(jsonEncode(original), contains('inside the requested window'));
              expect(jsonEncode(original).contains('before the requested window'), !window);
              await receive({...original, 'windowDays': 30});
              expect(active(), 2);
              if (!window) {
                await receive(original);
                expect(active(), 1);
                expect(alice.messagesFor(to).any((m) => m.body == 'before the requested window'), isFalse);
                return;
              }
            }
            final withdrawn = scenario == 'withdrawn' || scenario == 'window withdrawn';
            if (scenario == 'restart' || withdrawn || window) {
              await alice.flushPendingChanges();
              final copy = await Directory('${root.path}/restore').create();
              for (final name in ['key', 'vault']) {
                await File('${left.folder.path}/$name').copy('${copy.path}/$name');
              }
              final store = _HistoryDisk(copy);
              final image = await store.load();
              final request = (image.historyRecovery.single['active'] as List)
                  .singleWhere((r) => r['chat'] == 'saved');
              expect(request['rid'], id);
              expect(request['windowDays'], window ? 7 : null);
              if (withdrawn) {
                await store.save(
                  image.copyWith(
                    contacts: [
                      for (final c in image.contacts)
                        c.ownDevice ? c.copyWith(featureCapabilities: [
                          if (window) ApplicationCapability.ownHistoryRequestV1,
                        ]) : c,
                    ],
                  ),
                );
              }
              app = await _createController(
                relayClient: _FakeRelayClient(),
                displayName: 'restored',
                createIdentity: false,
                vaultStore: store,
                transportRegistryFactory: _InProcessIrohNetwork().registry,
              );
              addTearDown(() async {
                app.dispose();
                await app.flushPendingChanges();
              });
              if (withdrawn) {
                expect(active(), 0);
                await receive(original);
                expect(active(), 0);
                return;
              }
              expect(active(), 2);
              if (window) {
                await receive({...original}..remove('windowDays'));
                expect(active(), 2);
              }
              await receive({...original}..remove('rid'));
              expect(active(), 2);
              await receive(original);
              expect(active(), 1);
              return;
            }
            if (scenario == 'inclusive cursor') {
              final at = peer.createdAt.toUtc();
              Map<String, String> cursor(String id) =>
                  {'at': at.toIso8601String(), 'id': id};
              String row(String id, {DateTime? time}) => jsonEncode(ChatMessage(
                id: id,
                conversationId: 'self',
                senderDeviceId: from,
                recipientDeviceId: from,
                body: id,
                outbound: true,
                state: DeliveryState.delivered,
                createdAt: time ?? at,
              ).toJson(forSync: true));
              final b = row('bound-b');
              final c = row('bound-c');
              final a = row('bound-a');
              String? current() => alice.historyRequestIdForTesting(from, 'saved');
              Iterable<String> ids() => alice.messagesFor(to)
                  .where((m) => m.id.startsWith('bound-')).map((m) => m.id);
              for (final invalid in [
                [b, c],
                [c, a],
                [b, b],
                [row('bound-b', time: at.add(const Duration(seconds: 1))), b],
              ]) {
                await receive({...original, 'messages': invalid, 'more': true,
                  'cursor': cursor('bound-b')});
                expect(current(), id);
                expect(ids(), isEmpty);
              }
              await receive({...original, 'messages': [c, b], 'more': true,
                'cursor': cursor('bound-b')});
              final next = current();
              expect(next, isNotNull);
              expect(next, isNot(id));
              expect(ids(), unorderedEquals(['bound-c', 'bound-b']));
              // The producer may use the last row as this page's inclusive
              // lower bound. That same row is excluded from the next range.
              await receive({...original, 'rid': next, 'messages': [b, a],
                'more': true, 'cursor': cursor('bound-a')});
              expect(current(), next);
              expect(ids(), unorderedEquals(['bound-c', 'bound-b']));
              // The producer may also skip an oversized row. Preserve this
              // legitimate advance with a bounded debit in the checkpoint.
              await receive({...original, 'rid': next, 'messages': <String>[],
                'more': true, 'cursor': cursor('bound-a')});
              final last = current();
              expect(last, isNotNull);
              expect(last, isNot(next));
              await alice.flushPendingChanges();
              final journal = (await left.load()).historyRecovery.single;
              final turn = (journal['active'] as List).singleWhere((e) => e['chat'] == 'saved');
              expect(turn['taken'], 3);
              await receive({...original, 'rid': last, 'messages': <String>[], 'more': false});
              expect(active(), 1);
              return;
            }
            if (scenario == 'inbound frame') {
              final full = (original['messages'] as List).single as String;
              expect(full.length, 48 * 1024);
              expect(utf8.encode(full).length, greaterThan(full.length));
              final small = jsonEncode({
                ...jsonDecode(full) as Map<String, dynamic>,
                'id': 'prefix',
                'body': 'small',
              });
              final before = alice.ownSyncStatus().quota!.receivedHistory;
              for (final invalid in <Map<String, Object?>>[
                {'messages': [small, full]},
                {'messages': List.filled(MessengerController.historyPageMessages + 1, small)},
                {'messages': [small, null]},
                {'messages': [small, '{']},
                {'messages': [small], 'more': 'false'},
                {'messages': [small], 'cursor': null},
                {'messages': [small], 'more': true, 'cursor': {'at': 'invalid'}},
              ]) {
                await receive({...original, ...invalid});
                expect(active(), 2);
                expect(alice.historyRequestIdForTesting(from, 'saved'), id);
                expect(alice.messagesFor(to).any(
                  (m) => m.id == 'prefix' || m.id == 'full-frame',
                ), isFalse);
              }
              expect(alice.ownSyncStatus().quota!.receivedHistory, greaterThan(before));
              await receive(original);
              expect(active(), 1);
              expect(alice.messagesFor(to).where((m) => m.id == 'full-frame'), hasLength(1));
              return;
            }
            if (scenario == 'overlapping scopes') {
              // Offset Saved from the direct request by half a timeout.
              final half = MessengerController.historyAskTimeout ~/ 2;
              advance(half);
              final prior = asks().length;
              await receive({
                ...original,
                'messages': <String>[],
                'more': true,
                'cursor': {
                  'at': me.createdAt.toUtc().toIso8601String(),
                  'id': 'scope-next',
                },
              });
              await _waitForIroh(() => asks().length > prior);
              final continuation = asks().last;
              final stale = rid(continuation)!;
              expect(stale, isNot(id));
              final prefs = alice.identity!.connectivity;
              await alice.updateGlobalConnectivity(prefs.copyWith(
                ownDeviceSync: prefs.ownDeviceSync.withWindowDays(7),
              ));
              final before = alice.historyAsksForTesting;
              advance(MessengerController.historyAskTimeout - half);
              alice.expireHistoryAsksForTesting(from);
              expect(alice.historyAsksForTesting, before + 1);
              expect(alice.historyRequestIdForTesting(from, 'saved'), stale);
              // The direct retry now has the new peer fingerprint. It must
              // not renew another chat's timer, page or recovery record.
              await receive({
                'type': 'history_wait',
                'seconds': 300,
                'chats': continuation['chats'],
              });
              expect(alice.pendingHistoryWaitsForTesting, 0);
              await receive({...original, 'rid': stale});
              expect(active(), 2);
              await alice.flushPendingChanges();
              final image = await left.load();
              final retained = image.historyRecovery.single['active'] as List;
              expect(retained.single['chat'], isNot('saved'));
              advance(half);
              alice.expireHistoryAsksForTesting(from);
              final fresh = alice.historyRequestIdForTesting(from, 'saved')!;
              expect(fresh, isNot(stale));
              await receive({...original, 'rid': fresh});
              expect(active(), 1);
              return;
            }
            if (scenario.startsWith('wait ')) {
              final timers = <(Duration, Timer, void Function())>[];
              alice.historyWaitTimerForTesting = (delay, callback) {
                final timer = Timer(delay, callback);
                timers.add((delay, timer, callback));
                return timer;
              };
              Future<void> wait(Map request, int seconds) => receive({
                'type': 'history_wait',
                'seconds': seconds,
                'chats': request['chats'],
              });
              if (scenario == 'wait cursor') {
                final cursor = {
                  'at': me.createdAt.toUtc().toIso8601String(),
                  'id': 'next-page',
                };
                final before = asks().length;
                await receive({
                  ...original,
                  'messages': <String>[],
                  'more': true,
                  'cursor': cursor,
                });
                await _waitForIroh(() => asks().length > before);
                final next = asks().last;
                expect((next['chats'] as List).single['cursor'], cursor);
                await wait(next, 3600);
                final outstanding = asks().length;
                for (var n = 0; n < 3; n++) {
                  advance(MessengerController.historyAskTimeout);
                  alice.expireHistoryAsksForTesting(from);
                }
                expect(active(), 1);
                expect(asks(), hasLength(outstanding));
                timers.single.$2.cancel();
                timers.single.$3();
                timers.single.$3();
                await _waitForIroh(() => asks().length > outstanding);
                final fresh = asks().last;
                expect((fresh['chats'] as List).single['cursor'], cursor);
                expect(rid(fresh), isNot(rid(next)));
                expect(alice.pendingHistoryWaitsForTesting, 0);
                Future<void> terminal(Map<String, dynamic> request) => receive({
                  'type': 'history_page',
                  'chat': 'saved',
                  'rid': rid(request),
                  'messages': <String>[],
                  'more': false,
                });
                await terminal(next);
                expect(active(), 1);
                await terminal(fresh);
                expect(active(), 0);
                expect(asks(), hasLength(outstanding + 1));
                return;
              }
              if (scenario == 'wait delete') {
                final saved = alice.savedMessagesContact!;
                await alice.sendMessage(contact: saved, body: 'remove while waiting');
                final row = alice.messagesFor(to).singleWhere(
                  (m) => m.body == 'remove while waiting',
                );
                await wait(first, 3600);
                final before = alice.historyAsksForTesting;
                await alice.deleteMessage(contact: saved, messageId: row.id);
                expect(timers.single.$2.isActive, isFalse);
                expect(alice.pendingHistoryWaitsForTesting, 0);
                timers.single.$3();
                expect(alice.historyAsksForTesting, before);
                await receive({...original, 'messages': [jsonEncode(row.toJson())]});
                expect(active(), 1);
                expect(alice.messagesFor(to).where((m) => m.id == row.id), isEmpty);
                return;
              }
              await wait(first, 3600);
              expect(timers.single.$1, const Duration(hours: 1));
              final retry = await issue(retry: true);
              expect(rid(retry), isNot(id));
              await wait(first, 20);
              expect(timers, hasLength(1));
              await wait(retry, 25);
              expect(timers, hasLength(2));
              expect(timers.first.$2.isActive, isFalse);
              expect(timers.last.$1, const Duration(seconds: 25));
              await wait(retry, 3500);
              expect(timers, hasLength(2));
              timers.first.$3();
              expect(alice.pendingHistoryWaitsForTesting, 1);
              await receive({...original, 'rid': rid(retry)});
              expect(timers.last.$2.isActive, isFalse);
              expect(alice.pendingHistoryWaitsForTesting, 0);
              expect(active(), 1);
              return;
            }
            final replacement = await issue(retry: scenario == 'retry');
            final next = rid(replacement);
            expect(next, isNotNull);
            expect(next, isNot(id));
            await receive(original);
            await receive({...original}..remove('rid'));
            await receive({...original, 'rid': null});
            await receive({...original, 'rid': 'req-${'1' * 21}'});
            expect(active(), 2);
            await receive({
              'type': 'history_wait',
              'seconds': 300,
              'chats': first['chats'],
            });
            expect(alice.pendingHistoryWaitsForTesting, 0);
            await receive({
              'type': 'history_wait',
              'seconds': 300,
              'chats': replacement['chats'],
            });
            expect(alice.pendingHistoryWaitsForTesting, 1);
            await receive({...original, 'rid': next});
            expect(alice.pendingHistoryWaitsForTesting, 0);
            expect(active(), 1);
            await receive({...original, 'rid': next});
            expect(active(), 1);
          });
        }
      }

      test('queued group page rechecks each authored row after restart', () async {
        final vault = _MemoryVaultStore();
        var stopped = false;
        final (alice, bob, phone, network, relay, _) = await linkedPair(
          aliceVault: vault,
          aliceStopped: () => stopped,
        );
        await idleHistory(alice, phone);
        final self = alice.identity!;
        final device = phone.identity!.deviceId;
        final room = await alice.createGroup(
          title: 'Group retry',
          members: [alice.contactByDeviceId(bob.identity!.deviceId)!],
        );
        final chat = 'group:${room.groupId}';
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendGroupMessage(groupId: room.groupId, body: 'current row');
        final message = alice.messagesForGroup(room.groupId)
            .singleWhere((row) => row.body == 'current row');
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();

        final conversation = CryptoService(identityProvider: () => self)
            .conversationIdFor(device);
        final now = DateTime.now().toUtc();
        final row = message.toJson(forSync: true);
        PendingAckDelivery queued(String id, Map<String, dynamic> value) =>
            PendingAckDelivery(
              targetDeviceId: device,
              acknowledgedMessageId: id,
              conversationId: conversation,
              kind: PendingAckKind.accountSync,
              lastAttemptedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
              attempts: 0,
              payload: QueuedEnvelopePayload(
                kind: 'account_sync',
                messageId: id,
                conversationId: conversation,
                createdAt: now,
                plaintext: jsonEncode({
                  'events': [
                    {
                      'type': 'history_page',
                      'chat': chat,
                      'messages': [jsonEncode(value)],
                      'more': false,
                    },
                  ],
                }),
              ),
            );
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.copyWith(
          pendingAckDeliveries: [
            queued('missing', {...row, 'id': 'removed-row'}),
            queued('edited', {...row, 'body': 'obsolete'}),
            queued('other-event', {...row, 'groupHistoryEventId': 'other'}),
            queued('current', {...row, 'state': DeliveryState.read.name}),
          ],
        ).toJson());
        final again = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: vault,
          createIdentity: false,
          transportRegistryFactory: network.registry,
        );
        addTearDown(() async {
          again.dispose();
          await again.flushPendingChanges();
        });
        expect(again.queuedSyncForTesting('history_page', device), 4);
        final attempts = <Map<String, dynamic>>[];
        again.onOwnSyncRetrySendForTesting = (event) {
          if (event?['type'] == 'history_page' && event?['chat'] == chat) {
            attempts.add(jsonDecode((event!['messages'] as List).single as String));
          }
        };
        await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await again.retryUnacknowledgedMessagesNow();
        expect(attempts, isNotEmpty);
        for (final accepted in attempts) {
          expect(accepted, {...row, 'state': DeliveryState.read.name});
        }
      });

      for (final change in ['eligible', 'removed', 'disabled']) {
        test('queued group digest rechecks $change after restart', () async {
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          await idleHistory(alice, phone);
          final device = phone.identity!.deviceId;
          final room = await alice.createGroup(
            title: 'Digest retry',
            members: [alice.contactByDeviceId(bob.identity!.deviceId)!],
          );
          final name = 'group:${room.groupId}';
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final event = {
            'type': 'digest',
            'chats': {
              name: ChatDigest.of(['recent']).toJson(),
              if (change == 'removed') 'saved': ChatDigest.of(['note']).toJson(),
            },
          };
          final request = {
            'type': 'history_req',
            'chats': [
              {'chat': 'saved'},
              {
                'chat': name,
                'cursor': {'at': '2026-01-01T00:00:00.000Z', 'id': 'group-cursor'},
              },
            ],
          };
          alice.queueOwnSyncForTesting(device, event);
          alice.queueOwnSyncForTesting(device, request);
          expect(alice.queuedSyncEventsForTesting('digest', device), [event]);
          expect(
            alice.queuedSyncEventsForTesting('history_req', device),
            contains(equals(request)),
          );
          if (change == 'disabled') {
            await outboundPrefs(
              alice,
              OwnDeviceSyncPrefs.legacy.withCategory(
                SyncCategory.messages,
                SyncAmount.off,
              ),
            );
          }
          await alice.flushPendingChanges();
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          final saved = VaultSnapshot.fromJson(vault._snapshot.toJson());
          vault._snapshot = saved.copyWith(groups: [
            for (final group in saved.groups)
              if (change == 'removed' && group.groupId == room.groupId)
                group.copyWith(
                  membershipVersion: group.membershipVersion + 1,
                  removedDeviceIds: [...group.removedDeviceIds, device],
                )
              else
                group,
          ]);
          final again = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: vault,
            createIdentity: false,
            transportRegistryFactory: network.registry,
          );
          addTearDown(() async {
            again.dispose();
            await again.flushPendingChanges();
          });
          expect(again.queuedSyncEventsForTesting('digest', device), [event]);
          expect(
            again.queuedSyncEventsForTesting('history_req', device),
            contains(equals(request)),
          );
          final attempts = <String>[];
          again.onOwnSyncRetrySendForTesting = (sent) {
            if (sent?['type'] == 'digest' || sent?['type'] == 'history_req') {
              attempts.add(jsonEncode(sent));
            }
          };
          await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await again.retryPendingAckDeliveriesForTesting();
          expect(attempts.contains(jsonEncode(event)), change == 'eligible');
          expect(attempts.contains(jsonEncode(request)), change == 'eligible');
          // A fresh run must apply the same per-peer delegation rules even
          // when a legacy sibling has no negotiated request identifiers.
          final before = again.historyAsksForTesting;
          again.askHistoryForTesting(device);
          final expected = switch (change) {
            'eligible' => 3, // Saved, Bob and the room.
            'removed' => 2,
            _ => 1,
          };
          expect(again.historyAsksForTesting - before, expected);
        });
      }

      for (final sending in [false, true]) {
        test('M33 digest reaches a contact beyond the first window '
            '(sending=$sending)', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
          );
          await idleHistory(alice, phone);
          final self = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final chat = bob.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, target, _) => target == peer;
          await alice.flushPendingChanges();
          final snapshot = await vault.load();
          final seed = alice.contactByDeviceId(chat)!;
          final prefix = [
            for (var n = 1; n <= 270; n++)
              ContactRecord.fromJson({
                ...seed.toJson(),
                'deviceId': 'dev-${n.toRadixString(16).padLeft(20, '0')}',
                'accountId': 'other-$n',
              }),
          ];
          final at = DateTime.now().toUtc();
          GroupRecord room(String key, {bool removed = false}) => GroupRecord(
            groupId: key,
            title: key,
            ownerDeviceId: self,
            adminDeviceIds: const [],
            memberDeviceIds: [chat],
            removedDeviceIds: [if (removed) peer],
            membershipVersion: 1,
            createdAt: at,
            updatedAt: at,
          );
          await vault.save(snapshot.copyWith(
            contacts: [...prefix, ...snapshot.contacts],
            groups: [...snapshot.groups, room('later'), room('removed', removed: true)],
          ));
          await alice.initialize();
          alice.forgetHistoryAsksForTesting();
          Future<MessengerController> restart(VaultSnapshot source) async {
            final disk = _MemoryVaultStore()
              .._snapshot = VaultSnapshot.fromJson(source.toJson());
            final restored = await _createController(
              relayClient: _FakeRelayClient(shouldFailStore: (_, _, _, _, _) => true),
              displayName: 'Reopened',
              vaultStore: disk,
              createIdentity: false,
              nowProvider: () => at.add(Duration(minutes: sending ? 5 : 1)),
              transportRegistryFactory: _InProcessIrohNetwork().registry,
            );
            addTearDown(() async {
              restored.dispose();
              await restored.flushPendingChanges();
            });
            return restored;
          }
          if (sending) {
            await alice.sendMessage(
              contact: alice.contactByDeviceId(chat)!,
              body: 'late in the contact list',
            );
            expect(alice.chatDigestsForTesting(), isNot(contains(chat)));
            advance(const Duration(minutes: 5));
            alice.sendSyncStatusForTesting(peer);
            alice.sendSyncStatusForTesting(peer);
            await alice.flushPendingChanges();
            final first = await vault.load();
            expect(first.historyDigestOffsets.values.single, greaterThan(0));
            expect(alice.queuedSyncEventsForTesting('digest', peer).any(
              (event) => (event['chats'] as Map).containsKey(chat),
            ), isFalse);
            final restored = await restart(first);
            for (final source in [alice, restored]) {
              if (identical(source, alice)) advance(const Duration(minutes: 5));
              source.sendSyncStatusForTesting(peer);
              await _waitForIroh(() =>
                  source.queuedSyncEventsForTesting('digest', peer).any(
                    (event) => (event['chats'] as Map).containsKey(chat),
                  ), reason: 'no summary for the later contact');
              for (final event in source.queuedSyncEventsForTesting('digest', peer)) {
                expect((event['chats'] as Map).length, lessThanOrEqualTo(256));
              }
            }
          } else {
            // The peer can have this conversation first in its own list.
            final baseline = alice.historyAsksForTesting;
            await alice.processEnvelopesForTesting([
              await historyEnvelope(phone, self, 'late-digest', {
                'type': 'digest',
                'chats': {
                  chat: ChatDigest.of(['later']).toJson(),
                  'group:later': ChatDigest.of(['room']).toJson(),
                  'group:removed': ChatDigest.of(['former']).toJson(),
                  'dev-ffffffffffffffffffff': ChatDigest.of(['unknown']).toJson(),
                },
              }),
            ], failOnProcessingError: true);
            expect(alice.historyAsksForTesting, baseline + 2);
            await _waitForIroh(() => alice.queuedSyncForTesting('history_req', peer) == 2);
            await alice.flushPendingChanges();
            final state = await vault.load();
            final saved = state.historyRecovery.singleWhere((record) => record['peer'] == peer);
            expect((saved['active'] as List).map((r) => r['chat']), [chat, 'group:later']);
            final restored = await restart(state);
            expect(restored.ownSyncStatus().peers.single.asked, 2);
            expect(restored.historyAsksForTesting, 0);
          }
        });
      }

      if (_contactRepairEnabledForTest) {
        if (_historyIdsEnabledForTest) {
          test('M33 negotiated contact withdrawal survives late profiles and restart', () async {
            final disk = _MemoryVaultStore();
            final (alice, _, phone, network, relay, advance) = await linkedPair(
              aliceVault: disk,
            );
            await idleHistory(alice, phone);
            final me = alice.identity!;
            final peer = phone.identity!;
            final id = peer.deviceId;
            final target = phone.ownDevices.single;
            const protocols = [
              ApplicationCapability.ownContactRepairV1,
              ApplicationCapability.ownContactMutationV1,
              ApplicationCapability.ownHistoryRequestV1,
            ];
            network.blockedPairs.addAll([
              (me.irohEndpointId!, peer.irohEndpointId!),
              (peer.irohEndpointId!, me.irohEndpointId!),
            ]);
            relay.shouldFailStore = (_, _, _, target, _) =>
                target == me.deviceId || target == id;
            final crypto = CryptoService(identityProvider: () => peer);
            final invite = (await phone.buildInvite()).encodePayload();
            var serial = 0;
            final base = alice.ownDevices.single.matrixAddressAt!;
            advance(const Duration(hours: 6));
            Future<void> profile(int seconds, bool enabled) async {
              final envelope = await crypto.encryptPayloadEnvelope(
                kind: 'contact_exchange',
                messageId: 'own-ad-${++serial}',
                conversationId: 'contact-exchange-${target.deviceId}',
                senderAccountId: peer.accountId,
                senderDeviceId: id,
                recipientDeviceId: target.deviceId,
                contact: target,
                plaintext: jsonEncode({
                  'exchangeVersion': 2,
                  'invitePayload': invite,
                  'featureCapabilityVersion': 1,
                  'featureCapabilities': [
                    if (enabled) for (final cap in protocols) cap.name,
                  ],
                }),
                createdAt: base.add(Duration(seconds: seconds)),
              );
              await alice.processEnvelopesForTesting(
                [envelope], failOnProcessingError: true,
              );
              await alice.flushPendingChanges();
            }

            await profile(1, true);
            alice.askHistoryForTesting(id);
            await alice.pullContactsForTesting(id);
            int queued(String type) => alice.queuedSyncForTesting(type, id);
            await _waitForIroh(() =>
                queued('history_req') == 2 && queued('contact_pull_v1') == 1);
            final old = alice.historyRequestIdForTesting(id, 'saved');
            expect(old, isNotNull);
            await profile(3, false);
            expect(queued('contact_pull_v1'), 0);
            expect(queued('history_req'), 0);
            expect(alice.ownSyncStatus().peers.single.asked, 0);
            await alice.initialize();
            await profile(2, true);
            await profile(3, true);
            final withdrawn = alice.ownDevices.single;
            expect(withdrawn.featureCapabilities.where(protocols.contains), isEmpty);
            expect(queued('history_req'), 0);
            expect(queued('contact_pull_v1'), 0);
            await profile(4, true);
            await profile(1, false);
            expect(alice.ownDevices.single.featureCapabilities, containsAll(protocols));
            alice.askHistoryForTesting(id);
            final fresh = alice.historyRequestIdForTesting(id, 'saved');
            expect(fresh, isNotNull);
            expect(fresh, isNot(old));
            await alice.processEnvelopesForTesting([
              await historyEnvelope(phone, me.deviceId, 'late-terminal', {
                'type': 'history_page',
                'chat': 'saved',
                'rid': old,
                'messages': const [],
                'more': false,
              }),
            ], failOnProcessingError: true);
            expect(alice.historyRequestIdForTesting(id, 'saved'), fresh);
            await alice.pullContactsForTesting(id);
            expect(queued('contact_pull_v1'), 0);

            // An authenticated transition starts a turn even on a quiet
            // link. These profiles contain no account statement or status
            // event that could otherwise trigger a reconnect pull.
            await profile(5, false);
            advance(const Duration(hours: 6));
            await profile(6, true);
            await profile(6, true);
            await _waitForIroh(() => queued('contact_pull_v1') == 1);
            final issued = (await disk.load()).contactRepair[id]!;
            expect(issued['ticket'], isNotNull);
            advance(const Duration(hours: 6));
            await profile(7, true);
            await profile(4, false);
            await profile(8, true);
            final same = (await disk.load()).contactRepair[id]!;
            expect(same['requestAt'], issued['requestAt']);
            expect(same['ticket'], issued['ticket']);
            expect(queued('contact_pull_v1'), 1);
          });
        }

        test('M33 negotiated contact discovery uses only confirmed peers', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
          );
          await idleHistory(alice, phone);
          final aliceId = alice.identity!.deviceId;
          final phoneId = phone.identity!.deviceId;
          const repair = ApplicationCapability.ownContactRepairV1;
          const mutation = ApplicationCapability.ownContactMutationV1;
          const history = ApplicationCapability.ownHistoryRequestV1;
          bool offers(MessengerController receiver, bool expected) {
            final peer = receiver.ownDevices.single;
            return peer.featureCapabilityVersion == 1 &&
                peer.featureCapabilities.contains(repair) == expected &&
                peer.featureCapabilities.contains(mutation) == expected;
          }

          Future<void> waitFor(bool Function() ready, String reason) =>
              _waitForIroh(() {
                unawaited(alice.pollNow());
                unawaited(phone.pollNow());
                unawaited(bob.pollNow());
                return ready();
              }, reason: reason);

          await waitFor(
            () => offers(alice, true) && offers(phone, true),
            'the linked pair did not exchange authenticated capabilities',
          );
          void checkVisibility() {
            for (final peer in [...bob.contacts, ...bob.linkedDevicesOf(aliceId)]) {
              expect(peer.featureCapabilities, isNot(contains(repair)));
              expect(peer.featureCapabilities, isNot(contains(mutation)));
              expect(peer.featureCapabilities, isNot(contains(history)));
            }
            expect(
              alice.ownDevices.single.featureCapabilities.contains(history),
              _historyIdsEnabledForTest,
            );
          }

          checkVisibility();
          Future<void> configure(SyncAmount amount) {
            final prefs = phone.identity!.connectivity;
            return phone.updateGlobalConnectivity(prefs.copyWith(
              ownDeviceSync: prefs.ownDeviceSync.withCategory(
                SyncCategory.contacts,
                amount,
              ),
            ));
          }

          advance(const Duration(minutes: 1));
          await configure(SyncAmount.off);
          await waitFor(() => offers(alice, false), 'withdrawal was not received');
          final carol = await _createController(
            relayClient: relay,
            displayName: 'Carol',
            transportRegistryFactory: network.registry,
          );
          addTearDown(carol.dispose);
          await _pairControllers(phone, carol);
          // One row in the same page has a real invitation awaiting a local
          // decision. Its sibling proposal must leave that decision usable.
          final dana = await _createController(
            relayClient: relay,
            displayName: 'Dana',
            transportRegistryFactory: network.registry,
          );
          addTearDown(dana.dispose);
          final danaId = dana.identity!.deviceId;
          await _pairControllers(phone, dana);
          final invitation = PendingContactRequest(
            id: 'local-invitation',
            senderAccountId: dana.identity!.accountId,
            senderDeviceId: danaId,
            invitePayload: (await dana.buildInvite()).encodePayload(),
            receivedAt: DateTime.now().toUtc(),
          );
          await alice.flushPendingChanges();
          await vault.save((await vault.load()).copyWith(
            pendingContactRequests: [invitation],
          ));
          await alice.initialize();
          expect(alice.contactByDeviceId(danaId), isNull);
          final id = carol.identity!.deviceId;
          ContactRecord? proposal() =>
              alice.contacts.where((c) => c.deviceId == id).firstOrNull;
          advance(const Duration(hours: 6));
          await alice.flushPendingChanges();
          final prior = (await vault.load()).contactRepair[phoneId]?['requestAt'];
          alice.sendSyncStatusForTesting(phoneId);
          await alice.pollNow();
          await phone.pollNow();
          await alice.flushPendingChanges();
          expect((await vault.load()).contactRepair[phoneId]?['requestAt'], prior);
          expect(proposal(), isNull);

          await configure(SyncAmount.all);
          await waitFor(() => offers(alice, true), 're-enabling was not received');
          // Re-enabling is sufficient without a reconnect or manual pull.
          await waitFor(() => proposal() != null, 'the contact page never arrived');
          final row = proposal()!;
          expect(row.pendingVerification, isTrue);
          expect(row.canSendOutbound, isFalse);
          expect(row.unverifiedPublicKeyBase64, carol.identity!.publicKeyBase64);
          expect(row.signingPublicKeyBase64, carol.identity!.signingPublicKeyBase64);
          await alice.flushPendingChanges();
          final snapshot = await vault.load();
          expect(snapshot.contactProposals[id], startsWith(phoneId));
          expect(alice.contactByDeviceId(danaId), isNull);
          expect(snapshot.contactProposals.containsKey(danaId), isFalse);
          expect(snapshot.contactRepair[phoneId]!['pages'], isNot(contains('0')));
          expect(alice.pendingContactRequests, contains(same(invitation)));
          await alice.approvePendingContactRequest(invitation.id, alias: 'Local choice');
          expect(alice.contactByDeviceId(danaId)!.alias, 'Local choice');
          expect(alice.contactByDeviceId(danaId)!.canSendOutbound, isTrue);
          checkVisibility();
          // Block both routes after a successful exchange. A queued ticket
          // cannot return on the next opt-in or reset the debit on restart.
          network.blockedPairs.addAll([
            (alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!),
            (phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, target, _) =>
              target == phoneId || target == aliceId;
          advance(const Duration(hours: 6));
          await alice.pullContactsForTesting(phoneId);
          int queued() => alice.queuedSyncForTesting('contact_pull_v1', phoneId);
          await _waitForIroh(() => queued() == 1, reason: 'missing pending pull');
          await alice.flushPendingChanges();
          final pending = (await vault.load()).contactRepair[phoneId]!;
          expect(pending['ticket'], isNotNull);
          final settings = alice.identity!.connectivity;
          await alice.updateGlobalConnectivity(settings.copyWith(
            ownDeviceSync: settings.ownDeviceSync.withCategory(
              SyncCategory.contacts,
              SyncAmount.off,
            ),
          ));
          expect(queued(), 0);
          await alice.flushPendingChanges();
          await alice.initialize();
          await alice.updateGlobalConnectivity(settings);
          await alice.pullContactsForTesting(phoneId);
          await alice.flushPendingChanges();
          expect(queued(), 0);
          final retired = (await vault.load()).contactRepair[phoneId]!;
          expect(retired['ticket'], isNull);
          expect(retired['requestAt'], pending['requestAt']);
          advance(const Duration(hours: 5));
          await alice.pullContactsForTesting(phoneId);
          await _waitForIroh(() => queued() == 1, reason: 'fresh pull was blocked');
          await alice.flushPendingChanges();
          final fresh = (await vault.load()).contactRepair[phoneId]!;
          expect(fresh['ticket'], isNotNull);
          expect(fresh['ticket'], isNot(pending['ticket']));
        });

        test('M33 contact withdrawals have priority at the evidence limit', () async {
          final left = _MemoryVaultStore();
          final right = _MemoryVaultStore();
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: left,
            phoneVault: right,
          );
          await idleHistory(alice, phone);
          final me = alice.identity!;
          final peer = phone.identity!;
          final to = peer.deviceId;
          final from = me.deviceId;
          network.blockedPairs.addAll([
            (me.irohEndpointId!, peer.irohEndpointId!),
            (peer.irohEndpointId!, me.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, target, _) =>
              target == to || target == from;
          await alice.flushPendingChanges();
          await phone.flushPendingChanges();
          List<ContactRecord> enabled(VaultSnapshot source) => [
            for (final row in source.contacts)
              if (row.ownDevice)
                row.copyWith(
                  featureCapabilityVersion: 1,
                  featureCapabilities: const [
                    ApplicationCapability.ownContactRepairV1,
                    ApplicationCapability.ownContactMutationV1,
                  ],
                )
              else
                row,
          ];
          final a = await left.load();
          final b = await right.load();
          final old = {
            for (var n = 0; n < 4095; n++)
              'dev-${n.toRadixString(16).padLeft(20, '0')}': '-${'1' * 64}',
          };
          const added = 'dev-eeeeeeeeeeeeeeeeeeee';
          const removed = 'dev-ffffffffffffffffffff';
          final mark = '2' * 64;
          await left.save(a.copyWith(
            contacts: enabled(a),
            contactRepair: const {},
            contactProposals: old,
          ));
          await right.save(b.copyWith(
            contactRepair: const {},
            contacts: [
              ...enabled(b),
              ContactRecord.fromJson({
                ...phone.contacts.single.toJson(),
                'accountId': 'other',
                'deviceId': added,
              }),
            ],
            contactRemovalTombstones: {
              removed: ContactRemovalTombstone(
                deviceId: removed,
                removedAt: DateTime.now().toUtc(),
                repairFingerprint: mark,
              ),
            },
          ));
          await alice.initialize();
          await phone.initialize();
          advance(const Duration(hours: 6));
          await alice.pullContactsForTesting(to);
          await _waitForIroh(() =>
              alice.queuedSyncForTesting('contact_pull_v1', to) == 1);
          final ask = alice.queuedSyncEventsForTesting('contact_pull_v1', to).single;
          expect(ask['binding'], isA<String>());
          await phone.processEnvelopesForTesting([
            await historyEnvelope(alice, to, 'pressure-pull', ask),
          ], failOnProcessingError: true);
          await _waitForIroh(() =>
              phone.queuedSyncForTesting('contact_page_v1', from) == 1);
          final page = phone.queuedSyncEventsForTesting('contact_page_v1', from).single;
          expect((page['items'] as List).map((e) => e['id']),
              containsAllInOrder([added, removed]));
          await alice.processEnvelopesForTesting([
            await historyEnvelope(phone, from, 'pressure-page', page),
          ], failOnProcessingError: true);
          await alice.flushPendingChanges();
          await alice.initialize();
          final saved = await left.load();
          expect(saved.contactProposals[removed], '-$mark');
          expect(saved.contactProposals, hasLength(4096));
          expect(saved.contactProposals[old.keys.last], old.values.last);
          expect(alice.contactByDeviceId(added), isNull);
          expect(saved.contactRepair[to]!['ticket'], isNull);
          expect(saved.contactRepair[to]!['pages'], isNot(contains('0')));
        });

        for (final total in [25, 270, 1000]) {
          test(
            'M33 negotiated contact repair reaches $total across restart',
            () async {
              final root = await Directory.systemTemp.createTemp('m33-contacts-');
              addTearDown(() => root.delete(recursive: true));
              final left = _HistoryDisk(
                await Directory('${root.path}/left').create(),
              );
              final right = _HistoryDisk(
                await Directory('${root.path}/right').create(),
              );
              var stopped = false;
              final (alice, bob, phone, network, relay, advance) = await linkedPair(
                aliceVault: left,
                phoneVault: right,
                aliceStopped: () => stopped,
              );
              await idleHistory(alice, phone);
              final me = alice.identity!;
              final peer = phone.identity!;
              final other = bob.identity!.deviceId;
              final to = peer.deviceId;
              final from = me.deviceId;
              network.blockedPairs.addAll([
                (me.irohEndpointId!, peer.irohEndpointId!),
                (peer.irohEndpointId!, me.irohEndpointId!),
              ]);
              relay.shouldFailStore = (_, _, _, target, _) =>
                  target == to || target == from;
              await alice.flushPendingChanges();
              await phone.flushPendingChanges();
              // The public peer has no separate repair capability.
              final a = await left.load();
              final b = await right.load();
              ContactRecord capability(ContactRecord c, bool enabled) =>
                  !c.ownDevice
                  ? c
                  : c.copyWith(
                      featureCapabilityVersion: 1,
                      featureCapabilities: [
                        if (enabled) ApplicationCapability.ownContactRepairV1,
                        if (enabled && total != 270) ApplicationCapability.ownContactMutationV1,
                      ],
                    );
              final seed = phone.contacts.single;
              final book = [
                for (var n = 1; n <= total; n++)
                  ContactRecord.fromJson({
                    ...seed.toJson(),
                    'alias': 'proposal-$n',
                    'displayName': 'example-$n',
                    'accountId': 'example-$n',
                    'deviceId': 'dev-${n.toRadixString(16).padLeft(20, '0')}',
                  }),
              ];
              await left.save(
                a.copyWith(
                  contactRepair: const {},
                  contacts: [for (final c in a.contacts) capability(c, false)],
                ),
              );
              await alice.initialize();
              final count = alice.queuedSyncForTesting('contact_pull_v1', to);
              await alice.pullContactsForTesting(to);
              expect(alice.queuedSyncForTesting('contact_pull_v1', to), count);
              final pinned = book.first.copyWith(
                alias: 'local pinned name', publicKeyBase64: me.publicKeyBase64,
              );
              final removed = book[1];
              await left.save(
                a.copyWith(
                  contactRepair: const {},
                  contacts: [
                    for (final c in a.contacts) capability(c, true),
                    pinned,
                    removed,
                  ],
                ),
              );
              await right.save(
                b.copyWith(
                  contactRepair: const {},
                  contacts: [
                    ...book,
                    for (final c in b.contacts) capability(c, true),
                  ],
                ),
              );
              await alice.initialize();
              await phone.initialize();
              await alice.removeContact(removed.deviceId, notifyPeer: false);
              var receiver = alice;
              var stamp = DateTime.now().toUtc();
              void nextWindow() {
                const step = Duration(hours: 5, minutes: 1);
                advance(step);
                stamp = stamp.add(step);
              }

              nextWindow();
              final elapsed = Stopwatch()..start();
              var round = 0;
              var dropped = false;
              var expiredAtPublish = false;
              RelayEnvelope? delayedReply;
              final wakes = <(Duration, Timer, void Function())>[];
              Timer captureWake(Duration delay, void Function() fire) {
                final timer = Timer(delay, fire);
                wakes.add((delay, timer, fire));
                return timer;
              }
              if (total == 25) receiver.contactWakeTimerForTesting = captureWake;
              Object? ticket(MessengerController controller, String type, String device) {
                final events = controller.queuedSyncEventsForTesting(type, device);
                expect(events.length, lessThanOrEqualTo(1));
                return events.isEmpty ? null : events.single['ticket'];
              }
              Future<Map<String, dynamic>> pull() async {
                final old = ticket(receiver, 'contact_pull_v1', to);
                final lostFirst = total == 25 && round == 0 &&
                    dropped && !expiredAtPublish;
                if (lostFirst || (total == 25 && round == 1)) {
                  // No further status event on this quiet link. Only the
                  // restored timer may replace the first pull or continue.
                  final live = wakes.last;
                  expect(live.$2.isActive, isTrue);
                  live.$2.cancel();
                  live.$3();
                } else {
                  await receiver.pullContactsForTesting(to);
                }
                await _waitForIroh(() {
                  final current = ticket(receiver, 'contact_pull_v1', to);
                  return current != null && current != old;
                }, reason: 'missing pull $round');
                if (lostFirst) {
                  // Only the replacement for this debit may be automatic.
                  final live = (await left.load()).contactRepair[to]!;
                  expect(live['replacement'], isTrue);
                  expect(live['ticket'], ticket(receiver, 'contact_pull_v1', to));
                  expect(live['offset'], 0);
                  expect(wakes.where((w) => w.$2.isActive), isEmpty);
                  wakes.first.$3();
                  wakes.last.$3();
                  expect(wakes, hasLength(2));
                  wakes.clear();
                }
                return Map<String, dynamic>.from(
                  receiver.queuedSyncEventsForTesting('contact_pull_v1', to).single,
                );
              }
              while (round * 20 < total) {
                final ask = await pull();
                expect(ask['offset'], round * 20);
                if (delayedReply != null) {
                  // The old reply cannot advance the new ticket, debit bytes,
                  // or create another retry after a journal reopen.
                  final journal = (await left.load()).contactRepair[to]!;
                  expect(journal['replacement'], isTrue);
                  expect(journal['ticket'], ask['ticket']);
                  expect(wakes.where((w) => w.$2.isActive), isEmpty);
                  await receiver.flushPendingChanges();
                  await receiver.initialize();
                  wakes.last.$3();
                  expect(wakes.where((w) => w.$2.isActive), isEmpty);
                  final before = receiver.ownSyncStatus().quota!.receivedHistory;
                  await receiver.processEnvelopesForTesting(
                    [delayedReply], failOnProcessingError: true,
                  );
                  expect(receiver.ownSyncStatus().quota!.receivedHistory, before);
                  expect((await left.load()).contactRepair[to]!['ticket'], ask['ticket']);
                }
                final request = await historyEnvelope(
                  receiver,
                  to,
                  'pull-${ask['ticket']}',
                  ask,
                );
                final overlapping = total == 25 && !dropped;
                if (overlapping) {
                  // Start a pull in the opposite direction after the page
                  // debit is durable but before its sender can observe it.
                  right.after = (image) async {
                    if (image.contactRepair[from]?['response'] != ask['ticket']) return;
                    right.after = null;
                    await phone.pullContactsForTesting(from);
                  };
                }
                await phone.processEnvelopesForTesting([
                  request,
                ], failOnProcessingError: true);
                await _waitForIroh(
                  () => ticket(phone, 'contact_page_v1', from) == ask['ticket'],
                  reason: 'missing response $round',
                );
                if (overlapping) {
                  await _waitForIroh(() => ticket(phone, 'contact_pull_v1', from) != null);
                  final live = (await right.load()).contactRepair[from]!;
                  expect(live['ticket'], ticket(phone, 'contact_pull_v1', from));
                  expect(live['response'], ask['ticket']);
                  expect(live['responseOffset'], ask['offset']);
                  expect(live['responseBinding'], ask['binding']);
                }
                final answer = phone
                    .queuedSyncEventsForTesting('contact_page_v1', from)
                    .last;
                expect(answer['ticket'], ask['ticket']);
                expect((answer['items'] as List).length, lessThanOrEqualTo(20));
                expect(jsonEncode(answer), isNot(contains('routeHints')));
                final page = await historyEnvelope(
                  phone,
                  from,
                  'answer-${ask['ticket']}',
                  answer,
                );
                if (!dropped) {
                  dropped = true;
                  await receiver.pullContactsForTesting(to);
                  expect(
                    ticket(receiver, 'contact_pull_v1', to),
                    ask['ticket'],
                  );
                  if (total == 25) {
                    expect(wakes.single.$1, const Duration(hours: 5));
                    expect(wakes.single.$2.isActive, isTrue);
                    await receiver.flushPendingChanges();
                    // No prior successful page exists. Restart with the debit
                    // and ticket only, then let its timer replace this pull.
                    await receiver.initialize();
                    expect(wakes, hasLength(2));
                    expect(wakes.first.$2.isActive, isFalse);
                    expect(wakes.last.$2.isActive, isTrue);
                    expect(wakes.last.$1, const Duration(hours: 5));
                  }
                  nextWindow();
                  continue;
                }
                if (total == 25 && round == 1 && delayedReply == null) {
                  delayedReply = page;
                  expect(wakes.last.$1, const Duration(hours: 5));
                  expect(wakes.last.$2.isActive, isTrue);
                  // The live reply is lost. No further status event occurs.
                  // Only the pending ticket's timer can replace this turn.
                  nextWindow();
                  continue;
                }
                if (total == 25 && !expiredAtPublish) {
                  // The request is live when the page arrives. It expires
                  // while waiting for the actual vault write to begin.
                  left.before = (s) async {
                    if (!s.contacts.any((c) => c.alias.startsWith('proposal-'))) return;
                    left.before = null;
                    expiredAtPublish = true;
                    nextWindow();
                  };
                  await expectLater(
                    receiver.processEnvelopesForTesting(
                      [page], failOnProcessingError: true,
                    ),
                    throwsStateError,
                  );
                  expect(expiredAtPublish, isTrue);
                  expect(receiver.contacts.where((c) => c.alias.startsWith('proposal-')), isEmpty);
                  final unchanged = await left.load();
                  expect(unchanged.contactRepair[to]!['ticket'], ask['ticket']);
                  expect(unchanged.contactRepair[to]!['offset'], 0);
                  expect(unchanged.contacts.where((c) => c.alias.startsWith('proposal-')), isEmpty);
                  continue;
                }
                if (round == 0) {
                  expect(receiver.contactRetryAllowedForTesting(to, ask), isTrue);
                  expect(receiver.contactRetryAllowedForTesting(other, ask), isFalse);
                  expect(phone.contactRetryAllowedForTesting(from, answer), isTrue);
                  expect(phone.contactRetryAllowedForTesting(other, answer), isFalse);
                  expect(phone.contactRetryAllowedForTesting(from, {...answer}..remove('ticket')), isFalse);
                  expect(phone.contactRetryAllowedForTesting(from, {...answer, 'same': true}), isFalse);
                  bool? exposed;
                  left.before = (s) async {
                    if (!s.contacts.any((c) => c.alias.startsWith('proposal-'))) return;
                    left.before = null;
                    exposed = receiver.contacts.any((c) => c.alias.startsWith('proposal-'));
                    throw const FileSystemException('contact write interrupted');
                  };
                  await expectLater(receiver.processEnvelopesForTesting(
                    [page], failOnProcessingError: true,
                  ), throwsStateError);
                  expect(exposed, isFalse, reason: 'unsaved drafts were visible');
                  expect((await left.load()).contactRepair[to]!['offset'], 0);
                  expect(receiver.contacts.where((c) => c.alias.startsWith('proposal-')), isEmpty);
                  if (total == 25) {
                    // Once the primary is committed a later clock change
                    // must not strand the controller behind its own vault.
                    left.after = (s) async {
                      if (!s.contacts.any((c) => c.alias.startsWith('proposal-'))) return;
                      left.after = null;
                      // Simulate a clock spike immediately after commit.
                      advance(const Duration(hours: 5, minutes: 1));
                    };
                  }
                }
                await receiver.processEnvelopesForTesting([
                  page,
                ], failOnProcessingError: true);
                await receiver.processEnvelopesForTesting([
                  page,
                ], failOnProcessingError: true);
                await receiver.flushPendingChanges();
                final after = await left.load();
                if (total == 25 && round == 0) {
                  expect(left.after, isNull);
                  // Restore the linked clock before the same-window restart.
                  advance(-const Duration(hours: 5, minutes: 1));
                  expect(receiver.contacts.where((c) => c.alias.startsWith('proposal-')), hasLength(18));
                }
                expect(after.contactRepair[to]!['ticket'], isNull, reason: 'uncommitted page $round');
                expect(after.contactRepair[to]!.containsKey('replacement'), isFalse);
                expect(
                  after.contacts
                      .where((c) => c.alias.startsWith('proposal-'))
                      .length,
                  min(total, (round + 1) * 20) - 2,
                );
                if (round == 0) {
                  if (total == 25) {
                    expect(wakes.single.$1, const Duration(hours: 5));
                    expect(wakes.single.$2.isActive, isTrue);
                  }
                  receiver.dispose();
                  if (total == 25) expect(wakes.single.$2.isActive, isFalse);
                  stopped = true;
                  await receiver.flushPendingChanges();
                  receiver = await _createController(
                    relayClient: relay,
                    displayName: 'restored',
                    vaultStore: left,
                    createIdentity: false,
                    nowProvider: () => stamp,
                    transportRegistryFactory: network.registry,
                  );
                  addTearDown(() async {
                    receiver.dispose();
                    await receiver.flushPendingChanges();
                  });
                  if (total == 25) {
                    receiver.contactWakeTimerForTesting = captureWake;
                    await receiver.initialize();
                    expect(wakes, hasLength(2));
                    expect(wakes.last.$1, greaterThan(Duration.zero));
                    expect(wakes.last.$1, lessThanOrEqualTo(const Duration(hours: 5)));
                    // Retired owner and early delivery cannot spend a turn.
                    wakes.first.$3();
                    wakes.last.$2.cancel();
                    wakes.last.$3();
                    expect(wakes, hasLength(3));
                    expect(wakes.last.$2.isActive, isTrue);
                  }
                  final before = receiver.queuedSyncForTesting(
                    'contact_pull_v1',
                    to,
                  );
                  await receiver.pullContactsForTesting(to);
                  expect(
                    receiver.queuedSyncForTesting('contact_pull_v1', to),
                    before,
                  );
                }
                nextWindow();
                round++;
                if (total == 1000 && round % 10 == 0) {
                  // ignore: avoid_print
                  print('M33_CONTACT_PROGRESS page=$round elapsed_ms=${elapsed.elapsedMilliseconds} '
                      'writes=${left.durations.length + right.durations.length} '
                      'left_bytes=${await File('${left.folder.path}/vault').length()} '
                      'right_bytes=${await File('${right.folder.path}/vault').length()}');
                }
              }
              elapsed.stop();
              if (total == 25) {
                expect(delayedReply, isNotNull);
                expect(wakes.where((w) => w.$2.isActive), isEmpty);
              }
              final kept = receiver.contacts;
              final restoredEvidence = (await left.load()).contactProposals;
              expect(restoredEvidence, hasLength(total == 270 ? 0 : total - 2));
              expect(kept.where((c) => c.deviceId == other), hasLength(1));
              expect(kept.where((c) => c.deviceId == removed.deviceId), isEmpty);
              expect(
                kept.singleWhere((c) => c.deviceId == pinned.deviceId).alias,
                'local pinned name',
              );
              expect(kept.singleWhere((c) => c.deviceId == pinned.deviceId).publicKeyBase64,
                  pinned.publicKeyBase64);
              final added = kept
                  .where((c) => c.alias.startsWith('proposal-'))
                  .toList();
              expect(added, hasLength(total - 2));
              expect(
                added.every((c) => c.pendingVerification && !c.canSendOutbound &&
                      c.publicKeyBase64.isEmpty && c.unverifiedPublicKeyBase64 != null),
                isTrue,
              );
              expect(added.map((c) => c.deviceId).toSet(), hasLength(total - 2));
              if (total == 25) {
                Future<Map<String, dynamic>> exchange(int offset, {bool revoke = false}) async {
                  final ask = await pull();
                  expect(ask['binding'], isA<String>());
                  expect(ask['offset'], offset);
                  await phone.processEnvelopesForTesting([
                    await historyEnvelope(receiver, to, 'pull-${ask['ticket']}', ask),
                  ], failOnProcessingError: true);
                  await _waitForIroh(() =>
                      ticket(phone, 'contact_page_v1', from) == ask['ticket']);
                  final answer = phone.queuedSyncEventsForTesting('contact_page_v1', from).last;
                  expect(answer['binding'], ask['binding']);
                  expect(answer['ticket'], ask['ticket']);
                  final response = await historyEnvelope(
                    phone, from, 'answer-${ask['ticket']}', answer,
                  );
                  if (revoke) {
                    receiver.afterOwnSyncDecryptionForTesting = (type) async {
                      if (type != 'contact_page_v1') return;
                      receiver.afterOwnSyncDecryptionForTesting = null;
                      await receiver.revokeAccountDevice(to);
                    };
                  } else {
                    int received() => receiver.ownSyncStatus().quota!.receivedHistory;
                    final before = received();
                    final invalid = await historyEnvelope(
                      phone, from, 'other-${ask['ticket']}',
                      {...answer, 'binding': '0' * 64},
                    );
                    await receiver.processEnvelopesForTesting(
                      [invalid], failOnProcessingError: true,
                    );
                    await receiver.processEnvelopesForTesting([
                      await historyEnvelope(
                        phone, from, 'malformed-${ask['ticket']}',
                        {...answer, 'ticket': 'malformed'},
                      ),
                    ], failOnProcessingError: true);
                    expect((await left.load()).contactRepair[to]!['ticket'], ask['ticket']);
                    expect(received(), before);
                    if (answer['same'] == true) {
                      // An unchanged response has no page body to hash.
                      // A reused stamp must retain the original boundary.
                      final wrong = {...answer, 'end': !(answer['end'] as bool)};
                      final wrongEnd = await historyEnvelope(
                        phone, from, 'wrong-end-${ask['ticket']}', wrong,
                      );
                      await receiver.processEnvelopesForTesting(
                        [wrongEnd], failOnProcessingError: true,
                      );
                      final bytes = utf8.encode(jsonEncode({'events': [wrong]})).length;
                      expect(received(), before + bytes);
                      final after = (await left.load()).contactRepair[to]!;
                      expect(after['ticket'], ask['ticket']);
                      expect(after['offset'], offset);
                    }
                  }
                  await receiver.processEnvelopesForTesting(
                    [response], failOnProcessingError: true,
                  );
                  await receiver.flushPendingChanges();
                  nextWindow();
                  return Map<String, dynamic>.from(answer);
                }

                // Repeated windows use receipts for identical content.
                for (final offset in [0, 20]) {
                  final same = await exchange(offset);
                  expect(same['same'], isTrue);
                  expect(same['items'], isEmpty);
                }
                // Independent offline edits, a key replacement and concurrent
                // local removal must all survive the next authenticated sweep.
                final rejected = book[7].deviceId;
                final pending = receiver.contactByDeviceId(rejected)!;
                final decision = receiver.reviewContactIdentity(pending)!;
                await receiver.decideContactIdentity(decision, accept: false);
                await expectLater(
                  receiver.decideContactIdentity(decision, accept: true),
                  throwsStateError,
                );
                await receiver.removeContact(book[6].deviceId, notifyPeer: false);
                await receiver.flushPendingChanges();
                final local = await left.load();
                expect(local.contactRemovalTombstones.containsKey(rejected), isTrue);
                expect(local.contactRemovalTombstones[rejected]!.contact, isNull);
                expect(local.contactProposals, isNot(contains(rejected)));
                expect(local.contactProposals, isNot(contains(book[6].deviceId)));
                await left.save(local.copyWith(contacts: [
                  for (final c in local.contacts)
                    c.deviceId == book[5].deviceId ? c.copyWith(alias: 'local edit') : c,
                ]));
                await receiver.initialize();
                await phone.removeContact(book[3].deviceId, notifyPeer: false);
                await phone.flushPendingChanges();
                final remote = await right.load();
                expect(remote.contactRemovalTombstones[book[3].deviceId]?.repairFingerprint, isNotNull);
                // Local refusals and hidden-device removals are never sent.
                // They cannot cost an extra five-hour repair window or hide
                // the one withdrawal the other device actually needs.
                final localOnly = {
                  // Even a full directory of private refusals consumes no
                  // positions in the shared withdrawal sequence.
                  for (var n = 0; n < 4096; n++)
                    'dev-${(500 + n).toRadixString(16).padLeft(20, '0')}':
                        ContactRemovalTombstone(
                          deviceId: 'dev-${(500 + n).toRadixString(16).padLeft(20, '0')}',
                          removedAt: stamp,
                        ),
                };
                await right.save(remote.copyWith(contactRemovalTombstones: {
                  ...localOnly,
                  ...remote.contactRemovalTombstones,
                }));
                final concurrent = ContactRecord.fromJson({
                  ...seed.toJson(), 'alias':'added offline', 'accountId':'other account',
                  'deviceId':'dev-aaaaaaaaaaaaaaaaaaaa',
                });
                Future<void> updateSource(String label) async {
                  final snapshot = await right.load();
                  await right.save(snapshot.copyWith(contacts: [
                    for (final c in snapshot.contacts)
                      if (c.deviceId == book[4].deviceId)
                        c.copyWith(publicKeyBase64: me.publicKeyBase64, alias: 'wrong key')
                      else if ([book[2],book[5],book[6]].any((v) => v.deviceId == c.deviceId))
                        c.copyWith(alias: label)
                      else if (c.deviceId == book[8].deviceId)
                        c.copyWith(alias: 'legacy\nlabel')
                      else if (c.deviceId == book[9].deviceId)
                        c.copyWith(signingPublicKeyBase64: '!' * 44)
                      else if (c.deviceId == book[10].deviceId)
                        c.copyWith(displayName: '')
                      else c,
                    if (!snapshot.contacts.any((c) => c.deviceId == concurrent.deviceId)) concurrent,
                  ]));
                  await phone.initialize();
                }
                final original = receiver.contactByDeviceId(book[2].deviceId)!;
                final opened = receiver.reviewContactIdentity(original)!;
                await updateSource('sibling edit');
                final page = await exchange(0);
                expect(page['same'], isNull);
                // One locally stored row the peer cannot decode must not
                // keep valid edits or the next withdrawal page from arriving.
                for (final n in [8, 9, 10]) {
                  expect(
                    (page['items'] as List).any((e) => e['id'] == book[n].deviceId),
                    isFalse,
                  );
                  expect(receiver.contactByDeviceId(book[n].deviceId)!.alias, book[n].alias);
                }
                final last = await exchange(20);
                final withdrawals = (last['items'] as List)
                    .where((e) => e['withdraw'] != null);
                expect(withdrawals.map((e) => e['id']), [book[3].deviceId]);
                expect(last['end'], isTrue);
                ContactRecord byId(int i) => receiver.contacts.singleWhere((c) => c.deviceId == book[i].deviceId);
                expect(byId(2).alias, 'sibling edit');
                expect(receiver.contactByDeviceId(rejected), isNull);
                expect(receiver.reviewContactIdentity(original), isNull);
                for (final accept in [false, true]) {
                  await expectLater(
                    receiver.decideContactIdentity(opened, accept: accept),
                    throwsStateError,
                  );
                }
                expect(byId(2).pendingVerification, isTrue);
                expect(byId(2).canSendOutbound, isFalse);
                expect(byId(4).unverifiedPublicKeyBase64, book[4].publicKeyBase64);
                expect(byId(4).alias, book[4].alias);
                expect(byId(5).alias, 'local edit');
                expect(receiver.contacts.where((c) =>
                    [book[3].deviceId, book[6].deviceId].contains(c.deviceId)), isEmpty);
                expect(receiver.contacts.singleWhere((c) =>
                    c.deviceId == concurrent.deviceId).pendingVerification, isTrue);
                expect((await left.load()).contactProposals[book[3].deviceId], startsWith('-'));
                // An edit to the very row being revised wins even if it
                // arrives after the page was authenticated and staged.
                await updateSource('late revision');
                Future<void>? localWrite;
                String? visible;
                left.before = (s) async {
                  if (!s.contacts.any((c) => c.alias == 'late revision')) return;
                  left.before = null;
                  visible = byId(2).alias;
                  localWrite = receiver.updateContactRoutingPreferences(
                    byId(2).deviceId,
                    byId(2).routing.copyWith(lanEnabled: false),
                  );
                };
                await expectLater(exchange(0), throwsStateError);
                expect(visible, 'sibling edit');
                expect(localWrite, isNotNull);
                await localWrite;
                await receiver.flushPendingChanges();
                final edited = await left.load();
                final revised = edited.contacts.singleWhere((c) => c.deviceId == book[2].deviceId);
                expect(revised.alias, 'sibling edit');
                expect(revised.routing.lanEnabled, isFalse);
                expect(edited.contactRepair[to]!['offset'], 0);
                expect(edited.contactRepair[to]!['ticket'], isNotNull);
                nextWindow();
                final lastReview = receiver.reviewContactIdentity(byId(2))!;
                await updateSource('no longer authorized');
                await exchange(0, revoke: true);
                expect(receiver.accountDevices!.deviceFor(to), isNull);
                await expectLater(
                  receiver.decideContactIdentity(lastReview, accept: true),
                  throwsStateError,
                );
                expect(byId(2).alias, 'sibling edit');
                expect(byId(2).canSendOutbound, isFalse);
              }
              if (total == 25) {
                // A revocation after decrypt must already have retired the pull.
                expect(receiver.queuedSyncForTesting('contact_pull_v1', to), 0);
                final state = (await left.load()).contactRepair[to];
                expect(state?['ticket'], isNull);
                expect(state?['response'], isNull);
              }
              await receiver.updateGlobalConnectivity(
                receiver.identity!.connectivity.copyWith(
                  ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
                    SyncCategory.contacts,
                    SyncAmount.off,
                  ),
                ),
              );
              await receiver.pullContactsForTesting(to);
              expect(receiver.queuedSyncForTesting('contact_pull_v1', to), 0);
              expect(receiver.queuedSyncForTesting('contact_page_v1', to), 0);
              await receiver.flushPendingChanges();
              final retired = (await left.load()).contactRepair[to];
              expect(retired?['ticket'], isNull);
              expect(retired?['response'], isNull);
              // ignore: avoid_print
              print(
                'M33_CONTACTS input=$total accepted=${added.length} pages=$round elapsed_us=${elapsed.elapsedMicroseconds}',
              );
            },
            // Each window includes two real encrypted stores and reopen.
            // Keep the 5 s transport checks and verify every durable offset.
            timeout: Timeout(Duration(seconds: max(120, 60 + ((total + 19) ~/ 20) * 5))),
          );
        }
      }

      testWidgets('M33 Saved recovery export needs an enrolled owner and explicit consent', (tester) async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final (phone, ordinary) = (await tester.runAsync(() async {
          final root = _tempDirRemovedAfterTest('m33-saved-receipt-');
          final phone = await _createController(
            relayClient: _FakeRelayClient(), displayName: 'Phone',
            vaultStore: _HistoryDisk(root, fresh: true),
          );
          addTearDown(() async {
            // dispose starts a lifecycle flush. Keep the enrolled profile
            // and its deletion evidence alive until the write is durable.
            phone.dispose();
            await phone.flushPendingChanges();
          });
          final ordinary = await _createController(
            relayClient: _FakeRelayClient(), displayName: 'Ordinary',
          );
          addTearDown(ordinary.dispose);
          return (phone, ordinary);
        }))!;
        Future<void> panel(MessengerController c) => tester.pumpWidget(
          MaterialApp(home: Scaffold(body: SingleChildScrollView(
            child: DevicesPanel(controller: c)))));
        final button = find.byKey(const ValueKey('saved-recovery-export'));
        final confirm = find.byKey(const ValueKey('saved-recovery-confirm'));
        await panel(ordinary);
        expect(button, findsNothing);
        expect(ordinary.savedRecoveryExporter, isNull);
        await panel(phone);
        expect(button, findsOneWidget);
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(find.textContaining('contains no messages or keys'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('saved-recovery-cancel')));
        await tester.pumpAndSettle();
        expect(confirm, findsNothing);
        await tester.tap(button);
        await tester.pumpAndSettle();
        await panel(ordinary);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(button, findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });

      test('M33 Saved recovery export expires after deletion and profile reload', () async {
        final root = _tempDirRemovedAfterTest('m33-saved-refresh-');
        final phone = await _createController(
          relayClient: _FakeRelayClient(), displayName: 'Phone',
          vaultStore: _HistoryDisk(root, fresh: true),
        );
        addTearDown(() async {
          phone.dispose();
          await phone.flushPendingChanges();
        });
        final prepare = phone.savedRecoveryExporter!;
        final first = await prepare();
        expect(first.current, isTrue);
        final saved = phone.savedMessagesContact!;
        await phone.sendMessage(contact: saved, body: 'private');
        final note = phone.messagesFor(phone.identity!.deviceId).single;
        await phone.deleteMessage(contact: saved, messageId: note.id);
        expect(first.current, isFalse);
        final next = await prepare();
        expect(next.current, isTrue);
        await phone.initialize();
        expect(next.current, isFalse);
        await expectLater(prepare(), throwsA(isA<SavedRecoveryRequired>()));
        expect((await phone.savedRecoveryExporter!()).current, isTrue);
      });

      for (final deleted in [false, true]) {
        test('M33 enrolled phone guards first grant with prior deletion=$deleted', () async {
          final root = _tempDirRemovedAfterTest('m33-saved-grant-');
          final disk = _HistoryDisk(root, trial: true);
          final network = _InProcessIrohNetwork();
          final relay = _FakeRelayClient();
          final alice = await _createController(
            relayClient: relay, displayName: 'Alice',
            transportRegistryFactory: network.registry,
          );
          addTearDown(alice.dispose);
          final phone = await _createController(
            relayClient: relay, displayName: 'Phone', vaultStore: disk,
            transportRegistryFactory: network.registry,
          );
          final release = Completer<void>();
          addTearDown(() async {
            if (!release.isCompleted) release.complete();
            phone.dispose();
            await phone.flushPendingChanges();
          });
          final prior = phone.identity!;
          if (deleted) {
            final saved = phone.savedMessagesContact!;
            await phone.sendMessage(contact: saved, body: 'old account');
            await phone.deleteMessage(
              contact: saved,
              messageId: phone.messagesFor(prior.deviceId).single.id,
            );
            await phone.flushPendingChanges();
          }
          await alice.startLinkFromQrCode(await phone.startLinkAsNewDevice());
          await _waitForIroh(() => phone.linkCode != null && alice.linkCode != null);
          if (deleted) {
            await expectLater(phone.confirmLinkCode(), throwsA(isA<SavedRecoveryRequired>()));
            expect(phone.linkState, LinkState.compareCode);
            expect(phone.identity!.accountId, prior.accountId);
            expect(alice.accountDevices!.deviceFor(prior.deviceId), isNull);
            expect((await _HistoryDisk(root).load()).identity!.accountId, prior.accountId);
            return;
          }
          final held = Completer<void>();
          disk.before = (snapshot) async {
            if (snapshot.identity?.accountId != alice.identity!.accountId) return;
            if (!held.isCompleted) held.complete();
            await release.future;
          };
          await phone.confirmLinkCode();
          final confirming = alice.confirmLinkCode();
          try {
            await _waitForIroh(() => held.isCompleted);
            expect(phone.linkState, isNot(LinkState.linked));
            expect((await _HistoryDisk(root).load()).identity!.accountId, prior.accountId);
          } finally {
            release.complete();
            await confirming;
          }
          await _waitForIroh(() => phone.linkState == LinkState.linked);
          await phone.flushPendingChanges();
          expect((await _HistoryDisk(root).load()).identity!.accountId, alice.identity!.accountId);
        });
      }

      for (final freshOnly in [false, true]) {
        final label = freshOnly ? ' on fresh canaries' : '';
        test('M33 enrolled phone joins and persists its new Saved scope$label', () async {
          final root = _tempDirRemovedAfterTest('m33-saved-phone-');
          final disk = _HistoryDisk(root, trial: !freshOnly, fresh: freshOnly);
          final founder = freshOnly ? _tempDirRemovedAfterTest('m33-saved-founder-') : null;
          final (alice, _, phone, _, _, _) = await linkedPair(
            aliceVault: founder == null ? null : _HistoryDisk(founder, fresh: true),
            phoneVault: disk,
          );
          addTearDown(phone.flushPendingChanges);
          await idleHistory(alice, phone);
          await phone.flushPendingChanges();
          if (founder != null) {
            await alice.flushPendingChanges();
            final image = await _HistoryDisk(founder).load();
            expect(image.identity!.accountId, alice.identity!.accountId);
            expect(image.savedDeletionMarker, isNotNull);
            for (final folder in [founder, root]) {
              expect(await File('${folder.path}/vault.saved-opening').exists(), isFalse);
              expect(await File('${folder.path}/vault.saved-recovery').exists(), isTrue);
            }
          }
          final me = phone.identity!;
          expect(me.accountId, alice.identity!.accountId);
          final joined = await _HistoryDisk(root).load();
          expect(joined.identity!.accountId, me.accountId);
          expect(joined.identity!.accountKeyPublicBase64, me.accountKeyPublicBase64);
          expect(joined.savedDeletionMarker, isNotNull);
          final saved = phone.savedMessagesContact!;
          await phone.sendMessage(contact: saved, body: 'phone-only removal');
          final removed = phone.messagesFor(me.deviceId)
              .singleWhere((m) => m.body == 'phone-only removal');
          await phone.deleteMessage(contact: saved, messageId: removed.id);
          await phone.flushPendingChanges();
          final fresh = _HistoryDisk(root);
          final finalImage = await fresh.load();
          expect(fresh.suppressSaved(me, removed.id), isTrue);
          expect(fresh.suppressSaved(alice.identity!, removed.id), isFalse);
          expect(finalImage.conversations.expand((c) => c.messages)
              .where((m) => m.id == removed.id), isEmpty);
        });
      }

      for (final trial in [false, true]) {
        test('M33 Saved rewrite and authenticated deletion replay trial=$trial', () async {
          final root=await Directory.systemTemp.createTemp('m33-saved-');
          addTearDown(()=>root.delete(recursive:true));
          var stopped=false;
          final disk=_HistoryDisk(root,trial:trial);
          final (alice, _, phone, _, _, _)=await linkedPair(
              aliceVault:disk,aliceStopped:()=>stopped);
          await idleHistory(alice,phone);
          final me=alice.identity!;
          final peer=phone.identity!;
          await alice.sendMessage(contact:alice.savedMessagesContact!,body:'local deletion');
          final row=alice.messagesFor(me.deviceId).singleWhere((m)=>m.body=='local deletion');
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return phone.messagesFor(peer.deviceId).any((m)=>m.id==row.id);
          });
          await alice.deleteMessage(contact:alice.savedMessagesContact!,messageId:row.id);
          await alice.flushPendingChanges();
          alice.dispose();
          stopped=true;
          await alice.flushPendingChanges();
          final index=Directory('${root.path}/vault.saved');
          expect(await index.exists(),trial);
          late final File enrolled;
          if (trial) {
            final marker=(await disk.load()).savedDeletionMarker!;
            final scope=(jsonDecode(marker) as List)[1];
            final encrypted=enrolled=File('${index.path}/$scope');
            expect(utf8.decode(await File(encrypted.path).readAsBytes(),allowMalformed:true),
                isNot(contains(row.id)));
          }
          final rewrite=legacySavedWriterForTesting;
          if (rewrite!=null) {
            for (var cycle = 0; cycle < 3; cycle++) {
              await rewrite(root,row.id);
              if (cycle == 2) break;
              final upgraded = _HistoryDisk(root);
              final image = await upgraded.load();
              expect(upgraded.suppressSaved(me,row.id), trial);
              await upgraded.save(image.copyWith(localeCode:'en'));
            }
          } else {
            final writer=_HistoryDisk(root);
            final image=await writer.load();
            expect(image.conversations.expand((c)=>c.messages).where((m)=>m.id==row.id),isEmpty);
            await writer.save(image.copyWith(historyRecovery:const [],localeCode:'ru'));
          }
          final store=_HistoryDisk(root);
          expect((await store.load()).localeCode,'ru');
          final fresh=await _createController(relayClient:_FakeRelayClient(),displayName:'restored',
              vaultStore:store,createIdentity:false,transportRegistryFactory:_InProcessIrohNetwork().registry);
          addTearDown(() async { fresh.dispose(); await fresh.flushPendingChanges(); });
          expect(fresh.messagesFor(me.deviceId).where((m)=>m.id==row.id),isEmpty);
          for (final chat in ['saved', me.deviceId, peer.deviceId, 'direct']) {
            final allowed = fresh.contactRetryAllowedForTesting(peer.deviceId, {
              'type': 'sent', 'chat': chat, 'id': row.id, 'payload': 'local deletion',
            });
            expect(allowed, !trial || chat == 'direct');
          }
          fresh.askHistoryForTesting(peer.deviceId);
          final tagsAdvertised = fresh.contactByDeviceId(peer.deviceId)!
              .featureCapabilities.contains(ApplicationCapability.ownHistoryRequestV1);
          if (const bool.fromEnvironment('CONEST_M33_HISTORY_IDS') &&
              tagsAdvertised) {
            expect(
              fresh.historyRequestIdForTesting(peer.deviceId, 'saved'),
              isNotNull,
              reason: 'The negotiated Saved replay needs a live request.',
            );
          }
          final page = [
            row.toJson(),
            {...row.toJson(), 'id': 'unrelated-id', 'body': 'unrelated'},
          ];
          // Tagged producers send strictly descending timestamp/id pairs,
          // including a deleted row before the receiver filters it.
          page.sort((left, right) {
            final at = DateTime.parse(right['createdAt'] as String)
                .compareTo(DateTime.parse(left['createdAt'] as String));
            return at != 0
                ? at
                : (right['id'] as String).compareTo(left['id'] as String);
          });
          final requestId =
              fresh.historyRequestIdForTesting(peer.deviceId, 'saved');
          if (requestId != null) {
            final malformed = await historyEnvelope(
              phone,
              me.deviceId,
              'saved-out-of-order',
              {
                'rid': requestId,
                'type': 'history_page',
                'chat': 'saved',
                'more': false,
                'messages': [
                  for (final item in page.reversed) jsonEncode(item),
                ],
              },
            );
            await fresh.processEnvelopesForTesting(
              [malformed],
              failOnProcessingError: true,
            );
            expect(
              fresh.messagesFor(me.deviceId)
                  .where((m) => m.id == row.id || m.id == 'unrelated-id'),
              isEmpty,
            );
            expect(
              fresh.historyRequestIdForTesting(peer.deviceId, 'saved'),
              requestId,
              reason: 'Refused wire order must preserve the live request.',
            );
          }
          final payload=await historyEnvelope(phone,me.deviceId,'saved-after-legacy',{
            'rid': ?requestId,
            'type':'history_page','chat':'saved','more':false,
            'messages': [for (final item in page) jsonEncode(item)],
          });
          await fresh.processEnvelopesForTesting([payload],failOnProcessingError:true);
          expect(fresh.messagesFor(me.deviceId).where((m)=>m.id==row.id),hasLength(trial?0:1));
          expect(fresh.messagesFor(me.deviceId).where((m)=>m.id=='unrelated-id'),hasLength(1));
          for (final chat in ['saved',me.deviceId]) {
            final live=await historyEnvelope(phone,me.deviceId,'sent-$chat',{
              'type':'sent','chat':chat,'id':row.id,'payload':'local deletion',
            });
            await fresh.processEnvelopesForTesting([live],failOnProcessingError:true);
          }
          await fresh.flushPendingChanges();
          expect(fresh.messagesFor(me.deviceId).where((m)=>m.id==row.id),hasLength(trial?0:1));
          expect(phone.messagesFor(peer.deviceId).where((m)=>m.id==row.id),hasLength(1));
          if (trial) {
            expect(()=>store.stageSavedDeletion(me,List.generate(2048,(i)=>'id-$i'),
              validateOnly:true),throwsStateError);
            expect(store.suppressSaved(me,row.id),isTrue);
            expect(store.suppressSaved(peer,row.id),isFalse);
            await enrolled.writeAsBytes([1,2,3],flush:true);
            final repaired=_HistoryDisk(root);
            await repaired.load();
            expect(repaired.suppressSaved(me,row.id),isTrue);
            expect(repaired.suppressSaved(me,'anything'),isFalse);
            await enrolled.writeAsBytes([1,2,3],flush:true);
            await File('${enrolled.path}.copy').writeAsBytes([1,2,3],flush:true);
            final damaged=_HistoryDisk(root);
            await expectLater(damaged.load(),throwsA(isA<SavedRecoveryRequired>()));
            expect(damaged.suppressSaved(me,'anything'),isTrue);
            expect(damaged.canReplayOpaqueSync, isFalse);
            expect(()=>damaged.stageSavedDeletion(me,['anything']),throwsStateError);
          }
        });
      }

      for (final phase in ['before', 'during', 'committed', 'continued', 'retry',
          'cancelled', 'revoked', 'changed scope', 'expired', 'absent']) {
        test('M33 encrypted recovery $phase', () async {
          final root = await Directory.systemTemp.createTemp('m33-restart-');
          addTearDown(() => root.delete(recursive:true));
          final disk=_HistoryDisk(root);
          final (alice, _, phone, network, relay, advance)=await linkedPair(aliceVault:disk);
          await idleHistory(alice,phone);
          final me=alice.identity!;
          final peer=phone.identity!;
          network.blockedPairs.addAll([
            (me.irohEndpointId!,peer.irohEndpointId!),
            (peer.irohEndpointId!,me.irohEndpointId!),
          ]);
          relay.shouldFailStore=(_,_,_,to,_)=>to==peer.deviceId;
          final id=me.deviceId;
          final from=peer.deviceId;
          final at=me.createdAt.toUtc();
          alice.askHistoryForTesting(from);
          Future<RelayEnvelope> page(MessengerController target, String key, String row, int age, bool more) =>
              historyEnvelope(phone,id,key,{
                'type':'history_page','chat':'saved','more':more,
                'rid': ?target.historyRequestIdForTesting(from, 'saved'),
                'messages':[jsonEncode(ChatMessage(id:row,conversationId:'conv',
                  senderDeviceId:id,recipientDeviceId:id,body:row,outbound:true,
                  state:DeliveryState.delivered,createdAt:at.subtract(Duration(seconds:age))).toJson())],
                if(more) 'cursor':{'at':at.subtract(Duration(seconds:age)).toIso8601String(),'id':row},
              });
          final first=await page(alice,'first','r-first',1,true);
          final copy=await page(alice,'again','r-first',1,true);
          final initialId = alice.historyRequestIdForTesting(from, 'saved');
          await _waitForIroh(()=>alice.queuedSyncEventsForTesting('history_req',from).length==2);
          await alice.flushPendingChanges();
          final frozen=await Directory('${root.path}/frozen').create();
          final store=_HistoryDisk(frozen);
          Future<void> freeze() async {
            for (final name in ['key','vault']) {
              await File('${root.path}/$name').copy('${frozen.path}/$name');
            }
          }
          if (phase=='during' || phase=='committed') {
            final entered=Completer<void>();
            final release=Completer<void>();
            Future<void> hold(VaultSnapshot s) async {
              if (!s.conversations.expand((c)=>c.messages).any((m)=>m.id=='r-first')) return;
              disk.before=null;
              disk.after=null;
              entered.complete();
              await release.future;
            }
            if (phase=='during') { disk.before=hold; } else { disk.after=hold; }
            final writing=alice.processEnvelopesForTesting([first],failOnProcessingError:true);
            try {
              await entered.future.timeout(const Duration(seconds:5));
              await freeze();
            } finally {
              release.complete();
              await writing;
            }
          } else {
            if (phase=='continued') {
              await alice.processEnvelopesForTesting([first],failOnProcessingError:true);
            } else if (phase=='retry' || phase=='cancelled') {
              for (var i=0; i<(phase=='retry'?1:3);i++) {
                advance(MessengerController.historyAskTimeout);
                alice.expireHistoryAsksForTesting(from);
              }
            } else if (phase=='revoked') {
              await alice.revokeAccountDevice(from);
            }
            await alice.flushPendingChanges();
            await freeze();
          }
          final snapshot=await store.load();
          if (phase=='absent') {
            await store.save(snapshot.copyWith(historyRecovery:const []));
          } else if (phase=='changed scope') {
            await store.save(snapshot.copyWith(historyRecovery:[
              for (final r in snapshot.historyRecovery) {...r,'scope':'different local profile'},
            ]));
          }
          final offset=phase=='expired'?const Duration(days:2):
              phase=='retry'?MessengerController.historyAskTimeout:Duration.zero;
          final restored=await _createController(relayClient:_FakeRelayClient(),displayName:'restored',
              createIdentity:false,vaultStore:store,nowProvider:()=>DateTime.now().toUtc().add(offset),
              transportRegistryFactory:_InProcessIrohNetwork().registry);
          addTearDown(() async { restored.dispose(); await restored.flushPendingChanges(); });
          List<String> rows()=>restored.messagesFor(id).where((m)=>m.id.startsWith('r-')).map((m)=>m.id).toList();
          Future<int> receive(RelayEnvelope e) =>
              restored.processEnvelopesForTesting([e],failOnProcessingError:true);
          if (['revoked','changed scope','expired','cancelled','absent'].contains(phase)) {
            expect(restored.ownSyncStatus().peers.map((p)=>p.asked),everyElement(0));
            await receive(copy);
            expect(rows(),isEmpty);
            return;
          }
          expect(restored.ownSyncStatus().peers.single.asked,2,reason:phase);
          final advanced=phase=='committed'||phase=='continued';
          expect(rows(),advanced?['r-first']:isEmpty);
          final count=restored.historyAsksForTesting;
          final recoveredId = restored.historyRequestIdForTesting(from, 'saved');
          if (initialId != null) {
            expect(recoveredId, isNotNull);
            expect(recoveredId == initialId, !advanced && phase != 'retry');
          }
          await receive(copy);
          if (!advanced && initialId != recoveredId) {
            expect(phase, 'retry');
            expect(rows(), isEmpty);
            await receive(await page(restored, 'current', 'r-first', 1, true));
          }
          expect(rows(),['r-first']);
          expect(restored.historyAsksForTesting,count+(advanced?0:1));
          final last=await page(restored,'second','r-last',2,false);
          await receive(last);
          await receive(last);
          expect(rows(),unorderedEquals(['r-first','r-last']));
          expect(restored.ownSyncStatus().peers.single.asked,1);
          await restored.flushPendingChanges();
          expect((await store.load()).conversations.expand((c)=>c.messages)
            .where((m)=>m.id.startsWith('r-')),hasLength(2));
        });
      }

      for (final setting in ['legacy', 'media', 'files', 'all']) {
        test(
          'M33 history attachment admission follows $setting through replay',
          () async {
            final disk = _MemoryVaultStore();
            final (alice, _, phone, network, relay, _) = await linkedPair(
              aliceVault: disk,
            );
            await idleHistory(alice, phone);
            final me = alice.identity!;
            final peer = phone.identity!;
            final at = me.createdAt.toUtc();
            network.blockedPairs.addAll([
              (me.irohEndpointId!, peer.irohEndpointId!),
              (peer.irohEndpointId!, me.irohEndpointId!),
            ]);
            relay.shouldFailStore = (_, _, _, target, _) => target == peer.deviceId;
            if (setting != 'legacy') {
              final prefs = OwnDeviceSyncPrefs.legacy
                  .withWindowDays(7)
                  .withCategory(
                    SyncCategory.media,
                    setting == 'media'
                        ? SyncAmount.recent
                        : setting == 'all'
                        ? SyncAmount.all
                        : SyncAmount.off,
                  )
                  .withCategory(
                    SyncCategory.files,
                    setting == 'files'
                        ? SyncAmount.recent
                        : setting == 'all'
                        ? SyncAmount.all
                        : SyncAmount.off,
                  );
              await outboundPrefs(alice, prefs);
            }
            alice.forgetHistoryAsksForTesting();
            alice.askHistoryForTesting(peer.deviceId);
            await _waitForIroh(
              () => alice
                  .queuedSyncEventsForTesting('history_req', peer.deviceId)
                  .any(
                    (e) => (e['chats'] as List).any((c) => c['chat'] == 'saved'),
                  ),
            );
            final expected = <String, bool>{};
            final rows = <String>[];
            for (final (label, asFile, days) in [
              ('photo', false, 1),
              ('document', true, 1),
              ('old', false, 8),
            ]) {
              final id = 'file-$setting-$label';
              final time = at.subtract(Duration(days: days));
              expected[id] =
                  setting == 'all' ||
                  (days < 7 && (asFile ? setting == 'files' : setting == 'media'));
              final file = AttachmentDescriptor(
                id: id,
                fileName: '$label.jpg',
                mimeType: 'image/jpeg',
                presentation: asFile
                    ? AttachmentPresentation.file
                    : AttachmentPresentation.media,
                sizeBytes: 3,
                chunkSize: 128 * 1024,
                chunkCount: 1,
                chunkHashes: const [],
                fileHashBase64: base64Encode(List<int>.filled(32, 7)),
                encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
                noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
                createdAt: time,
              );
              rows.add(
                jsonEncode(
                  ChatMessage(
                    id: 'note-$id',
                    conversationId: 'saved',
                    senderDeviceId: peer.deviceId,
                    recipientDeviceId: peer.deviceId,
                    body: label,
                    outbound: true,
                    state: DeliveryState.delivered,
                    createdAt: time,
                    attachment: file,
                  ).toJson(),
                ),
              );
            }
            final page =
                await historyEnvelope(phone, me.deviceId, 'files-$setting', {
                  'rid': ?alice.historyRequestIdForTesting(peer.deviceId, 'saved'),
                  'type': 'history_page',
                  'chat': 'saved',
                  'messages': rows,
                  'more': false,
                });
            for (var i = 0; i < 2; i++) {
              await alice.processEnvelopesForTesting([
                page,
              ], failOnProcessingError: true);
            }
            await _waitForIroh(
              () =>
                  disk._snapshot.transferSessions
                      .where((s) => expected.containsKey(s.id))
                      .length ==
                  expected.length,
              reason: 'each admitted descriptor should own exactly one transfer',
            );
            await alice.flushPendingChanges();
            for (final entry in expected.entries) {
              final row = disk._snapshot.transferSessions.singleWhere(
                (s) => s.id == entry.key,
              );
              expect(row.automaticAdmission, entry.value, reason: entry.key);
              expect(row.relativePath.isNotEmpty, entry.value, reason: entry.key);
              expect(
                alice.attachmentAwaitingAcceptance(entry.key),
                !entry.value,
                reason: entry.key,
              );
              expect(alice.attachmentAvailableLocally(entry.key), isFalse);
            }
          },
        );
      }

      for (final enabled in [true, false]) {
        test(
          'M33 group page respects current messages preference $enabled',
          () async {
            final root = await Directory.systemTemp.createTemp('m33-group-');
            addTearDown(() => root.delete(recursive: true));
            final disk = _HistoryDisk(root);
            final (alice, _, phone, network, relay, _) = await linkedPair(
              aliceVault: disk,
            );
            await idleHistory(alice, phone);
            final group = await alice.createGroup(
              title: 'sibling history',
              members: [alice.contacts.single],
            );
            final me = alice.identity!;
            final peer = phone.identity!;
            network.blockedPairs.addAll([
              (me.irohEndpointId!, peer.irohEndpointId!),
              (peer.irohEndpointId!, me.irohEndpointId!),
            ]);
            relay.shouldFailStore = (_, _, _, target, _) => target == peer.deviceId;
            alice.askHistoryForTesting(peer.deviceId);
            final chat = 'group:${group.groupId}';
            await _waitForIroh(
              () => alice
                  .queuedSyncEventsForTesting('history_req', peer.deviceId)
                  .any((e) => (e['chats'] as List).any((c) => c['chat'] == chat)),
            );
            if (!enabled) {
              await alice.updateGlobalConnectivity(
                me.connectivity.copyWith(
                  ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
                    SyncCategory.messages,
                    SyncAmount.off,
                  ),
                ),
              );
            }
            final row = ChatMessage(
              id: 'from-group',
              conversationId: group.groupId,
              senderDeviceId: me.deviceId,
              recipientDeviceId: group.groupId,
              body: 'linked copy',
              outbound: true,
              state: DeliveryState.delivered,
              createdAt: me.createdAt,
            );
            final page = await historyEnvelope(phone, me.deviceId, 'group-test', {
              'rid': ?alice.historyRequestIdForTesting(peer.deviceId, chat),
              'type': 'history_page',
              'chat': chat,
              'messages': [jsonEncode(row.toJson())],
              'more': false,
            });
            await alice.processEnvelopesForTesting([
              page,
            ], failOnProcessingError: true);
            await alice.processEnvelopesForTesting([
              page,
            ], failOnProcessingError: true);
            await alice.flushPendingChanges();
            final reopened = await disk.load();
            expect(
              reopened.conversations
                  .expand((c) => c.messages)
                  .where((m) => m.id == 'from-group'),
              hasLength(enabled ? 1 : 0),
            );
            expect(alice.chatDigestsForTesting().containsKey(chat), enabled);
          },
        );
      }

      test('M33 replacement during decryption rejects a stale history wait', () async {
        final (alice, _, phone, network, relay, _) = await linkedPair();
        await idleHistory(alice, phone);
        final self = alice.identity!;
        final peer = phone.identity!;
        network.blockedPairs.add((self.irohEndpointId!, peer.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, target, _) => target == peer.deviceId;
        alice.askHistoryForTesting(peer.deviceId);
        Future<RelayEnvelope> wait(String id) =>
            historyEnvelope(phone, self.deviceId, id, {
              'type': 'history_wait',
              'seconds': 3600,
              'chats': [
                {'chat': 'saved', 'rid': ?alice.historyRequestIdForTesting(peer.deviceId, 'saved')},
              ],
            });
        final old = await wait('old-wait');
        var replaced = false;
        alice.afterOwnSyncDecryptionForTesting = (type) async {
          if (type != 'history_wait') return;
          alice.afterOwnSyncDecryptionForTesting = null;
          alice.askHistoryForTesting(peer.deviceId);
          replaced = true;
        };
        await alice.processEnvelopesForTesting([old], failOnProcessingError: true);
        expect(replaced, isTrue);
        expect(alice.pendingHistoryWaitsForTesting, 0);
        await alice.processEnvelopesForTesting([
          await wait('new-wait'),
        ], failOnProcessingError: true);
        expect(alice.pendingHistoryWaitsForTesting, 1);
      });

      for (final change in ['alias', 'key', 'verification']) {
        test('M33 direct completion rechecks $change during the encrypted write', () async {
          final root = _tempDirRemovedAfterTest('m33-direct-commit-');
          final disk = _HistoryDisk(root);
          final (alice, bob, phone, network, relay, _) =
              await linkedPair(aliceVault: disk);
          await idleHistory(alice, phone);
          final self = alice.identity!;
          final peer = phone.identity!;
          final chat = bob.identity!.deviceId;
          network.blockedPairs.add((self.irohEndpointId!, peer.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, target, _) => target == peer.deviceId;
          alice.askHistoryForTesting(peer.deviceId);
          await _waitForIroh(() =>
              alice.queuedSyncEventsForTesting('history_req', peer.deviceId).length == 2);
          await alice.flushPendingChanges();
          final page = await historyEnvelope(phone, self.deviceId, 'data-$change', {
            'rid': ?alice.historyRequestIdForTesting(peer.deviceId, chat),
            'type': 'history_page',
            'chat': chat,
            'messages': [
              jsonEncode(ChatMessage(
                id: 'during-$change',
                conversationId: chat,
                senderDeviceId: chat,
                recipientDeviceId: self.deviceId,
                outbound: false,
                body: 'from another device',
                state: DeliveryState.delivered,
                createdAt: self.createdAt,
              ).toJson()),
            ],
            'more': false,
          });
          var observed = false;
          disk.after = (snapshot) async {
            if (!snapshot.conversations.expand((c) => c.messages)
                .any((m) => m.id == 'during-$change')) {
              return;
            }
            disk.after = null;
            observed = true;
            if (change == 'key') {
              await alice.setContactSigningKeyForTesting(chat, 'changed');
            } else if (change == 'verification') {
              alice.markContactKeysDifferForTesting(chat);
            } else {
              await alice.updateContactProfile(deviceId: chat, alias: 'renamed', bio: '');
            }
          };
          await alice.processEnvelopesForTesting([page], failOnProcessingError: true);
          expect(observed, isTrue);
          expect(alice.messagesFor(chat).where((m) => m.id == 'during-$change'), hasLength(1));
          expect(alice.ownSyncStatus().peers.single.asked, change == 'alias' ? 1 : 2);
          await alice.flushPendingChanges();
        });
      }

      test('M33 replacement during decryption rejects a late terminal reply', () async {
        final (alice, _, phone, network, relay, _) = await linkedPair();
        await idleHistory(alice, phone);
        final self = alice.identity!;
        final peer = phone.identity!;
        network.blockedPairs.add((self.irohEndpointId!, peer.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, target, _) => target == peer.deviceId;
        alice.askHistoryForTesting(peer.deviceId);
        final old = await historyEnvelope(phone, self.deviceId, 'in-flight', {
          'rid': ?alice.historyRequestIdForTesting(peer.deviceId, 'saved'),
          'type': 'history_page', 'chat': 'saved', 'messages': [], 'more': false,
        });
        var replaced = false;
        alice.afterOwnSyncDecryptionForTesting = (type) async {
          if (type != 'history_page') return;
          alice.afterOwnSyncDecryptionForTesting = null;
          alice.askHistoryForTesting(peer.deviceId);
          replaced = true;
        };
        await alice.processEnvelopesForTesting([old], failOnProcessingError: true);
        expect(replaced, isTrue);
        expect(alice.ownSyncStatus().peers.single.asked, 2);
        final fresh = await historyEnvelope(phone, self.deviceId, 'after-replacement', {
          'rid': ?alice.historyRequestIdForTesting(peer.deviceId, 'saved'),
          'type': 'history_page', 'chat': 'saved', 'messages': [], 'more': false,
        });
        await alice.processEnvelopesForTesting([fresh], failOnProcessingError: true);
        expect(alice.ownSyncStatus().peers.single.asked, 1);
      });

      test('M33 terminal failure keeps the fifth chat queued through exact replay', () async {
        final root = await Directory.systemTemp.createTemp('m33-terminal-');
        addTearDown(() => root.delete(recursive: true));
        final disk = _HistoryDisk(root);
        final (alice, _, phone, network, relay, _) = await linkedPair(aliceVault: disk);
        await idleHistory(alice, phone);
        await alice.flushPendingChanges();
        final snapshot = await disk.load();
        final seed = alice.contacts.single;
        final contacts = [
          for (var i = 1; i <= 3; i++)
            ContactRecord.fromJson({
              ...seed.toJson(),
              'deviceId': 'dev-${'0' * 19}$i',
              'accountId': 'waiting-$i',
            }),
        ];
        await disk.save(snapshot.copyWith(contacts: [...snapshot.contacts, ...contacts]));
        await alice.initialize();
        final self = alice.identity!;
        final other = phone.identity!;
        final peer = other.deviceId;
        network.blockedPairs.addAll([
          (self.irohEndpointId!, other.irohEndpointId!),
          (other.irohEndpointId!, self.irohEndpointId!),
        ]);
        relay.shouldFailStore = (_, _, _, to, _) => to == peer;
        alice.askHistoryForTesting(peer);
        Iterable<String> requested() => alice.queuedSyncEventsForTesting('history_req', peer)
            .expand((e) => e['chats'] as List)
            .map((item) => item['chat'] as String);
        await _waitForIroh(() => requested().length == 4);
        await alice.flushPendingChanges();
        final count = alice.historyAsksForTesting;
        final fifth = contacts.last.deviceId;
        void waiting() {
          expect(alice.ownSyncStatus().peers.single.asked, 4);
          expect(alice.ownSyncStatus().historyFor(0).waiting, 1);
          expect(alice.historyAsksForTesting, count);
          expect(requested(), isNot(contains(fifth)));
        }
        waiting();
        const key = 'terminal-disk';
        final page = await historyEnvelope(phone, self.deviceId, 'disk-replay', {
          'rid': ?alice.historyRequestIdForTesting(peer, 'saved'),
          'type': 'history_page', 'chat': 'saved', 'more': false,
          'messages': [jsonEncode(ChatMessage(
            id: key, conversationId: 'conv', senderDeviceId: self.deviceId,
            recipientDeviceId: self.deviceId, body: 'only once', outbound: true,
            state: DeliveryState.delivered, createdAt: self.createdAt,
          ).toJson())],
        });
        Iterable<ChatMessage> saved(VaultSnapshot s) =>
            s.conversations.expand((c) => c.messages).where((m) => m.id == key);
        for (final fail in [true, false]) {
          final started = Completer<void>();
          final release = Completer<void>();
          disk.before = (s) async {
            if (saved(s).isEmpty) return;
            disk.before = null;
            started.complete();
            await release.future;
            if (fail) throw const FileSystemException('failed terminal commit');
          };
          final result = alice.processEnvelopesForTesting([page], failOnProcessingError: true);
          final finished = fail ? expectLater(result, throwsStateError) : result;
          try {
            await started.future.timeout(const Duration(seconds: 5));
            waiting();
            expect(alice.messagesFor(self.deviceId).where((m) => m.id == key), hasLength(1));
          } finally {
            release.complete();
            await finished;
          }
          if (fail) waiting();
        }
        await _waitForIroh(() => requested().contains(fifth));
        expect(requested().where((id) => id == fifth), hasLength(1));
        expect(alice.historyAsksForTesting, count + 1);
        expect(alice.ownSyncStatus().historyFor(0).waiting, 0);
        final reopened = await _HistoryDisk(root).load();
        expect(saved(reopened).single.body, 'only once');
        await alice.processEnvelopesForTesting([page], failOnProcessingError: true);
        expect(alice.historyAsksForTesting, count + 1);
      });

      for (final terminal in [false, true]) {
        test(
          'M33 paid empty page requires a durable debit before ${terminal ? 'completion' : 'continuation'}',
          () async {
            final vault = _DelayedVaultStore();
            final (alice, _, phone, network, relay, _) = await linkedPair(
              aliceVault: vault,
            );
            await idleHistory(alice, phone);
            final me = alice.identity!;
            final peer = phone.identity!.deviceId;
            network.blockedPairs.addAll([
              (me.irohEndpointId!, phone.identity!.irohEndpointId!),
              (phone.identity!.irohEndpointId!, me.irohEndpointId!),
            ]);
            relay.shouldFailStore = (_, _, _, to, _) => to == peer;
            alice.askHistoryForTesting(peer);
            await _waitForIroh(
              () =>
                  alice.queuedSyncEventsForTesting('history_req', peer).length == 2,
            );
            await alice.flushPendingChanges();
            final requestCount = alice.historyAsksForTesting;
            final prior = vault._snapshot.syncQuota;
            final page = await historyEnvelope(
              phone,
              me.deviceId,
              'empty-advance',
              {
                'type': 'history_page',
                'chat': 'saved',
                'messages': <String>[],
                'more': !terminal,
                'rid': ?alice.historyRequestIdForTesting(peer, 'saved'),
                if (!terminal)
                  'cursor': {
                    'at': me.createdAt
                        .toUtc()
                        .subtract(const Duration(minutes: 1))
                        .toIso8601String(),
                    'id': 'skipped',
                  },
              },
            );
            for (final fail in [true, false]) {
              final started = vault.writeStarted = Completer<void>();
              final gate = vault.releaseWrite = Completer<void>();
              final result = alice.processEnvelopesForTesting([
                page,
              ], failOnProcessingError: true);
              try {
                await started.future.timeout(const Duration(seconds: 5));
                expect(alice.historyAsksForTesting, requestCount);
                expect(alice.ownSyncStatus().peers.single.asked, 2);
                expect(vault._snapshot.syncQuota, prior);
              } finally {
                if (fail) {
                  gate.completeError(StateError('simulated debit commit failure'));
                  await expectLater(result, throwsStateError);
                } else {
                  gate.complete();
                  await result;
                }
              }
              expect(
                alice.historyAsksForTesting,
                requestCount + (!fail && !terminal ? 1 : 0),
              );
              expect(
                alice.ownSyncStatus().peers.single.asked,
                !fail && terminal ? 1 : 2,
              );
            }
            final row =
                ((vault._snapshot.syncQuota as List)[3] as List).single as List;
            expect(row[1], greaterThan(0));
            expect(vault._snapshot.syncQuota, isNot(equals(prior)));
          },
        );
      }

      void durablePageTest(String change, {bool terminal = false}) {
        final action = terminal ? 'terminal page' : 'cursor';
        test('durable $action waits for page save after $change', () async {
          final saved = change != 'direct';
          final vault = _DelayedVaultStore();
          final (alice, bob, phone, network, relay, advance) = await linkedPair(aliceVault: vault);
          await idleHistory(alice, phone);
          final self = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final chat = saved ? 'saved' : bob.identity!.deviceId;
          final id = saved ? self : chat;
          network.blockedPairs.addAll([
            (alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!),
            (phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!),
          ]);
          relay.shouldFailStore = (_, _, _, to, _) => to == peer;
          final queuedChat = change == 'next chat';
          if (queuedChat) {
            await alice.flushPendingChanges();
            final contact = alice.contacts.single;
            vault._snapshot = vault._snapshot.copyWith(
              contacts: [
                ...vault._snapshot.contacts,
                for (var i = 1; i <= 3; i++)
                  ContactRecord.fromJson({
                    ...contact.toJson(),
                    'deviceId': 'dev-${'0' * 19}$i',
                    'accountId': 'waiting-$i',
                  }),
              ],
            );
            await alice.initialize();
          }
          final slots = queuedChat ? 4 : 2;
          int active() => alice.ownSyncStatus().peers.single.asked;
          alice.askHistoryForTesting(peer);
          await _waitForIroh(
            () =>
                alice.queuedSyncEventsForTesting('history_req', peer).length ==
                slots,
            reason: 'initial requests not held',
          );
          await alice.flushPendingChanges();
          final row = ChatMessage(id: 'page-before-save', conversationId: 'conv',
            senderDeviceId: saved ? self : chat, recipientDeviceId: self,
            body: 'first page', outbound: saved, state: DeliveryState.delivered,
            createdAt: alice.identity!.createdAt.toUtc().subtract(const Duration(minutes: 1)));
          Future<RelayEnvelope> page() async {
            final offset = relay.storedEnvelopes.length;
            final direct = bob.identity!.deviceId;
            final other = ChatMessage(id: 'second', conversationId: 'conv',
              senderDeviceId: direct, recipientDeviceId: self, body: 'direct',
              outbound: false, state: DeliveryState.delivered, createdAt: row.createdAt);
            Map<String, Object?> event(String key, ChatMessage message) => {
              'type': 'history_page', 'chat': key, 'messages': [jsonEncode(message.toJson())],
              'more': !terminal,
              if (!terminal)
                'cursor': {
                  'at': message.createdAt.toIso8601String(),
                  'id': message.id,
                },
            };
            await phone.sendAccountSyncBatchForTesting(self, [
              event(chat, row),
              if (change == 'multi') event(direct, other),
            ]);
            return relay.storedEnvelopes.skip(offset).firstWhere((e) =>
                e.kind == 'account_sync' && e.senderDeviceId == peer);
          }
          final first = await page();
          final second = change == 'overlap' ? await page() : null;
          var before = alice.historyAsksForTesting;
          int? afterOptOut;
          final started = vault.writeStarted = Completer<void>();
          final gate = vault.releaseWrite = Completer<void>();
          final pending = alice.processEnvelopesForTesting([first], failOnProcessingError: true);
          try {
            await started.future.timeout(const Duration(seconds: 5));
            expect(alice.messagesFor(id).where((m) => m.id == row.id), hasLength(1));
            expect(alice.historyAsksForTesting, before);
            expect(active(), slots);
            if (change == 'replacement') {
              alice.askHistoryForTesting(peer);
              before += 2;
            } else if (change == 'held retry') {
              advance(MessengerController.historyAskTimeout);
              alice.expireHistoryAsksForTesting(peer);
              before += 2;
            } else if (change == 'owner') {
              await alice.initialize();
            } else if (change == 'cap') {
              for (var n = 0; n < 50; n++) {
                alice.importHistoryPageForTesting(peer, {
                  'chat': chat, 'messages': List.filled(100, null), 'more': true,
                  'cursor': {'at': 'invalid'},
                });
              }
              expect(alice.ownSyncStatus().peers.single.asked, 1);
            } else if (change == 'revoke') {
              await alice.revokeAccountDevice(peer);
            } else if (change == 'opt out') {
              await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy.withCategory(SyncCategory.saved, SyncAmount.off));
              afterOptOut = active();
            } else if (second != null) {
              await alice.processEnvelopesForTesting([second], failOnProcessingError: true);
              expect(alice.historyAsksForTesting, before + (terminal ? 0 : 1));
              if (terminal) expect(active(), slots - 1);
            }
          } finally {
            if (change == 'failed replay' || change == 'ordinary timeout') {
              gate.completeError(StateError('simulated failed page write'));
              await expectLater(pending, throwsStateError);
            } else {
              gate.complete();
              await pending;
            }
          }
          if (change == 'failed replay' || change == 'ordinary timeout') {
            expect(alice.historyAsksForTesting, before);
            expect(active(), slots);
            if (change == 'ordinary timeout') {
              advance(MessengerController.historyAskTimeout);
              alice.expireHistoryAsksForTesting(peer);
              before += 2;
              expect(alice.historyAsksForTesting, before);
            }
            final writing = vault.writeStarted = Completer<void>();
            final release = vault.releaseWrite = Completer<void>();
            final replay = alice.processEnvelopesForTesting([first], failOnProcessingError: true);
            try {
              await writing.future.timeout(const Duration(seconds: 5));
              expect(alice.historyAsksForTesting, before);
              expect(active(), slots);
            } finally {
              release.complete();
              await replay;
            }
          }
          if (const ['replacement', 'revoke', 'opt out', 'held retry', 'owner', 'cap'].contains(change)) {
            expect(alice.historyAsksForTesting, before);
            if (change == 'replacement' || change == 'held retry') {
              expect(active(), slots);
            }
            if (change == 'opt out') expect(active(), afterOptOut);
            if (change == 'revoke') {
              expect(alice.ownSyncStatus().peers, isEmpty);
            }
          } else {
            if (terminal) {
              expect(
                alice.historyAsksForTesting,
                before + (queuedChat ? 1 : 0),
              );
              expect(active(), queuedChat ? slots : slots - 1);
              if (queuedChat) {
                await _waitForIroh(
                  () =>
                      alice
                          .queuedSyncEventsForTesting('history_req', peer)
                          .length ==
                      slots + 1,
                  reason: 'the waiting chat did not get the released slot',
                );
                final requests = alice.queuedSyncEventsForTesting(
                  'history_req',
                  peer,
                );
                expect(requests, hasLength(slots + 1));
                expect(requests.last['chats'], [
                  {'chat': 'dev-${'0' * 19}3'},
                ]);
              }
            } else {
              expect(
                alice.historyAsksForTesting,
                before + (change == 'multi' ? 2 : 1),
              );
            }
            if (change == 'multi') {
              expect(vault._snapshot.conversations.expand((c) => c.messages)
                  .where((m) => m.id == 'second'), hasLength(1));
            }
            expect(vault._snapshot.conversations.expand((c) => c.messages)
                .where((m) => m.id == row.id), hasLength(1));
          }
        });
      }

      for (final change in [
        'direct',
        'Saved',
        'failed replay',
        'ordinary timeout',
        'replacement',
        'revoke',
        'opt out',
        'held retry',
      ]) {
        durablePageTest(change);
        durablePageTest(change, terminal: true);
      }
      for (final change in ['overlap', 'multi', 'owner', 'cap']) {
        durablePageTest(change);
      }
      durablePageTest('next chat', terminal: true);
      durablePageTest('overlap', terminal: true);

      test('explicit Saved request preserves a long wait after ordinary timeout', () async {
        final (alice, _, phone, network, relay, advance) = await linkedPair();
        await idleHistory(alice, phone);
        final id = alice.identity!.deviceId;
        network.blockedPairs.add((phone.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, to, _) => to == id;
        phone.askHistoryForTesting(id);
        await alice.sendAccountSyncForTesting(phone.identity!.deviceId, {
          'type': 'history_wait', 'seconds': 3600, 'chats': [{'chat':'saved'}],
        });
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.pendingHistoryWaitsForTesting == 1;
        }, reason: 'wait not recorded');
        for (var n = 0; n < 3; n++) {
          advance(MessengerController.historyAskTimeout);
          phone.expireHistoryAsksForTesting(id);
        }
        expect(phone.ownSyncStatus().peers.single.asked, 0);
        final before = phone.historyAsksForTesting;
        expect(phone.linkedHistoryEditor!.savedSource!.start(), isFalse);
        expect(phone.historyAsksForTesting, before);
        expect(phone.pendingHistoryWaitsForTesting, 1);
      });

      test('explicit Saved request refuses a locally revoked device', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        await idleHistory(alice, phone);
        final id = phone.identity!.deviceId;
        alice.askHistoryForTesting(id);
        await idleHistory(phone, alice);
        final source = alice.linkedHistoryEditor!.savedSource!;
        final before = alice.historyAsksForTesting;
        await alice.revokeAccountDevice(id);
        expect(source.start(), isFalse);
        expect(alice.linkedHistoryEditor, isNull);
        expect(alice.historyAsksForTesting, before);
      });

      testWidgets('explicit Saved request is opt-in and bound to the displayed controller', (tester) async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final (alice, _, phone, _, _, _) = (await tester.runAsync(() => linkedPair(oldSaved: true)))!;
        await tester.runAsync(() => idleHistory(alice, phone));
        final before = phone.historyAsksForTesting;
        Future<void> panel(MessengerController c) => tester.pumpWidget(MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child:
            DevicesPanel(controller: c, canaryFeatures: true)))));
        Future<void> tap(String name) async {
          final f = find.byKey(ValueKey('linked-history$name'));
          await tester.ensureVisible(f);
          await tester.pumpAndSettle();
          await tester.tap(f);
          await tester.pumpAndSettle();
        }
        await panel(phone);
        await tap('');
        await tap('-saved');
        expect(tester.widget<TextButton>(find.byKey(const ValueKey('linked-history-request'))).onPressed, isNull);
        await tap('-saved');
        await panel(alice);
        await tap('-request');
        expect(phone.historyAsksForTesting, before);
        await panel(phone);
        await tap('');
        expect(phone.historyAsksForTesting, before);
        await tap('-request');
        expect(find.textContaining('Started a request for Saved history'), findsOneWidget);
        expect(phone.historyAsksForTesting, before + 1);
        // Simulate process teardown before the request can time out.
        phone.forgetHistoryAsksForTesting();
        phone.expireHistoryAsksForTesting(alice.identity!.deviceId);
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpWidget(const SizedBox.shrink());
      });

      test('explicit Saved request preserves newer notes and follows the ordinary cursor', () async {
        final (alice, _, phone, _, _, _) = await linkedPair(oldSaved: true);
        final self = phone.identity!.deviceId;
        await idleHistory(alice, phone);
        await alice.sendMessage(contact: alice.savedMessagesContact!, body: 'Recent saved note');
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.messagesFor(self).any((m) => m.body == 'Recent saved note');
        }, reason: 'live note not synced');
        await idleHistory(alice, phone);
        final size = MessengerController.historyPageMessages;
        addTearDown(() => MessengerController.historyPageMessages = size);
        MessengerController.historyPageMessages = 1;
        expect(await phone.linkedHistoryEditor!.save(7, true, confirmed: true), isTrue);
        final requests = phone.historyAsksForTesting;
        expect(phone.linkedHistoryEditor!.savedSource!.start(), isTrue);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.messagesFor(self).any((m) => m.body == 'Older saved note');
        }, reason: 'second Saved page did not arrive');
        expect(phone.messagesFor(self).map((m) => m.body), unorderedEquals([
          'Older saved note', 'Recent saved note',
        ]));
        expect(phone.historyAsksForTesting, requests + 2);
      });

      test('explicit Saved request recovers an older missing note without asking other chats', () async {
        final (alice, _, phone, _, _, _) = await linkedPair(oldSaved: true);
        final self = phone.identity!.deviceId;
        final device = alice.identity!.deviceId;
        bool hasNote(ChatMessage m) => m.body == 'Older saved note';
        expect(alice.messagesFor(device).where(hasNote), hasLength(1));
        expect(alice.chatDigestsForTesting().containsKey('saved'), isFalse);
        await idleHistory(alice, phone);
        expect(phone.messagesFor(self).where(hasNote), isEmpty);
        final before = phone.historyAsksForTesting;
        final old = phone.linkedHistoryEditor!.savedSource!;
        expect(await phone.linkedHistoryEditor!.save(7, true, confirmed: true), isTrue);
        expect(old.start(), isFalse);
        expect(phone.historyAsksForTesting, before);
        final source = phone.linkedHistoryEditor!.savedSource!;
        expect(source.start(), isTrue);
        expect(source.start(), isFalse);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.messagesFor(self).any(hasNote);
        }, reason: 'missing Saved note');
        expect(phone.messagesFor(self).where(hasNote), hasLength(1));
        expect(phone.linkedHistoryEditor!.savedSource!.start(), isFalse);
        expect(phone.historyAsksForTesting, before + 1);
      });

      test('history controls preserve off, imported windows, modes and unrelated categories', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, _, _, _, _) = await linkedPair(aliceVault: vault);
        final legacy = OwnDeviceSyncPrefs.legacy;
        final stale = alice.linkedHistoryEditor!;
        for (final choice in [
          legacy.withCategory(SyncCategory.messages, SyncAmount.off),
          legacy.withCategory(SyncCategory.saved, SyncAmount.off),
          legacy.withCategory(SyncCategory.files, SyncAmount.recent),
          legacy.withWindowDays(90),
          OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.full),
          OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
        ]) {
          await alice.updateGlobalConnectivity(alice.identity!.connectivity.copyWith(ownDeviceSync: choice));
          expect(alice.linkedHistoryEditor, isNull);
          expect(await stale.save(7, false), isFalse);
          expect(alice.identity!.connectivity.ownDeviceSync, choice);
        }
        final custom = legacy.withCategory(SyncCategory.contacts, SyncAmount.off).withMobileData(true);
        await alice.updateGlobalConnectivity(alice.identity!.connectivity.copyWith(
          ownDeviceSync: custom, syncSpeed: SyncSpeed.paused));
        final editor = alice.linkedHistoryEditor!;
        final asks = alice.historyAsksForTesting;
        expect(await editor.save(90, true, confirmed: true), isFalse);
        expect(await editor.save(7, false), isTrue);
        expect(alice.historyAsksForTesting, asks);
        final expected = custom.withWindowDays(7).withCategory(SyncCategory.saved, SyncAmount.recent);
        expect(alice.identity!.connectivity.ownDeviceSync, expected);
        final old = alice.linkedHistoryEditor!;
        await alice.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
        await alice.initialize();
        expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.paused);
        expect(alice.identity!.connectivity.ownDeviceSync, expected);
        expect(await old.save(30, true, confirmed: true), isFalse);
        final fresh = alice.linkedHistoryEditor!;
        expect(await fresh.save(30, false), isFalse);
        expect(await fresh.save(7, true), isFalse);
        expect(await fresh.save(7, true, confirmed: true), isTrue);
        expect(alice.identity!.connectivity.ownDeviceSync, custom.withWindowDays(7));
      });

      test('history controls keep old limits until durable widening, including failure', () async {
        final vault = _DelayedVaultStore();
        final (alice, bob, phone, _, _, _) = await linkedPair(aliceVault: vault);
        final direct = bob.identity!.deviceId;
        final self = alice.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        bool importOld(String id, bool saved) {
          final message = ChatMessage(id: id, conversationId: 'conv',
            senderDeviceId: saved ? self : direct, recipientDeviceId: self,
            body: id, outbound: saved, state: DeliveryState.delivered,
            createdAt: DateTime.now().toUtc().subtract(Duration(days: saved ? 40 : 10)));
          alice.importHistoryPageForTesting(peer, {
            'chat': saved ? 'saved' : direct, 'messages': [jsonEncode(message.toJson())], 'more': false,
          });
          return alice.messagesFor(saved ? self : direct).any((m) => m.id == id);
        }
        expect(await alice.linkedHistoryEditor!.save(7, false), isTrue);
        for (final fail in [true, false]) {
          final current = alice.linkedHistoryEditor!;
          final gate = vault.releaseWrite = Completer<void>();
          final started = vault.writeStarted = Completer<void>();
          final saving = current.save(30, true, confirmed: true);
          await started.future;
          expect(alice.linkedHistoryEditor, isNull);
          expect(await current.save(30, true, confirmed: true), isFalse);
          expect(importOld('pending-direct-$fail', false), isFalse);
          expect(importOld('pending-saved-$fail', true), isFalse);
          if (fail) {
            gate.completeError(StateError('simulated failed save'));
            await expectLater(saving, throwsStateError);
            expect(alice.linkedHistoryEditor!.days, 7);
            expect(alice.linkedHistoryEditor!.savedAll, isFalse);
            expect(importOld('failed-saved', true), isFalse);
          } else {
            gate.complete();
            expect(await saving, isTrue);
            expect(importOld('ready-direct', false), isTrue);
            expect(importOld('ready-saved', true), isTrue);
          }
        }
        expect(await alice.linkedHistoryEditor!.save(7, false), isTrue);
        final gate = vault.releaseWrite = Completer<void>();
        final started = vault.writeStarted = Completer<void>();
        final saving = alice.linkedHistoryEditor!.save(30, true, confirmed: true);
        await started.future;
        final narrower = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent);
        await alice.updateGlobalConnectivity(alice.identity!.connectivity.copyWith(ownDeviceSync: narrower));
        gate.completeError(StateError('retired write'));
        await expectLater(saving, throwsStateError);
        expect(alice.identity!.connectivity.ownDeviceSync, narrower);
        expect(alice.linkedHistoryEditor, isNull);
      });

      testWidgets('linked categories require canary consent on the displayed profile', (tester) async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final vault = (await tester.runAsync(() async => _MemoryVaultStore()))!;
        final (alice, _, phone, _, _, _) = (await tester.runAsync(() => linkedPair(aliceVault: vault)))!;
        Future<void> panel(MessengerController c, bool canary) => tester.pumpWidget(
          MaterialApp(home: Scaffold(body: SingleChildScrollView(
            child: ListenableBuilder(listenable: c,
              builder: (_, _) => DevicesPanel(controller: c, canaryFeatures: canary))))));
        Finder keyed(String id) => find.byKey(ValueKey('linked-categories$id'));
        Future<void> tap(Finder item) async {
          await tester.ensureVisible(item);
          await tester.pumpAndSettle();
          await tester.tap(item);
          await tester.pumpAndSettle();
        }
        Future<void> offer() async {
          await tap(keyed(''));
          expect(tester.widget<FilledButton>(keyed('-save')).onPressed, isNull);
          final files = find.byKey(const ValueKey('linked-category-files'));
          tester.widget<DropdownButton<SyncAmount>>(files).onChanged!(SyncAmount.recent);
          await tester.pump();
          await tap(keyed('-save'));
          expect(keyed('-allow'), findsOneWidget);
        }
        await panel(alice, false);
        expect(keyed(''), findsNothing);
        await panel(alice, true);
        final before = alice.identity!.connectivity.ownDeviceSync;
        await offer();
        await tap(find.text('Cancel'));
        expect(alice.identity!.connectivity.ownDeviceSync, same(before));
        await offer();
        await panel(phone, true);
        await tap(keyed('-allow'));
        expect(alice.identity!.connectivity.ownDeviceSync, same(before));
        await panel(alice, true);
        await offer();
        vault.failSaves = true;
        await tap(keyed('-allow'));
        vault.failSaves = false;
        expect(alice.identity!.connectivity.ownDeviceSync, same(before));
        await offer();
        await tap(keyed('-allow'));
        final prefs = alice.identity!.connectivity.ownDeviceSync;
        expect(prefs.amount(SyncCategory.files), SyncAmount.recent);
        expect(prefs.amount(SyncCategory.media), SyncAmount.off);
        expect(vault._snapshot.identity!.connectivity.ownDeviceSync, prefs);
        expect(alice.linkedHistoryEditor, isNull);
        Future<void> period(int days) async {
          await tap(keyed(''));
          final selector = tester.widget<DropdownButton<int>>(keyed('-days'));
          selector.onChanged!(days);
          await tester.pump();
          await tap(keyed('-save'));
        }
        await period(7);
        expect(keyed('-allow'), findsNothing);
        expect(vault._snapshot.identity!.connectivity.ownDeviceSync.windowDays, 7);
        await period(30);
        expect(find.text('Messages · 30 days\nFiles · 30 days'), findsOneWidget);
        await tap(find.text('Cancel'));
        expect(alice.identity!.connectivity.ownDeviceSync.windowDays, 7);
        await period(30);
        await tap(keyed('-allow'));
        expect(vault._snapshot.identity!.connectivity.ownDeviceSync, prefs);
        Future<void> shortcut(String name) async {
          await tap(keyed(''));
          await tap(find.byKey(ValueKey('linked-preset-$name')));
          await tap(keyed('-save'));
        }
        await shortcut('independent');
        expect(keyed('-allow'), findsNothing);
        final stopped = alice.identity!.connectivity;
        expect(stopped.shareSettings, isFalse);
        expect(stopped.ownDeviceSync.mode, OwnDeviceSyncMode.independent);
        await shortcut('contactsOnly');
        await tap(keyed('-allow'));
        final contacts = alice.identity!.connectivity.ownDeviceSync;
        expect(contacts.mode, OwnDeviceSyncMode.contactsOnly);
        expect(contacts.allows(SyncCategory.contacts), isTrue);
        expect(contacts.allows(SyncCategory.settings), isFalse);
        expect(contacts.allows(SyncCategory.saved), isFalse);
        await shortcut('full');
        await tap(find.text('Cancel'));
        expect(alice.identity!.connectivity.ownDeviceSync, same(contacts));
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('history controls require current canary consent and show save failure', (tester) async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final vault = (await tester.runAsync(() async => _MemoryVaultStore()))!;
        final (alice, _, phone, _, _, _) = (await tester.runAsync(() => linkedPair(aliceVault: vault)))!;
        Future<void> panel(MessengerController c, bool canary) => tester.pumpWidget(
          MaterialApp(home: Scaffold(body: SingleChildScrollView(
            child: ListenableBuilder(listenable: c,
              builder: (_, _) => DevicesPanel(controller: c, canaryFeatures: canary))))));
        Finder keyed(String id) => find.byKey(ValueKey('linked-history$id'));
        Future<void> tap(Finder f) async {
          await tester.ensureVisible(f);
          await tester.pumpAndSettle();
          await tester.tap(f);
          await tester.pumpAndSettle();
        }
        Future<void> expand() async {
          await tap(keyed(''));
          await tap(keyed('-saved'));
          await tap(keyed('-save'));
          expect(keyed('-allow'), findsOneWidget);
        }
        await panel(alice, false);
        expect(keyed(''), findsNothing);
        await panel(alice, true);
        await tap(keyed(''));
        expect(tester.widget<FilledButton>(keyed('-save')).onPressed, isNull);
        await tap(find.descendant(of: keyed('-days'), matching: find.text('7 days')));
        await tap(keyed('-saved'));
        await tap(keyed('-save'));
        expect(alice.linkedHistoryEditor!.days, 7);
        expect(alice.linkedHistoryEditor!.savedAll, isFalse);
        await expand();
        await tap(find.text('Cancel'));
        expect(alice.linkedHistoryEditor!.savedAll, isFalse);
        await expand();
        await panel(phone, true);
        await tap(keyed('-allow'));
        expect(alice.linkedHistoryEditor!.savedAll, isFalse);
        expect(phone.linkedHistoryEditor!.days, 30);
        await panel(alice, true);
        await expand();
        vault.failSaves = true;
        await tap(keyed('-allow'));
        vault.failSaves = false;
        expect(find.textContaining('Could not save history limits'), findsOneWidget);
        expect(alice.linkedHistoryEditor!.savedAll, isFalse);
        await expand();
        await tap(keyed('-allow'));
        expect(alice.linkedHistoryEditor!.savedAll, isTrue);
        expect(alice.linkedHistoryEditor!.days, 7);
        // Drain the controller's coalesced transfer-foreground notice.
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pumpWidget(const SizedBox.shrink());
      });

      test('recent seven-day policy refuses older direct and Saved history', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final prefs = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.full)
            .withCategory(SyncCategory.saved, SyncAmount.recent)
            .withWindowDays(7);
        await phone.updateGlobalConnectivity(phone.identity!.connectivity.copyWith(ownDeviceSync: prefs));
        final now = DateTime.now().toUtc();
        String row(String id, String sender, bool outgoing, int days) => jsonEncode(
          ChatMessage(id: id, conversationId: 'conv', senderDeviceId: sender,
            recipientDeviceId: phone.identity!.deviceId, body: id, outbound: outgoing,
            state: DeliveryState.delivered, createdAt: now.subtract(Duration(days: days))).toJson());
        final direct = bob.identity!.deviceId;
        final owner = phone.identity!.deviceId;
        final sender = alice.identity!.deviceId;
        phone.importHistoryPageForTesting(sender, {'chat': direct, 'messages': [
          row('new-direct', direct, false, 1), row('old-direct', direct, false, 8),
        ], 'more': false});
        phone.importHistoryPageForTesting(sender, {'chat': 'saved', 'messages': [
          row('new-saved', owner, true, 1), row('old-saved', owner, true, 8),
        ], 'more': false});
        final directIds = phone.messagesFor(direct).map((m) => m.id).toSet();
        final savedIds = phone.messagesFor(owner).map((m) => m.id).toSet();
        expect(directIds, contains('new-direct'));
        expect(savedIds, contains('new-saved'));
        expect({if (directIds.contains('old-direct')) 'old-direct', if (savedIds.contains('old-saved')) 'old-saved'}, isEmpty);
        final all = prefs.withCategory(SyncCategory.messages, SyncAmount.all)
            .withCategory(SyncCategory.saved, SyncAmount.all);
        await phone.updateGlobalConnectivity(phone.identity!.connectivity.copyWith(ownDeviceSync: all));
        phone.importHistoryPageForTesting(sender, {'chat': direct, 'messages': [row('all-direct', direct, false, 8)], 'more': false});
        phone.importHistoryPageForTesting(sender, {'chat': 'saved', 'messages': [row('all-saved', owner, true, 8)], 'more': false});
        expect(phone.messagesFor(direct).map((m) => m.id), contains('all-direct'));
        expect(phone.messagesFor(owner).map((m) => m.id), contains('all-saved'));
      });

      test('a history page takes only what the chat can hold, and leaves '
          'what arrived here unread', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        await bob.sendMessage(contact: bob.contacts.single, body: 'live');
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.messagesFor(bobId).any((m) => m.body == 'live');
        }, reason: 'the phone did not get it');
        expect(phone.unreadCountFor(bobId), 1);
        final now = DateTime.now().toUtc();
        String page(
          String id,
          String from, {
          required bool outbound,
          DateTime? at,
          DateTime? received,
        }) => jsonEncode(
          ChatMessage(
            id: id,
            conversationId: phone.contactByDeviceId(bobId)!.deviceId == bobId
                ? 'conv'
                : 'conv',
            senderDeviceId: from,
            recipientDeviceId: phone.identity!.deviceId,
            body: 'history $id',
            outbound: outbound,
            state: DeliveryState.delivered,
            createdAt: at ?? now.subtract(const Duration(hours: 1)),
          ).copyWith(receivedAt: received).toJson(),
        );
        phone.importHistoryPageForTesting(aliceId, {
          'chat': bobId,
          'messages': [
            // From Bob, "arrived" in the future on the other device.
            page(
              'h1',
              bobId,
              outbound: false,
              received: now.add(const Duration(hours: 1)),
            ),
            // From someone who is not Bob.
            page('h2', 'dev-stranger', outbound: false),
            // "Sent" by Bob, which only this account can send.
            page('h3', bobId, outbound: true),
            // From the future.
            page(
              'h4',
              bobId,
              outbound: false,
              at: now.add(const Duration(days: 1)),
            ),
          ],
          'more': false,
        });
        final ids = phone.messagesFor(bobId).map((m) => m.id).toSet();
        expect(ids.containsAll({'h1', 'h4'}), isTrue);
        expect(ids.intersection({'h2', 'h3'}), isEmpty);
        final future = phone
            .messagesFor(bobId)
            .singleWhere((m) => m.id == 'h4');
        expect(
          future.createdAt.isAfter(
            DateTime.now().toUtc().add(const Duration(seconds: 5)),
          ),
          isFalse,
        );
        // What arrived here unread is still unread.
        expect(phone.unreadCountFor(bobId), greaterThanOrEqualTo(1));
        expect(
          phone.messagesFor(bobId).singleWhere((m) => m.body == 'live').body,
          'live',
        );
      });

      for (final change in ['same owner', 'replacement', 'held reset', 'late timer']) {
        test('seen batch follows owner through $change', () async {
          final vault = _MemoryVaultStore();
          final bridge = _HeldResetBridge();
          final (alice, bob, phone, _, _, _) = await linkedPair(
            aliceVault: vault, aliceBridge: bridge,
          );
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final timers = <Timer>[];
          final callbacks = <void Function()>[];
          alice.seenTimerForTesting = (delay, callback) {
            expect(delay, const Duration(seconds: 1));
            final timer = Timer(const Duration(hours: 1), callback);
            timers.add(timer);
            callbacks.add(() { timer.cancel(); callback(); });
            return timer;
          };
          Future<void> receive(String id) async {
            await bob.sendMessage(contact: bob.contacts.single, body: id, outgoingMessageId: id);
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return alice.messagesFor(bob.identity!.deviceId).any((m) => m.id == id);
            }, reason: 'message not received');
          }
          await receive('prior');
          expect(callbacks, hasLength(1));
          await alice.flushPendingChanges();
          final prior = vault._snapshot.toJson();
          var destination = phone.identity!.deviceId;
          List<Object?> queued() => [
            for (final event in alice.queuedSyncEventsForTesting('seen', destination))
              ...event['ids'] as List,
          ];
          expect(queued(), isEmpty);
          if (change == 'held reset') {
            final entered = bridge.started = Completer<void>();
            final release = bridge.release = Completer<void>();
            final reset = alice.resetIdentity();
            try {
              await entered.future.timeout(const Duration(seconds: 5));
              expect(alice.identity, isNotNull);
              callbacks.single();
              expect(queued(), isEmpty);
            } finally {
              release.complete();
              await reset;
            }
            return;
          }
          if (change == 'replacement' || change == 'late timer') {
            final replacement = _MemoryVaultStore();
            final (other, _, sibling, _, _, _) = await linkedPair(aliceVault: replacement);
            await other.setOwnDeviceSyncSpeed(SyncSpeed.paused);
            await other.flushPendingChanges();
            vault._snapshot = VaultSnapshot.fromJson(replacement._snapshot.toJson());
            await alice.initialize();
            destination = sibling.identity!.deviceId;
            expect(alice.identity!.deviceId, other.identity!.deviceId);
            expect(alice.ownDevices.single.deviceId, destination);
            if (change == 'replacement') {
              callbacks.single();
              expect(queued(), isEmpty);
              return;
            }
            expect(timers.first.isActive, isFalse);
            destination = phone.identity!.deviceId;
          }
          vault._snapshot = VaultSnapshot.fromJson(prior);
          await alice.initialize();
          final bobId = bob.identity!.deviceId;
          if (change == 'same owner') {
            expect(timers.single.isActive, isTrue);
            callbacks.single();
            expect(queued(), ['$bobId|prior']);
            await receive('later');
            expect(callbacks, hasLength(2));
            callbacks.first();
            expect(queued(), ['$bobId|prior']);
            expect(timers.last.isActive, isTrue);
            callbacks.last();
            expect(queued(), ['$bobId|prior', '$bobId|later']);
          } else {
            await receive('fresh');
            expect(callbacks, hasLength(2));
            callbacks.first();
            expect(queued(), isEmpty);
            expect(timers.last.isActive, isTrue);
            callbacks.last();
            expect(queued(), ['$bobId|fresh']);
          }
        });
      }

      for (final change in ['same owner', 'replacement', 'switched back', 'held reset', 'arrival clock', 'ratcheted replacement']) {
        test('direct publication delayed across $change', () async {
          final ratcheted = change == 'ratcheted replacement';
          final leaving = change == 'replacement' || ratcheted;
          final vault = _MemoryVaultStore();
          final relay = _FakeRelayClient();
          final bridge = _HeldResetBridge();
          void Function()? interrupt;
          final alice = await _createController(
            nowProvider: () {
              final callback = interrupt;
              interrupt = null;
              callback?.call();
              return DateTime.now();
            },
            platformBridge: bridge,
            ratchetEngine: ratcheted ? FakeRatchetEngine() : null,
            relayClient: relay, displayName: 'First', vaultStore: vault,
          );
          addTearDown(alice.dispose);
          final bob = await _createController(
            relayClient: relay,
            displayName: 'Sender',
            ratchetEngine: ratcheted ? FakeRatchetEngine() : null,
          );
          addTearDown(bob.dispose);
          await _pairControllers(alice, bob);
          final receiver = alice.identity!.deviceId;
          final sender = bob.identity!.deviceId;
          if (ratcheted) {
            for (var round = 0; round < 40; round++) {
              if (await alice.hasRatchetSessionForTesting(sender) &&
                  await bob.hasRatchetSessionForTesting(receiver)) {
                break;
              }
              for (final controller in [alice, bob]) {
                await controller.retryUnacknowledgedMessagesNow();
                await controller.pollNow();
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(await alice.hasRatchetSessionForTesting(sender), isTrue);
            expect(await bob.hasRatchetSessionForTesting(receiver), isTrue);
          }
          final replacement = _MemoryVaultStore();
          final (other, _, phone, _, _, _) = await linkedPair(aliceVault: replacement);
          await other.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          await other.flushPendingChanges();
          await alice.flushPendingChanges();
          final original = vault._snapshot.toJson();
          Future<void> restore(Map<String, dynamic> state) async {
            vault._snapshot = VaultSnapshot.fromJson(state);
            await alice.initialize();
          }
          relay.strictLeases = true;
          final entered = Completer<void>();
          final release = Completer<void>();
          Future<void>? reset;
          alice.beforeDirectPublicationForTesting = () async {
            alice.beforeDirectPublicationForTesting = null;
            entered.complete();
            await release.future;
            if (change == 'arrival clock') {
              interrupt = () { reset = alice.resetIdentity(); };
            }
          };
          const id = 'inbound-before-switch';
          await bob.sendMessage(contact: bob.contacts.single, body: 'synthetic', outgoingMessageId: id);
          final dispatch = alice.pollNow();
          try {
            await entered.future.timeout(const Duration(seconds: 5));
            final row = relay._rows[receiver]!.firstWhere((r) => r.envelope.messageId == id);
            expect(row.leaseId, isNotNull);
            expect(row.envelope.protocolVersion, ratcheted ? 3 : 2);
            expect(await alice.processEnvelopesForTesting(
              [row.envelope], route: MessageRoute.conestRelay, settleReceipts: false,
            ), 0);
            if (change == 'held reset' || change == 'arrival clock') {
              final started = bridge.started = Completer<void>();
              final finish = bridge.release = Completer<void>();
              if (change == 'held reset') reset = alice.resetIdentity();
              addTearDown(() async {
                if (!finish.isCompleted) finish.complete();
                await reset;
              });
              if (change == 'held reset') {
                await started.future.timeout(const Duration(seconds: 1));
              }
              expect(alice.identity!.deviceId, receiver);
            } else {
              if (change != 'same owner') {
                await restore(replacement._snapshot.toJson());
                expect(alice.identity!.deviceId, other.identity!.deviceId);
              }
              if (!leaving) {
                await restore(original);
                expect(alice.identity!.deviceId, receiver);
              }
            }
          } finally {
            release.complete();
          }
          await dispatch;
          if (change == 'arrival clock') {
            // The poll retires immediately. Closing the old group history
            // can still be in progress before reset enters the platform.
            await bridge.started!.future.timeout(const Duration(seconds: 1));
            expect(bridge.started!.isCompleted, isTrue);
          }
          final admitted = change == 'same owner';
          final held = relay._rows[receiver]!.any((row) => row.envelope.messageId == id);
          final rows = alice.messagesFor(sender).where((row) => row.id == id);
          final queued = alice.queuedSyncForTesting('rx', phone.identity!.deviceId);
          expect((rows.length, queued, held), admitted ? (1, 0, false) : (0, 0, true));
          if (!admitted) {
            expect(relay.storedEnvelopes.where((e) => e.kind == 'ack' &&
                e.acknowledgedMessageId == id && e.senderDeviceId == receiver), isEmpty);
            if (reset != null) {
              bridge.release!.complete();
              await reset;
            }
            if (change != 'switched back') await restore(original);
            for (final row in relay._rows[receiver]!) {
              row.leasedAt = DateTime.now().subtract(const Duration(minutes: 2));
            }
            await alice.pollNow();
            expect(alice.messagesFor(sender).where((row) => row.id == id).single.body, 'synthetic');
            expect(relay._rows[receiver]!.where((r) => r.envelope.messageId == id), isEmpty);
          }
        });
      }

      for (final change in [
        'same owner', 'replacement', 'switched back', 'reset', 'held revoke',
      ]) {
        test('early receipt follows local owner through $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, _, _, _) = await linkedPair(aliceVault: vault);
          final receiver = alice.identity!.deviceId;
          final sender = phone.identity!.deviceId;
          final chat = bob.identity!.deviceId;
          final contact = alice.contacts.singleWhere((c) => c.deviceId == chat);
          final replacement = _MemoryVaultStore();
          final (other, _, sibling, network, relay, _) = await linkedPair(aliceVault: replacement);
          await other.flushPendingChanges();
          final next = replacement._snapshot.copyWith(
            contacts: [...replacement._snapshot.contacts, contact],
          ).toJson();
          await alice.flushPendingChanges();
          final original = vault._snapshot.toJson();
          final entered = Completer<void>();
          final release = Completer<void>();
          if (change == 'held revoke') {
            alice.afterOwnSyncDecryptionForTesting = (type) async {
              if (type != 'state') return;
              alice.afterOwnSyncDecryptionForTesting = null;
              entered.complete();
              await release.future;
            };
          }
          final finished = syncDispatch(alice, 'state');
          final pending = phone.sendAccountSyncBatchForTesting(receiver, [
            for (final state in ['read', 'delivered'])
              {'type': 'state', 'chat': chat, 'id': 'early-$state', 'state': state},
            {'type': 'reach', 'heard': {'state-done': 1}},
          ]);
          if (change == 'held revoke') {
            try {
              // A receipt can take the relay before the direct link is warm.
              // Drain it up to the same decryption barrier as a direct send.
              await _waitForIroh(() {
                if (!entered.isCompleted) unawaited(alice.pollNow());
                return entered.isCompleted;
              }, reason: 'receipt did not reach decryption',
                  timeout: const Duration(seconds: 5));
              await alice.revokeAccountDevice(sender);
              expect(alice.accountDevices!.deviceFor(sender), isNull);
              vault._snapshot = VaultSnapshot.fromJson(original);
              await alice.initialize();
            } finally {
              release.complete();
            }
          }
          await pending;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return finished.isCompleted;
          }, reason: 'initial receipt bundle not processed');
          expect(
            alice.ownReachForTesting(sender)?['state-done'],
            change == 'held revoke' ? null : 1,
          );
          if (change == 'reset') await alice.resetIdentity();
          if (change == 'replacement' || change == 'switched back') {
            vault._snapshot = VaultSnapshot.fromJson(next);
            await alice.initialize();
            expect(alice.identity!.deviceId, other.identity!.deviceId);
          }
          if (change != 'replacement' && change != 'held revoke') {
            vault._snapshot = VaultSnapshot.fromJson(original);
            await alice.initialize();
            expect(alice.identity!.deviceId, receiver);
          }
          final events = [
            for (final state in ['read', 'delivered', 'fresh'])
              {'type': 'sent', 'chat': chat, 'id': 'early-$state', 'payload': state},
            {'type': 'state', 'chat': chat, 'id': 'early-fresh', 'state': 'delivered'},
          ];
          if (change == 'replacement') {
            final before = relay.storedEnvelopes.length;
            network.blockedPairs.add((
              sibling.identity!.irohEndpointId!,
              other.identity!.irohEndpointId!,
            ));
            await sibling.sendAccountSyncBatchForTesting(other.identity!.deviceId, events);
            final copy = relay.storedEnvelopes.skip(before).firstWhere((e) =>
                e.kind == 'account_sync' && e.senderDeviceId == sibling.identity!.deviceId);
            await alice.processEnvelopesForTesting([copy], failOnProcessingError: true);
          } else {
            await phone.sendAccountSyncBatchForTesting(receiver, events);
          }
          DeliveryState? status(String suffix) => alice.messagesFor(chat)
              .where((m) => m.id == 'early-$suffix').firstOrNull?.state;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return status('fresh') == DeliveryState.delivered;
          }, reason: 'new owner could not accept fresh state');
          expect((status('read'), status('delivered')), change == 'same owner'
              ? (DeliveryState.read, DeliveryState.delivered)
              : (DeliveryState.relayed, DeliveryState.relayed));
        });
      }

      for (final revoke in [false, true]) {
        test('early receipt across file preparation revoke=$revoke', () async {
          final root = await Directory.systemTemp.createTemp('early-state-');
          addTearDown(() => root.delete(recursive: true));
          Future<void> Function()? interrupt;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceAttachmentRoot: () async => root,
            aliceStorageCapacity: (_) async {
              final action = interrupt;
              interrupt = null;
              await action?.call();
              return const StorageCapacity(
                freeBytes: 100 * 1024 * 1024 * 1024,
                totalBytes: 200 * 1024 * 1024 * 1024,
              );
            },
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final chat = bob.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          final file = AttachmentDescriptor(
            id: 'early-file',
            fileName: 'test.jpg',
            mimeType: 'image/jpeg',
            sizeBytes: 3,
            chunkSize: 128 * 1024,
            chunkCount: 1,
            chunkHashes: const [],
            fileHashBase64: base64Encode(List<int>.filled(32, 7)),
            encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
            noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
            createdAt: DateTime.now().toUtc(),
          );
          var waited = false;
          interrupt = () async {
            if (revoke) await alice.revokeAccountDevice(peer);
            waited = true;
          };
          final finished = syncDispatch(alice, 'state');
          await phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'state', 'chat': chat, 'id': 'early-file-row', 'state': 'read',
              'attachmentComplete': {'id': file.id, 'sha256': file.fileHashBase64},
            },
            {
              'type': 'sent', 'chat': chat, 'id': 'early-file-row', 'payload': 'file',
              'attachment': {'descriptor': file.toJson()},
            },
            {'type': 'reach', 'heard': {'early-file-done': 1}},
          ]);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return finished.isCompleted;
          }, reason: 'file bundle not processed');
          expect(alice.ownReachForTesting(peer)?['early-file-done'], revoke ? null : 1);
          expect(waited, isTrue);
          final row = alice.messagesFor(chat).singleWhere((m) => m.id == 'early-file-row');
          expect(row.state, revoke ? DeliveryState.relayed : DeliveryState.read);
        });
      }

      test(
        'linked file receipts require the original sender and exact file',
        () async {
          final (alice, bob, phone, _, _, advance) = await linkedPair();
          advance(const Duration(seconds: 5));
          await bob.updateGlobalConnectivity(
            bob.identity!.connectivity.copyWith(
              autoDownloadPreset: AutoDownloadPreset.custom,
            ),
          );
          final chat = bob.identity!.deviceId;
          final local = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          await alice.sendAttachment(
            contact: alice.contacts.singleWhere((c) => c.deviceId == chat),
            bytes: Uint8List(1234),
            fileName: 'confirmed.bin',
          );
          final original = alice
              .messagesFor(chat)
              .singleWhere((m) => m.hasAttachment);
          final file = original.attachment!;
          ChatMessage origin() =>
              alice.messagesFor(chat).singleWhere((m) => m.id == original.id);
          ChatMessage? copy() => phone
              .messagesFor(chat)
              .where((m) => m.id == original.id)
              .firstOrNull;
          Future<void> wait(bool Function() ready, String reason) =>
              _waitForIroh(() {
                for (final c in [alice, bob, phone]) {
                  unawaited(c.pollNow());
                }
                return ready();
              }, reason: reason);
          await wait(
            () => copy() != null && bob.attachmentAwaitingAcceptance(file.id),
            'missing offers',
          );
          final plain = {'type': 'state', 'chat': chat, 'id': original.id};
          final complete = {'id': file.id, 'sha256': file.fileHashBase64};
          // A linked recipient of the sent copy cannot confirm the source.
          await phone.sendAccountSyncBatchForTesting(local, [
            for (final state in ['delivered', 'read']) ...[
              {...plain, 'state': state},
              {...plain, 'state': state, 'attachmentComplete': complete},
            ],
            {
              'type': 'reach',
              'heard': {'local-check': 1},
            },
          ]);
          await alice.sendAccountSyncBatchForTesting(peer, [
            for (final state in ['delivered', 'read']) ...[
              {...plain, 'state': state},
              {
                ...plain,
                'state': state,
                'attachmentComplete': {...complete, 'id': 'other'},
              },
              {
                ...plain,
                'state': state,
                'attachmentComplete': {
                  ...complete,
                  'sha256': base64Encode(Uint8List(32)),
                },
              },
            ],
            {
              'type': 'reach',
              'heard': {'remote-check': 1},
            },
          ]);
          await wait(
            () =>
                alice.ownReachForTesting(peer)?['local-check'] == 1 &&
                phone.ownReachForTesting(local)?['remote-check'] == 1,
            'receipt controls did not arrive',
          );
          expect(origin().state.awaitsRecipientAck, isTrue);
          expect(copy()!.state, DeliveryState.relayed);
          expect(bob.attachmentAvailableLocally(file.id), isFalse);
          await bob.acceptIncomingAttachment(file.id);
          await wait(
            () =>
                origin().state == DeliveryState.delivered &&
                copy()?.state == DeliveryState.delivered,
            'file completion did not propagate',
          );
          final incoming = bob
              .messagesFor(local)
              .singleWhere((m) => m.id == original.id);
          advance(const Duration(seconds: 5));
          final before = bob.readReceiptsSent;
          await bob.markConversationReadThroughMessage(local, incoming);
          await bob.settleReceiptsForTesting();
          expect(bob.readReceiptsSent, greaterThan(before));
          await wait(
            () => origin().state == DeliveryState.read,
            'contact read not received',
          );
          await wait(
            () =>
                origin().state == DeliveryState.read &&
                copy()?.state == DeliveryState.read,
            'verified read did not propagate',
          );
        },
      );

      test('early generic receipts cannot confirm a linked file', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final chat = bob.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        final file = AttachmentDescriptor(
          id: 'legacy-file',
          fileName: 'legacy.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 3,
          chunkSize: 128 * 1024,
          chunkCount: 1,
          chunkHashes: const [],
          fileHashBase64: base64Encode(List<int>.filled(32, 7)),
          encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
          noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
          createdAt: DateTime.now().toUtc(),
        );
        await phone.sendAccountSyncBatchForTesting(alice.identity!.deviceId, [
          for (final state in ['delivered', 'read']) ...[
            {
              'type': 'state',
              'chat': chat,
              'id': 'legacy-$state',
              'state': state,
            },
            {
              'type': 'sent',
              'chat': chat,
              'id': 'legacy-$state',
              'payload': 'old',
              'attachment': {
                'descriptor': {...file.toJson(), 'id': 'legacy-$state'},
              },
            },
          ],
          {
            'type': 'reach',
            'heard': {'generic-done': 1},
          },
        ]);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.ownReachForTesting(peer)?['generic-done'] == 1;
        }, reason: 'legacy bundle not processed');
        for (final state in ['delivered', 'read']) {
          expect(
            alice
                .messagesFor(chat)
                .singleWhere((m) => m.id == 'legacy-$state')
                .state,
            DeliveryState.relayed,
          );
        }
      });

      for (final change in [
        'same profile',
        'revoke then restore',
        'reset then restore',
      ]) {
        test('seen cleanup after decrypt and $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          final chat = bob.identity!.deviceId;
          relay.shouldFailStore = (_, _, _, _, envelope) =>
              envelope.recipientDeviceId == peer;
          for (final other in [alice, bob]) {
            network.blockedPairs.add((
              other.identity!.irohEndpointId!,
              phone.identity!.irohEndpointId!,
            ));
          }
          for (final id in ['target', 'unrelated']) {
            await bob.sendMessage(
              contact: bob.contacts.single,
              body: id,
              outgoingMessageId: id,
            );
          }
          Set<Object?> queued() => alice
              .queuedSyncEventsForTesting('rx', peer)
              .map((event) => event['id'])
              .toSet();
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return queued().length == 2;
          }, reason: 'two copies were not queued');
          await alice.flushPendingChanges();
          final snapshot = vault._snapshot.toJson();
          final entered = Completer<void>();
          final release = Completer<void>();
          alice.afterOwnSyncDecryptionForTesting = (type) async {
            if (type != 'seen') return;
            alice.afterOwnSyncDecryptionForTesting = null;
            entered.complete();
            await release.future;
          };
          Future<void> send(String tag) =>
              phone.sendAccountSyncBatchForTesting(me, [
                {
                  'type': 'seen',
                  'ids': ['$chat|target'],
                },
                {
                  'type': 'reach',
                  'heard': {tag: 1},
                },
              ]);
          Future<void> received(String tag) => _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?[tag] == 1;
          }, reason: 'missing control after $tag');
          final finished = syncDispatch(alice, 'seen');
          final pending = send('held');
          try {
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return entered.isCompleted;
            }, reason: 'the first notice did not reach decryption');
            if (change == 'revoke then restore') {
              await alice.revokeAccountDevice(peer);
              expect(alice.accountDevices!.deviceFor(peer), isNull);
            } else if (change == 'reset then restore') {
              await alice.resetIdentity();
              expect(alice.identity, isNull);
            }
            vault._snapshot = VaultSnapshot.fromJson(snapshot);
            await alice.initialize();
            expect(queued(), {'target', 'unrelated'});
          } finally {
            release.complete();
          }
          await pending;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return finished.isCompleted;
          }, reason: 'held seen notice did not finish');
          expect(alice.ownReachForTesting(peer)?['held'], change == 'same profile' ? 1 : null);
          expect(queued(), {
            if (change != 'same profile') 'target',
            'unrelated',
          });
          await send('fresh');
          await received('fresh');
          expect(queued(), {'unrelated'});
        });
      }

      test('one that reached every device is not passed on', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        await bob.sendMessage(contact: bob.contacts.single, body: 'to all');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.messagesFor(bobId).any((m) => m.body == 'to all') &&
              phone.messagesFor(bobId).any((m) => m.body == 'to all');
        }, reason: 'both did not get it');
        // Each says it has it, before the wait is over (the clock stands).
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.queuedReceivedSyncForTesting == 0 &&
              phone.queuedReceivedSyncForTesting == 0;
        }, reason: 'what was queued to pass on was not dropped');
        expect(
          phone.messagesFor(bobId).single.route,
          isNot(MessageRoute.viaOwnDevice),
        );
      });

      Future<Uint8List> fileBytes() async {
        final bytes = Uint8List(200 * 1024);
        for (var i = 0; i < bytes.length; i += 7) {
          bytes[i] = (i * 31) & 0xff;
        }
        return bytes;
      }

      Future<String> waitForFile(
        MessengerController who,
        String chatId,
        String name,
        MessengerController alice,
        MessengerController phone,
        MessengerController bob,
      ) async {
        String? id;
        await _waitForIroh(
          () {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            final m = who
                .messagesFor(chatId)
                .where((m) => m.attachment?.fileName == name)
                .firstOrNull;
            id = m?.attachment?.id;
            return id != null && who.attachmentAvailableLocally(id!);
          },
          reason: 'the file did not reach the device',
          timeout: const Duration(seconds: 30),
        );
        return id!;
      }

      for (final interruption in [
        'before promotion', 'after promotion', 'corrupt', 'corrupt after promotion',
        'legacy missing tally', 'conflicting tally', 'messages disabled', 'revoked source',
        'manual resume', 'rapid resume', 'peer resume',
      ]) {
        test('linked media checkpoint recovers $interruption', () async {
          final root = await Directory.systemTemp.createTemp('own-file-checkpoint-');
          addTearDown(() => root.delete(recursive: true));
          final vault = _MemoryVaultStore();
          var stopped = false;
          final (alice, bob, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
            aliceAttachmentRoot: () async => root,
            aliceStopped: () => stopped,
          );
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          final bytes = Uint8List.fromList(List.generate(192 * 1024, (i) => i % 251));
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: bytes,
            fileName: 'checkpoint.bin',
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            return vault._snapshot.transferSessions.any((s) => s.chatDeviceId != null);
          });
          await alice.flushPendingChanges();
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          final session = vault._snapshot.transferSessions.singleWhere((s) => s.chatDeviceId != null);
          final id = session.id;
          final descriptor = session.attachment;
          final partial = File(p.join(root.path, session.relativePath));
          expect(await partial.length(), bytes.length);
          final corrupt = interruption.startsWith('corrupt');
          final bad = corrupt || interruption == 'conflicting tally';
          await partial.writeAsBytes(corrupt ? Uint8List(bytes.length) : bytes, flush: true);
          // Crash immediately after the final durable bitmap, on either
          // side of the atomic rename, before session removal was saved.
          if (interruption.endsWith('after promotion')) {
            await partial.rename(p.join(root.path, 'cache',
                attachmentStorageKey('sha256:${descriptor.fileHashBase64}')));
          }
          final peerResume = interruption == 'peer resume';
          final manual = !peerResume && interruption.endsWith('resume');
          final checkpoint = session.copyWith(
            state: manual || peerResume ? TransferState.paused : TransferState.transferring,
            pausedByMe: manual,
            pausedByPeer: peerResume,
            completedChunks: List.generate(descriptor.effectiveChunkCount, (i) => i),
            bytesTransferred: interruption == 'conflicting tally' ? bytes.length - 1 : bytes.length,
          );
          final image = vault._snapshot.copyWith(transferSessions: [checkpoint]).toJson();
          if (interruption == 'legacy missing tally') {
            (image['transferSessions'] as List).single.remove('bytesTransferred');
          }
          vault._snapshot = VaultSnapshot.fromJson(image);
          Future<MessengerController> reopen() => _createController(
            relayClient: relay, displayName: 'Alice', vaultStore: vault,
            createIdentity: false, transportRegistryFactory: network.registry,
            attachmentRootProvider: () async => root,
          );
          var again = await reopen();
          addTearDown(() async {
            again.dispose();
            await again.flushPendingChanges();
          });
          expect(again.attachmentAvailableLocally(id), isFalse);
          expect(again.attachmentAwaitingAcceptance(id), interruption == 'conflicting tally');
          expect(await again.attachmentCachePathFor(id), isNull);
          if (interruption == 'revoked source') {
            await again.revokeAccountDevice(phone.identity!.deviceId);
          }
          if (interruption == 'messages disabled') {
            await again.updateGlobalConnectivity(again.identity!.connectivity.copyWith(
              ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
                SyncCategory.messages, SyncAmount.off,
              ),
            ));
          }
          await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          if (peerResume) {
            expect(again.pauseStateFor(id)?.pausedByPeer, isTrue);
            await again.resumeAttachment(id);
            expect(again.pauseStateFor(id)?.pausedByPeer, isTrue);
            final crypto = CryptoService(identityProvider: () => phone.identity!);
            final target = again.identity!.deviceId;
            final resume = await crypto.encryptPayloadEnvelope(
              kind: 'attachment_pause_control',
              messageId: 'peer-resume',
              conversationId: crypto.conversationIdFor(target),
              senderAccountId: phone.identity!.accountId,
              senderDeviceId: phone.identity!.deviceId,
              recipientDeviceId: target,
              contact: phone.ownDevices.singleWhere((d) => d.deviceId == target),
              plaintext: jsonEncode({'attachmentId': id, 'paused': false}),
            );
            network.inject(again.identity!, phone.identity!.irohEndpointId!, resume);
          }
          if (manual) {
            expect(again.pauseStateFor(id)?.pausedByMe, isTrue);
            expect(again.attachmentAvailableLocally(id), isFalse);
            final first = again.resumeAttachment(id);
            if (interruption == 'rapid resume') {
              // No yield between taps. The first verification is still
              // waiting for its disk read when the journal changes.
              final pause = again.pauseAttachment(id);
              final resume = again.resumeAttachment(id);
              await Future.wait([first, pause, resume]);
            } else {
              await first;
            }
          }
          if (interruption == 'revoked source' || interruption == 'messages disabled') {
            await again.flushPendingChanges();
            expect(again.attachmentAvailableLocally(id), isFalse);
            expect(await again.attachmentCachePathFor(id), isNull);
            if (interruption == 'revoked source') return;
            await again.updateGlobalConnectivity(again.identity!.connectivity.copyWith(
              ownDeviceSync: OwnDeviceSyncPrefs.legacy,
            ));
          }
          await _waitForIroh(() => bad
              ? again.attachmentAwaitingAcceptance(id)
              : again.attachmentAvailableLocally(id),
              reason: 'complete journal stayed stuck without a missing block');
          await again.flushPendingChanges();
          expect(again.attachmentAvailableLocally(id), !bad);
          expect(again.recentDebugLog.any((line) =>
              line.contains('chunk_req tx') && line.contains(id)), isFalse);
          if (bad) {
            expect(vault._snapshot.transferSessions.single.completedChunks, isEmpty);
            expect(again.attachmentTransferProgress(id), 0);
          } else {
            expect(vault._snapshot.transferSessions, isEmpty);
            expect(again.attachmentTransferProgress(id), isNull);
            expect(await File((await again.attachmentCachePathFor(id))!).readAsBytes(), bytes);
          }
          again.dispose();
          await again.flushPendingChanges();
          vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
          again = await reopen();
          expect(again.attachmentAvailableLocally(id), !bad);
          expect(again.attachmentAwaitingAcceptance(id), bad);
          expect(await again.attachmentCachePathFor(id), bad ? isNull : isNotNull);
          if (bad) {
            expect(again.attachmentBytesFor(id), isNull);
            expect(again.attachmentTransferProgress(id), 0);
          }
        });
      }

      test('a final direct block overlaps a partial checkpoint', () async {
        final vault = _HeldFileCheckpoint();
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        Future<MessengerController> member(String name) async {
          final side = await _createController(
            relayClient: relay,
            displayName: name,
            transportRegistryFactory: network.registry,
            vaultStore: name == 'Bob' ? vault : null,
          );
          addTearDown(side.dispose);
          await side.updateGlobalConnectivity(_irohOnlyConnectivity);
          return side;
        }

        final alice = await member('Alice');
        final bob = await member('Bob');
        await _pairControllers(alice, bob);
        network.onAttachmentRange = (_, range, _) async {
          if (range.offset != 0) await vault.partial.future;
        };
        final bytes = Uint8List(1024 * 1024 + 1);
        String? id;
        try {
          await alice.sendAttachment(
            contact: alice.contacts.single,
            bytes: bytes,
            fileName: 'overlap.bin',
          );
          await _waitForIroh(() {
            id = bob.messagesFor(alice.identity!.deviceId)
                .where((m) => m.attachment?.fileName == 'overlap.bin')
                .firstOrNull?.attachment?.id;
            if (id != null && bob.attachmentAwaitingAcceptance(id!)) {
              unawaited(bob.acceptIncomingAttachment(id!));
            }
            return vault.partial.isCompleted && id != null &&
                bob.attachmentTransferProgress(id!) == 1;
          }, timeout: const Duration(seconds: 10));
          expect(bob.attachmentAvailableLocally(id!), isFalse);
        } finally {
          if (!vault.partial.isCompleted) vault.partial.complete();
          vault.release.complete();
        }
        await _waitForIroh(() => bob.attachmentAvailableLocally(id!));
        expect(vault.full?.bytesTransferred, bytes.length);
        expect(vault.full!.completedChunks.length, greaterThan(1));
      });

      test('a final linked block during a partial save still journals every block', () async {
        final vault = _HeldFileCheckpoint();
        final (alice, bob, phone, network, _, _) = await linkedPair(aliceVault: vault);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        final target = alice.identity!.irohEndpointId!;
        // Let one block trigger the normal checkpoint timer. All later
        // blocks arrive while that save is still pending.
        network.onAttachmentRange = (path, range, _) async {
          if (path.$2 == target && range.offset != 0) await vault.partial.future;
        };
        final bytes = Uint8List(4 * 1024 * 1024 + 1);
        String? id;
        try {
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: bytes,
            fileName: 'overlap.bin',
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            id = alice.messagesFor(bob.identity!.deviceId)
                .where((m) => m.attachment?.fileName == 'overlap.bin')
                .firstOrNull?.attachment?.id;
            return vault.partial.isCompleted && id != null &&
                alice.attachmentTransferProgress(id!) == 1;
          }, timeout: const Duration(seconds: 15),
             reason: 'final block did not overlap the pending checkpoint');
          expect(alice.attachmentAvailableLocally(id!), isFalse);
        } finally {
          if (!vault.partial.isCompleted) vault.partial.complete();
          vault.release.complete();
        }
        await _waitForIroh(() => alice.attachmentAvailableLocally(id!));
        expect(vault.full, isNotNull, reason: 'renamed without a complete restart journal');
        expect(vault.full!.bytesTransferred, bytes.length);
        expect(vault.full!.completedChunks.length, greaterThan(1));
      });

      for (final change in [
        'pause', 'files', 'revoke', 'delete', 'winner', 'conflict', 'swapped',
      ]) {
        test('M33 live linked publication rechecks $change', () async {
          final root = await Directory.systemTemp.createTemp('live-own-file-');
          addTearDown(() => root.delete(recursive: true));
          final disk = _MemoryVaultStore();
          final (alice, bob, phone, network, _, _) = await linkedPair(
            aliceVault: disk,
            aliceAttachmentRoot: () async => root,
          );
          final target = alice.identity!.irohEndpointId;
          var blocks = 0;
          network.onAttachmentRange = (path, range, dropped) async {
            if (!dropped && path.$2 == target) blocks++;
          };
          final bytes = Uint8List(128 * 1024)..[0] = 43;
          final done = Completer<TransferSession>();
          File cacheFor(TransferSession session) => File(p.join(root.path, 'cache',
              attachmentStorageKey('sha256:${session.attachment.fileHashBase64}')));
          final afterRename = change == 'files' || change == 'delete' || change == 'swapped';
          final marker = DateTime.utc(2001);
          var paid = 0;
          alice.ownFilePublishingForTesting = (id, promoted) async {
            if (promoted != afterRename) return;
            alice.ownFilePublishingForTesting = null;
            try {
              final session = (await disk.load()).transferSessions
                  .singleWhere((s) => s.id == id);
              expect(session.completedChunks.length, session.attachment.effectiveChunkCount);
              expect(session.bytesTransferred, session.attachment.sizeBytes);
              paid = blocks;
              switch (change) {
                case 'winner':
                case 'conflict':
                case 'swapped':
                  final cache = cacheFor(session);
                  await cache.writeAsBytes(
                    change == 'winner' ? bytes : Uint8List(bytes.length),
                    flush: true,
                  );
                  await cache.setLastModified(marker);
                case 'pause':
                  await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
                case 'files':
                  await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy
                      .withCategory(SyncCategory.files, SyncAmount.off));
                case 'revoke':
                  await alice.revokeAccountDevice(phone.identity!.deviceId);
                case 'delete':
                  await alice.deleteMessage(
                    contact: alice.contacts.singleWhere((c) => c.deviceId == bob.identity!.deviceId),
                    messageId: session.messageId,
                  );
              }
              Timer.run(() => done.complete(session));
            } catch (error, stack) {
              done.completeError(error, stack);
            }
          };
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: bytes,
            fileName: 'publication-$change.bin',
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            return done.isCompleted;
          }, reason: 'Missing publication boundary for $change');
          final session = await done.future;
          final id = session.id;
          final cache = cacheFor(session);
          if (change == 'winner') {
            await _waitForIroh(() => alice.attachmentAvailableLocally(id),
                reason: 'Uncontested verified copy was not adopted');
            expect((await cache.lastModified()).toUtc(), marker);
            expect(alice.attachmentBytesFor(id), bytes);
            expect(alice.ownSyncStatus().quota!.receivedFile, bytes.length);
            expect(blocks, paid);
            return;
          }
          final conflict = change == 'conflict' || change == 'swapped';
          if (conflict) {
            await _waitForIroh(
              () => alice.transferSnapshotFor(id)?.error == TransferSession.verifyRetry,
              reason: 'No retry for a conflicting cache file',
            );
          }
          await alice.flushPendingChanges();
          expect(alice.attachmentAvailableLocally(id), isFalse);
          expect(alice.attachmentBytesFor(id), isNull);
          expect(await alice.attachmentCachePathFor(id), isNull);
          if (change == 'delete') {
            expect((await disk.load()).transferSessions.where((s) => s.id == id), isEmpty);
            expect(alice.messageForAttachment(id), isNull);
            return;
          }
          if (change == 'revoke') {
            expect(alice.accountDevices?.deviceFor(phone.identity!.deviceId), isNull);
            return;
          }

          expect(paid, isPositive);
          expect(await cache.exists(), afterRename || conflict);
          expect(await File(p.join(root.path, session.relativePath)).exists(), !afterRename);
          expect(alice.ownSyncStatus().quota!.receivedFile, bytes.length);
          if (conflict) {
            expect(await cache.readAsBytes(), Uint8List(bytes.length));
            final held = (await disk.load()).transferSessions.singleWhere((s) => s.id == id);
            expect(held.completedChunks, session.completedChunks);
            expect(held.bytesTransferred, bytes.length);
            if (change == 'conflict') {
              await cache.delete();
            } else {
              await cache.writeAsBytes(bytes, flush: true);
            }
            alice.retryAttachment(id);
          } else if (change == 'pause') {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          } else {
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          }
          await _waitForIroh(() => alice.attachmentAvailableLocally(id),
              reason: 'No local verification after restoring $change');
          expect(await File((await alice.attachmentCachePathFor(id))!).readAsBytes(), bytes);
          expect(alice.attachmentBytesFor(id), bytes);
          await alice.flushPendingChanges();
          expect((await disk.load()).transferSessions.where((s) => s.id == id), isEmpty);
          expect(alice.ownSyncStatus().quota!.receivedFile, bytes.length);
          expect(blocks, paid);
        });
      }

      Future<void> exhaustedReceiver({required bool peers, bool partial = false}) async {
        final root = await Directory.systemTemp.createTemp('m33-file-quota-');
        addTearDown(() => root.delete(recursive: true));
        final disk = _HistoryDisk(root);
        var now = DateTime.fromMillisecondsSinceEpoch(
          DateTime.now().millisecondsSinceEpoch, isUtc: true,
        );
        final midnight = DateTime.utc(now.year, now.month, now.day + 1);
        var stopped = false;
        final (alice, bob, phone, network, relay, _) = await linkedPair(
          aliceVault: disk,
          aliceAttachmentRoot: () async => root,
          aliceStopped: () => stopped,
          syncClock: () => now,
        );
        await idleHistory(alice, phone);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final target = alice.identity!.irohEndpointId;
        var blocks = 0;
        network.onAttachmentRange = (path, range, dropped) async {
          if (!dropped && path.$2 == target) blocks++;
        };
        final bytes = partial
            ? (Uint8List(9 << 20)..last = 29)
            : (await fileBytes()).sublist(0, 100 * 1024);
        const name = 'exhausted-receiver.bin';
        String? staged;
        disk.after = (image) async {
          staged = image.transferSessions.where((s) => s.attachment.fileName == name)
              .firstOrNull?.id;
        };
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: bytes,
          fileName: name,
        );
        final chat = bob.identity!.deviceId;
        String? id;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          unawaited(phone.pollNow());
          id = alice.messagesFor(chat).where((m) => m.attachment?.fileName == name)
              .firstOrNull?.attachment?.id;
          return id != null && id == staged;
        }, reason: 'Missing paused linked transfer');
        disk.after = null;
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        final image = await disk.load();
        expect(image.transferSessions.any((s) => s.id == id), isTrue);
        final record = image.syncQuota as List;
        const cap = 1024 << 20;
        await disk.save(image.copyWith(syncQuota: [
          1,
          record[1],
          record[2],
          [
            if (peers)
              for (var i = 0; i < 32; i++)
                [i.toRadixString(16).padLeft(64, '0'), 1, 0, 0, 0]
            else
              ['a' * 64, 0, 0, partial ? cap - (4 << 20) : cap, 0],
          ],
        ]));
        final receiver = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: disk,
          createIdentity: false,
          transportRegistryFactory: network.registry,
          attachmentRootProvider: () async => root,
          nowProvider: () => now,
        );
        addTearDown(() async {
          receiver.dispose();
          await receiver.flushPendingChanges();
        });
        expect(receiver.ownSyncStatus().quota!.receivedFile, peers ? 0 : partial ? cap - (4 << 20) : cap);
        final waits = <(Duration, Timer, void Function())>[];
        addTearDown(() {
          for (final entry in waits) { entry.$2.cancel(); }
        });
        receiver.setOwnPullClockForTesting(() => now, (delay, callback) {
          final timer = Timer(delay, callback);
          waits.add((delay, timer, callback));
          return timer;
        });
        final firstRange = Completer<void>();
        final releaseRange = Completer<void>();
        addTearDown(() {
          if (!releaseRange.isCompleted) releaseRange.complete();
        });
        if (partial) {
          await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          network.onAttachmentRange = (path, range, dropped) async {
            if (dropped || path.$2 != receiver.identity!.irohEndpointId) return;
            blocks++;
            if (!firstRange.isCompleted) firstRange.complete();
            await releaseRange.future;
          };
        }
        await receiver.setOwnDeviceSyncSpeed(
          partial ? SyncSpeed.fast : SyncSpeed.steady,
          confirmFast: partial,
        );
        if (receiver.attachmentAwaitingAcceptance(id!)) {
          await receiver.acceptIncomingAttachment(id!);
        }
        if (partial) {
          await firstRange.future.timeout(const Duration(seconds: 10));
          // Give every request in the same window a chance to reach the
          // sender while the first authenticated reply remains held.
          await Future<void>.delayed(const Duration(milliseconds: 150));
          expect(
            receiver.blockSourcesForTesting(id!)!.inFlightOn(
              BlockSource.peer(phone.identity!.deviceId),
            ),
            1,
            reason: 'Only one range fits the remaining allowance.',
          );
          expect(blocks, 1, reason: 'Only one range should reach the sender.');
          expect(phone.ownSyncStatus().quota!.sentFile, 4 << 20);
          releaseRange.complete();
          await _waitForIroh(() =>
              receiver.ownSyncStatus().quota!.receivedFile == cap &&
              !receiver.blockSourcesForTesting(id!)!.hasRequests &&
              waits.any((entry) => entry.$1 == midnight.difference(now)),
              reason: 'The received range did not settle into the full ledger');
        }
        await _waitForIroh(() => waits.isNotEmpty, reason: 'Missing quota refill');
        final wake = partial
            ? waits.firstWhere((entry) => entry.$1 == midnight.difference(now))
            : waits.first;
        expect(wake.$1, midnight.difference(now));
        expect(receiver.blockSourcesForTesting(id!)!.hasRequests, isFalse);
        expect(blocks, partial ? 1 : 0);
        expect(phone.ownSyncStatus().quota!.sentFile, partial ? 4 << 20 : 0);
        now = midnight;
        if (partial) {
          // Fast consent expires while the simulated clock crosses midnight.
          await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          await receiver.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        }
        wake.$2.cancel();
        wake.$3();
        expect(await waitForFile(receiver, chat, name, receiver, phone, bob), id);
        expect(blocks, partial ? 3 : 1);
        final today = bytes.length - (partial ? 4 << 20 : 0);
        expect(receiver.ownSyncStatus().quota!.receivedFile, today);
        expect(phone.ownSyncStatus().quota!.sentFile, today);
      }

      test('M33 pending file ranges fit the remaining daily allowance',
          () => exhaustedReceiver(peers: false, partial: true));

      test('M33 exhausted receiver holds linked requests until UTC rollover',
          () => exhaustedReceiver(peers: false));
      test('M33 exhausted receiver holds a new peer until UTC rollover',
          () => exhaustedReceiver(peers: true));

      test('M33 late linked block cannot write after its lease was retired', () async {
        final (alice, bob, phone, network, _, _) = await linkedPair();
        await idleHistory(alice, phone);
        final holder = BlockSource.peer(phone.identity!.deviceId);
        final receiver = alice.identity!.irohEndpointId;
        IrohAttachmentRangeFrame? captured;
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        network.onAttachmentRange = (path, range, dropped) async {
          if (dropped || path.$2 != receiver || range.offset != 0) return;
          captured ??= range;
          await release.future;
        };
        final bytes = (await fileBytes()).sublist(0, 100 * 1024);
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: bytes,
          fileName: 'late-block.bin',
        );
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          unawaited(phone.pollNow());
          return captured != null;
        }, reason: 'Missing authenticated linked block');
        final frame = captured!;
        final id = frame.attachmentId;
        final sources = alice.blockSourcesForTesting(id)!;
        final lease = sources.requestTurn(0, holder)!;
        final before = alice.ownSyncStatus().quota!.receivedFile;
        var writes = 0;
        alice.ownBlockWrittenForTesting = (_, _) async {
          writes++;
        };
        expect(sources.cancelRequest(0, holder, lease), isTrue);
        await alice.receiveBlockForTesting(holder.id, id, 0, frame.bytes, frame.sha256);
        expect(writes, 0);
        expect(sources.deliveredBy(holder), 0);
        expect(alice.ownSyncStatus().quota!.receivedFile, before);
        expect(alice.attachmentAvailableLocally(id), isFalse);
        // Keep the original encrypted range. It is valid data and the
        // current request can still consume it exactly once.
        sources.begin(0, holder);
        expect(sources.requestTurn(0, holder), isNot(same(lease)));
        release.complete();
        expect(await waitForFile(
          alice, bob.identity!.deviceId, 'late-block.bin', alice, phone, bob,
        ), id);
        expect(writes, 1);
        expect(sources.deliveredBy(holder), 1);
        expect(alice.ownSyncStatus().quota!.receivedFile, before + bytes.length);
        expect(await File((await alice.attachmentCachePathFor(id))!).readAsBytes(), bytes);
      });

      for (final senderFast in [false, true]) {
        test('M33 linked file respects the slower end senderFast=$senderFast', () async {
          final start = DateTime.now().toUtc();
          var logical = Duration.zero;
          DateTime clock() => start.add(logical);
          final (alice, bob, phone, _, _, _) = await linkedPair(syncClock: clock);
          await idleHistory(alice, phone);
          await (senderFast ? phone : alice).setOwnDeviceSyncSpeed(
            SyncSpeed.fast,
            confirmFast: true,
          );
          var sentWaits = 0;
          var pullWaits = 0;
          Timer schedule(Duration wait, void Function() fire) {
            final deadline = logical + wait;
            return Timer(Duration.zero, () {
              if (deadline > logical) logical = deadline;
              fire();
            });
          }
          phone.ownServeTimerForTesting = (wait, fire) {
            sentWaits++;
            return schedule(wait, fire);
          };
          alice.setOwnPullClockForTesting(clock, (wait, fire) {
            pullWaits++;
            return schedule(wait, fire);
          });
          // Two or more equal blocks, even if requests arrive out of order.
          const size = 8 << 20;
          final name = 'slower-$senderFast.bin';
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: Uint8List(size)..[size - 1] = (senderFast ? 77 : 78),
            fileName: name,
          );
          final chat = bob.identity!.deviceId;
          String? id;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            final file = alice.messagesFor(chat)
                .where((m) => m.attachment?.fileName == name)
                .firstOrNull?.attachment;
            id = file?.id;
            return id != null &&
                (alice.attachmentAwaitingAcceptance(id!) ||
                    alice.attachmentTransferProgress(id!) != null ||
                    alice.attachmentAvailableLocally(id!));
          }, reason: 'Missing mixed-speed file offer');
          if (alice.attachmentAwaitingAcceptance(id!)) {
            await alice.acceptIncomingAttachment(id!);
          }
          expect(await waitForFile(alice, chat, name, alice, phone, bob), id);
          expect(phone.ownDeviceSyncPolicy.fastConfirmed, senderFast);
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, !senderFast);
          expect(logical, greaterThanOrEqualTo(const Duration(seconds: 16)));
          expect(pullWaits > 0, senderFast);
          expect(sentWaits > 0, !senderFast);
          expect(alice.ownSyncStatus().quota!.receivedFile, size);
          expect(phone.ownSyncStatus().quota!.sentFile, size);
        });
      }

      if (Platform.environment['CONEST_M33_LARGE'] == '1') {
        final mode = Platform.environment['CONEST_M33_STEADY'] ?? 'fast';
        final interruptions = Platform.environment['CONEST_M33_INTERRUPTS'] == '2'
            ? 2
            : 1;
        final real = mode == 'real';
        final steady = real || mode == 'virtual';
        const size = 100000000;
        const rate = 256 * 1024;
        const pacedSeconds = (size + rate - 1) ~/ rate;
        test(
          'M33 interrupted 100 MB linked file survives encrypted restart $mode x$interruptions',
          () async {
            final root = await Directory.systemTemp.createTemp('m33-file-');
            addTearDown(() => root.delete(recursive: true));
            final disk = _HistoryDisk(root);
            Future<Directory> attachments() async =>
                Directory('${root.path}/attachments');
            var stopped = false;
            final reference = DateTime.now().toUtc();
            final clock = Stopwatch()..start();
            var logical = Duration.zero;
            Duration elapsed() => real ? clock.elapsed : logical;
            DateTime syncClock() => reference.add(elapsed());
            final (alice, bob, phone, network, relay, _) = await linkedPair(
              syncClock: steady ? syncClock : null,
              aliceVault: disk,
              aliceAttachmentRoot: attachments,
              aliceStopped: () => stopped,
            );
            await idleHistory(alice, phone);
            expect(['fast', 'virtual', 'real'], contains(mode));
            var timers = 0;
            var pulls = 0;
            Timer schedule(Duration wait, void Function() fire) {
              final deadline = logical + wait;
              timers++;
              return Timer(Duration.zero, () {
                if (deadline > logical) logical = deadline;
                fire();
              });
            }
            void setClock(MessengerController receiver) {
              if (mode != 'virtual') return;
              receiver.setOwnPullClockForTesting(syncClock, (wait, fire) {
                pulls++;
                return schedule(wait, fire);
              });
            }
            setClock(alice);
            if (mode == 'virtual') phone.ownServeTimerForTesting = schedule;
            if (!steady) {
              await phone.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
              await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
            }
            expect(alice.ownDeviceSyncPolicy.fastConfirmed, !steady);
            expect(phone.ownDeviceSyncPolicy.fastConfirmed, !steady);
            expect(phone.ownDeviceSyncPolicy.steadyBytesPerSecond, rate);
            final receivingEndpoint = alice.identity!.irohEndpointId;
            final seen = <int>{};
            final resumedOffsets = <int>{};
            final received = <int>{};
            var arrivals = 0;
            final durable = <int>[];
            final charges = <int>[];
            int chargedBytes(VaultSnapshot image) =>
                ((image.syncQuota as List)[3] as List).fold<int>(
                  0,
                  (n, row) => n + (row[3] as int),
                );
            final start = elapsed();
            var largest = 0;
            network.onAttachmentRange = (path, range, dropped) async {
              if (dropped || path.$2 != receivingEndpoint) return;
              arrivals++;
              if (durable.isNotEmpty) resumedOffsets.add(range.offset);
              if (!seen.add(range.offset)) return;
              largest = max(largest, range.bytes.length);
              if (steady && (seen.length == 1 || seen.length % 4 == 0)) {
                // ignore: avoid_print
                print(
                  'M33_STEADY mode=$mode blocks=${seen.length} '
                  'offset=${range.offset} time_ms=${(elapsed() - start).inMilliseconds}',
                );
              }
            };
            final source = File('${root.path}/stream-source');
            final chunk = Uint8List(1000000);
            final sink = await source.open(mode: FileMode.write);
            try {
              for (var n = 0; n < 100; n++) {
                for (var i = 0; i < chunk.length; i++) {
                  chunk[i] = (i * 37 + (i >> 16) + n) & 255;
                }
                await sink.writeFrom(chunk);
              }
            } finally {
              await sink.close();
            }
            final digest = await hashes.sha256.bind(source.openRead()).single;
            var partial = Completer<TransferSession>();
            Future<void> observe(VaultSnapshot s) async {
              for (final item in s.transferSessions) {
                if (!partial.isCompleted &&
                    item.chatDeviceId != null &&
                    item.bytesTransferred > (durable.lastOrNull ?? 0) &&
                    item.bytesTransferred < size) {
                  partial.complete(item);
                }
              }
            }

            disk.after = observe;
            final watch = Stopwatch()..start();
            await phone.sendAttachmentSource(
              contact: phone.contacts.single,
              source: StagedAttachment(
                id: 'stream-trial',
                fileName: 'm33-large.bin',
                mimeType: 'application/octet-stream',
                sizeBytes: size,
                filePath: source.path,
              ),
            );
            String? offered;
            await _waitForIroh(
              () {
                unawaited(alice.pollNow());
                unawaited(phone.pollNow());
                offered = alice
                    .messagesFor(bob.identity!.deviceId)
                    .where((m) => m.attachment?.fileName == 'm33-large.bin')
                    .firstOrNull
                    ?.attachment
                    ?.id;
                return offered != null &&
                    (alice.attachmentAwaitingAcceptance(offered!) ||
                        alice.attachmentTransferProgress(offered!) != null);
              },
              reason: 'No linked 100 MB file offer',
              timeout: const Duration(seconds: 25),
            );
            if (alice.attachmentAwaitingAcceptance(offered!)) {
              await alice.acceptIncomingAttachment(offered!);
            }
            final id = offered!;
            var again = alice;
            var resumed = disk;
            var overpayment = 0;
            var live = true;
            addTearDown(() async {
              if (live && stopped) {
                again.dispose();
                await again.flushPendingChanges();
                await resumed.closeGroupHistory();
              }
            });
            for (var round = 0; round < interruptions; round++) {
              final previous = durable.lastOrNull ?? 0;
              await _waitForIroh(
                () {
                  unawaited(again.pollNow());
                  unawaited(phone.pollNow());
                  unawaited(bob.pollNow());
                  return partial.isCompleted;
                },
                reason: 'No linked checkpoint for round $round',
                timeout: Duration(seconds: real && round > 0 ? 120 : 60),
              );
              expect((await partial.future).id, id);
              await again.setOwnDeviceSyncSpeed(SyncSpeed.paused);
              expect(again.attachmentAvailableLocally(id), isFalse);
              await again.flushPendingChanges();
              again.dispose();
              stopped = true;
              live = false;
              await again.flushPendingChanges();
              await resumed.closeGroupHistory();
              resumed = _HistoryDisk(root);
              final image = await resumed.load();
              if (resumed.enableSyncAccountingTrial) {
                final records = await Directory('${root.path}/vault.sync-usage')
                    .list().where((entry) => entry is File &&
                        RegExp(r'[a-f0-9]{64}$').hasMatch(entry.path)).length;
                expect(records, greaterThan(0),
                    reason: 'Restart must exercise retained accounting checkpoints.');
              }
              final persisted = image.transferSessions.singleWhere((s) => s.id == id);
              final count = persisted.bytesTransferred;
              expect(count, inExclusiveRange(previous, size));
              final completed = persisted.completedChunks.toSet();
              final width = persisted.attachment.chunkSize;
              expect(completed, containsAll(received));
              expect(
                completed.fold<int>(0, (n, i) => n + min(width, size - i * width)),
                count,
              );
              received.addAll(completed);
              expect(received, isNotEmpty);
              durable.add(count);
              final charge = chargedBytes(image);
              final extra = charge - count - overpayment;
              // Interrupted writes can reserve up to the outstanding window.
              expect(extra, inInclusiveRange(0, 4 * width));
              overpayment += extra;
              charges.add(charge);
              resumedOffsets.clear();
              partial = Completer<TransferSession>();
              resumed.after = observe;
              again = await _createController(
                relayClient: relay,
                displayName: 'Alice',
                vaultStore: resumed,
                nowProvider: steady ? syncClock : null,
                createIdentity: false,
                transportRegistryFactory: network.registry,
                attachmentRootProvider: attachments,
              );
              live = true;
              setClock(again);
              expect(again.attachmentAvailableLocally(id), isFalse);
              expect(again.attachmentAwaitingAcceptance(id), isFalse);
              expect(
                again.attachmentTransferProgress(id),
                closeTo(count / size, 0.00000001),
              );
              await again.setOwnDeviceSyncSpeed(
                steady ? SyncSpeed.steady : SyncSpeed.fast,
                confirmFast: !steady,
              );
              expect(again.ownDeviceSyncPolicy.fastConfirmed, !steady);
            }
            await _waitForIroh(
              () {
                unawaited(again.pollNow());
                unawaited(phone.pollNow());
                return again.attachmentAvailableLocally(id);
              },
              reason: '100 MB linked file did not finish',
              // At 256 KiB/s the complete payload costs 381.47 seconds,
              // plus bounded setup, checkpoint and retry time.
              timeout: real
                  ? const Duration(seconds: pacedSeconds + 90)
                  : const Duration(minutes: 3),
            );
            watch.stop();
            expect(again.attachmentTransferProgress(id), isNull);
            final file = File((await again.attachmentCachePathFor(id))!);
            expect(await file.length(), size);
            expect(await hashes.sha256.bind(file.openRead()).single, digest);
            await again.flushPendingChanges();
            expect(
              (await resumed.load()).transferSessions.where((s) => s.id == id),
              isEmpty,
            );
            expect(resumedOffsets, isNotEmpty);
            if (received.contains(0)) expect(resumedOffsets, isNot(contains(0)));
            final charged = chargedBytes(await resumed.load());
            expect(charged, size + overpayment);
            if (steady) {
              expect(phone.ownDeviceSyncPolicy.fastConfirmed, isFalse);
              if (!real) {
                expect(timers, greaterThan(0));
                expect(pulls, greaterThan(0));
              }
              expect(largest, inInclusiveRange(1, 8 * 1024 * 1024 + 64));
              // The first block may leave immediately. The remainder
              // cannot arrive sooner than all but the last block's cost.
              final minimum =
                  (size - largest) * Duration.microsecondsPerSecond ~/ rate;
              expect(
                (elapsed() - start).inMicroseconds,
                greaterThanOrEqualTo(minimum),
              );
            }
            // ignore: avoid_print
            print(
              'M33_FILE bytes=$size durable=$durable paid=$charges arrivals=$arrivals '
              'resumed_ranges=${resumedOffsets.length} elapsed_ms=${watch.elapsedMilliseconds} '
              'mode=$mode charged=$charged accounting=${resumed.enableSyncAccountingTrial} '
              'policy_ms=${(elapsed() - start).inMilliseconds}',
            );
          },
          timeout: Timeout(Duration(seconds: real ? pacedSeconds + 180 : 360)),
        );
      }

      _attachmentHedgeControllerTests(linkedPair);

      for (final change in ['revoke', 'meter', 'pause', 'files', 'messages']) {
        test('M33 own file rechecks $change after the partial write', () async {
          final disk = _MemoryVaultStore();
          final (alice, bob, phone, _, _, advance) = await linkedPair(
            aliceVault: disk,
          );
          final peer = phone.identity!.deviceId;
          final bytes = Uint8List(512 * 1024)..[0] = 42;
          final done = Completer<String>();
          alice.ownBlockWrittenForTesting = (id, index) async {
            alice.ownBlockWrittenForTesting = null;
            try {
              expect(index, 0);
              switch (change) {
                case 'revoke':
                  await alice.revokeAccountDevice(peer);
                case 'meter':
                  alice.onConnectivityChanged(interfaceLabel: 'mobile');
                case 'pause':
                  await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
                case 'files':
                case 'messages':
                  await outboundPrefs(
                    alice,
                    OwnDeviceSyncPrefs.legacy.withCategory(
                      change == 'files' ? SyncCategory.files : SyncCategory.messages,
                      SyncAmount.off,
                    ),
                  );
              }
              // Observe after the block handler has settled its reservation.
              Timer.run(() => done.complete(id));
            } catch (e, st) {
              done.completeError(e, st);
            }
          };
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: bytes,
            fileName: 'hold-$change.bin',
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            return done.isCompleted;
          }, reason: 'No authenticated write before $change');
          final id = await done.future;
          await alice.flushPendingChanges();
          expect(alice.attachmentAvailableLocally(id), isFalse);
          expect(alice.attachmentTransferProgress(id) ?? 0, 0);
          final snapshot = await disk.load();
          for (final s in snapshot.transferSessions.where((s) => s.id == id)) {
            expect(s.completedChunks, isEmpty);
            expect(s.bytesTransferred, 0);
          }
          final rows = (snapshot.syncQuota as List)[3] as List;
          expect(rows, everyElement(predicate<List>((r) => r[3] == 0)));
          if (change == 'revoke') {
            expect(alice.accountDevices?.deviceFor(peer), isNull);
            return;
          }
          if (change == 'files' || change == 'messages') {
            expect(alice.attachmentAwaitingAcceptance(id), isTrue);
            expect(snapshot.identity!.connectivity.ownDeviceSync.legacyDefaults, isFalse);
            await outboundPrefs(alice, OwnDeviceSyncPrefs.legacy);
          }
          if (change == 'meter') {
            expect(alice.ownSyncStatus().files.limit, SyncLimit.filesMetered);
            alice.onConnectivityChanged(interfaceLabel: 'wifi');
          }
          advance(const Duration(seconds: 45));
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await _waitForIroh(
            () {
              unawaited(alice.pollNow());
              unawaited(phone.pollNow());
              return alice.attachmentAvailableLocally(id);
            },
            reason: 'No verified completion after $change',
            timeout: const Duration(seconds: 25),
          );
          expect(
            await File((await alice.attachmentCachePathFor(id))!).readAsBytes(),
            bytes,
          );
          await alice.flushPendingChanges();
          final resumed = ((await disk.load()).syncQuota as List)[3] as List;
          expect(resumed.fold<int>(0, (n, r) => n + (r[3] as int)), bytes.length);
        });
      }

      test('paused linked-device file waits and resumes without acceptance', () async {
        final folder = await Directory.systemTemp.createTemp('own-file-hold-');
        VaultStore disk() => VaultStore(
          vaultFileProvider: () async => File('${folder.path}/vault'),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File('${folder.path}/key'),
          ),
        );
        final vault = disk();
        final reopened = disk();
        addTearDown(() async {
          await vault.closeGroupHistory();
          await reopened.closeGroupHistory();
          await folder.delete(recursive: true);
        });
        var stopped = false;
        final (alice, bob, phone, network, relay, _) = await linkedPair(
          aliceVault: vault,
          aliceAttachmentRoot: () async => Directory('${folder.path}/attachments'),
          aliceStopped: () => stopped,
        );
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final haveBefore = alice.queuedSyncForTesting('have_q', phone.identity!.deviceId);
        final bytes = Uint8List(512 * 1024);
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: bytes,
          fileName: 'paused-own.bin',
        );
        String? id;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          unawaited(bob.pollNow());
          id = alice.messagesFor(bob.identity!.deviceId)
              .where((m) => m.attachment?.fileName == 'paused-own.bin')
              .firstOrNull?.attachment?.id;
          return id != null && alice.attachmentTransferProgress(id!) != null;
        }, reason: 'the linked file offer did not arrive');
        expect(alice.attachmentAwaitingAcceptance(id!), isFalse);
        expect(alice.attachmentAvailableLocally(id!), isFalse);
        expect(alice.recentDebugLog.any((line) =>
            line.contains('chunk_req tx') && line.contains(id!)), isFalse);
        await alice.pollNow();
        expect(alice.queuedSyncForTesting('have_q', phone.identity!.deviceId), haveBefore);
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        await vault.closeGroupHistory();
        final again = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: reopened,
          createIdentity: false,
          transportRegistryFactory: network.registry,
          attachmentRootProvider: () async => Directory('${folder.path}/attachments'),
        );
        addTearDown(() async {
          await again.pollNow();
          again.dispose();
          await again.flushPendingChanges();
        });
        expect(again.attachmentAwaitingAcceptance(id!), isFalse);
        expect(again.attachmentAvailableLocally(id!), isFalse);
        expect(again.recentDebugLog.any((line) =>
            line.contains('chunk_req tx') && line.contains(id!)), isFalse);
        await again.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await _waitForIroh(() {
          unawaited(again.pollNow());
          unawaited(phone.pollNow());
          return again.attachmentAvailableLocally(id!);
        }, reason: 'the linked file did not resume', timeout: const Duration(seconds: 30));
        expect(again.attachmentTransferProgress(id!), isNull);
        expect(again.attachmentBytesFor(id!), bytes);
        expect(await File((await again.attachmentCachePathFor(id!))!).readAsBytes(), bytes);
      });

      test('a file sent from the phone shows on the laptop, fetched from '
          'the phone, and only own devices are served', () async {
        final (alice, bob, phone, _, _, _) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final bytes = await fileBytes();
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: bytes,
          fileName: 'from_phone.bin',
          albumId: 'album-1',
        );
        final id = await waitForFile(
          alice,
          bobId,
          'from_phone.bin',
          alice,
          phone,
          bob,
        );
        final copy = alice
            .messagesFor(bobId)
            .firstWhere((m) => m.attachment?.id == id);
        expect(copy.outbound, isTrue);
        expect(copy.albumId, 'album-1');
        expect(copy.senderDeviceId, phone.identity!.deviceId);
        expect(
          await File((await alice.attachmentCachePathFor(id))!).readAsBytes(),
          bytes,
        );
        // A contact is not served the phone's file by this path.
        expect(await phone.ownDeviceServesForTesting(bobId, id), isFalse);
        expect(
          await phone.ownDeviceServesForTesting(alice.identity!.deviceId, id),
          isTrue,
        );
        // Bob has it too, from the phone (not twice).
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          return bob.messageForAttachment(id) != null;
        }, reason: 'Bob did not get the file');
      });

      test(
        'an own-device file lookup rechecks permission after waiting',
        () async {
          final (alice, bob, phone, _, _, advance) = await linkedPair();
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: await fileBytes(),
            fileName: 'permission.bin',
          );
          final id = await waitForFile(
            alice,
            bob.identity!.deviceId,
            'permission.bin',
            alice,
            phone,
            bob,
          );
          final requester = alice.identity!.deviceId;
          expect(await phone.ownDeviceServesForTesting(requester, id), isTrue);
          advance(const Duration(seconds: 6));
          final checking = phone.ownDeviceServesForTesting(requester, id);
          // Change policy after lookup began, before the file check resolves.
          phone.onConnectivityChanged(interfaceLabel: 'mobile');
          expect(await checking, isFalse);
          expect(await phone.ownDeviceServesForTesting(requester, id), isFalse);
          phone.onConnectivityChanged(interfaceLabel: 'wifi');
          expect(await phone.ownDeviceServesForTesting(requester, id), isTrue);
          await phone.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          expect(await phone.ownDeviceServesForTesting(requester, id), isFalse);
          await phone.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          advance(const Duration(seconds: 6));
          final expiring = phone.ownDeviceServesForTesting(requester, id);
          advance(const Duration(days: 8));
          expect(await expiring, isFalse);
        },
      );

      test(
        'strict carrier steady pacing survives a refused and lost Iroh block',
        () async {
          final (alice, bob, phone, network, _, advance) = await linkedPair();
          Future<String> prepare(String name, Uint8List bytes) async {
            await phone.sendAttachment(
              contact: phone.contacts.single,
              bytes: bytes,
              fileName: name,
            );
            return waitForFile(
              alice,
              bob.identity!.deviceId,
              name,
              alice,
              phone,
              bob,
            );
          }

          final bytes = await fileBytes();
          final first = await prepare('first.bin', bytes);
          advance(const Duration(seconds: 10));
          final second = await prepare('second.bin', bytes.sublist(1));
          advance(const Duration(seconds: 10));
          final device = phone.identity!.deviceId;
          final path = (
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          );
          final attempts = <(String, bool)>[];
          // Refuse the first stream, then accept the quick retry and drop it.
          network.onAttachmentRange = (route, range, dropped) async {
            if (route != path) return;
            attempts.add((range.attachmentId, dropped));
            if (attempts.length == 1) {
              network.droppedPairs.add(path);
              throw StateError('First stream refused');
            }
          };
          Future<void> ask(String id) => alice.serveOwnBlockForTesting(device, {
            'attachmentId': id,
            'index': 0,
            'senderIrohBinaryVersion': 1,
          });
          await ask(first);
          expect(attempts, [(first, false), (first, true)]);
          expect(network.droppedPairs.remove(path), isTrue);
          final busy = alice.ownServeBusyUntilForTesting(device)!;
          final rate = alice.ownDeviceSyncPolicy.steadyBytesPerSecond;
          Duration cost(int size) =>
              Duration(microseconds: (size * 1e6 / rate).ceil());
          final delay = cost(bytes.length);
          // Observe the actual scheduled delay, independent of host timing.
          final timers = <Duration>[];
          await runZoned(
            () => ask(second),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
                timers.add(duration);
                return parent.createTimer(zone, duration, callback);
              },
            ),
          );
          expect(timers, contains(delay));
          expect(attempts, [(first, false), (first, true)]);
          expect(alice.ownServeTimerCountForTesting, 1);
          final reserved = busy.add(cost(bytes.length - 1));
          expect(alice.ownServeBusyUntilForTesting(device), reserved);
          advance(delay);
          await _waitForIroh(
            () => attempts.length == 3,
            reason: 'deferred block missed',
          );
          expect(attempts, [(first, false), (first, true), (second, false)]);
          expect(alice.ownServeBusyUntilForTesting(device), reserved);
          expect(alice.ownServeTimerCountForTesting, 0);
        },
      );

      for (final clientOnly in [false, true]) {
        final reason = clientOnly ? 'entering client-only mode' : 'deleting a served message';
        test('$reason retires queued blocks and cached handles', () async {
          final (alice, bob, phone, network, _, advance) = await linkedPair();
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: await fileBytes(),
            fileName: 'retired.bin',
          );
          final id = await waitForFile(
            alice, bob.identity!.deviceId, 'retired.bin', alice, phone, bob,
          );
          final requester = alice.identity!.deviceId;
          final row = phone.messageForAttachment(id)!;
          final peer = phone.contacts.single;
          advance(const Duration(seconds: 10));
          final fired = <void Function()>[];
          phone.ownServeTimerForTesting = (wait, fire) {
            fired.add(fire);
            return Timer(const Duration(days: 1), fire);
          };
          var attempts = 0;
          network.onAttachmentRange = (path, range, _) async {
            if (path.$1 == phone.identity!.irohEndpointId &&
                path.$2 == alice.identity!.irohEndpointId &&
                range.attachmentId == id) {
              attempts++;
            }
          };
          Future<void> ask() => phone.serveOwnBlockForTesting(requester, {
            'attachmentId': id,
            'index': 0,
            'senderIrohBinaryVersion': 1,
          });
          await ask();
          expect(attempts, 1);
          final first = phone.ownServeBusyUntilForTesting(requester)!;
          await ask();
          expect(fired, hasLength(1));
          expect(phone.ownServeTimerCountForTesting, 1);
          expect(phone.ownServingHeldForTesting(requester, id), isTrue);
          if (clientOnly) {
            await phone.setAppMode(AppMode.matrixOnly);
          } else {
            await phone.deleteMessage(contact: peer, messageId: row.id);
          }
          expect(phone.ownServeTimerCountForTesting, 0);
          expect(phone.ownServingHeldForTesting(requester, id), isFalse);
          expect(phone.ownServeBusyUntilForTesting(requester), first);
          fired.single();
          await ask();
          expect(await phone.ownDeviceServesForTesting(requester, id), isFalse);
          expect(attempts, 1);
          if (clientOnly) {
            await phone.setAppMode(AppMode.conest);
            fired.single();
            expect(phone.ownServeTimerCountForTesting, 0);
            expect(phone.ownServeBusyUntilForTesting(requester), first);
            expect(await phone.ownDeviceServesForTesting(requester, id), isTrue);
            expect(attempts, 1);
          }
        });
      }

      test(
        'one deferred block spends one turn and revocation cancels it',
        () async {
          final (alice, bob, phone, _, _, advance) = await linkedPair();
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: await fileBytes(),
            fileName: 'paced.bin',
          );
          final id = await waitForFile(
            alice,
            bob.identity!.deviceId,
            'paced.bin',
            alice,
            phone,
            bob,
          );
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          Future<void> ask() => alice.serveOwnBlockForTesting(device, {
            'attachmentId': id,
            'index': 0,
            'senderIrohBinaryVersion': 1,
          });
          expect(await alice.ownDeviceServesForTesting(device, id), isTrue);
          await ask();
          expect(alice.ownServeTimerCountForTesting, 0);
          await ask();
          expect(alice.ownServeTimerCountForTesting, 1);
          final busy = alice.ownServeBusyUntilForTesting(device);
          expect(busy, isNotNull);
          await ask();
          expect(alice.ownServeTimerCountForTesting, 1);
          expect(alice.ownServeBusyUntilForTesting(device), busy);
          await alice.revokeAccountDevice(device);
          expect(alice.ownServeTimerCountForTesting, 0);
          expect(alice.ownServeBusyUntilForTesting(device), isNull);
          expect(alice.ownServingHeldForTesting(device, id), isFalse);
        },
      );

      test('an own-device Iroh retry stops when sync is paused', () async {
        final (alice, bob, phone, network, _, advance) = await linkedPair();
        final laptop = alice.identity!.irohEndpointId!;
        final mobile = phone.identity!.irohEndpointId!;
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: await fileBytes(),
          fileName: 'retry.bin',
        );
        final id = await waitForFile(
          alice,
          bob.identity!.deviceId,
          'retry.bin',
          alice,
          phone,
          bob,
        );
        advance(const Duration(seconds: 10));
        final block = <String, Object?>{
          'attachmentId': id,
          'index': 0,
          'senderIrohBinaryVersion': 1,
        };
        final attempts = <(String, int)>[];
        final reverse = <(String, int)>[];
        network.onAttachmentRange = (path, range, _) async {
          final sent = (range.attachmentId, range.offset);
          if (path == (mobile, laptop)) reverse.add(sent);
          if (path != (laptop, mobile)) return;
          attempts.add(sent);
          if (attempts.length == 1) {
            await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
            // The phone can still serve the same block while Alice is paused.
            // A network-wide count would mistake this for Alice retrying.
            await phone.serveOwnBlockForTesting(
              alice.identity!.deviceId,
              block,
            );
            throw StateError('First stream dropped while pausing');
          }
        };
        await alice.serveOwnBlockForTesting(phone.identity!.deviceId, block);
        expect(reverse, [(id, 0)]);
        expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.paused);
        expect(attempts, [(id, 0)]);
      });

      test(
        'an own-device binary LAN retry stops when sync is paused',
        () async {
          final aliceLan = _InProcessLanDirectChannel(host: '192.168.1.30');
          final phoneLan = _InProcessLanDirectChannel(host: '192.168.1.40');
          addTearDown(aliceLan.stop);
          addTearDown(phoneLan.stop);
          final (alice, bob, phone, _, _, advance) = await linkedPair(
            aliceLan: aliceLan,
            phoneLan: phoneLan,
          );
          await phone.sendAttachment(
            contact: phone.contacts.single,
            bytes: await fileBytes(),
            fileName: 'lan-retry.bin',
          );
          final id = await waitForFile(
            alice,
            bob.identity!.deviceId,
            'lan-retry.bin',
            alice,
            phone,
            bob,
          );
          final device = phone.identity!.deviceId;
          advance(const Duration(seconds: 10));
          final request = <String, Object?>{
            'attachmentId': id,
            'index': 0,
            'senderLanDirectPort': phoneLan.localPort,
            'senderLanAddresses': [phoneLan.host],
            'senderLanBinaryVersion': 1,
          };
          final accepted = phoneLan.acceptedBlocks;
          await alice.serveOwnBlockForTesting(device, request);
          expect(phoneLan.acceptedBlocks, accepted + 1);

          advance(const Duration(seconds: 10));
          var attempts = 0;
          aliceLan.blockPutOverride = () async {
            attempts++;
            if (attempts == 1) {
              // Return the failure before pausing, while the retry is delayed.
              unawaited(
                Future<void>(
                  () => alice.setOwnDeviceSyncSpeed(SyncSpeed.paused),
                ),
              );
            }
            return false;
          };
          await alice.serveOwnBlockForTesting(device, request);
          expect(attempts, 1);
          expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.paused);
          expect(phoneLan.acceptedBlocks, accepted + 1);
        },
      );

      test('serving a file to an own device follows the file and the '
          'message: both must still be there', () async {
        final (alice, bob, phone, _, _, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        await phone.sendAttachment(
          contact: phone.contacts.single,
          bytes: await fileBytes(),
          fileName: 'gone.bin',
        );
        final id = await waitForFile(
          alice,
          bobId,
          'gone.bin',
          alice,
          phone,
          bob,
        );
        expect(await phone.ownDeviceServesForTesting(aliceId, id), isTrue);
        // Asked again: served from the same state.
        expect(await phone.ownDeviceServesForTesting(aliceId, id), isTrue);
        // The file leaves the disk: no longer served from a stale path.
        // Blocks in flight see the entry stay while it is being checked.
        advance(const Duration(seconds: 6));
        final checking = phone.ownDeviceServesForTesting(aliceId, id);
        expect(phone.ownServingHeldForTesting(aliceId, id), isTrue);
        expect(await checking, isTrue);
        final path = (await phone.attachmentCachePathFor(id))!;
        await File(path).delete();
        advance(const Duration(seconds: 6));
        expect(await phone.ownDeviceServesForTesting(aliceId, id), isFalse);
      });

      test(
        'M33 contact opt-out withdraws queued reach reports without stopping Saved',
        () async {
          final (alice, _, phone, network, relay, _) = await linkedPair();
          final peer = phone.identity!.deviceId;
          await idleHistory(alice, phone);
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          alice.sendSyncStatusForTesting(peer);
          await _waitForIroh(
            () => alice.queuedSyncEventsForTesting('reach', peer).isNotEmpty,
          );
          Future<void> share(SyncAmount amount) async {
            final prefs = alice.identity!.connectivity;
            await alice.updateGlobalConnectivity(
              prefs.copyWith(
                ownDeviceSync: prefs.ownDeviceSync.withCategory(
                  SyncCategory.contacts,
                  amount,
                ),
              ),
            );
          }

          await share(SyncAmount.off);
          expect(alice.queuedSyncEventsForTesting('reach', peer), isEmpty);
          alice.sendSyncStatusForTesting(peer);
          alice.askHistoryForTesting(peer);
          await _waitForIroh(
            () => alice
                .queuedSyncEventsForTesting('history_req', peer)
                .any((request) => jsonEncode(request).contains('"saved"')),
          );
          expect(alice.queuedSyncEventsForTesting('reach', peer), isEmpty);
          await share(SyncAmount.all);
          alice.sendSyncStatusForTesting(peer);
          await _waitForIroh(
            () => alice.queuedSyncEventsForTesting('reach', peer).isNotEmpty,
          );
        },
      );

      test('a reach report is bounded, and digests leave out what history '
          'does not carry and are not recomputed at once', () async {
        final (alice, bob, phone, _, _, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        await phone.sendAccountSyncForTesting(aliceId, {
          'type': 'reach',
          'heard': {bobId: 1 << 62, 'other': 30},
        });
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.ownReachForTesting(phoneId) != null;
        }, reason: 'the report did not come');
        expect(alice.ownReachForTesting(phoneId), {'other': 30});
        // A group file is not in the digest; a text is, and not at once.
        final group = await alice.createGroup(
          title: 'G',
          members: [alice.contacts.single],
        );
        final root = await Directory.systemTemp.createTemp('conest-dg-');
        addTearDown(() => root.delete(recursive: true));
        final file = await File('${root.path}/f.bin').writeAsBytes([1, 2, 3]);
        await alice.publishGroupFile(
          groupId: group.groupId,
          path: file.path,
          fileName: 'f.bin',
          mimeType: 'application/octet-stream',
        );
        final first = alice.chatDigestsForTesting();
        expect(first.containsKey('group:${group.groupId}'), isFalse);
        await alice.sendGroupMessage(groupId: group.groupId, body: 'hello');
        // (A message arrived: the cached digests are dropped.)
        expect(
          alice.chatDigestsForTesting().containsKey('group:${group.groupId}'),
          isTrue,
          reason: 'a new message makes the digests current again',
        );
      });

      test('paused linked device holds received contact files until resume', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        await phone.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == phoneId;
        network.blockedPairs
          ..add((bob.identity!.irohEndpointId!, phone.identity!.irohEndpointId!))
          ..add((phone.identity!.irohEndpointId!, bob.identity!.irohEndpointId!));
        final bytes = await fileBytes();
        await bob.sendAttachment(
          contact: bob.contacts.single, bytes: bytes, fileName: 'held-rx.bin',
        );
        await waitForFile(alice, bobId, 'held-rx.bin', alice, phone, bob);
        final clock = Timer.periodic(
          const Duration(milliseconds: 100), (_) => advance(const Duration(seconds: 1)),
        );
        String? id;
        try {
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            id = phone.messagesFor(bobId)
                .where((m) => m.attachment?.fileName == 'held-rx.bin')
                .firstOrNull?.attachment?.id;
            return id != null && phone.attachmentTransferProgress(id!) != null;
          }, reason: 'the linked received file did not arrive');
        } finally {
          clock.cancel();
        }
        expect(phone.attachmentAwaitingAcceptance(id!), isFalse);
        expect(phone.attachmentAvailableLocally(id!), isFalse);
        expect(phone.recentDebugLog.any((line) =>
            line.contains('chunk_req tx') && line.contains(id!)), isFalse);
        await phone.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.attachmentAvailableLocally(id!);
        }, reason: 'the received file did not resume', timeout: const Duration(seconds: 30));
        expect(await File((await phone.attachmentCachePathFor(id!))!).readAsBytes(), bytes);
      });

      test('a file that reached only the laptop shows on the phone, '
          'fetched from the laptop', () async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final bobId = bob.identity!.deviceId;
        final phoneId = phone.identity!.deviceId;
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == phoneId;
        network.blockedPairs
          ..add((
            bob.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ))
          ..add((
            phone.identity!.irohEndpointId!,
            bob.identity!.irohEndpointId!,
          ));
        final bytes = await fileBytes();
        await bob.sendAttachment(
          contact: bob.contacts.single,
          bytes: bytes,
          fileName: 'to_laptop.bin',
        );
        await _waitForIroh(
          () {
            unawaited(alice.pollNow());
            return alice
                .messagesFor(bobId)
                .any(
                  (m) =>
                      m.attachment?.fileName == 'to_laptop.bin' &&
                      alice.attachmentAvailableLocally(m.attachment!.id),
                );
          },
          reason: 'the laptop did not get the file',
          timeout: const Duration(seconds: 30),
        );
        // The laptop passes the message on to the phone after a wait on the
        // devices' clock, counted from when the file was here (which can be
        // a moment after it shows as here): the clock keeps going while the
        // phone waits for it, not once before the pass-on is queued.
        final clock = Timer.periodic(
          const Duration(milliseconds: 100),
          (_) => advance(const Duration(seconds: 1)),
        );
        final String id;
        try {
          id = await waitForFile(
            phone,
            bobId,
            'to_laptop.bin',
            alice,
            phone,
            bob,
          );
        } finally {
          clock.cancel();
        }
        final copy = phone
            .messagesFor(bobId)
            .firstWhere((m) => m.attachment?.id == id);
        expect(copy.outbound, isFalse);
        expect(copy.senderDeviceId, bobId);
        expect(
          await File((await phone.attachmentCachePathFor(id))!).readAsBytes(),
          bytes,
        );
      });

      group('one file from several sources', () {
        /// The laptop and two more devices of the account (the phone and
        /// the tablet), and Bob, who sends a 9 MiB file (three blocks) to
        /// the account. The laptop has the file; the phone and the tablet
        /// wait for the user, each with the laptop as the device to fetch
        /// it from.
        Future<
          ({
            MessengerController laptop,
            MessengerController bob,
            MessengerController phone,
            MessengerController tablet,
            _InProcessIrohNetwork network,
            _FakeRelayClient relay,
            String id,
            Uint8List bytes,
          })
        >
        accountWithTwoWaiting({bool fullTabletLedger = false}) async {
          final vault = fullTabletLedger ? _MemoryVaultStore() : null;
          final network = _InProcessIrohNetwork();
          final relay = _FakeRelayClient();
          var now = DateTime.now().toUtc();
          Future<MessengerController> make(String name) async {
            final controller = await _createController(
              relayClient: relay,
              displayName: name,
              vaultStore: name == 'Tablet' ? vault : null,
              transportRegistryFactory: network.registry,
              nowProvider: () => now,
            );
            addTearDown(controller.dispose);
            return controller;
          }

          final laptop = await make('Alice');
          final bob = await make('Bob');
          final phone = await make('Phone');
          final tablet = await make('Tablet');
          final all = [laptop, bob, phone, tablet];
          // The receiver and both serving devices must observe the same
          // elapsed time when a block's pacing delay has expired.
          Timer advanceBlock(Duration wait, void Function() fire) {
            final deadline = now.add(wait);
            // Accelerate pacing only. A held path cannot open tomorrow's
            // allowance to rescue a broken choice of today's source.
            // Quota wakeups are computed in milliseconds. The pacing clock
            // can still carry a sub-millisecond remainder after a block.
            if (fullTabletLedger &&
                deadline.millisecondsSinceEpoch ==
                    DateTime.utc(now.year, now.month, now.day + 1).millisecondsSinceEpoch) {
              final wake = Timer(wait, fire);
              addTearDown(wake.cancel);
              return wake;
            }
            return Timer(Duration.zero, () {
              if (deadline.isAfter(now)) now = deadline;
              fire();
            });
          }
          for (final side in [laptop, phone, tablet]) {
            side.setOwnPullClockForTesting(() => now, advanceBlock);
            side.ownServeTimerForTesting = advanceBlock;
          }
          Future<void> pollAll() async {
            for (final c in all) {
              unawaited(c.pollNow());
            }
          }

          await _pairControllers(laptop, bob);
          for (final newDevice in [phone, tablet]) {
            final qr = await newDevice.startLinkAsNewDevice();
            await laptop.startLinkFromQrCode(qr);
            await _waitForIroh(
              () => newDevice.linkCode != null && laptop.linkCode != null,
            );
            await newDevice.confirmLinkCode();
            await laptop.confirmLinkCode();
            final deviceId = newDevice.identity!.deviceId;
            await _waitForIroh(() {
              unawaited(pollAll());
              return newDevice.linkState == LinkState.linked &&
                  laptop.ownDevices.any((d) => d.deviceId == deviceId);
            }, reason: 'a device was not linked');
          }
          await _waitForIroh(
            () {
              unawaited(pollAll());
              return phone.ownDevices.length == 2 &&
                  tablet.ownDevices.length == 2;
            },
            reason: 'the devices did not learn of each other',
            timeout: const Duration(seconds: 30),
          );
          for (final waiting in [phone, tablet]) {
            await waiting.updateGlobalConnectivity(
              waiting.identity!.connectivity.copyWith(
                autoDownloadPreset: AutoDownloadPreset.custom,
              ),
            );
          }
          final bobId = bob.identity!.deviceId;
          final bytes = Uint8List(9 * 1024 * 1024);
          for (var i = 0; i < bytes.length; i += 3) {
            bytes[i] = (i * 131 + (i >> 9)) & 0xff;
          }
          await bob.sendAttachment(
            contact: bob.contacts.single,
            bytes: bytes,
            fileName: 'big.bin',
          );
          String? id;
          await _waitForIroh(
            () {
              unawaited(pollAll());
              final m = laptop
                  .messagesFor(bobId)
                  .where((m) => m.attachment?.fileName == 'big.bin')
                  .firstOrNull;
              id = m?.attachment?.id;
              if (id != null && laptop.attachmentAwaitingAcceptance(id!)) {
                unawaited(laptop.acceptIncomingAttachment(id!));
              }
              return id != null && laptop.attachmentAvailableLocally(id!);
            },
            reason: 'the laptop did not get the file',
            timeout: const Duration(seconds: 40),
          );
          await _waitForIroh(
            () {
              unawaited(pollAll());
              now = now.add(const Duration(seconds: 5));
              return phone.blockSourcesForTesting(id!) != null &&
                  tablet.blockSourcesForTesting(id!) != null;
            },
            reason:
                'the phone and the tablet did not hear of the file: '
                'phone=${phone.blockSourcesForTesting(id!)} '
                'tablet=${tablet.blockSourcesForTesting(id!)} '
                'phoneLog=${phone.recentDebugLog.reversed.take(5).join(' | ')}',
            timeout: const Duration(seconds: 40),
          );
          if (vault != null) {
            await tablet.flushPendingChanges();
            final image = await vault.load();
            final me = image.identity!;
            final phoneCert = tablet.accountDevices!.deviceFor(phone.identity!.deviceId)!;
            String stamp(List<Object?> fields) =>
                hashes.sha256.convert(utf8.encode(jsonEncode(fields))).toString();
            await vault.save(image.copyWith(syncQuota: [
              1,
              stamp([me.accountId, me.accountKeyPublicBase64, me.deviceId,
                  me.publicKeyBase64, me.signingPublicKeyBase64]),
              now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay,
              [
                for (var i = 0; i < 31; i++)
                  [i.toRadixString(16).padLeft(64, '0'), 1, 0, 0, 0],
                [stamp([phoneCert.deviceId, phoneCert.linkedAt.microsecondsSinceEpoch,
                    phoneCert.encryptionKeyBase64, phoneCert.signingKeyBase64]), 1, 0, 0, 0],
              ],
            ]));
            await tablet.initialize();
            tablet.setOwnPullClockForTesting(() => now, advanceBlock);
            expect(tablet.ownSyncStatus().quota!.receivedHistory, 32);
          }
          return (
            laptop: laptop,
            bob: bob,
            phone: phone,
            tablet: tablet,
            network: network,
            relay: relay,
            id: id!,
            bytes: bytes,
          );
        }

        void cutOff(
          _InProcessIrohNetwork network,
          _FakeRelayClient relay,
          MessengerController a,
          MessengerController b,
        ) {
          final one = a.identity!.deviceId;
          final two = b.identity!.deviceId;
          network.blockedPairs
            ..add((a.identity!.irohEndpointId!, b.identity!.irohEndpointId!))
            ..add((b.identity!.irohEndpointId!, a.identity!.irohEndpointId!));
          final before = relay.shouldFailStore;
          relay.shouldFailStore = (host, port, protocol, to, envelope) =>
              (before?.call(host, port, protocol, to, envelope) ?? false) ||
              (envelope.senderDeviceId == one && to == two) ||
              (envelope.senderDeviceId == two && to == one);
        }

        Future<void> finish(
          MessengerController who,
          List<MessengerController> all,
          String id,
        ) => _waitForIroh(
          () {
            for (final other in all) {
              unawaited(other.pollNow());
            }
            return who.attachmentAvailableLocally(id);
          },
          reason: 'the device did not get the file',
          timeout: const Duration(seconds: 60),
        );

        /// The phone has the file; the tablet, still waiting, has taken the
        /// phone as a second source from its "have".
        Future<void> phoneFetchesAndTabletLearns(
          ({
            MessengerController laptop,
            MessengerController bob,
            MessengerController phone,
            MessengerController tablet,
            _InProcessIrohNetwork network,
            _FakeRelayClient relay,
            String id,
            Uint8List bytes,
          })
          s,
        ) async {
          final all = [s.laptop, s.bob, s.phone, s.tablet];
          await s.phone.acceptIncomingAttachment(s.id);
          await finish(s.phone, all, s.id);
          final phoneSource = BlockSource.peer(s.phone.identity!.deviceId);
          await _waitForIroh(
            () {
              for (final c in all) {
                unawaited(c.pollNow());
              }
              return s.tablet
                      .blockSourcesForTesting(s.id)
                      ?.contains(phoneSource) ==
                  true;
            },
            reason: 'the tablet did not take the phone as a source',
            timeout: const Duration(seconds: 40),
          );
        }

        test('an own device that holds the file is a second source, and '
            'both serve it', () async {
          final s = await accountWithTwoWaiting();
          await phoneFetchesAndTabletLearns(s);
          final sources = s.tablet.blockSourcesForTesting(s.id)!;
          final laptop = BlockSource.peer(s.laptop.identity!.deviceId);
          final phone = BlockSource.peer(s.phone.identity!.deviceId);
          expect(sources.sources, [laptop, phone]);
          await s.tablet.acceptIncomingAttachment(s.id);
          await finish(s.tablet, [s.laptop, s.bob, s.phone], s.id);
          expect(
            await File(
              (await s.tablet.attachmentCachePathFor(s.id))!,
            ).readAsBytes(),
            s.bytes,
          );
          final blocks = s.tablet
              .messageForAttachment(s.id)!
              .attachment!
              .effectiveChunkCount;
          expect(blocks, greaterThan(2));
          expect(
            sources.deliveredBy(laptop) + sources.deliveredBy(phone),
            blocks,
          );
          expect(sources.deliveredBy(laptop), greaterThan(0));
          expect(
            sources.deliveredBy(phone),
            greaterThan(0),
            reason: 'the phone was not asked for any block',
          );
        }, timeout: const Timeout(Duration(seconds: 240)));

        test('M33 paid sibling serves the file when the primary has no quota row', () async {
          final s = await accountWithTwoWaiting(fullTabletLedger: true);
          final ledgerDay = s.tablet.ownSyncStatus().quota!.day;
          await phoneFetchesAndTabletLearns(s);
          final sources = s.tablet.blockSourcesForTesting(s.id)!;
          final laptop = BlockSource.peer(s.laptop.identity!.deviceId);
          final phone = BlockSource.peer(s.phone.identity!.deviceId);
          expect(sources.sources, [laptop, phone]);
          final alreadyServed = s.laptop.ownSyncStatus().quota!.sentFile;
          await s.tablet.acceptIncomingAttachment(s.id);
          await finish(s.tablet, [s.laptop, s.bob, s.phone], s.id);
          expect(s.tablet.ownSyncStatus().quota!.day, ledgerDay);
          expect(sources.deliveredBy(laptop), 0);
          expect(s.laptop.ownSyncStatus().quota!.sentFile, alreadyServed);
          expect(sources.deliveredBy(phone),
              s.tablet.messageForAttachment(s.id)!.attachment!.effectiveChunkCount);
          expect(s.tablet.ownSyncStatus().quota!.receivedFile, s.bytes.length);
          expect(await File((await s.tablet.attachmentCachePathFor(s.id))!).readAsBytes(), s.bytes);
        }, timeout: const Timeout(Duration(seconds: 240)));

        test('a device that starts or resumes a fetch asks the others who '
            'hold the file', () async {
          final s = await accountWithTwoWaiting();
          await phoneFetchesAndTabletLearns(s);
          final sources = s.tablet.blockSourcesForTesting(s.id)!;
          final phone = BlockSource.peer(s.phone.identity!.deviceId);
          s.tablet.askForOtherSourcesForTesting(
            s.id,
            forgetDevice: s.phone.identity!.deviceId,
          );
          expect(sources.contains(phone), isFalse);
          await _waitForIroh(
            () {
              for (final c in [s.laptop, s.bob, s.phone, s.tablet]) {
                unawaited(c.pollNow());
              }
              return sources.contains(phone);
            },
            reason: 'the phone did not answer that it has the file',
            timeout: const Duration(seconds: 40),
          );
        }, timeout: const Timeout(Duration(seconds: 240)));

        test('the first source gone before the file is fetched: the other '
            'serves all of it', () async {
          final s = await accountWithTwoWaiting();
          await phoneFetchesAndTabletLearns(s);
          final sources = s.tablet.blockSourcesForTesting(s.id)!;
          cutOff(s.network, s.relay, s.laptop, s.tablet);
          await s.tablet.acceptIncomingAttachment(s.id);
          await finish(s.tablet, [s.laptop, s.bob, s.phone], s.id);
          expect(
            await File(
              (await s.tablet.attachmentCachePathFor(s.id))!,
            ).readAsBytes(),
            s.bytes,
          );
          expect(
            sources.deliveredBy(BlockSource.peer(s.laptop.identity!.deviceId)),
            0,
          );
        }, timeout: const Timeout(Duration(seconds: 240)));

        test('a source that serves a bad block is dropped for the file and '
            'the block is fetched again from the other', () async {
          final s = await accountWithTwoWaiting();
          await phoneFetchesAndTabletLearns(s);
          final sources = s.tablet.blockSourcesForTesting(s.id)!;
          final laptopId = s.laptop.identity!.deviceId;
          final phoneId = s.phone.identity!.deviceId;
          cutOff(s.network, s.relay, s.laptop, s.tablet);
          cutOff(s.network, s.relay, s.phone, s.tablet);
          await s.tablet.acceptIncomingAttachment(s.id);
          final descriptor = s.tablet.messageForAttachment(s.id)!.attachment!;
          // Bind each injected reply to a live request. An unsolicited
          // frame cannot revoke a valid holder's file advertisement.
          void request(int index, String device) {
            final source = BlockSource.peer(device);
            if (sources.requestTurn(index, source) == null) {
              sources.begin(index, source, hedge: sources.hasRequest(index));
            }
          }
          request(0, phoneId);
          // A block of the right size that does not verify, "from" the
          // phone.
          await s.tablet.receiveBlockForTesting(
            phoneId,
            s.id,
            0,
            Uint8List(descriptor.chunkSize + 16),
            Uint8List(32),
          );
          expect(sources.contains(BlockSource.peer(phoneId)), isFalse);
          expect(sources.wasDropped(BlockSource.peer(phoneId)), isTrue);
          expect(sources.contains(BlockSource.peer(laptopId)), isTrue);
          // Told again that the phone has it: not taken back.
          s.tablet.ownDeviceHasFileForTesting(phoneId, s.id);
          expect(sources.contains(BlockSource.peer(phoneId)), isFalse);
          // A block from a dropped source is not taken, even a good one.
          await s.tablet.receiveBlockForTesting(
            phoneId,
            s.id,
            1,
            Uint8List(descriptor.chunkSize + 16),
            Uint8List(32),
          );
          expect(sources.deliveredBy(BlockSource.peer(phoneId)), 0);
          // A bad block from the only source left does not drop it.
          request(1, laptopId);
          await s.tablet.receiveBlockForTesting(
            laptopId,
            s.id,
            1,
            Uint8List(descriptor.chunkSize + 16),
            Uint8List(32),
          );
          expect(sources.contains(BlockSource.peer(laptopId)), isTrue);
          // The laptop comes back: the whole file is fetched from it.
          s.network.blockedPairs.clear();
          s.relay.shouldFailStore = null;
          await finish(s.tablet, [s.laptop, s.bob, s.phone], s.id);
          expect(
            await File(
              (await s.tablet.attachmentCachePathFor(s.id))!,
            ).readAsBytes(),
            s.bytes,
          );
          expect(sources.deliveredBy(BlockSource.peer(phoneId)), 0);
        }, timeout: const Timeout(Duration(seconds: 240)));
      });

      /// A phone that was off while Bob wrote to the laptop, and was not
      /// told afterwards (what waited to be passed on is dropped).
      Future<
        (
          MessengerController,
          MessengerController,
          MessengerController,
          void Function(Duration),
        )
      >
      phoneThatMissedOne() async {
        final (alice, bob, phone, network, relay, advance) = await linkedPair();
        final phoneId = phone.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        final saved = MessengerController.maxQueuedReceived;
        MessengerController.maxQueuedReceived = 0;
        addTearDown(() => MessengerController.maxQueuedReceived = saved);
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == phoneId;
        final phoneIroh = phone.identity!.irohEndpointId!;
        final blocked = [
          for (final other in [alice, bob]) ...[
            (other.identity!.irohEndpointId!, phoneIroh),
            (phoneIroh, other.identity!.irohEndpointId!),
          ],
        ];
        network.blockedPairs.addAll(blocked);
        await bob.sendMessage(contact: bob.contacts.single, body: 'missed');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice
              .messagesFor(bob.identity!.deviceId)
              .any((m) => m.body == 'missed');
        }, reason: 'the laptop did not get it');
        advance(const Duration(seconds: 30));
        await alice.pollNow();
        relay.shouldFailStore = null;
        network.blockedPairs.removeAll(blocked);
        for (var i = 0; i < 20; i++) {
          await alice.pollNow();
          await phone.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          phone
              .messagesFor(bob.identity!.deviceId)
              .where((m) => m.body == 'missed'),
          isEmpty,
        );
        expect(aliceId, isNotEmpty);
        return (alice, bob, phone, advance);
      }

      test(
        'devices compare what they hold and fetch what is missing',
        () async {
          final (alice, bob, phone, _) = await phoneThatMissedOne();
          final bobId = bob.identity!.deviceId;
          alice.sendSyncStatusForTesting(phone.identity!.deviceId);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            return phone.messagesFor(bobId).any((m) => m.body == 'missed');
          }, reason: 'the phone did not catch up from the digest');
        },
      );

      test(
        'retry skips a queued update replaced while an earlier send waits',
        () async {
          final (alice, _, phone, _, _, _) = await linkedPair();
          final device = phone.identity!.deviceId;
          await phone.setShareSettings(true);
          await alice.setShareSettings(true);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          alice.queueOwnSyncForTesting(device, {
            'type': 'read',
            'chat': 'saved',
          });
          alice.queueOwnSyncForTesting(device, {
            'type': 'settings',
            'values': {'storageReserveEnabled': false},
          });
          final started = Completer<void>();
          final release = Completer<void>();
          final sent = <Map<String, dynamic>?>[];
          alice.beforeOwnSyncRetryForTesting = (type) async {
            if (type == 'read' && !started.isCompleted) started.complete();
            await release.future;
          };
          alice.onOwnSyncRetrySendForTesting = sent.add;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await started.future.timeout(const Duration(seconds: 5));
          alice.queueOwnSyncForTesting(device, {
            'type': 'settings',
            'values': {'storageReserveEnabled': true},
          });
          final done = Completer<void>();
          alice.onOwnSyncRetryPassDoneForTesting = () {
            if (!done.isCompleted) done.complete();
          };
          release.complete();
          await done.future.timeout(const Duration(seconds: 5));
          expect(
            sent.where((event) => event?['type'] == 'settings' &&
                (event?['values'] as Map?)?['storageReserveEnabled'] == false),
            isEmpty,
          );
          alice.beforeOwnSyncRetryForTesting = null;
          alice.onOwnSyncRetryPassDoneForTesting = null;
          alice.onOwnSyncRetrySendForTesting = null;
        },
      );

      test('cold background history retries wait while live updates continue', () async {
        final power = _MutablePower(
          const PowerState(hasBattery: true, charging: false),
        );
        final energy = EnergyPolicy(source: power, isPhone: false);
        final (alice, _, phone, network, relay, _) = await linkedPair(
          aliceEnergyPolicy: energy,
        );
        final device = phone.identity!.deviceId;
        network.blockedPairs.add((
          alice.identity!.irohEndpointId!, phone.identity!.irohEndpointId!,
        ));
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == device;
        alice.queueOwnSyncForTesting(device, {'type': 'history_page', 'chat': 'saved'});
        alice.queueOwnSyncForTesting(device, {'type': 'read', 'chat': 'saved'});
        await _waitForIroh(() =>
            alice.queuedSyncForTesting('history_page', device) == 1 &&
            alice.queuedSyncForTesting('read', device) == 1);
        await alice.setEnergyBudget(EnergyBudgetSetting.cold);
        alice.setAppForegroundState(false);
        expect(alice.ownDeviceSyncPermission.allowed, isFalse);
        alice.setAppForegroundState(true);
        expect(alice.ownDeviceSyncPermission.allowed, isTrue);
        alice.setAppForegroundState(false);
        relay.shouldFailStore = null;
        network.blockedPairs.clear();
        final attempted = <String?>[];
        alice.onOwnSyncRetrySendForTesting = (event) => attempted.add(event?['type'] as String?);
        await alice.retryUnacknowledgedMessagesNow();
        expect(attempted, contains('read'));
        expect(attempted, isNot(contains('history_page')));
        expect(alice.queuedSyncForTesting('history_page', device), 1);
        power.state = const PowerState(hasBattery: true, charging: true);
        await energy.refresh(force: true);
        expect(alice.ownDeviceSyncPermission.allowed, isTrue);
        await alice.retryUnacknowledgedMessagesNow();
        expect(attempted, contains('history_page'));
        alice.onOwnSyncRetrySendForTesting = null;
      });

      test(
        'Fast consent belongs to the account before an actual linked grant',
        () async {
          final (_, _, phone, _, _, _) = await linkedPair(
            confirmBeforeLink: true,
          );
          expect(phone.identity!.connectivity.syncSpeed, SyncSpeed.fast);
          expect(phone.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          expect(phone.ownDeviceSyncPermission.speed, SyncSpeed.steady);
        },
      );

      test('Fast consent survives only a same-owner restore', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, _, _, _, _) = await linkedPair(aliceVault: vault);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        await alice.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
        await alice.initialize();
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        final secondVault = _MemoryVaultStore();
        final second = await _createController(
          displayName: 'Second',
          relayClient: _FakeRelayClient(),
          vaultStore: secondVault,
        );
        final other = second.identity!.deviceId;
        await second.setOwnDeviceSyncSpeed(SyncSpeed.fast);
        second.dispose();
        await second.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(
          secondVault._snapshot.toJson(),
        );
        await alice.initialize();
        expect(alice.identity!.deviceId, other);
        expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.fast);
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
      });

      test(
        'Fast consent cannot outlive a metered event inside a clock read',
        () async {
          void Function()? turn;
          final (alice, _, _, _, _, _) = await linkedPair(
            onClock: () {
              final run = turn;
              turn = null;
              run?.call();
            },
          );
          void changedNetwork() {
            alice.onConnectivityChanged(interfaceLabel: 'mobile');
            alice.onConnectivityChanged(interfaceLabel: 'wifi');
          }

          turn = changedNetwork;
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          expect(turn, isNull);
          expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.steady);
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
          turn = changedNetwork;
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          expect(turn, isNull);
          expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
        },
      );

      for (final change in [
        'cancel',
        'panel',
        'speed',
        'reload',
        'inactive',
        'meter',
        'before',
        'ordinary',
      ]) {
        testWidgets('Fast consent prompt respects $change', (tester) async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          var stopped = false;
          final (alice, _, phone, _, _, _) = (await tester.runAsync(
            () async => linkedPair(
              aliceVault: _MemoryVaultStore(),
              aliceStopped: () => stopped,
            ),
          ))!;
          Future<void> panel(MessengerController c) => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: DevicesPanel(controller: c, canaryFeatures: true),
                ),
              ),
            ),
          );
          await panel(alice);
          if (change == 'before') {
            await tester.runAsync(() async {
              alice.onConnectivityChanged(interfaceLabel: 'mobile');
              alice.onConnectivityChanged(interfaceLabel: 'wifi');
            });
          }
          await tester.tap(find.text('Fast'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('sync-fast-confirm')),
            findsOneWidget,
          );
          if (change == 'panel') await panel(phone);
          if (change == 'speed') {
            await tester.runAsync(
              () => alice.setOwnDeviceSyncSpeed(SyncSpeed.paused),
            );
          }
          if (change == 'reload') await tester.runAsync(alice.initialize);
          if (change == 'inactive') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          }
          if (change == 'meter') {
            await tester.runAsync(() async {
              alice.onConnectivityChanged(interfaceLabel: 'mobile');
              alice.onConnectivityChanged(interfaceLabel: 'wifi');
            });
          }
          await tester.tap(
            change == 'cancel'
                ? find.text('Cancel')
                : find.byKey(const ValueKey('sync-fast-confirm')),
          );
          await tester.pumpAndSettle();
          // Let the real settings save and its runtime scheduling finish
          // before disposal, as in the Devices panel interaction below.
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          final actual = alice.identity!.connectivity.syncSpeed;
          final active = alice.ownDeviceSyncPolicy.fastConfirmed;
          final other = phone.ownDeviceSyncPolicy.fastConfirmed;
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          stopped = true;
          alice.dispose();
          await tester.runAsync(alice.flushPendingChanges);
          final accepted = change == 'ordinary' || change == 'before';
          expect(
            actual,
            accepted
                ? SyncSpeed.fast
                : change == 'speed'
                ? SyncSpeed.paused
                : SyncSpeed.steady,
          );
          expect(active, accepted);
          expect(other, isFalse);
        });
      }

      for (final change in [
        'ordinary',
        'redraw',
        'panel',
        'reload',
        'inactive',
        'new timeout',
        'withdrawal',
      ]) {
        testWidgets('Devices sync choices respect $change', (tester) async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          addTearDown(
            () => tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            ),
          );
          final (alice, _, phone, _, _, advance) = (await tester.runAsync(
            () => linkedPair(aliceVault: _MemoryVaultStore()),
          ))!;
          // Keep the panel layout identical when changing controllers.
          advance(const Duration(hours: 25));
          Future<void> panel(MessengerController c) => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(child: DevicesPanel(controller: c)),
              ),
            ),
          );
          await panel(alice);
          final share = tester
              .widget<SwitchListTile>(
                find.byKey(const ValueKey('share-settings')),
              )
              .onChanged!;
          await tester.tap(find.byKey(const ValueKey('device-touch-days')));
          await tester.pumpAndSettle();
          expect(find.text('30 days'), findsOneWidget);
          if (change == 'panel') await panel(phone);
          if (change == 'reload') await tester.runAsync(alice.initialize);
          if (change == 'inactive') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          }
          if (change == 'new timeout') {
            await tester.runAsync(() => alice.setOwnDeviceTouchDays(3));
          }
          if (change == 'withdrawal') {
            await tester.runAsync(() async {
              await alice.setShareSettings(true);
              await alice.setShareSettings(false);
            });
          }
          if (change != 'panel' && change != 'ordinary') await panel(alice);
          await tester.pumpAndSettle();
          await tester.tap(find.text('30 days'));
          await tester.pumpAndSettle();
          final accept = change == 'ordinary' || change == 'redraw';
          expect(
            alice.identity!.ownDeviceTouchDays,
            accept
                ? 30
                : change == 'new timeout'
                ? 3
                : 7,
          );
          expect(phone.identity!.ownDeviceTouchDays, 7);
          // A switch callback retained from the same render may also run
          // before the next frame replaces it.
          if (change != 'new timeout') {
            await tester.runAsync(() async {
              share(true);
              await alice.flushPendingChanges();
            });
            expect(alice.identity!.connectivity.shareSettings, accept);
            expect(phone.identity!.connectivity.shareSettings, isFalse);
          }
          if (change == 'panel' || change == 'reload' || change == 'redraw') {
            await panel(alice);
            // After a harmless redraw this press should still turn sharing
            // off. A panel switch or reload must not finish an old press.
            expect(
              alice.identity!.connectivity.shareSettings,
              change == 'redraw',
            );
            final pointer = await tester.startGesture(
              tester.getCenter(find.byKey(const ValueKey('share-settings'))),
            );
            if (change == 'reload') await tester.runAsync(alice.initialize);
            await panel(change == 'panel' ? phone : alice);
            await pointer.up();
            await tester.pump();
            expect(alice.identity!.connectivity.shareSettings, isFalse);
            expect(phone.identity!.connectivity.shareSettings, isFalse);
          }
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }

      testWidgets(
        'a selected Fast asks again and retains its grant on cancel',
        (tester) async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          var stopped = false;
          final (alice, _, phone, _, _, advance) = (await tester.runAsync(
            () async => linkedPair(
              aliceVault: _MemoryVaultStore(),
              aliceStopped: () => stopped,
            ),
          ))!;
          await tester.runAsync(
            () =>
                alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true),
          );
          Future<void> panel(MessengerController c) => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: DevicesPanel(controller: c, canaryFeatures: true),
                ),
              ),
            ),
          );
          final confirm = find.byKey(const ValueKey('sync-fast-confirm'));
          Future<void> prompt() async {
            expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.fast);
            await tester.tap(find.text('Fast'));
            await tester.pumpAndSettle();
            expect(confirm, findsOneWidget);
          }

          await panel(alice);
          advance(const Duration(hours: 5, minutes: 59));
          await prompt();
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
          advance(const Duration(minutes: 1));
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          await prompt();
          await panel(phone);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          expect(phone.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          await panel(alice);
          await prompt();
          await tester.runAsync(() async {
            alice.onConnectivityChanged(interfaceLabel: 'mobile');
            alice.onConnectivityChanged(interfaceLabel: 'wifi');
          });
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
          await prompt();
          expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
          await tester.tap(confirm);
          await tester.pumpAndSettle();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.fast);
          expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.fast);
          await tester.pumpWidget(const SizedBox.shrink());
          stopped = true;
          alice.dispose();
          await tester.runAsync(alice.flushPendingChanges);
        },
      );

      test('fast confirmation does not survive restart', () async {
        final folder = await Directory.systemTemp.createTemp(
          'conest-fast-sync-',
        );
        VaultStore disk() => VaultStore(
          vaultFileProvider: () async => File('${folder.path}/vault'),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File('${folder.path}/key'),
          ),
        );
        final vault = disk();
        final reopened = disk();
        addTearDown(() async {
          await vault.closeGroupHistory();
          await reopened.closeGroupHistory();
          await folder.delete(recursive: true);
        });
        var stopped = false;
        final (alice, _, _, network, relay, _) = await linkedPair(
          aliceVault: vault,
          aliceStopped: () => stopped,
        );
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        await alice.pollNow();
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        await vault.closeGroupHistory();
        final again = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: reopened,
          createIdentity: false,
          transportRegistryFactory: network.registry,
        );
        addTearDown(() async {
          await again.pollNow();
          again.dispose();
          await again.flushPendingChanges();
        });
        expect(again.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        expect(again.ownDeviceSyncPermission.speed, SyncSpeed.steady);
      });

      for (final change in ['controller', 'restore', 'removed']) {
        testWidgets('sync status retires old device names on $change', (
          tester,
        ) async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          final vault = (await tester.runAsync(() async => _HeldStatusRead()))!;
          final (alice, _, phone, _, _, _) = (await tester.runAsync(
            () => linkedPair(aliceVault: vault),
          ))!;
          final name = alice.ownSyncStatus().peers.single.name;
          Future<void> panel(MessengerController c, {bool show = true}) =>
              tester.pumpWidget(
                MaterialApp(
                  home: Scaffold(
                    body: SingleChildScrollView(
                      child: DevicesPanel(controller: c, canaryFeatures: show),
                    ),
                  ),
                ),
              );
          await panel(alice);
          final open = tester
              .widget<TextButton>(
                find.byKey(const ValueKey('check-sync-status')),
              )
              .onPressed!;
          open();
          await tester.pumpAndSettle();
          final old = find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(name),
          );
          expect(old, findsOneWidget);
          final refresh = tester
              .widget<TextButton>(
                find.byKey(const ValueKey('refresh-sync-status')),
              )
              .onPressed!;
          late Future<void> restore;
          if (change == 'controller') {
            await panel(phone);
          } else if (change == 'removed') {
            await panel(alice, show: false);
          } else {
            await tester.runAsync(() async {
              vault.release = Completer<void>();
              restore = alice.initialize();
            });
          }
          await tester.pumpAndSettle();
          final exposed = old.evaluate().length;
          if (change == 'restore') {
            await tester.runAsync(() async {
              vault.release!.complete();
              await restore;
            });
            await tester.pumpAndSettle();
          }
          expect(exposed, 0);
          refresh();
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('refresh-sync-status')),
            findsNothing,
          );
          expect(
            find.text('Open Devices again to check the current status.'),
            findsOneWidget,
          );
          expect(old, findsNothing);
          expect(find.byType(AlertDialog), findsOneWidget);
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
          open();
          refresh();
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
        });
      }

      testWidgets('sync status refresh is read-only and on demand', (
        tester,
      ) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final (alice, _, phone, _, _, _) = (await tester.runAsync(
          () => linkedPair(),
        ))!;
        await tester.runAsync(
          () => alice.setOwnDeviceSyncSpeed(SyncSpeed.paused),
        );
        final peer = phone.identity!.deviceId;
        final before = alice.ownSyncStatus().peers.single.queued;
        final asks = alice.historyAsksForTesting;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: DevicesPanel(controller: alice, canaryFeatures: true),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('check-sync-status')));
        await tester.pumpAndSettle();
        Finder count(int n) => find.textContaining('Queued updates $n ·');
        expect(count(before), findsOneWidget);
        alice.queueOwnSyncForTesting(peer, {
          'type': 'history_req',
          'chats': [],
        });
        await tester.pumpAndSettle();
        expect(count(before), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('refresh-sync-status')));
        await tester.pumpAndSettle();
        expect(count(before + 1), findsOneWidget);
        expect(alice.historyAsksForTesting, asks);
        expect(alice.ownSyncStatus().peers.single.queued, before + 1);
        await tester.runAsync(() => alice.revokeAccountDevice(peer));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('refresh-sync-status')), findsNothing);
        expect(count(before + 1), findsNothing);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      });

      test('sync status counts only sibling updates without opening payloads', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final id = phone.identity!.deviceId;
        final before = alice.ownSyncStatus().peers.single.queued;
        alice.queueOwnSyncForTesting(id, {'type': 'history_req', 'chats': []});
        final status = alice.ownSyncStatus();
        expect(status.peers.single.queued, before + 1);
        expect(status.history.limit, SyncLimit.paused);
        expect(alice.ownSyncStatus().peers.single.queued, before + 1);
        alice.forgetHistoryAsksForTesting();
        expect(alice.ownSyncStatus().peers.single.asked, 0);
        alice.askHistoryForTesting(id);
        expect(alice.ownSyncStatus().peers.single.asked, 2);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        expect(alice.ownSyncStatus().history.speed, SyncSpeed.fast);
        advance(const Duration(hours: 6));
        expect(alice.ownSyncStatus().history.limit, SyncLimit.fastUnconfirmed);
        alice.onConnectivityChanged(interfaceLabel: 'mobile');
        expect(alice.ownSyncStatus().files.limit, SyncLimit.filesMetered);
        await alice.revokeAccountDevice(id);
        expect(alice.ownSyncStatus().peers, isEmpty);
      });

      test('client-only mode retires fast consent without changing speed choice', () async {
        final (alice, _, _, _, _, _) = await linkedPair();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        final choice = alice.syncSpeedSelection;
        expect(choice.current, isTrue);
        await alice.setAppMode(AppMode.matrixOnly);
        expect(choice.current, isFalse);
        expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.fast);
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        await alice.setAppMode(AppMode.conest);
        expect(alice.identity!.connectivity.syncSpeed, SyncSpeed.fast);
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
      });

      test('fast sync confirmation expires and ends on mobile data', () async {
        final (alice, _, _, _, _, advance) = await linkedPair();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        advance(const Duration(hours: 5, minutes: 59));
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.fast);
        advance(const Duration(minutes: 1));
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
        expect(alice.ownDeviceSyncPermission.bytesPerSecond, isNotNull);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        alice.onConnectivityChanged(interfaceLabel: 'mobile');
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
        alice.onConnectivityChanged(interfaceLabel: 'wifi');
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        advance(const Duration(minutes: -1));
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        // A correction entirely inside the original window must not
        // lengthen a live uncapped transfer or revive a retired permission.
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        advance(const Duration(hours: 5));
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.fast);
        advance(const Duration(hours: -4));
        expect(alice.ownDeviceSyncPermission.speed, SyncSpeed.steady);
        advance(const Duration(hours: 4));
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
      });

      test('linked outbox retires superseded file hints during encryption', () async {
        final (alice, bob, phone, network, relay, _) = await linkedPair();
        await idleHistory(alice, phone);
        final id = phone.identity!.deviceId;
        final chat = bob.identity!.deviceId;
        await alice.sendAttachment(
          contact: alice.contacts.singleWhere((c) => c.deviceId == chat),
          bytes: Uint8List(1234),
          fileName: 'inventory.bin',
        );
        final file = alice.messagesFor(chat).singleWhere((m) => m.hasAttachment).attachment!;
        network.blockedPairs.add((
          alice.identity!.irohEndpointId!,
          phone.identity!.irohEndpointId!,
        ));
        relay.shouldFailStore = (_, _, _, target, _) => target == id;
        void offer(int turn) => alice.queueOwnSyncForTesting(id, {
          'type': 'have', 'id': file.id, 'turn': turn,
        });
        List<Object?> queued() => [
          for (final event in alice.queuedSyncEventsForTesting('have', id))
            if (event['id'] == file.id) event['turn'],
        ];
        offer(1);
        await _waitForIroh(() => queued().contains(1));
        offer(2);
        offer(3);
        await _waitForIroh(() => queued().contains(3));
        await alice.flushPendingChanges();
        expect(queued(), [3]);
      });

      test('M33 Saved recovery rechecks every queued event on retry', () async {
        final root = await Directory.systemTemp.createTemp('m33-saved-retry-');
        addTearDown(() => root.delete(recursive: true));
        var stopped = false;
        final disk = _HistoryDisk(root, fresh: true);
        final (alice, _, phone, network, relay, _) = await linkedPair(
          aliceVault: disk,
          aliceStopped: () => stopped,
        );
        await idleHistory(alice, phone);
        final target = phone.identity!.deviceId;
        final saved = alice.savedMessagesContact!;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.sendMessage(contact: saved, body: 'old');
        final removed = alice.messagesFor(saved.deviceId).single.id;
        await alice.deleteMessage(contact: saved, messageId: removed);
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();

        final prior = await disk.load();
        final now = DateTime.now().toUtc();
        final conversation = CryptoService(identityProvider: () => prior.identity!)
            .conversationIdFor(target);
        Map<String, String> note(String id) =>
            {'type': 'sent', 'chat': 'saved', 'id': id, 'payload': id};
        PendingAckDelivery batch(String key, List<Object?>? events) =>
            PendingAckDelivery(
              targetDeviceId: target,
              acknowledgedMessageId: 'mixed-$key',
              conversationId: conversation,
              kind: PendingAckKind.accountSync,
              attempts: 0,
              lastAttemptedAt: now,
              envelopeJson: events == null ? {'preserve': 'opaque'} : null,
              payload: events == null ? null : QueuedEnvelopePayload(
                kind: 'account_sync',
                messageId: 'mixed-$key',
                conversationId: conversation,
                createdAt: now,
                plaintext: jsonEncode({'events': events}),
              ),
            );
        Map<String, String> read(String key) =>
            {'type': 'read', 'chat': 'saved', 'key': key};
        final retained = [
          batch('opaque', null),
          batch('old', [read('old'), note(removed)]),
          batch('bad', [null, note(removed)]),
          batch('page', [read('page'), {'type': 'history_page', 'chat': 'saved'}]),
          batch('settings', [{'type': 'settings'}, read('settings')]),
          batch('wait', [{'type': 'history_wait'}, read('wait')]),
          batch('during', [read('during'), note('during')]),
        ];
        await disk.save(prior.copyWith(pendingAckDeliveries: [
          ...retained,
          batch('allowed', [read('allowed'), note('allowed')]),
        ]));
        final store = _HistoryDisk(root);
        final sender = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: store,
          createIdentity: false,
          transportRegistryFactory: network.registry,
        );
        addTearDown(() async {
          sender.dispose();
          await sender.flushPendingChanges();
        });
        expect(store.suppressSaved(sender.identity!, removed), isTrue);
        final attempted = <String>[];
        sender.onOwnSyncRetrySendForTesting = (event) {
          if (event?['key'] case String key) {
            attempted.add(key);
            if (key == 'during') {
              store.stageSavedDeletion(sender.identity!, ['during']);
            }
          }
        };
        await sender.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await sender.retryPendingAckDeliveriesForTesting();
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.messagesFor(target).any((m) => m.id == 'allowed');
        });
        await sender.retryPendingAckDeliveriesForTesting();
        await sender.flushPendingChanges();
        expect(attempted, containsAll(['during', 'allowed']));
        expect(attempted, isNot(contains('old')));
        expect(attempted, isNot(contains('page')));
        expect(phone.messagesFor(target).map((m) => m.id), ['allowed']);
        final restored = await _HistoryDisk(root).load();
        for (final entry in retained) {
          final row = restored.pendingAckDeliveries.singleWhere((e) =>
              e.acknowledgedMessageId == entry.acknowledgedMessageId);
          expect(row.payload?.plaintext, entry.payload?.plaintext);
          expect(row.envelopeJson, entry.envelopeJson);
          if (!row.acknowledgedMessageId.endsWith('during')) {
            expect(row.attempts, 0);
          }
        }
      });

      Future<void> checkReceivedReplay(int slots) async {
        final saved = MessengerController.maxQueuedReceived;
        MessengerController.maxQueuedReceived = slots;
        addTearDown(() => MessengerController.maxQueuedReceived = saved);
        final (alice, bob, phone, network, relay, advance) = await linkedPair(
          useRatchet: true,
        );
        await idleHistory(alice, phone);
        final chat = bob.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        final me = alice.identity!.deviceId;
        // Either endpoint can offer first. Wait for both sessions and
        // exchange traffic before asking one endpoint to reset its session.
        for (var round = 0; round < 40; round++) {
          if (await alice.hasRatchetSessionForTesting(peer) &&
              await phone.hasRatchetSessionForTesting(me)) {
            break;
          }
          for (final controller in [alice, phone]) {
            await controller.retryUnacknowledgedMessagesNow();
            await controller.pollNow();
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await alice.hasRatchetSessionForTesting(peer), isTrue);
        expect(await phone.hasRatchetSessionForTesting(me), isTrue);
        await phone.sendAccountSyncForTesting(me, {
          'type': 'reach',
          'heard': {'handshake': 1},
        });
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.ownReachForTesting(peer)?['handshake'] == 1;
        });
        Map<String, Object> received(String id) => {
          'type': 'rx',
          'chat': chat,
          'from': chat,
          'id': id,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'payload': id,
        };
        alice.queueOwnSyncForTesting(peer, received('prior'));
        final notes = alice.savedMessagesContact!;
        await alice.sendMessage(contact: notes, body: 'replay sentinel');
        final marker = alice.messagesFor(notes.deviceId).single.id;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.recentSentForTesting(peer).contains(marker) &&
              phone.messagesFor(chat).any((m) => m.id == 'prior');
        }, reason: 'initial controls did not reach the linked device');
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        advance(const Duration(minutes: 3));
        alice.queueOwnSyncForTesting(peer, received('newer'));
        expect(alice.queuedReceivedSyncForTesting, 1);
        await phone.forgetRatchetSessionsForTesting(me);
        await alice.sendAccountSyncBatchForTesting(peer, [
          {'type': 'reach', 'heard': {'probe': 1}},
        ]);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return alice.queuedSyncEventsForTesting('sent', peer)
              .any((e) => e['id'] == marker);
        }, reason: 'the session reset did not replay the unrelated control');
        Iterable<Object?> queued() =>
            alice.queuedSyncEventsForTesting('rx', peer).map((e) => e['id']);
        expect(queued(), unorderedEquals([if (slots == 2) 'prior', 'newer']));
        if (slots == 1) return;

        // A replay admitted into spare capacity must still be the first
        // row retired when a fresh direct message arrives later.
        final phoneEndpoint = phone.identity!.irohEndpointId!;
        relay.shouldFailStore = (_, _, _, target, _) => target == peer;
        for (final other in [alice, bob]) {
          final endpoint = other.identity!.irohEndpointId!;
          network.blockedPairs
            ..add((endpoint, phoneEndpoint))
            ..add((phoneEndpoint, endpoint));
        }
        await bob.sendMessage(contact: bob.contacts.single, body: 'fresh');
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.messagesFor(chat).any((m) => m.body == 'fresh');
        });
        final fresh = alice.messagesFor(chat).singleWhere((m) => m.body == 'fresh');
        expect(queued(), ['newer', fresh.id]);
      }

      for (final slots in [1, 2]) {
        test(
          'a session reset cannot displace newer received messages, slots=$slots',
          () => checkReceivedReplay(slots),
        );
      }

      test('received queue pressure protects mixed and nested legacy events', () async {
        final saved = MessengerController.maxQueuedReceived;
        MessengerController.maxQueuedReceived = 1;
        addTearDown(() => MessengerController.maxQueuedReceived = saved);
        final vault = _MemoryVaultStore();
        final (alice, bob, phone, network, relay, _) = await linkedPair(
          aliceVault: vault,
        );
        await idleHistory(alice, phone);
        final chat = bob.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        final phoneEndpoint = phone.identity!.irohEndpointId!;
        relay.shouldFailStore = (_, _, _, target, _) => target == peer;
        for (final other in [alice, bob]) {
          final endpoint = other.identity!.irohEndpointId!;
          network.blockedPairs
            ..add((endpoint, phoneEndpoint))
            ..add((phoneEndpoint, endpoint));
        }
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.flushPendingChanges();
        final now = DateTime.now().toUtc();
        final rx = {'type': 'rx', 'chat': chat, 'id': 'earlier'};
        PendingAckDelivery queued(String id, Map<String, Object> body) {
          final text = jsonEncode(body);
          return PendingAckDelivery(
            targetDeviceId: peer,
            acknowledgedMessageId: id,
            conversationId: 'sync-$peer',
            kind: PendingAckKind.accountSync,
            attempts: 0,
            lastAttemptedAt: now,
            payload: QueuedEnvelopePayload(
              kind: 'account_sync',
              messageId: id,
              conversationId: 'sync-$peer',
              createdAt: now,
              plaintext: id == 'singleton'
                  ? text.replaceFirst(':"rx"', ': "rx"')
                  : text,
            ),
          );
        }
        final protected = [
          queued('mixed', {'events': [rx, {'type': 'read', 'chat': chat}]}),
          queued('nested', {'events': [{'type': 'digest', 'extra': rx}]}),
          queued('wrapped', {'events': [rx], 'extra': true}),
        ];
        vault._snapshot = vault._snapshot.copyWith(
          pendingAckDeliveries: [
            ...protected,
            queued('singleton', {'events': [rx]}),
          ],
        );
        await alice.initialize();
        void checkProtected() {
          final held = alice.pendingAckDeliveriesForTesting;
          for (final row in protected) {
            expect(
              held.any((e) => e.payload?.plaintext == row.payload?.plaintext),
              isTrue,
              reason: row.acknowledgedMessageId,
            );
          }
        }

        Future<void> receive(String body) async {
          await bob.sendMessage(contact: bob.contacts.single, body: body);
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.messagesFor(chat).any((m) => m.body == body);
          });
        }
        checkProtected();
        expect(alice.queuedReceivedSyncForTesting, 1);
        await receive('new receipt queue row');
        checkProtected();
        final held = alice.pendingAckDeliveriesForTesting;
        expect(held.any((e) => e.acknowledgedMessageId == 'singleton'), isFalse);
        expect(alice.queuedReceivedSyncForTesting, 1);
        final retained = held.singleWhere((e) =>
            e.kind == PendingAckKind.accountSync &&
            e.targetDeviceId == peer &&
            !protected.any((row) =>
                e.acknowledgedMessageId == row.acknowledgedMessageId) &&
            (e.payload?.plaintext.startsWith('{"events":[{"type":"rx",') ?? false));
        MessengerController.maxQueuedReceived = 0;
        await receive('no pass-on slots');
        checkProtected();
        expect(alice.queuedReceivedSyncForTesting, 1);
        expect(alice.pendingAckDeliveriesForTesting, contains(retained));
      });

      test('linked outbox preserves a mixed legacy envelope under pressure', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, phone, _, _, _) = await linkedPair(aliceVault: vault);
        await idleHistory(alice, phone);
        final id = phone.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        Map<String, Object> position(int turn) =>
            {'type': 'read', 'chat': 'example', 'turn': turn};
        await alice.flushPendingChanges();
        final now = DateTime.now().toUtc().subtract(const Duration(minutes: 5));
        final conversation = 'sync-$id';
        final seeded = vault._snapshot.copyWith(
          pendingAckDeliveries: [
            for (var i = 0; i < 500; i++)
              PendingAckDelivery(
                targetDeviceId: id,
                acknowledgedMessageId: 'mixed-$i',
                conversationId: conversation,
                kind: PendingAckKind.accountSync,
                attempts: 0,
                lastAttemptedAt: now,
                payload: QueuedEnvelopePayload(
                  kind: 'account_sync',
                  messageId: 'mixed-$i',
                  conversationId: conversation,
                  createdAt: now,
                  plaintext: jsonEncode({
                    'events': [
                      if (i < 2) position(i),
                      if (i == 0) {'type': 'sent', 'chat': 'saved', 'id': 'note'},
                      if (i == 2) {'type': 'have_q', 'id': 'file'},
                      if (i > 2) {'type': 'state', 'chat': 'saved', 'id': 'row-$i'},
                    ],
                  }),
                ),
              ),
          ],
        );
        vault._snapshot = VaultSnapshot.fromJson(seeded.toJson());
        await alice.initialize();
        expect(alice.queuedSyncForTesting('read', id), 2);
        alice.queueOwnSyncForTesting(id, position(2));
        expect(alice.queuedSyncForTesting('have_q', id), 1);
        alice.queueOwnSyncForTesting(id, {'type': 'read', 'chat': 'unrelated'});
        expect(alice.queuedSyncForTesting('have_q', id), 0);
        expect(alice.queuedSyncForTesting('state', id), 497);
        expect(
          alice.queuedSyncEventsForTesting('read', id).map((e) => e['turn']),
          [0, 2, null],
        );
        // All seeded controls have the same age. Another admission retires
        // the first surviving control. A fresh copy of the next control
        // replaces only its own slot, even after its key has been cached.
        alice.queueOwnSyncForTesting(id, {'type': 'read', 'chat': 'another'});
        alice.queueOwnSyncForTesting(id, {
          'type': 'state', 'chat': 'saved', 'id': 'row-4', 'turn': 3,
        });
        final states = alice.queuedSyncEventsForTesting('state', id);
        expect(states, hasLength(496));
        expect(states.first['id'], 'row-5');
        expect(states.last['id'], 'row-4');
        expect(states.last['turn'], 3);
        expect(alice.queuedSyncForTesting('read', id), 4);
      });

      test('failed local settings wait for a committed retry', () async {
        final vault = _LocalSettingsWrite();
        final (alice, _, phone, _, _, advance) = await linkedPair(aliceVault: vault);
        final id = phone.identity!.deviceId;
        await phone.setShareSettings(true);
        advance(const Duration(seconds: 5));
        await alice.setShareSettings(true);
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return alice.queuedSyncForTesting('settings', id) == 0 &&
              phone.identity!.connectivity.settingsChangedAt ==
                  alice.identity!.connectivity.settingsChangedAt;
        });
        advance(const Duration(seconds: 5));
        final handoffs = <bool>[];
        alice.onOwnSyncRetrySendForTesting = (event) {
          if (event?['type'] == 'settings') handoffs.add(vault.release.isCompleted);
        };
        late Future<void> retry;
        try {
          await expectLater(
            alice.updateStorageReserveEnabled(false),
            throwsA(isA<FileSystemException>()),
          );
          expect(alice.queuedSyncForTesting('settings', id), 1);
          retry = alice.retryPendingAckDeliveriesForTesting();
          final image = await vault.staged.future.timeout(const Duration(seconds: 10));
          final entry = image.pendingAckDeliveries.singleWhere((e) =>
              e.targetDeviceId == id &&
              e.kind == PendingAckKind.accountSync &&
              (e.payload?.plaintext.contains('"type":"settings"') ?? false));
          final event = jsonDecode(entry.payload!.plaintext)['events'].single;
          final prefs = image.identity!.connectivity;
          expect(event['at'], prefs.settingsChangedAt!.toIso8601String());
          expect(event['values']['storageReserveEnabled'], isFalse);
          expect((await vault.load()).identity!.connectivity.storageReserveEnabled, isTrue);
          expect(phone.identity!.connectivity.storageReserveEnabled, isTrue);
          expect(handoffs, isEmpty);
        } finally {
          vault.release.complete();
        }
        await retry;
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return !phone.identity!.connectivity.storageReserveEnabled;
        });
        expect(handoffs, [true]);
        expect((await vault.load()).identity!.connectivity.storageReserveEnabled, isFalse);
      });

      test(
        'paused sync holds settings through retry and resumes the latest',
        () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, _, _, advance) = await linkedPair(aliceVault: vault);
          final id = phone.identity!.deviceId;
          await phone.setShareSettings(true);
          await alice.setShareSettings(true);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
          advance(const Duration(seconds: 5));
          await alice.updateStorageReserveEnabled(false);
          await alice.updateIrohTransferLimitEnabled(false);
          await alice.retryUnacknowledgedMessagesNow();
          for (var i = 0; i < 10; i++) {
            await phone.pollNow();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(phone.identity!.connectivity.storageReserveEnabled, isTrue);
          expect(phone.identity!.connectivity.irohTransferLimitEnabled, isTrue);
          expect(alice.queuedSyncForTesting('settings', id), 1);
          await alice.flushPendingChanges();
          vault._snapshot = VaultSnapshot.fromJson((await vault.load()).toJson());
          await alice.initialize();
          expect(alice.queuedSyncForTesting('settings', id), 1);
          await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            final prefs = phone.identity!.connectivity;
            return !prefs.storageReserveEnabled &&
                !prefs.irohTransferLimitEnabled;
          }, reason: 'the latest held settings did not arrive on resume');
        },
      );

      test('resume discards a queued history refusal', () async {
        final (alice, _, phone, network, relay, advance) = await linkedPair();
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        final id = phone.identity!.deviceId;
        // The request arrives but its answer cannot reach the requester.
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.recipientDeviceId == id;
        network.blockedPairs.add((
          alice.identity!.irohEndpointId!,
          phone.identity!.irohEndpointId!,
        ));
        await phone.sendAccountSyncForTesting(alice.identity!.deviceId, {
          'type': 'history_req',
          'chats': [
            {'chat': 'saved'},
          ],
        });
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice.queuedSyncForTesting('history_wait', id) > 0;
        }, reason: 'the paused responder did not queue its reply');
        advance(const Duration(hours: 2));
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        expect(alice.queuedSyncForTesting('history_wait', id), 0);
      });

      test('a paused device answers no history, a steady one does', () async {
        final (alice, bob, phone, advance) = await phoneThatMissedOne();
        final bobId = bob.identity!.deviceId;
        final aliceId = alice.identity!.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        expect(alice.ownDeviceSyncPermission.allowed, isFalse);
        phone.askHistoryForTesting(aliceId);
        for (var i = 0; i < 30; i++) {
          await alice.pollNow();
          await phone.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          phone.messagesFor(bobId).where((m) => m.body == 'missed'),
          isEmpty,
        );
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        advance(const Duration(minutes: 10));
        phone.forgetHistoryAsksForTesting();
        phone.askHistoryForTesting(aliceId);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.messagesFor(bobId).any((m) => m.body == 'missed');
        }, reason: 'the steady laptop did not answer');
      });

      for (final hears in [false, true]) {
        test(
          hears
              ? 'a device that can hear the contact is left to say it has '
                    'the message first'
              : 'a device that cannot hear the contact is told at once',
          () async {
            final (alice, bob, phone, network, relay, advance) =
                await linkedPair();
            final bobId = bob.identity!.deviceId;
            final aliceId = alice.identity!.deviceId;
            final phoneId = phone.identity!.deviceId;
            if (hears) {
              await bob.sendMessage(contact: bob.contacts.single, body: 'warm');
              await _waitForIroh(() {
                unawaited(alice.pollNow());
                unawaited(phone.pollNow());
                return phone.messagesFor(bobId).any((m) => m.body == 'warm');
              }, reason: 'the phone did not hear Bob');
            }
            // Not heard for a while: out of reach.
            if (!hears) advance(const Duration(minutes: 16));
            phone.sendSyncStatusForTesting(aliceId);
            for (var i = 0; i < 10; i++) {
              await alice.pollNow();
              await phone.pollNow();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            relay.shouldFailStore = (_, _, _, _, envelope) =>
                envelope.recipientDeviceId == phoneId &&
                envelope.senderDeviceId == bobId;
            network.blockedPairs
              ..add((
                bob.identity!.irohEndpointId!,
                phone.identity!.irohEndpointId!,
              ))
              ..add((
                phone.identity!.irohEndpointId!,
                bob.identity!.irohEndpointId!,
              ));
            await bob.sendMessage(contact: bob.contacts.single, body: 'now');
            // Shorter than any wait to hear that it has it.
            for (var i = 0; i < 10; i++) {
              await alice.pollNow();
              await phone.pollNow();
              advance(const Duration(milliseconds: 100));
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            bool phoneHas() =>
                phone.messagesFor(bobId).any((m) => m.body == 'now');
            expect(phoneHas(), !hears);
            if (hears) {
              advance(const Duration(seconds: 20));
              await _waitForIroh(() {
                unawaited(alice.pollNow());
                unawaited(phone.pollNow());
                return phoneHas();
              }, reason: 'it was never passed on');
            }
          },
        );
      }

      for (final change in ['same profile', 'revoke then restore', 'reset then restore']) {
        test('settings dispatch after decrypt and $change', () async {
          final vault = _MemoryVaultStore();
          final (alice, _, phone, network, relay, _) = await linkedPair(
            aliceVault: vault,
          );
          final me = alice.identity!.deviceId;
          final peer = phone.identity!.deviceId;
          network.blockedPairs.add((
            alice.identity!.irohEndpointId!,
            phone.identity!.irohEndpointId!,
          ));
          relay.shouldFailStore = (_, _, _, _, _) => true;
          await alice.setShareSettings(true);
          await alice.flushPendingChanges();
          final snapshot = vault._snapshot.toJson();
          final stamp = alice.identity!.connectivity.settingsChangedAt!;
          final entered = Completer<void>();
          final release = Completer<void>();
          alice.afterOwnSyncDecryptionForTesting = (type) async {
            if (type != 'settings') return;
            alice.afterOwnSyncDecryptionForTesting = null;
            entered.complete();
            await release.future;
          };
          Future<void> send(int edit) => phone.sendAccountSyncBatchForTesting(me, [
            {
              'type': 'settings',
              'at': stamp.add(Duration(seconds: edit)).toIso8601String(),
              'values': {'autoDownloadPreset': edit == 1 ? 'low' : 'high'},
            },
            {'type': 'reach', 'heard': {'settings-$edit': 123}},
          ]);
          Future<void> received(int edit) => _waitForIroh(() {
            unawaited(alice.pollNow());
            return alice.ownReachForTesting(peer)?['settings-$edit'] == 123;
          }, reason: 'reach control after settings edit $edit not processed');
          final dispatched = syncDispatch(alice, 'settings');
          final pending = send(1);
          try {
            await _waitForIroh(() {
              unawaited(alice.pollNow());
              return entered.isCompleted;
            }, reason: 'settings edit did not reach receiver');
            if (change == 'revoke then restore') {
              await alice.revokeAccountDevice(peer);
              expect(alice.accountDevices!.deviceFor(peer), isNull);
            } else if (change == 'reset then restore') {
              await alice.resetIdentity();
              expect(alice.identity, isNull);
            }
            vault._snapshot = VaultSnapshot.fromJson(snapshot);
            await alice.initialize();
            expect(alice.accountDevices!.deviceFor(peer), isNotNull);
            expect(alice.identity!.connectivity.settingsChangedAt, stamp);
          } finally {
            release.complete();
          }
          await pending;
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return dispatched.isCompleted;
          }, reason: 'first settings dispatch did not finish');
          final prefs = alice.identity!.connectivity;
          final retained = change == 'same profile';
          expect(alice.ownReachForTesting(peer)?['settings-1'], retained ? 123 : null);
          expect(prefs.autoDownloadPreset, retained ? AutoDownloadPreset.low : AutoDownloadPreset.medium);
          expect(prefs.settingsChangedAt, retained ? stamp.add(const Duration(seconds: 1)) : stamp);
          expect(alice.lastSharedSettingsNoticeForTesting != null, retained);
          await send(2);
          await received(2);
          expect(alice.identity!.connectivity.autoDownloadPreset, AutoDownloadPreset.high);
        });
      }

      test('shared settings retain the transport lifecycle and durable clocks', () async {
        final vault = _MemoryVaultStore();
        final relay = _SettingsRelay();
        final (alice, _, phone, _, _, _) = await linkedPair(
          aliceVault: vault,
          aliceRelay: relay,
        );
        await idleHistory(alice, phone);
        await alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(
            lanEnabled: false,
            shareSettings: true,
          ),
        );
        await alice.flushPendingChanges();
        final before = alice.identity!;
        final stamp = before.connectivity.settingsChangedAt!;
        final stops = relay.stops;
        expect(stops, greaterThan(0));
        for (var i = 1; i <= 2; i++) {
          final when = stamp.add(Duration(seconds: i));
          final edit = await historyEnvelope(
            phone, before.deviceId, 'settings-no-restart-$i', {
              'type': 'settings',
              'at': when.toIso8601String(),
              'values': {
                'storageReserveEnabled': false,
                'autoDownloadPreset': 'low',
                'irohTransferLimitEnabled': 'invalid',
              },
            },
          );
          await alice.processEnvelopesForTesting(
            [edit], failOnProcessingError: true,
          );
          await alice.flushPendingChanges();
          final applied = (await vault.load()).identity!.connectivity;
          expect(applied.storageReserveEnabled, isFalse);
          expect(applied.autoDownloadPreset, AutoDownloadPreset.low);
          expect(applied.lanEnabled, isFalse);
          expect(applied.settingsChangedAt, when);
          expect(applied.settingsClocks['storageReserveEnabled'],
              '${when.millisecondsSinceEpoch}|${phone.identity!.deviceId}');
          expect(applied.settingsClocks['irohTransferLimitEnabled'],
              before.connectivity.settingsClocks['irohTransferLimitEnabled']);
          expect(relay.stops, stops);
        }
      });

      for (final change in ['failed write', 'local wins', 'remote wins', 'revoked']) {
        test('shared settings during staged publication with $change', () async {
          final vault = _PendingSettingsWrite();
          final (alice, _, phone, _, _, advance) = await linkedPair(aliceVault: vault);
          await alice.setShareSettings(true);
          final me = alice.identity!;
          final before = me.connectivity;
          final previous = before.settingsChangedAt!;
          final when = previous.add(const Duration(seconds: 1));
          final peer = phone.identity!.deviceId;
          final envelope = await historyEnvelope(
            phone, me.deviceId, 'settings-staged', {
              'type': 'settings',
              'at': when.toIso8601String(),
              'values': {'autoDownloadPreset': 'low'},
            },
          );
          Future<void> deliver() => alice.processEnvelopesForTesting(
            [envelope], failOnProcessingError: true,
          );
          final received = deliver();
          Future<void>? concurrent;
          try {
            final staged = await vault.entered.future.timeout(const Duration(seconds: 10));
            expect(staged.identity!.connectivity.autoDownloadPreset, AutoDownloadPreset.low);
            expect(alice.identity!.connectivity.settingsChangedAt, previous);
            expect(alice.identity!.connectivity.settingsClocks, before.settingsClocks);
            expect(alice.identity!.connectivity.autoDownloadPreset, before.autoDownloadPreset);
            expect((await vault.load()).identity!.connectivity.settingsChangedAt, previous);
            switch (change) {
              case 'failed write':
                vault.failPublication = true;
              case 'revoked':
                concurrent = alice.revokeAccountDevice(peer);
                await _waitForIroh(() => alice.accountDevices!.deviceFor(peer) == null);
              default:
                if (change == 'local wins') advance(const Duration(seconds: 2));
                concurrent = alice.updateStorageReserveEnabled(false);
                expect(alice.identity!.connectivity.storageReserveEnabled, isFalse);
            }
          } finally {
            vault.release.complete();
          }
          if (change == 'failed write') {
            await expectLater(received, throwsStateError);
            expect(alice.identity!.connectivity.settingsClocks, before.settingsClocks);
            expect((await vault.load()).identity!.connectivity.settingsChangedAt, previous);
            expect(alice.lastSharedSettingsNoticeForTesting, isNull);
            await deliver();
          } else {
            await received;
            await concurrent;
          }
          await alice.flushPendingChanges();
          final remote = change == 'failed write' || change == 'remote wins';
          for (final settings in [
            alice.identity!.connectivity,
            (await vault.load()).identity!.connectivity,
          ]) {
            expect(settings.autoDownloadPreset,
                remote ? AutoDownloadPreset.low : before.autoDownloadPreset);
            if (remote) {
              expect(settings.settingsChangedAt, when);
              expect(settings.settingsClocks['autoDownloadPreset'],
                  '${when.millisecondsSinceEpoch}|$peer');
            }
            if (change.endsWith('wins')) expect(settings.storageReserveEnabled, isFalse);
          }
          expect(alice.lastSharedSettingsNoticeForTesting != null, remote);
        });
      }

      test('shared settings require continuous consent across decryption', () async {
        final (alice, _, phone, _, _, _) = await linkedPair();
        await alice.setShareSettings(true);
        final me = alice.identity!;
        alice.afterOwnSyncDecryptionForTesting = (type) async {
          if (type != 'settings') return;
          alice.afterOwnSyncDecryptionForTesting = null;
          await alice.setShareSettings(false);
          await alice.setShareSettings(true);
        };
        final edit = await historyEnvelope(
          phone, me.deviceId, 'stale-settings-consent', {
            'type': 'settings',
            'at': me.connectivity.settingsChangedAt!
                .add(const Duration(minutes: 1)).toIso8601String(),
            'values': {'autoDownloadPreset': 'low'},
          },
        );
        await alice.processEnvelopesForTesting([edit], failOnProcessingError: true);
        expect(alice.afterOwnSyncDecryptionForTesting, isNull);
        expect(alice.identity!.connectivity.sharesOwnDeviceSettings, isTrue);
        expect(alice.identity!.connectivity.autoDownloadPreset, me.connectivity.autoDownloadPreset);
        expect(alice.lastSharedSettingsNoticeForTesting, isNull);
      });

      test('settings dispatch retires notice after revoke during save', () async {
        final vault = _HeldSettingsWrite();
        final (alice, _, phone, _, _, _) = await linkedPair(aliceVault: vault);
        await alice.setShareSettings(true);
        final sender = phone.identity!.deviceId;
        final me = alice.identity!;
        final stamp = me.connectivity.settingsChangedAt!;
        final dispatched = syncDispatch(alice, 'settings');
        final pending = phone.sendAccountSyncBatchForTesting(me.deviceId, [
          {
            'type': 'settings',
            'at': stamp.add(const Duration(seconds: 1)).toIso8601String(),
            'values': {'autoDownloadPreset': 'low'},
          },
          {'type': 'reach', 'heard': {'settings-done': 1}},
        ]);
        late final Future<void> revoked;
        try {
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            return vault.written.isCompleted;
          }, reason: 'settings were not written');
          // Bytes have been committed, but the caller has not yet been
          // notified. Revoke now and let the next save follow publication.
          expect((await vault.load()).identity!.connectivity.autoDownloadPreset,
              AutoDownloadPreset.low);
          expect(alice.identity!.connectivity.autoDownloadPreset, me.connectivity.autoDownloadPreset);
          revoked = alice.revokeAccountDevice(sender);
          await _waitForIroh(() => alice.accountDevices!.deviceFor(sender) == null);
        } finally {
          vault.release.complete();
        }
        await pending;
        await revoked;
        expect(alice.identity!.connectivity.autoDownloadPreset, AutoDownloadPreset.low);
        expect((await vault.load()).identity!.connectivity.autoDownloadPreset,
            AutoDownloadPreset.low);
        expect(alice.accountDevices!.deviceFor(sender), isNull);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return dispatched.isCompleted;
        }, reason: 'dispatch after held write did not finish');
        expect(alice.ownReachForTesting(sender)?['settings-done'], isNull);
        expect(alice.lastSharedSettingsNoticeForTesting, isNull);
      });

      test('syncing Manual for paid data preserves device-local limits', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        await alice.setShareSettings(true);
        await phone.setShareSettings(true);
        final local = AutomaticDownloads.desktop.withLimit(
          DownloadCategory.video, 654321, group: false,
        );
        await phone.updateAutomaticDownloads(local);
        for (final preset in [AutoDownloadPreset.custom, AutoDownloadPreset.medium]) {
          if (preset == AutoDownloadPreset.medium) {
            await phone.updateAutomaticDownloads(local.withEnabled(false));
          }
          final before = phone.identity!.connectivity.automaticDownloads!.toJson();
          advance(const Duration(minutes: 1));
          await alice.updateGlobalConnectivity(
            alice.identity!.connectivity.copyWith(autoDownloadPreset: preset),
          );
          await _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            return phone.identity!.connectivity.autoDownloadPreset == preset;
          });
          expect(phone.identity!.connectivity.automaticDownloads!.toJson(), before);
        }
      });

      test('settings are shared only between devices that opt in, the newest '
          'change winning', () async {
        final (alice, bob, phone, _, _, advance) = await linkedPair();
        expect(bob, isNotNull);
        AutoDownloadPreset presetOf(MessengerController c) =>
            c.identity!.connectivity.autoDownloadPreset;
        Future<void> settle(bool Function() done, String why) =>
            _waitForIroh(() {
              unawaited(alice.pollNow());
              unawaited(phone.pollNow());
              return done();
            }, reason: why);
        // Alice shares, the phone does not: nothing changes there.
        await alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(
            shareSettings: true,
            autoDownloadPreset: AutoDownloadPreset.low,
          ),
        );
        for (var i = 0; i < 10; i++) {
          await alice.pollNow();
          await phone.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(presetOf(phone), AutoDownloadPreset.medium);
        // The phone opts in, then a later change on the laptop arrives.
        await phone.updateGlobalConnectivity(
          phone.identity!.connectivity.copyWith(shareSettings: true),
        );
        advance(const Duration(minutes: 1));
        await alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.high,
          ),
        );
        await settle(
          () => presetOf(phone) == AutoDownloadPreset.high,
          'the phone did not take the change',
        );
        // The dedicated toggles are shared too, and the user is told.
        advance(const Duration(minutes: 1));
        await alice.updateStorageReserveEnabled(false);
        await settle(
          () => !phone.identity!.connectivity.storageReserveEnabled,
          'the phone did not take the storage reserve',
        );
        expect(
          phone.lastSharedSettingsNoticeForTesting,
          contains('Settings were changed'),
        );
        advance(const Duration(minutes: 1));
        await alice.updateIrohTransferLimitEnabled(false);
        await settle(
          () => !phone.identity!.connectivity.irohTransferLimitEnabled,
          'the phone did not take the Iroh limit',
        );
        // And back, from the phone.
        advance(const Duration(minutes: 1));
        await phone.updateGlobalConnectivity(
          phone.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.low,
          ),
        );
        await settle(
          () => presetOf(alice) == AutoDownloadPreset.low,
          'the laptop did not take the change',
        );
        // A change older than the last one is ignored.
        final aliceId = alice.identity!.deviceId;
        await phone.sendAccountSyncForTesting(aliceId, {
          'type': 'settings',
          'at': DateTime.utc(2020).toIso8601String(),
          'values': {'autoDownloadPreset': 'high'},
        });
        for (var i = 0; i < 10; i++) {
          await alice.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(presetOf(alice), AutoDownloadPreset.low);
      });

      test(
        'shared settings settle equal-time edits and survive a restart',
        () async {
          final folder = await Directory.systemTemp.createTemp(
            'conest-settings-',
          );
          VaultStore disk() => VaultStore(
            vaultFileProvider: () async => File('${folder.path}/vault'),
            keyProvider: FileVaultKeyProvider(
              fileProvider: () async => File('${folder.path}/key'),
            ),
          );
          final vault = disk();
          final reopened = disk();
          addTearDown(() async {
            await vault.closeGroupHistory();
            await reopened.closeGroupHistory();
            await folder.delete(recursive: true);
          });
          var stopped = false;
          final (alice, _, phone, network, relay, advance) = await linkedPair(
            aliceVault: vault,
            aliceStopped: () => stopped,
          );
          final a = alice.identity!;
          final p = phone.identity!;
          await alice.setShareSettings(true);
          await phone.setShareSettings(true);
          advance(const Duration(seconds: 5));
          final unshared = a.connectivity.energyBudget;
          network.blockedPairs
            ..add((a.irohEndpointId!, p.irohEndpointId!))
            ..add((p.irohEndpointId!, a.irohEndpointId!));
          relay.shouldFailStore = (_, _, _, _, envelope) =>
              envelope.recipientDeviceId == a.deviceId ||
              envelope.recipientDeviceId == p.deviceId;
          Future<void> change(
            MessengerController c,
            AutoDownloadPreset value,
          ) => c.updateGlobalConnectivity(
            c.identity!.connectivity.copyWith(autoDownloadPreset: value),
          );
          await change(alice, AutoDownloadPreset.low);
          await change(phone, AutoDownloadPreset.high);
          final stamp = alice.identity!.connectivity.settingsChangedAt!;
          expect(phone.identity!.connectivity.settingsChangedAt, stamp);
          final aliceWins = a.deviceId.compareTo(p.deviceId) > 0;
          final winner = aliceWins
              ? AutoDownloadPreset.low
              : AutoDownloadPreset.high;
          relay.shouldFailStore = null;
          network.blockedPairs.clear();
          Map<String, Object> event(AutoDownloadPreset preset, DateTime at) => {
            'type': 'settings',
            'at': at.toIso8601String(),
            'values': {'autoDownloadPreset': preset.name},
          };
          await phone.sendAccountSyncForTesting(
            a.deviceId,
            event(AutoDownloadPreset.high, stamp),
          );
          await alice.sendAccountSyncForTesting(
            p.deviceId,
            event(AutoDownloadPreset.low, stamp),
          );
          Future<void> settle(
            MessengerController receiver,
            bool Function() done,
          ) => _waitForIroh(
            () {
              unawaited(receiver.pollNow());
              unawaited(phone.pollNow());
              return done();
            },
            reason: 'replicas did not converge',
            timeout: const Duration(seconds: 5),
          );
          await settle(
            alice,
            () =>
                alice.identity!.connectivity.autoDownloadPreset == winner &&
                phone.identity!.connectivity.autoDownloadPreset == winner,
          );
          await alice.pollNow();
          await alice.flushPendingChanges();
          alice.dispose();
          stopped = true;
          await alice.flushPendingChanges();
          await vault.closeGroupHistory();
          final again = await _createController(
            relayClient: relay,
            displayName: 'Alice',
            vaultStore: reopened,
            createIdentity: false,
            transportRegistryFactory: network.registry,
          );
          addTearDown(() async {
            await again.pollNow();
            again.dispose();
            await again.flushPendingChanges();
          });
          expect(again.identity!.connectivity.autoDownloadPreset, winner);
          final before = again.identity!.connectivity
              .toJson()['settingsClocks'];
          expect(
            before,
            containsPair(
              'autoDownloadPreset',
              '${stamp.millisecondsSinceEpoch}|${aliceWins ? a.deviceId : p.deviceId}',
            ),
          );
          await phone.sendAccountSyncForTesting(
            a.deviceId,
            event(
              AutoDownloadPreset.medium,
              stamp.subtract(const Duration(seconds: 1)),
            ),
          );
          await phone.sendAccountSyncForTesting(a.deviceId, {
            'type': 'settings',
            'at': stamp.add(const Duration(seconds: 1)).toIso8601String(),
            'values': {'storageReserveEnabled': false, 'energyBudget': 'saver'},
          });
          await settle(
            again,
            () => !again.identity!.connectivity.storageReserveEnabled,
          );
          expect(again.identity!.connectivity.autoDownloadPreset, winner);
          await phone.sendAccountSyncForTesting(a.deviceId, {
            'type': 'settings',
            'at': stamp
                .add(const Duration(milliseconds: 500))
                .toIso8601String(),
            'values': {
              'irohTransferLimitEnabled': false,
              'storageReserveEnabled': true,
            },
          });
          await settle(
            again,
            () => !again.identity!.connectivity.irohTransferLimitEnabled,
          );
          expect(again.identity!.connectivity.storageReserveEnabled, isFalse);
          expect(
            again.identity!.connectivity.settingsChangedAt,
            stamp.add(const Duration(seconds: 1)),
          );
          expect(again.identity!.connectivity.energyBudget, unshared);
        },
      );

      test('shared settings advance after restart with a slow clock', () async {
        final folder = _tempDirRemovedAfterTest('conest-settings-clock-');
        VaultStore disk() => VaultStore(
          vaultFileProvider: () async => File('${folder.path}/vault'),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File('${folder.path}/key'),
          ),
        );
        final vault = disk();
        addTearDown(vault.closeGroupHistory);
        var stopped = false;
        final (alice, _, phone, network, relay, advance) = await linkedPair(
          aliceVault: vault,
          aliceStopped: () => stopped,
        );
        final me = alice.identity!.deviceId;
        final peer = phone.identity!.deviceId;
        await alice.setShareSettings(true);
        var now = alice.identity!.connectivity.settingsChangedAt!;
        final edge = now.add(const Duration(minutes: 5));
        const tick = Duration(milliseconds: 1);
        Map<String, Object> edit(DateTime at, bool enabled) => {
          'type': 'settings',
          'at': at.toIso8601String(),
          'values': {'storageReserveEnabled': enabled},
        };
        Future<void> send(
          MessengerController receiver,
          String tag,
          List<Map<String, Object>> edits,
        ) async {
          await phone.sendAccountSyncBatchForTesting(me, [
            ...edits,
            {
              'type': 'reach',
              'heard': {tag: 1},
            },
          ]);
          await _waitForIroh(() {
            unawaited(receiver.pollNow());
            return receiver.ownReachForTesting(peer)?[tag] == 1;
          }, reason: 'missing control after $tag');
        }

        await send(alice, 'boundary', [
          edit(edge, false),
          edit(edge.add(tick), true),
        ]);
        expect(alice.identity!.connectivity.storageReserveEnabled, isFalse);
        expect(alice.identity!.connectivity.settingsChangedAt, edge);
        await alice.updateIrohTransferLimitEnabled(false);
        final first = edge.add(tick);
        expect(alice.identity!.connectivity.settingsChangedAt, first);
        await alice.flushPendingChanges();
        alice.dispose();
        stopped = true;
        await alice.flushPendingChanges();
        await vault.closeGroupHistory();

        final reopened = disk();
        addTearDown(reopened.closeGroupHistory);
        final again = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          vaultStore: reopened,
          createIdentity: false,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(() async {
          await again.pollNow();
          again.dispose();
          await again.flushPendingChanges();
        });
        expect(again.identity!.connectivity.settingsChangedAt, first);
        // The phone's clock advances while the laptop still reads five
        // minutes behind its last accepted edit.
        advance(const Duration(seconds: 1));
        await phone.setShareSettings(true);
        await again.updateStorageReserveEnabled(true);
        final second = first.add(tick);
        expect(again.identity!.connectivity.settingsChangedAt, second);
        final revision = '${second.millisecondsSinceEpoch}|$me';
        expect(again.identity!.connectivity.settingsClocks, {
          'storageReserveEnabled': revision,
          'irohTransferLimitEnabled': revision,
          'autoDownloadPreset': revision,
        });
        await _waitForIroh(() {
          unawaited(phone.pollNow());
          return phone.identity!.connectivity.settingsChangedAt == second;
        }, reason: 'the second edit did not reach the phone');
        expect(phone.identity!.connectivity.irohTransferLimitEnabled, isFalse);
        expect(
          phone.identity!.connectivity.settingsClocks,
          again.identity!.connectivity.settingsClocks,
        );
        await send(again, 'slow', [edit(edge, false)]);
        expect(again.identity!.connectivity.storageReserveEnabled, isTrue);
        now = second;
        await send(again, 'caught-up', [edit(first, false)]);
        expect(again.identity!.connectivity.storageReserveEnabled, isTrue);
        expect(again.identity!.connectivity.settingsChangedAt, second);
      });

      test(
        'shared settings ignore unmatched or invalid future clocks',
        () async {
          final vault = _MemoryVaultStore();
          final now = DateTime.utc(2026, 12, 1);
          final alice = await _createController(
            relayClient: _FakeRelayClient(),
            displayName: 'Alice',
            vaultStore: vault,
            nowProvider: () => now,
          );
          addTearDown(alice.dispose);
          final me = alice.identity!;
          final future = now.add(const Duration(hours: 1));
          final millis = future.millisecondsSinceEpoch;
          final last = DateTime.fromMillisecondsSinceEpoch(
            8640000000000000,
            isUtc: true,
          );
          for (final (stamp, clocks) in <(DateTime, Map<String, String>)>[
            (future, {}),
            (future, {'autoDownloadPreset': '${millis - 1}|${me.deviceId}'}),
            (future, {'irohTransferLimitEnabled': '0$millis|${me.deviceId}'}),
            (future, {'storageReserveEnabled': '$millis|'}),
            (future, {'suppressReadReceipts': '$millis|${me.deviceId}'}),
            (
              last,
              {
                'storageReserveEnabled':
                    '${last.millisecondsSinceEpoch}|${me.deviceId}',
              },
            ),
          ]) {
            await alice.flushPendingChanges();
            vault._snapshot = vault._snapshot.copyWith(
              identity: me.copyWith(
                connectivity: me.connectivity.copyWith(
                  shareSettings: true,
                  settingsChangedAt: stamp,
                  settingsClocks: clocks,
                ),
              ),
            );
            await alice.initialize();
            await alice.updateStorageReserveEnabled(false);
            expect(
              alice.identity!.connectivity.settingsChangedAt,
              now,
              reason: '$clocks',
            );
          }
        },
      );

      test(
        'settings sharing respects the saved category on both paths',
        () async {
          final (alice, _, phone, _, _, advance) = await linkedPair();
          await phone.setShareSettings(true);
          final restricted = GlobalConnectivityPreferences.fromJson({
            ...alice.identity!.connectivity.toJson(),
            'shareSettings': true,
            'ownDeviceSync': {
              'mode': 'custom',
              'cats': {'settings': 'off'},
            },
          });
          await alice.updateGlobalConnectivity(restricted);
          final before = alice.identity!.connectivity.settingsChangedAt;
          await alice.updateStorageReserveEnabled(false);
          expect(alice.identity!.connectivity.settingsChangedAt, before);
          advance(const Duration(seconds: 5));
          await phone.updateIrohTransferLimitEnabled(false);
          for (var i = 0; i < 10; i++) {
            await alice.pollNow();
            await phone.pollNow();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(phone.identity!.connectivity.storageReserveEnabled, isTrue);
          expect(alice.identity!.connectivity.irohTransferLimitEnabled, isTrue);
          final enabled = GlobalConnectivityPreferences.fromJson({
            ...alice.identity!.connectivity.toJson(),
            'ownDeviceSync': {
              'mode': 'custom',
              'cats': {'settings': 'all'},
            },
            'shareSettings': false,
          });
          await alice.updateGlobalConnectivity(enabled);
          expect(alice.identity!.connectivity.settingsChangedAt, before);
          advance(const Duration(seconds: 5));
          await alice.setShareSettings(true);
          await _waitForIroh(() {
            unawaited(phone.pollNow());
            return !phone.identity!.connectivity.storageReserveEnabled;
          }, reason: 'restoring both permissions did not resume sharing');
        },
      );

      test('own device confirmation stays private until a durable retry', () async {
        final vault = _DelayedVaultStore();
        final (alice, _, phone, _, _, advance) = await linkedPair(aliceVault: vault);
        await idleHistory(alice, phone);
        final id = phone.identity!.deviceId;
        final local = alice.identity!.deviceId;
        advance(const Duration(days: 8));
        expect(alice.unconfirmedOwnDevices.single.deviceId, id);
        await alice.processEnvelopesForTesting([
          await historyEnvelope(phone, local, 'park-before-confirm', {
            'type': 'reach',
            'heard': {'before-confirm': 1},
          }),
        ], failOnProcessingError: true);
        await alice.flushPendingChanges();
        expect(alice.ownReachForTesting(id)?['before-confirm'], isNull);
        final before = alice.unconfirmedOwnDevices.single.inTouchAt;
        final actual = alice.accountDevices!.deviceFor(id)!;
        final stale = DeviceCert.fromJson({
          ...actual.toJson(),
          'linkedAt': actual.linkedAt.subtract(const Duration(days: 1)).toIso8601String(),
        })!;
        await alice.confirmOwnDevice(id, displayed: stale);
        expect(alice.unconfirmedOwnDevices.single.deviceId, id);
        expect(alice.ownReachForTesting(id)?['before-confirm'], isNull);
        final gate = vault.releaseWrite = Completer<void>();
        final started = vault.writeStarted = Completer<void>();
        final rejected = expectLater(
          alice.confirmOwnDevice(id),
          throwsA(isA<FileSystemException>()),
        );
        bool? held;
        try {
          await started.future.timeout(const Duration(seconds: 5));
          held = alice.unconfirmedOwnDevices.any((c) => c.deviceId == id);
        } finally {
          gate.completeError(const FileSystemException('device confirmation interrupted'));
          await rejected;
        }
        expect(held, isTrue);
        expect(alice.unconfirmedOwnDevices.single.deviceId, id);
        expect(alice.ownReachForTesting(id)?['before-confirm'], isNull);
        await alice.flushPendingChanges();
        final saved = (await vault.load()).contacts.singleWhere((c) => c.deviceId == id);
        expect(saved.inTouchAt, before);
        await alice.confirmOwnDevice(id, displayed: actual);
        expect(alice.unconfirmedOwnDevices, isEmpty);
        expect(alice.ownReachForTesting(id)?['before-confirm'], 1);
        await alice.flushPendingChanges();
        await alice.initialize();
        expect(alice.unconfirmedOwnDevices, isEmpty);
      });

      test('shared settings retry preserves local fields after a newer sibling edit', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, phone, network, relay, advance) = await linkedPair(
          aliceVault: vault,
        );
        await idleHistory(alice, phone);
        final self = alice.identity!;
        final peer = phone.identity!;
        final id = peer.deviceId;
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
        await alice.setShareSettings(true);
        advance(const Duration(seconds: 5));
        await alice.updateStorageReserveEnabled(false);
        final original = alice.identity!.connectivity;
        final stamp = original.settingsChangedAt!;
        PendingAckDelivery queued(Iterable<PendingAckDelivery> pending) =>
            pending.singleWhere((e) =>
                e.targetDeviceId == id &&
                e.kind == PendingAckKind.accountSync &&
                (e.payload?.plaintext.contains('"type":"settings"') ?? false));
        final before = queued(alice.pendingAckDeliveries);
        final newer = stamp.add(const Duration(seconds: 1));
        await alice.processEnvelopesForTesting([
          await historyEnvelope(phone, self.deviceId, 'settings-offline-edit', {
            'type': 'settings',
            'at': newer.toIso8601String(),
            'values': {
              // This field changed writer but not value.
              'autoDownloadPreset': original.autoDownloadPreset.name,
              'irohTransferLimitEnabled': !original.irohTransferLimitEnabled,
            },
          }, sentAt: newer),
        ], failOnProcessingError: true);
        expect(alice.identity!.connectivity.settingsChangedAt, newer);
        expect(queued(alice.pendingAckDeliveries).payload!.plaintext, before.payload!.plaintext);
        await alice.flushPendingChanges();
        vault._snapshot = VaultSnapshot.fromJson(vault._snapshot.toJson());
        await alice.initialize();
        network.blockedPairs.add((self.irohEndpointId!, peer.irohEndpointId!));
        relay.shouldFailStore = (_, _, _, target, _) => target == id;
        final attempted = <Map<String, dynamic>>[];
        alice.onOwnSyncRetrySendForTesting = (event) {
          if (event?['type'] == 'settings') attempted.add(event!);
        };
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await alice.retryPendingAckDeliveriesForTesting();
        await _waitForIroh(() => attempted.isNotEmpty);
        await alice.flushPendingChanges();
        final expected = {
          'type': 'settings',
          'at': stamp.toIso8601String(),
          'values': {'storageReserveEnabled': false},
        };
        for (final event in attempted) {
          expect(event, expected);
        }
        // A failed handoff keeps the narrower intent and its original age.
        final after = queued((await vault.load()).pendingAckDeliveries);
        expect(after.acknowledgedMessageId, isNot(before.acknowledgedMessageId));
        expect(after.payload!.createdAt, before.payload!.createdAt);
        expect(after.attempts, greaterThan(0));
        expect(jsonDecode(after.payload!.plaintext)['events'], [expected]);
        expect(alice.identity!.connectivity.settingsChangedAt, newer);
        await alice.setShareSettings(false);
        expect(alice.queuedSyncForTesting('settings', id), 0);
      });

      test('long offline confirmation refreshes only current local settings', () async {
        final vault = _MemoryVaultStore();
        final (alice, _, phone, network, relay, advance) = await linkedPair(
          aliceVault: vault,
        );
        await idleHistory(alice, phone);
        final self = alice.identity!;
        final peer = phone.identity!;
        final id = peer.deviceId;
        network.blockedPairs.addAll([
          (self.irohEndpointId!, peer.irohEndpointId!),
          (peer.irohEndpointId!, self.irohEndpointId!),
        ]);
        relay.shouldFailStore = (_, _, _, target, _) =>
            target == self.deviceId || target == id;
        await phone.setShareSettings(true);
        advance(const Duration(days: 8));
        await alice.setShareSettings(true);
        await alice.updateStorageReserveEnabled(false);
        final stamp = alice.identity!.connectivity.settingsChangedAt!;
        expect(alice.queuedSyncForTesting('settings', id), 1);
        await alice.flushPendingChanges();
        advance(const Duration(days: 15));
        await alice.initialize();
        expect(alice.unconfirmedOwnDevices.single.deviceId, id);
        // A more recent sibling edit is parked until the same confirmation.
        // Never attribute that value to this installation in a retry.
        final other = stamp.add(const Duration(seconds: 1));
        await alice.processEnvelopesForTesting([
          await historyEnvelope(phone, self.deviceId, 'settings-return', {
            'type': 'settings',
            'at': other.toIso8601String(),
            'values': {'autoDownloadPreset': 'low'},
          }, sentAt: other),
        ], failOnProcessingError: true);
        expect(alice.identity!.connectivity.settingsChangedAt, stamp);
        await alice.confirmOwnDevice(id);
        await alice.retryPendingAckDeliveriesForTesting();
        await alice.flushPendingChanges();
        expect(alice.identity!.connectivity.settingsChangedAt, other);
        await _waitForIroh(() => alice.queuedSyncForTesting('settings', id) == 1,
            reason: 'missing fresh settings after confirmation');
        final queued = alice.queuedSyncEventsForTesting('settings', id);
        expect(queued, hasLength(1));
        final settings = queued.single;
        expect(settings['at'], stamp.toIso8601String());
        expect(settings['values'], {
          'storageReserveEnabled': false,
          'irohTransferLimitEnabled': self.connectivity.irohTransferLimitEnabled,
        });
        await phone.confirmOwnDevice(self.deviceId);
        await phone.processEnvelopesForTesting([
          await historyEnvelope(alice, id, 'settings-refresh', settings),
        ], failOnProcessingError: true);
        expect(phone.identity!.connectivity.storageReserveEnabled, isFalse);
        expect(phone.identity!.connectivity.settingsChangedAt, stamp);
        await alice.setShareSettings(false);
        expect(alice.queuedSyncForTesting('settings', id), 0);
      });

      test('turning sharing off withdraws a queued settings bundle', () async {
        final (alice, _, phone, _, _, advance) = await linkedPair();
        final device = phone.identity!.deviceId;
        advance(const Duration(days: 8));
        expect(alice.unconfirmedOwnDevices.single.deviceId, device);
        await alice.setShareSettings(true);
        expect(alice.queuedSyncForTesting('settings', device), 1);
        await alice.setShareSettings(false);
        expect(alice.queuedSyncForTesting('settings', device), 0);
        await alice.confirmOwnDevice(device);
        expect(alice.queuedSyncForTesting('settings', device), 0);
      });
    });

    test('groups show on the account\'s other devices through the one that '
        'is a member, both ways', () async {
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      final before = await alice.createGroup(
        title: 'Before',
        members: [alice.contacts.single],
      );
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      Future<void> settle(bool Function() done, String reason) =>
          _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            return done();
          }, reason: reason);
      await settle(
        () => phone.linkState == LinkState.linked,
        'the phone was not linked',
      );
      final aliceId = alice.identity!.deviceId;
      // A group from before the link comes with it.
      final mirrored = phone.groups.firstWhere(
        (g) => g.groupId == before.groupId,
      );
      expect(mirrored.mirroredVia, aliceId);
      expect(phone.isActiveInGroup(mirrored), isTrue);
      // One made later follows.
      final later = await alice.createGroup(
        title: 'Later',
        members: [alice.contacts.firstWhere((c) => c.alias == 'Bob')],
      );
      await settle(
        () => phone.groups.any((g) => g.groupId == later.groupId),
        'the later group did not reach the phone',
      );
      await settle(
        () => bob.groups.any((g) => g.groupId == later.groupId),
        'Bob was not added',
      );
      // Bob writes: the phone shows it, from Bob.
      await bob.sendGroupMessage(groupId: later.groupId, body: 'from Bob');
      await settle(
        () => phone
            .messagesForGroup(later.groupId)
            .any((m) => m.body == 'from Bob'),
        'the phone did not show Bob\'s message',
      );
      final fromBob = phone
          .messagesForGroup(later.groupId)
          .singleWhere((m) => m.body == 'from Bob');
      expect(fromBob.outbound, isFalse);
      expect(fromBob.senderDeviceId, bob.identity!.deviceId);
      expect(fromBob.route, MessageRoute.viaOwnDevice);
      // Reading it on the phone tells Bob nothing from the phone (it is
      // not in the group).
      final phoneId = phone.identity!.deviceId;
      await phone.markGroupReadThroughMessage(later.groupId, fromBob);
      for (var i = 0; i < 5; i++) {
        await phone.pollNow();
        await bob.pollNow();
      }
      expect(
        [...network.envelopes, ...relay.storedEnvelopes].where(
          (e) =>
              e.senderDeviceId == phoneId &&
              e.recipientDeviceId == bob.identity!.deviceId &&
              e.conversationId == later.groupId,
        ),
        isEmpty,
      );
      // A change to it (a reaction) follows too.
      await bob.toggleGroupReaction(
        groupId: later.groupId,
        messageId: fromBob.id,
        emoji: '👍',
      );
      await settle(
        () =>
            phone
                .messagesForGroup(later.groupId)
                .singleWhere((m) => m.id == fromBob.id)
                .reactions['👍']
                ?.isNotEmpty ??
            false,
        'the reaction did not reach the phone',
      );
      // The phone writes: it goes out through the laptop, as Alice.
      await phone.sendGroupMessage(groupId: later.groupId, body: 'from phone');
      await settle(
        () => bob
            .messagesForGroup(later.groupId)
            .any((m) => m.body == 'from phone'),
        'Bob did not get the phone\'s message',
      );
      final onBob = bob
          .messagesForGroup(later.groupId)
          .singleWhere((m) => m.body == 'from phone');
      expect(onBob.senderDeviceId, aliceId);
      final onPhone = phone
          .messagesForGroup(later.groupId)
          .where((m) => m.body == 'from phone');
      expect(onPhone, hasLength(1));
      await settle(
        () => onPhoneState(phone, later.groupId) != DeliveryState.pending,
        'the phone\'s copy did not learn its state',
      );
      // A member cannot change (or freeze) the group on a device that only
      // shows it: a leave sent straight to the phone is not followed.
      final shown = phone.groups.singleWhere((g) => g.groupId == later.groupId);
      final bobCrypto = CryptoService(identityProvider: () => bob.identity!);
      final leave = await bobCrypto.encryptPayloadEnvelope(
        kind: 'group_leave',
        messageId: 'forged-leave',
        conversationId: later.groupId,
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: bob.identity!.deviceId,
        recipientDeviceId: phoneId,
        contact: bob.contactByDeviceId(phoneId)!,
        plaintext: jsonEncode({
          'groupId': later.groupId,
          'membershipVersion': 1 << 52,
        }),
      );
      network.inject(phone.identity!, bob.identity!.irohEndpointId!, leave);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final after = phone.groups.singleWhere((g) => g.groupId == later.groupId);
      expect(after.membershipVersion, shown.membershipVersion);
      expect(after.hasActiveMember(bob.identity!.deviceId), isTrue);
    });

    test('group content goes only to own devices shown the group', () async {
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      final phoneId = phone.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked &&
            bob.contactByDeviceId(phoneId)?.canSendOutbound == true;
      }, reason: 'linked, and Bob knows the phone');
      // The phone is a member itself here: it gets the group from Bob.
      final group = await bob.createGroup(
        title: 'Both of Alice',
        members: [
          bob.contactByDeviceId(alice.identity!.deviceId)!,
          bob.contactByDeviceId(phoneId)!,
        ],
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.groups.any((g) => g.groupId == group.groupId);
      }, reason: 'Alice in the group');
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        return phone.groups.any((g) => g.groupId == group.groupId);
      }, reason: 'the phone in the group');
      // A device that is a member itself does not post through Alice.
      await phone.postThroughGatewayForTesting(
        group.groupId,
        alice.identity!.deviceId,
        'as Alice, from a member',
      );
      for (var i = 0; i < 10; i++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        bob
            .messagesForGroup(group.groupId)
            .where((m) => m.body == 'as Alice, from a member'),
        isEmpty,
      );
      // The phone is away from here on: what is meant for it waits.
      final phoneIroh = phone.identity!.irohEndpointId!;
      for (final other in [alice, bob]) {
        network.blockedPairs
          ..add((other.identity!.irohEndpointId!, phoneIroh))
          ..add((phoneIroh, other.identity!.irohEndpointId!));
      }
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.recipientDeviceId == phoneId;
      Future<void> bobWrites(String body) async {
        await bob.sendGroupMessage(groupId: group.groupId, body: body);
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return alice
              .messagesForGroup(group.groupId)
              .any((m) => m.body == body);
        }, reason: 'Alice got "$body"');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      await bobWrites('to members');
      expect(alice.queuedSyncForTesting('group_message', phoneId), 0);
      expect(alice.queuedSyncForTesting('group_state', phoneId), 0);
      // Removed from the group: nothing of it through Alice either.
      await bob.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: phoneId,
      );
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        return alice.groups
            .singleWhere((g) => g.groupId == group.groupId)
            .removedDeviceIds
            .contains(phoneId);
      }, reason: 'Alice saw the phone removed');
      await bobWrites('after the removal');
      expect(alice.queuedSyncForTesting('group_message', phoneId), 0);
      expect(alice.queuedSyncForTesting('group_state', phoneId), 0);
    });

    test('a device linked later catches up: each chat\'s recent history, '
        'page by page, already read', () async {
      final saved = MessengerController.historyPageMessages;
      MessengerController.historyPageMessages = 2;
      addTearDown(() => MessengerController.historyPageMessages = saved);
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      final aliceId = alice.identity!.deviceId;
      Future<void> settle(bool Function() done, String reason) =>
          _waitForIroh(() {
            unawaited(alice.pollNow());
            unawaited(phone.pollNow());
            unawaited(bob.pollNow());
            return done();
          }, reason: reason);
      for (var i = 0; i < 3; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'a$i');
        await bob.sendMessage(contact: bob.contacts.single, body: 'b$i');
      }
      await settle(
        () =>
            alice
                .messagesFor(bobId)
                .where((m) => m.body.startsWith('b'))
                .length ==
            3,
        'Alice did not get Bob\'s',
      );
      await alice.sendMessage(
        contact: alice.savedMessagesContact!,
        body: 'kept for myself',
      );
      final group = await alice.createGroup(
        title: 'Old group',
        members: [alice.contacts.single],
      );
      await settle(() => bob.groups.isNotEmpty, 'Bob was not added');
      await alice.sendGroupMessage(groupId: group.groupId, body: 'g0');
      await bob.sendGroupMessage(groupId: group.groupId, body: 'g1');
      await settle(
        () => alice.messagesForGroup(group.groupId).length >= 2,
        'the group messages did not arrive',
      );
      await alice.markConversationRead(bobId);

      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await settle(
        () =>
            phone.messagesFor(bobId).length >= 6 &&
            phone
                .messagesFor(phone.identity!.deviceId)
                .any((m) => m.body == 'kept for myself') &&
            phone.messagesForGroup(group.groupId).length >= 2,
        'the history did not come',
      );
      final withBob = phone.messagesFor(bobId);
      expect(withBob.map((m) => m.body).toSet(), {
        'a0',
        'a1',
        'a2',
        'b0',
        'b1',
        'b2',
      });
      expect(withBob.where((m) => m.outbound).map((m) => m.body).toSet(), {
        'a0',
        'a1',
        'a2',
      });
      expect(phone.unreadCountFor(bobId), 0);
      expect(phone.unreadGroupCountFor(group.groupId), 0);
      expect(aliceId, isNotEmpty);
    });

    test('a device linked later sees the files of old chats with their '
        'details, and fetches one when the user accepts', () async {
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      final bobId = bob.identity!.deviceId;
      final bytes = Uint8List.fromList(
        List<int>.generate(150 * 1024, (i) => (i * 7) & 0xff),
      );
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: bytes,
        fileName: 'old_photo.bin',
      );
      String? sentId;
      await _waitForIroh(
        () {
          unawaited(bob.pollNow());
          unawaited(alice.pollNow());
          sentId = alice
              .messagesFor(bobId)
              .where((m) => m.attachment?.fileName == 'old_photo.bin')
              .firstOrNull
              ?.attachment
              ?.id;
          return sentId != null && alice.attachmentAvailableLocally(sentId!);
        },
        reason: 'the file was not sent',
        timeout: const Duration(seconds: 30),
      );
      await alice.sendAttachment(
        contact: alice.savedMessagesContact!,
        bytes: bytes,
        fileName: 'saved_note.bin',
      );
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      ChatMessage? old;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        unawaited(bob.pollNow());
        old = phone
            .messagesFor(bobId)
            .where((m) => m.attachment?.fileName == 'old_photo.bin')
            .firstOrNull;
        return old != null &&
            phone
                .messagesFor(phone.identity!.deviceId)
                .any((m) => m.attachment?.fileName == 'saved_note.bin');
      }, reason: 'the files did not show in the history');
      final id = old!.attachment!.id;
      // Details only: nothing is fetched until the user says so.
      expect(phone.attachmentAvailableLocally(id), isFalse);
      expect(phone.attachmentAwaitingAcceptance(id), isTrue);
      await phone.acceptIncomingAttachment(id);
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(phone.pollNow());
          return phone.attachmentAvailableLocally(id);
        },
        reason: 'the accepted file did not come',
        timeout: const Duration(seconds: 30),
      );
      expect(
        await File((await phone.attachmentCachePathFor(id))!).readAsBytes(),
        bytes,
      );
    });

    test('history pages one device serves another are limited', () async {
      final pages = MessengerController.historyPagesPerHour;
      final size = MessengerController.historyPageMessages;
      MessengerController.historyPagesPerHour = 1;
      MessengerController.historyPageMessages = 2;
      addTearDown(() {
        MessengerController.historyPagesPerHour = pages;
        MessengerController.historyPageMessages = size;
      });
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      for (var i = 0; i < 4; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'a$i');
        await alice.sendMessage(
          contact: alice.savedMessagesContact!,
          body: 's$i',
        );
      }
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      int imported() =>
          phone.messagesFor(bob.identity!.deviceId).length +
          phone.messagesFor(phone.identity!.deviceId).length;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return imported() > 0;
      }, reason: 'no history came');
      for (var i = 0; i < 10; i++) {
        await alice.pollNow();
        await phone.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // One page of two, in this hour.
      expect(imported(), 2);
    });

    test('history goes on past a message too large for any page', () async {
      final size = MessengerController.historyPageMessages;
      MessengerController.historyPageMessages = 2;
      addTearDown(() => MessengerController.historyPageMessages = size);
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      final toBob = alice.contacts.single;
      // Newest first: a3, a2 | the large one, a0.
      await alice.sendMessage(contact: toBob, body: 'a0');
      await alice.sendMessage(contact: toBob, body: 'x' * (60 * 1024));
      await alice.sendMessage(contact: toBob, body: 'a2');
      await alice.sendMessage(contact: toBob, body: 'a3');
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      final bobId = bob.identity!.deviceId;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.messagesFor(bobId).any((m) => m.body == 'a0');
      }, reason: 'history stopped at the large message');
      expect(
        phone.messagesFor(bobId).map((m) => m.body),
        containsAll(['a0', 'a2', 'a3']),
      );
    });

    test('history continues after a fresh request following cancellation', () async {
      final size = MessengerController.historyPageMessages;
      MessengerController.historyPageMessages = 1;
      addTearDown(() => MessengerController.historyPageMessages = size);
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
      final phone = await make('Phone');
      await _pairControllers(alice, bob);
      for (var i = 0; i < 6; i++) {
        await alice.sendMessage(contact: alice.contacts.single, body: 'h$i');
      }
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      final bobId = bob.identity!.deviceId;
      int got() =>
          phone.messagesFor(bobId).where((m) => m.body.startsWith('h')).length;
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return got() > 0;
      }, reason: 'no history came');
      phone.forgetHistoryAsksForTesting();
      phone.askHistoryForTesting(alice.identity!.deviceId);
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return got() == 6;
      }, reason: 'history stopped after a fresh request');
    });

    test('history not answered in time is asked for again', () async {
      final timeout = MessengerController.historyAskTimeout;
      final pages = MessengerController.historyPagesPerHour;
      MessengerController.historyAskTimeout = const Duration(milliseconds: 200);
      // No device serves pages: nothing comes back in time.
      MessengerController.historyPagesPerHour = 0;
      addTearDown(() {
        MessengerController.historyAskTimeout = timeout;
        MessengerController.historyPagesPerHour = pages;
      });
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
      final phone = await make('Phone');
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () => phone.linkCode != null && alice.linkCode != null,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(phone.pollNow());
        return phone.linkState == LinkState.linked &&
            phone.historyAsksForTesting > 0;
      }, reason: 'linked, and history asked for');
      final asked = phone.historyAsksForTesting;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.historyAsksForTesting, greaterThan(asked));
    });

    test('a device removed on one device is removed on the others', () async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          transportRegistryFactory: network.registry,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final phone = await make('Phone');
      final tablet = await make('Tablet');
      await _pairControllers(alice, bob);
      now = now.add(const Duration(hours: 25));
      Future<void> link(MessengerController device) async {
        final qr = await device.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () =>
              device.linkState == LinkState.compareCode &&
              alice.linkState == LinkState.compareCode,
        );
        await device.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() => device.linkState == LinkState.linked);
        alice.cancelLink();
        device.cancelLink();
      }

      await link(phone);
      await link(tablet);
      final aliceId = alice.identity!.deviceId;
      final phoneId = phone.identity!.deviceId;
      final tabletId = tablet.identity!.deviceId;
      // The phone learns of the tablet from the laptop.
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        return phone.ownDevices.any((d) => d.deviceId == tabletId);
      }, reason: 'the phone did not learn of the tablet');
      expect(
        tablet.ownDevices.map((d) => d.deviceId),
        unorderedEquals([aliceId, phoneId]),
      );

      now = now.add(const Duration(hours: 25));
      await alice.revokeAccountDevice(phoneId);
      expect(alice.ownDevices.map((d) => d.deviceId), [tabletId]);
      await _waitForIroh(() {
        unawaited(tablet.pollNow());
        return tablet.accountDevices!.revoked.containsKey(phoneId);
      }, reason: 'the tablet did not learn the phone was removed');
      expect(tablet.ownDevices.map((d) => d.deviceId), [aliceId]);

      // Nothing the removed phone sends is taken as the account's.
      await phone.sendMessage(
        contact: phone.contacts.single,
        body: 'after removal',
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).every((d) => d.deviceId != phoneId);
      }, reason: 'Bob kept the removed phone');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await alice.pollNow();
      await tablet.pollNow();
      await bob.pollNow();
      final bobId = bob.identity!.deviceId;
      for (final device in [alice, tablet]) {
        expect(
          device.messagesFor(bobId).any((m) => m.body == 'after removal'),
          isFalse,
        );
      }
      expect(
        bob.messagesFor(aliceId).any((m) => m.body == 'after removal'),
        isFalse,
      );
    });

    test('removing a contact removes their other devices', () async {
      final (alice, bob, phone, advance) = await threeDevices();
      advance(const Duration(hours: 25));
      final aliceId = alice.identity!.deviceId;
      final qr = await phone.startLinkAsNewDevice();
      await alice.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            alice.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await alice.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).isNotEmpty;
      });
      final main = bob.contactByDeviceId(aliceId)!;
      final linked = bob.linkedDevicesOf(aliceId).single;
      // A sibling may have paired with the phone first. In its link grant
      // the very same device is a primary contact, with no anchor metadata.
      final alternate = ContactRecord.fromJson(
        linked.toJson()..remove('accountAnchorDeviceId'),
      );
      expect(alternate.deviceId, phone.identity!.deviceId);
      expect(
        bob.mergeLinkedContactsForTesting([alternate], const []),
        [alternate],
      );
      await bob.removeContact(aliceId);
      expect(bob.linkedDevicesOf(aliceId), isEmpty);
      await bob.flushPendingChanges();
      await bob.initialize();
      expect(
        bob.mergeLinkedContactsForTesting([main, alternate], const []),
        isEmpty,
      );
    });

    testWidgets('Settings lists the devices and shows a link code', (
      tester,
    ) async {
      final alice = (await tester.runAsync(
        () => _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
        ),
      ))!;
      addTearDown(alice.dispose);
      await tester.runAsync(() => alice.createAccount(deviceName: 'Laptop'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: alice,
              builder: (context, _) => DevicesPanel(controller: alice),
            ),
          ),
        ),
      );
      expect(find.text('Laptop'), findsOneWidget);
      expect(find.text('This device'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('link-this-device')));
      await tester.pump();
      // First it says what linking does to this device.
      expect(find.textContaining('keeps its 0 chats'), findsOneWidget);
      expect(find.byKey(const ValueKey('link-leaves-account')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('link-continue')));
      await tester.pump();
      for (
        var i = 0;
        i < 20 && find.byKey(const ValueKey('link-qr-text')).evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      final qr = tester.widget<SelectableText>(
        find.byKey(const ValueKey('link-qr-text')),
      );
      expect(qr.data, startsWith('cl1|'));
      expect(alice.linkState, LinkState.showingQrCode);
      alice.cancelLink();
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('Settings has the sync speed and the share-settings switch '
        'with other devices', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final (alice, phone) = (await tester.runAsync(() async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          transportRegistryFactory: network.registry,
        );
        final phone = await _createController(
          relayClient: relay,
          displayName: 'Phone',
          transportRegistryFactory: network.registry,
        );
        addTearDown(phone.dispose);
        final qr = await phone.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () => phone.linkCode != null && alice.linkCode != null,
        );
        await phone.confirmLinkCode();
        await alice.confirmLinkCode();
        await _waitForIroh(() => phone.linkState == LinkState.linked);
        return (alice, phone);
      }))!;
      expect(phone.identity, isNotNull);
      Future<void> panel(bool canary) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: alice,
                builder: (context, _) => DevicesPanel(
                  controller: alice,
                  canaryFeatures: canary,
                ),
              ),
            ),
          ),
        ),
      );
      await panel(false);
      expect(find.text('Check sync status'), findsNothing);
      await panel(true);
      expect(find.text('Check sync status'), findsOneWidget);
      SyncSpeed speed() => alice.identity!.connectivity.syncSpeed;
      expect(speed(), SyncSpeed.steady);
      await tester.tap(find.text('Paused'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(speed(), SyncSpeed.paused);
      expect(alice.ownDeviceSyncPermission.allowed, isFalse);
      await tester.tap(find.text('Check sync status'));
      await tester.pumpAndSettle();
      expect(find.text('Sync is paused on this device.'), findsOneWidget);
      expect(find.textContaining('Queued updates'), findsOneWidget);
      expect(find.text('An empty queue does not confirm delivery.'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      // Fast asks first.
      await tester.tap(find.text('Fast'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(speed(), SyncSpeed.paused, reason: 'not before the user agrees');
      await tester.tap(find.byKey(const ValueKey('sync-fast-confirm')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(speed(), SyncSpeed.fast);
      expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
      // Sharing settings is opt in.
      expect(alice.identity!.connectivity.shareSettings, isFalse);
      await tester.tap(find.byKey(const ValueKey('share-settings')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(alice.identity!.connectivity.shareSettings, isTrue);
      await tester.pumpWidget(const SizedBox());
      // Stops the timers the settings changes started.
      await tester.runAsync(() async => alice.dispose());
    });

    test(
      'nothing secret is sent unless the new device confirmed too',
      () async {
        final (alice, _, phone, advance) = await threeDevices();
        advance(const Duration(hours: 25));
        final qr = await phone.startLinkAsNewDevice();
        await alice.startLinkFromQrCode(qr);
        await _waitForIroh(
          () =>
              phone.linkState == LinkState.compareCode &&
              alice.linkState == LinkState.compareCode,
        );
        // Only the existing device confirms.
        await alice.confirmLinkCode();
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(phone.linkState, isNot(LinkState.linked));
        expect(phone.identity!.accountKeyPrivateBase64, isNull);
        expect(alice.accountDevices!.devices.length, 1);
        // A code from another device's QR does not start a link.
        await expectLater(
          alice.startLinkFromQrCode('cl1|not|a|real|code|x'),
          throwsArgumentError,
        );
      },
    );

    test('a contact learns the account\'s other devices, and loses revoked '
        'ones', () async {
      var now = DateTime.now().toUtc();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final aliceId = alice.identity!.deviceId;

      await alice.createAccount(deviceName: 'Laptop');
      expect(alice.accountDevices?.devices.single.name, 'Laptop');
      // The device that made the account adds devices at once, even on a
      // brand-new identity (only devices linked later wait a day).
      expect(alice.mayManageAccountDevices, isTrue);
      now = now.add(const Duration(hours: 25));
      expect(alice.mayManageAccountDevices, isTrue);

      final phoneSigning = await Ed25519().newKeyPair();
      final phoneSigningKey = base64Encode(
        (await phoneSigning.extractPublicKey()).bytes,
      );
      final phoneEncryption = await X25519().newKeyPair();
      final phoneEncryptionKey = base64Encode(
        (await phoneEncryption.extractPublicKey()).bytes,
      );
      Future<String> phoneProof() async => base64Encode(
        (await Ed25519().sign(
          DeviceCert.proofBytes(
            accountId: alice.identity!.accountId,
            accountKeyBase64: alice.identity!.accountKeyPublicBase64!,
            deviceId: 'alice-phone',
            encryptionKeyBase64: phoneEncryptionKey,
            signingKeyBase64: phoneSigningKey,
          ),
          keyPair: phoneSigning,
        )).bytes,
      );
      // Without the phone's own proof it is refused.
      await expectLater(
        alice.addAccountDevice(
          deviceId: 'alice-phone',
          encryptionKeyBase64: phoneEncryptionKey,
          signingKeyBase64: phoneSigningKey,
          name: 'Pixel 8',
          proofSignatureBase64: base64Encode(List<int>.filled(64, 1)),
        ),
        throwsArgumentError,
      );
      await alice.addAccountDevice(
        deviceId: 'alice-phone',
        encryptionKeyBase64: phoneEncryptionKey,
        signingKeyBase64: phoneSigningKey,
        name: 'Pixel 8',
        proofSignatureBase64: await phoneProof(),
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).isNotEmpty;
      }, reason: 'Bob did not learn Alice\'s phone');
      final phone = bob.linkedDevicesOf(aliceId).single;
      expect(phone.deviceId, 'alice-phone');
      expect(phone.deviceName, 'Pixel 8');
      expect(phone.signingPublicKeyBase64, phoneSigningKey);
      // Listed once: the phone is Alice, not a new contact.
      expect(bob.contacts.map((c) => c.deviceId), [aliceId]);
      expect(
        bob.contacts.single.accountKeyBase64,
        alice.identity!.accountKeyPublicBase64,
      );

      await alice.revokeAccountDevice('alice-phone');
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.linkedDevicesOf(aliceId).isEmpty;
      }, reason: 'Bob kept the revoked phone');
      expect(
        bob.contacts.single.accountRevokedDeviceIds,
        contains('alice-phone'),
      );
      // It cannot come back.
      await expectLater(
        alice.addAccountDevice(
          deviceId: 'alice-phone',
          encryptionKeyBase64: phoneEncryptionKey,
          signingKeyBase64: phoneSigningKey,
          name: 'Pixel 8',
          proofSignatureBase64: await phoneProof(),
        ),
        throwsStateError,
      );
      // The original device stays: contacts know the account through it.
      expect(() => alice.revokeAccountDevice(aliceId), throwsArgumentError);
    });
  });

  group('relay blobs (M27 tier 2)', () {
    /// Bob sends Alice a 400 KB file while nothing of the file's own
    /// traffic reaches him (his relay takes only the offer and the blob
    /// announcement); the blocks are left on the relay as blobs.
    Future<
      ({
        MessengerController alice,
        MessengerController bob,
        _FakeRelayClient relay,
        String id,
        Uint8List bytes,
      })
    >
    offlineSender({
      bool accept = true,
      bool holdGets = false,
      _MemoryVaultStore? restartVault,
    }) async {
      final saved = MessengerController.blobLeaveDelay;
      MessengerController.blobLeaveDelay = Duration.zero;
      addTearDown(() => MessengerController.blobLeaveDelay = saved);
      final relay = _FakeRelayClient()..holdBlobGets = holdGets;
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          vaultStore: name == 'Alice' ? restartVault : null,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        if (restartVault == null) addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      await _pairControllers(alice, bob);
      for (final c in [alice, bob]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.contacts.single.featureCapabilities.contains(
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        },
        reason: 'Bob did not learn what Alice can do',
        timeout: const Duration(seconds: 20),
      );
      if (restartVault != null) {
        await alice.updateGlobalConnectivity(
          alice.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
      }
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' ||
          envelope.kind == 'attachment_chunk';
      final bytes = Uint8List(400 * 1024);
      for (var i = 0; i < bytes.length; i += 5) {
        bytes[i] = (i * 37 + (i >> 8)) & 0xff;
      }
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: bytes,
        fileName: 'blobbed.bin',
      );
      final bobId = bob.identity!.deviceId;
      String? id;
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          final m = alice
              .messagesFor(bobId)
              .where((m) => m.attachment?.fileName == 'blobbed.bin')
              .firstOrNull;
          unawaited(bob.pollNow());
          id = m?.attachment?.id;
          if (accept && id != null && alice.attachmentAwaitingAcceptance(id!)) {
            unawaited(alice.acceptIncomingAttachment(id!));
          }
          return id != null &&
              relay.blobs.length >= 4 &&
              (accept ||
                  (alice.blockSourcesForTesting(id!)?.sources.length ?? 0) > 1);
        },
        timeout: const Duration(seconds: 20),
        reason:
            'the blocks were not left on the relay: blobs=${relay.blobs.length} chunk=${alice.messagesFor(bobId).map((m) => m.attachment?.chunkSize)} caps=${bob.contacts.single.featureCapabilities.contains(ApplicationCapability.relayBlobAttachmentsV1)} bobLog=${bob.recentDebugLog.reversed.take(8).join(' | ')}',
      );
      return (alice: alice, bob: bob, relay: relay, id: id!, bytes: bytes);
    }

    Future<
      ({
        MessengerController sender,
        MessengerController receiver,
        _FakeRelayClient relay,
      })
    >
    backgroundOffer({
      bool local = false,
      bool hidden = false,
      bool holdOffers = false,
      int? expiryMs,
      DateTime Function()? receiverClock,
      _MemoryVaultStore? senderVault,
      _MemoryVaultStore? receiverVault,
      Directory? senderRoot,
    }) async {
      final saved = MessengerController.blobLeaveDelay;
      MessengerController.blobLeaveDelay = const Duration(minutes: 2);
      addTearDown(() => MessengerController.blobLeaveDelay = saved);
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, e) =>
            holdOffers &&
            (e.kind == 'attachment_offer' || e.kind == 'attachment_blobs'),
      )..blobExpiryMs = expiryMs;
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          nowProvider: name == 'receiver' ? receiverClock : null,
          vaultStore: name == 'sender' ? senderVault : receiverVault,
          attachmentRootProvider: name == 'sender' && senderRoot != null
              ? () async => senderRoot
              : null,
          lanAddresses: local ? const ['192.168.1.20'] : const [],
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        if (senderVault == null) addTearDown(controller.dispose);
        return controller;
      }

      final sender = await make('sender');
      final receiver = await make('receiver');
      await _pairControllers(sender, receiver);
      for (final c in [sender, receiver]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(() {
        unawaited(sender.pollNow());
        unawaited(receiver.pollNow());
        return sender.contacts.single.featureCapabilities.contains(
          ApplicationCapability.relayBlobAttachmentsV1,
        );
      }, reason: 'missing relay blob capability');
      if (senderVault != null) {
        await receiver.updateGlobalConnectivity(
          receiver.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
      }
      if (hidden) sender.setAppForegroundState(false);
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: Uint8List(400 * 1024),
        fileName: 'queued.bin',
      );
      await _waitForIroh(() {
        final messages = sender.messagesFor(receiver.identity!.deviceId);
        return messages.any(
          (m) =>
              m.hasAttachment &&
              m.state == (local ? DeliveryState.local : DeliveryState.relayed),
        );
      }, reason: 'the offer should arrive via the selected route');
      return (sender: sender, receiver: receiver, relay: relay);
    }

    for (final fault in [
      'none',
      'expired',
      'wrong key',
      'wrong size',
      'unknown route',
      'rotated pin',
      'evicted',
      'wrong peer',
      'profile reloaded',
    ]) {
      test('reversed relay announcement with $fault', () async {
        var offset = Duration.zero;
        final vault = _MemoryVaultStore();
        final s = await backgroundOffer(
          hidden: true,
          holdOffers: true,
          receiverClock: () => DateTime.now().toUtc().add(offset),
          senderVault: _MemoryVaultStore(),
          receiverVault: vault,
        );
        addTearDown(s.receiver.dispose);
        final senderId = s.sender.identity!.deviceId;
        final descriptor = s.sender
            .messagesFor(s.receiver.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment)
            .attachment!;
        final id = descriptor.id;
        await _waitForIroh(() => s.sender.relayCopyAnnounced(id));
        final announcement = s.relay.storedEnvelopes.firstWhere(
          (e) => e.kind == 'attachment_blobs',
        );
        final offer = s.relay.storedEnvelopes.firstWhere(
          (e) => e.kind == 'attachment_offer',
        );
        s.sender.dispose();
        if (const {
          'none',
          'expired',
          'rotated pin',
          'profile reloaded',
          'evicted',
        }.contains(fault)) {
          await s.receiver.processEnvelopesForTesting([announcement]);
        } else {
          final blocks = fault == 'wrong size' ? 3 : 4;
          var announcedBy = senderId;
          if (fault == 'wrong peer') {
            final other = await _createController(
              relayClient: s.relay,
              displayName: 'Carol',
              lanAddresses: const [],
            );
            addTearDown(other.dispose);
            await _pairControllers(s.receiver, other);
            announcedBy = other.identity!.deviceId;
          }
          s.receiver.handleBlobAnnouncementForTesting(announcedBy, {
            'attachmentId': id,
            'relays': [
              fault == 'unknown route'
                  ? 'relay:tcp:unknown.test:1234'
                  : s.receiver.identity!.configuredRelays.first.routeKey,
            ],
            'secret': fault == 'wrong key'
                ? newReadSecret()
                : deriveReadSecret(
                    base64Decode(descriptor.encryptionKeyBase64),
                    id,
                  ),
            'blobs': s.relay.blobs.keys.take(blocks).toList(),
            'plain': List.filled(blocks, base64Encode(Uint8List(32))),
          });
        }
        expect(s.relay.blobGets, 0);
        expect(s.receiver.blockSourcesForTesting(id), isNull);
        if (fault == 'profile reloaded') {
          await s.receiver.flushPendingChanges();
          expect((await vault.load()).transferSessions, isEmpty);
          await s.receiver.initialize();
        }
        if (fault == 'expired') offset = const Duration(minutes: 3);
        if (fault == 'rotated pin') {
          for (final relay in s.receiver.identity!.configuredRelays) {
            await s.receiver.rotateRelayIdentityKey(
              relayId: relay.routeKey,
              newKeyBase64: base64Encode(Uint8List(32)),
            );
          }
        }
        if (fault == 'evicted') {
          for (var i = 0; i < 32; i++) {
            s.receiver.handleBlobAnnouncementForTesting(senderId, {
              'attachmentId': 'queued-$i',
              'relays': [s.receiver.identity!.configuredRelays.first.routeKey],
              'secret': newReadSecret(),
              'blobs': [s.relay.blobs.keys.first],
              'plain': [base64Encode(Uint8List(32))],
            });
          }
        }
        await s.receiver.processEnvelopesForTesting([offer]);
        expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
        expect(s.relay.blobGets, 0);
        expect(
          s.receiver.blockSourcesForTesting(id)!.sources.length,
          fault == 'none' ? greaterThan(1) : 1,
        );
        await s.receiver.flushPendingChanges();
        final grant = (await vault.load()).transferSessions.single.relayBlobOffer;
        expect(grant, fault == 'none' ? isNotNull : isNull);
        await s.receiver.acceptIncomingAttachment(id);
        if (fault != 'none') {
          expect(s.relay.blobGets, 0);
          return;
        }
        await _waitForIroh(
          () {
            unawaited(s.receiver.pollNow());
            return s.receiver.attachmentAvailableLocally(id);
          },
          reason: 'offline sender cannot repeat the announcement',
          timeout: const Duration(seconds: 25),
        );
        expect(s.relay.blobGets, greaterThanOrEqualTo(4));
        expect(
          await File(
            (await s.receiver.attachmentCachePathFor(id))!,
          ).readAsBytes(),
          Uint8List(400 * 1024),
        );
      });
    }

    for (final hidden in [false, true]) {
      test('background before relay grace expires (already hidden: $hidden)', () async {
        final s = await backgroundOffer(hidden: hidden);
        if (!hidden) {
          expect(s.relay.blobs, isEmpty);
          expect(s.sender.blobTimersArmedForTesting, 1);
          s.sender.setAppForegroundState(false);
        }
        await _waitForIroh(
          () => s.relay.storedEnvelopes.any((e) => e.kind == 'attachment_blobs'),
          reason: 'the encrypted relay copy was not announced before suspension',
          timeout: const Duration(seconds: 5),
        );
        expect(s.relay.blobs, hasLength(4));
        final message = s.sender.messagesFor(s.sender.contacts.single.deviceId)
            .singleWhere((m) => m.attachment != null);
        expect(s.sender.relayCopyAnnounced(message.attachment!.id), isTrue);
        expect(message.state, DeliveryState.relayed);
        expect(s.sender.blobTimersArmedForTesting, 0);
      });
    }

    test('background relay handoffs free both lanes until receipt', () async {
      final vault = _MemoryVaultStore();
      final root = await Directory.systemTemp.createTemp('conest-batch-');
      addTearDown(() => root.delete(recursive: true));
      final s = await backgroundOffer(senderVault: vault, senderRoot: root);
      addTearDown(s.sender.dispose);
      addTearDown(s.receiver.dispose);
      final peer = s.receiver.identity!.deviceId;
      for (var n = 1; n <= 3; n++) {
        await s.sender.sendAttachment(
          contact: s.sender.contacts.single,
          bytes: Uint8List(400 * 1024)..[0] = n,
          fileName: 'queued-$n.bin',
        );
      }
      final ids = s.sender
          .messagesFor(peer)
          .where((m) => m.hasAttachment)
          .map((m) => m.attachment!.id)
          .toList();
      expect(ids, hasLength(4));
      expect(
        ids.where((id) => s.sender.outboundQueuePositionFor(id) > 0),
        hasLength(2),
      );
      final snapshots = s.sender.transferSnapshots;
      expect(snapshots.map((s) => s.id), ids.reversed);
      for (final snapshot in snapshots) {
        expect(
          snapshot.queuePriority,
          s.sender.outboundQueuePositionFor(snapshot.id),
        );
      }
      s.sender.setAppForegroundState(false);
      await _waitForIroh(
        () =>
            ids.every(s.sender.relayCopyAnnounced) &&
            !s.sender.hasActiveTransfer,
        reason: 'offline handoffs retained a send slot',
      );
      expect(s.relay.blobs, hasLength(16));
      expect(
        s.relay.storedEnvelopes.where((e) => e.kind == 'attachment_blobs'),
        hasLength(4),
      );
      await s.sender.flushPendingChanges();
      final sessions = (await vault.load()).transferSessions;
      expect(sessions, hasLength(4));
      for (final session in sessions) {
        expect(session.relayBlobOffer, isNotNull);
        expect(
          await File(p.join(root.path, session.relativePath)).exists(),
          isTrue,
        );
        expect(
          s.sender.transferSnapshotFor(session.id)?.phase,
          isNot(TransferPhase.completed),
        );
      }

      final canceled = ids.removeLast();
      await s.sender.cancelAttachmentById(canceled);
      await _waitForIroh(() {
        unawaited(s.receiver.pollNow());
        return ids.every(
          (id) =>
              s.receiver.attachmentAwaitingAcceptance(id) &&
              (s.receiver.blockSourcesForTesting(id)?.sources.length ?? 0) > 1,
        );
      }, reason: 'incomplete relay batch at receiver');
      for (final id in ids) {
        await s.receiver.acceptIncomingAttachment(id);
      }
      await _waitForIroh(
        () {
          unawaited(s.receiver.pollNow());
          unawaited(s.sender.pollNow());
          return ids.every(
            (id) =>
                s.sender.transferSnapshotFor(id)?.phase ==
                TransferPhase.completed,
          );
        },
        reason: 'real receipts did not settle the batch',
        timeout: const Duration(seconds: 20),
      );
      expect(ids.every(s.receiver.attachmentAvailableLocally), isTrue);
      expect(
        s.sender.transferSnapshotFor(canceled)?.phase,
        TransferPhase.canceled,
      );
      await s.sender.flushPendingChanges();
      final remaining = (await vault.load()).transferSessions.single;
      expect(remaining.id, canceled);
      expect(remaining.state, TransferState.canceled);
      expect(remaining.relayBlobOffer, isNull);
      for (final session in sessions) {
        expect(
          await File(p.join(root.path, session.relativePath)).exists(),
          isFalse,
        );
      }
      expect(s.relay.blobs, isEmpty);
    });

    test('a refused relay block stops the next prepared PUT', () async {
      final s = await backgroundOffer();
      var puts = 0;
      s.relay.afterBlobPut = () async {
        if (++puts == 2) throw StateError('PUT refused');
      };
      s.sender.setAppForegroundState(false);
      await _waitForIroh(() => s.relay.blobDeletes.isNotEmpty);
      expect(puts, 2);
      expect(s.relay.blobs, isEmpty);
      expect(s.relay.blobDeletes, hasLength(2));
    });

    for (final outcome in ['finish', 'cancel', 'failure', 'withdrawal']) {
      test('relay upload overlaps two blocks and drains on $outcome', () async {
        final s = await backgroundOffer();
        final id = s.sender
            .messagesFor(s.receiver.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment)
            .attachment!
            .id;
        final older = Completer<void>();
        final newer = Completer<void>();
        addTearDown(() {
          if (!older.isCompleted) older.complete();
          if (!newer.isCompleted) newer.complete();
        });
        var puts = 0;
        s.relay.afterBlobPut = () async {
          final index = ++puts;
          if (index == 2) {
            await older.future;
            if (outcome == 'failure') throw StateError('failed PUT');
          }
          if (index == 3) await newer.future;
        };
        s.sender.setAppForegroundState(false);
        await _waitForIroh(
          () => puts == 3,
          reason: 'the second block prevented a third block from starting',
        );
        expect(s.sender.relayCopyUploadedBytes(id), 128 * 1024);
        if (outcome == 'cancel') await s.sender.cancelAttachmentById(id);
        if (outcome == 'withdrawal') {
          s.sender.dropContactCapabilityForTesting(
            s.receiver.identity!.deviceId,
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        }
        if (outcome == 'failure') {
          older.complete();
        } else {
          newer.complete();
        }
        await Future<void>.delayed(Duration.zero);
        expect(puts, 3);
        expect(s.relay.blobDeletes, isEmpty);
        expect(s.sender.relayCopyAnnounced(id), isFalse);
        if (outcome == 'finish') {
          expect(s.sender.relayCopyUploadedBytes(id), 128 * 1024);
        }
        if (!newer.isCompleted) newer.complete();
        if (!older.isCompleted) older.complete();
        if (outcome == 'finish') {
          await _waitForIroh(() => s.sender.relayCopyAnnounced(id));
          expect(puts, 4);
          expect(s.relay.blobs, hasLength(4));
        } else {
          await _waitForIroh(() => s.relay.blobs.isEmpty);
          expect(puts, 3);
          expect(s.relay.blobDeletes, hasLength(3));
          expect(s.sender.relayCopyAnnounced(id), isFalse);
        }
      });
    }

    for (final change in ['removed', 'rotated']) {
      test('a parked relay copy stops advertising a $change route', () async {
        final s = await backgroundOffer(hidden: true, holdOffers: true);
        final id = s.sender
            .messagesFor(s.receiver.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment)
            .attachment!
            .id;
        await _waitForIroh(
          () => s.sender.relayCopyAnnounced(id) && !s.sender.hasActiveTransfer,
        );
        final original = s.sender.identity!.configuredRelays.toList();
        for (final route in original) {
          if (change == 'removed') {
            await s.sender.removeRelay(route);
          } else {
            await s.sender.rotateRelayIdentityKey(
              relayId: route.routeKey,
              newKeyBase64: base64Encode(Uint8List(32)),
            );
          }
        }
        expect(s.sender.relayCopyAnnounced(id), isFalse);
        expect(s.relay.blobs, hasLength(4));
        expect(s.relay.blobDeletes, isEmpty);
      });
    }

    Future<void> terminalEvent(
      MessengerController from,
      MessengerController to,
      String id,
      String kind,
    ) async {
      final author = from.identity!;
      final target = to.identity!.deviceId;
      final crypto = CryptoService(identityProvider: () => author);
      final envelope = await crypto.encryptPayloadEnvelope(
        kind: kind,
        messageId: '${author.deviceId}-$kind',
        conversationId: crypto.conversationIdFor(target),
        senderAccountId: author.accountId,
        senderDeviceId: author.deviceId,
        recipientDeviceId: target,
        contact: from.contacts.singleWhere((c) => c.deviceId == target),
        plaintext: jsonEncode({'attachmentId': id}),
      );
      expect(await to.processEnvelopesForTesting([envelope]), 1);
    }

    test('only the original sender can cancel an incoming transfer', () async {
      final s = await backgroundOffer(holdOffers: true);
      final other = await _createController(
        relayClient: s.relay,
        displayName: 'other',
        lanAddresses: const [],
      );
      addTearDown(other.dispose);
      await _pairControllers(other, s.receiver);
      await s.receiver.updateGlobalConnectivity(
        s.receiver.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      final offer = s.relay.storedEnvelopes.singleWhere(
        (e) => e.kind == 'attachment_offer',
      );
      await s.receiver.processEnvelopesForTesting([offer]);
      final id = s.sender
          .messagesFor(s.receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
      await terminalEvent(other, s.receiver, id, 'attachment_cancel');
      expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
      await terminalEvent(s.sender, s.receiver, id, 'attachment_complete');
      expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
      await terminalEvent(s.sender, s.receiver, id, 'attachment_cancel');
      expect(s.receiver.attachmentAwaitingAcceptance(id), isFalse);
    });

    test('a receiver decline retires a delayed relay upload', () async {
      final s = await backgroundOffer(holdOffers: true);
      final id = s.sender
          .messagesFor(s.receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      expect(s.sender.blobTimersArmedForTesting, 1);
      await s.receiver.updateGlobalConnectivity(
        s.receiver.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      final offer = s.relay.storedEnvelopes.singleWhere(
        (e) => e.kind == 'attachment_offer',
      );
      await s.receiver.processEnvelopesForTesting([offer]);
      expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
      await s.receiver.rejectIncomingAttachment(id);
      await _waitForIroh(() {
        unawaited(s.sender.pollNow());
        return s.sender.blobTimersArmedForTesting == 0;
      }, reason: 'cancelled upload kept its two-minute timer');
      expect(s.relay.blobs, isEmpty);
      expect(s.sender.relayCopyAnnounced(id), isFalse);
    });

    for (final outcome in ['saved', 'failed', 'uncertain']) {
      test('relay ownership precedes the read grant ($outcome)', () async {
        final vault = _HeldRelayOwnership()
          ..failPublication = outcome == 'failed';
        final s = await backgroundOffer(senderVault: vault);
        addTearDown(() {
          if (!vault.release.isCompleted) vault.release.complete();
          s.sender.dispose();
          s.receiver.dispose();
        });
        final id = s.sender
            .messagesFor(s.receiver.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment)
            .attachment!
            .id;
        var sends = 0;
        s.relay.shouldFailStore = (_, _, _, _, envelope) {
          if (envelope.kind != 'attachment_blobs') return false;
          sends++;
          return outcome == 'uncertain';
        };
        await s.sender.flushPendingChanges();
        final upload = s.sender.leaveBlobsForTesting(id);
        final candidate = await vault.entered.future.timeout(
          const Duration(seconds: 10),
        );
        expect(candidate.transferSessions.single.relayBlobOffer, isNotNull);
        final initial = (await vault.load()).transferSessions.single;
        expect(initial.relayBlobOffer, isNull);
        expect(s.relay.blobs, hasLength(4));
        expect(sends, 0);
        expect(s.sender.relayCopyAnnounced(id), isFalse);
        vault.release.complete();
        if (outcome == 'failed') {
          await expectLater(upload, throwsA(isA<FileSystemException>()));
          await _waitForIroh(() => s.relay.blobs.isEmpty);
          expect(sends, 0);
          expect(s.sender.relayCopyAnnounced(id), isFalse);
          final session = (await vault.load()).transferSessions.single;
          expect(session.relayBlobOffer, isNull);
          return;
        }
        if (outcome == 'uncertain') {
          await expectLater(upload, throwsStateError);
          expect(s.sender.relayCopyAnnounced(id), isFalse);
        } else {
          await upload;
          expect(s.sender.relayCopyAnnounced(id), isTrue);
        }
        expect(sends, greaterThan(0));
        expect(s.relay.blobs, hasLength(4));
        expect(s.relay.blobDeletes, isEmpty);
        final session = (await vault.load()).transferSessions.single;
        expect(session.relayBlobOffer?['attachmentId'], id);
        await s.sender.cancelTransfer(id);
        await _waitForIroh(() => s.relay.blobs.isEmpty);
      });
    }

    test('retrying a parked relay offer does not resend bytes', () async {
      final s = await backgroundOffer(hidden: true, holdOffers: true);
      final id = s.sender
          .messagesFor(s.receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      await _waitForIroh(
        () => s.sender.relayCopyAnnounced(id) && !s.sender.hasActiveTransfer,
      );
      var extraBlocks = 0;
      s.relay.afterBlobPut = () async {
        extraBlocks++;
      };
      s.sender.retryAttachment(id);
      await _waitForIroh(
        () =>
            !s.sender.hasActiveTransfer &&
            s.relay.storedEnvelopes
                    .where((e) => e.kind == 'attachment_offer')
                    .length ==
                2,
      );
      expect(extraBlocks, 0);
      expect(s.sender.relayCopyAnnounced(id), isTrue);
      expect(
        s.sender.transferSnapshotFor(id)?.phase,
        isNot(TransferPhase.completed),
      );
      final offers = s.relay.storedEnvelopes.where(
        (e) => e.kind == 'attachment_offer',
      );
      final notices = s.relay.storedEnvelopes.where(
        (e) => e.kind == 'attachment_blobs',
      );
      expect(notices, hasLength(2));
      expect(notices.last.messageId, isNot(notices.first.messageId));
      // Only the second pair arrived. Disable peer delivery to prove the
      // renewed announcement alone can unlock the original sealed blocks.
      s.relay.shouldFailStore = (_, _, _, _, e) =>
          e.kind == 'attachment_chunk_request' || e.kind == 'attachment_chunk';
      await s.receiver.updateGlobalConnectivity(
        s.receiver.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      await s.receiver.processEnvelopesForTesting([offers.last, notices.last]);
      expect(s.receiver.attachmentAwaitingAcceptance(id), isTrue);
      await s.receiver.acceptIncomingAttachment(id);
      await _waitForIroh(
        () => s.receiver.attachmentAvailableLocally(id),
        reason: 'the replacement announcement did not recover the file',
      );
      expect(s.relay.blobGets, greaterThanOrEqualTo(4));
      expect(extraBlocks, 0);
      expect(
        await File((await s.receiver.attachmentCachePathFor(id))!).readAsBytes(),
        Uint8List(400 * 1024),
      );
    });

    test('background keeps the normal grace period for a LAN offer', () async {
      final s = await backgroundOffer(local: true);
      s.sender.setAppForegroundState(false);
      expect(s.sender.blobTimersArmedForTesting, 1);
      expect(s.relay.blobs, isEmpty);
    });

    test('client-only mode suspends an active relay PUT until Conest resumes',
        () async {
      final s = await backgroundOffer();
      final id = s.sender.messagesFor(s.receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment).attachment!.id;
      var puts = 0;
      s.relay.afterBlobPut = () async {
        if (++puts == 1) await s.sender.setAppMode(AppMode.matrixOnly);
      };
      await s.sender.leaveBlobsForTesting(id);
      expect(s.sender.conestActive, isFalse);
      expect(puts, 1);
      expect(s.sender.blobTimersArmedForTesting, 0);
      expect(s.relay.blobDeletes, isEmpty);
      expect(s.sender.relayCopyAnnounced(id), isFalse);
      expect(s.relay.storedEnvelopes.where((e) => e.kind == 'attachment_blobs'),
          isEmpty);
      s.sender.setAppForegroundState(false);
      await s.sender.setAppMode(AppMode.conest);
      await _waitForIroh(
        () => s.sender.relayCopyAnnounced(id),
        reason: 'restored runtime did not reoffer the interrupted file',
      );
      expect(puts, 5);
      expect(s.relay.blobs, hasLength(4));
      expect(s.sender.transferSnapshotFor(id)?.phase, isNot(TransferPhase.completed));
    });

    for (final quick in [false, true]) {
      test('relay policy resumes a fresh upload after withdrawal (quick $quick)',
          () async {
        final s = await backgroundOffer();
        final id = s.sender.messagesFor(s.receiver.identity!.deviceId)
            .singleWhere((m) => m.hasAttachment).attachment!.id;
        final prefs = s.sender.identity!.connectivity;
        var puts = 0;
        s.relay.afterBlobPut = () async {
          if (++puts != 1) return;
          await s.sender.updateGlobalConnectivity(prefs.copyWith(
            contentRefusals: ContentRoutingPreset.messagesOnly.refusals,
          ));
          if (quick) await s.sender.updateGlobalConnectivity(prefs);
        };
        s.sender.setAppForegroundState(false);
        await _waitForIroh(
          () => s.relay.blobDeletes.isNotEmpty,
          reason: 'the revoked upload was allowed to continue',
        );
        if (!quick) {
          expect(puts, 1);
          expect(s.sender.blobTimersArmedForTesting, 0);
          expect(s.sender.relayCopyAnnounced(id), isFalse);
          await s.sender.updateGlobalConnectivity(prefs);
        }
        await _waitForIroh(
          () => s.sender.relayCopyAnnounced(id),
          reason: 'policy restoration did not wake the upload',
        );
        expect(puts, 5);
        expect(s.relay.blobs, hasLength(4));
      });
    }

    for (final change in ['messages only', 'relay off', 'offline']) {
      test('background upload stops after switching to $change', () async {
        final s = await backgroundOffer();
        var puts = 0;
        s.relay.afterBlobPut = () async {
          if (++puts != 1) return;
          final prefs = s.sender.identity!.connectivity;
          await s.sender.updateGlobalConnectivity(switch (change) {
            'messages only' => prefs.copyWith(
              contentRefusals: ContentRoutingPreset.messagesOnly.refusals,
            ),
            'relay off' => prefs.copyWith(
              transportPolicies: {
                ...prefs.transportPolicies,
                TransportKind.conestRelay: TransportPolicy.disabled,
              },
            ),
            _ => prefs.copyWith(onlineEnabled: false),
          });
        };
        s.sender.setAppForegroundState(false);
        await _waitForIroh(
          () => s.relay.blobDeletes.isNotEmpty,
          reason: 'the unannounced block was not reclaimed',
        );
        expect(puts, 1);
        expect(s.relay.blobs, isEmpty);
        final id = s.sender.messagesFor(s.sender.contacts.single.deviceId)
            .singleWhere((m) => m.attachment != null).attachment!.id;
        expect(s.sender.relayCopyAnnounced(id), isFalse);
        expect(
          s.relay.storedEnvelopes.where((e) => e.kind == 'attachment_blobs'),
          isEmpty,
        );
      });
    }

    Future<
      ({
        MessengerController sender,
        MessengerController? receiver,
        _FakeRelayClient relay,
        _FailingVaultStore vault,
        String id,
        File spool,
      })
    >
    missingSpool({
      bool online = false,
      bool full = false,
      bool stale = false,
      bool changedPeer = false,
      int? expiryMs,
      DateTime Function()? nowProvider,
    }) async {
      final vault = _MemoryVaultStore();
      final root = await Directory.systemTemp.createTemp('conest-recovery-');
      addTearDown(() => root.delete(recursive: true));
      final s = await backgroundOffer(
        hidden: true,
        senderVault: vault,
        senderRoot: root,
        expiryMs: expiryMs,
      );
      final id = s.sender
          .messagesFor(s.receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      await _waitForIroh(
        () => s.sender.relayCopyAnnounced(id),
        reason: 'no handoff',
      );
      await s.sender.flushPendingChanges();
      final snapshot = await vault.load();
      final spool = File(
        p.join(root.path, snapshot.transferSessions.single.relativePath),
      );
      s.sender.dispose();
      if (online) {
        addTearDown(s.receiver.dispose);
      } else {
        s.receiver.dispose();
      }
      await spool.delete();
      final data = jsonDecode(jsonEncode(snapshot.toJson()));
      if (changedPeer) {
        data['transferSessions'].single['relayBlobOffer']['peerSigningKey'] = 'other';
      }
      if (stale) {
        final pins =
            data['transferSessions'].single['relayBlobOffer']['pins'] as Map;
        pins.updateAll((k, v) => 'wrong');
      }
      final restored = _FailingVaultStore();
      await restored.save(VaultSnapshot.fromJson(data));
      final sender = await _createController(
        relayClient: s.relay,
        displayName: 'unused',
        createIdentity: false,
        vaultStore: restored,
        attachmentRootProvider: () async => root,
        lanAddresses: const [],
        nowProvider: nowProvider,
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        storageCapacityProvider: full
            ? (_) async =>
                  const StorageCapacity(freeBytes: 1, totalBytes: 10000000)
            : null,
      );
      addTearDown(sender.dispose);
      expect(sender.transferSnapshotFor(id)?.phase, TransferPhase.failed);
      expect(s.relay.blobGets, 0);
      return (
        sender: sender,
        receiver: online ? s.receiver : null,
        relay: s.relay,
        vault: restored,
        id: id,
        spool: spool,
      );
    }

    test(
      'missing spool restoration overlaps only after verifying a relay block',
      () async {
        final s = await missingSpool();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        var firstBatch = 0;
        s.relay.tamperBlobs = (bytes) {
          if (firstBatch == 0) {
            firstBatch = s.relay.blobGets;
            s.relay.blobReadGate = release.future;
          }
          return bytes;
        };
        s.sender.retryAttachment(s.id);
        await _waitForIroh(
          () => s.relay.blobGets >= 3,
          reason: 'the two verified-source slots were never filled',
        );
        expect(firstBatch, 1);
        expect(s.relay.blobGets, 3);
        expect(s.sender.relayRecoveryVerifiedBytes(s.id), 128 * 1024);
        expect(await s.spool.exists(), isFalse);
        release.complete();
        await _waitForIroh(() => s.sender.attachmentAvailableLocally(s.id));
        expect(s.relay.blobGets, 4);
        expect(await s.spool.readAsBytes(), Uint8List(400 * 1024));
      },
    );

    test(
      'missing spool retry restores one verified copy with recipient offline',
      () async {
        final s = await missingSpool();
        final offers = s.relay.storedEnvelopes
            .where((e) => e.kind == 'attachment_offer')
            .length;
        s.sender.retryAttachment(s.id);
        s.sender.retryAttachment(s.id);
        await _waitForIroh(
          () =>
              s.sender.attachmentAvailableLocally(s.id) &&
              s.relay.storedEnvelopes
                      .where((e) => e.kind == 'attachment_offer')
                      .length >
                  offers,
          reason: 'verified recovery never re-offered',
        );
        expect(await s.spool.readAsBytes(), Uint8List(400 * 1024));
        expect(s.relay.blobGets, 4);
        expect(
          s.sender.transferSnapshotFor(s.id)?.phase,
          isNot(TransferPhase.completed),
        );
        expect((await s.vault.load()).transferSessions.single.id, s.id);
      },
    );

    for (final missing in [0, 1]) {
      test('a restarted sender replaces only $missing missing relay blocks', () async {
        final expiry = DateTime.now().add(const Duration(hours: 1));
        final s = await missingSpool(expiryMs: expiry.millisecondsSinceEpoch);
        final old = s.relay.storedEnvelopes
            .where((e) => e.kind == 'attachment_offer')
            .length;
        s.sender.retryAttachment(s.id);
        await _waitForIroh(
          () =>
              s.sender.attachmentAvailableLocally(s.id) &&
              s.relay.storedEnvelopes
                      .where((e) => e.kind == 'attachment_offer')
                      .length >
                  old,
          reason: 'restored file was not re-offered',
        );
        final names = s.relay.blobs.keys.toList();
        expect(names, hasLength(4));
        if (missing == 1) {
          s.relay.blobs.remove(names[2]);
          s.relay.blobSecrets.remove(names[2]);
        }
        var puts = 0;
        s.relay.afterBlobPut = () async {
          puts++;
        };
        s.sender.setAppForegroundState(false);
        await _waitForIroh(
          () => s.sender.relayCopyAnnounced(s.id),
          reason: 'verified relay copy did not get a fresh announcement',
        );
        expect(puts, missing);
        expect(s.relay.blobs.keys, unorderedEquals(names));
        expect(s.relay.blobDeletes, isEmpty);
      });
    }

    test('missing spool retry reuses verified bytes after a vault failure',
        () async {
      final s = await missingSpool();
      int offers() => s.relay.storedEnvelopes
          .where((e) => e.kind == 'attachment_offer')
          .length;
      final before = offers();
      final gate = Completer<void>();
      s.relay.blobReadGate = gate.future;
      s.sender.retryAttachment(s.id);
      await _waitForIroh(
        () => s.relay.blobGets > 0,
        reason: 'recovery never started',
      );
      await s.sender.flushPendingChanges();
      s.vault.failNextSave = true;
      gate.complete();
      await _waitForIroh(
        () => s.sender.attachmentAvailableLocally(s.id) &&
            s.sender.transferSnapshotFor(s.id)?.phase == TransferPhase.failed,
        reason: 'the restored file was stranded without a retry',
      );
      expect(s.vault.failNextSave, isFalse);
      expect(offers(), before);
      expect(await s.spool.readAsBytes(), Uint8List(400 * 1024));
      expect(s.relay.blobGets, 4);
      s.sender.retryAttachment(s.id);
      await _waitForIroh(
        () => offers() > before,
        reason: 'retry did not offer the restored file',
      );
      expect(s.relay.blobGets, 4);
    });

    for (final fault in ['full', 'stale', 'tampered', 'expired', 'offline', 'peer']) {
      test('missing spool recovery refuses $fault', () async {
        final s = await missingSpool(
          full: fault == 'full',
          stale: fault == 'stale',
          changedPeer: fault == 'peer',
        );
        if (fault == 'tampered') {
          s.relay.tamperBlobs = (bytes) => bytes..[0] ^= 1;
        }
        if (fault == 'expired') s.relay.blobs.clear();
        if (fault == 'offline') {
          await s.sender.updateGlobalConnectivity(
            s.sender.identity!.connectivity.copyWith(onlineEnabled: false),
          );
        }
        s.sender.retryAttachment(s.id);
        await _waitForIroh(
          () =>
              s.sender.transferSnapshotFor(s.id)?.phase == TransferPhase.failed,
          reason: 'failed recovery remained active',
        );
        expect(await s.spool.exists(), isFalse);
        expect(await s.spool.parent.list().toList(), isEmpty);
        expect(
          s.relay.blobGets,
          fault == 'tampered' || fault == 'expired' ? greaterThan(0) : 0,
        );
      });
    }

    if (!Platform.isWindows) {
      test('missing spool retry refuses a redirected private folder', () async {
        final s = await missingSpool();
        final spool = s.spool.parent;
        final external = await Directory.systemTemp.createTemp('conest-external-');
        addTearDown(() => external.delete(recursive: true));
        await spool.delete();
        final link = await Link(spool.path).create(external.path);
        try {
          s.sender.retryAttachment(s.id);
          await _waitForIroh(
            () => s.sender.transferSnapshotFor(s.id)?.phase == TransferPhase.failed,
            reason: 'redirected spool should fail closed',
          );
          expect(s.relay.blobGets, 0);
          expect(await external.list().toList(), isEmpty);
        } finally {
          await link.delete();
        }
      });
    }

    for (final action in [
      'cancel',
      'delete',
      'replace',
      'disable',
      'network',
      'relay removal',
      'pin rotation',
      'expiry',
    ]) {
      test(
        'missing spool recovery aborts on $action during a request',
        () async {
          var now = DateTime.now();
          final expiry = now.add(const Duration(hours: 1));
          final s = await missingSpool(
            expiryMs: action == 'expiry' ? expiry.millisecondsSinceEpoch : null,
            nowProvider: action == 'expiry' ? () => now : null,
          );
          now = expiry.subtract(const Duration(milliseconds: 500));
          final gate = Completer<void>();
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });
          s.relay.blobReadGate = gate.future;
          s.sender.retryAttachment(s.id);
          await _waitForIroh(
            () => s.relay.blobGets > 0,
            reason: 'recovery never started',
          );
          final session = (await s.vault.load()).transferSessions.single;
          expect(s.sender.relayRecoveryVerifiedBytes(s.id), 0);
          switch (action) {
            case 'cancel':
              await s.sender.cancelTransfer(s.id);
            case 'delete':
              await s.sender.deleteMessage(
                contact: s.sender.contacts.single,
                messageId: session.messageId,
              );
            case 'replace':
              await s.spool.writeAsBytes([1, 2, 3]);
              // An external writer emits no controller event. The path is
              // checked again before the sender may promote its own copy.
              gate.complete();
            case 'disable':
              await s.sender.updateGlobalConnectivity(
                s.sender.identity!.connectivity.copyWith(onlineEnabled: false),
              );
            case 'network':
              s.sender.onConnectivityChanged(interfaceLabel: 'none');
            case 'expiry':
              // No network, policy or user event releases this held GET.
              now = expiry;
            case 'relay removal':
            case 'pin rotation':
              final routes = s.sender.identity!.configuredRelays.toList();
              for (final relay in routes) {
                if (action == 'relay removal') {
                  await s.sender.removeRelay(relay);
                } else {
                  await s.sender.rotateRelayIdentityKey(
                    relayId: relay.routeKey,
                    newKeyBase64: base64Encode(Uint8List(32)),
                  );
                }
              }
              expect(s.relay.blobDeletes, isEmpty);
          }
          await _waitForIroh(
            () =>
                s.sender.relayRecoveryVerifiedBytes(s.id) == null &&
                s.sender.transferSnapshotFor(s.id)?.phase !=
                    TransferPhase.preparing &&
                !s.spool.parent.listSync().any((e) => e.path.endsWith('.tmp')),
            reason: 'staging file survived interruption',
          );
          if (action == 'network') {
            // A new recovery can own the same ID before the stale reply.
            expect(await s.spool.exists(), isFalse);
            s.relay.blobReadGate = null;
            s.sender.onConnectivityChanged(interfaceLabel: 'wifi');
            s.sender.retryAttachment(s.id);
            await _waitForIroh(
              () => s.sender.attachmentAvailableLocally(s.id),
              reason: 'old network retained the recovery slot',
            );
            gate.complete();
            await Future<void>.delayed(Duration.zero);
            expect(await s.spool.readAsBytes(), Uint8List(400 * 1024));
            expect(s.sender.attachmentAvailableLocally(s.id), isTrue);
            return;
          }
          // A stalled transport must not keep the reservation or temporary
          // file alive, and its late reply cannot revive the transfer.
          if (!gate.isCompleted) gate.complete();
          await Future<void>.delayed(Duration.zero);
          expect(s.sender.attachmentAvailableLocally(s.id), isFalse);
          if (action == 'expiry') expect(s.relay.blobDeletes, isEmpty);
          if (action == 'replace') {
            expect(await s.spool.readAsBytes(), [1, 2, 3]);
          } else {
            expect(await s.spool.exists(), isFalse);
          }
          if (action == 'delete' || action == 'cancel') {
            expect((await s.vault.load()).transferSessions, isEmpty);
          }
        },
      );
    }

    test('missing spool keeps copies on mismatched terminal receipts', () async {
      final s = await missingSpool(online: true, changedPeer: true);
      expect(s.relay.blobs, hasLength(4));
      for (final kind in ['attachment_complete', 'attachment_cancel']) {
        await terminalEvent(s.receiver!, s.sender, s.id, kind);
        await s.sender.flushPendingChanges();
        expect(s.sender.transferSnapshotFor(s.id)?.phase, TransferPhase.failed);
        expect((await s.vault.load()).transferSessions.single.id, s.id);
        expect(s.relay.blobDeletes, isEmpty);
        expect(s.relay.blobs, hasLength(4));
      }
      await s.sender.cancelAttachmentById(s.id);
      await _waitForIroh(() => s.relay.blobs.isEmpty);
      expect((await s.vault.load()).transferSessions, isEmpty);
    });

    test('missing spool still accepts actual recipient completion', () async {
      final s = await missingSpool(online: true);
      final receiver = s.receiver!;
      await _waitForIroh(() {
        unawaited(receiver.pollNow());
        return receiver.attachmentAwaitingAcceptance(s.id) &&
            (receiver.blockSourcesForTesting(s.id)?.sources.length ?? 0) > 1;
      }, reason: 'recipient has no announcement');
      await receiver.acceptIncomingAttachment(s.id);
      await _waitForIroh(
        () {
          unawaited(receiver.pollNow());
          unawaited(s.sender.pollNow());
          return s.sender.transferSnapshotFor(s.id)?.phase ==
              TransferPhase.completed;
        },
        reason: 'completion did not settle missing spool',
        timeout: const Duration(seconds: 30),
      );
      expect(
        s.relay.storedEnvelopes.where((e) => e.kind == 'attachment_cancel'),
        isEmpty,
      );
      expect(receiver.attachmentAvailableLocally(s.id), isTrue);
      await s.sender.flushPendingChanges();
      expect((await s.vault.load()).transferSessions, isEmpty);
      expect(s.relay.blobs, isEmpty);
      s.sender.retryAttachment(s.id);
      expect(await s.spool.exists(), isFalse);
    });

    for (final mode in [
      'partial', 'promoted', 'legacy missing tally', 'corrupt', 'paused', 'owner', 'session',
      'publication', 'publication failure', 'reoffer', 'relay sender',
    ]) {
      test('direct file checkpoint recovers $mode', () async {
        final relay = _FakeRelayClient();
        final root = _tempDirRemovedAfterTest('direct-checkpoint-');
        final vault = _HeldFilePublication();
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        addTearDown(alice.dispose);
        Future<MessengerController> receiver(bool create) => _createController(
          relayClient: relay,
          displayName: 'Bob',
          vaultStore: vault,
          createIdentity: create,
          attachmentRootProvider: () async => root,
        );
        final bob = await receiver(true);
        await _pairControllers(alice, bob);
        relay.shouldFailStore = (_, _, _, _, e) => e.kind == 'attachment_chunk_request';
        final bytes = Uint8List.fromList(List.generate(220000, (i) => i % 251));
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: bytes,
          fileName: 'direct.bin',
        );
        await _waitForIroh(() {
          unawaited(bob.pollNow());
          return vault._snapshot.transferSessions.isNotEmpty;
        });
        final id = vault._snapshot.transferSessions.single.id;
        if (bob.attachmentAwaitingAcceptance(id)) {
          await bob.acceptIncomingAttachment(id);
        }
        await bob.flushPendingChanges();
        bob.dispose();
        await bob.flushPendingChanges();
        final session = vault._snapshot.transferSessions.single;
        expect(session.relativePath, isNotEmpty);
        final descriptor = session.attachment;
        final partial = File(p.join(root.path, session.relativePath));
        final bad = mode == 'corrupt';
        final paused = mode == 'paused';
        await partial.writeAsBytes(bad ? Uint8List(bytes.length) : bytes, flush: true);
        if (mode != 'partial') {
          await partial.rename(p.join(root.path, 'cache',
              attachmentStorageKey('sha256:${descriptor.fileHashBase64}')));
        }
        final checkpoint = session.copyWith(
          relayBlobOffer: mode == 'relay sender' ? {
            'attachmentId': id,
            'peerSigningKey': 'previous',
            'peerPublicKey': alice.identity!.publicKeyBase64,
          } : null,
          state: paused ? TransferState.paused : TransferState.transferring,
          pausedByMe: paused,
          completedChunks: List.generate(descriptor.effectiveChunkCount, (i) => i),
          bytesTransferred: bytes.length,
        );
        final image = vault._snapshot.copyWith(transferSessions: [checkpoint]).toJson();
        if (mode == 'legacy missing tally') {
          (image['transferSessions'] as List).single.remove('bytesTransferred');
        }
        vault._snapshot = VaultSnapshot.fromJson(image);
        final changed = mode == 'owner' || mode == 'session';
        if (changed) {
          final data = jsonDecode(jsonEncode(vault._snapshot.toJson()));
          if (mode == 'owner') {
            data['identity']['deviceId'] = 'another-device';
          } else {
            data['transferSessions'].single['attachment']['encryptionKeyBase64'] =
                base64Encode(Uint8List(32));
          }
          vault._snapshot = VaultSnapshot.fromJson(data);
        }
        final publication = mode.startsWith('publication');
        if (publication) {
          vault.target = id;
          vault.failPublication = mode == 'publication failure';
          addTearDown(() {
            if (!vault.release.isCompleted) vault.release.complete();
          });
        }
        var again = await receiver(false);
        addTearDown(() => again.dispose());
        Iterable<RelayEnvelope> completions() =>
            relay.storedEnvelopes.where((e) => e.kind == 'attachment_complete');
        if (publication) {
          final first = await vault.entered.future.timeout(
            const Duration(seconds: 5),
          );
          final pending = first.pendingAckDeliveries.where(
            (e) => e.kind == PendingAckKind.attachmentComplete,
          );
          expect(pending, hasLength(1));
          expect(
            jsonDecode(pending.single.payload!.plaintext)['attachmentId'],
            id,
          );
          expect(
            first.attachmentCacheReferences.any(
              (ref) => ref.attachmentId == id,
            ),
            isTrue,
          );
          if (vault.failPublication) {
            vault.release.complete();
            await vault.failed.future.timeout(const Duration(seconds: 5));
            await _waitForIroh(
              () => again.pendingAckDeliveriesForTesting.any(
                (entry) =>
                    entry.kind == PendingAckKind.attachmentComplete &&
                    entry.attempts == 0,
              ),
            );
            expect(completions(), isEmpty);
            expect((await vault.load()).transferSessions.single.id, id);
          } else {
            await again.retryPendingAckDeliveriesForTesting();
            expect(completions(), isEmpty);
            // Restart from the first save that retired the full bitmap.
            again.dispose();
            vault.release.complete();
            await again.flushPendingChanges();
            expect(completions(), isEmpty);
            vault._snapshot = VaultSnapshot.fromJson(
              jsonDecode(jsonEncode(first.toJson())),
            );
            again = await receiver(false);
          }
          await again.retryPendingAckDeliveriesForTesting();
          await _waitForIroh(() => completions().isNotEmpty);
          expect(
            completions().single.messageId,
            pending.single.payload!.messageId,
          );
        }
        if (paused) {
          expect(again.pauseStateFor(id)?.pausedByMe, isTrue);
          expect(again.attachmentAvailableLocally(id), isFalse);
          expect(await again.attachmentCachePathFor(id), isNull);
          await again.resumeAttachment(id);
        }
        if (mode == 'relay sender') {
          await _waitForIroh(
            () =>
                again.transferSnapshotFor(id)?.phase != TransferPhase.verifying,
          );
          await again.flushPendingChanges();
          expect(again.attachmentAvailableLocally(id), isFalse);
          expect(completions(), isEmpty);
          expect((await vault.load()).transferSessions.single.id, id);
          return;
        }
        if (bad || changed) {
          if (bad) {
            await _waitForIroh(() => again.attachmentAwaitingAcceptance(id));
            await again.flushPendingChanges();
            again.dispose();
            await again.flushPendingChanges();
            again = await receiver(false);
            expect(again.attachmentAwaitingAcceptance(id), isTrue);
          }
          await again.flushPendingChanges();
          expect(again.attachmentAvailableLocally(id), isFalse);
          expect(await again.attachmentCachePathFor(id), isNull);
          expect(relay.storedEnvelopes.where((e) => e.kind == 'attachment_complete'), isEmpty);
          return;
        }
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          return again.attachmentAvailableLocally(id) &&
              alice.transferSnapshotFor(id)?.phase == TransferPhase.completed;
        }, reason: 'direct verification or sender confirmation did not resume');
        expect(await File((await again.attachmentCachePathFor(id))!).readAsBytes(), bytes);
        await again.flushPendingChanges();
        expect((await vault.load()).transferSessions, isEmpty);
        if (mode == 'reoffer') {
          final sender = alice.identity!;
          final crypto = CryptoService(identityProvider: () => sender);
          final recipient = again.identity!.deviceId;
          Future<void> reoffer(bool changed) async {
            final envelope = await crypto.encryptPayloadEnvelope(
              kind: 'attachment_offer',
              messageId: 'again-$changed',
              conversationId: crypto.conversationIdFor(recipient),
              senderAccountId: sender.accountId,
              senderDeviceId: sender.deviceId,
              recipientDeviceId: recipient,
              contact: alice.contacts.single,
              plaintext: jsonEncode({
                'descriptor': {
                  ...descriptor.toJson(),
                  if (changed) 'fileHashBase64': base64Encode(Uint8List(32)),
                },
                'parentMessageId': session.messageId,
              }),
            );
            expect(await again.processEnvelopesForTesting([envelope]), 1);
          }

          final before = completions().length;
          final gate = Completer<void>();
          relay.storeGateFor = (e) =>
              e.kind == 'attachment_complete' ? gate.future : null;
          Iterable<PendingAckDelivery> pending() =>
              again.pendingAckDeliveriesForTesting.where(
                (entry) => entry.kind == PendingAckKind.attachmentComplete,
              );
          try {
            await reoffer(true);
            expect(pending(), isEmpty);
            await reoffer(false);
            expect(pending(), hasLength(1));
          } finally {
            gate.complete();
          }
          await _waitForIroh(() => completions().length > before);
          expect(completions().length, before + 1);
        }
      });
    }

    for (final mode in [
      'spool',
      'receipt',
      'promoted',
      'wrong bytes',
      'owner',
      'session',
      'paused',
    ]) {
      const title =
          'a restarted sender offers its private copy after source removal';
      test('$title: $mode', () async {
        final relay = _FakeRelayClient();
        final root = await Directory.systemTemp.createTemp('conest-outgoing-');
        addTearDown(() => root.delete(recursive: true));
        final vault = _MemoryVaultStore();
        final sender = await _createController(
          relayClient: relay,
          displayName: 'sender',
          vaultStore: vault,
          attachmentRootProvider: () async => root,
        );
        final receiver = await _createController(
          relayClient: relay,
          displayName: 'receiver',
        );
        addTearDown(receiver.dispose);
        await _pairControllers(sender, receiver);
        final original = Uint8List.fromList(
          List.generate(250000, (i) => i % 251),
        );
        final source = await File(
          '${root.path}/selected.bin',
        ).writeAsBytes(original);
        relay.shouldFailStore = (_, _, _, _, e) => e.kind == 'attachment_offer';
        await sender.sendAttachmentSource(
          contact: sender.contacts.single,
          source: StagedAttachment(
            id: 'selection',
            filePath: source.path,
            sizeBytes: original.length,
            fileName: 'selection.bin',
            mimeType: 'application/octet-stream',
          ),
        );
        await sender.flushPendingChanges();
        final stored = await vault.load();
        final session = stored.transferSessions.single;
        expect(session.sourceKind, TransferSourceKind.privateSpool);
        final peer = receiver.identity!.deviceId;
        expect(
          sender
              .messagesFor(peer)
              .singleWhere((m) => m.attachment?.id == session.id)
              .state,
          isNot(DeliveryState.delivered),
        );
        int blocks() => relay.storedEnvelopes
            .where((e) => e.kind == 'attachment_chunk')
            .length;
        if (mode == 'receipt') {
          // Deliver normally, but restore the pending vault snapshot below.
          relay.shouldFailStore = null;
          sender.retryAttachment(session.id);
          await _waitForIroh(() {
            unawaited(receiver.pollNow());
            unawaited(sender.pollNow());
            if (receiver.attachmentAwaitingAcceptance(session.id)) {
              unawaited(receiver.acceptIncomingAttachment(session.id));
            }
            return sender.transferSnapshotFor(session.id)?.phase ==
                TransferPhase.completed;
          });
          expect(receiver.attachmentAvailableLocally(session.id), isTrue);
        }
        final before = blocks();
        sender.dispose();
        await source.delete();
        relay.shouldFailStore = null;
        final restored = _MemoryVaultStore();
        final data = jsonDecode(jsonEncode(stored.toJson()));
        final hash = session.attachment.fileHashBase64;
        final cached = File(
          p.join(root.path, 'cache', attachmentStorageKey('sha256:$hash')),
        );
        if (mode != 'spool' && mode != 'receipt') {
          // Simulate process loss between promotion and the vault commit.
          await File(
            p.join(root.path, session.relativePath),
          ).rename(cached.path);
          if (mode == 'wrong bytes') {
            await cached.writeAsBytes(Uint8List(original.length));
          }
          if (mode == 'owner') {
            data['identity']['deviceId'] = 'another-device';
          }
          if (mode == 'session') {
            data['transferSessions']
                .single['attachment']['encryptionKeyBase64'] = base64Encode(
              Uint8List(32),
            );
          }
          if (mode == 'paused') {
            data['transferSessions'].single['pausedByMe'] = true;
            data['transferSessions'].single['state'] = 'paused';
          }
        }
        await restored.save(VaultSnapshot.fromJson(data));
        final resumed = await _createController(
          relayClient: relay,
          displayName: 'unused',
          createIdentity: false,
          vaultStore: restored,
          attachmentRootProvider: () async => root,
        );
        addTearDown(resumed.dispose);
        expect(
          resumed.transferSnapshotFor(session.id)?.phase,
          isNot(TransferPhase.completed),
        );
        if (mode != 'spool' && mode != 'promoted' && mode != 'receipt') {
          expect(
            resumed.transferSnapshotFor(session.id)?.phase,
            mode == 'paused' ? TransferPhase.paused : TransferPhase.failed,
          );
          expect(
            relay.storedEnvelopes.where((e) => e.kind == 'attachment_offer'),
            isEmpty,
          );
          expect(await cached.exists(), isTrue);
          return;
        }
        expect(resumed.attachmentAvailableLocally(session.id), isTrue);
        expect(
          resumed.transferSnapshotFor(session.id)?.phase,
          isNot(TransferPhase.failed),
        );
        await _waitForIroh(
          () {
            unawaited(receiver.pollNow());
            unawaited(resumed.pollNow());
            if (receiver.attachmentAwaitingAcceptance(session.id)) {
              unawaited(receiver.acceptIncomingAttachment(session.id));
            }
            return receiver.attachmentAvailableLocally(session.id) &&
                resumed
                    .messagesFor(peer)
                    .any(
                      (m) =>
                          m.attachment?.id == session.id &&
                          m.state == DeliveryState.delivered,
                    );
          },
          reason: 'a restored offer should resume from the spool',
          timeout: const Duration(seconds: 30),
        );
        expect(
          await File(
            (await receiver.attachmentCachePathFor(session.id))!,
          ).readAsBytes(),
          original,
        );
        expect(
          receiver
              .messagesFor(resumed.identity!.deviceId)
              .where((m) => m.attachment?.id == session.id),
          hasLength(1),
        );
        if (mode == 'receipt') expect(blocks(), before);
        if (mode == 'promoted' || mode == 'receipt') {
          expect(await cached.readAsBytes(), original);
          await resumed.flushPendingChanges();
          expect((await restored.load()).transferSessions, isEmpty);
        }
      }, timeout: const Timeout(Duration(seconds: 90)));
    }

    test(
      'an updated replica preserves only unchanged active relay grants',
      () async {
        final vault = _MemoryVaultStore();
        final s = await offlineSender(accept: false, restartVault: vault);
        final hold = Completer<void>();
        addTearDown(() {
          if (!hold.isCompleted) hold.complete();
          s.alice.dispose();
          s.bob.dispose();
        });
        await s.alice.flushPendingChanges();
        final session = (await vault.load()).transferSessions.single;
        final offer = session.relayBlobOffer!;
        final peer = s.bob.identity!.deviceId;
        s.relay.blobReadGate = hold.future;
        await s.alice.acceptIncomingAttachment(s.id);
        await _waitForIroh(() => s.relay.blobGets > 0);
        final set = s.alice.blockSourcesForTesting(s.id)!;
        final source = set.sources.firstWhere(
          (route) => route.route == SourceRoute.relayBlob,
        );
        final index = List.generate(
          session.attachment.effectiveChunkCount,
          (index) => index,
        ).firstWhere((index) => set.requestTurn(index, source) != null);
        final original = set.requestTurn(index, source)!;
        s.alice.handleBlobAnnouncementForTesting(peer, {
          ...offer,
          'relays': [source.id, 'not-configured'],
        });
        expect(set.requestTurn(index, source), same(original));
        expect(
          set.contains(const BlockSource.relayBlob('not-configured')),
          isFalse,
        );
        s.alice.handleBlobAnnouncementForTesting(peer, {
          ...offer,
          'relayExpiryMs': {
            source.id: DateTime.now()
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
          },
        });
        expect(set.requestTurn(index, source), isNot(same(original)));
        hold.complete();
        await _waitForIroh(
          () => s.alice.attachmentAvailableLocally(s.id),
          timeout: const Duration(seconds: 30),
        );
        final path = await s.alice.attachmentCachePathFor(s.id);
        expect(await File(path!).readAsBytes(), s.bytes);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'a late relay reply cannot commit a paused or replaced read',
      () async {
        final s = await offlineSender(
          accept: false,
          restartVault: _MemoryVaultStore(),
        );
        final hold = Completer<void>();
        addTearDown(() {
          if (!hold.isCompleted) hold.complete();
          s.alice.dispose();
          s.bob.dispose();
        });
        s.relay.blobReadGate = hold.future;
        await s.alice.acceptIncomingAttachment(s.id);
        await _waitForIroh(() => s.relay.blobGets > 0);
        final set = s.alice.blockSourcesForTesting(s.id)!;
        final source = set.sources.firstWhere(
          (s) => s.route == SourceRoute.relayBlob,
        );
        expect(set.inFlightOn(source), greaterThan(0));
        await s.alice.pauseAttachment(s.id);
        expect(set.inFlightOn(source), 0);
        hold.complete();
        await Future<void>.delayed(Duration.zero);
        expect(s.alice.attachmentTransferProgress(s.id), 0);
        expect(set.deliveredBy(source), 0);
        expect(s.alice.attachmentAvailableLocally(s.id), isFalse);
        await s.alice.resumeAttachment(s.id);
        await _waitForIroh(
          () => s.alice.attachmentAvailableLocally(s.id),
          timeout: const Duration(seconds: 30),
        );
        expect(
          await File((await s.alice.attachmentCachePathFor(s.id))!).readAsBytes(),
          s.bytes,
        );
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'relay reads wait for durable receiver publication before completion',
      () async {
        final vault = _HeldFilePublication();
        final s = await offlineSender(accept: false, restartVault: vault);
        final releaseSend = Completer<void>();
        addTearDown(() async {
          if (!releaseSend.isCompleted) releaseSend.complete();
          if (!vault.release.isCompleted) vault.release.complete();
          s.alice.dispose();
          s.bob.dispose();
          await s.alice.flushPendingChanges();
        });
        await s.alice.flushPendingChanges();
        final offer =
            (await vault.load()).transferSessions.single.relayBlobOffer!;
        final sender = s.alice.contacts.single;
        expect(offer['peerSigningKey'], sender.signingPublicKeyBase64);
        expect(offer['peerPublicKey'], sender.publicKeyBase64);
        vault.target = s.id;
        final sends = <String>[];
        s.relay.storeGateFor = (envelope) {
          if (envelope.kind != 'attachment_complete') return null;
          sends.add(envelope.messageId);
          return releaseSend.future;
        };
        await s.alice.acceptIncomingAttachment(s.id);
        final saved = await vault.entered.future.timeout(
          const Duration(seconds: 10),
        );
        expect(s.relay.blobGets, greaterThanOrEqualTo(4));
        expect(
          await File(
            (await s.alice.attachmentCachePathFor(s.id))!,
          ).readAsBytes(),
          s.bytes,
        );
        final queued = saved.pendingAckDeliveries.singleWhere(
          (e) => e.kind == PendingAckKind.attachmentComplete,
        );
        expect(sends, isEmpty);
        expect(
          s.bob.transferSnapshotFor(s.id)?.phase,
          isNot(TransferPhase.completed),
        );
        vault.release.complete();
        await _waitForIroh(() => sends.isNotEmpty);
        await s.alice.retryPendingAckDeliveriesForTesting().timeout(
          const Duration(seconds: 3),
        );
        expect(sends, [queued.acknowledgedMessageId]);
        releaseSend.complete();
        await _waitForIroh(() {
          unawaited(s.bob.pollNow());
          return s.bob.transferSnapshotFor(s.id)?.phase ==
              TransferPhase.completed;
        });
        expect(sends, [queued.acknowledgedMessageId]);
      },
    );

    test(
      'a saved announcement cannot restore a changed relay identity',
      () async {
        final vault = _MemoryVaultStore();
        final s = await offlineSender(accept: false, restartVault: vault);
        await s.alice.flushPendingChanges();
        s.bob.dispose();
        s.alice.dispose();
        final data = jsonDecode(jsonEncode((await vault.load()).toJson()));
        final offer = data['transferSessions'].single['relayBlobOffer'];
        final pins = offer['pins'] as Map;
        expect(pins, isNotEmpty);
        pins.updateAll((k, v) => 'replaced');
        final restored = _MemoryVaultStore();
        await restored.save(VaultSnapshot.fromJson(data));
        final receiver = await _createController(
          relayClient: s.relay,
          displayName: 'unused',
          createIdentity: false,
          vaultStore: restored,
        );
        addTearDown(receiver.dispose);
        expect(receiver.blockSourcesForTesting(s.id)?.sources.length, 1);
        expect(s.relay.blobGets, 0);
      },
    );

    test(
      'saved relay reads distinguish a renewed pairing from a revived contact',
      () async {
        final vault = _MemoryVaultStore();
        final s = await offlineSender(accept: false, restartVault: vault);
        await s.alice.flushPendingChanges();
        s.bob.dispose();
        s.alice.dispose();
        final saved = await vault.load();
        final peer = saved.contacts.single;
        final session = saved.transferSessions.single;
        final offer = session.relayBlobOffer!;
        expect(offer['peerBinding'], isNotEmpty);
        for (final change in ['revived', 'pairing', 'legacy', 'malformed']) {
          final contact = switch (change) {
            'revived' => peer.copyWith(
              revivedAt: peer.trustedAt.add(const Duration(seconds: 1)),
            ),
            'pairing' => peer.copyWith(pairingRequestId: 'approved-update'),
            _ => peer,
          };
          final grant = {...offer};
          if (change == 'legacy') grant.remove('peerBinding');
          if (change == 'malformed') grant['peerBinding'] = null;
          final restored = _MemoryVaultStore();
          final snapshot = saved.copyWith(
            contacts: [contact],
            transferSessions: [session.copyWith(relayBlobOffer: grant)],
          );
          await restored.save(
            VaultSnapshot.fromJson(jsonDecode(jsonEncode(snapshot.toJson()))),
          );
          final receiver = await _createController(
            relayClient: s.relay,
            displayName: 'unused',
            createIdentity: false,
            vaultStore: restored,
          );
          try {
            expect(
              receiver.blockSourcesForTesting(s.id)?.sources.length,
              change == 'revived' || change == 'malformed'
                  ? equals(1)
                  : greaterThan(1),
              reason: change,
            );
            expect(s.relay.blobGets, 0);
          } finally {
            receiver.dispose();
          }
        }
      },
    );

    test(
      'a manual download survives restart with the sender offline',
      () async {
        final vault = _MemoryVaultStore();
        final s = await offlineSender(accept: false, restartVault: vault);
        final senderId = s.bob.identity!.deviceId;
        await s.alice.flushPendingChanges();
        s.bob.dispose();
        s.alice.dispose();
        // Round trip the stored data, without retaining in-memory grant objects.
        final restored = _MemoryVaultStore();
        await restored.save(
          VaultSnapshot.fromJson(
            jsonDecode(jsonEncode((await vault.load()).toJson())),
          ),
        );
        final receiver = await _createController(
          relayClient: s.relay,
          displayName: 'unused',
          createIdentity: false,
          vaultStore: restored,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(receiver.dispose);
        expect(receiver.attachmentAwaitingAcceptance(s.id), isTrue);
        expect(s.relay.blobGets, 0);
        expect(
          receiver.blockSourcesForTesting(s.id)?.sources.length,
          greaterThan(1),
        );
        await receiver.acceptIncomingAttachment(s.id);
        await _waitForIroh(
          () {
            unawaited(receiver.pollNow());
            return receiver.attachmentAvailableLocally(s.id);
          },
          reason: 'the relay alone should finish the saved offer',
          timeout: const Duration(seconds: 30),
        );
        expect(
          await File(
            (await receiver.attachmentCachePathFor(s.id))!,
          ).readAsBytes(),
          s.bytes,
        );
        expect(s.relay.blobGets, greaterThanOrEqualTo(4));
        expect(
          receiver.messagesFor(senderId).where((m) => m.attachment?.id == s.id),
          hasLength(1),
        );
        await receiver.flushPendingChanges();
        expect(
          (await restored.load()).transferSessions.where((e) => e.id == s.id),
          isEmpty,
        );
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a receiver that cannot reach the sender gets the file from '
        'blobs alone', () async {
      final s = await offlineSender();
      await _waitForIroh(
        () {
          unawaited(s.alice.pollNow());
          return s.alice.attachmentAvailableLocally(s.id);
        },
        reason:
            'the file did not arrive from blobs: '
            '${s.alice.recentDebugLog.reversed.take(6).join(' | ')}',
        timeout: const Duration(seconds: 30),
      );
      expect(
        await File((await s.alice.attachmentCachePathFor(s.id))!).readAsBytes(),
        s.bytes,
      );
      expect(s.relay.blobGets, greaterThanOrEqualTo(4));
      // One random read secret for the file, long enough to be unguessable.
      final secrets = s.relay.blobSecrets.values.toSet();
      expect(secrets, hasLength(1));
      expect(secrets.single.length, greaterThanOrEqualTo(32));
      // The relay holds ciphertext, never the file.
      expect(
        s.relay.blobs.values.any((blob) => blob.length == 128 * 1024 + 16),
        isTrue,
      );
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('a tampered blob is refused, the relay dropped for the file, and '
        'the sender serves it once reachable', () async {
      final allowBlobReads = Completer<void>();
      final relay = _FakeRelayClient()
        ..blobReadGate = allowBlobReads.future
        ..tamperBlobs = (bytes) => bytes..[5] ^= 1;
      final saved = MessengerController.blobLeaveDelay;
      MessengerController.blobLeaveDelay = Duration.zero;
      addTearDown(() => MessengerController.blobLeaveDelay = saved);
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      addTearDown(() {
        if (!allowBlobReads.isCompleted) allowBlobReads.complete();
      });
      await _pairControllers(alice, bob);
      for (final c in [alice, bob]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.contacts.single.featureCapabilities.contains(
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        },
        reason: 'Bob did not learn what Alice can do',
        timeout: const Duration(seconds: 20),
      );
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' ||
          envelope.kind == 'attachment_chunk';
      final bytes = Uint8List(400 * 1024)..fillRange(0, 400 * 1024, 9);
      for (var i = 0; i < bytes.length; i += 7) {
        bytes[i] = i & 0xff;
      }
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: bytes,
        fileName: 'tampered.bin',
      );
      final bobId = bob.identity!.deviceId;
      String? id;
      BlockSourceSet? sources;
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          final m = alice
              .messagesFor(bobId)
              .where((m) => m.attachment?.fileName == 'tampered.bin')
              .firstOrNull;
          id = m?.attachment?.id;
          if (id != null && alice.attachmentAwaitingAcceptance(id!)) {
            unawaited(alice.acceptIncomingAttachment(id!));
          }
          unawaited(bob.pollNow());
          sources = id == null ? null : alice.blockSourcesForTesting(id!);
          return sources != null && sources!.sources.length > 1;
        },
        timeout: const Duration(seconds: 45),
        reason: 'the relay did not become a source',
      );
      final blobSource = sources!.sources.last;
      expect(blobSource.route, SourceRoute.relayBlob);
      // A fast rejection may remove the relay between source polls. Hold
      // its response until registration is observed, then test rejection.
      allowBlobReads.complete();
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          return sources!.wasDropped(blobSource);
        },
        reason: 'the tampered blob was not refused',
        timeout: const Duration(seconds: 30),
      );
      expect(relay.blobGets, greaterThan(0));
      expect(alice.attachmentAvailableLocally(id!), isFalse);
      expect(sources!.deliveredBy(blobSource), 0);
      // The sender is reachable again: the file comes from it.
      relay.shouldFailStore = null;
      alice.onConnectivityChanged(interfaceLabel: 'back');
      bob.onConnectivityChanged(interfaceLabel: 'back');
      await _waitForIroh(
        () {
          unawaited(bob.pollNow());
          unawaited(alice.pollNow());
          return alice.attachmentAvailableLocally(id!);
        },
        reason:
            'the sender did not serve the file: ${alice.inboundTransferDebugForTesting(id!)} sources=${sources!.sources} aliceLog=${alice.recentDebugLog.reversed.take(8).join(' | ')} bobLog=${bob.recentDebugLog.reversed.take(5).join(' | ')}',
        timeout: const Duration(seconds: 60),
      );
      expect(
        await File((await alice.attachmentCachePathFor(id!))!).readAsBytes(),
        bytes,
      );
    }, timeout: const Timeout(Duration(seconds: 150)));

    test(
      'the sender takes its blobs back when the receiver declines',
      () async {
        final s = await offlineSender(accept: false);
        expect(s.relay.blobs.length, greaterThanOrEqualTo(4));
        expect(s.relay.blobSecrets.length, s.relay.blobs.length);
        // The network is back, so the cancel can reach the sender.
        s.relay.shouldFailStore = null;
        s.alice.onConnectivityChanged(interfaceLabel: 'back');
        s.bob.onConnectivityChanged(interfaceLabel: 'back');
        await s.alice.cancelTransfer(s.id);
        await _waitForIroh(
          () {
            unawaited(s.alice.pollNow());
            unawaited(s.bob.pollNow());
            return s.relay.blobs.isEmpty;
          },
          reason: 'the blobs stayed on the relay: ${s.relay.blobs.length}',
          timeout: const Duration(seconds: 30),
        );
        expect(s.relay.blobDeletes, isNotEmpty);
        // One request for the file's blocks, not one for each.
        expect(
          s.relay.blobDeleteBatches.length,
          lessThan(s.relay.blobDeletes.length),
        );
        // One request for the file's blocks, not one for each.
        expect(
          s.relay.blobDeleteBatches.length,
          lessThan(s.relay.blobDeletes.length),
        );
        expect(s.bob.leftBlobCountForTesting(s.id), 0);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a blob the relay skipped as busy is asked for again, and the other '
        'blobs are not held up', () async {
      final saved = MessengerController.blobSlowAfter;
      MessengerController.blobSlowAfter = const Duration(seconds: 1);
      addTearDown(() => MessengerController.blobSlowAfter = saved);
      final s = await offlineSender(accept: false, holdGets: true);
      final busy = s.relay.blobs.keys.first;
      // Busy for each relay's first request (the file is on up to two).
      s.relay.blobDeleteBusyTimes[busy] = 2;
      s.relay.shouldFailStore = null;
      s.alice.onConnectivityChanged(interfaceLabel: 'back');
      s.bob.onConnectivityChanged(interfaceLabel: 'back');
      await s.alice.cancelTransfer(s.id);
      await _waitForIroh(
        () {
          unawaited(s.alice.pollNow());
          unawaited(s.bob.pollNow());
          return s.relay.blobs.isEmpty;
        },
        reason: 'blobs stayed: ${s.relay.blobs.length}',
        timeout: const Duration(seconds: 30),
      );
      expect(s.relay.blobDeletes, contains(busy));
      // The others went in the first request, the busy one in a second.
      expect(s.relay.blobDeleteBatches.length, greaterThanOrEqualTo(2));
    }, timeout: const Timeout(Duration(seconds: 90)));

    test(
      'the sender takes its blobs back when the receiver declines',
      () async {
        final s = await offlineSender(accept: false);
        expect(s.relay.blobs.length, greaterThanOrEqualTo(4));
        expect(s.relay.blobSecrets.length, s.relay.blobs.length);
        // The network is back, so the cancel can reach the sender.
        s.relay.shouldFailStore = null;
        s.alice.onConnectivityChanged(interfaceLabel: 'back');
        s.bob.onConnectivityChanged(interfaceLabel: 'back');
        await s.alice.cancelTransfer(s.id);
        await _waitForIroh(
          () {
            unawaited(s.alice.pollNow());
            unawaited(s.bob.pollNow());
            return s.relay.blobs.isEmpty;
          },
          reason: 'the blobs stayed on the relay: ${s.relay.blobs.length}',
          timeout: const Duration(seconds: 30),
        );
        expect(s.relay.blobDeletes, isNotEmpty);
        // One request for the file's blocks, not one for each.
        expect(
          s.relay.blobDeleteBatches.length,
          lessThan(s.relay.blobDeletes.length),
        );
        // One request for the file's blocks, not one for each.
        expect(
          s.relay.blobDeleteBatches.length,
          lessThan(s.relay.blobDeletes.length),
        );
        expect(s.bob.leftBlobCountForTesting(s.id), 0);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a blob the relay skipped as busy is asked for again, and the other '
        'blobs are not held up', () async {
      final saved = MessengerController.blobSlowAfter;
      MessengerController.blobSlowAfter = const Duration(seconds: 1);
      addTearDown(() => MessengerController.blobSlowAfter = saved);
      final s = await offlineSender(accept: false, holdGets: true);
      final busy = s.relay.blobs.keys.first;
      // Busy for each relay's first request (the file is on up to two).
      s.relay.blobDeleteBusyTimes[busy] = 2;
      s.relay.shouldFailStore = null;
      s.alice.onConnectivityChanged(interfaceLabel: 'back');
      s.bob.onConnectivityChanged(interfaceLabel: 'back');
      await s.alice.cancelTransfer(s.id);
      await _waitForIroh(
        () {
          unawaited(s.alice.pollNow());
          unawaited(s.bob.pollNow());
          return s.relay.blobs.isEmpty;
        },
        reason: 'blobs stayed: ${s.relay.blobs.length}',
        timeout: const Duration(seconds: 30),
      );
      expect(s.relay.blobDeletes, contains(busy));
      // The others went in the first request, the busy one in a second.
      expect(s.relay.blobDeleteBatches.length, greaterThanOrEqualTo(2));
    }, timeout: const Timeout(Duration(seconds: 90)));

    test(
      'the sender takes its blobs back once the file is complete',
      () async {
        final s = await offlineSender();
        await _waitForIroh(
          () {
            unawaited(s.alice.pollNow());
            return s.alice.attachmentAvailableLocally(s.id);
          },
          reason: 'the file did not arrive from blobs',
          timeout: const Duration(seconds: 30),
        );
        // The network is back, so the receiver's completion reaches the sender.
        s.relay.shouldFailStore = null;
        s.alice.onConnectivityChanged(interfaceLabel: 'back');
        s.bob.onConnectivityChanged(interfaceLabel: 'back');
        await _waitForIroh(
          () {
            unawaited(s.alice.pollNow());
            unawaited(s.bob.pollNow());
            return s.alice.attachmentAvailableLocally(s.id) &&
                s.relay.blobs.isEmpty;
          },
          reason:
              'the blobs stayed after completion: ${s.relay.blobs.length} '
              '${s.bob.recentDebugLog.reversed.take(5).join(' | ')}',
          timeout: const Duration(seconds: 40),
        );
        expect(s.bob.leftBlobCountForTesting(s.id), 0);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a receiver that stops fetching mid-transfer gets the file from '
        'blobs too', () async {
      final savedDelay = MessengerController.blobLeaveDelay;
      final savedSlow = MessengerController.blobSlowAfter;
      MessengerController.blobLeaveDelay = const Duration(seconds: 4);
      MessengerController.blobSlowAfter = const Duration(seconds: 1);
      addTearDown(() {
        MessengerController.blobLeaveDelay = savedDelay;
        MessengerController.blobSlowAfter = savedSlow;
      });
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      await _pairControllers(alice, bob);
      for (final c in [alice, bob]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.contacts.single.featureCapabilities.contains(
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        },
        reason: 'Bob did not learn what Alice can do',
        timeout: const Duration(seconds: 20),
      );
      // The receiver's first request gets through, then none does.
      var served = 0;
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' && ++served > 1;
      final bytes = Uint8List(400 * 1024);
      for (var i = 0; i < bytes.length; i += 5) {
        bytes[i] = (i * 29 + (i >> 8)) & 0xff;
      }
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: bytes,
        fileName: 'slow.bin',
      );
      final bobId = bob.identity!.deviceId;
      String? id;
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          id = alice
              .messagesFor(bobId)
              .where((m) => m.attachment?.fileName == 'slow.bin')
              .firstOrNull
              ?.attachment
              ?.id;
          if (id != null && alice.attachmentAwaitingAcceptance(id!)) {
            unawaited(alice.acceptIncomingAttachment(id!));
          }
          return id != null && alice.attachmentAvailableLocally(id!);
        },
        reason:
            'the slow receiver did not get the file: blobs=${relay.blobs.length} '
            'gets=${relay.blobGets} served=$served '
            'bob: ${bob.recentDebugLog.reversed.take(8).join(' | ')} '
            'alice: ${alice.recentDebugLog.reversed.take(8).join(' | ')}',
        timeout: const Duration(seconds: 25),
      );
      expect(served, greaterThan(1), reason: 'the receiver had started');
      expect(relay.blobGets, greaterThan(0));
      expect(
        await File((await alice.attachmentCachePathFor(id!))!).readAsBytes(),
        bytes,
      );
    }, timeout: const Timeout(Duration(seconds: 120)));

    test('a sender that restarts keeps the same read secret and the receiver '
        'still gets the file from blobs alone', () async {
      final s = await offlineSender(accept: false, holdGets: true);
      final first = s.alice.blobReadSecretForTesting(s.id);
      expect(first, isNotNull);
      expect(s.relay.blobSecretsSeen, hasLength(1));
      // The sender forgets what it left (a restart) and uploads again.
      s.bob.forgetLeftBlobsForTesting();
      await s.bob.leaveBlobsForTesting(s.id);
      expect(
        s.relay.blobSecretsSeen,
        hasLength(1),
        reason: 'the secret is derived from the file key, not drawn again',
      );
      await _waitForIroh(
        () {
          unawaited(s.alice.pollNow());
          return s.alice.blobReadSecretForTesting(s.id) == first;
        },
        reason: 'the second announcement did not arrive',
        timeout: const Duration(seconds: 20),
      );
      s.relay.holdBlobGets = false;
      await _waitForIroh(
        () {
          unawaited(s.alice.pollNow());
          return s.alice.attachmentAvailableLocally(s.id);
        },
        reason: 'the file did not arrive from blobs after the restart',
        timeout: const Duration(seconds: 30),
      );
      expect(
        await File((await s.alice.attachmentCachePathFor(s.id))!).readAsBytes(),
        s.bytes,
      );
    }, timeout: const Timeout(Duration(seconds: 90)));

    test(
      'a later announcement from the sender replaces the earlier one',
      () async {
        final s = await offlineSender(accept: false);
        final old = s.alice.blobReadSecretForTesting(s.id);
        final fresh = newReadSecret();
        expect(fresh, isNot(old));
        s.alice.handleBlobAnnouncementForTesting(s.bob.identity!.deviceId, {
          'attachmentId': s.id,
          'relays': [s.alice.identity!.configuredRelays.first.routeKey],
          'blobs': [for (var i = 0; i < 4; i++) '$i' * 64],
          'plain': [for (var i = 0; i < 4; i++) base64Encode(Uint8List(32))],
          'secret': fresh,
        });
        expect(s.alice.blobReadSecretForTesting(s.id), fresh);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('a file offered on a metered network gets its blobs once the network '
        'is unmetered', () async {
      final savedDelay = MessengerController.blobLeaveDelay;
      final savedSlow = MessengerController.blobSlowAfter;
      MessengerController.blobLeaveDelay = Duration.zero;
      MessengerController.blobSlowAfter = const Duration(seconds: 1);
      addTearDown(() {
        MessengerController.blobLeaveDelay = savedDelay;
        MessengerController.blobSlowAfter = savedSlow;
      });
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      await _pairControllers(alice, bob);
      for (final c in [alice, bob]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.contacts.single.featureCapabilities.contains(
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        },
        reason: 'Bob did not learn what Alice can do',
        timeout: const Duration(seconds: 20),
      );
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' ||
          envelope.kind == 'attachment_chunk';
      bob.onConnectivityChanged(interfaceLabel: 'mobile');
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: Uint8List(300 * 1024),
        fileName: 'metered.bin',
      );
      for (var i = 0; i < 30; i++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        relay.blobs,
        isEmpty,
        reason: 'nothing is uploaded on mobile data',
      );
      expect(
        bob.blobTimersArmedForTesting,
        0,
        reason: 'a file waiting for the network arms no timer',
      );
      bob.onConnectivityChanged(interfaceLabel: 'wifi');
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return relay.blobs.length >= 3;
        },
        reason: 'no blobs after the network became unmetered',
        timeout: const Duration(seconds: 30),
      );
    }, timeout: const Timeout(Duration(seconds: 90)));

    for (final replace in [false, true]) {
      test('relay registration held during publication (replace $replace)', () async {
        final vault = _HeldRelayRegistration();
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          internetRelayHost: 'tcp://relay.example',
          vaultStore: vault,
        );
        addTearDown(controller.dispose);
        addTearDown(() {
          if (!vault.release.isCompleted) vault.release.complete();
        });
        final route = controller.identity!.configuredRelays.first;
        final first = controller.registerWithRelay(route);
        await vault.entered.future.timeout(const Duration(seconds: 5));
        expect(controller.relayRegisteredUntil(route), isNull);
        expect((await vault.load()).relayTokens, isEmpty);
        final joined = controller.registerWithRelay(route);
        await expectLater(
          controller.registerWithRelay(route, password: 'different'),
          throwsStateError,
        );
        await expectLater(
          controller.registerWithRelay(route, invite: 'another'),
          throwsStateError,
        );
        if (replace) {
          final failed = Future.wait([
            expectLater(first, throwsStateError),
            expectLater(joined, throwsStateError),
          ]);
          final remove = controller.removeRelay(route);
          bool configured() => controller.identity!.configuredRelays.any(
            (r) => r.routeKey == route.routeKey,
          );
          expect(configured(), isFalse);
          final restore = controller.addRelay(
            host: 'tcp://${route.host}',
            port: route.port,
          );
          await _waitForIroh(configured, reason: 'relay was not added back');
          vault.release.complete();
          await failed;
          await Future.wait([remove, restore]);
          expect(controller.relayRegisteredUntil(route), isNull);
          expect((await vault.load()).relayTokens, isEmpty);
          await controller.registerWithRelay(route);
        } else {
          vault.release.complete();
          await Future.wait([first, joined]);
        }
        expect(vault.attempts, replace ? 2 : 1);
        expect(controller.relayRegisteredUntil(route), isNotNull);
        expect((await vault.load()).relayTokens, hasLength(1));
      });
    }

    test(
      'without a registered relay no timer keeps running for blobs',
      () async {
        final savedDelay = MessengerController.blobLeaveDelay;
        MessengerController.blobLeaveDelay = Duration.zero;
        addTearDown(() => MessengerController.blobLeaveDelay = savedDelay);
        final relay = _FakeRelayClient();
        final bobVault = _FailingVaultStore();
        Future<MessengerController> make(String name) async {
          final controller = await _createController(
            relayClient: relay,
            displayName: name,
            vaultStore: name == 'Bob' ? bobVault : null,
            energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
          );
          addTearDown(controller.dispose);
          return controller;
        }

        final alice = await make('Alice');
        final bob = await make('Bob');
        await _pairControllers(alice, bob);
        // Only Alice registers: Bob has no token, so nowhere to leave blobs.
        await alice.registerWithRelay(alice.identity!.configuredRelays.first);
        await _waitForIroh(
          () {
            unawaited(alice.pollNow());
            unawaited(bob.pollNow());
            return bob.contacts.single.featureCapabilities.contains(
              ApplicationCapability.relayBlobAttachmentsV1,
            );
          },
          reason: 'Bob did not learn what Alice can do',
          timeout: const Duration(seconds: 20),
        );
        relay.shouldFailStore = (_, _, _, _, envelope) =>
            envelope.kind == 'attachment_chunk_request' ||
            envelope.kind == 'attachment_chunk';
        await bob.sendAttachment(
          contact: bob.contacts.single,
          bytes: Uint8List(300 * 1024),
          fileName: 'untokened.bin',
        );
        for (var i = 0; i < 20; i++) {
          await alice.pollNow();
          await bob.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(relay.blobs, isEmpty);
        expect(bob.blobTimersArmedForTesting, 0);
        // The outstanding offer should wake on the registration event.
        // No connectivity change, manual retry or poll is necessary.
        final route = bob.identity!.configuredRelays.first;
        await bob.flushPendingChanges();
        bobVault.failNextSave = true;
        await expectLater(
          bob.registerWithRelay(route),
          throwsA(isA<FileSystemException>()),
        );
        expect(bob.relayRegisteredUntil(route), isNull);
        expect((await bobVault.load()).relayTokens, isEmpty);
        expect(relay.blobs, isEmpty);
        expect(bob.blobTimersArmedForTesting, 0);
        await bob.registerWithRelay(route);
        await _waitForIroh(
          () => relay.blobs.length == 3 && !bob.hasActiveTransfer,
          reason: 'registration did not wake the parked upload',
        );
        expect(bob.blobTimersArmedForTesting, 0);
      },
    );

    test('on battery saver nothing is left on relays', () async {
      final saved = MessengerController.blobLeaveDelay;
      MessengerController.blobLeaveDelay = Duration.zero;
      addTearDown(() => MessengerController.blobLeaveDelay = saved);
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name, EnergyMode mode) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          energyPolicy: EnergyPolicy.fixed(mode),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice', EnergyMode.unconstrained);
      final bob = await make('Bob', EnergyMode.saver);
      await _pairControllers(alice, bob);
      for (final c in [alice, bob]) {
        await c.registerWithRelay(c.identity!.configuredRelays.first);
      }
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.contacts.single.featureCapabilities.contains(
            ApplicationCapability.relayBlobAttachmentsV1,
          );
        },
        reason: 'Bob did not learn what Alice can do',
        timeout: const Duration(seconds: 20),
      );
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' ||
          envelope.kind == 'attachment_chunk';
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: Uint8List(300 * 1024),
        fileName: 'saver.bin',
      );
      for (var i = 0; i < 40; i++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(relay.blobs, isEmpty);
    });

    test('an announcement is taken only from the sender', () async {
      final saved = MessengerController.blobLeaveDelay;
      MessengerController.blobLeaveDelay = const Duration(hours: 1);
      addTearDown(() => MessengerController.blobLeaveDelay = saved);
      final relay = _FakeRelayClient();
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await make('Alice');
      final bob = await make('Bob');
      final carol = await make('Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request' ||
          envelope.kind == 'attachment_chunk';
      await bob.sendAttachment(
        contact: bob.contacts.single,
        bytes: Uint8List(400 * 1024),
        fileName: 'who.bin',
      );
      final bobId = bob.identity!.deviceId;
      String? id;
      await _waitForIroh(
        () {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          id = alice
              .messagesFor(bobId)
              .where((m) => m.attachment?.fileName == 'who.bin')
              .firstOrNull
              ?.attachment
              ?.id;
          if (id != null && alice.attachmentAwaitingAcceptance(id!)) {
            unawaited(alice.acceptIncomingAttachment(id!));
          }
          return id != null && alice.blockSourcesForTesting(id!) != null;
        },
        reason: 'the offer did not arrive',
        timeout: const Duration(seconds: 20),
      );
      final announcement = {
        'attachmentId': id,
        'relays': [alice.identity!.configuredRelays.first.routeKey],
        'blobs': [for (var i = 0; i < 4; i++) '$i' * 64],
        'plain': [for (var i = 0; i < 4; i++) base64Encode(Uint8List(32))],
        'secret': newReadSecret(),
      };
      alice.handleBlobAnnouncementForTesting(
        carol.identity!.deviceId,
        announcement,
      );
      expect(alice.blockSourcesForTesting(id!)!.sources.length, 1);
      alice.handleBlobAnnouncementForTesting(bobId, announcement);
      expect(alice.blockSourcesForTesting(id!)!.sources.length, 2);
      // A relay this device has not configured is not taken.
      alice.handleBlobAnnouncementForTesting(bobId, {
        ...announcement,
        'relays': ['relay:tcp:other.example:1'],
      });
      expect(alice.blockSourcesForTesting(id!)!.sources.length, 2);
    });

    test('an announcement is taken only within bounds', () {
      final good = BlobAnnouncement(
        attachmentId: 'a',
        relays: const ['relay:tcp:relay.example:7667'],
        blobHashes: [for (var i = 0; i < 3; i++) 'a' * 63 + '$i'],
        plainHashes: [for (var i = 0; i < 3; i++) Uint8List(32)],
        readSecret: newReadSecret(),
      );
      expect(BlobAnnouncement.parse(good.toJson(), blocks: 3), isNotNull);
      expect(
        BlobAnnouncement.parse(good.toJson(), blocks: 3)!.readSecret,
        good.readSecret,
      );
      expect(BlobAnnouncement.parse(good.toJson(), blocks: 4), isNull);
      for (final bad in [
        {...good.toJson(), 'relays': <String>[]},
        {
          ...good.toJson(),
          'relays': ['a', 'b', 'c'],
        },
        {
          ...good.toJson(),
          'blobs': ['../etc', 'b', 'c'],
        },
        {
          ...good.toJson(),
          'blobs': ['A' * 64, 'b', 'c'],
        },
        {
          ...good.toJson(),
          'plain': ['AA==', 'AA==', 'AA=='],
        },
        {...good.toJson(), 'attachmentId': 'x' * 161},
        // Without a read secret (or with a weak or odd one) nothing is taken.
        {...good.toJson()}..remove('secret'),
        {...good.toJson(), 'secret': 'short'},
        {...good.toJson(), 'secret': 'x' * 129},
        {...good.toJson(), 'secret': 'has a space inside it......'},
        {...good.toJson(), 'secret': 12345678901234567},
      ]) {
        expect(BlobAnnouncement.parse(bad, blocks: 3), isNull);
      }
    });
  });
}

/// Refuse the first targeted send and hold subsequent frames for manual
/// release. Linking, profile exchange and background controls pass through.
class _SyncCarrier extends _FakeCarrierNetwork {
  final target = <String>{};
  bool refused = false;

  @override
  void deliver(String fromIdentity, String to, Uint8List frame) {
    if (target.contains(Zone.current[carrierSendZoneKey])) {
      if (!refused) {
        refused = true;
        throw const _CarrierRefused(Duration(minutes: 1));
      }
      held.add((fromIdentity, to, frame));
      return;
    }
    super.deliver(fromIdentity, to, frame);
  }

  void releaseLast() {
    final (from, to, frame) = held.removeLast();
    super.deliver(from, to, frame);
  }
}

class _CarrierRefused implements Exception, ServerSlowDown {
  const _CarrierRefused(this.slowDownFor);
  @override
  final Duration slowDownFor;
}

/// A connected account waiting for its relay turn before the first byte.
class _DelayedSyncChannel extends _FakeCarrierChannel
    implements LazyFrameCarrierChannel {
  _DelayedSyncChannel(super.network, super.localAddress);

  final release = Completer<void>();
  final waiting = <String>{};
  final cancelled = <String>{};
  final sent = <String>{};

  @override
  Future<void> sendFrameLazy(
    String address,
    Future<Uint8List> Function() makeFrame,
  ) async {
    final id = Zone.current[carrierSendZoneKey] as String;
    waiting.add(id);
    await release.future;
    try {
      final frame = await makeFrame();
      sent.add(id);
      await sendFrame(address, frame);
    } on TransportSendCancelled {
      cancelled.add(id);
      rethrow;
    }
  }
}
