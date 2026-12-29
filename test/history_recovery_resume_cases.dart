part of 'messenger_controller_test.dart';

void registerHistoryRecoveryResumeCases(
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
  Function({VaultStore? aliceVault, DateTime Function()? syncClock})
  linkedPair,
  Future<void> Function(MessengerController, MessengerController) idleHistory,
) {
  const day = Duration(days: 1);
  const tick = Duration(microseconds: 1);
  test('M33 history waiting queue preserves subjects across catalog pages', () async {
    final vault = _MemoryVaultStore();
    final now = DateTime.now().toUtc();
    final (alice, bob, phone, _, _, _) = await linkedPair(
      aliceVault: vault,
      syncClock: () => now,
    );
    await idleHistory(alice, phone);
    await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
    await alice.flushPendingChanges();
    final image = await vault.load();
    final seed = alice.contactByDeviceId(bob.identity!.deviceId)!;
    final peer = phone.identity!.deviceId;
    await vault.save(image.copyWith(contacts: [
      for (var n = 1; n <= 40; n++)
        ContactRecord.fromJson({
          ...seed.toJson(),
          'deviceId': 'dev-${n.toRadixString(16).padLeft(20, '0')}',
          'accountId': 'history-$n',
        }),
      ...image.contacts,
    ]));
    await alice.initialize();
    alice.forgetHistoryAsksForTesting();
    alice.askHistoryForTesting(peer);
    await alice.flushPendingChanges();
    final state = await vault.load();
    final record = state.historyRecovery.single;
    final names = (record['waiting'] as List).cast<String>();
    final subjects = (record['subjects'] as List).cast<String>();
    expect(record['active'], hasLength(4));
    expect(names, hasLength(38));
    expect(subjects.toSet(), hasLength(names.length));

    for (final mode in ['current', 'legacy', 'malformed', 'new turn']) {
      final journal = Map<String, dynamic>.of(record);
      if (mode == 'legacy') journal.remove('subjects');
      if (mode == 'malformed') journal['subjects'] = subjects.skip(1).toList();
      if (mode == 'new turn') journal['active'] = const [];
      final edited = state.copyWith(
        contacts: [
          for (final contact in state.contacts)
            if (contact.deviceId == names.first || contact.deviceId == names[32])
              contact.copyWith(revivedAt: now)
            else
              contact,
        ],
        historyRecovery: [journal],
        pendingAckDeliveries: const [],
      );
      final disk = _MemoryVaultStore()
        .._snapshot = VaultSnapshot.fromJson(jsonDecode(jsonEncode(edited.toJson())));
      final restored = await _createController(
        relayClient: _FakeRelayClient()..shouldFailStore = (_, _, _, _, _) => true,
        displayName: 'recovered',
        createIdentity: false,
        vaultStore: disk,
        nowProvider: () => now,
        transportRegistryFactory: _InProcessIrohNetwork().registry,
      );
      try {
        final before = restored.ownSyncStatus().historyFor(0);
        expect(before.active, mode == 'new turn' ? 0 : 4, reason: mode);
        final verifiable = mode == 'current' || mode == 'new turn';
        expect(before.waiting, verifiable ? names.length - 2 : 0, reason: mode);
        expect(restored.historyAsksForTesting, 0);
        await restored.setOwnDeviceSyncSpeed(SyncSpeed.steady);
        await restored.flushPendingChanges();
        final updated = (await disk.load()).historyRecovery.single;
        if (mode == 'new turn') {
          expect((updated['active'] as List).map((e) => e['chat']), names.skip(1).take(4));
          expect(restored.historyAsksForTesting, 4);
        } else {
          expect(restored.historyAsksForTesting, 0);
        }
        expect(updated['waiting'], [
          if (verifiable)
            for (final name in names.skip(mode == 'new turn' ? 5 : 1))
              if (name != names[32]) name,
        ], reason: mode);
      } finally {
        restored.dispose();
        await restored.flushPendingChanges();
      }
    }
  });

  for (final (scenario, delay, active, retries) in [
    ('before timeout', MessengerController.historyAskTimeout - const Duration(seconds: 1), 2, 0),
    ('at timeout', MessengerController.historyAskTimeout, 2, 2),
    ('at expiry', day, 0, 0),
  ]) {
    test('M33 client-only history recovery $scenario', () async {
      final vault = _MemoryVaultStore();
      var now = DateTime.now().toUtc();
      final (alice, _, phone, network, relay, _) = await linkedPair(
        aliceVault: vault,
        syncClock: () => now,
      );
      await idleHistory(alice, phone);
      final a = alice.identity!;
      final b = phone.identity!;
      network.blockedPairs.addAll([
        (a.irohEndpointId!, b.irohEndpointId!),
        (b.irohEndpointId!, a.irohEndpointId!),
      ]);
      relay.shouldFailStore = (_, _, _, target, _) => target == b.deviceId;
      alice.askHistoryForTesting(b.deviceId);
      expect(alice.ownSyncStatus().peers.single.asked, 2);
      final sent = alice.historyAsksForTesting;
      await alice.setAppMode(AppMode.matrixOnly);
      now = now.add(delay);
      alice.expireHistoryAsksForTesting(b.deviceId);
      expect(alice.historyAsksForTesting, sent);
      expect(alice.ownSyncStatus().peers.single.asked, 2);
      await alice.flushPendingChanges();
      final record = (await vault.load()).historyRecovery.single;
      expect(record['at'], now.subtract(delay).microsecondsSinceEpoch);
      for (final request in (record['active'] as List).cast<Map>()) {
        expect(request['attempt'], 1);
      }
      await alice.setAppMode(AppMode.conest);
      expect(alice.ownSyncStatus().peers.single.asked, active);
      expect(alice.historyAsksForTesting, sent + retries);
    });
  }

  for (final (scenario, delay, expected, issued) in [
    ('in flight', tick, 2, 0),
    ('before expiry', day - tick, 2, 2),
    ('at expiry', day, 0, 0),
    ('clock rolled back', -tick, 0, 0),
    ('mixed ages', const Duration(hours: 23), 1, 1),
    ('invalid journal', tick, 0, 0),
    ('queue only', day - tick, 1, 1),
    ('queue expired', day, 0, 0),
    ('opt out', const Duration(hours: 1), 0, 0),
    ('cancelled', const Duration(hours: 1), 0, 0),
  ]) {
    test('M33 paused history recovery rechecks $scenario', () async {
      final original = _MemoryVaultStore();
      final start = DateTime.now().toUtc();
      final (alice, _, phone, _, _, _) = await linkedPair(
        aliceVault: original,
        syncClock: () => start,
      );
      await idleHistory(alice, phone);
      final peer = phone.identity!.deviceId;
      await alice.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      alice.askHistoryForTesting(peer);
      await alice.flushPendingChanges();
      final image = await original.load();
      final record = image.historyRecovery.single;
      final active = (record['active'] as List).cast<Map>();
      expect(active, hasLength(2));
      expect(record['at'], start.microsecondsSinceEpoch);
      final queueOnly = scenario.startsWith('queue');
      final checkpoint = {
        ...record,
        if (queueOnly) ...{
          'active': const [],
          'waiting': const ['saved'],
        },
        if (scenario == 'invalid journal') ...{
          'active': [
            for (final slot in active)
              if (slot['chat'] == 'saved')
                {...slot, 'issue': true, 'rid': 'req-${'1' * 20}'}
              else
                {...slot, 'taken': 500},
          ],
          // A malformed writer should not restart a rejected turn via
          // the queue and silently erase its retry and row budgets.
          'waiting': [for (final slot in active) slot['chat']],
        },
        if (scenario == 'mixed ages')
          'active': [
            for (final slot in active)
              if (slot['chat'] == 'saved')
                slot
              else
                {
                  ...slot,
                  'at': start
                      .subtract(const Duration(hours: 1))
                      .microsecondsSinceEpoch,
                },
          ],
      };
      // The transport already accepted these controls. Only the durable
      // request state can cause a retry on the restored controller.
      final copy = image.copyWith(
        historyRecovery: [checkpoint],
        pendingAckDeliveries: const [],
      );
      final vault = _MemoryVaultStore();
      await vault.save(
        VaultSnapshot.fromJson(jsonDecode(jsonEncode(copy.toJson()))),
      );
      var now = start;
      final restored = await _createController(
        relayClient: _FakeRelayClient()
          ..shouldFailStore = (_, _, _, _, _) => true,
        displayName: 'restored',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => now,
        transportRegistryFactory: _InProcessIrohNetwork().registry,
      );
      addTearDown(() async {
        restored.dispose();
        await restored.flushPendingChanges();
      });
      final before = restored.ownSyncStatus();
      expect(before.history.allowed, isFalse);
      expect(
        before.historyFor(0).active,
        queueOnly || scenario == 'invalid journal' ? 0 : 2,
      );
      expect(before.historyFor(0).waiting, queueOnly ? 1 : 0);
      expect(restored.historyAsksForTesting, 0);

      if (scenario == 'cancelled') restored.forgetHistoryAsksForTesting();
      if (scenario == 'opt out') {
        final settings = restored.identity!.connectivity;
        await restored.updateGlobalConnectivity(
          settings.copyWith(
            ownDeviceSync: settings.ownDeviceSync.withCategory(
              SyncCategory.saved,
              SyncAmount.off,
            ),
          ),
        );
      }
      now = start.add(delay);
      await restored.setOwnDeviceSyncSpeed(SyncSpeed.steady);
      await restored.flushPendingChanges();
      final after = restored.ownSyncStatus();
      expect(after.history.allowed, isTrue);
      expect(after.historyFor(0).waiting, 0);
      expect(after.historyFor(0).active, expected);
      expect(restored.historyAsksForTesting, issued);
      final saved = (await vault.load()).historyRecovery;
      if (expected == 0) {
        expect(saved, isEmpty);
      } else {
        final remaining = (saved.single['active'] as List).cast<Map>();
        expect(remaining, hasLength(expected));
        if (expected == 1) expect(remaining.single['chat'], 'saved');
      }
    });
  }
}
