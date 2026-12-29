import 'dart:io';
import 'package:conest/src/conversation_presence_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('contact presence uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_PRESENCE_NATIVE'];
    if (expected != null) expect(nativePresenceAvailable, expected == '1');
  });
  final now = DateTime.utc(2026, 1, 1);
  test(
    'three live samples expire without further traffic or after a profile switch',
    () {
      final presence = PeerAvailability();
      const skew = Duration(hours: 2);
      void sample(Duration gap) =>
          presence.observeClock('id', now, now.subtract(gap));
      sample(skew);
      sample(skew);
      expect(presence.offset('id', now), isNull);
      sample(skew + const Duration(seconds: 30));
      expect(presence.offset('id', now), skew);
      expect(presence.offset('id', now.add(const Duration(days: 1))), skew);
      expect(
        presence.offset(
          'id',
          now.add(const Duration(days: 1, microseconds: 1)),
        ),
        isNull,
      );
      expect(
        presence.offset('id', now.subtract(const Duration(microseconds: 1))),
        isNull,
      );
      sample(skew + const Duration(seconds: 31));
      expect(presence.offset('id', now), isNull);
      sample(-skew);
      sample(-skew);
      sample(-skew);
      expect(presence.offset('id', now), -skew);
      presence.clear();
      expect(presence.offset('id', now), isNull);
    },
  );
  test(
    'ordered cold notices limit wake names and never extend an existing pause',
    () {
      final presence = PeerAvailability();
      final later = now.add(const Duration(minutes: 10));
      presence.observeCold(
        'id',
        15,
        ['lan', 'x' * 25, for (var i = 0; i < 20; i++) 'name$i'],
        now,
        now,
      );
      expect(presence.cold('id', now), isTrue);
      expect(presence.awakeNames('id'), hasLength(15));
      expect(presence.awakeNames('id'), contains('lan'));
      presence.asleep('id', now);
      expect(presence.skipDirect('id', later), isTrue);
      presence.asleep('id', later);
      expect(
        presence.skipDirect('id', now.add(const Duration(minutes: 15))),
        isFalse,
      );
      presence.observeCold('id', null, null, later, later);
      presence.observeCold('id', 30, null, now, later);
      expect(presence.cold('id', later), isFalse);
      presence.observeCold('id', 0, null, later, later);
      presence.asleep('id', later);
      expect(
        presence.skipDirect('id', later.add(const Duration(hours: 1))),
        isFalse,
      );
      expect(presence.cold('id', later.add(const Duration(days: 2))), isTrue);
      expect(
        presence.cold(
          'id',
          later.add(const Duration(days: 2, microseconds: 1)),
        ),
        isFalse,
      );
      presence.observeCold('id', 1, null, later, later);
      presence.retire('id');
      expect(presence.cold('id', later), isFalse);
    },
  );
  test('a recent failure supersedes only an older round trip', () {
    const boundary = Duration.microsecondsPerMinute * 30;
    for (final success in [null, 0, 1, boundary]) {
      for (final signal in [null, 0, 1, boundary]) {
        for (final failure in [null, 0, 1, boundary]) {
          final failed =
              failure != null &&
              failure < boundary &&
              (success == null || failure < success);
          final expected = switch ((failed, success, signal)) {
            (false, final int age, _) when age < boundary =>
              LinkObservation.twoWay,
            (_, _, final int age) when age < boundary =>
              LinkObservation.inboundOnly,
            (true, _, _) => LinkObservation.failing,
            _ => LinkObservation.unknown,
          };
          expect(
            observedLink(success: success, signal: signal, failure: failure),
            expected,
          );
        }
      }
    }
  });
  test(
    'a bounded peer table retires related direct pauses with each eviction',
    () {
      final presence = PeerAvailability();
      for (var i = 0; i < 513; i++) {
        presence.observeCold('id$i', 45, null, now, now);
        presence.asleep('id$i', now);
      }
      expect(presence.cold('id0', now), isFalse);
      presence.observeCold('id0', 45, null, now, now);
      expect(presence.skipDirect('id0', now), isFalse);
      expect(presence.skipDirect('id512', now), isTrue);
    },
  );
}
