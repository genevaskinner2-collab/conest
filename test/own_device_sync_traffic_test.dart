import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const steady = OwnDeviceSyncPolicy(steadyBytesPerSecond: 512, steadyPaths: 1);
  const fast = OwnDeviceSyncPolicy(speed: SyncSpeed.fast, fastConfirmed: true);
  const normal = SyncConditions();
  const metered = SyncConditions(metered: true);
  const background = SyncConditions(cold: true, foreground: false);
  const heavy = [SyncTraffic.bulk, SyncTraffic.files];

  test('pause holds only live updates until sync resumes', () {
    final paused = steady.copyWith(speed: SyncSpeed.paused);
    for (final traffic in SyncTraffic.values) {
      final result = paused.permitFor(traffic, background);
      expect(result.allowed, isFalse);
      expect(result.hold, traffic == SyncTraffic.live);
      expect(result.speed, SyncSpeed.paused);
    }
    final resumed = paused.copyWith(speed: SyncSpeed.steady);
    expect(resumed.permitFor(SyncTraffic.live, background).hold, isFalse);
    expect(resumed.permitFor(SyncTraffic.live, background).allowed, isTrue);
  });

  test('single live updates stay unpaced under resource limits', () {
    for (final now in const [
      SyncConditions(batteryPercent: 5),
      SyncConditions(batterySaver: true),
      background,
      metered,
    ]) {
      final live = steady.permitFor(SyncTraffic.live, now);
      expect(live.allowed, isTrue);
      expect(live.bytesPerSecond, isNull);
      expect(live.maxPaths, 1);
    }
  });

  test('fast mode still respects low battery and battery saver', () {
    for (final traffic in heavy) {
      for (final now in const [
        SyncConditions(batteryPercent: 19),
        SyncConditions(batterySaver: true),
      ]) {
        expect(fast.permitFor(traffic, now).allowed, isFalse);
      }
      const charging = SyncConditions(batteryPercent: 5, charging: true);
      expect(fast.permitFor(traffic, charging).allowed, isTrue);
    }
  });

  test('cold background sync requires unmetered charging', () {
    for (final traffic in heavy) {
      for (final charging in [true, false]) {
        for (final isMetered in [true, false]) {
          final now = SyncConditions(
            cold: true,
            foreground: false,
            charging: charging,
            metered: isMetered,
          );
          final result = steady.permitFor(traffic, now);
          expect(result.allowed, charging && !isMetered);
        }
      }
      const open = SyncConditions(cold: true);
      const warm = SyncConditions(foreground: false);
      expect(steady.permitFor(traffic, open).allowed, isTrue);
      expect(steady.permitFor(traffic, warm).allowed, isTrue);
    }
  });

  test('metered links allow capped history but never file bytes', () {
    for (final policy in [steady, fast]) {
      final bulk = policy.permitFor(SyncTraffic.bulk, metered);
      expect(bulk.allowed, isTrue);
      expect(bulk.speed, SyncSpeed.steady);
      expect(bulk.bytesPerSecond, policy.steadyBytesPerSecond);
      final files = policy.permitFor(SyncTraffic.files, metered);
      expect(files.allowed, isFalse);
      expect(files.hold, isFalse);
      expect(policy.permitFor(SyncTraffic.files, normal).allowed, isTrue);
    }
  });

  test('file pacing respects custom caps until fast sync is confirmed', () {
    final requested = steady.copyWith(speed: SyncSpeed.fast);
    final limited = requested.permitFor(SyncTraffic.files, normal);
    expect(limited.bytesPerSecond, steady.steadyBytesPerSecond);
    expect(limited.maxPaths, steady.steadyPaths);
    final confirmed = requested.copyWith(fastConfirmed: true);
    final files = confirmed.permitFor(SyncTraffic.files, normal);
    expect(files.speed, SyncSpeed.fast);
    expect(files.bytesPerSecond, isNull);
    expect(files.maxPaths, 8);
  });

  test('legacy permit keeps all bulk decisions and reasons', () {
    for (final now in const [
      normal,
      metered,
      background,
      SyncConditions(batterySaver: true),
    ]) {
      final prior = fast.permit(now);
      final bulk = fast.permitFor(SyncTraffic.bulk, now);
      expect(prior.allowed, bulk.allowed);
      expect(prior.speed, bulk.speed);
      expect(prior.bytesPerSecond, bulk.bytesPerSecond);
      expect(prior.maxPaths, bulk.maxPaths);
      expect(prior.reason, bulk.reason);
      expect(prior.hold, isFalse);
    }
  });
}
