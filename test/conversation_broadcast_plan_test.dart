import 'dart:async';
import 'dart:io';
import 'package:conest/src/conversation_broadcast_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('profile broadcasts select the installed ABI', () {
    final expected = Platform.environment['CONEST_PROFILE_BROADCAST_NATIVE'];
    if (expected != null) {
      expect(nativeProfileBroadcastAvailable, expected == '1');
    }
  });

  test('each audience keeps independent slots and withdrawal obligations', () {
    for (final audience in ProfileAudience.values) {
      final slots = [4, 2, 1][audience.index];
      for (var flags = 0; flags < 8; flags++) {
        for (var active = 0; active <= slots; active++) {
          for (final pending in [0, 1, 2, 5000]) {
            final plan = profileBatch(
              audience,
              pending: pending,
              active: active,
              withdrawing: flags & 1 != 0,
              previous: flags & 2 != 0,
              sharing: flags & 4 != 0,
            );
            expect(plan.starts, pending.clamp(0, slots - active));
            expect(
              plan.withdraw,
              audience == ProfileAudience.contacts &&
                  flags & 3 != 0 &&
                  flags & 4 == 0,
            );
          }
        }
      }
    }
  });

  test(
    'clock rollback expires future attempts and preserves revision bounds',
    () {
      final now = DateTime.utc(2026, 12, 29);
      ProfileWindow? plan(
        List<int> ages, {
        bool current = true,
        bool force = false,
        bool changed = true,
        int revision = maxGroupProfileRevision - 1,
      }) => profileWindow(
        now: now,
        attempts: [
          for (final age in ages) now.subtract(Duration(microseconds: age)),
        ],
        current: current,
        changed: changed,
        force: force,
        revision: revision,
      );
      expect(plan([], current: false), isNull);
      expect(plan([], changed: false), isNull);
      expect(plan([], revision: -1), isNull);
      expect(plan([], revision: maxGroupProfileRevision), isNull);
      expect(
        plan([0, 0, 0], changed: false, force: true)!.wait,
        const Duration(minutes: 1),
      );
      expect(plan([0, 59999999, 10])!.wait, const Duration(microseconds: 1));
      expect(plan([0, -1, 60000000])!.recent, [now]);
      expect(plan([0, -1, 60000000])!.wait, Duration.zero);
    },
  );

  test(
    'an edit supersedes held sends and drains once from the previous cursor',
    () async {
      final held = Completer<void>();
      final queue = ProfileBroadcast<int>(ProfileAudience.contacts);
      final targets = List<int>.generate(100, (i) => i);
      final started = <int>[];
      final delivered = <int>[];
      final changes = <bool>[];
      var active = 0;
      var maximum = 0;
      Future<void> send(int id, bool withdraw, bool Function() current) async {
        started.add(id);
        active++;
        if (active > maximum) maximum = active;
        await held.future;
        active--;
        if (current()) {
          changes.add(withdraw);
          delivered.add(id);
        }
      }

      queue.offer(targets, send, withdrawing: true);
      expect(started, [0, 1, 2, 3]);
      queue.offer(targets, send);
      queue.offer(targets, send);
      expect(started, [0, 1, 2, 3]);
      held.complete();
      await Future<void>.delayed(Duration.zero);
      expect(maximum, 4);
      expect(changes, everyElement(isTrue));
      expect(delivered, [...targets.skip(4), ...targets.take(4)]);
    },
  );

  test(
    'failed handoffs and retired workers cannot leak into a later pass',
    () async {
      final queue = ProfileBroadcast<int>(ProfileAudience.groups);
      final held = Completer<void>();
      final sent = <int>[];
      Future<void> send(int id, bool withdraw, bool Function() current) async {
        if (id == 3) throw StateError('offline');
        await held.future;
        if (current()) sent.add(id);
      }

      queue.offer([1, 2], send);
      queue.retire();
      queue.offer([3, 4, 5], send);
      held.complete();
      await Future<void>.delayed(Duration.zero);
      expect(sent, [4, 5]);
    },
  );
}
