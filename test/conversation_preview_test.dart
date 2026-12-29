import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ConversationFact row(
    int key,
    int? arrival, [
    ConversationOrder kind = ConversationOrder.direct,
  ]) => (order: kind, key: key, arrived: arrival);
  ConversationPreview? project(List<ConversationFact?> rows, [int? through]) =>
      projectConversation(rows, readThrough: through, facts: (item) => item);

  final available = project([row(0, null)]) != null;
  test('conversation projection uses the supplied ABI', () {
    final expected = Platform.environment['CONEST_CONVERSATION_PREVIEW_NATIVE'];
    if (expected != null) expect(available, expected == '1');
    var reads = 0;
    final result = projectConversation(
      [0],
      readThrough: null,
      facts: (_) {
        reads++;
        return row(42, -1);
      },
    );
    expect(reads, available ? 1 : 0);
    expect(result?.unread, available ? 1 : isNull);
  });
  test('preview extension preserves hidden, late, tied and mixed rows', () {
    final expected = Platform.environment['CONEST_CONVERSATION_APPEND_NATIVE'];
    if (expected != null) expect(nativePreviewAppendAvailable, expected == '1');
    final facts = <ConversationFact?>[
      null,
      for (final order in ConversationOrder.values)
        for (final key in [-2, 0, 3])
          for (final arrival in [null, 5, 6]) row(key, arrival, order),
    ];
    for (final prior in facts) {
      for (final next in facts) {
        final step = advanceConversation(prior, next, readThrough: 5);
        if (prior != null &&
            next != null &&
            (prior.order != next.order || prior.key == next.key)) {
          expect(step, isNull);
          continue;
        }
        expect(step, (
          latest: next != null && (prior == null || next.key > prior.key),
          unread: (next?.arrived ?? 5) > 5,
        ));
        if (!available) continue;
        final full = project([prior, next], 5)!;
        expect(full.last == 1, step!.latest);
        expect(
          full.unread,
          ((prior?.arrived ?? 5) > 5 ? 1 : 0) + (step.unread ? 1 : 0),
        );
      }
    }
  });
  if (!available) return;

  test('a tied maximum and an unread mark cross the batch boundary', () {
    final rows = <ConversationFact?>[
      for (var i = 0; i < 512; i++) row(i, i + 1),
      row(511, 501),
      null,
    ];
    expect(project(rows, 511), (
      last: 511,
      unread: 1,
      firstUnread: 511,
      ready: false,
      tied: true,
    ));
    rows.add(row(513, null));
    expect(project(rows, 512), (
      last: 514,
      unread: 0,
      firstUnread: null,
      ready: false,
      tied: false,
    ));
    expect(project([null, null], null), (
      last: null,
      unread: 0,
      firstUnread: null,
      ready: false,
      tied: false,
    ));
  });

  test('group comparison falls back on mixed journals and equal keys', () {
    final recent = row(13, 4, ConversationOrder.journal);
    final old = row(2, 8, ConversationOrder.journal);
    expect(project([old, recent], 6), (
      last: 1,
      unread: 1,
      firstUnread: 0,
      ready: true,
      tied: false,
    ));
    expect(project([old, row(2, 7, ConversationOrder.journal)]), isNull);
    expect(project([old, row(3, 10, ConversationOrder.legacy)]), isNull);
  });

  test('direct results agree with the visible timeline and arrival clock', () {
    final random = Random(45033);
    for (var n = 0; n < 36; n++) {
      final rows = List<ConversationFact?>.generate(
        1 + random.nextInt(2048),
        (i) => i % 23 == 6
            ? null
            : row(random.nextInt(90), i % 4 == 2 ? null : random.nextInt(120)),
      );
      final at = random.nextInt(140);
      final visible = [
        for (var i = 0; i < rows.length; i++)
          if (rows[i] != null) i,
      ];
      final largest = visible.map((i) => rows[i]!.key).reduce(max);
      final last = visible.where((i) => rows[i]!.key == largest);
      final unread = visible.where((i) => (rows[i]!.arrived ?? at) > at);
      expect(project(rows, at), (
        last: last.first,
        unread: unread.length,
        firstUnread: unread.firstOrNull,
        ready:
            visible.length == rows.length &&
            visible.skip(1).every((i) => rows[i]!.key > rows[i - 1]!.key),
        tied: last.length > 1,
      ));
    }
  });
}
