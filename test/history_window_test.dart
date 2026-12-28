import 'dart:io';

import 'package:conest/src/sync/history_window.dart';
import 'package:flutter_test/flutter_test.dart';

HistorySlot slot(
  int age, {
  int attempt = 1,
  bool allow = true,
  bool issue = false,
}) => (
  age: Duration(microseconds: age),
  attempt: attempt,
  eligible: allow,
  issue: issue,
);

void main() {
  const timeout = Duration(microseconds: 10);

  test(
    'M33 pull window uses the selected backend and earliest remaining deadline',
    () {
      final expected = Platform.environment['CONEST_HISTORY_WINDOW_NATIVE'];
      if (expected != null) expect(HistoryWindow.isNative, expected == '1');
      final plan = HistoryWindow.plan(timeout, [
        slot(9, attempt: 3),
        slot(10, attempt: 2),
        slot(10, attempt: 3),
        slot(50, issue: true),
      ]);
      expect(plan.length, 4);
      expect(plan.wakeAfter, const Duration(microseconds: 1));
      expect(List.generate(4, (i) => plan[i]), HistoryTurn.values);
      expect(() => plan[4], throwsRangeError);
    },
  );

  test('M33 digest rotation preserves Saved and skips a stale offset', () {
    final expected = Platform.environment['CONEST_HISTORY_DIGEST_NATIVE'];
    if (expected != null) expect(HistoryDigestWindow.isNative, expected == '1');
    HistoryDigestWindow plan(int rows, int? ms, bool messages, bool saved) =>
        HistoryDigestWindow.plan(
          rows: rows,
          current: 200,
          resume: 500,
          age: ms == null ? null : Duration(milliseconds: ms),
          messages: messages,
          saved: saved,
        );
    for (final rows in [0, 200, 201, 500, 501, 4096]) {
      for (final ms in [null, -19999, 0, 19999, 20000]) {
        for (final messages in [false, true]) {
          for (final saved in [false, true]) {
            final window = plan(rows, ms, messages, saved);
            final chosen = ms != null && ms.abs() < 20000 ? 200 : 500;
            expect(window.start, messages && chosen < rows ? chosen : 0);
            expect(window.slots, messages ? (saved ? 255 : 256) : 0);
            expect(window.saved, saved);
          }
        }
      }
    }
    expect(() => plan(-1, null, true, true), throwsRangeError);
    expect(() => plan(1 << 32, null, true, true), throwsRangeError);
  });

  test('M33 mixed slots retain independent ages and authority', () {
    for (final age in [-10, 0, 1, 9, 10, 11, 86400000000]) {
      for (var attempt = 1; attempt <= 3; attempt++) {
        for (final eligible in [false, true]) {
          final plan = HistoryWindow.plan(timeout, [
            slot(age, attempt: attempt, allow: eligible),
            slot(0, issue: true, allow: false),
          ]);
          final due = age >= 10;
          final expected = !eligible || (due && attempt == 3)
              ? HistoryTurn.cancel
              : due
              ? HistoryTurn.retry
              : HistoryTurn.wait;
          expect(plan[0], expected);
          expect(plan[1], HistoryTurn.cancel);
          expect(
            plan.wakeAfter,
            expected == HistoryTurn.wait
                ? Duration(microseconds: 10 - age.clamp(0, 10))
                : null,
          );
        }
      }
    }
  });

  test('M33 malformed windows cannot dispatch a partial batch', () {
    expect(HistoryWindow.plan(timeout, []).wakeAfter, isNull);
    expect(() => HistoryWindow.plan(Duration.zero, []), throwsRangeError);
    expect(
      () => HistoryWindow.plan(timeout, List.filled(5, slot(1))),
      throwsRangeError,
    );
    for (final malformed in [
      slot(0, attempt: 0),
      slot(0, attempt: 4),
      slot(0, attempt: 2, issue: true),
    ]) {
      expect(
        () => HistoryWindow.plan(timeout, [slot(10), malformed]),
        throwsRangeError,
      );
    }
  });
}
