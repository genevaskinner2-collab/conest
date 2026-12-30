import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_mutation.dart';
import 'package:conest/src/history_index.dart' show HistoryIndex;
import 'package:flutter_test/flutter_test.dart';

List<int> _append(List<int> previous, int row) => HistoryChange.plan(
  previous.length,
  -1,
  immutable: true,
).apply(previous, (_) => false, insert: row);

List<int> _history(List<int> source, int prefix) {
  if (prefix == 0) {
    return HistoryChange.replaceOrdinal(source, 0, source.first);
  }
  var rows = List<int>.unmodifiable(source.take(prefix));
  for (var i = prefix; i < source.length; i++) {
    rows = _append(rows, source[i]);
  }
  return rows;
}

void main() {
  group('history rewrite', () {
    test('a complete ordinal table skips the unedited suffix', () {
      final expected =
          Platform.environment['CONEST_CONVERSATION_REWRITE_NATIVE'];
      if (expected != null) {
        expect(nativeHistoryRewriteAvailable, expected == '1');
      }
      final rows = _history(List.generate(2049, (i) => i), 131);
      final ids = HistoryIndex<int>((i) => '$i');
      final first = ids.indexOf(rows, '130', immutable: true);
      expect(first, 130);
      for (final complete in [false, true]) {
        if (complete) {
          expect(ids.uniqueOrdinal(rows, '130', immutable: true), 130);
        }
        expect(ids.hasCompleteOrdinals(rows), complete);
        var comparisons = 0;
        final next = HistoryChange.plan(rows.length, first, immutable: true)
            .apply(
              rows,
              (row) {
                comparisons++;
                return row == 130;
              },
              indexedFirst: first,
              unique: complete,
              insert: -1,
            );
        expect(next, [...rows.take(130), ...rows.skip(131), -1]);
        expect(
          comparisons,
          nativeHistoryRewriteAvailable
              ? (complete ? 1 : rows.length - first)
              : rows.length,
        );
        expect(rows[130], 130);
      }
    });

    test('partial and complete indexes preserve duplicate collapse', () {
      final random = Random(129);
      for (final prefix in [0, 130, 1800]) {
        for (final first in [0, 127, 128, 130, 257, 512, 1799]) {
          final values = [
            for (var i = 0; i < 1800; i++)
              i == first ||
                      i > first &&
                          (i - first == 512 ||
                              i - first == 513 ||
                              random.nextInt(9) == 0)
                  ? -1
                  : i,
          ];
          final before = _history(values, prefix);
          final ids = HistoryIndex<int>((i) => '$i');
          expect(ids.indexOf(before, '-1', immutable: true), first);
          for (final remove in [false, true]) {
            if (remove) {
              ids.uniqueOrdinal(before, '-1', immutable: true);
            }
            final next =
                HistoryChange.plan(
                  before.length,
                  first,
                  immutable: true,
                  remove: remove,
                ).apply(
                  before,
                  (row) => row == -1,
                  indexedFirst: first,
                  unique:
                      ids.hasCompleteOrdinals(before) &&
                      ids.uniqueOrdinal(before, '-1', immutable: true) == first,
                  insert: remove ? null : -2,
                );
            final expected = [
              for (final row in values)
                if (row != -1) row,
              if (!remove) -2,
            ];
            expect(next, expected);
            expect(_append(next, -3), [...expected, -3]);
            expect(next, expected);
            expect(before, values);
          }
        }
      }
    });

    test('last edits, empty tails and branches retain exact predecessors', () {
      for (final length in [1, 2, 128, 129, 256, 257, 1025]) {
        final before = _history(List.generate(length, (i) => i), 0);
        final index = length - 1;
        var comparisons = 0;
        final edited = HistoryChange.plan(length, index, immutable: true).apply(
          before,
          (v) {
            comparisons++;
            return v == index;
          },
          indexedFirst: index,
          insert: -1,
        );
        expect(comparisons, nativeHistoryRewriteAvailable ? 1 : length);
        final deleted = HistoryChange.plan(
          length,
          index,
          remove: true,
        ).apply(edited, (v) => v == -1, indexedFirst: index);
        final fork = _append(deleted, -2);
        expect(fork, [...before.take(index), -2]);
        expect(HistoryChange.replaceOrdinal(fork, index, -3).last, -3);
        expect(fork.last, -2);
        expect(deleted, before.take(index));
        expect(edited, [...before.take(index), -1]);
        expect(before, List.generate(length, (i) => i));
      }
    });

    test('interrupted scans leave earlier pages and the next retry intact', () {
      final before = _history(List.generate(2049, (i) => i), 132);
      final change = HistoryChange.plan(before.length, 261, remove: true);
      expect(
        () => change.apply(before, (row) {
          if (row == 1517) throw StateError('interrupted');
          return row == 261;
        }, indexedFirst: 261),
        throwsStateError,
      );
      expect(change.apply(before, (row) => row == 261, indexedFirst: 261), [
        for (var i = 0; i < 2049; i++)
          if (i != 261) i,
      ]);
      expect(before, List.generate(2049, (i) => i));
      if (nativeHistoryRewriteAvailable) {
        expect(
          () => change.apply(before, (row) => row == 261, indexedFirst: 262),
          throwsStateError,
        );
      }
    });

    test('an untrusted list always rescans and detaches mutable rows', () {
      final original = [1, 2, 3, 2, 2];
      final change = HistoryChange.plan(original.length, 1, remove: true);
      original[0] = 2;
      final clean = change.apply(original, (value) => value == 2);
      original[2] = 4;
      expect(clean, [3]);
    });
  });
}
