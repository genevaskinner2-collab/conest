import 'dart:io';
import 'package:conest/src/conversation_contact_settings_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('routing edits use the installed ABI when available', () {
    final expected = Platform.environment['CONEST_CONTACT_SETTINGS_NATIVE'];
    if (expected != null) {
      expect(nativeContactSettingsAvailable, expected == '1');
    }
  });
  test('carrier and refusal choices are independent of holder withdrawal', () {
    for (var flags = 0; flags < 64; flags++) {
      bool has(int bit) => flags & bit == bit;
      for (final after in [0, 1, 1 << 30]) {
        final edit = RoutingChange.decide(
          current: has(1),
          sendable: has(2),
          global: has(4),
          carried: has(8),
          carry: has(16),
          refusals: has(32),
          before: 0,
          after: after,
        );
        expect(edit.apply, has(1));
        expect(edit.withdraw, has(1) && !has(16));
        expect(edit.advertise, has(7) && (has(8) != has(16) || after != 0));
        expect(edit.announceRefusals, has(35));
      }
    }
  });
  test(
    'future refusal times clamp without rolling back newer observations',
    () {
      final now = DateTime.utc(2026, 1, 1);
      final later = now.add(const Duration(hours: 12));
      final limit = now.add(const Duration(minutes: 5));
      DateTime? take(DateTime sent, DateTime? prior, {bool current = true}) =>
          refusalTime(current: current, sent: sent, previous: prior, now: now);
      expect(take(later, null), limit);
      expect(take(later, limit), isNull);
      expect(
        take(later, limit.subtract(const Duration(microseconds: 1))),
        limit,
      );
      expect(take(now, null, current: false), isNull);
      expect(take(now, now), isNull);
      expect(take(now, limit), isNull);
      expect(take(now.toLocal(), null), now);
    },
  );
}
