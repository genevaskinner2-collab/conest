import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_ordered_read.dart';
import 'package:conest/src/conversation_read.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  OrderedReadFact row(int created, int? arrival, String sender) =>
      (created: created, arrival: arrival, sender: sender);
  ReadSelection<OrderedReadFact> fold(
    List<OrderedReadFact> rows, {
    int? previous,
    int now = 100,
    int? throughAt,
    bool receipts = true,
    bool unrestricted = false,
    int? length,
  }) => selectOrderedRead(
    rows,
    length: length ?? rows.length,
    previous: previous,
    now: now,
    throughAt: throughAt,
    receipts: receipts,
    unrestricted: unrestricted,
    facts: (fact) => fact,
  );

  group('ordered read prefix', () {
    test(
      'a linked timestamp uses arrival evidence without sender receipts',
      () {
        final expected =
            Platform.environment['CONEST_CONVERSATION_ORDERED_READ_NATIVE'];
        if (expected != null) {
          expect(nativeOrderedReadAvailable, expected == '1');
        }
        final rows = [
          row(1, 21, 'a'),
          row(4, 90, 'b'),
          row(2, 17, 'c'),
          row(1, null, 'd'),
          row(2, 37, 'e'),
        ];
        final result = fold(rows, throughAt: 2, receipts: false);
        expect(result.mark, 37);
        expect(result.newest, isEmpty);
        expect(result.through, isNull);
        expect(
          fold(rows.reversed.toList(), throughAt: 2, receipts: false).mark,
          37,
        );
        expect(
          fold(rows, throughAt: 2, previous: 37, receipts: false).mark,
          isNull,
        );
        expect(fold(rows, throughAt: 2, now: 22, receipts: false).mark, 22);
        expect(fold(rows, throughAt: 0, receipts: false).mark, isNull);
      },
    );

    test('page-local senders preserve first appearance and latest ordinal', () {
      final rows = [
        for (var i = 0; i < 1041; i++)
          row(1, i == 511 ? 999 : 11 + i % 8, 'm$i'),
        row(1, 12, 'm0'),
        row(1, 15, 'm512'),
        row(1, 11, 'm2'),
        row(1, 99, 'after'),
      ];
      final result = fold(rows, previous: 10, length: rows.length - 1);
      expect(result.mark, 100);
      expect(result.through, rows[1043]);
      expect(result.newest.keys, [for (var i = 0; i < 1041; i++) 'm$i']);
      expect(result.newest['m0'], rows[1041]);
      expect(result.newest['m512'], rows[1042]);
      expect(result.newest['m2'], rows[1043]);
    });

    test('a large historical roster drains without moving prior senders', () {
      final rows = [
        for (var i = 0; i < 8195; i++) row(1, i == 1 ? 0 : 11, 'm$i'),
        row(1, 21, 'm4096'),
        row(1, 22, 'm0'),
        row(1, 23, 'm1'),
      ];
      final result = fold(rows, previous: 0);
      expect(result.mark, 23);
      expect(result.through, rows.last);
      expect(result.newest.length, 8195);
      expect(result.newest.keys.take(3), ['m0', 'm2', 'm3']);
      expect(result.newest.keys.last, 'm1');
      expect(result.newest['m4096'], rows[8195]);
      expect(result.newest['m0'], rows[8196]);
      expect(result.newest['m1'], rows.last);
    });

    test('lobby and stale marks do not visit any rows', () {
      for (final (previous, expected) in [
        (null, 100),
        (99, 100),
        (100, null),
        (101, null),
      ]) {
        final result = selectOrderedRead(
          [1, 2, 3],
          length: 3,
          previous: previous,
          now: 100,
          throughAt: null,
          receipts: false,
          unrestricted: true,
          facts: (_) => throw StateError('Unexpected read.'),
        );
        expect(result.mark, expected);
        expect(result.newest, isEmpty);
      }
      expect(fold([], unrestricted: true).mark, 100);
      expect(fold([]).mark, isNull);
      expect(() => fold([], length: 1), throwsRangeError);
      expect(
        () => fold([], unrestricted: true, throughAt: 1),
        throwsArgumentError,
      );
    });

    test('mixed and tied rows retain the exact prefix across every page', () {
      final random = Random(129);
      for (var trial = 0; trial < 72; trial++) {
        final n = random.nextInt(3000) + 1;
        final rows = [
          for (var i = 0; i < n; i++)
            row(
              random.nextInt(25) - 12,
              i % 7 == 0 ? null : random.nextInt(200) - 80,
              'p${random.nextInt(620)}',
            ),
        ];
        final length = random.nextInt(n + 1);
        final cutoff = trial % 3 == 0 ? null : random.nextInt(19) - 8;
        final previous = trial.isEven ? -8 : null;
        final expected = <String, OrderedReadFact>{};
        OrderedReadFact? last;
        int? mark;
        for (final item in rows.take(length)) {
          final arrived = item.arrival;
          if (arrived == null ||
              (previous != null && arrived <= previous) ||
              (cutoff != null && item.created > cutoff)) {
            continue;
          }
          expected[item.sender] = item;
          last = item;
          mark = min(100, max(mark ?? arrived, arrived));
        }
        final result = fold(
          rows,
          previous: previous,
          throughAt: cutoff,
          length: length,
        );
        expect(result.mark, mark);
        expect(result.through, last);
        expect(result.newest.keys, expected.keys);
        expect(result.newest, expected);
      }
    });
  });
}
