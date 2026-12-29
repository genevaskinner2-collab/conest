import 'package:conest/src/conversation_mutation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
