import 'dart:io';

import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/relay_client.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/hybrid_clock.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoRelay extends Fake implements RelayClient {}

final _now = DateTime.utc(2026, 12, 1);
const _reserve = 'storageReserveEnabled';
const _limit = 'irohTransferLimitEnabled';
const _preset = 'autoDownloadPreset';

VaultSnapshot _seed(GlobalConnectivityPreferences prefs) {
  final me = IdentityRecord.fromJson({
    'accountId': 'account',
    'deviceId': 'laptop',
    'displayName': 'Laptop',
    'createdAt': '2026-01-01T12:00:00Z',
    'publicKeyBase64': '',
    'privateKeyBase64': '',
    'safetyNumber': '',
  });
  return VaultSnapshot.empty().copyWith(
    appMode: AppMode.telegramOnly,
    identity: me.copyWith(connectivity: prefs),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  VaultStore open() => VaultStore(
    vaultFileProvider: () async => File('${root.path}/vault'),
    keyProvider: FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
    ),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-settings-clock-');
    addTearDown(() => root.delete(recursive: true));
  });

  Future<MessengerController> restore(
    GlobalConnectivityPreferences prefs, {
    DateTime Function()? clock,
  }) async {
    await open().save(_seed(prefs));
    final vault = open();
    addTearDown(vault.closeGroupHistory);
    final owner = MessengerController(
      vaultStore: vault,
      relayClient: _NoRelay(),
      dataRoot: () async => root,
      enableLongPoll: false,
      enablePairingBeacon: false,
      loadNativeMatrixClient: false,
      tdEngineFactory: () => null,
      signedRelayDefaultsLoader: () async => null,
      nowProvider: clock ?? () => _now,
    );
    addTearDown(() async {
      await owner.flushPendingChanges();
      owner.dispose();
    });
    await owner.initialize(requireUnlock: true);
    expect(owner.conestActive, isFalse);
    return owner;
  }

  // Adapted from the encrypted reload regression in Conest 4c6f1818.
  test(
    'M33 vault reload preserves the final tick of one shared setting',
    () async {
      const limit = 8640000000000000;
      const previous = HybridClock(limit - 1, 'phone');
      expect(previous.canAdvance, isTrue);
      final finalTick = HybridClock.next(
        nowMilliseconds: 5,
        deviceId: 'laptop',
        lastSeen: previous,
      );
      expect(finalTick.milliseconds, limit);
      final stamp = DateTime.fromMillisecondsSinceEpoch(limit, isUtc: true);
      final settings = GlobalConnectivityPreferences(
        shareSettings: true,
        settingsChangedAt: stamp,
        settingsClocks: {
          _reserve: finalTick.encode(),
          _limit: previous.encode(),
        },
      );
      await open().save(_seed(settings));
      final restored = (await open().load()).identity!.connectivity;
      expect(restored.settingsChangedAt, stamp);
      final clocks = restored.settingsClocks;
      final exhausted = HybridClock.parse(clocks[_reserve])!;
      expect(exhausted, finalTick);
      expect(exhausted.canAdvance, isFalse);
      expect(
        () => HybridClock.next(
          nowMilliseconds: 6,
          deviceId: 'other',
          lastSeen: exhausted,
        ),
        throwsStateError,
      );
      final other = HybridClock.parse(clocks[_limit])!;
      expect(other, previous);
      expect(other.canAdvance, isTrue);
      expect(
        HybridClock.next(
          nowMilliseconds: 6,
          deviceId: 'laptop',
          lastSeen: other,
        ),
        finalTick,
      );
    },
  );

  for (final missing in [false, true]) {
    test(
      'M33 restored key orders a local write with bundle missing=$missing',
      () async {
        final winner = _now
            .add(const Duration(seconds: 9))
            .millisecondsSinceEpoch;
        final before = GlobalConnectivityPreferences(
          shareSettings: true,
          settingsChangedAt: missing
              ? null
              : _now.subtract(const Duration(seconds: 1)),
          settingsClocks: {
            _reserve: '$winner|phone',
            _limit: '${winner - 1}|tablet',
            _preset: '0$winner|malformed',
            'suppressReadReceipts': '${winner + 30}|local',
          },
        );
        final owner = await restore(before);
        await owner.updateStorageReserveEnabled(false);
        final active = owner.identity!.connectivity;
        expect(active.settingsChangedAt!.millisecondsSinceEpoch, winner + 1);
        for (final key in [_reserve, _preset, _limit]) {
          expect(active.settingsClocks[key], '${winner + 1}|laptop');
        }
        expect(
          active.settingsClocks['suppressReadReceipts'],
          '${winner + 30}|local',
        );
        await owner.flushPendingChanges();
        final disk = (await open().load()).identity!.connectivity;
        expect(disk.settingsClocks, active.settingsClocks);
        expect(disk.settingsChangedAt, active.settingsChangedAt);
        expect(disk.storageReserveEnabled, isFalse);
      },
    );
  }

  test(
    'M33 an old local form cannot replace newer revision metadata',
    () async {
      const stale = GlobalConnectivityPreferences(shareSettings: true);
      final owner = await restore(stale);
      await owner.updateStorageReserveEnabled(false);
      final before = owner.identity!.connectivity;
      await owner.updateGlobalConnectivity(
        stale.copyWith(
          storageReserveEnabled: false,
          irohCustomRelaysBulkCapable: true,
        ),
      );
      final after = owner.identity!.connectivity;
      expect(after.irohCustomRelaysBulkCapable, isTrue);
      expect(after.settingsChangedAt, before.settingsChangedAt);
      expect(after.settingsClocks, before.settingsClocks);
      expect(
        after.settingsClocks[_reserve],
        '${_now.millisecondsSinceEpoch}|laptop',
      );
    },
  );

  test(
    'M33 an unstamped profile ignores revisions from a local form',
    () async {
      final owner = await restore(const GlobalConnectivityPreferences());
      await owner.updateGlobalConnectivity(
        owner.identity!.connectivity.copyWith(
          settingsChangedAt: _now.add(const Duration(seconds: 45)),
          settingsClocks: const {_reserve: '102|phone'},
          irohCustomRelaysBulkCapable: true,
        ),
      );
      final active = owner.identity!.connectivity;
      expect(active.irohCustomRelaysBulkCapable, isTrue);
      expect(active.settingsClocks, isEmpty);
      expect(active.settingsChangedAt, isNull);
      expect(active.sharesOwnDeviceSettings, isFalse);
      final reloaded = (await open().load()).identity!.connectivity;
      expect(reloaded.settingsClocks, isEmpty);
      expect(reloaded.settingsChangedAt, isNull);
    },
  );

  test(
    'M33 an exhausted local revision leaves the restored values intact',
    () async {
      const last = 8640000000000000;
      final wall = DateTime.fromMillisecondsSinceEpoch(last - 20, isUtc: true);
      final before = GlobalConnectivityPreferences(
        shareSettings: true,
        settingsChangedAt: wall,
        settingsClocks: const {_reserve: '$last|phone', _limit: '7|tablet'},
      );
      var now = _now;
      final owner = await restore(before, clock: () => now);
      now = wall;
      try {
        await expectLater(
          owner.updateStorageReserveEnabled(false),
          throwsStateError,
        );
      } finally {
        now = _now;
      }
      expect(owner.identity!.connectivity.storageReserveEnabled, isTrue);
      final restored = (await open().load()).identity!.connectivity;
      expect(restored.settingsClocks, before.settingsClocks);
      expect(restored.settingsChangedAt, before.settingsChangedAt);
      expect(restored.storageReserveEnabled, isTrue);
    },
  );

  test(
    'M33 a clock callback replacing the profile prevents a stale write',
    () async {
      late MessengerController owner;
      var armed = false;
      Future<void>? changed;
      owner = await restore(
        const GlobalConnectivityPreferences(shareSettings: true),
        clock: () {
          if (armed) {
            armed = false;
            changed = owner.updateStorageReserveEnabled(false);
          }
          return _now;
        },
      );
      armed = true;
      await expectLater(
        owner.updateIrohTransferLimitEnabled(false),
        throwsStateError,
      );
      expect(changed, isNotNull);
      await changed!;
      final restored = (await open().load()).identity!.connectivity;
      expect(restored.storageReserveEnabled, isFalse);
      expect(restored.irohTransferLimitEnabled, isTrue);
      expect(
        restored.settingsClocks,
        owner.identity!.connectivity.settingsClocks,
      );
    },
  );

  test('M33 malformed legacy dates preserve valid per-key clocks', () {
    for (final invalid in [123, false, {}, [], 'x' * 200]) {
      final restored = GlobalConnectivityPreferences.fromJson({
        'settingsChangedAt': invalid,
        'settingsClocks': {_reserve: '102|phone'},
      });
      expect(restored.settingsChangedAt, isNull);
      expect(restored.settingsClocks, {_reserve: '102|phone'});
      expect(restored.sharesOwnDeviceSettings, isFalse);
    }
  });
}
