import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/models.dart';
import 'package:conest/src/reachability_tracker.dart';

void main() {
  group('ReachabilityTracker', () {
    late List<ContactReachabilityRecord> records;
    late DateTime now;
    late ReachabilityTracker tracker;

    setUp(() {
      records = <ContactReachabilityRecord>[];
      now = DateTime.utc(2026, 5, 17, 12);
      tracker = ReachabilityTracker(
        recordsProvider: () => records,
        recordsUpdater: (next) => records = List.of(next),
        nowProvider: () => now,
      );
    });

    test('no record returns ContactReachabilityState.unknown', () {
      expect(tracker.stateFor('absent'), ContactReachabilityState.unknown);
    });

    test('noteTwoWaySuccess flips contact to online inside the window', () {
      tracker.noteTwoWaySuccess('dev-bob');
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.online);

      // Just past the online window, still inside seenRecently.
      now = now.add(kOnlineReachabilityWindow + const Duration(seconds: 1));
      expect(
        tracker.stateFor('dev-bob'),
        ContactReachabilityState.seenRecently,
      );

      // Past seenRecently, but lastTwoWaySuccessAt keeps it known.
      now = now.add(kSeenRecentlyReachabilityWindow);
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.known);

      // Past the known window — back to unknown.
      now = now.add(kKnownReachabilityWindow);
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.unknown);
    });

    test('noteAvailablePath alone never lifts a contact above unknown', () {
      tracker.noteAvailablePath('dev-bob');
      // No two-way success and no other signal — diagnostic only.
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.unknown);
    });

    test('remove deletes the record', () {
      tracker.noteTwoWaySuccess('dev-bob');
      tracker.remove('dev-bob');
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.unknown);
      expect(records, isEmpty);
    });

    test('ensure creates an empty record without changing state', () {
      tracker.ensure('dev-bob');
      expect(records, hasLength(1));
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.unknown);
    });

    test('ensure keeps an existing list and its last observation', () {
      tracker.noteTwoWaySuccess('dev-bob');
      final prior = records;
      tracker.ensure('dev-bob');
      expect(records, same(prior));
      expect(tracker.stateFor('dev-bob'), ContactReachabilityState.online);
    });
    test(
      'indexed updates preserve first duplicates, snapshot isolation and restoration',
      () {
        records = List.generate(
          192,
          (i) => ContactReachabilityRecord(deviceId: 'd$i'),
        );
        records.add(const ContactReachabilityRecord(deviceId: 'd0'));
        final external = records;
        final indexed = ReachabilityTracker(
          recordsProvider: () => records,
          recordsUpdater: (next) => records = next,
          nowProvider: () => now,
        );
        indexed.noteProbeReply('d0', heartbeat: true, at: now);
        final saved = records;
        expect(saved.first.lastHeartbeatReplyAt, now);
        expect(saved.first.lastAnySignalAt, now);
        expect(saved.first.lastTwoWaySuccessAt, now);
        expect(saved.last.lastTwoWaySuccessAt, isNull);
        expect(external.first.lastHeartbeatReplyAt, isNull);
        external[75] = const ContactReachabilityRecord(deviceId: 'replacement');
        expect(saved[75].deviceId, 'd75');
        expect(() => saved[75] = external[75], throwsUnsupportedError);
        expect(() => saved.clear(), throwsUnsupportedError);
        for (var i = 1; i < 192; i++) {
          indexed.noteHeartbeatAttempt('d$i');
        }
        indexed.ensure('added');
        indexed.noteFailure('added');
        expect(indexed.recordByDeviceId('added')?.lastFailureAt, now);
        expect(saved[191].lastHeartbeatAttemptAt, isNull);
        final latest = records;
        records = saved;
        expect(indexed.recordByDeviceId('added'), isNull);
        expect(
          indexed.recordByDeviceId('d191')?.lastHeartbeatAttemptAt,
          isNull,
        );
        indexed.ensure('other');
        expect(indexed.recordByDeviceId('other'), isNotNull);
        records = latest;
        expect(indexed.recordByDeviceId('other'), isNull);
        expect(indexed.recordByDeviceId('d191')?.lastHeartbeatAttemptAt, now);
        final decoded = VaultSnapshot.fromJson(
          VaultSnapshot.empty().copyWith(reachabilityRecords: records).toJson(),
        );
        expect(decoded.reachabilityRecords[191].lastHeartbeatAttemptAt, now);
        indexed.remove('d0');
        expect(indexed.recordByDeviceId('d0'), isNull);
        expect(records.length, 192);
        records = external;
        expect(indexed.recordByDeviceId('replacement'), isNotNull);
        expect(indexed.recordByDeviceId('d75'), isNull);
      },
    );
  });
}
