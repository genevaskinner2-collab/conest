import 'dart:io';
import 'dart:math';

import 'package:conest/src/notification_rules.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'notifications respect sender visibility even when mentions are enabled',
    () {
      NotificationContent content(
        int preview, {
        bool muted = false,
        bool focused = false,
        bool mention = true,
      }) => notificationContent(
        enabled: true,
        muted: muted,
        focused: focused,
        group: true,
        mentionsOnly: true,
        mentioned: mention,
        preview: preview,
      );
      expect(content(0), NotificationContent.full);
      expect(content(1), NotificationContent.sender);
      expect(content(2), NotificationContent.generic);
      expect(content(3), NotificationContent.skip);
      expect(content(0, muted: true), NotificationContent.skip);
      expect(content(0, focused: true), NotificationContent.skip);
      expect(content(0, mention: false), NotificationContent.skip);
      const sunday = QuietHours(enabled: true, days: {7});
      expect(sunday.quietAt(DateTime.utc(2026, 10, 26, 6, 59)), isTrue);
      expect(sunday.quietAt(DateTime.utc(2026, 10, 26, 7)), isFalse);
    },
  );

  test('five visible inbound lines retain timeline order across batches', () {
    final random = Random(783);
    final rows = List.generate(1300, (i) => i)..shuffle(random);
    final result = notificationTail<int>(
      rows,
      (i) =>
          (created: -i, lamport: i, outbound: i % 7 == 1, visible: i % 5 != 2),
    );
    final expected = Platform.environment['CONEST_NOTIFICATION_NATIVE'];
    if (expected != null) expect(result != null, expected == '1');
    if (result == null) return;
    final visible = rows.where((i) => i % 7 != 1 && i % 5 != 2).toList()
      ..sort();
    expect(result.through, 0);
    expect(result.rows, visible.sublist(visible.length - 5));
    expect(
      notificationTail([
        1,
        1,
      ], (i) => (created: i, lamport: null, outbound: false, visible: true)),
      isNull,
    );
    expect(
      notificationTail(
        [1, 2],
        (i) => (
          created: i,
          lamport: i == 1 ? 1 : null,
          outbound: false,
          visible: true,
        ),
      ),
      isNull,
    );
  });

  test('quiet hours across midnight count from the day they start', () {
    // Weeknights only: Monday (1) to Friday (5), 22:00 to 07:00.
    const quiet = QuietHours(enabled: true, days: {1, 2, 3, 4, 5});
    final monday = DateTime(2026, 10, 26); // a Monday
    expect(quiet.quietAt(monday.add(const Duration(hours: 23))), isTrue);
    expect(quiet.quietAt(monday.add(const Duration(hours: 21))), isFalse);
    // Tuesday 06:00 is Monday night's.
    expect(quiet.quietAt(DateTime(2026, 10, 27, 6)), isTrue);
    expect(quiet.quietAt(DateTime(2026, 10, 27, 7)), isFalse);
    // Saturday 23:00 is not a weeknight; Saturday 06:00 is Friday night's.
    expect(quiet.quietAt(DateTime(2026, 10, 31, 23)), isFalse);
    expect(quiet.quietAt(DateTime(2026, 10, 31, 6)), isTrue);
    expect(quiet.quietAt(DateTime(2026, 11, 1, 6)), isFalse);
    // A daytime window, and off.
    final day = quiet.copyWith(startMinute: 9 * 60, endMinute: 17 * 60);
    expect(day.quietAt(DateTime(2026, 10, 26, 12)), isTrue);
    expect(day.quietAt(DateTime(2026, 10, 26, 18)), isFalse);
    expect(
      quiet.copyWith(enabled: false).quietAt(DateTime(2026, 10, 26, 23)),
      isFalse,
    );
  });

  test('quiet hours round-trip and refuse nonsense', () {
    final quiet = const QuietHours().copyWith(
      enabled: true,
      startMinute: 60,
      endMinute: 120,
      days: {6, 7},
      callsRing: false,
    );
    final again = QuietHours.fromJson(quiet.toJson());
    expect(again.enabled, isTrue);
    expect(again.startMinute, 60);
    expect(again.endMinute, 120);
    expect(again.days, {6, 7});
    expect(again.callsRing, isFalse);
    final wild = QuietHours.fromJson({
      'enabled': true,
      'startMinute': 99999,
      'days': [0, 3, 9],
    });
    expect(wild.startMinute, 22 * 60);
    expect(wild.days, {3});
    expect(QuietHours.fromJson('x').enabled, isFalse);
  });

  test('a mention is @ and the name, or a reply to you', () {
    bool m(String body, {bool reply = false, String name = 'Alice'}) =>
        mentionsMe(body: body, myName: name, replyToMe: reply);
    expect(m('hi @Alice'), isTrue);
    expect(m('@alice, look'), isTrue);
    expect(m('@Alicea is someone else'), isFalse);
    expect(m('Alice without the at'), isFalse);
    expect(m('nothing', reply: true), isTrue);
    expect(m('@Анна привет', name: 'Анна'), isTrue);
    expect(m('@Аннабель', name: 'Анна'), isFalse);
    expect(m('@Mary Jane here', name: 'Mary Jane'), isTrue);
    expect(m('@ ', name: ' '), isFalse);
  });
}
