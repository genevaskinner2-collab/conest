import 'dart:io';

import 'package:conest/src/history_core.dart';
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
  test('waiting history admits valid names in FIFO order within the remaining slots', () {
    final expected = Platform.environment['CONEST_HISTORY_BACKLOG_NATIVE'];
    if (expected != null) expect(HistoryBacklog.isNative, expected == '1');
    int select(HistoryOrigin origin, {int active = 4, int waiting = 250}) =>
        HistoryBacklog.select(
          active: active,
          waiting: waiting,
          eligible: 0x80000007,
          occupied: 2,
          matching: 0x80000006,
          saved: 1,
          origin: origin,
        );
    expect(select(HistoryOrigin.catalog), 5);
    expect(select(HistoryOrigin.checkpoint), 0x80000004);
    expect(select(HistoryOrigin.legacy), 1);
    expect(select(HistoryOrigin.checkpoint, waiting: 251), 4);
    expect(select(HistoryOrigin.catalog, waiting: 252), 0);
    expect(select(HistoryOrigin.catalog, active: 5), 0);
    expect(select(HistoryOrigin.catalog, waiting: 253), 0);
  });

  test('negotiated history accepts a full singleton and bounds the frame', () {
    final expected = Platform.environment['CONEST_HISTORY_INBOUND_NATIVE'];
    if (expected != null) expect(HistoryInbound.isNative, expected == '1');
    bool admits(List rows, {Object? more = false, bool? cursor}) =>
        HistoryInbound.admits(rows, limit: 50, more: more, cursor: cursor);
    final full = 'Я' * HistoryPageBudget.maxCharacters;
    expect(admits([full]), isTrue);
    expect(admits([full, 'x']), isFalse);
    expect(admits(List.filled(50, 'x')), isTrue);
    expect(admits(List.filled(51, 'x')), isFalse);
    expect(admits(['a', null]), isFalse);
    expect(admits(['a', '']), isFalse);
    expect(admits([], more: true, cursor: true), isTrue);
    expect(admits([], more: true), isFalse);
    expect(admits([], more: null), isFalse);
    expect(admits([], cursor: false), isFalse);
  });

  test('empty history continuation consumes a bounded unit even across restart', () {
    final expected = Platform.environment['CONEST_HISTORY_PROGRESS_NATIVE'];
    if (expected != null) expect(HistoryInbound.nativeProgress, expected == '1');
    for (final (saved, cap) in [(true, 5000), (false, 500)]) {
      int cost(int taken, int rows, bool advances) =>
          HistoryInbound.progress(taken, rows, saved: saved, advances: advances);
      expect(cost(42, 0, false), 42);
      expect(cost(42, 50, true), 92);
      expect(cost(cap - 1, 0, true), cap);
      expect(cost(cap - 10, 50, true), cap);
      expect(cost(1 << 62, 1 << 62, true), cap);
      expect(cost(-1, 1, true), cap);
    }
  });

  test('only authorized summaries can be reissued on a mixed retry', () {
    final expected = Platform.environment['CONEST_HISTORY_METADATA_NATIVE'];
    if (expected != null) expect(HistoryMetadata.isNative, expected == '1');
    HistoryMetadata plan(int chats, int eligible, {bool digest = true}) =>
        HistoryMetadata.plan(
          chats: chats,
          saved: 1,
          eligible: eligible,
          messages: true,
          notes: false,
          digest: digest,
        );
    final some = plan(2, 1);
    expect(some.complete, isFalse);
    expect(some.project, isTrue);
    expect(some.messages, isTrue);
    expect(some.saved, isFalse);
    expect(plan(2, 0).messages, isFalse);
    expect(plan(2, 2, digest: false).project, isFalse);
    expect(plan(2, 3).project, isFalse);
    expect(plan(256, 1).project, isFalse);
  });

  test('outbound history tracks escaped bytes separately from text', () {
    final expected = Platform.environment['CONEST_HISTORY_ROW_NATIVE'];
    if (expected != null) expect(HistoryPageBudget.isNative, expected == '1');
    const cap = HistoryPageBudget.maxCharacters;
    final initial = HistoryPageBudget();
    expect(
      initial.consider(characters: cap + 1, quotedBytes: 0),
      HistoryRowAction.skip,
    );
    expect(
      initial.consider(characters: 3, quotedBytes: 8),
      HistoryRowAction.include,
    );
    expect(
      initial.consider(characters: cap - 2, quotedBytes: 0),
      HistoryRowAction.stop,
    );
    expect(initial.payloadBytes, 8);
    expect(initial.remainingCharacters, cap - 3);
    expect(
      initial.consider(characters: cap - 3, quotedBytes: 60000),
      HistoryRowAction.include,
    );
    expect(initial.payloadBytes, 60009);
    expect(initial.remainingCharacters, 0);
  });

  test('a delayed cursor cannot consume new bytes or skip a grown row', () {
    const big = HistoryPageBudget.maxCharacters + 1;
    final retry = HistoryPageBudget(reservedBytes: 120);
    HistoryRowAction add(
      int chars,
      int quoted,
      int header, {
      bool skipped = false,
    }) => retry.consider(
      characters: chars,
      quotedBytes: quoted,
      headerBytes: header,
      previouslySkipped: skipped,
    );
    expect(add(big, 0, 100), HistoryRowAction.stop);
    expect(add(big, 0, 100, skipped: true), HistoryRowAction.skip);
    expect(add(5, 10, 100), HistoryRowAction.include);
    expect(add(big, 0, 111, skipped: true), HistoryRowAction.stop);
    expect(add(5, 9, 101), HistoryRowAction.stop);
    expect(add(5, 10, 100), HistoryRowAction.stop);
    expect(add(5, 9, 100, skipped: true), HistoryRowAction.include);
    expect(retry.payloadBytes, 20);
  });

  test(
    'journal refuses unsent ids and invalid budgets before adopting a generation',
    () {
      final expected = Platform.environment['CONEST_HISTORY_RESTORE_NATIVE'];
      if (expected != null) expect(HistoryCore.restoreNative, expected == '1');
      final core = HistoryCore();
      HistoryAction restore({
        bool issue = false,
        bool tagged = false,
        bool cursor = true,
        int stamp = 10,
        int taken = 10,
        int attempt = 1,
        bool allow = true,
      }) => core.restore(
        generation: 19,
        attempt: attempt,
        taken: taken,
        sentUs: stamp,
        checkpointUs: 10,
        nowUs: 11,
        saved: false,
        issue: issue,
        cursor: cursor,
        tagged: tagged,
        current: true,
        negotiated: true,
        allowed: allow,
      );
      expect(restore(issue: true, tagged: true), HistoryAction.cancel);
      expect(restore(issue: true, cursor: false), HistoryAction.cancel);
      expect(restore(issue: true, attempt: 2), HistoryAction.cancel);
      expect(restore(stamp: 11), HistoryAction.cancel);
      expect(restore(taken: 500), HistoryAction.cancel);
      expect(core.generation, 0);
      expect(restore(issue: true, allow: false), HistoryAction.ignore);
      expect(core.generation, 19);
      expect(restore(tagged: true), HistoryAction.retry);
      expect(core.nextGeneration(), 20);
    },
  );

  test('only a new negotiated turn replaces a pending wait', () {
    final expected = Platform.environment['CONEST_HISTORY_WAIT_NATIVE'];
    if (expected != null) expect(HistoryWait.isNative, expected == '1');
    for (var mask = 0; mask < 16; mask++) {
      final free = mask & 1 != 0;
      final occupied = mask & 2 != 0;
      final tagged = mask & 4 != 0;
      final scheduled = mask & 8 != 0;
      final plan = HistoryWait.plan(
        seconds: occupied ? 4000 : -1,
        capacity: free,
        occupied: occupied,
        tagged: tagged,
        scheduled: scheduled,
      );
      if (tagged && scheduled || occupied && !tagged || !occupied && !free) {
        expect(plan, isNull);
      } else {
        expect(plan!.replace, occupied);
        expect(plan.delay, Duration(seconds: occupied ? 3600 : 10));
      }
    }
  });

  test('cursor delays retain a slot only within all three limits', () {
    final expected = Platform.environment['CONEST_HISTORY_CURSOR_NATIVE'];
    if (expected != null) expect(HistoryWait.cursorNative, expected == '1');
    int? retry(
      int attempt,
      int held,
      int taken, {
      bool saved = false,
      bool dirty = false,
    }) => HistoryWait.cursorRetry(
      attempt: attempt,
      held: held,
      taken: taken,
      saved: saved,
      dirty: dirty,
    );
    expect(retry(1, 0, 0), 2);
    expect(retry(2, 2, 499), 3);
    expect(retry(2, 3, 0), isNull);
    expect(retry(3, 0, 0), isNull);
    expect(retry(1, 0, 0, dirty: true), isNull);
    expect(retry(1, 0, 500), isNull);
    expect(retry(1, 0, 4999, saved: true), 2);
    expect(retry(1, 0, 5000, saved: true), isNull);
  });

  test('late admission respects both clocks and remaining row budget', () {
    const ttl = Duration(seconds: 5);
    const zero = Duration.zero;
    for (final (wall, elapsed) in [(-1, 0), (0, -1), (0, 5), (5, 0)]) {
      expect(
        HistoryWait.accepts(
          age: Duration(seconds: wall),
          elapsed: Duration(seconds: elapsed),
          ttl: ttl,
        ),
        isFalse,
      );
    }
    for (final saved in [true, false]) {
      final budget = saved ? 5000 : 500;
      bool admit(int rows, int left, {bool terminal = true}) =>
          HistoryWait.accepts(
            age: zero,
            elapsed: zero,
            ttl: ttl,
            saved: saved,
            rows: rows,
            pageLimit: 2,
            taken: budget - left,
            terminal: terminal,
          );
      expect(admit(2, 2), isTrue);
      expect(admit(0, 2), isFalse);
      expect(admit(2, 1), isFalse);
      expect(admit(3, 3), isFalse);
      expect(admit(1, 1, terminal: false), isFalse);
    }
  });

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
