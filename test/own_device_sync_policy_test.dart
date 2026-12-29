import 'package:conest/src/models.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const policy = OwnDeviceSyncPolicy();

  test('effective sync limits retain their specific reason', () {
    for (final (conditions, limit) in [
      (const SyncConditions(cold: true, foreground: false), SyncLimit.cold),
      (const SyncConditions(batteryPercent: 19), SyncLimit.lowBattery),
      (const SyncConditions(batterySaver: true), SyncLimit.batterySaver),
    ]) {
      expect(policy.permit(conditions).limit, limit);
      expect(policy.permit(conditions).reason, limit.description);
      expect(policy.permitFor(SyncTraffic.live, conditions).allowed, isTrue);
    }
    const fast = OwnDeviceSyncPolicy(speed: SyncSpeed.fast, fastConfirmed: true);
    const metered = SyncConditions(metered: true);
    expect(fast.permit(metered).limit, SyncLimit.fastMetered);
    expect(fast.permitFor(SyncTraffic.files, metered).limit, SyncLimit.filesMetered);
  });

  test('steady is capped and limited to two paths', () {
    final p = policy.permit(const SyncConditions(batteryPercent: 80));
    expect(p.allowed, isTrue);
    expect(p.bytesPerSecond, 256 * 1024);
    expect(p.maxPaths, 2);
  });

  test('steady stops on a low battery or in battery saver until charging', () {
    expect(
      policy.permit(const SyncConditions(batteryPercent: 19)).allowed,
      isFalse,
    );
    expect(
      policy.permit(const SyncConditions(batterySaver: true)).allowed,
      isFalse,
    );
    expect(
      policy
          .permit(const SyncConditions(batteryPercent: 5, charging: true))
          .allowed,
      isTrue,
    );
    // No battery (a desktop): never held up by it.
    expect(policy.permit(const SyncConditions()).allowed, isTrue);
  });

  test('fast needs a confirmation and gives way on a metered network', () {
    final asked = policy.copyWith(speed: SyncSpeed.fast);
    final unconfirmed = asked.permit(const SyncConditions());
    expect(unconfirmed.speed, SyncSpeed.steady);
    expect(unconfirmed.bytesPerSecond, isNotNull);
    final confirmed = asked.copyWith(fastConfirmed: true);
    final fast = confirmed.permit(const SyncConditions());
    expect(fast.speed, SyncSpeed.fast);
    expect(fast.bytesPerSecond, isNull);
    expect(fast.maxPaths, greaterThan(2));
    final metered = confirmed.permit(const SyncConditions(metered: true));
    expect(metered.speed, SyncSpeed.steady);
    expect(metered.bytesPerSecond, 256 * 1024);
  });

  test('paused syncs nothing', () {
    expect(
      policy
          .copyWith(speed: SyncSpeed.paused)
          .permit(const SyncConditions())
          .allowed,
      isFalse,
    );
  });

  test('fast is offered for a big backlog on a free network only', () {
    const free = SyncConditions();
    const metered = SyncConditions(metered: true);
    expect(
      policy.shouldOfferFast(
        backlogBytes: 300 * 1024 * 1024,
        backlogMessages: 0,
        now: free,
      ),
      isTrue,
    );
    expect(
      policy.shouldOfferFast(backlogBytes: 0, backlogMessages: 6000, now: free),
      isTrue,
    );
    expect(
      policy.shouldOfferFast(
        backlogBytes: 1024,
        backlogMessages: 10,
        now: free,
      ),
      isFalse,
    );
    expect(
      policy.shouldOfferFast(
        backlogBytes: 300 * 1024 * 1024,
        backlogMessages: 0,
        now: metered,
      ),
      isFalse,
    );
    expect(
      policy.shouldOfferFast(
        backlogBytes: 300 * 1024 * 1024,
        backlogMessages: 0,
        now: metered,
        onMains: true,
      ),
      isTrue,
    );
  });

  test('the pacer spaces sends to the cap and not at all without one', () {
    var now = DateTime.utc(2026);
    final pacer = SyncPacer(now: () => now);
    expect(pacer.reserve(256 * 1024, 256 * 1024), Duration.zero);
    expect(pacer.reserve(256 * 1024, 256 * 1024), const Duration(seconds: 1));
    expect(pacer.reserve(256 * 1024, 256 * 1024), const Duration(seconds: 2));
    now = now.add(const Duration(seconds: 10));
    expect(pacer.reserve(256 * 1024, 256 * 1024), Duration.zero);
    expect(pacer.reserve(1 << 30, null), Duration.zero);
  });

  test('busy retries leave the fresh page and each other uncharged', () {
    var now = DateTime.utc(2026);
    final pacer = SyncPacer(now: () => now);
    const rate = 256 << 10;
    expect(pacer.reserve(rate, rate), Duration.zero);
    for (var i = 0; i < 32; i++) {
      expect(pacer.tryNow(rate, rate), const Duration(seconds: 1));
    }
    now = now.add(const Duration(milliseconds: 750));
    expect(pacer.tryNow(rate, rate), const Duration(milliseconds: 250));
    expect(pacer.tryNow(rate, null), Duration.zero);
    expect(pacer.tryNow(rate, 0), isNull);
    now = now.add(const Duration(milliseconds: 250));
    expect(pacer.tryNow(rate ~/ 2, rate), Duration.zero);
    expect(pacer.reserve(rate, rate), const Duration(milliseconds: 500));
    pacer.clear();
    expect(pacer.tryNow(rate, rate), Duration.zero);
  });

  test('clock correction leaves only unpaid time and a new profile starts idle', () {
    var now = DateTime.utc(2026, 9, 20, 15);
    final pacer = SyncPacer(now: () => now);
    const rate = 256 << 10;
    expect(pacer.reserve(rate, rate), Duration.zero);
    now = now.subtract(const Duration(hours: 8));
    expect(pacer.reserve(rate, rate), const Duration(seconds: 1));
    expect(pacer.reserve(100, null), Duration.zero);
    now = now.add(const Duration(milliseconds: 1500));
    expect(pacer.reserve(1, rate), const Duration(milliseconds: 500));
    pacer.clear();
    expect(pacer.reserve(1, rate), Duration.zero);
  });

  test('an overfull or invalid request cannot consume the next turn', () {
    var now = DateTime.utc(2026);
    final pacer = SyncPacer(
      now: () => now,
      maxWait: const Duration(microseconds: 1),
    );
    const rate = 4000000;
    expect(pacer.reserve(1, rate), Duration.zero);
    expect(pacer.reserve(0, rate), isNull);
    expect(pacer.reserve(1, 0), isNull);
    expect(pacer.reserve(-1, null), isNull);
    expect(pacer.reserve(1, rate), const Duration(microseconds: 1));
    now = now.subtract(const Duration(hours: 1));
    expect(pacer.reserve(1, rate), isNull);
    now = now.add(const Duration(microseconds: 1));
    expect(pacer.reserve(1, rate), const Duration(microseconds: 1));
  });

  test('digests agree on the same ids in any order, and differ otherwise', () {
    final a = ChatDigest.of(['m1', 'm2', 'm3']);
    expect(ChatDigest.of(['m3', 'm1', 'm2', 'm1']), a);
    expect(ChatDigest.of(['m1', 'm2']), isNot(a));
    expect(ChatDigest.of(['m1', 'm2', 'm4']), isNot(a));
    expect(ChatDigest.fromJson(a.toJson()), a);
    expect(ChatDigest.fromJson([1]), isNull);
    expect(ChatDigest.fromJson([-1, 'a' * 16]), isNull);
    expect(ChatDigest.fromJson([1, 'short']), isNull);
  });

  test('only chats the other holds differently are asked for', () {
    final same = ChatDigest.of(['a']);
    final mine = {
      'x': same,
      'y': ChatDigest.of(['b']),
      'z': same,
    };
    final theirs = {
      'x': same,
      'y': ChatDigest.of(['b', 'c']),
      'w': ChatDigest.of(['q']),
      'empty': ChatDigest.of([]),
    };
    expect(chatsToAsk(mine, theirs), ['y', 'w']);
  });

  test('the chosen speed is kept, and older vaults read as steady', () {
    const prefs = GlobalConnectivityPreferences(syncSpeed: SyncSpeed.paused);
    expect(
      GlobalConnectivityPreferences.fromJson(prefs.toJson()).syncSpeed,
      SyncSpeed.paused,
    );
    expect(
      GlobalConnectivityPreferences.fromJson(
        const GlobalConnectivityPreferences().toJson()..remove('syncSpeed'),
      ).syncSpeed,
      SyncSpeed.steady,
    );
    expect(
      const GlobalConnectivityPreferences().toJson().containsKey('syncSpeed'),
      isFalse,
    );
  });
}
