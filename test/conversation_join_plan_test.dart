import 'dart:io';
import 'package:conest/src/conversation_join_plan.dart';
import 'package:conest/src/history_order.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only an unambiguous exact contact match can be absorbed', () {
    final native = Platform.environment['CONEST_JOIN_NATIVE'];
    if (native != null) expect(nativeHistoryJoinAvailable, native == '1');
    for (var flags = 0; flags < 512; flags++) {
      bool has(int bit) => flags & bit != 0;
      final decision = joinDevice(
        present: has(1),
        sameAnchor: has(2),
        reserved: has(4),
        ambiguous: has(8),
        unavailable: has(16),
        linkedElsewhere: has(32),
        conflictingAccount: has(64),
        children: has(128),
        matchingKeys: has(256),
      );
      expect(decision, switch (flags) {
        0 => JoinDevice.add,
        3 || 259 => JoinDevice.refresh,
        257 => JoinDevice.absorb,
        _ => JoinDevice.ignore,
      });
    }
  });

  test('prior deletion is scoped to the owner, account and both live keys', () {
    String key(int change) => deletionOriginBinding(
      owner: change == 1 ? 'other' : 'me',
      ownerKey: change == 2 ? 'other' : 'mine',
      anchor: change == 3 ? 'other' : 'primary',
      account: change == 4 ? 'other' : 'account',
      accountKey: change == 5 ? 'other' : 'pinned',
      device: change == 6 ? 'other' : 'child',
      encryption: change == 7 ? 'other' : 'box',
      signing: change == 8 ? 'other' : 'sign',
    );
    final map = <String, String>{};
    retainDeletionOrigin(map, key(0), 'old', 1);
    expect(map[key(0)], 'old');
    for (var i = 1; i <= 8; i++) {
      expect(map[key(i)], isNull);
    }
    retainDeletionOrigin(map, key(1), 'new', 1);
    expect(map[key(1)], isNull);
    retainDeletionOrigin(map, key(0), 'different', 1);
    retainDeletionOrigin(map, key(0), 'old', 1);
    expect(map[key(0)], '');
  });

  test('joined histories preserve timestamp ties and repeated cuts', () {
    for (final tie in [false, true]) {
      final rows = [for (var i = 0; i < 777; i++) (i, tie ? i % 4 : -i)];
      final order = HistoryOrder<(int, int)>(
        timestamp: (row) => row.$2,
        id: (row) => row.$1.toString(),
      );
      final cuts = [250, 250, 723, 777];
      final expected = <(int, int)>[];
      for (final end in cuts) {
        expected.addAll(rows.getRange(expected.length, end));
        expected.sort((a, b) => a.$2.compareTo(b.$2));
      }
      expect(order.join(rows, cuts), expected);
    }
  });
}
