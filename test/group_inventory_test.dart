import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_inventory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  GroupSyncCursor cursor(String author, int at) =>
      GroupSyncCursor(authorDeviceId: author, afterSequence: at);
  GroupSyncInventoryEntry entry(int index, String author, int sequence) =>
      GroupSyncInventoryEntry(
        eventId: index.toRadixString(16).padLeft(64, '0'),
        authorDeviceId: author,
        sequence: sequence,
      );
  GroupSyncInventory page(
    List<GroupSyncInventoryEntry> rows, [
    GroupSyncCursor? next,
  ]) => GroupSyncInventory(entries: rows, next: next);

  test('M29 inventory retains filtered gaps and the last author boundary', () {
    final mode = Platform.environment['CONEST_GROUP_INVENTORY_NATIVE'];
    if (mode != null) expect(GroupSyncInventory.isNative, mode == '1');
    final a = entry(1, 'a', 5);
    final b = entry(2, 'b', 1);
    expect(page([a, b], cursor('b', 4)).missing(cursor('a', 1), {a.eventId}), [
      b.eventId,
    ]);
    expect(page([], cursor('c', 0)).missing(cursor('b', 4), {}), isEmpty);
    expect(page([b]).missing(cursor('b', 0), {}), [b.eventId]);
    expect(page([]).missing(null, {}), isEmpty);
  });

  test(
    'M29 inventory stops before backwards, ambiguous or stale positions',
    () {
      final a = entry(1, 'a', 5);
      final b = entry(2, 'b', 1);
      bool rejected(GroupSyncInventory inventory, [GroupSyncCursor? previous]) {
        try {
          inventory.checkedEntries();
          inventory.missing(previous, {});
          return false;
        } on FormatException {
          return true;
        }
      }

      expect(rejected(page([a, a])), isTrue);
      expect(rejected(page([b, a])), isTrue);
      expect(rejected(page([a, entry(2, 'a', 5)])), isTrue);
      expect(rejected(page([a, b], cursor('a', 6))), isTrue);
      expect(rejected(page([], cursor('a', 5)), cursor('a', 5)), isTrue);
      expect(rejected(page([b]), cursor('b', 1)), isTrue);
      expect(rejected(page([a], cursor('', 1))), isTrue);
      expect(rejected(page([entry(2, 'd', 0)])), isTrue);
      expect(rejected(page([entry(2, 'd', 1 << 53)])), isTrue);
      expect(
        rejected(page(List.generate(33, (i) => entry(i, 'd', i + 1)))),
        isTrue,
      );
    },
  );

  test('M29 group notices cover contiguous positions since admission', () {
    final mode = Platform.environment['CONEST_GROUP_NOTICE_NATIVE'];
    if (mode != null) expect(GroupSyncInventory.noticeNative, mode == '1');
    bool wanted(Map<String, int> heads) => GroupSyncInventory.needsPull(heads, {
      'joined': (first: 4, through: 9, newest: 9),
      'gap': (first: 1, through: 3, newest: 8),
    });
    expect(wanted({'joined': 9, 'gap': 3}), isFalse);
    expect(wanted({'joined': 4}), isFalse);
    expect(wanted({'joined': 3}), isTrue);
    expect(wanted({'joined': 10}), isTrue);
    expect(wanted({'gap': 4}), isTrue);
    expect(wanted({'gap': 8}), isTrue);
    expect(wanted({'unknown': 1}), isTrue);
    expect(wanted({}), isTrue);
    for (final n in [1, 32, 63, 64, 65]) {
      final fresh = {for (var i = 1; i <= n; i++) 'd$i': i};
      final held = {
        for (var i = 1; i <= n; i++) 'd$i': (first: 1, through: i, newest: i),
      };
      expect(GroupSyncInventory.needsPull(fresh, held), n > 64);
      fresh['d$n'] = n + 1;
      expect(GroupSyncInventory.needsPull(fresh, held), isTrue);
    }
  });

  test('M29 inventory covers all 32 retained positions across authors', () {
    final random = Random(8929);
    for (var trial = 0; trial < 1024; trial++) {
      final width = 1 + random.nextInt(8);
      final rows = [
        for (var i = 0; i < trial % 33; i++)
          entry(
            i,
            'd${(i ~/ width).toString().padLeft(2, '0')}',
            1 + (i % width),
          ),
      ];
      final kept = {
        for (final row in rows)
          if (random.nextBool()) row.eventId,
      };
      final view = page(rows, trial.isEven ? null : cursor('z', 0));
      expect(view.checkedEntries().length, rows.length);
      expect(view.missing(cursor('a', (1 << 53) - 1), kept), [
        for (final row in rows)
          if (!kept.contains(row.eventId)) row.eventId,
      ]);
    }
  });
}
