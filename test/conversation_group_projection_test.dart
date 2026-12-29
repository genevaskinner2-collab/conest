import 'dart:io';

import 'package:conest/src/conversation_group_projection.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'signed order wins, and a live claim is bounded by verified history',
    () {
      final native = Platform.environment['CONEST_GROUP_PROJECTION_NATIVE'];
      if (native != null) expect(nativeGroupProjectionAvailable, native == '1');
      LiveGroupAction decide(
        int? claim, {
        bool known = false,
        bool placed = false,
        int latest = 8,
      }) => planLiveGroupCopy(
        version: 1,
        currentVersion: 2,
        verifiedLamport: latest,
        claim: claim,
        known: known,
        hasOrder: placed,
      );
      expect(decide(null), LiveGroupAction.append);
      expect(decide(1032), LiveGroupAction.appendOrdered);
      expect(decide(1033), LiveGroupAction.append);
      expect(decide(1032, known: true), LiveGroupAction.attachOrder);
      expect(decide(1033, known: true), LiveGroupAction.acknowledge);
      expect(
        decide(1032, known: true, placed: true),
        LiveGroupAction.acknowledge,
      );
      expect(
        decide(0x7fffffffffffffff, latest: 0x7ffffffffffffffe),
        LiveGroupAction.appendOrdered,
      );
    },
  );

  test('a collision, a tombstone or a future epoch cannot publish', () {
    LiveGroupAction decide({
      bool conflict = false,
      bool deleted = false,
      int version = 2,
    }) => planLiveGroupCopy(
      version: version,
      currentVersion: 2,
      verifiedLamport: 0,
      conflict: conflict,
      deleted: deleted,
    );
    expect(decide(conflict: true), LiveGroupAction.reject);
    expect(decide(deleted: true), LiveGroupAction.reject);
    expect(decide(version: 3), LiveGroupAction.reject);
    expect(decide(version: -1), LiveGroupAction.reject);
  });

  test(
    'immutable appends reuse maxima and rollback restores the old bound',
    () {
      var visits = 0;
      final positions = VerifiedGroupOrder<int>((row) {
        visits++;
        return row;
      });
      final first = List<int>.unmodifiable([1, 9, 3]);
      final later = List<int>.unmodifiable([...first, 0]);
      final removed = List<int>.unmodifiable([1, 3, 0, 4]);
      expect(positions.latest(first, immutable: true), 9);
      positions.upserted(first, later, -1);
      expect(positions.latest(later, immutable: true), 9);
      expect(visits, 4);
      positions.upserted(later, removed, 1);
      expect(positions.latest(removed, immutable: true), 4);
      expect(positions.latest(first, immutable: true), 9);
      final mutable = [1, 9, 3];
      expect(positions.latest(mutable, immutable: false), 9);
      mutable[1] = 2;
      expect(positions.latest(mutable, immutable: false), 3);
    },
  );
}
