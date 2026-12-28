import 'dart:io';

import 'package:conest/src/sync/policy_core.dart';
import 'package:conest/src/sync/sync_prefs.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the selected sync planner is actually loaded', () {
    final expected = Platform.environment['CONEST_SYNC_POLICY_NATIVE'];
    if (expected != null) expect(SyncPolicyCore.isNative, expected == '1');
    final pacing = Platform.environment['CONEST_SYNC_PACING_NATIVE'];
    if (pacing != null) expect(SyncPolicyCore.hasNativePacing, pacing == '1');
  });

  test('file and history timing preserve exact integer boundaries', () {
    const exact = (1 << 53) - 1;
    const largest = 0x7fffffffffffffff;
    final step = SyncPolicyCore.pacedMicros;
    expect(step(0, largest, largest, 0), 1000000);
    expect(step(0, largest, 1, 0), isNull);
    expect(step(exact, 1, 4000000, exact), isNull);
    expect(step(exact - 1, 1, 4000000, exact), exact);
    expect(step(0, 1, 1, -1), isNull);
    for (final rate in [1, 117, 256 << 10, 4000000]) {
      for (final bytes in [1, 32, 262143, 4 << 20, 100000000]) {
        final cost = (bytes * 1000000 + rate - 1) ~/ rate;
        expect(step(11, bytes, rate, 10), isNull);
        final next = step(11, bytes, rate, 11);
        expect(next, 11 + cost);
        expect(step(next!, bytes, rate, 11, refund: true), 11);
        expect(step(0, bytes, rate, 0, refund: true), 0);
      }
    }
  });

  test(
    'all 384 resource combinations preserve live, bulk and file decisions',
    () {
      for (final speed in SyncSpeed.values) {
        for (var flags = 0; flags < 128; flags++) {
          final confirmed = flags & 1 != 0;
          final policy = OwnDeviceSyncPolicy(
            speed: speed,
            fastConfirmed: confirmed,
            steadyBytesPerSecond: 173,
            steadyPaths: 3,
            lowBatteryPercent: 33,
          );
          final conditions = SyncConditions(
            cold: flags & 2 != 0,
            foreground: flags & 4 != 0,
            charging: flags & 8 != 0,
            metered: flags & 16 != 0,
            batteryPercent: flags & 32 != 0 ? 32 : 33,
            batterySaver: flags & 64 != 0,
          );
          for (final traffic in SyncTraffic.values) {
            final actual = policy.permitFor(traffic, conditions);
            final live = traffic == SyncTraffic.live;
            final blocked = speed == SyncSpeed.paused
                ? SyncLimit.paused
                : live
                ? null
                : conditions.cold &&
                      !conditions.foreground &&
                      (!conditions.charging || conditions.metered)
                ? SyncLimit.cold
                : !conditions.charging && conditions.batteryPercent! < 33
                ? SyncLimit.lowBattery
                : !conditions.charging && conditions.batterySaver
                ? SyncLimit.batterySaver
                : traffic == SyncTraffic.files && conditions.metered
                ? SyncLimit.filesMetered
                : null;
            final slow = !live && speed == SyncSpeed.fast && blocked == null
                ? (!confirmed
                      ? SyncLimit.fastUnconfirmed
                      : conditions.metered
                      ? SyncLimit.fastMetered
                      : null)
                : null;
            final effective = slow != null || blocked == SyncLimit.filesMetered
                ? SyncSpeed.steady
                : speed;
            final fast = !live && effective == SyncSpeed.fast;
            expect(
              (
                actual.speed,
                actual.allowed,
                actual.hold,
                actual.limit,
                actual.bytesPerSecond,
                actual.maxPaths,
              ),
              (
                effective,
                blocked == null,
                live && blocked == SyncLimit.paused,
                blocked ?? slow,
                !live && !fast && blocked == null ? 173 : null,
                blocked != null
                    ? 2
                    : fast
                    ? 8
                    : 3,
              ),
              reason: '$speed $traffic $flags',
            );
          }
        }
      }
    },
  );

  test('every pair of limits is symmetric, including the high byte', () {
    const choices = [0, 7, 30, 90, 255];
    OwnDeviceSyncPrefs make(int days, SyncCategory category) =>
        OwnDeviceSyncPrefs(
          mode: OwnDeviceSyncMode.custom,
          windowDays: days,
          categories: {
            category: days == 0
                ? SyncAmount.off
                : days == 255
                ? SyncAmount.all
                : SyncAmount.recent,
          },
        );
    for (final category in SyncCategory.values) {
      for (final a in choices) {
        for (final b in choices) {
          final scope = OwnDeviceScope(
            mine: make(a, category),
            theirs: make(b, category),
          );
          final days = a < b ? a : b;
          expect(
            scope.windowFor(category),
            days == 255 ? null : Duration(days: days),
          );
          expect(scope.allows(category), days != 0);
          for (final other in SyncCategory.values.where((c) => c != category)) {
            expect(scope.amount(other), SyncAmount.off);
          }
        }
      }
    }
  });
}
