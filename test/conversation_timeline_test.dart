import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_preview.dart';
import 'package:conest/src/conversation_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('timeline ordinals follow the filtered deployed unstable sort', () {
    final native = Platform.environment['CONEST_TIMELINE_NATIVE'];
    if (native != null) expect(nativeTimelineAvailable, native == '1');
    final order = HistoryTimeline<int>();
    final random = Random(29);
    for (final mode in [0, 1, 2, 3]) {
      final rows = List<int>.generate(2600, (i) => i)..shuffle(random);
      bool hidden(int i) => i % 11 == 0;
      bool journal(int i) => mode == 2 || mode == 3 && i.isEven;
      int key(int i) => mode == 0 ? i : i % 15;
      int compare(int a, int b) {
        final result = key(a).compareTo(key(b));
        return result != 0 || mode == 1 ? result : a.compareTo(b);
      }

      var calls = 0;
      List<int> view() => order.view(
        rows,
        immutable: true,
        group: mode >= 2,
        facts: (i) {
          calls++;
          if (hidden(i)) return null;
          return (
            order: mode < 2
                ? ConversationOrder.direct
                : journal(i)
                ? ConversationOrder.journal
                : ConversationOrder.legacy,
            key: key(i),
            arrived: null,
          );
        },
        compare: compare,
      )!;
      final expected = rows.where((i) => !hidden(i)).toList(growable: false)
        ..sort(compare);
      expect(view(), expected);
      final first = calls;
      expect(view(), expected);
      expect(calls, first);
      var blocked = false;
      try {
        view()[0] = 50;
      } on UnsupportedError {
        blocked = true;
      }
      expect(blocked, isTrue);
    }
  });

  test(
    'weak order reuse requires immutable identity, kind and a bounded working set',
    () {
      final order = HistoryTimeline<int>();
      var calls = 0;
      List<int>? lookup(
        List<int> rows, {
        bool group = false,
        bool immutable = true,
      }) => order.view(
        rows,
        group: group,
        immutable: immutable,
        facts: (i) {
          calls++;
          return (
            order: group ? ConversationOrder.journal : ConversationOrder.direct,
            key: group ? -i : i,
            arrived: null,
          );
        },
        compare: (a, b) => group ? b.compareTo(a) : a.compareTo(b),
      );
      final source = [3, 1, 2];
      expect(lookup(source, immutable: false), isNull);
      expect(lookup(source), [1, 2, 3]);
      expect(lookup(source, group: true), [3, 2, 1]);
      expect(lookup([...source]), [1, 2, 3]);
      expect(calls, 9);
      final owners = [
        for (var i = 0; i < 8; i++) [i],
      ];
      for (final rows in owners) {
        expect(lookup(rows), rows);
      }
      expect(lookup(source), [1, 2, 3]);
      expect(calls, 20);
      expect(owners.last.single, 7);
      expect(lookup(List.filled(100001, 0)), isNull);
      final large = List.generate(70000, (i) => i);
      final other = List.generate(70000, (i) => i + 1);
      expect(lookup(large)!.last, 69999);
      expect(lookup(other)!.last, 70000);
      final before = calls;
      expect(lookup(large)!.first, 0);
      expect(calls - before, 70000);
      expect(other.first, 1);
    },
  );
}
