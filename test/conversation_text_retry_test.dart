import 'dart:io';

import 'package:conest/src/conversation_receipts.dart';
import 'package:conest/src/conversation_retry_index.dart';
import 'package:conest/src/conversation_retry_plan.dart';
import 'package:conest/src/conversation_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

class _Row {
  const _Row(
    this.stamp, {
    this.facts = 8,
    this.visible = true,
    this.members = const {},
  });

  final int stamp;
  final int facts;
  final bool visible;
  final Map<String, ReceiptState> members;
}

TextRetryIndex<_Row> _index(
  List<_Row> rows, {
  bool group = false,
  List<_Row> Function()? timeline,
}) => indexTextRetries<_Row, ReceiptState>(
  rows,
  group: group,
  facts: (row) => row.facts,
  recipients: (row) => row.members,
  receipt: (state) => state,
  visible: (row) => row.visible,
  stamp: (row) => row.stamp,
  timeline:
      timeline ??
      () => List.of(rows)..sort((a, b) => a.stamp.compareTo(b.stamp)),
);

void main() {
  group('text retry index', () {
    test('direct transfers, Matrix and invisible rows never enter a retry', () {
      final expected =
          Platform.environment['CONEST_CONVERSATION_TEXT_RETRY_NATIVE'];
      if (expected != null) {
        expect(nativeTextRetryIndexAvailable, expected == '1');
      }
      expect(_index(const []), isEmpty);
      final rows = [
        for (var i = 0; i < 1030; i++)
          _Row(
            -i,
            facts: i == 511
                ? 8
                : i == 512
                ? 9
                : i == 1029
                ? 10
                : 11,
          ),
        const _Row(-1, facts: 24),
        const _Row(-2, facts: 40),
        const _Row(-3, facts: 1),
        const _Row(-4, visible: false),
      ];
      final result = _index(
        rows,
        timeline: nativeTimelineAvailable
            ? () => throw StateError(
                'Distinct direct timestamps need no full timeline.',
              )
            : null,
      );
      expect(result, [rows[1029], rows[512], rows[511]]);
      expect(() => result.clear(), throwsUnsupportedError);
    });

    test('tied direct times use the full timeline including settled rows', () {
      final first = _Row(7);
      final last = _Row(7);
      const done = _Row(7, facts: 11);
      var visits = 0;
      final result = _index(
        [first, done, last, first],
        timeline: () {
          visits++;
          return [last, first, done, first];
        },
      );
      expect(visits, 1);
      expect(result, [last, first, first]);
    });

    test('mixed groups keep waiting members across page boundaries', () {
      final members = {
        for (var i = 0; i < 1027; i++)
          'd$i': switch (i) {
            0 || 511 || 1024 => ReceiptState.pending,
            512 => ReceiptState.local,
            1026 => ReceiptState.relayed,
            _ => ReceiptState.values[3 + i % 4],
          },
      };
      final many = _Row(9, facts: 11, members: members);
      final single = _Row(7, facts: 14, members: {'a': ReceiptState.local});
      final inbound = _Row(1, facts: 0, members: members);
      final file = _Row(2, facts: 40, members: members);
      final hidden = _Row(3, visible: false, members: members);
      final rows = _index(
        [single, file, many, inbound, hidden],
        group: true,
        timeline: () => [file, many, inbound, single],
      );
      expect(rows, [many, single]);
      expect(rows.targets(many), ['d0', 'd511', 'd512', 'd1024', 'd1026']);
      expect(rows.targets(single), ['a']);
      for (final row in [file, inbound, hidden]) {
        expect(rows.targets(row), isEmpty);
      }
    });

    test('recipient deadlines stay independent in full and partial pages', () {
      for (final force in [false, true]) {
        final selected = <int>[];
        final expected = <int>[];
        TextRetryPass.collect<int>(
          force: force,
          handedOff: (i) => i.isEven,
          selected: selected.add,
          visit: (pass) {
            for (var i = 0; i < 1537; i++) {
              final state = ReceiptState.values[i % 7];
              final attempts = i % 10 - 1;
              final handedOff = i % 2 == 0;
              final elapsed = Duration(
                microseconds: i % 3 == 0 ? -1 : (i % 320) * 1000000,
              );
              final decision = planTextRetry(
                state,
                attempts: attempts,
                elapsed: elapsed,
                handedOff: handedOff,
                force: force,
              );
              if (decision == TextRetry.send) expected.add(i);
              pass.add(
                i,
                state,
                attempts: attempts,
                elapsedUs: elapsed.inMicroseconds,
              );
            }
          },
        );
        expect(selected, expected);
      }
    });

    test('only ambiguous deadlines consult live routing evidence', () {
      final lookedUp = <int>[];
      final selected = <int>[];
      TextRetryPass.collect<int>(
        force: false,
        handedOff: (slot) {
          lookedUp.add(slot);
          return slot.isEven;
        },
        selected: selected.add,
        visit: (pass) {
          for (var i = 0; i < 1026; i++) {
            pass.add(
              i,
              ReceiptState.local,
              attempts: 1,
              elapsedUs: i < 255
                  ? 7999999
                  : i < 1025
                  ? 8000000
                  : 15000000,
            );
          }
        },
      );
      expect(lookedUp, [for (var i = 255; i < 1025; i++) i]);
      expect(selected, [for (var i = 256; i < 1025; i += 2) i, 1025]);
    });

    test('live checks read the route only when handoff changes the result', () {
      for (final state in ReceiptState.values) {
        for (final attempts in [0, 1, 2, 8]) {
          for (final seconds in [-1, 5, 7, 8, 14, 15, 30, 300]) {
            for (final force in [false, true]) {
              for (final handedOff in [false, true]) {
                final elapsed = Duration(seconds: seconds);
                var lookups = 0;
                final due = textRetryDue(
                  state,
                  attempts: attempts,
                  elapsed: elapsed,
                  force: force,
                  handedOff: () {
                    lookups++;
                    return handedOff;
                  },
                );
                expect(
                  due,
                  planTextRetry(
                        state,
                        attempts: attempts,
                        elapsed: elapsed,
                        force: force,
                        handedOff: handedOff,
                      ) ==
                      TextRetry.send,
                );
                final window =
                    !force &&
                    attempts <= 1 &&
                    seconds >= 8 &&
                    seconds < 15 &&
                    (state == ReceiptState.local ||
                        state == ReceiptState.relayed);
                expect(lookups, window ? 1 : 0);
              }
            }
          }
        }
      }
    });

    test('a completed or interrupted scan cannot accept late targets', () {
      for (final interrupt in [false, true]) {
        late TextRetryPass<int> retained;
        void add() =>
            retained.add(1, ReceiptState.local, attempts: 0, elapsedUs: 0);
        void scan() => TextRetryPass.collect<int>(
          force: true,
          handedOff: (_) => throw StateError('Forced route lookup'),
          visit: (pass) {
            retained = pass;
            add();
          },
          selected: (_) {
            expect(add, throwsStateError);
            if (interrupt) throw StateError('retired');
          },
        );
        if (interrupt) {
          expect(scan, throwsStateError);
        } else {
          scan();
        }
        expect(add, throwsStateError);
      }
    });
  });
}
