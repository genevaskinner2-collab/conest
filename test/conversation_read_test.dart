import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_read.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ReadFact row(
    int key,
    int? arrival, {
    String sender = 'a',
    bool journal = false,
    bool target = false,
  }) => (
    key: key,
    arrival: arrival,
    sender: sender,
    journal: journal,
    target: target,
  );
  ReadSelection<ReadFact>? select(
    List<ReadFact> rows, {
    int? mark,
    int? previous,
    int now = 100,
  }) => selectRead(
    rows,
    previous: previous,
    now: now,
    throughKey: mark,
    facts: (r) => r,
  );

  final available = select([row(0, null)]) != null;
  test('an older library requests legacy timeline selection', () {
    final expected = Platform.environment['CONEST_HISTORY_READ_NATIVE'];
    if (expected != null) expect(available, expected == '1');
    var visits = 0;
    final result = selectRead(
      [row(10, null)],
      previous: null,
      now: 17,
      throughKey: null,
      facts: (r) {
        visits++;
        return r;
      },
    );
    expect(visits, available ? 1 : 0);
    expect(result?.mark, available ? 17 : null);
    expect(result?.through, isNull);
  });
  test('read boundary rejects stale, missing and hidden rows', () {
    final native = Platform.environment['CONEST_HISTORY_READ_BOUNDARY_NATIVE'];
    if (native != null) expect(nativeReadBoundaryAvailable, native == '1');
    for (var flags = 0; flags < 64; flags++) {
      bool has(int bit) => flags & bit != 0;
      final action = readBoundary(
        inbound: has(1),
        visible: has(2),
        held: has(4),
        sameRevision: has(8),
        empty: has(16),
        localNotice: has(32),
      );
      expect(action, switch (flags) {
        15 || 47 => ReadBoundary.mark,
        51 => ReadBoundary.dismiss,
        _ => ReadBoundary.ignore,
      });
    }
  });
  if (!available) return;

  test('ambiguous prefixes preserve the deployed comparator', () {
    final target = row(10, 10, target: true);
    expect(select([target, row(10, null)], mark: 10), isNull);
    expect(select([target, row(9, null, target: true)], mark: 10), isNull);
    expect(select([target, row(1, 5, journal: true)], mark: 10), isNull);
    expect(select([target], mark: 9), isNull);
    expect(select([row(8, 8)], mark: 10), isNull);
    expect(
      select([for (var i = 0; i < 257; i++) row(i, i, sender: '$i')]),
      isNull,
    );
    expect(select([target], mark: 10, previous: 10)?.mark, isNull);
    expect(select([target], mark: 10, now: 8)?.mark, 8);
  });

  test(
    'shuffled stored histories match sorted read positions across batches',
    () {
      final random = Random(42);
      for (var n = 0; n < 32; n++) {
        final length = random.nextInt(1600) + 1;
        final target = random.nextInt(length);
        final rows = List<ReadFact>.generate(
          length,
          (i) => row(
            i,
            i % 7 == 3 ? null : random.nextInt(150) - 25,
            journal: n.isEven,
            target: i == target,
            sender: 'd${i % 13}',
          ),
        );
        final senders = <String, ReadFact>{};
        int? mark;
        ReadFact? latest;
        for (final item in rows.take(target + 1)) {
          final arrived = item.arrival;
          if (arrived == null || arrived <= 24) continue;
          latest = item;
          mark = min(100, max(mark ?? 0, arrived));
          senders[item.sender] = item;
        }
        rows.shuffle(random);
        final selection = select(rows, previous: 24, mark: target)!;
        expect(selection.mark, mark);
        expect(selection.through, latest);
        expect(selection.newest, senders);
        expect(selection.newest.keys.toList(), senders.keys.toList());
      }
    },
  );
}
