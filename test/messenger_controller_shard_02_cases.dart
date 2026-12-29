part of 'messenger_controller_test.dart';

final _lanAndIroh = _irohOnlyConnectivity.copyWith(
  lanEnabled: true,
  transportPolicies: const {
    TransportKind.lan: TransportPolicy.automatic,
    TransportKind.iroh: TransportPolicy.automatic,
  },
);

/// Fail exactly one sealed group piece before it reaches the bridge.
/// Verify that the next send owns a fresh lease on those same bytes.
class _GroupRetryAdapter extends IrohTransportAdapter {
  _GroupRetryAdapter({
    required super.bridge,
    required super.secretKeySeed,
    required super.relayEnabled,
    required super.expectedEndpointId,
  });

  AttachmentRange? first;
  bool? retryAuthorized;
  bool? retiredBeforeRetry;

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) async {
    if (range.attachmentId.startsWith('group-file:') &&
        range.bytes.length > 1024 * 1024) {
      final old = first;
      if (old == null) {
        first = range;
        throw StateError('First group piece lost its socket');
      }
      if (identical(old.bytes, range.bytes) && retryAuthorized == null) {
        retiredBeforeRetry = old.mayRetry?.call() == false;
        retryAuthorized = range.mayRetry?.call();
      }
    }
    return super.sendAttachmentRange(peer: peer, route: route, range: range);
  }
}

class _HeldResetBridge extends _RecordingPlatformBridge {
  Completer<void>? started;
  Completer<void>? release;

  @override
  Future<void> setAndroidBackgroundRuntimeEnabled(
    bool enabled, {
    bool callsEnabled = false,
    bool persist = true,
  }) async {
    if (!enabled && release != null) {
      if (started?.isCompleted == false) started!.complete();
      await release!.future;
    }
  }
}

class _HeldLoadVault extends _DelayedVaultStore {
  Completer<void>? loadStarted;
  Completer<void>? loadRelease;

  @override
  Future<VaultSnapshot> load() async {
    final old = await super.load();
    final release = loadRelease;
    if (release != null) {
      loadRelease = null;
      loadStarted?.complete();
      await release.future;
    }
    return old;
  }
}

class _HeldNotificationBridge extends _RecordingPlatformBridge {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<NotificationAction>> takePendingNotificationActions() async {
    started.complete();
    await release.future;
    return super.takePendingNotificationActions();
  }
}

class _StartupVault extends _MemoryVaultStore {
  int loads = 0;
  bool reject = false;

  @override
  Future<VaultSnapshot> load() async {
    loads++;
    if (reject) throw const FormatException('Locked');
    return super.load();
  }
}

class _LateStartupAdapter extends _KeepingAdapter {
  _LateStartupAdapter() : super(kind: TransportKind.iroh);

  final started = Completer<void>();
  final resume = Completer<void>();
  final stopped = Completer<void>();

  @override
  Future<void> start() {
    started.complete();
    return resume.future;
  }

  @override
  Future<void> stop() async {
    stopped.complete();
  }
}

