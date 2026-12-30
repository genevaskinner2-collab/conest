import 'package:conest/src/conversation_mutation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('read slots replace full pages and keep appended tails independent', () {
    for (final n in [2, 127, 128, 129, 256, 257, 512, 8192]) {
      final slots = List.generate(n, (i) => i);
      final source = List<int>.unmodifiable(slots);
      final next = HistoryChange.replaceSlots(source, slots, (i) => 1 + i);
      expect(next, List.generate(n, (i) => 1 + i));
      expect(() => next[0] = 4, throwsUnsupportedError);
      final appended = HistoryChange.plan(
        n,
        -1,
        immutable: true,
      ).apply(next, (_) => false, insert: n + 1);
      expect(appended, List.generate(n + 1, (i) => 1 + i));
      expect(next.length, n);
      expect(source, slots);
      expect(
        HistoryChange.replaceSlots(source, [
          ...slots.take(n - 1),
          0,
        ], (i) => -1).last,
        n - 1,
      );
    }
  });

  test(
    'read slots preserve old pages and tolerate a final trace-only target',
    () {
      final old = HistoryChange.replaceOrdinal(
        List<int>.generate(8201, (i) => i),
        8,
        8,
      );
      final slots = [for (var i = 9; i < old.length; i++) i, 8];
      final patched = HistoryChange.replaceSlots(old, slots, (i) => -old[i]);
      expect(patched, [for (var i = 0; i < old.length; i++) i < 8 ? i : -i]);
      expect(HistoryChange.replaceSlots(patched, [], (_) => -1), same(patched));
      expect(HistoryChange.replaceSlots(patched, [127], (_) => 72)[127], 72);
      expect(patched[127], -127);
      expect(
        () => HistoryChange.replaceSlots(old, [0, old.length], (_) => -1),
        throwsRangeError,
      );
      expect(
        () => HistoryChange.replaceSlots(old, [1, 200], (i) {
          if (i == 200) throw StateError('interrupted');
          return -1;
        }),
        throwsStateError,
      );
      expect(old, List<int>.generate(old.length, (i) => i));
    },
  );

  test(
    'one delivery patch preserves the shared prefix, pages and old tails',
    () {
      final prefix = List<int>.unmodifiable(List.generate(130, (i) => i));
      var before = prefix;
      for (var i = 130; i < 520; i++) {
        before = HistoryChange.plan(
          i,
          -1,
          immutable: true,
        ).apply(before, (_) => false, insert: i);
      }
      final first = HistoryChange.replaceOrdinals(before, {
        130: -1,
        131: -2,
        257: -3,
        258: -4,
        519: -5,
        518: -6,
      });
      final second = HistoryChange.replaceOrdinals(first, {
        0: -7,
        127: -8,
        128: -9,
        130: -10,
        519: -11,
      });
      final third = HistoryChange.replaceOrdinals(second, {
        0: -12,
        1: -13,
        129: -14,
        518: -15,
        519: -16,
      });
      expect(before, List.generate(520, (i) => i));
      expect(prefix.last, 129);
      expect(
        [
          first[130],
          first[131],
          first[257],
          first[258],
          first[519],
          first[518],
        ],
        [-1, -2, -3, -4, -5, -6],
      );
      expect(
        [second[0], second[127], second[128], second[130], second[519]],
        [-7, -8, -9, -10, -11],
      );
      expect(
        [third[0], third[1], third[129], third[518], third[519]],
        [-12, -13, -14, -15, -16],
      );
      expect(
        HistoryChange.replaceOrdinals(third, const <int, int>{}),
        same(third),
      );
      expect(
        () => HistoryChange.replaceOrdinals(third, {0: -17, 520: -18}),
        throwsRangeError,
      );
      expect(third.first, -12);
    },
  );

  test('receipt pages preserve every older snapshot and append boundary', () {
    final seed = List<int>.unmodifiable(List<int>.generate(131, (i) => i));
    var rows = seed;
    for (var i = 131; i < 520; i++) {
      rows = HistoryChange.plan(
        rows.length,
        -1,
        immutable: true,
      ).apply(rows, (_) => false, insert: i);
    }
    final original = rows;
    final expected = List<int>.of(rows);
    for (final index in [519, 131, 259, 260, 130, 0, 127, 128, 256, 511, 512]) {
      final old = rows;
      final prior = old[index];
      rows = HistoryChange.replaceOrdinal(rows, index, -index - 1);
      expected[index] = -index - 1;
      expect(rows, expected);
      expect(old[index], prior);
    }
    expect(original, List<int>.generate(520, (i) => i));
    final appended = HistoryChange.plan(
      rows.length,
      -1,
      immutable: true,
    ).apply(rows, (_) => false, insert: 520);
    expect(appended, [...expected, 520]);
    expect(rows, expected);
    expect(seed.last, 130);
  });

  test('arrival time and group mirrors follow the applied mutation', () {
    final fresh = HistoryChange.plan(10, -1, group: true);
    expect(fresh.action, HistoryMutation.copyAppend);
    expect(fresh.arrival, HistoryArrival.local);
    expect(fresh.mirror, isTrue);
    final receipt = HistoryChange.plan(
      10,
      0,
      group: true,
      previousArrival: true,
    );
    expect(receipt.action, HistoryMutation.replace);
    expect(receipt.arrival, HistoryArrival.existing);
    expect(receipt.mirror, isFalse);
    final edit = HistoryChange.plan(10, 0, group: true, editChanged: true);
    expect(edit.mirror, isTrue);
    expect(edit.arrival, HistoryArrival.supplied);
    expect(HistoryChange.plan(10, 0, editChanged: true).mirror, isFalse);
    expect(
      HistoryChange.plan(10, 0, group: true, reactionsChanged: true).mirror,
      isTrue,
    );
    expect(
      HistoryChange.plan(10, -1, outbound: true).arrival,
      HistoryArrival.supplied,
    );
    expect(
      HistoryChange.plan(10, -1, remove: true).action,
      HistoryMutation.idle,
    );
  });

  test('mutable input is copied and replacement removes all duplicate IDs', () {
    final mutable = List<int>.generate(100, (i) => i);
    final copied = HistoryChange.plan(
      100,
      -1,
    ).apply(mutable, (v) => false, insert: 100);
    mutable[0] = 100;
    expect(copied.first, 0);
    expect(copied.length, 101);
    final rows = [1, 2, 1, 1, 3];
    expect(
      HistoryChange.plan(
        5,
        0,
        immutable: true,
      ).apply(rows, (v) => v == 1, insert: 1),
      [2, 3, 1],
    );
    expect(HistoryChange.plan(5, 0, remove: true).apply(rows, (v) => v == 1), [
      2,
      3,
    ]);
    expect(rows, [1, 2, 1, 1, 3]);
  });

  test(
    'sharing a prefix preserves old snapshots and branches across page boundaries',
    () {
      List<int> append(List<int> previous, int row) {
        final plan = HistoryChange.plan(previous.length, -1, immutable: true);
        expect(plan.action, HistoryMutation.shareAppend);
        return plan.apply(
          previous,
          (v) => throw StateError('unnecessary scan'),
          insert: row,
        );
      }

      List<int> rows = List<int>.generate(64, (i) => i);
      final saved = <List<int>>[];
      for (var i = 64; i < 4201; i++) {
        if ((i - 64) % 128 < 2) saved.add(rows);
        rows = append(rows, i);
      }
      expect(rows, List<int>.generate(4201, (i) => i));
      for (final held in saved) {
        final length = held.length;
        final fork = append(held, -1);
        expect(fork.last, -1);
        expect(fork.length, length + 1);
        expect(held.length, length);
        expect(held.last, length - 1);
        expect(rows[length], length);
      }
    },
  );
}
