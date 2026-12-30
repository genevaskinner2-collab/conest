import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_admission_queue.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Row = ({int id, String group, int size});

List<_Row> _retain(List<_Row> rows) =>
    GroupAdmissionQueue.retain(rows, (row) => row.group, (row) => row.size);

// Remove oldest rows from each group then from the combined queue. Size
// and count totals here are calculated independently of the native walk.
List<_Row> _reference(List<_Row> rows) {
  final counts = <String, int>{};
  final bytes = <String, int>{};
  for (final row in rows) {
    counts.update(row.group, (value) => value + 1, ifAbsent: () => 1);
    bytes.update(
      row.group,
      (value) => value + row.size,
      ifAbsent: () => row.size,
    );
  }
  final kept = <_Row>[];
  var total = 0;
  for (final row in rows) {
    if (counts[row.group]! > 32 || bytes[row.group]! > 128 * 1024) {
      counts[row.group] = counts[row.group]! - 1;
      bytes[row.group] = bytes[row.group]! - row.size;
    } else {
      kept.add(row);
      total += row.size;
    }
  }
  var first = 0;
  while (total > 512 * 1024) {
    total -= kept[first++].size;
  }
  return kept.sublist(first);
}

void main() {
  test('M29 only a free, matching, admitted sibling may replay', () {
    final native = Platform.environment['CONEST_GROUP_REPLAY_NATIVE'];
    if (native != null) {
      expect(GroupAdmissionQueue.isReplayNative, native == '1');
    }
    for (var facts = 0; facts < 16; facts++) {
      final result = GroupAdmissionQueue.replay(
        member: facts & 1 != 0,
        removed: facts & 2 != 0,
        aligned: facts & 4 != 0,
        busy: facts & 8 != 0,
      );
      expect(result, switch (facts) {
        5 => SiblingReplayAction.dispatch,
        13 => SiblingReplayAction.wait,
        4 || 12 => SiblingReplayAction.park,
        _ => SiblingReplayAction.discard,
      });
    }
  });

  test('M29 retain only the newest complete sibling envelopes', () {
    final native = Platform.environment['CONEST_GROUP_PENDING_NATIVE'];
    if (native != null) expect(GroupAdmissionQueue.isNative, native == '1');
    final random = Random(299);
    for (var trial = 0; trial < 512; trial++) {
      final rows = <_Row>[
        for (var i = 0; i < trial % 192; i++)
          (
            id: i,
            group: random.nextInt(1 + trial % 16).toString(),
            size: 1 + random.nextInt(trial.isOdd ? 1024 : 65536),
          ),
      ];
      expect(_retain(rows), _reference(rows));
    }
    for (final count in [32768, 32769]) {
      final rows = [
        for (var i = 0; i < count; i++) (id: i, group: 'one', size: 1),
      ];
      expect(_retain(rows), rows.sublist(count - 32));
    }
    for (final size in [-1, 0, 65537]) {
      expect(
        () => _retain([(id: 0, group: 'one', size: size)]),
        throwsFormatException,
      );
    }
  });
}