void registerMessengerControllerShard02() {
  test(
    'automatic partials wait on metered Wi-Fi and manual consent survives a switch',
    () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'sender',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'receiver',
        vaultStore: vault,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
          automaticDownloads: AutomaticDownloads.desktop,
        ),
      );
      final bytes = Uint8List.fromList(List.generate(250000, (i) => i % 251));
      // Keep an active automatic partial by withholding its responses.
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_chunk_request';
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: bytes,
        fileName: 'hold.bin',
      );
      final id = alice
          .messagesFor(bob.identity!.deviceId)
          .singleWhere((message) => message.attachment != null)
          .attachment!
          .id;
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return vault._snapshot.transferSessions.any((s) => s.id == id);
      });
      await bob.flushPendingChanges();
      final automatic = (await vault.load()).transferSessions.single;
      expect(automatic.automaticAdmission, isTrue);
      expect(automatic.relativePath, isNotEmpty);
      expect(bob.attachmentAwaitingAcceptance(id), isFalse);
      bob.onConnectivityChanged(interfaceLabel: 'wifi,metered');
      expect(bob.attachmentAwaitingAcceptance(id), isTrue);
      bob.onConnectivityChanged(interfaceLabel: 'wifi');
      expect(bob.attachmentAwaitingAcceptance(id), isFalse);
      bob.onConnectivityChanged(interfaceLabel: 'mobile');
      expect(bob.attachmentAwaitingAcceptance(id), isTrue);
      await bob.acceptIncomingAttachment(id);
      await bob.flushPendingChanges();
      final manual = (await vault.load()).transferSessions.single;
      expect(manual.automaticAdmission, isFalse);
      expect(manual.relativePath, automatic.relativePath);
      bob.onConnectivityChanged(interfaceLabel: 'wifi,metered');
      expect(bob.attachmentAwaitingAcceptance(id), isFalse);
      relay.shouldFailStore = null;
      bob.onConnectivityChanged(interfaceLabel: 'mobile');
      await _waitForIroh(() {
        unawaited(alice.pollNow());
        unawaited(bob.pollNow());
        return bob.attachmentBytesFor(id) != null;
      }, reason: 'verified data after manual consent');
      expect(bob.attachmentBytesFor(id), bytes);
    },
  );

  test(
    'unmetered downloads apply to new verified offers and respect mobile data',
    () async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        platformBridge: _AndroidBridge(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      expect(
        bob.identity!.connectivity.automaticDownloads!.toJson(),
        AutomaticDownloads.mobile.toJson(),
      );
      expect(
        alice.identity!.connectivity.automaticDownloads!.toJson(),
        AutomaticDownloads.desktop.toJson(),
      );

      Future<String> offer(String name) async {
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: Uint8List(32),
          fileName: name,
          caption: name,
        );
        final id = alice.messagesFor(bob.identity!.deviceId)
            .singleWhere((message) => message.body == name).attachment!.id;
        await _waitForIroh(() {
          unawaited(alice.pollNow());
          unawaited(bob.pollNow());
          return bob.attachmentDescriptorFor(id) != null;
        }, reason: 'offer arrived for $name');
        return id;
      }

      await bob.updateAutomaticDownloads(
        AutomaticDownloads.mobile.withLimit(
          DownloadCategory.file,
          31,
          group: false,
        ),
      );
      await bob.noteInitialNetwork('wifi');
      final manual = await offer('manual.bin');
      expect(bob.attachmentAwaitingAcceptance(manual), isTrue);
      await bob.updateAutomaticDownloads(
        AutomaticDownloads.mobile.withLimit(
          DownloadCategory.file,
          32,
          group: false,
        ),
      );
      expect(bob.attachmentAwaitingAcceptance(manual), isTrue);
      await bob.acceptIncomingAttachment(manual);
      expect(bob.attachmentAwaitingAcceptance(manual), isFalse);
      final automatic = await offer('automatic.bin');
      expect(bob.attachmentAwaitingAcceptance(automatic), isFalse);

      // A mobile data setting is not permission to use unmetered limits.
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
          automaticDownloads: bob.identity!.connectivity.automaticDownloads,
        ),
      );
      bob.onConnectivityChanged(interfaceLabel: 'mobile,vpn');
      await bob.noteInitialNetwork('wifi'); // stale cold-start result
      final mobile = await offer('mobile.bin');
      expect(bob.attachmentAwaitingAcceptance(mobile), isTrue);
    },
  );

  test(
    'group download limits gate storage until the member taps download',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final source = _tempDirRemovedAfterTest('conest_group_limit_');
      var reservations = 0;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        storageCapacityProvider: (_) async {
          reservations++;
          return const StorageCapacity(freeBytes: 1 << 30, totalBytes: 2 << 30);
        },
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateAutomaticDownloads(
        AutomaticDownloads.desktop.withLimit(
          DownloadCategory.file,
          0,
          group: true,
        ),
      );
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Downloads',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() => bob.groups.isNotEmpty, reason: 'group');
      await alice.sendGroupMessage(groupId: group.groupId, body: 'before the file');
      ChatMessage earlier() => alice.messagesForGroup(group.groupId)
          .singleWhere((m) => m.body == 'before the file');
      await _waitForIroh(() => earlier().state == DeliveryState.delivered);
      final content = [1, 2, 3];
      final file = await File(
        '${source.path}/shared.bin',
      ).writeAsBytes(content);
      reservations = 0;
      final event = await alice.publishGroupFile(
        groupId: group.groupId,
        path: file.path,
        fileName: 'shared.bin',
        mimeType: 'application/octet-stream',
      );
      await _waitForIroh(
        () =>
            bob.groupFileSession(event)?.download.state ==
            GroupFileDownloadState.waiting,
        reason: 'group download waits for manual consent',
      );
      expect(reservations, 0);
      expect(bob.groupFilePathFor(event), isNull);
      final received = bob.messagesForGroup(group.groupId)
          .singleWhere((m) => m.id == event);
      await bob.markGroupReadThroughMessage(group.groupId, received);
      await _waitForIroh(() => earlier().state == DeliveryState.read,
          reason: 'the read acknowledgement reached the sender');
      ChatMessage sent() => alice.messagesForGroup(group.groupId)
          .singleWhere((m) => m.id == event);
      expect(sent().state.awaitsRecipientAck, isTrue,
          reason: 'reading an offer cannot confirm group file delivery');
      await bob.downloadGroupFile(group.groupId, event);
      await _waitForIroh(
        () => bob.groupFilePathFor(event) != null,
        reason: 'manual group download',
      );
      expect(await File(bob.groupFilePathFor(event)!).readAsBytes(), content);
      await _waitForIroh(() => !sent().state.awaitsRecipientAck);
      expect(sent().state, anyOf(DeliveryState.read, DeliveryState.delivered));
      expect(reservations, greaterThan(0));
    },
  );

  testWidgets('bulk action resumes a paused group file and retrieves it', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final source = _tempDirRemovedAfterTest('conest_group_bulk_resume_');
    final theme = app.ConestThemeController.memory();
    final updates = _createUpdateService();
    late MessengerController alice, bob;
    late GroupRecord group;
    late String event, untouchedEvent;
    final content = [1, 2, 3, 4];
    await tester.runAsync(() async {
      alice = await _createController(relayClient: relay, displayName: 'Alice',
        internetRelayHost: null, transportRegistryFactory: network.registry);
      bob = await _createController(relayClient: relay, displayName: 'Bob',
        internetRelayHost: null, transportRegistryFactory: network.registry,
        storageCapacityProvider: (_) async => const StorageCapacity(freeBytes: 1 << 30, totalBytes: 2 << 30));
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateAutomaticDownloads(AutomaticDownloads.desktop.withLimit(DownloadCategory.file, 0, group: true));
      await _pairControllers(alice, bob);
      group = await alice.createGroup(title: 'Bulk group', members: [alice.contacts.single]);
      await _waitForIroh(() => bob.groups.isNotEmpty);
      final file = await File('${source.path}/paused.bin').writeAsBytes(content);
      event = await alice.publishGroupFile(groupId: group.groupId, path: file.path,
        fileName: 'paused.bin', mimeType: 'application/octet-stream');
      untouchedEvent = await alice.publishGroupFile(groupId: group.groupId, path: file.path,
        fileName: 'untouched.bin', mimeType: 'application/octet-stream');
      await _waitForIroh(() => bob.groupFileSession(event) != null &&
        bob.groupFileSession(untouchedEvent) != null &&
        bob.messagesForGroup(group.groupId).any((m) => m.id == event));
      final session = bob.groupFileSession(event)!;
      expect(session.preferences.accepted, isFalse);
      await session.setPaused(true);
      await session.setSharing(false);
      await bob.groupFileSession(untouchedEvent)!.setPaused(true);
      expect(bob.groupFilePathFor(event), isNull);
    });
    await tester.pumpWidget(MaterialApp(home: app.HomeScreen(controller: bob,
      updateService: updates, buildInfo: _createBuildInfo(), themeController: theme,
      palette: theme.resolve(platformBrightness: Brightness.light))));
    await tester.pump();
    await tester.tap(find.text('Bulk group').first);
    await tester.pump();
    final fileLabel = tester.getRect(find.text('paused.bin').last);
    final bubble = tester.getRect(find.ancestor(of: find.text('paused.bin').last, matching: find.byType(AnimatedContainer)).first);
    await tester.longPressAt(Offset(bubble.right + 20, fileLabel.center.dy));
    await tester.pump();
    final saveFinder = find.byWidgetPredicate((w) => w is IconButton && w.tooltip == 'Save attachments');
    final save = tester.widget<IconButton>(saveFinder);
    expect(save.onPressed, isNotNull);
    await tester.runAsync(() async {
      await tester.tap(saveFinder);
    });
    await tester.pump();
    await tester.runAsync(() async {
      await _waitForIroh(() => bob.groupFilePathFor(event) != null,
        reason: 'selected paused file resumes and completes');
      expect(await File(bob.groupFilePathFor(event)!).readAsBytes(), content);
      expect(bob.groupFileSession(event)!.preferences.paused, isFalse);
      expect(bob.groupFileSession(event)!.preferences.accepted, isTrue);
      expect(bob.groupFileSession(event)!.preferences.sharing, isFalse);
      expect(bob.groupFileSession(untouchedEvent)!.preferences.paused, isTrue);
      expect(bob.groupFileSession(untouchedEvent)!.preferences.accepted, isFalse);
      expect(bob.groupFilePathFor(untouchedEvent), isNull);
    });
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('Saved 0/1 · Failed 0'), findsOneWidget);
    expect(find.textContaining('Ready: 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
  });

  group('interactive startup', () {
    test('a rejected unlock never publishes an empty profile', () async {
      final vault = _StartupVault()..reject = true;
      final controller = MessengerController(
        vaultStore: vault,
        relayClient: _FakeRelayClient(),
        enablePairingBeacon: false,
        loadNativeMatrixClient: false,
      );
      addTearDown(controller.dispose);
      await expectLater(
        controller.initialize(requireUnlock: true, deferNetwork: true),
        throwsFormatException,
      );
      expect(controller.isReady, isFalse);
      expect(vault.loads, 1);
      expect(vault.saveCount, 0);
    });

    test('one vault read opens cached chats before a slow adapter, and '
        'a late adapter cannot publish after mode switch', () async {
      final vault = _StartupVault();
      final first = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Saved profile',
        vaultStore: vault,
      );
      await first.setUserMode(UserMode.normal);
      first.dispose();
      final adapter = _LateStartupAdapter();
      final loads = vault.loads;
      final restored = MessengerController(
        vaultStore: vault,
        relayClient: _FakeRelayClient(),
        localRelayNode: _FakeLocalRelayNode(),
        lanAddressProvider: () async => const [],
        enablePairingBeacon: false,
        enableLongPoll: false,
        loadNativeMatrixClient: false,
        attachmentRootProvider: () async =>
            _tempDirRemovedAfterTest('conest_test_startup_'),
        transportRegistryFactory: (_) async => TransportRegistry([adapter]),
      );
      addTearDown(() {
        if (!adapter.resume.isCompleted) adapter.resume.complete();
        restored.dispose();
      });
      await restored
          .initialize(requireUnlock: true, deferNetwork: true)
          .timeout(const Duration(seconds: 5));
      expect(restored.isReady, isTrue);
      expect(restored.identity!.displayName, 'Saved profile');
      expect(restored.userMode, UserMode.normal);
      expect(vault.loads, loads + 1);
      await adapter.started.future.timeout(const Duration(seconds: 5));
      await restored.setAppMode(AppMode.matrixOnly);
      adapter.resume.complete();
      await adapter.stopped.future.timeout(const Duration(seconds: 5));
      expect(restored.conestActive, isFalse);
      expect(restored.nativeIrohStartedForDiagnostics, isFalse);
    });
  });
  _cableLinkControllerTests();
  group('contact recovery', () {
    late _FakeRelayClient relay;
    late MessengerController alice;
    late MessengerController bob;
    late _HeldLoadVault bobVault;
    late _HeldResetBridge bobBridge;
    // Envelopes from Bob to Alice vanish while this says so.
    var dropBobToAlice = (RelayEnvelope envelope) => false;
    var dropAliceToBob = (RelayEnvelope envelope) => false;

    setUp(() async {
      dropBobToAlice = (_) => false;
      dropAliceToBob = (_) => false;
      relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, recipient, envelope) {
          if (envelope.senderDeviceId == bob.identity?.deviceId &&
              recipient == alice.identity?.deviceId) {
            return dropBobToAlice(envelope);
          }
          if (envelope.senderDeviceId == alice.identity?.deviceId &&
              recipient == bob.identity?.deviceId) {
            return dropAliceToBob(envelope);
          }
          return false;
        },
      );
      alice = await _createController(relayClient: relay, displayName: 'Alice');
      bobVault = _HeldLoadVault();
      bobBridge = _HeldResetBridge();
      bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        vaultStore: bobVault,
        platformBridge: bobBridge,
      );
    });
    tearDown(() {
      alice.dispose();
      bob.dispose();
    });

    String id(MessengerController controller) => controller.identity!.deviceId;
    ContactRecord? contactOf(
      MessengerController owner,
      MessengerController peer,
    ) => owner.contacts.where((c) => c.deviceId == id(peer)).firstOrNull;

    Future<void> until(bool Function() done, {int rounds = 60}) async {
      for (var round = 0; round < rounds && !done(); round++) {
        await alice.pollNow();
        await bob.pollNow();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<PendingContactRequest> requestAt(
      MessengerController owner,
      MessengerController from,
    ) async {
      await until(
        () => owner.pendingContactRequests.any(
          (r) => r.senderDeviceId == id(from),
        ),
      );
      return owner.pendingContactRequests.singleWhere(
        (r) => r.senderDeviceId == id(from),
      );
    }

    Future<void> add(MessengerController from, MessengerController to) async {
      await from.addContactFromInvite(
        alias: to.identity!.displayName,
        payload: (await to.buildInvite()).encodePayload(),
        codephrase: '',
      );
    }

    test('an invitation save failure leaves the request retryable', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      final prior = bobVault._snapshot;
      bobVault.failSaves = true;
      try {
        await expectLater(
          bob.approvePendingContactRequest(request.id),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        bobVault.failSaves = false;
      }
      expect(contactOf(bob, alice), isNull);
      expect(bob.pendingContactRequests.single, same(request));
      expect(bobVault._snapshot.contacts, prior.contacts);
      await bob.approvePendingContactRequest(request.id);
      expect(bob.pendingContactRequests, isEmpty);
      expect(bobVault._snapshot.pendingContactRequests, isEmpty);
      expect(bobVault._snapshot.contacts.single.deviceId, id(alice));
      expect(
        bobVault._snapshot.conversations.where(
          (chat) => chat.peerDeviceId == id(alice),
        ),
        hasLength(1),
      );
    });

    test('simultaneous approvals create only one direct chat', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      final results = await Future.wait([
        for (var i = 0; i < 2; i++)
          bob.approvePendingContactRequest(request.id).then(
            (_) => true,
            onError: (Object error) {
              if (error is StateError) return false;
              throw error;
            },
          ),
      ]);
      expect(results, unorderedEquals([true, false]));
      expect(bob.contacts.single.deviceId, id(alice));
      expect(bob.pendingContactRequests, isEmpty);
      expect(
        bobVault._snapshot.conversations.where(
          (chat) => chat.peerDeviceId == id(alice),
        ),
        hasLength(1),
      );
    });

    test('a later rejection retires an in-flight request approval', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      final approval = bob.approvePendingContactRequest(request.id);
      final rejectedApproval = expectLater(approval, throwsStateError);
      final rejection = bob.rejectPendingContactRequest(request.id);
      await rejection;
      await rejectedApproval;
      expect(contactOf(bob, alice), isNull);
      expect(
        bob.pendingContactRequests.where((entry) => entry.id == request.id),
        isEmpty,
      );
    });

    test(
      'reset retires approvals before the old identity is cleared',
      () async {
        await add(alice, bob);
        final request = await requestAt(bob, alice);
        final started = bobBridge.started = Completer<void>();
        final release = bobBridge.release = Completer<void>();
        final reset = bob.resetIdentity();
        await started.future.timeout(const Duration(seconds: 1));
        expect(bob.identity, isNotNull);
        await bob.initialize();
        await expectLater(
          bob.createIdentity(displayName: 'too early'),
          throwsStateError,
        );
        await expectLater(
          bob.approvePendingContactRequest(request.id),
          throwsStateError,
        );
        expect(contactOf(bob, alice), isNull);
        release.complete();
        await reset;
      },
    );

    test('reset retires an approval already verifying', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      final started = bobBridge.started = Completer<void>();
      final release = bobBridge.release = Completer<void>();
      final approval = expectLater(
        bob.approvePendingContactRequest(request.id),
        throwsStateError,
      );
      final reset = bob.resetIdentity();
      await started.future.timeout(const Duration(seconds: 1));
      await approval;
      expect(contactOf(bob, alice), isNull);
      release.complete();
      await reset;
    });

    test('a held old vault load cannot restore an erased identity', () async {
      final started = bobVault.loadStarted = Completer<void>();
      final release = bobVault.loadRelease = Completer<void>();
      final loading = bob.initialize();
      await started.future.timeout(const Duration(seconds: 1));
      await bob.resetIdentity();
      expect(bob.identity, isNull);
      release.complete();
      await loading;
      expect(bob.identity, isNull);
    });

    test('a restored profile can approve its current request', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      bob.dispose();
      await bobVault.closeGroupHistory();
      bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        vaultStore: bobVault,
        platformBridge: bobBridge,
        createIdentity: false,
      );
      await bob.approvePendingContactRequest(request.id);
      expect(contactOf(bob, alice), isNotNull);
    });

    test('a new profile can approve after reset', () async {
      await bob.resetIdentity();
      await bob.createIdentity(
        displayName: 'Bob new',
        internetRelayHost: 'relay.test',
      );
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      await bob.approvePendingContactRequest(request.id);
      expect(contactOf(bob, alice), isNotNull);
    });

    test(
      'removal while approval persists does not send its stale acceptance',
      () async {
        await add(alice, bob);
        final request = await requestAt(bob, alice);
        var acceptances = 0;
        dropBobToAlice = (envelope) {
          if (envelope.kind == 'contact_exchange') acceptances++;
          return false;
        };
        final started = bobVault.writeStarted = Completer<void>();
        final release = bobVault.releaseWrite = Completer<void>();
        final approval = bob.approvePendingContactRequest(request.id);
        await started.future.timeout(const Duration(seconds: 5));
        expect(contactOf(bob, alice), isNotNull);
        final removal = bob.removeContact(id(alice), notifyPeer: false);
        release.complete();
        await removal;
        await approval;
        await until(() => false, rounds: 3);
        expect(contactOf(bob, alice), isNull);
        expect(acceptances, 0);
      },
    );

    test('a lost acceptance is given again when the request repeats', () async {
      dropBobToAlice = (_) => true;
      await add(alice, bob);
      await bob.approvePendingContactRequest((await requestAt(bob, alice)).id);
      await until(() => false, rounds: 5);
      expect(
        contactOf(alice, bob)!.pairingState,
        isNot(ContactPairingState.accepted),
      );

      dropBobToAlice = (_) => false;
      await alice.retryContactPairingNow(id(bob));
      await until(
        () =>
            contactOf(alice, bob)!.pairingState == ContactPairingState.accepted,
      );
      expect(contactOf(alice, bob)!.pairingState, ContactPairingState.accepted);
    });

    test('a message from the accepting side implies the acceptance', () async {
      dropBobToAlice = (envelope) => envelope.kind == 'contact_exchange';
      await add(alice, bob);
      await bob.approvePendingContactRequest((await requestAt(bob, alice)).id);
      await bob.sendMessage(contact: contactOf(bob, alice)!, body: 'hi Alice');
      await until(
        () => alice.messagesFor(id(bob)).any((m) => m.body == 'hi Alice'),
      );
      expect(contactOf(alice, bob)!.pairingState, ContactPairingState.accepted);
    });

    test('a lost decline is given again when the request repeats', () async {
      dropBobToAlice = (_) => true;
      await add(alice, bob);
      await bob.rejectPendingContactRequest((await requestAt(bob, alice)).id);
      await until(() => false, rounds: 5);
      dropBobToAlice = (_) => false;
      await alice.retryContactPairingNow(id(bob));
      await until(
        () =>
            contactOf(alice, bob)!.pairingState == ContactPairingState.declined,
      );
      expect(contactOf(alice, bob)!.pairingState, ContactPairingState.declined);
    });

    test('both adding each other at once needs no approval', () async {
      await add(alice, bob);
      await add(bob, alice);
      await until(
        () =>
            contactOf(alice, bob)?.pairingState ==
                ContactPairingState.accepted &&
            contactOf(bob, alice)?.pairingState == ContactPairingState.accepted,
      );
      expect(contactOf(alice, bob)!.pairingState, ContactPairingState.accepted);
      expect(contactOf(bob, alice)!.pairingState, ContactPairingState.accepted);
    });

    test(
      'a lost removal is repeated, and the contact can be added again',
      () async {
        await _pairControllers(alice, bob);
        await bob.sendMessage(contact: contactOf(bob, alice)!, body: 'before');
        await until(
          () => alice.messagesFor(id(bob)).any((m) => m.body == 'before'),
        );
        // Only the first notice is lost.
        var removals = 0;
        dropAliceToBob = (envelope) =>
            envelope.kind == 'contact_remove' && removals++ == 0;
        await alice.removeContact(id(bob));
        expect(contactOf(bob, alice)!.remoteRemovedAt, isNull);

        // Bob, unaware, writes again: Alice repeats the notice.
        await bob.sendMessage(contact: contactOf(bob, alice)!, body: 'hello?');
        await until(() => contactOf(bob, alice)!.remoteRemovedAt != null);
        expect(removals, greaterThanOrEqualTo(2));
        expect(contactOf(bob, alice)!.remoteRemovedAt, isNotNull);

        // Alice adds Bob again: he sees a request to reconnect.
        await add(alice, bob);
        await bob.approvePendingContactRequest(
          (await requestAt(bob, alice)).id,
        );
        await until(
          () =>
              contactOf(alice, bob)?.pairingState ==
              ContactPairingState.accepted,
        );
        expect(
          contactOf(alice, bob)!.pairingState,
          ContactPairingState.accepted,
        );
        expect(contactOf(bob, alice)!.remoteRemovedAt, isNull);
        expect(
          bob.messagesFor(id(alice)).map((m) => m.body),
          contains('before'),
        );
        await alice.sendMessage(contact: contactOf(alice, bob)!, body: 'again');
        await until(
          () => bob.messagesFor(id(alice)).any((m) => m.body == 'again'),
        );
        expect(
          bob.messagesFor(id(alice)).map((m) => m.body),
          contains('again'),
        );
      },
    );

    test('a bare first contact keeps its review id local across restart', () async {
      dropAliceToBob = (envelope) =>
          envelope.kind == 'contact_exchange' &&
          envelope.protocolVersion == 1 &&
          utf8.decode(base64Decode(envelope.payloadBase64!)).startsWith('{');
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      expect(request.untagged, isTrue);
      final stored = PendingContactRequest.fromJson(request.toJson());
      expect(stored.id, request.id);
      expect(stored.pairingId, isNull);
      await bob.initialize();
      expect(bob.pendingContactRequests.single.pairingId, isNull);
      await bob.approvePendingContactRequest(stored.id);
      expect(contactOf(bob, alice)!.pairingRequestId, isNull);
      await until(() => contactOf(alice, bob)!.canSendOutbound);
      expect(contactOf(alice, bob)!.canSendOutbound, isTrue);
    });

    test('a different pairing id cannot answer a pending request', () async {
      dropBobToAlice = (_) => true;
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      final approval = await bob.approvePendingContactRequest(request.id);
      final sender = CryptoService(identityProvider: () => bob.identity!);
      final payload = (await bob.buildInvite()).encodePayload();
      Future<void> respond(String? replyId) async {
        final envelope = await sender.encryptPayloadEnvelope(
          kind: 'contact_exchange',
          messageId: 'reply-$replyId',
          conversationId: 'contact-exchange-${id(alice)}',
          senderAccountId: bob.identity!.accountId,
          senderDeviceId: id(bob),
          recipientDeviceId: id(alice),
          contact: approval.contact,
          plaintext: jsonEncode({
            'exchangeVersion': 2,
            'invitePayload': payload,
            'pairingRequestId': ?replyId,
            'pairingResponse': 'accepted',
          }),
          createdAt: DateTime.now().toUtc(),
        );
        await alice.processEnvelopesForTesting([envelope]);
      }

      await respond('stale-pairing');
      expect(contactOf(alice, bob)!.canSendOutbound, isFalse);
      final old = contactOf(alice, bob)!.pairingRequestId!;
      await alice.cancelContactPairing(id(bob));
      await alice.retryContactPairingNow(id(bob));
      final live = contactOf(alice, bob)!.pairingRequestId!;
      expect(live, isNot(old));
      await respond(old);
      await respond(null);
      expect(contactOf(alice, bob)!.canSendOutbound, isFalse);
      await respond(live);
      expect(contactOf(alice, bob)!.canSendOutbound, isTrue);
    });

    test('a replayed invite does not accept a waiting request', () async {
      await add(alice, bob);
      await until(
        () => bob.pendingContactRequests.any(
          (r) => r.senderDeviceId == id(alice),
        ),
      );
      // Anyone holding Bob's (public) invite can send this.
      final forged = RelayEnvelope(
        protocolVersion: 1,
        kind: 'contact_exchange',
        messageId: 'forged-request',
        conversationId: 'pairing',
        senderAccountId: bob.identity!.accountId,
        senderDeviceId: id(bob),
        recipientDeviceId: id(alice),
        createdAt: DateTime.now().toUtc(),
        payloadBase64: base64Encode(
          utf8.encode(
            jsonEncode({
              'exchangeVersion': 2,
              'invitePayload': (await bob.buildInvite()).encodePayload(),
              'pairingRequestId': 'forged',
            }),
          ),
        ),
      );
      dropAliceToBob = (_) => true;
      await alice.processEnvelopesForTesting([forged]);
      expect(
        contactOf(alice, bob)!.pairingState,
        isNot(ContactPairingState.accepted),
      );
    });

    test('a contact added by both sides can still be removed', () async {
      await add(alice, bob);
      await add(bob, alice);
      await until(
        () =>
            contactOf(alice, bob)?.pairingState ==
                ContactPairingState.accepted &&
            contactOf(bob, alice)?.pairingState == ContactPairingState.accepted,
      );
      expect(bob.pendingContactRequests, isEmpty);
      expect(alice.pendingContactRequests, isEmpty);
      await alice.removeContact(id(bob));
      await until(() => contactOf(bob, alice)?.remoteRemovedAt != null);
      expect(contactOf(bob, alice)!.remoteRemovedAt, isNotNull);
    });

    test('approving someone you asked too accepts on both sides', () async {
      await add(alice, bob);
      final request = await requestAt(bob, alice);
      // Bob adds Alice himself before looking at her request.
      dropBobToAlice = (_) => true;
      await add(bob, alice);
      dropBobToAlice = (_) => false;
      await bob.approvePendingContactRequest(request.id);
      await until(
        () =>
            contactOf(alice, bob)?.pairingState ==
                ContactPairingState.accepted &&
            contactOf(bob, alice)?.pairingState == ContactPairingState.accepted,
      );
      expect(contactOf(alice, bob)!.pairingState, ContactPairingState.accepted);
      expect(contactOf(bob, alice)!.pairingState, ContactPairingState.accepted);
      expect(bob.pendingContactRequests, isEmpty);
    });

    test(
      'a removal still arrives after re-adding over a cancelled request',
      () async {
        dropBobToAlice = (_) => true;
        await add(alice, bob);
        await bob.approvePendingContactRequest(
          (await requestAt(bob, alice)).id,
        );
        await until(() => false, rounds: 5);
        await alice.cancelContactPairing(id(bob));
        dropBobToAlice = (_) => false;
        await add(alice, bob);
        await until(
          () =>
              contactOf(alice, bob)!.pairingState ==
              ContactPairingState.accepted,
        );
        expect(
          contactOf(alice, bob)!.pairingState,
          ContactPairingState.accepted,
        );
        await bob.removeContact(id(alice));
        await until(() => contactOf(alice, bob)!.remoteRemovedAt != null);
        expect(contactOf(alice, bob)!.remoteRemovedAt, isNotNull);
      },
    );

    test('a lost removal notice is repeated to a group co-member', () async {
      await _pairControllers(alice, bob);
      await alice.createGroup(title: 'Team', members: [contactOf(alice, bob)!]);
      await until(() => bob.groups.isNotEmpty);
      dropBobToAlice = (e) => e.kind == 'contact_remove';
      await bob.removeContact(id(alice));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      dropBobToAlice = (_) => false;
      expect(contactOf(alice, bob)!.remoteRemovedAt, isNull);
      // A direct message, unlike group traffic, gets the notice repeated.
      await alice.sendMessage(contact: contactOf(alice, bob)!, body: 'hello?');
      await until(() => contactOf(alice, bob)?.remoteRemovedAt != null);
      expect(contactOf(alice, bob)!.remoteRemovedAt, isNotNull);
    });

    test('someone who removed you cannot pull you into a new group', () async {
      await _pairControllers(alice, bob);
      final oldBob = contactOf(alice, bob)!;
      // Hold an authentic invitation until the removal has been delivered.
      // Even if this client refuses a new invite, an older one can arrive.
      RelayEnvelope? delayed;
      dropAliceToBob = (envelope) {
        if (envelope.kind != 'group_membership') return false;
        delayed ??= envelope;
        return true;
      };
      await alice.createGroup(title: 'Delayed', members: [oldBob]);
      await until(() => delayed != null);
      expect(delayed, isNotNull);
      expect(bob.groups, isEmpty);
      await alice.removeContact(id(bob));
      await until(() => contactOf(bob, alice)?.remoteRemovedAt != null);
      expect(contactOf(bob, alice)!.remoteRemovedAt, isNotNull);
      await expectLater(
        alice.createGroup(title: 'Surprise', members: [oldBob]),
        throwsArgumentError,
      );
      relay.deliverDirectly(id(bob), delayed!);
      await until(() => !(relay._queues[id(bob)]?.contains(delayed) ?? false));
      expect(relay._queues[id(bob)] ?? [], isNot(contains(delayed)));
      expect(bob.groups, isEmpty);
    });

    test(
      'a contact who removes you stays reachable in a shared group',
      () async {
        await _pairControllers(alice, bob);
        final group = await alice.createGroup(
          title: 'Team',
          members: [contactOf(alice, bob)!],
        );
        await until(() => bob.groups.isNotEmpty);
        await bob.removeContact(id(alice));
        await until(() => contactOf(alice, bob)?.remoteRemovedAt != null);
        expect(contactOf(alice, bob)!.remoteRemovedAt, isNotNull);

        await alice.sendGroupMessage(
          groupId: group.groupId,
          body: 'still here?',
        );
        await until(
          () => bob
              .messagesForGroup(group.groupId)
              .any((m) => m.body == 'still here?'),
        );
        expect(
          bob.messagesForGroup(group.groupId).map((m) => m.body),
          contains('still here?'),
        );
        // Our own group message shows how it went, as in a direct chat.
        expect(
          alice
              .messagesForGroup(group.groupId)
              .singleWhere((m) => m.body == 'still here?')
              .route,
          isNotNull,
        );
        await bob.sendGroupMessage(groupId: group.groupId, body: 'yes');
        await until(
          () =>
              alice.messagesForGroup(group.groupId).any((m) => m.body == 'yes'),
        );
        expect(
          alice.messagesForGroup(group.groupId).map((m) => m.body),
          contains('yes'),
        );
        // Their group traffic is no reason to repeat the removal notice.
        final removals = relay.storedEnvelopes
            .where((e) => e.kind == 'contact_remove')
            .length;
        expect(removals, 1);
      },
    );

    test('the removed side can add the contact again', () async {
      await _pairControllers(alice, bob);
      await alice.removeContact(id(bob));
      await until(() => contactOf(bob, alice)?.remoteRemovedAt != null);
      expect(contactOf(bob, alice)!.remoteRemovedAt, isNotNull);

      await add(bob, alice);
      await alice.approvePendingContactRequest(
        (await requestAt(alice, bob)).id,
      );
      await until(
        () =>
            contactOf(bob, alice)?.pairingState == ContactPairingState.accepted,
      );
      expect(contactOf(bob, alice)!.pairingState, ContactPairingState.accepted);
      expect(contactOf(bob, alice)!.remoteRemovedAt, isNull);
    });
  });

  test('first held vault load cannot leave reset controller unready', () async {
    final vault = _HeldLoadVault();
    final bridge = _RecordingPlatformBridge();
    bridge.pendingActions = [
      (
        conversationId: 'old-chat',
        action: PlatformBridge.notificationReply,
        text: 'old reply',
        throughMessageId: null,
      ),
    ];
    final started = vault.loadStarted = Completer<void>();
    final release = vault.loadRelease = Completer<void>();
    final controller = MessengerController(
      vaultStore: vault,
      relayClient: _FakeRelayClient(),
      localRelayNode: _FakeLocalRelayNode(),
      enableLongPoll: false,
      enablePairingBeacon: false,
      platformBridge: bridge,
      attachmentRootProvider: () async =>
          _tempDirRemovedAfterTest('contact-reset-ready-'),
    );
    addTearDown(controller.dispose);
    final loading = controller.initialize();
    await started.future.timeout(const Duration(seconds: 1));
    await controller.resetIdentity();
    expect(controller.isReady, isTrue);
    release.complete();
    await loading;
    expect(controller.isReady, isTrue);
    expect(controller.identity, isNull);
    await controller.initialize();
    await Future<void>.delayed(Duration.zero);
    expect(bridge.pendingActions, isEmpty);
    expect(bridge.actionsDone, 1);
  });

  test('new identity superseding first load becomes ready', () async {
    final vault = _HeldLoadVault();
    final started = vault.loadStarted = Completer<void>();
    final release = vault.loadRelease = Completer<void>();
    final controller = MessengerController(
      vaultStore: vault,
      relayClient: _FakeRelayClient(),
      localRelayNode: _FakeLocalRelayNode(),
      enableLongPoll: false,
      enablePairingBeacon: false,
      attachmentRootProvider: () async =>
          _tempDirRemovedAfterTest('contact-create-ready-'),
    );
    addTearDown(controller.dispose);
    final loading = controller.initialize();
    await started.future.timeout(const Duration(seconds: 1));
    await controller.createIdentity(displayName: 'New owner');
    expect(controller.isReady, isTrue);
    final deviceId = controller.identity!.deviceId;
    release.complete();
    await loading;
    expect(controller.isReady, isTrue);
    expect(controller.identity!.deviceId, deviceId);
  });

  test(
    'retired startup notification handoff releases its foreground work',
    () async {
      final bridge = _HeldNotificationBridge();
      final controller = MessengerController(
        vaultStore: _MemoryVaultStore(),
        relayClient: _FakeRelayClient(),
        localRelayNode: _FakeLocalRelayNode(),
        enableLongPoll: false,
        enablePairingBeacon: false,
        platformBridge: bridge,
        attachmentRootProvider: () async =>
            _tempDirRemovedAfterTest('contact-notification-ready-'),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await bridge.started.future.timeout(const Duration(seconds: 1));
      await controller.resetIdentity();
      bridge.release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.actionsDone, 1);
      expect(controller.identity, isNull);
    },
  );

  test('a removed contact is added again over Iroh alone', () async {
    // The lab's contacts run: the side that added removes, then asks again
    // with the same invite; the removed side keeps its record of them.
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    Future<MessengerController> device(String name) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        transportRegistryFactory: network.registry,
      );
      addTearDown(controller.dispose);
      await controller.updateGlobalConnectivity(_irohOnlyConnectivity);
      return controller;
    }

    final alice = await device('Alice');
    final bob = await device('Bob');
    final invite = (await bob.buildInvite()).encodePayload();
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: invite,
      codephrase: '',
    );
    await _waitForIroh(
      () => bob.pendingContactRequests.isNotEmpty,
      reason: 'the first request',
    );
    await bob.approvePendingContactRequest(
      bob.pendingContactRequests.single.id,
    );
    final bobId = bob.identity!.deviceId;
    final aliceId = alice.identity!.deviceId;
    await _waitForIroh(
      () => alice.contactByDeviceId(bobId)?.canSendOutbound == true,
      reason: 'paired',
    );
    await alice.removeContact(bobId);
    await _waitForIroh(
      () => bob.contactByDeviceId(aliceId)?.remoteRemovedAt != null,
      reason: 'the removal reached Bob',
    );
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: invite,
      codephrase: '',
    );
    await _waitForIroh(
      () => bob.pendingContactRequests.isNotEmpty,
      reason: 'the request to add Alice again reached Bob over Iroh',
    );
    await bob.approvePendingContactRequest(
      bob.pendingContactRequests.single.id,
    );
    await _waitForIroh(
      () => alice.contactByDeviceId(bobId)?.canSendOutbound == true,
      reason: 'Alice has Bob back',
    );
    expect(bob.contactByDeviceId(aliceId)!.remoteRemovedAt, isNull);
  });

  test('cancelled pairing ignores a late acceptance response', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: (await bob.buildInvite()).encodePayload(),
      codephrase: '',
    );
    await bob.pollNow();
    final request = bob.pendingContactRequests.single;
    await bob.approvePendingContactRequest(request.id);
    for (var attempt = 0; attempt < 50; attempt++) {
      if (relay.storedEnvelopes.any(
        (envelope) =>
            envelope.kind == 'contact_exchange' &&
            envelope.senderDeviceId == bob.identity!.deviceId &&
            envelope.recipientDeviceId == alice.identity!.deviceId &&
            envelope.protocolVersion == 2,
      )) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      relay.storedEnvelopes.any(
        (envelope) =>
            envelope.kind == 'contact_exchange' &&
            envelope.senderDeviceId == bob.identity!.deviceId &&
            envelope.recipientDeviceId == alice.identity!.deviceId &&
            envelope.protocolVersion == 2,
      ),
      isTrue,
      reason: 'the acceptance response was not queued on the relay',
    );
    await alice.cancelContactPairing(bob.identity!.deviceId);
    await alice.pollNow();
    expect(alice.contacts.single.pairingState, ContactPairingState.cancelled);
    expect(alice.contacts.single.canSendOutbound, isFalse);
  });

  test(
    'automatic online file test verifies direct Iroh with LAN disabled',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-direct-iroh',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-direct-iroh',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(
        _irohOnlyConnectivity.copyWith(irohRelayEnabled: false),
      );
      await bob.updateGlobalConnectivity(
        _irohOnlyConnectivity.copyWith(irohRelayEnabled: false),
      );
      await _pairControllers(alice, bob);
      relay.storedEnvelopes.clear();
      for (final sender in [alice, bob]) {
        final result = await sender
            .runDebugFileBattleTest(contact: sender.contacts.single, sizeMiB: 5)
            .timeout(const Duration(seconds: 30));
        expect(result.success, isTrue, reason: result.detail);
        expect(result.bytesVerified, 5 * 1024 * 1024);
      }
      expect(
        relay.storedEnvelopes.where((e) => e.kind != 'pairing_announcement'),
        isEmpty,
      );
    },
  );

  test(
    'automatic online file test verifies direct Iroh with one peer off Wi-Fi while LAN remains enabled',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanDirectChannel: _InProcessLanDirectChannel(host: '192.168.1.20'),
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-direct-iroh',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const [],
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-direct-iroh',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(
        _lanAndIroh.copyWith(irohRelayEnabled: false),
      );
      await bob.updateGlobalConnectivity(
        _lanAndIroh.copyWith(irohRelayEnabled: false),
      );
      await _pairControllers(alice, bob);
      relay.storedEnvelopes.clear();
      // Even if a LAN mailbox still accepts traffic at an old address,
      // it must not carry the direct diagnostic's control messages.
      final stores = <String>[];
      final relayPermissions = <bool>[];
      network.onAttachmentRangeAttempt = (_, allowed) =>
          relayPermissions.add(allowed);
      network.envelopes.clear();
      relay.shouldFailStore = (host, port, protocol, _, envelope) {
        if (envelope.kind != 'pairing_announcement') {
          stores.add('$host:$port ${protocol.name} ${envelope.kind}');
        }
        return false;
      };
      for (final sender in [alice, bob]) {
        final rangeStart = network.attachmentRanges;
        final controlStart = network.envelopes.length;
        final result = await sender
            .runDebugFileBattleTest(contact: sender.contacts.single, sizeMiB: 5)
            .timeout(const Duration(seconds: 30));
        expect(result.success, isTrue, reason: result.detail);
        expect(result.bytesVerified, 5 * 1024 * 1024);
        expect(network.attachmentRanges, greaterThan(rangeStart));
        final feedback = network.envelopes
            .skip(controlStart)
            .where((e) => e.recipientDeviceId == sender.identity!.deviceId)
            .map((e) => e.kind);
        await _waitForIroh(() => feedback.contains('attachment_complete'));
        expect(feedback, containsAll([
          'attachment_progress',
          'attachment_complete',
          'debug_file_test_result',
        ]));
      }
      expect(relayPermissions, isNotEmpty);
      expect(relayPermissions, everyElement(isFalse));
      expect(stores, isEmpty);
      expect(
        relay.storedEnvelopes.where((e) => e.kind != 'pairing_announcement'),
        isEmpty,
        reason: 'Unexpected stores on a direct transfer: $stores',
      );
    },
  );

  for (final outcome in [
    'direct',
    'pause',
    'cancel',
    'relay',
    'refuse',
    'saver',
    'limit',
    'retry',
  ]) {
    test('a stalled LAN chunk request with Iroh available: $outcome', () async {
      final network = _InProcessIrohNetwork(relayed: outcome == 'relay');
      final relay = _FakeRelayClient();
      final aliceLan = _InProcessLanDirectChannel(host: '192.168.68.10');
      final bobLan = _HeldChunkRequestChannel(host: '192.168.68.11');
      Future<MessengerController> member(
        String name,
        _InProcessLanDirectChannel lan,
      ) async {
        addTearDown(lan.stop);
        final side = await _createController(
          relayClient: relay,
          displayName: name,
          lanAddresses: [lan.host],
          lanDirectChannel: lan,
          transportRegistryFactory: network.registry,
          energyPolicy: EnergyPolicy.fixed(
            outcome == 'saver' ? EnergyMode.saver : EnergyMode.unconstrained,
          ),
        );
        addTearDown(side.dispose);
        await side.updateGlobalConnectivity(
          _lanAndIroh,
        );
        await side.setEnergyBudget(EnergyBudgetSetting.balanced);
        return side;
      }

      final alice = await member('Alice', aliceLan);
      final bob = await member('Bob', bobLan);
      addTearDown(() {
        if (!bobLan.release.isCompleted) bobLan.release.complete();
      });
      await _pairControllers(alice, bob);
      var requests = 0;
      network.holdEnvelope = (envelope) async {
        if (envelope.kind == 'attachment_chunk_request') {
          requests++;
          if (outcome == 'retry' && requests == 1) {
            bob.irohTransferLimitBytesForTesting = 1;
            throw StateError('First direct handoff failed');
          }
        }
        return false;
      };
      final bytes = Uint8List.fromList([7, 9, 3]);
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: bytes,
        fileName: 'slow-request.bin',
      );
      final peer = alice.identity!.deviceId;
      await _waitForIroh(
        () => bob
            .messagesFor(peer)
            .any((m) => m.attachment?.fileName == 'slow-request.bin'),
      );
      final id = bob
          .messagesFor(peer)
          .singleWhere((m) => m.attachment?.fileName == 'slow-request.bin')
          .attachment!
          .id;
      if (bob.attachmentAwaitingAcceptance(id)) {
        await bob.acceptIncomingAttachment(id);
      }
      await bobLan.started.future.timeout(const Duration(seconds: 3));
      expect(requests, 0);
      if (outcome == 'limit') bob.irohTransferLimitBytesForTesting = 1;
      if (outcome == 'refuse') {
        bob.applyPeerContentRefusalsForTesting(
          peer,
          const ContentRefusals({
            TransportKind.iroh: {ContentClass.fileSmall},
          }).toJson(),
          sentAt: DateTime.now().toUtc().add(const Duration(minutes: 1)),
        );
        expect(
          bob.fileBlocksAllowedForTesting(
            peer,
            TransportKind.iroh,
            bytes.length,
          ),
          isFalse,
        );
      }
      if (outcome == 'pause') await bob.pauseAttachment(id);
      if (outcome == 'cancel') await bob.cancelTransfer(id);
      if (outcome == 'direct') {
        await _waitForIroh(
          () => bob.attachmentAvailableLocally(id),
          timeout: const Duration(seconds: 3),
          reason: 'direct Iroh can carry the request while LAN is stalled',
        );
        expect(requests, 1);
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 1250));
        expect(requests, outcome == 'retry' ? 1 : 0);
        expect(bob.attachmentAvailableLocally(id), isFalse);
      }
      bobLan.release.complete();
      if (outcome == 'pause' || outcome == 'cancel') return;
      await _waitForIroh(() => bob.attachmentAvailableLocally(id));
      expect(
        await File((await bob.attachmentCachePathFor(id))!).readAsBytes(),
        bytes,
      );
      expect(requests, outcome == 'direct' || outcome == 'retry' ? 1 : 0);
    });
  }

  test(
    'a file to a peer on both LAN and Iroh goes over both at once',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final aliceLan = _InProcessLanDirectChannel(host: '192.168.61.10');
      final bobLan = _InProcessLanDirectChannel(host: '192.168.61.11');
      addTearDown(aliceLan.stop);
      addTearDown(bobLan.stop);
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: const ['192.168.61.10'],
        lanDirectChannel: aliceLan,
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-striped',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const ['192.168.61.11'],
        lanDirectChannel: bobLan,
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-striped',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      for (final side in [alice, bob]) {
        await side.updateGlobalConnectivity(
          _lanAndIroh.copyWith(irohRelayEnabled: false),
        );
      }
      await _pairControllers(alice, bob);
      // The ordinary send path (the debug battle test pins LAN only).
      final bytes = Uint8List(24 * 1024 * 1024);
      for (var i = 0; i < bytes.length; i += 4099) {
        bytes[i] = i & 0xff;
      }
      final sourceRoot = await Directory.systemTemp.createTemp(
        'conest-striped-',
      );
      addTearDown(() => sourceRoot.delete(recursive: true));
      final sourceFile = File('${sourceRoot.path}/striped.bin');
      await sourceFile.writeAsBytes(bytes);
      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'striped-source',
          fileName: 'striped.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          filePath: sourceFile.path,
        ),
      );
      ChatMessage? received;
      for (var step = 0; step < 3000; step++) {
        received = bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment?.fileName == 'striped.bin')
            .firstOrNull;
        if (received != null) {
          if (bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
            await bob.acceptIncomingAttachment(received.attachment!.id);
          }
          if (bob.attachmentAvailableLocally(received.attachment!.id)) break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(received, isNotNull);
      final cache = await bob.attachmentCachePathFor(received!.attachment!.id);
      expect(cache, isNotNull);
      expect(await File(cache!).readAsBytes(), bytes);
      expect(bobLan.acceptedBlocks, greaterThan(0), reason: 'LAN carried some');
      expect(
        network.attachmentRanges,
        greaterThan(0),
        reason: 'Iroh carried some',
      );
    },
  );

  for (final lanPolicy in [
    TransportPolicy.automatic,
    TransportPolicy.disabled,
    TransportPolicy.askBeforeUse,
  ]) {
    final striped = lanPolicy == TransportPolicy.automatic;
    test(
      striped
          ? 'group file pieces to a member on both LAN and Iroh go over both'
          : 'group file pieces stay on Iroh with LAN policy ${lanPolicy.name}',
      () async {
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        final aliceLan = _InProcessLanDirectChannel(host: '192.168.63.10');
        final bobLan = _InProcessLanDirectChannel(host: '192.168.63.11');
        addTearDown(aliceLan.stop);
        addTearDown(bobLan.stop);
        final aliceRoot = await Directory.systemTemp.createTemp('conest_gfs_a-');
        final bobRoot = await Directory.systemTemp.createTemp('conest_gfs_b-');
        addTearDown(() async {
          if (await aliceRoot.exists()) await aliceRoot.delete(recursive: true);
          if (await bobRoot.exists()) await bobRoot.delete(recursive: true);
        });
        _GroupRetryAdapter? retry;
        Future<TransportRegistry?> registry(IdentityRecord identity) async {
          if (lanPolicy != TransportPolicy.askBeforeUse) {
            return network.registry(identity);
          }
          final bridge = _InProcessIrohBridge(network, identity.irohEndpointId!);
          network.bridges[bridge.endpointId] = bridge;
          final adapter = retry = _GroupRetryAdapter(
            bridge: bridge,
            secretKeySeed: base64Decode(identity.signingPrivateKeyBase64!),
            relayEnabled: identity.connectivity.irohRelayEnabled,
            expectedEndpointId: identity.irohEndpointId,
          );
          return TransportRegistry([adapter]);
        }

        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          lanAddresses: const ['192.168.63.10'],
          lanDirectChannel: aliceLan,
          transportRegistryFactory: registry,
          attachmentRootProvider: () async => aliceRoot,
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          lanAddresses: const ['192.168.63.11'],
          lanDirectChannel: bobLan,
          transportRegistryFactory: network.registry,
          attachmentRootProvider: () async => bobRoot,
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        for (final side in [alice, bob]) {
          await side.updateGlobalConnectivity(
            _irohOnlyConnectivity.copyWith(
              irohRelayEnabled: false,
              lanEnabled: true,
              transportPolicies: {
                TransportKind.iroh: TransportPolicy.automatic,
                TransportKind.lan: lanPolicy,
              },
            ),
          );
        }
        await _pairControllers(alice, bob);
        final group = await alice.createGroup(
          title: 'Striped',
          members: [alice.contacts.single],
        );
        await _waitForIroh(() => bob.groups.isNotEmpty, reason: 'group');
        final content = Uint8List(14 * 1024 * 1024);
        for (var i = 0; i < content.length; i += 4099) {
          content[i] = i & 0xff;
        }
        final source = await File(
          '${aliceRoot.path}/big.bin',
        ).writeAsBytes(content);
        // Availability and request controls also travel as binary frames.
        // Count only payload frames (the smallest piece here is 2 MiB).
        final lan = <int>[];
        final iroh = <int>[];
        aliceLan.beforeBlockPut = (block) async {
          if (block.ciphertext.length > 1024 * 1024) lan.add(block.ciphertext.length);
        };
        network.onGroupFileFrame = (bytes) {
          if (bytes > 1024 * 1024) iroh.add(bytes);
        };
        final elapsed = Stopwatch()..start();
        await alice.publishGroupFile(
          groupId: group.groupId,
          path: source.path,
          fileName: 'big.bin',
          mimeType: 'application/octet-stream',
        );
        final eventId = alice
            .messagesForGroup(group.groupId)
            .singleWhere((message) => message.groupFile != null)
            .id;
        try {
          await _waitForIroh(
            () =>
                bob.groupFileSession(eventId)?.download.state ==
                GroupFileDownloadState.complete,
            reason: 'group file download',
            timeout: const Duration(seconds: 60),
          );
        } finally {
          final download = bob.groupFileSession(eventId)?.download;
          // ignore: avoid_print
          print('GROUP_STRIPED ms=${elapsed.elapsedMilliseconds} lan=$lan iroh=$iroh '
              'state=${download?.state} verified=${download?.scheduler.verifiedPieces} '
              'bytes=${download?.verifiedBytes} error=${download?.lastError}');
          if (download?.state != GroupFileDownloadState.complete) {
            for (final side in [alice, bob]) {
              for (final line in side.recentDebugLog.where(
                (line) => line.toLowerCase().contains('group file'),
              ).take(16)) {
                // ignore: avoid_print
                print(line);
              }
            }
          }
        }
        expect(await File(bob.groupFilePathFor(eventId)!).readAsBytes(), content);
        expect(bobLan.acceptedBlocks, striped ? greaterThan(0) : equals(0));
        if (!striped) expect(aliceLan.acceptedBlocks, 0);
        expect(
          network.groupFileHeaders.where((h) => h.eventId == eventId),
          isNotEmpty,
          reason: 'Iroh carried some',
        );
        expect(lan, striped ? isNotEmpty : isEmpty);
        expect(iroh, isNotEmpty, reason: 'Iroh carried a piece');
        if (lanPolicy == TransportPolicy.askBeforeUse) {
          expect(retry?.retiredBeforeRetry, isTrue);
          expect(retry?.retryAuthorized, isTrue);
          expect(retry?.first?.mayRetry?.call(), isFalse);
          expect(
            retry!.first!.beforeHandoff!,
            throwsA(isA<TransportSendCancelled>()),
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  for (final mode in _LanStartupCase.values) {
    test(
      'LAN startup relay budget ${mode.name}',
      () => _testLanStartup(mode),
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test('while LAN works, a file does not use an Iroh relay path', () async {
    final network = _InProcessIrohNetwork(relayed: true);
    final relay = _FakeRelayClient();
    final aliceLan = _InProcessLanDirectChannel(host: '192.168.64.10');
    final bobLan = _InProcessLanDirectChannel(host: '192.168.64.11');
    addTearDown(aliceLan.stop);
    addTearDown(bobLan.stop);
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      lanAddresses: const ['192.168.64.10'],
      lanDirectChannel: aliceLan,
      transportRegistryFactory: network.registry,
      debugBuildId: 'debug-norelay',
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      lanAddresses: const ['192.168.64.11'],
      lanDirectChannel: bobLan,
      transportRegistryFactory: network.registry,
      debugBuildId: 'debug-norelay',
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    for (final side in [alice, bob]) {
      await side.updateGlobalConnectivity(
        _lanAndIroh,
      );
    }
    await _pairControllers(alice, bob);
    // The ordinary send path (the debug battle test pins LAN only).
    final bytes = Uint8List(24 * 1024 * 1024);
    for (var i = 0; i < bytes.length; i += 4099) {
      bytes[i] = i & 0xff;
    }
    final sourceRoot = await Directory.systemTemp.createTemp('conest-striped-');
    addTearDown(() => sourceRoot.delete(recursive: true));
    final sourceFile = File('${sourceRoot.path}/striped.bin');
    await sourceFile.writeAsBytes(bytes);
    await alice.sendAttachmentSource(
      contact: alice.contacts.single,
      source: StagedAttachment(
        id: 'striped-source',
        fileName: 'striped.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: bytes.length,
        filePath: sourceFile.path,
      ),
    );
    ChatMessage? received;
    for (var step = 0; step < 3000; step++) {
      received = bob
          .messagesFor(alice.identity!.deviceId)
          .where((m) => m.attachment?.fileName == 'striped.bin')
          .firstOrNull;
      if (received != null) {
        if (bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
          await bob.acceptIncomingAttachment(received.attachment!.id);
        }
        if (bob.attachmentAvailableLocally(received.attachment!.id)) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(received, isNotNull);
    final cache = await bob.attachmentCachePathFor(received!.attachment!.id);
    expect(cache, isNotNull);
    expect(await File(cache!).readAsBytes(), bytes);
    expect(bobLan.acceptedBlocks, greaterThan(0), reason: 'LAN carried it');
    // One block may probe Iroh before LAN is measured; once LAN has proved
    // itself no more go over the relay path.
    expect(
      network.attachmentRanges,
      lessThanOrEqualTo(1),
      reason: 'blocks took an Iroh relay path while LAN worked',
    );
  });

  test(
    'a file whose only route is refused waits for another instead of failing',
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
      for (final side in [alice, bob]) {
        await side.updateGlobalConnectivity(_irohOnlyConnectivity);
      }
      await _pairControllers(alice, bob);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(
          contentRefusals: const ContentRefusals().withRefused(
            TransportKind.iroh,
            ContentClass.fileMedium,
            true,
          ),
        ),
      );
      final sourceRoot = await Directory.systemTemp.createTemp('conest-wait-');
      addTearDown(() => sourceRoot.delete(recursive: true));
      final bytes = Uint8List(12 * 1024 * 1024);
      final file = await File('${sourceRoot.path}/w.bin').writeAsBytes(bytes);
      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'w',
          fileName: 'w.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          filePath: file.path,
        ),
      );
      final bobId = bob.identity!.deviceId;
      for (var i = 0; i < 150; i++) {
        await bob.pollNow();
        await alice.pollNow();
        final incoming = bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment != null)
            .firstOrNull;
        if (incoming != null &&
            bob.attachmentAwaitingAcceptance(incoming.attachment!.id)) {
          await bob.acceptIncomingAttachment(incoming.attachment!.id);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final sent = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.attachment?.fileName == 'w.bin');
      expect(sent.state, isNot(DeliveryState.failed));
      final session = alice.transferSnapshots.where(
        (t) => t.id == sent.attachment!.id,
      );
      expect(session, isNotEmpty);
      expect(session.single.phase, isNot(TransferPhase.failed));
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('when LAN and Iroh both fail for a file, it keeps retrying instead of '
      'failing as if the peer lacked binary blocks', () async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final aliceLan = _InProcessLanDirectChannel(host: '192.168.65.10');
    final bobLan = _InProcessLanDirectChannel(host: '192.168.65.11');
    addTearDown(aliceLan.stop);
    addTearDown(bobLan.stop);
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      lanAddresses: const ['192.168.65.10'],
      lanDirectChannel: aliceLan,
      transportRegistryFactory: network.registry,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      lanAddresses: const ['192.168.65.11'],
      lanDirectChannel: bobLan,
      transportRegistryFactory: network.registry,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    for (final side in [alice, bob]) {
      await side.updateGlobalConnectivity(
        _lanAndIroh,
      );
    }
    await _pairControllers(alice, bob);
    final root = await Directory.systemTemp.createTemp('conest-bothfail-');
    addTearDown(() => root.delete(recursive: true));
    final bytes = Uint8List(10 * 1024 * 1024);
    final file = await File('${root.path}/b.bin').writeAsBytes(bytes);
    // Peer moved networks: nothing reaches it any more.
    aliceLan.blockPutOverride = () async => false;
    network.blockedPairs
      ..add((alice.identity!.irohEndpointId!, bob.identity!.irohEndpointId!))
      ..add((bob.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
    await alice.sendAttachmentSource(
      contact: alice.contacts.single,
      source: StagedAttachment(
        id: 'b',
        fileName: 'b.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: bytes.length,
        filePath: file.path,
      ),
    );
    for (var i = 0; i < 100; i++) {
      await bob.pollNow();
      await alice.pollNow();
      final incoming = bob
          .messagesFor(alice.identity!.deviceId)
          .where((m) => m.attachment != null)
          .firstOrNull;
      if (incoming != null &&
          bob.attachmentAwaitingAcceptance(incoming.attachment!.id)) {
        await bob.acceptIncomingAttachment(incoming.attachment!.id);
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    final sent = alice
        .messagesFor(bob.identity!.deviceId)
        .singleWhere((m) => m.attachment?.fileName == 'b.bin');
    final phase = alice.transferSnapshots
        .where((t) => t.id == sent.attachment!.id)
        .map((t) => t.phase)
        .firstOrNull;
    expect(phase, isNot(TransferPhase.failed));
    expect(sent.state, isNot(DeliveryState.failed));
  }, timeout: const Timeout(Duration(minutes: 1)));

  test(
    'a big group file (over the online limit) still reaches a member over LAN',
    () async {
      final relay = _FakeRelayClient();
      final aliceLan = _InProcessLanDirectChannel(host: '192.168.63.10');
      final bobLan = _InProcessLanDirectChannel(host: '192.168.63.11');
      addTearDown(aliceLan.stop);
      addTearDown(bobLan.stop);
      final aliceRoot = await Directory.systemTemp.createTemp('conest_gfs_a-');
      final bobRoot = await Directory.systemTemp.createTemp('conest_gfs_b-');
      addTearDown(() async {
        if (await aliceRoot.exists()) await aliceRoot.delete(recursive: true);
        if (await bobRoot.exists()) await bobRoot.delete(recursive: true);
      });
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: const ['192.168.63.10'],
        lanDirectChannel: aliceLan,
        attachmentRootProvider: () async => aliceRoot,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const ['192.168.63.11'],
        lanDirectChannel: bobLan,
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      // This test exercises large LAN transfers, independently of the
      // smaller media download defaults on a new profile.
      await bob.updateAutomaticDownloads(
        bob.defaultAutomaticDownloads.withLimit(
          DownloadCategory.file, 50 * 1024 * 1024, group: true,
        ),
      );
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Striped',
        members: [alice.contacts.single],
      );
      await _waitForIroh(() {
        unawaited(bob.pollNow());
        return bob.groups.isNotEmpty;
      }, reason: 'group');
      final content = Uint8List(50 * 1024 * 1024);
      bob.beginDebugFileTimingCapture();
      for (var i = 0; i < content.length; i += 4099) {
        content[i] = i & 0xff;
      }
      final source = await File(
        '${aliceRoot.path}/big.bin',
      ).writeAsBytes(content);
      await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'big.bin',
        mimeType: 'application/octet-stream',
      );
      final eventId = alice
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.groupFile != null)
          .id;
      await _waitForIroh(
        () {
          unawaited(bob.pollNow());
          unawaited(alice.pollNow());
          return bob.groupFileSession(eventId)?.download.state ==
              GroupFileDownloadState.complete;
        },
        reason: 'group file download',
        timeout: const Duration(seconds: 90),
      );
      expect(await File(bob.groupFilePathFor(eventId)!).readAsBytes(), content);
      final pieces = bob.groupFileSession(eventId)!.manifest.pieceHashes.length;
      expect(bob.debugGroupFileDataRoute(eventId, pieces), 'lanDirect');
      // One availability exchange and one request per piece. The author
      // already has the source and should never probe the receiver.
      expect(aliceLan.acceptedBlocks, pieces + 1);
      expect(bobLan.acceptedBlocks, pieces + 1);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'file blocks follow the content refusals: a refused LAN carries none',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final aliceLan = _InProcessLanDirectChannel(host: '192.168.62.10');
      final bobLan = _InProcessLanDirectChannel(host: '192.168.62.11');
      addTearDown(aliceLan.stop);
      addTearDown(bobLan.stop);
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        lanAddresses: const ['192.168.62.10'],
        lanDirectChannel: aliceLan,
        transportRegistryFactory: network.registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: const ['192.168.62.11'],
        lanDirectChannel: bobLan,
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      for (final side in [alice, bob]) {
        await side.updateGlobalConnectivity(
          _lanAndIroh.copyWith(irohRelayEnabled: false),
        );
      }
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(
          contentRefusals: const ContentRefusals().withRefused(
            TransportKind.lan,
            ContentClass.fileMedium,
            true,
          ),
        ),
      );
      await _pairControllers(alice, bob);
      expect(
        alice.fileBlocksAllowedForTesting(
          bob.identity!.deviceId,
          TransportKind.lan,
          8 * 1024 * 1024,
        ),
        isFalse,
      );
      final bytes = Uint8List(12 * 1024 * 1024);
      for (var i = 0; i < bytes.length; i += 4099) {
        bytes[i] = i & 0xff;
      }
      final sourceRoot = await Directory.systemTemp.createTemp(
        'conest-refuse-',
      );
      addTearDown(() => sourceRoot.delete(recursive: true));
      final sourceFile = File('${sourceRoot.path}/refused.bin');
      await sourceFile.writeAsBytes(bytes);
      await alice.sendAttachmentSource(
        contact: alice.contacts.single,
        source: StagedAttachment(
          id: 'refused-source',
          fileName: 'refused.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          filePath: sourceFile.path,
        ),
      );
      ChatMessage? received;
      for (var step = 0; step < 3000; step++) {
        received = bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment?.fileName == 'refused.bin')
            .firstOrNull;
        if (received != null) {
          if (bob.attachmentAwaitingAcceptance(received.attachment!.id)) {
            await bob.acceptIncomingAttachment(received.attachment!.id);
          }
          if (bob.attachmentAvailableLocally(received.attachment!.id)) break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(received, isNotNull);
      final cache = await bob.attachmentCachePathFor(received!.attachment!.id);
      expect(cache, isNotNull);
      expect(await File(cache!).readAsBytes(), bytes);
      expect(bobLan.acceptedBlocks, 0, reason: 'LAN is refused for files');
      expect(network.attachmentRanges, greaterThan(0));
    },
  );

  test(
    'verification progress renews the stall timer and cannot regress',
    () async {
      final timers = <Timer>[];
      await runZoned(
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
          addTearDown(alice.dispose);
          addTearDown(bob.dispose);
          await _pairControllers(alice, bob);
          await alice.sendAttachment(
            contact: alice.contacts.single,
            bytes: Uint8List(1024),
            fileName: 'verify.bin',
          );
          final descriptor = alice
              .messagesFor(bob.identity!.deviceId)
              .singleWhere((m) => m.attachment != null)
              .attachment!;
          final crypto = CryptoService(identityProvider: () => bob.identity!);
          var sequence = 0;
          Future<void> progress(int received, int bytes) async {
            final envelope = await crypto.encryptPayloadEnvelope(
              kind: 'attachment_progress',
              messageId: 'progress-${sequence++}',
              conversationId: crypto.conversationIdFor(
                alice.identity!.deviceId,
              ),
              senderAccountId: bob.identity!.accountId,
              senderDeviceId: bob.identity!.deviceId,
              recipientDeviceId: alice.identity!.deviceId,
              contact: bob.contacts.single,
              plaintext: jsonEncode({
                'attachmentId': descriptor.id,
                'received': received,
                'receivedBytes': bytes,
                'total': descriptor.effectiveChunkCount,
                'totalBytes': descriptor.sizeBytes,
                'verifying': true,
              }),
            );
            await alice.processEnvelopesForTesting([envelope]);
          }

          expect(timers, isNotEmpty);
          final initialTimer = timers.last;
          await progress(descriptor.effectiveChunkCount, descriptor.sizeBytes);
          expect(initialTimer.isActive, isFalse);
          expect(timers.last.isActive, isTrue);
          expect(
            alice.transferSnapshotFor(descriptor.id)!.phase,
            TransferPhase.verifying,
          );
          final verificationTimer = timers.last;
          await progress(descriptor.effectiveChunkCount, descriptor.sizeBytes);
          expect(
            verificationTimer.isActive,
            isFalse,
            reason:
                'verification heartbeats must renew the deadline even without new blocks',
          );
          final renewedTimer = timers.last;
          await progress(0, 0);
          expect(identical(timers.last, renewedTimer), isTrue);
          expect(
            alice.transferSnapshotFor(descriptor.id)!.phase,
            TransferPhase.verifying,
          );
          expect(alice.outboundAttachmentProgress(descriptor.id), 1);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == const Duration(seconds: 60)) timers.add(timer);
            return timer;
          },
        ),
      );
    },
  );

  for (final relayed in [false, true]) {
    test(
      'different-network Iroh messaging and file tests use ${relayed ? "default relay fallback" : "direct connections"} without Conest relays',
      () async {
        final network = _InProcessIrohNetwork(relayed: relayed);
        final relay = _FakeRelayClient();
        final aliceChannel = _InProcessLanDirectChannel(host: '192.168.10.2');
        final bobChannel = _InProcessLanDirectChannel(host: '192.168.20.2');
        final alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
          lanAddresses: ['192.168.10.2'],
          lanDirectChannel: aliceChannel,
          transportRegistryFactory: network.registry,
          debugBuildId: 'debug-iroh-fallback',
        );
        final bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          lanAddresses: ['192.168.20.2'],
          lanDirectChannel: bobChannel,
          transportRegistryFactory: network.registry,
          debugBuildId: 'debug-iroh-fallback',
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        for (final controller in [alice, bob]) {
          await controller.updateGlobalConnectivity(
            _lanAndIroh,
          );
        }
        await _pairControllers(alice, bob);
        aliceChannel.transientFailureCount = 10000;
        bobChannel.transientFailureCount = 10000;
        relay.shouldFailStore = (_, _, _, _, _) => true;
        relay.storedEnvelopes.clear();
        for (final sender in [alice, bob]) {
          await sender.sendMessage(
            contact: sender.contacts.single,
            body: 'Across networks',
          );
          final result = await sender
              .runDebugFileBattleTest(
                contact: sender.contacts.single,
                sizeMiB: 5,
              )
              .timeout(const Duration(seconds: 30));
          expect(result.success, isTrue, reason: result.detail);
        }
        expect(
          alice
              .messagesFor(bob.identity!.deviceId)
              .where((m) => !m.outbound && m.body == 'Across networks'),
          hasLength(1),
        );
        expect(
          bob
              .messagesFor(alice.identity!.deviceId)
              .where((m) => !m.outbound && m.body == 'Across networks'),
          hasLength(1),
        );
        // Exercise the ordinary picker/send path, including a failed binary
        // LAN upload falling through to Iroh and the >30 MiB relay policy.
        final manualBytes = Uint8List(31 * 1024 * 1024)..[0] = 17;
        final sourceRoot = await Directory.systemTemp.createTemp(
          'conest-manual-iroh-',
        );
        addTearDown(() => sourceRoot.delete(recursive: true));
        final sourceFile = File('${sourceRoot.path}/manual-large.bin');
        await sourceFile.writeAsBytes(manualBytes);
        await alice.sendAttachmentSource(
          contact: alice.contacts.single,
          source: StagedAttachment(
            id: 'manual-source',
            fileName: 'manual-large.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: manualBytes.length,
            filePath: sourceFile.path,
          ),
        );
        ChatMessage? manual;
        for (var step = 0; step < 2000; step++) {
          manual = bob
              .messagesFor(alice.identity!.deviceId)
              .where((m) => m.attachment?.fileName == 'manual-large.bin')
              .firstOrNull;
          if (manual != null) {
            if (bob.attachmentAwaitingAcceptance(manual.attachment!.id)) {
              await bob.acceptIncomingAttachment(manual.attachment!.id);
            }
            if (bob.attachmentAvailableLocally(manual.attachment!.id)) break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(manual, isNotNull);
        expect(manual!.attachment!.chunkSize, 4 * 1024 * 1024);
        final cache = await bob.attachmentCachePathFor(manual.attachment!.id);
        expect(cache, isNotNull);
        expect(await File(cache!).length(), manualBytes.length);
        expect((await File(cache).openRead(0, 1).first).single, 17);
        expect(relay.storedEnvelopes, isEmpty);
      },
    );
  }

  test(
    'Iroh-only transfers use 1 MiB blocks with receivers that take them',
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
      for (final controller in [alice, bob]) {
        await controller.updateGlobalConnectivity(_irohOnlyConnectivity);
      }
      await _pairControllers(alice, bob);
      relay.shouldFailStore = (_, _, _, _, _) => true;
      expect(
        alice.contacts.single.featureCapabilities,
        contains(ApplicationCapability.irohBlock1MiBV1),
      );
      final bytes = Uint8List.fromList(
        List.generate(2 * 1024 * 1024 + 3001, (index) => index * 7 % 251),
      );
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: bytes,
        fileName: 'iroh-1mib.bin',
      );
      ChatMessage? received;
      await _waitForIroh(() {
        received = bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment?.fileName == 'iroh-1mib.bin')
            .firstOrNull;
        final id = received?.attachment?.id;
        if (id != null && bob.attachmentAwaitingAcceptance(id)) {
          unawaited(bob.acceptIncomingAttachment(id));
        }
        return id != null && bob.attachmentAvailableLocally(id);
      }, reason: 'the 1 MiB-block transfer did not finish');
      expect(received!.attachment!.chunkSize, 1024 * 1024);
      final cache = await bob.attachmentCachePathFor(received!.attachment!.id);
      expect(await File(cache!).readAsBytes(), bytes);
    },
  );

  test(
    'transfer retries wait for the blocks in flight at the measured rate',
    () {
      // Nothing measured yet: assume a slow 1 Mbit/s path, so four 1 MiB
      // blocks get a minute rather than the old fixed 30 seconds.
      expect(
        MessengerController.transferRetryDelay(
          attempt: 0,
          blockBytes: 1024 * 1024,
          window: 4,
          bytesPerSecond: null,
        ),
        greaterThanOrEqualTo(const Duration(seconds: 60)),
      );
      // A fast LAN keeps the base backoff.
      expect(
        MessengerController.transferRetryDelay(
          attempt: 0,
          blockBytes: 4 * 1024 * 1024,
          window: 4,
          bytesPerSecond: 50 * 1024 * 1024,
        ),
        const Duration(seconds: 30),
      );
      // A slow relay path (200 KiB/s) with 4 MiB in flight: well over a minute.
      expect(
        MessengerController.transferRetryDelay(
          attempt: 0,
          blockBytes: 1024 * 1024,
          window: 4,
          bytesPerSecond: 200 * 1024,
        ),
        greaterThan(const Duration(seconds: 40)),
      );
      // Bounded.
      expect(
        MessengerController.transferRetryDelay(
          attempt: 9,
          blockBytes: 4 * 1024 * 1024,
          window: 4,
          bytesPerSecond: 1,
        ),
        lessThanOrEqualTo(const Duration(minutes: 10)),
      );
    },
  );

  test(
    'a file over the Iroh limit is refused while no LAN path works',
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
      // LAN stays enabled, so the send is staged; it just never works.
      for (final controller in [alice, bob]) {
        await controller.updateGlobalConnectivity(
          _lanAndIroh,
        );
        controller.irohTransferLimitBytesForTesting = 1024 * 1024;
      }
      await _pairControllers(alice, bob);
      relay.shouldFailStore = (_, _, _, _, _) => true;
      // No LAN path has worked: the file is refused up front, not offered
      // and left waiting.
      await expectLater(
        alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: Uint8List(3 * 1024 * 1024),
          fileName: 'big.bin',
        ),
        throwsA(isA<IrohTransferLimitException>()),
      );
      expect(
        bob
            .messagesFor(alice.identity!.deviceId)
            .where((m) => m.attachment != null),
        isEmpty,
      );
      expect(
        network.envelopes.where((e) => e.kind == 'attachment_chunk'),
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'Iroh limit blocks oversized manual and debug sends before preparation and honors both peers',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final aliceVault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: aliceVault,
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-limit',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        debugBuildId: 'debug-limit',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final contact = alice.contacts.single;
      expect(alice.effectiveMaxAttachmentSizeFor(contact), 100 * 1024 * 1024);
      await expectLater(
        alice.sendAttachmentSource(
          contact: contact,
          source: StagedAttachment(
            id: 'oversized',
            fileName: 'oversized.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 100 * 1024 * 1024 + 1,
            filePath: '/does-not-exist',
          ),
        ),
        throwsA(isA<IrohTransferLimitException>()),
      );
      await expectLater(
        alice.runDebugFileBattleTest(contact: contact, sizeMiB: 125),
        throwsA(isA<IrohTransferLimitException>()),
      );
      await alice.updateIrohTransferLimitEnabled(false);
      expect(
        (await aliceVault.load())
            .identity!
            .connectivity
            .irohTransferLimitEnabled,
        isFalse,
      );
      expect(
        alice.effectiveMaxAttachmentSizeFor(contact),
        MessengerController.maxLanAttachmentSizeBytes,
      );
      await expectLater(
        alice.runDebugFileBattleTest(contact: contact, sizeMiB: 125),
        throwsA(isA<IrohTransferLimitException>()),
        reason: 'receiver limit is still on',
      );
      expect(alice.messagesFor(contact.deviceId), isEmpty);
      expect(bob.messagesFor(alice.identity!.deviceId), isEmpty);
      final matrix = await alice.runDebugFileBattleTestMatrix(contact: contact);
      expect(matrix.map((result) => result.sizeMiB), [5, 15, 30, 100]);
      expect(matrix.every((result) => result.success), isTrue);
      expect(alice.debugFileTestStatus, contains('100 MiB Iroh limit'));
      await alice.updateIrohTransferLimitEnabled(true);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(lanEnabled: true),
      );
      expect(
        alice.effectiveMaxAttachmentSizeFor(contact),
        MessengerController.maxLanAttachmentSizeBytes,
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'repeated LAN hints preserve the endpoint and prefer the shared subnet',
    () async {
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        lanAddresses: ['192.168.3.55'],
      );
      addTearDown(controller.dispose);
      final hint = <String, dynamic>{
        'senderLanDirectPort': 43210,
        'senderLanAddresses': ['172.17.0.1', '192.168.3.11'],
        'senderLanBinaryVersion': 1,
      };
      controller.cachePeerLanDirectHintForTesting('peer', hint);
      final before = controller.peerLanDirectEndpointForTesting('peer')!;
      expect(before.host, '192.168.3.11');
      before.consecutiveFailures = 1;
      controller.cachePeerLanDirectHintForTesting('peer', hint);
      expect(
        identical(before, controller.peerLanDirectEndpointForTesting('peer')),
        isTrue,
      );
      expect(before.consecutiveFailures, 1);
      expect(before.alternateHosts, ['172.17.0.1']);
    },
  );

  testWidgets(
    'storage reserve warning offers Download anyway and Settings exposes its switch',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      late MessengerController alice;
      late MessengerController bob;
      late String id;
      await tester.runAsync(() async {
        final relay = _FakeRelayClient();
        alice = await _createController(
          relayClient: relay,
          displayName: 'Alice',
        );
        bob = await _createController(
          relayClient: relay,
          displayName: 'Bob',
          storageCapacityProvider: (_) async => const StorageCapacity(
            freeBytes: 512 * 1024,
            totalBytes: 10 * 1024 * 1024,
          ),
        );
        await _pairControllers(alice, bob);
        await bob.updateGlobalConnectivity(
          bob.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: Uint8List(64 * 1024),
          fileName: 'reserve-ui.bin',
        );
        await bob.pollNow();
        id = bob
            .messagesFor(alice.identity!.deviceId)
            .singleWhere((m) => m.attachment != null)
            .attachment!
            .id;
        await bob.acceptIncomingAttachment(id);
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
      expect(find.text('Download anyway'), findsOneWidget);
      expect(find.textContaining('10% free-space reserve'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Download anyway'));
        await _waitForIroh(
          () =>
              !bob.attachmentAwaitingAcceptance(id) &&
              !bob.attachmentAcceptanceInProgress(id),
        );
      });
      await tester.pump(const Duration(milliseconds: 250));
      expect(bob.identity!.connectivity.storageReserveEnabled, isTrue);
      expect(find.text('Download anyway'), findsNothing);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: app.SettingsDialog(
              controller: bob,
              updateService: updates,
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('settings-category-Storage')));
      await tester.pump();
      await tester.ensureVisible(find.text('Keep 10% of storage free'));
      await tester.runAsync(() async {
        await tester.tap(find.text('Keep 10% of storage free'));
        await _waitForIroh(
          () => !bob.identity!.connectivity.storageReserveEnabled,
        );
      });
      await tester.pump();
      expect(bob.identity!.connectivity.storageReserveEnabled, isFalse);
      expect(bob.identity!.connectivity.irohTransferLimitEnabled, isTrue);
      await tester.tap(
        find.byKey(const ValueKey('settings-category-Connectivity')),
      );
      await tester.pump();
      await tester.ensureVisible(
        find.text('Limit Iroh files to 100 MiB (recommended)'),
      );
      await tester.runAsync(() async {
        await tester.tap(
          find.text('Limit Iroh files to 100 MiB (recommended)'),
        );
        await _waitForIroh(
          () => !bob.identity!.connectivity.irohTransferLimitEnabled,
        );
      });
      await tester.pump();
      expect(bob.identity!.connectivity.irohTransferLimitEnabled, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await bob.cancelTransfer(id);
      });
    },
  );

  for (final disableGlobally in [false, true]) {
    test(
      'storage reserve can be bypassed with global setting=$disableGlobally',
      () async {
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
          storageCapacityProvider: (_) async => const StorageCapacity(
            freeBytes: 512 * 1024,
            totalBytes: 10 * 1024 * 1024,
          ),
        );
        addTearDown(alice.dispose);
        addTearDown(bob.dispose);
        await _pairControllers(alice, bob);
        await bob.updateGlobalConnectivity(
          bob.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
        final bytes = Uint8List.fromList(List<int>.filled(64 * 1024, 73));
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: bytes,
          fileName: 'reserve.bin',
        );
        await bob.pollNow();
        final id = bob
            .messagesFor(alice.identity!.deviceId)
            .singleWhere((m) => m.attachment != null)
            .attachment!
            .id;
        await bob.acceptIncomingAttachment(id);
        expect(bob.attachmentAwaitingAcceptance(id), isTrue);
        expect(bob.canDownloadIgnoringStorageReserve(id), isTrue);
        expect(
          bob.transferSnapshotFor(id)?.error,
          contains('10% free-space reserve'),
        );
        await bob.pollNow();
        await _waitForIroh(
          () => vault._snapshot.transferSessions.any(
            (s) => s.storageReserveBlocked,
          ),
        );
        expect(
          TransferSession.fromJson(
            vault._snapshot.transferSessions.single.toJson(),
          ).storageReserveBlocked,
          isTrue,
        );
        if (disableGlobally) {
          await bob.updateStorageReserveEnabled(false);
          expect(
            (await vault.load()).identity!.connectivity.storageReserveEnabled,
            isFalse,
          );
        }
        await bob.acceptIncomingAttachment(
          id,
          ignoreStorageReserve: !disableGlobally,
        );
        expect(bob.attachmentAwaitingAcceptance(id), isFalse);
        expect(
          bob.identity!.connectivity.storageReserveEnabled,
          !disableGlobally,
        );
        for (var i = 0; i < 10 && !bob.attachmentAvailableLocally(id); i++) {
          await alice.pollNow();
          await bob.pollNow();
        }
        expect(bob.attachmentBytesFor(id), bytes);
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: bytes,
          fileName: 'second.bin',
        );
        await alice.pollNow();
        await bob.pollNow();
        final secondId = bob
            .messagesFor(alice.identity!.deviceId)
            .singleWhere((m) => m.attachment?.fileName == 'second.bin')
            .attachment!
            .id;
        await bob.acceptIncomingAttachment(secondId);
        expect(
          bob.attachmentAwaitingAcceptance(secondId),
          !disableGlobally,
          reason:
              'A one-time override must not disable the reserve for subsequent files',
        );
      },
    );
  }

  test(
    'Download anyway rechecks actual free space and refuses unknown capacity',
    () async {
      StorageCapacity? capacity = const StorageCapacity(
        freeBytes: 512 * 1024,
        totalBytes: 10 * 1024 * 1024,
      );
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        storageCapacityProvider: (_) async => capacity,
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
        fileName: 'full.bin',
      );
      await bob.pollNow();
      final id = bob
          .messagesFor(alice.identity!.deviceId)
          .singleWhere((m) => m.attachment != null)
          .attachment!
          .id;
      await bob.acceptIncomingAttachment(id);
      expect(bob.canDownloadIgnoringStorageReserve(id), isTrue);
      capacity = const StorageCapacity(
        freeBytes: 1024,
        totalBytes: 10 * 1024 * 1024,
      );
      await bob.acceptIncomingAttachment(id, ignoreStorageReserve: true);
      expect(bob.attachmentAwaitingAcceptance(id), isTrue);
      expect(bob.canDownloadIgnoringStorageReserve(id), isFalse);
      expect(
        bob.transferSnapshotFor(id)?.error,
        contains('Not enough free storage'),
      );
      await bob.updateStorageReserveEnabled(false);
      await bob.acceptIncomingAttachment(id);
      expect(bob.attachmentAwaitingAcceptance(id), isTrue);
      capacity = null;
      await bob.acceptIncomingAttachment(id, ignoreStorageReserve: true);
      expect(bob.attachmentAwaitingAcceptance(id), isTrue);
      expect(
        bob.transferSnapshotFor(id)?.error,
        contains('Could not check available storage'),
      );
    },
  );

  test(
    'canceling an in-flight binary block prevents retries and fallback delivery',
    () async {
      final relay = _FakeRelayClient();
      final aliceChannel = _InProcessLanDirectChannel(host: '192.168.70.10');
      final bobChannel = _InProcessLanDirectChannel(host: '192.168.70.11');
      final vault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        lanAddresses: [aliceChannel.host],
        lanDirectChannel: aliceChannel,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        lanAddresses: [bobChannel.host],
        lanDirectChannel: bobChannel,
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
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var attempts = 0;
      aliceChannel.blockPutOverride = () async {
        attempts++;
        await release.future;
        return false;
      };
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'cancel.bin',
      );
      await bob.pollNow();
      final id = bob
          .messagesFor(alice.identity!.deviceId)
          .singleWhere((m) => m.attachment != null)
          .attachment!
          .id;
      await bob.acceptIncomingAttachment(id);
      await _waitForIroh(() => attempts > 0);
      await alice.cancelTransfer(id);
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(attempts, 1);
      expect(
        vault._snapshot.transferSessions.single.state,
        TransferState.canceled,
      );
      expect(
        relay.storedEnvelopes.where((e) => e.kind == 'attachment_chunk'),
        isEmpty,
      );
      expect(
        alice
            .messagesFor(bob.identity!.deviceId)
            .singleWhere((m) => m.attachment?.id == id)
            .state,
        DeliveryState.canceled,
      );
    },
  );

  for (final relayed in [false, true]) {
    test(
      'Iroh pairing and two-way messages work with relayed=$relayed and legacy routes disabled',
      () async {
        final network = _InProcessIrohNetwork(relayed: relayed);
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
        await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
        await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
        relay.storedEnvelopes.clear();
        final result = await alice.addContactFromInvite(
          alias: 'Bob',
          payload: (await bob.buildInvite()).encodePayload(),
          codephrase: '',
        );
        expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
        await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
        expect(
          bob.contacts,
          isEmpty,
          reason: 'Bootstrap must still require approval',
        );
        await bob.approvePendingContactRequest(
          bob.pendingContactRequests.single.id,
        );
        expect(bob.contacts.single.hasPinnedIrohIdentity, isTrue);
        await _waitForIroh(
          () => network.envelopes.any(
            (e) => e.kind == 'contact_exchange' && e.protocolVersion == 2,
          ),
        );
        await alice.sendMessage(
          contact: alice.contacts.single,
          body: 'Hello over Iroh',
        );
        await _waitForIroh(
          () => bob
              .messagesFor(alice.identity!.deviceId)
              .any((m) => m.body == 'Hello over Iroh'),
        );
        await bob.sendMessage(
          contact: bob.contacts.single,
          body: 'Reply over Iroh',
        );
        await _waitForIroh(
          () => alice
              .messagesFor(bob.identity!.deviceId)
              .any((m) => m.body == 'Reply over Iroh'),
        );
        await _waitForIroh(
          () => alice
              .messagesFor(bob.identity!.deviceId)
              .where((m) => m.outbound)
              .every((m) => m.state == DeliveryState.delivered),
        );
        final bytes = Uint8List.fromList(
          List<int>.generate(256 * 1024 + 3, (i) => i % 251),
        );
        await alice.sendAttachment(
          contact: alice.contacts.single,
          bytes: bytes,
          fileName: 'iroh.bin',
        );
        await _waitForIroh(
          () => bob
              .messagesFor(alice.identity!.deviceId)
              .any((m) => m.attachment != null),
        );
        final attachmentId = bob
            .messagesFor(alice.identity!.deviceId)
            .singleWhere((m) => m.attachment != null)
            .attachment!
            .id;
        await bob.acceptIncomingAttachment(attachmentId);
        await _waitForIroh(() => bob.attachmentAvailableLocally(attachmentId));
        // Disk availability precedes the asynchronous in-memory cache load.
        // Wait for that accessor before comparing bytes, as the UI does.
        await _waitForIroh(() => bob.attachmentBytesFor(attachmentId) != null);
        expect(bob.attachmentBytesFor(attachmentId), bytes);
        await _waitForIroh(
          () =>
              alice.transferSnapshotFor(attachmentId)?.phase ==
              TransferPhase.completed,
        );
        expect(
          relay.storedEnvelopes.where((e) => e.kind != 'pairing_announcement'),
          isEmpty,
        );
      },
    );
  }

  test(
    'native Iroh direct contact adding works without LAN or any relay',
    () async {
      final relay = _FakeRelayClient()
        ..shouldFailStore = (_, _, _, _, _) => true;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: _directNativeIrohRegistry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: _directNativeIrohRegistry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      for (final peer in [alice, bob]) {
        await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
        expect(peer.identity!.connectivity.lanEnabled, isFalse);
      }

      final result = await alice.addContactFromInvite(
        alias: 'Bob',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      // The request is sent in the background; Bob must approve it.
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
      await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      expect(bob.contacts.single.hasPinnedIrohIdentity, isTrue);
      await _waitForIroh(
        () =>
            alice.contacts.single.featureCapabilityVersion == 1 &&
            alice.contacts.single.canSendOutbound,
      );

      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'Direct hello',
      );
      await _waitForIroh(
        () => bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'Direct hello'),
      );
      await bob.sendMessage(contact: bob.contacts.single, body: 'Direct reply');
      await _waitForIroh(
        () => alice
            .messagesFor(bob.identity!.deviceId)
            .any((m) => m.body == 'Direct reply'),
      );
      expect(relay.storedEnvelopes, isEmpty);
    },
  );

  // Live network qualification: build conest_native with
  // `--features test-relay-only` and set CONEST_IROH_TEST_RELAY_ONLY=1 so
  // endpoints have no IP transports and must use the public Iroh relays.
  test(
    'native Iroh contact adding works through the public Iroh relays only',
    () async {
      final adapters = <IrohTransportAdapter>[];
      Future<TransportRegistry?> relayOnlyRegistry(
        IdentityRecord identity,
      ) async {
        final bridge = FfiNativeIrohBridge.tryCreate();
        if (bridge == null) {
          throw StateError('The native Iroh bridge is unavailable.');
        }
        final adapter = IrohTransportAdapter(
          bridge: bridge,
          secretKeySeed: Uint8List.fromList(
            base64Decode(identity.signingPrivateKeyBase64!),
          ),
          relayEnabled: true,
          expectedEndpointId: identity.irohEndpointId,
        );
        adapters.add(adapter);
        return TransportRegistry(<TransportAdapter>[adapter]);
      }

      Future<void> waitForRelay(bool Function() ready, String reason) async {
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while (!ready() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(ready(), isTrue, reason: reason);
      }

      final relay = _FakeRelayClient()
        ..shouldFailStore = (_, _, _, _, _) => true;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: relayOnlyRegistry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: relayOnlyRegistry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      for (final peer in [alice, bob]) {
        await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
        expect(peer.identity!.connectivity.irohRelayEnabled, isTrue);
      }

      final result = await alice.addContactFromInvite(
        alias: 'Bob',
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      // The request is sent in the background; Bob must approve it.
      expect(result.exchangeStatus, ContactExchangeStatus.pendingApproval);
      await waitForRelay(
        () => bob.pendingContactRequests.isNotEmpty,
        'contact request did not arrive over the Iroh relay',
      );
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      expect(bob.contacts.single.hasPinnedIrohIdentity, isTrue);
      await waitForRelay(
        () =>
            alice.contacts.single.featureCapabilityVersion == 1 &&
            alice.contacts.single.canSendOutbound,
        'acceptance did not return over the Iroh relay',
      );
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'Relayed hello',
      );
      await waitForRelay(
        () => bob
            .messagesFor(alice.identity!.deviceId)
            .any((m) => m.body == 'Relayed hello'),
        'message did not arrive over the Iroh relay',
      );
      await bob.sendMessage(
        contact: bob.contacts.single,
        body: 'Relayed reply',
      );
      await waitForRelay(
        () => alice
            .messagesFor(bob.identity!.deviceId)
            .any((m) => m.body == 'Relayed reply'),
        'reply did not arrive over the Iroh relay',
      );
      expect(relay.storedEnvelopes, isEmpty);
      // Prove no direct path existed: relay-only endpoints bind no IP
      // transports, so they have no direct address to advertise.
      expect(adapters, hasLength(2));
      for (final adapter in adapters) {
        expect(adapter.status, isNotNull);
        expect(adapter.status!.directAddresses, isEmpty);
      }
    },
    skip: Platform.environment['CONEST_IROH_TEST_RELAY_ONLY'] == null
        ? 'Requires the live Iroh relays and a test-relay-only native build'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Iroh group history signed polls and scheduled file captions converge',
    () async {
      final network = _InProcessIrohNetwork();
      final relayClient = _FakeRelayClient();
      final attachmentRoot = await Directory.systemTemp.createTemp(
        'conest-scheduled-group-caption-',
      );
      final aliceAttachmentRoot = Directory(
        p.join(attachmentRoot.path, 'alice'),
      );
      final bobAttachmentRoot = Directory(p.join(attachmentRoot.path, 'bob'));
      await aliceAttachmentRoot.create();
      await bobAttachmentRoot.create();
      addTearDown(() => attachmentRoot.delete(recursive: true));
      final alice = await _createController(
        relayClient: relayClient,
        displayName: 'Alice',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => aliceAttachmentRoot,
      );
      final bob = await _createController(
        relayClient: relayClient,
        displayName: 'Bob',
        internetRelayHost: null,
        transportRegistryFactory: network.registry,
        attachmentRootProvider: () async => bobAttachmentRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await alice.addContactFromInvite(
        alias: bob.identity!.displayName,
        payload: (await bob.buildInvite()).encodePayload(),
        codephrase: '',
      );
      await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      await _waitForIroh(
        () =>
            alice.contacts.single.featureCapabilityVersion == 1 &&
            bob.contacts.single.featureCapabilityVersion == 1,
        reason: 'authenticated application capability exchange',
      );
      expect(
        alice.contacts.single.featureCapabilities,
        contains(ApplicationCapability.groupPollsV1),
      );
      expect(
        bob.contacts.single.featureCapabilities,
        contains(ApplicationCapability.groupFileCaptionsV2),
      );
      final restoredContact = ContactRecord.fromJson(
        alice.contacts.single.toJson(),
      );
      expect(restoredContact.featureCapabilityVersion, 1);
      expect(
        restoredContact.featureCapabilities,
        alice.contacts.single.featureCapabilities,
      );
      final bobContact = alice.contacts.single;
      final group = await alice.createGroup(
        title: 'Poll delivery',
        members: <ContactRecord>[bobContact],
      );
      await _waitForIroh(
        () =>
            bob.groups.any((candidate) => candidate.groupId == group.groupId) &&
            alice.pendingGroupMembershipDeliveries.isEmpty,
        reason: 'group membership delivery',
      );
      final aliceGroup = alice.groups.singleWhere(
        (candidate) => candidate.groupId == group.groupId,
      );
      final bobProfile = aliceGroup.memberProfileFor(bob.identity!.deviceId)!;
      expect(bobProfile.featureCapabilityVersion, 1);
      expect(
        bobProfile.featureCapabilities,
        contains(ApplicationCapability.groupPollsV1),
      );
      expect(
        GroupMemberProfile.fromJson(bobProfile.toJson()).featureCapabilities,
        bobProfile.featureCapabilities,
      );

      await alice.createGroupPoll(
        groupId: group.groupId,
        question: 'Choose one',
        options: const <String>['First', 'Second'],
      );
      await _waitForIroh(
        () => bob
            .messagesForGroup(group.groupId)
            .any((message) => message.poll?.question == 'Choose one'),
        reason: 'poll delivery',
      );
      final poll = bob
          .messagesForGroup(group.groupId)
          .singleWhere((message) => message.poll?.question == 'Choose one')
          .poll!;

      await expectLater(
        bob.sendGroupMessage(
          groupId: group.groupId,
          body: 'Conflicting poll ID',
          poll: PollDefinition(
            id: poll.id,
            question: 'Different immutable question',
            options: const <String>['Yes', 'No'],
            mode: PollChoiceMode.single,
            creatorDeviceId: bob.identity!.deviceId,
            createdAt: DateTime.now().toUtc(),
          ),
        ),
        throwsStateError,
      );

      await bob.voteInGroupPoll(
        groupId: group.groupId,
        pollId: poll.id,
        optionIndexes: const <int>[1],
      );
      await _waitForIroh(
        () =>
            alice
                .groupPollProjection(group.groupId, poll.id)
                ?.votes[bob.identity!.deviceId]
                ?.optionIndexes
                .join(',') ==
            '1',
        reason: 'vote delivery',
      );
      await alice.closeGroupPoll(groupId: group.groupId, pollId: poll.id);
      await _waitForIroh(
        () =>
            bob
                .groupPollProjection(group.groupId, poll.id)
                ?.definition
                .isClosed ==
            true,
        reason: 'close checkpoint delivery',
      );
      await expectLater(
        alice.closeGroupPoll(groupId: group.groupId, pollId: poll.id),
        throwsStateError,
      );

      final closed = bob.groupPollProjection(group.groupId, poll.id)!;
      expect(closed.definition.isClosed, isTrue);
      expect(closed.counts(), <int>[0, 1]);
      await bob.sendGroupMessage(
        groupId: group.groupId,
        body: 'late signed vote',
        pollVote: PollVote(
          pollId: poll.id,
          voterDeviceId: bob.identity!.deviceId,
          optionIndexes: const <String>['0'],
          changedAt: DateTime.now().toUtc(),
        ),
      );
      await _waitForIroh(
        () =>
            alice
                .groupPollProjection(group.groupId, poll.id)
                ?.unconfirmedVotes[bob.identity!.deviceId]
                ?.optionIndexes
                .join(',') ==
            '0',
        reason: 'late vote remains visible as unconfirmed',
      );
      final afterLateVote = alice.groupPollProjection(group.groupId, poll.id)!;
      expect(
        afterLateVote.votes[bob.identity!.deviceId]?.optionIndexes,
        <String>['1'],
      );
      expect(afterLateVote.counts(), <int>[0, 1]);

      await alice.createGroupPoll(
        groupId: group.groupId,
        question: 'Empty close checkpoint',
        options: const <String>['Yes', 'No'],
      );
      await _waitForIroh(
        () => bob
            .messagesForGroup(group.groupId)
            .any(
              (message) => message.poll?.question == 'Empty close checkpoint',
            ),
        reason: 'second poll delivery',
      );
      final emptyCheckpointPoll = bob
          .messagesForGroup(group.groupId)
          .singleWhere(
            (message) => message.poll?.question == 'Empty close checkpoint',
          )
          .poll!;
      await alice.closeGroupPoll(
        groupId: group.groupId,
        pollId: emptyCheckpointPoll.id,
      );
      await _waitForIroh(
        () =>
            bob
                .groupPollProjection(group.groupId, emptyCheckpointPoll.id)
                ?.definition
                .isClosed ==
            true,
        reason: 'empty close checkpoint delivery',
      );
      await bob.sendGroupMessage(
        groupId: group.groupId,
        body: 'late vote after empty checkpoint',
        pollVote: PollVote(
          pollId: emptyCheckpointPoll.id,
          voterDeviceId: bob.identity!.deviceId,
          optionIndexes: const <String>['0'],
          changedAt: DateTime.now().toUtc(),
        ),
      );
      await _waitForIroh(
        () =>
            alice
                .groupPollProjection(group.groupId, emptyCheckpointPoll.id)
                ?.unconfirmedVotes[bob.identity!.deviceId]
                ?.optionIndexes
                .join(',') ==
            '0',
        reason: 'vote outside empty checkpoint stays unconfirmed',
      );
      expect(
        alice
            .groupPollProjection(group.groupId, emptyCheckpointPoll.id)!
            .counts(),
        <int>[0, 0],
      );

      final source = await File(
        p.join(aliceAttachmentRoot.path, 'scheduled-caption.txt'),
      ).writeAsBytes(<int>[1, 2, 3]);
      final scheduled = await alice.scheduleGroupAttachment(
        groupId: group.groupId,
        source: StagedAttachment(
          id: 'scheduled-caption-source',
          fileName: 'scheduled-caption.txt',
          mimeType: 'text/plain',
          sizeBytes: 3,
          filePath: source.path,
        ),
        scheduledAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      await alice.editScheduledMessage(scheduled.id, 'Group file caption');
      await alice.sendScheduledMessageNow(scheduled.id);
      final dispatchedSchedule = alice.scheduledMessages.singleWhere(
        (entry) => entry.id == scheduled.id,
      );
      expect(
        dispatchedSchedule.state,
        ScheduledMessageState.sent,
        reason:
            dispatchedSchedule.failureReason ??
            'The scheduled group attachment was not handed off.',
      );
      await _waitForIroh(
        () => bob
            .messagesForGroup(group.groupId)
            .any(
              (message) =>
                  message.groupFile?.fileName == 'scheduled-caption.txt' &&
                  message.body == 'Group file caption',
            ),
        reason: 'scheduled caption is signed with its group attachment',
      );
      final groupFileMessage = bob
          .messagesForGroup(group.groupId)
          .singleWhere(
            (message) => message.groupFile?.fileName == 'scheduled-caption.txt',
          );
      final retryEventId = await alice.publishGroupFile(
        groupId: group.groupId,
        path: source.path,
        fileName: 'scheduled-caption.txt',
        mimeType: 'text/plain',
        caption: 'Group file caption',
        scheduledOperationId: scheduled.id,
      );
      expect(retryEventId, groupFileMessage.groupHistoryEventId);
      await expectLater(
        bob.voteInGroupPoll(
          groupId: group.groupId,
          pollId: poll.id,
          optionIndexes: const <int>[0],
        ),
        throwsStateError,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'Iroh group history crosses partitions through a group-only carrier',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final peers = <MessengerController>[];
      final aliceVault = _MemoryVaultStore();
      for (final name in ['Alice', 'Bob', 'Carol', 'Dave']) {
        final peer = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
          vaultStore: name == 'Alice' ? aliceVault : null,
        );
        peers.add(peer);
        addTearDown(peer.dispose);
        await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
      }
      final [alice, bob, carol, dave] = peers;
      for (final peer in [bob, carol, dave]) {
        await alice.addContactFromInvite(
          alias: peer.identity!.displayName,
          payload: (await peer.buildInvite()).encodePayload(),
          codephrase: '',
        );
        await _waitForIroh(() => peer.pendingContactRequests.isNotEmpty);
        await peer.approvePendingContactRequest(
          peer.pendingContactRequests.single.id,
        );
      }
      final invitees = [bob, carol, dave];
      await _waitForIroh(
        () => invitees.every(
          (peer) =>
              alice.contactByDeviceId(peer.identity!.deviceId)?.canSendOutbound ==
              true,
        ),
        reason: 'All three contact approvals must reach Alice.',
      );
      final group = await alice.createGroup(
        title: 'Carried history',
        members: alice.contacts,
      );
      // Creation returns after sending. Exercise the non-owner decision
      // only once the invitees have actually installed and acknowledged it.
      await _waitForIroh(
        () =>
            alice.pendingGroupMembershipDeliveries.isEmpty &&
            invitees.every(
              (peer) => peer.groups.any(
                (row) =>
                    row.groupId == group.groupId &&
                    row.hasActiveMember(peer.identity!.deviceId) &&
                    row.ownerDeviceId == alice.identity!.deviceId,
              ),
            ),
        reason: 'All three invitees must join before history policy changes.',
      );
      expect(
        await alice.groupHistoryIncludesEarlierMessages(group.groupId),
        isTrue,
      );
      await expectLater(
        bob.setGroupHistoryIncludesEarlierMessages(group.groupId, false),
        throwsStateError,
      );
      await alice.setGroupHistoryIncludesEarlierMessages(group.groupId, false);
      expect(
        await alice.groupHistoryIncludesEarlierMessages(group.groupId),
        isFalse,
      );
      await alice.setGroupHistoryIncludesEarlierMessages(group.groupId, true);
      expect(
        await alice.groupHistoryIncludesEarlierMessages(group.groupId),
        isTrue,
      );
      await _waitForIroh(
        () =>
            [bob, carol, dave].every((peer) => peer.groups.isNotEmpty) &&
            alice.pendingGroupMembershipDeliveries.isEmpty,
      );
      final carolBridge = network.bridges.remove(
        carol.identity!.irohEndpointId,
      )!;
      final daveBridge = network.bridges.remove(dave.identity!.irohEndpointId)!;
      await alice.sendGroupMessage(
        groupId: group.groupId,
        body: 'Alice partition message',
      );
      await bob.sendGroupMessage(
        groupId: group.groupId,
        body: 'Bob partition message',
      );
      await bob.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: alice.identity!.deviceId,
      );
      final aliceBridge = network.bridges.remove(
        alice.identity!.irohEndpointId,
      )!;
      network.bridges[carol.identity!.irohEndpointId!] = carolBridge;
      carol.onConnectivityChanged(interfaceLabel: 'mobile');
      await _waitForIroh(
        () => carol.messagesForGroup(group.groupId).length == 2,
      );
      final bobBridge = network.bridges.remove(bob.identity!.irohEndpointId)!;
      network.bridges[dave.identity!.irohEndpointId!] = daveBridge;
      dave.requestGroupHistoryCatchUp(group.groupId);
      await _waitForIroh(
        () => dave.messagesForGroup(group.groupId).length == 2,
      );
      expect(
        dave
            .messagesForGroup(group.groupId)
            .map((message) => message.body)
            .toSet(),
        {'Alice partition message', 'Bob partition message'},
      );
      expect(dave.contactByDeviceId(carol.identity!.deviceId), isNull);
      expect(
        await dave.synchronizeGroupHistory(
          groupId: group.groupId,
          peerDeviceId: carol.identity!.deviceId,
        ),
        anyOf(0, 2),
      );
      expect(dave.messagesForGroup(group.groupId), hasLength(2));
      final original = alice
          .messagesForGroup(group.groupId)
          .firstWhere((message) => message.body == 'Alice partition message');
      await expectLater(
        dave.changeGroupMessage(
          groupId: group.groupId,
          messageId: original.id,
          body: 'Forged edit',
        ),
        throwsStateError,
      );
      await alice.changeGroupMessage(
        groupId: group.groupId,
        messageId: original.id,
        body: 'Alice edited offline',
      );
      network.bridges[alice.identity!.irohEndpointId!] = aliceBridge;
      await carol.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: alice.identity!.deviceId,
      );
      expect(
        carol
            .messagesForGroup(group.groupId)
            .firstWhere((message) => message.id == original.id)
            .body,
        'Alice edited offline',
      );
      await alice.changeGroupMessage(
        groupId: group.groupId,
        messageId: original.id,
        delete: true,
      );
      // More than a projection page arrives after the deletion. Catch-up must
      // still update an older message already displayed by the receiving peer.
      final journal = await aliceVault.openGroupHistory(group.groupId);
      final identity = alice.identity!;
      var head = (await journal.authorHead(identity.deviceId))!;
      final signingKey = SimpleKeyPairData(
        base64Decode(identity.signingPrivateKeyBase64!),
        publicKey: SimplePublicKey(
          base64Decode(identity.signingPublicKeyBase64!),
          type: KeyPairType.ed25519,
        ),
        type: KeyPairType.ed25519,
      );
      for (var index = 0; index < 55; index++) {
        head = await GroupHistoryEvent.sign(
          groupId: group.groupId,
          authorAccountId: identity.accountId,
          authorDeviceId: identity.deviceId,
          keyPair: signingKey,
          sequence: head.sequence + 1,
          previousEventId: head.eventId,
          lamport: head.lamport + 1,
          membershipId: head.membershipId,
          kind: GroupEventKind.message,
          payload: {
            'messageId': 'later-$index',
            'body': 'Later $index',
            'createdAt': DateTime.utc(2026, 9, 15).toIso8601String(),
          },
        );
        await journal.append(head);
      }
      await carol.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: alice.identity!.deviceId,
      );
      network.bridges.remove(alice.identity!.irohEndpointId);
      await dave.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: carol.identity!.deviceId,
      );
      expect(
        dave.messagesForGroup(group.groupId).map((message) => message.body),
        contains('Bob partition message'),
      );
      expect(
        dave
            .messagesForGroup(group.groupId)
            .any((message) => message.id == original.id),
        isFalse,
      );

      // Close a poll in Alice's partition while Bob casts a vote in the
      // connected partition. The signed checkpoint must remain stable when
      // the carrier later brings Bob's vote to all four peers.
      network.bridges[alice.identity!.irohEndpointId!] = aliceBridge;
      network.bridges[bob.identity!.irohEndpointId!] = bobBridge;
      await alice.createGroupPoll(
        groupId: group.groupId,
        question: 'Partitioned close',
        options: const ['Alice side', 'Bob side'],
      );
      // Bob missed the synthetic journal page above. Rejoin through history
      // sync before voting, rather than assuming a live poll envelope also
      // supplies every predecessor in its signed author chain.
      for (final peer in [bob, carol, dave]) {
        await peer.synchronizeGroupHistory(
          groupId: group.groupId,
          peerDeviceId: alice.identity!.deviceId,
        );
      }
      await _waitForIroh(
        () => peers.every(
          (peer) => peer
              .messagesForGroup(group.groupId)
              .any((message) => message.poll?.question == 'Partitioned close'),
        ),
        reason: 'poll definition reaches every member before partition',
      );
      final partitionPoll = alice
          .messagesForGroup(group.groupId)
          .singleWhere(
            (message) => message.poll?.question == 'Partitioned close',
          )
          .poll!;
      final isolatedAlice = network.bridges.remove(
        alice.identity!.irohEndpointId,
      )!;
      await alice.voteInGroupPoll(
        groupId: group.groupId,
        pollId: partitionPoll.id,
        optionIndexes: const [0],
      );
      await alice.closeGroupPoll(
        groupId: group.groupId,
        pollId: partitionPoll.id,
      );
      await bob.voteInGroupPoll(
        groupId: group.groupId,
        pollId: partitionPoll.id,
        optionIndexes: const [1],
      );
      await _waitForIroh(
        () =>
            carol
                .groupPollProjection(group.groupId, partitionPoll.id)
                ?.votes[bob.identity!.deviceId]
                ?.optionIndexes
                .single ==
            '1',
        reason: 'the connected partition received the authenticated vote',
      );
      network.bridges[alice.identity!.irohEndpointId!] = isolatedAlice;
      for (final peer in peers) {
        if (peer == alice) continue;
        await peer.synchronizeGroupHistory(
          groupId: group.groupId,
          peerDeviceId: alice.identity!.deviceId,
        );
      }
      await alice.synchronizeGroupHistory(
        groupId: group.groupId,
        peerDeviceId: bob.identity!.deviceId,
      );
      await _waitForIroh(
        () => peers.every((peer) {
          final projection = peer.groupPollProjection(
            group.groupId,
            partitionPoll.id,
          );
          return projection?.definition.isClosed == true &&
              projection?.counts().join(',') == '1,0' &&
              projection?.unconfirmedVotes.containsKey(
                    bob.identity!.deviceId,
                  ) ==
                  true;
        }),
        reason:
            'all peers converge on the close checkpoint and retain the late vote as unconfirmed',
      );

      await dave.loadOlderGroupHistory(group.groupId);
      expect(
        dave
            .messagesForGroup(group.groupId)
            .any((message) => message.id == original.id),
        isFalse,
      );
      expect(
        network.envelopes.where((envelope) => envelope.kind == 'group_history'),
        isNotEmpty,
      );
      expect(
        relay.storedEnvelopes.where(
          (envelope) => envelope.kind != 'pairing_announcement',
        ),
        isEmpty,
      );
    },
    // About 25 s of real work on a quiet machine (many history syncs in a
    // row): the default 30 s fails on a slow runner without any hang.
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Iroh group admission excludes earlier history and survives later policy changes',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final peers = <MessengerController>[];
      for (final name in ['Alice', 'Bob', 'Carol']) {
        final peer = await _createController(
          relayClient: relay,
          displayName: name,
          internetRelayHost: null,
          transportRegistryFactory: network.registry,
        );
        peers.add(peer);
        addTearDown(peer.dispose);
        await peer.updateGlobalConnectivity(_irohOnlyConnectivity);
      }
      final [alice, bob, carol] = peers;
      Future<void> catchUp(String phase) async {
        await carol
            .synchronizeGroupHistory(
              groupId: alice.groups.single.groupId,
              peerDeviceId: alice.identity!.deviceId,
            )
            .timeout(
              const Duration(seconds: 8),
              onTimeout: () {
                throw StateError(
                  '$phase timed out. Alice: ${alice.recentDebugLog.join("\n")} Carol: ${carol.recentDebugLog.join("\n")}',
                );
              },
            );
      }

      for (final peer in [bob, carol]) {
        await alice.addContactFromInvite(
          alias: peer.identity!.displayName,
          payload: (await peer.buildInvite()).encodePayload(),
          codephrase: '',
        );
        await _waitForIroh(() => peer.pendingContactRequests.isNotEmpty);
        await peer.approvePendingContactRequest(
          peer.pendingContactRequests.single.id,
        );
      }
      final group = await alice.createGroup(
        title: 'Admission policy',
        members: [
          alice.contacts.firstWhere(
            (peer) => peer.deviceId == bob.identity!.deviceId,
          ),
        ],
      );
      await _waitForIroh(
        () =>
            bob.groups.isNotEmpty &&
            alice.pendingGroupMembershipDeliveries.isEmpty,
      );
      await alice.sendGroupMessage(
        groupId: group.groupId,
        body: 'before admission',
      );
      await alice.setGroupHistoryIncludesEarlierMessages(group.groupId, false);
      await alice.addGroupMembers(
        groupId: group.groupId,
        members: [
          alice.contacts.firstWhere(
            (peer) => peer.deviceId == carol.identity!.deviceId,
          ),
        ],
      );
      await _waitForIroh(
        () =>
            carol.groups.isNotEmpty &&
            alice.pendingGroupMembershipDeliveries.isEmpty,
      );
      await catchUp('admission catch-up');
      expect(carol.messagesForGroup(group.groupId), isEmpty);
      final bridge = network.bridges.remove(carol.identity!.irohEndpointId)!;
      await alice.sendGroupMessage(
        groupId: group.groupId,
        body: 'after admission',
      );
      network.bridges[carol.identity!.irohEndpointId!] = bridge;
      carol.onConnectivityChanged(interfaceLabel: 'mobile');
      await catchUp('admission catch-up');
      expect(
        carol.messagesForGroup(group.groupId).map((message) => message.body),
        ['after admission'],
      );
      String? cursor;
      var pages = 0;
      do {
        cursor = await carol.loadOlderGroupHistory(
          group.groupId,
          beforeEventId: cursor,
        );
        expect(++pages, lessThan(10));
      } while (cursor != null);
      expect(
        carol.messagesForGroup(group.groupId).map((message) => message.body),
        ['after admission'],
      );
      await alice.setGroupHistoryIncludesEarlierMessages(group.groupId, true);
      await _waitForIroh(() => alice.pendingGroupMembershipDeliveries.isEmpty);
      await catchUp('admission catch-up');
      expect(
        carol.messagesForGroup(group.groupId).map((message) => message.body),
        ['after admission'],
      );
    },
  );

  test(
    'repeated group service replacements retain every pending hardware cleanup',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final media = _HeldGroupCloseMedia();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: media,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: FakeCallMedia(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final original = await alice.createGroup(
        title: 'Original',
        members: alice.contacts,
      );
      await alice.joinOrStartGroupCall(original.groupId);
      final first = alice.groupCallService!;
      media.closeGate = Completer<void>();
      addTearDown(() {
        if (!media.closeGate!.isCompleted) media.closeGate!.complete();
      });
      // Neither the leave queue nor the fallback close deadline means
      // the platform has finished closing the old microphone.
      final timeouts = <void Function()>[];
      await runZoned(
        () => alice.resetIdentity(),
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, duration, callback) {
            if (duration != const Duration(seconds: 5)) {
              return parent.createTimer(zone, duration, callback);
            }
            final timer = parent.createTimer(zone, duration, callback);
            timeouts.add(() {
              timer.cancel();
              zone.run(callback);
            });
            return timer;
          },
        ),
      );
      await pumpEventQueue();
      expect(timeouts, isNotEmpty);
      for (var pass = 0; pass < 2; pass++) {
        timeouts.removeAt(0)();
        await pumpEventQueue();
      }
      await alice.createIdentity(
        displayName: 'Idle replacement',
        internetRelayHost: null,
        internetRelayPort: defaultRelayPort,
        localRelayPort: defaultRelayPort,
      );
      final idle = alice.groupCallService!;
      expect(identical(first, idle), false);
      expect(first.mediaBusy, true);
      await alice.resetIdentity();
      await alice.createIdentity(
        displayName: 'Newest',
        internetRelayHost: null,
        internetRelayPort: defaultRelayPort,
        localRelayPort: defaultRelayPort,
      );
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      final newest = await alice.createGroup(
        title: 'Newest',
        members: alice.contacts,
      );
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        alice.joinOrStartGroupCall(newest.groupId),
        throwsStateError,
      );
      expect(media.opened, true, reason: 'Original close still owns hardware');
      media.closeGate!.complete();
      await _waitForIroh(() => !first.mediaBusy);
      await alice.joinOrStartGroupCall(newest.groupId);
      expect(media.opened, true);
      await Future<void>.delayed(Duration.zero);
      expect(alice.groupCallService!.active, isNotNull);
      expect(
        media.opened,
        true,
        reason: 'No previous cleanup can close the new call',
      );
    },
  );

  test('with no call, the app is not woken for calls', () async {
    final bridge = _VoiceRecordingBridge();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      platformBridge: bridge,
      ratchetEngine: FakeRatchetEngine(),
    );
    addTearDown(alice.dispose);
    expect(alice.groupCallService, isNotNull);
    var notified = 0;
    void count() => notified++;
    alice.addListener(count);
    addTearDown(() => alice.removeListener(count));
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(bridge.foreground, isEmpty);
    expect(notified, lessThan(2));
  });

  test(
    'a group-call signal that cannot go says why in the debug log',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: FakeCallMedia(),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: FakeCallMedia(),
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Called',
        members: alice.contacts,
      );
      await _waitForIroh(() => bob.groups.isNotEmpty);
      // Then Bob cannot be reached: the call's first signal to him fails.
      relay.shouldFailStore = (_, _, _, _, _) => true;
      network.blockedPairs
        ..add((alice.identity!.irohEndpointId!, bob.identity!.irohEndpointId!))
        ..add((bob.identity!.irohEndpointId!, alice.identity!.irohEndpointId!));
      await alice.joinOrStartGroupCall(group.groupId);
      await _waitForIroh(() {
        unawaited(alice.groupCallService?.tick());
        return alice.recentDebugLog.any(
          (line) => line.contains('Group call: ') && line.contains('not sent'),
        );
      }, reason: 'nothing said why the call signal did not go');
    },
  );

  testWidgets('a call started in a group is announced in that group only', (
    tester,
  ) async {
    late MessengerController alice;
    late MessengerController bob;
    late GroupRecord called;
    late GroupRecord other;
    await tester.runAsync(() async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: FakeCallMedia(),
      );
      bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
        groupCallMedia: FakeCallMedia(),
      );
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      await _pairControllers(alice, bob);
      called = await alice.createGroup(
        title: 'Called',
        members: alice.contacts,
      );
      other = await alice.createGroup(title: 'Other', members: alice.contacts);
      await _waitForIroh(() => bob.groups.length == 2);
      await alice.joinOrStartGroupCall(called.groupId);
      await _waitForIroh(() {
        unawaited(alice.groupCallService?.tick());
        return bob.groupCallService?.rooms.isNotEmpty ?? false;
      }, reason: 'Bob hears of the call');
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Column(
            children: [
              GroupCallBanner(controller: bob),
              GroupCallBanner(controller: bob, groupId: other.groupId),
              GroupCallBanner(
                key: const ValueKey('called-banner'),
                controller: bob,
                groupId: called.groupId,
              ),
            ],
          ),
        ),
      ),
    );
    // Only in the group's own chat, not over the app or in other chats.
    expect(find.textContaining('started a call'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('called-banner')),
        matching: find.textContaining('started a call in Called'),
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      alice.dispose();
      bob.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
  });

  test('a group call tells Android only what changed', () async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final bridge = _VoiceRecordingBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: bridge,
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
      groupCallMedia: FakeCallMedia(),
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
      groupCallMedia: FakeCallMedia(),
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
    await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
    await _pairControllers(alice, bob);
    final group = await alice.createGroup(
      title: 'Quiet upkeep',
      members: alice.contacts,
    );
    await alice.joinOrStartGroupCall(group.groupId);
    await Future<void>.delayed(Duration.zero);
    final before = bridge.foreground.length;
    for (var i = 0; i < 5; i++) {
      await alice.groupCallService!.tick();
      await Future<void>.delayed(Duration.zero);
    }
    expect(bridge.foreground.length, before);
  });

  test('call upkeep never falls back to relays', () async {
    final network = _InProcessIrohNetwork();
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
      groupCallMedia: FakeCallMedia(),
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      transportRegistryFactory: network.registry,
      ratchetEngine: FakeRatchetEngine(),
      groupCallMedia: FakeCallMedia(),
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final group = await alice.createGroup(
      title: 'Upkeep routes',
      members: alice.contacts,
    );
    await bob.pollNow();
    await alice.joinOrStartGroupCall(group.groupId);
    // Bob drops off every live route; only the relay could still reach him.
    final aliceIroh = alice.identity!.irohEndpointId!;
    final bobIroh = bob.identity!.irohEndpointId!;
    network.blockedPairs
      ..add((aliceIroh, bobIroh))
      ..add((bobIroh, aliceIroh));
    final relayed = <String>[];
    // (The fake also carries LAN delivery, which is a live route.)
    relay.shouldFailStore = (host, _, _, _, envelope) {
      if (envelope.kind == 'group_call_signal' && host == 'relay.example') {
        relayed.add(envelope.messageId);
      }
      return false;
    };
    for (var i = 0; i < 12; i++) {
      await alice.groupCallService!.tick();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(relayed, isEmpty);
  });

  test(
    'empty group ticks preserve a live Android 1:1 foreground call',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final bridge = _VoiceRecordingBridge();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: bridge,
        transportRegistryFactory: network.registry,
        ratchetEngine: FakeRatchetEngine(),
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
      await Future<void>.delayed(Duration.zero);
      expect(bridge.foreground.last, 'connected');
      final before = bridge.foreground.length;
      await alice.groupCallService!.tick();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.foreground.skip(before), isNot(contains('idle')));
      expect(bridge.foreground.last, 'connected');
      expect(alice.voiceCallService!.mediaBusy, true);
    },
  );

  test('the strict fake relay keeps a lease until it is acknowledged or '
      'runs out, and hands the same oldest rows out again', () async {
    final relay = _FakeRelayClient()
      ..strictLeases = true
      ..leaseLength = const Duration(milliseconds: 150);
    RelayEnvelope envelope(int i) => RelayEnvelope(
      protocolVersion: 3,
      kind: 'direct_message',
      messageId: 'm$i',
      conversationId: 'c',
      senderAccountId: 'a',
      senderDeviceId: 's',
      recipientDeviceId: 'r',
      createdAt: DateTime.now().toUtc(),
    );
    for (var i = 0; i < 3; i++) {
      await relay.storeEnvelope(
        host: 'h',
        port: 1,
        recipientDeviceId: 'r',
        envelope: envelope(i),
      );
    }
    Future<RelayFetchBatch> fetch({int limit = 64}) =>
        relay.fetchLeasedEnvelopes(
          host: 'h',
          port: 1,
          recipientDeviceId: 'r',
          limit: limit,
        );
    final first = await fetch(limit: 2);
    expect(first.envelopes.map((e) => e.messageId), ['m0', 'm1']);
    // Under lease: the next fetch gets the rest only.
    final second = await fetch();
    expect(second.envelopes.map((e) => e.messageId), ['m2']);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    // Nothing acknowledged: the same oldest rows come back, oldest first.
    final again = await fetch();
    expect(again.envelopes.map((e) => e.messageId), ['m0', 'm1', 'm2']);
    await relay.acknowledgeLease(
      host: 'h',
      port: 1,
      recipientDeviceId: 'r',
      leaseId: again.leaseId!,
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect((await fetch()).envelopes, isEmpty);
  });
}

enum _LanStartupCase { healthy, failed, stalled, direct, unavailable, relayOff }

Future<void> _testLanStartup(_LanStartupCase mode) async {
  final network = _InProcessIrohNetwork(
    relayed: mode != _LanStartupCase.direct,
  );
  final relay = _FakeRelayClient();
  final aliceLan = _InProcessLanDirectChannel(host: '192.168.65.10');
  final bobLan = _InProcessLanDirectChannel(host: '192.168.65.11');
  addTearDown(aliceLan.stop);
  addTearDown(bobLan.stop);
  final alice = await _createController(
    relayClient: relay,
    displayName: 'Alice',
    lanAddresses: const ['192.168.65.10'],
    lanDirectChannel: aliceLan,
    transportRegistryFactory: network.registry,
    debugBuildId: 'debug-lan-budget',
    energyPolicy: mode == _LanStartupCase.stalled
        ? EnergyPolicy.fixed(EnergyMode.unconstrained)
        : null,
  );
  final bob = await _createController(
    relayClient: relay,
    displayName: 'Bob',
    lanAddresses: const ['192.168.65.11'],
    lanDirectChannel: bobLan,
    transportRegistryFactory: network.registry,
    debugBuildId: 'debug-lan-budget',
    energyPolicy: mode == _LanStartupCase.stalled
        ? EnergyPolicy.fixed(EnergyMode.unconstrained)
        : null,
  );
  addTearDown(alice.dispose);
  addTearDown(bob.dispose);
  for (final side in [alice, bob]) {
    await side.updateGlobalConnectivity(
      _lanAndIroh,
    );
  }
  await _pairControllers(alice, bob);
  for (final side in [alice, bob]) {
    if (mode == _LanStartupCase.stalled) {
      await side.setEnergyBudget(EnergyBudgetSetting.balanced);
      expect(side.energyBudgetForTesting.hedgedBlocks, isTrue);
    } else if (mode == _LanStartupCase.unavailable) {
      await side.updateGlobalConnectivity(
        side.identity!.connectivity.copyWith(lanEnabled: false),
      );
    }
  }
  const chunkSize = 4 * 1024 * 1024;
  final started = <int>{};
  final initialWindow = Completer<void>();
  final relayFallback = Completer<void>();
  final releaseLan = Completer<void>();
  void note(int index) {
    started.add(index);
    if (started.length >= 4 && !initialWindow.isCompleted) {
      initialWindow.complete();
    }
  }

  var allowedAttempts = 0;
  network.onAttachmentRangeAttempt = (range, allowRelay) {
    note(range.offset ~/ chunkSize);
    if (allowRelay) allowedAttempts++;
    if (allowedAttempts >= 2 && !relayFallback.isCompleted) {
      relayFallback.complete();
    }
  };
  aliceLan.beforeBlockPut = (block) async {
    note(block.index);
    await releaseLan.future;
  };
  if (mode == _LanStartupCase.failed) {
    aliceLan.blockPutOverride = () async => false;
  }
  addTearDown(() {
    if (!releaseLan.isCompleted) releaseLan.complete();
  });
  final bytes = Uint8List(24 * 1024 * 1024);
  for (var index = 0; index < bytes.length; index += 4099) {
    bytes[index] = index & 0xff;
  }
  final root = await Directory.systemTemp.createTemp('conest-lan-budget-');
  addTearDown(() => root.delete(recursive: true));
  final source = File('${root.path}/budget.bin');
  await source.writeAsBytes(bytes);
  await alice.sendAttachmentSource(
    contact: alice.contacts.single,
    source: StagedAttachment(
      id: 'lan-budget-source',
      fileName: 'budget.bin',
      mimeType: 'application/octet-stream',
      sizeBytes: bytes.length,
      filePath: source.path,
    ),
  );
  ChatMessage? received;
  await _waitForIroh(() {
    received = bob
        .messagesFor(alice.identity!.deviceId)
        .where((m) => m.attachment?.fileName == 'budget.bin')
        .firstOrNull;
    return received != null;
  });
  if (mode == _LanStartupCase.relayOff) {
    for (final side in [alice, bob]) {
      await side.updateGlobalConnectivity(
        side.identity!.connectivity.copyWith(irohRelayEnabled: false),
      );
    }
  }
  if (bob.attachmentAwaitingAcceptance(received!.attachment!.id)) {
    await bob.acceptIncomingAttachment(received!.attachment!.id);
  }
  try {
    await initialWindow.future.timeout(const Duration(seconds: 15));
    expect(
      bobLan.acceptedBlocks,
      0,
      reason: 'LAN completion remains explicitly gated',
    );
    if (mode == _LanStartupCase.direct || mode == _LanStartupCase.unavailable) {
      expect(
        network.attachmentRanges,
        greaterThan(1),
        reason:
            'direct Iroh still shares the initial window without waiting for LAN',
      );
    } else if (mode == _LanStartupCase.relayOff) {
      expect(network.attachmentRanges, 0);
      expect(
        allowedAttempts,
        0,
        reason: 'file policy cannot override relay-off',
      );
    } else {
      expect(
        network.attachmentRanges,
        lessThanOrEqualTo(1),
        reason: 'only one speculative relay block before LAN has an outcome',
      );
    }
    if (mode == _LanStartupCase.stalled) {
      await relayFallback.future.timeout(const Duration(seconds: 10));
      expect(
        network.attachmentRanges,
        greaterThan(1),
        reason: 'existing late-LAN hedge releases relay fallback',
      );
      expect(bobLan.acceptedBlocks, 0);
    }
  } finally {
    releaseLan.complete();
  }
  await _waitForIroh(
    () => bob.attachmentAvailableLocally(received!.attachment!.id),
    // Complete before the receiver's 30-second durable-range retry.
    timeout: const Duration(seconds: 20),
    reason: 'bounded LAN budget file integrity',
  );
  final cache = await bob.attachmentCachePathFor(received!.attachment!.id);
  expect(await File(cache!).readAsBytes(), bytes);
  if (mode == _LanStartupCase.failed || mode == _LanStartupCase.unavailable) {
    expect(
      network.attachmentRanges,
      greaterThan(1),
      reason: 'failed LAN releases relay fallback',
    );
    expect(bobLan.acceptedBlocks, 0);
  } else {
    expect(
      bobLan.acceptedBlocks,
      greaterThan(0),
      reason: 'LAN carries blocks after release',
    );
  }
  if (mode == _LanStartupCase.healthy || mode == _LanStartupCase.relayOff) {
    expect(network.attachmentRanges, lessThanOrEqualTo(1));
  }
}

class _HeldChunkRequestChannel extends _InProcessLanDirectChannel {
  _HeldChunkRequestChannel({required super.host});

  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<bool> putEnvelope({
    required String host,
    required int port,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (envelope.kind == 'attachment_chunk_request') {
      if (!started.isCompleted) started.complete();
      await release.future;
    }
    return super.putEnvelope(
      host: host,
      port: port,
      envelope: envelope,
      timeout: timeout,
    );
  }
}
