import 'dart:io';
import 'dart:math';

import 'package:conest/src/sync/accounting.dart';
import 'package:conest/src/sync/quota.dart';
import 'package:conest/src/sync/history_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const owner = 'bound-owner';
  Object quota(int day, List<List<Object>> rows) => [1, owner, day, rows];
  Map<String, Object> normalizeQuota(Object? raw) {
    final record = raw as List;
    return {
      'day': record[2],
      for (final row in record[3] as List)
        (row as List)[0] as String: row.sublist(1),
    };
  }

  Object journal(Map<String, List<int>> peers) => [1, owner, peers];

  test(
    'checkpoint reconciliation selects the explicitly requested backend',
    () {
      final mode = Platform.environment['CONEST_ACCOUNTING_NATIVE'];
      if (mode != null) expect(NativeAccounting.available, mode == '1');
      final recovery =
          Platform.environment['CONEST_ACCOUNTING_RECOVERY_NATIVE'];
      if (recovery != null) {
        expect(NativeAccounting.supportsRecovery, recovery == '1');
      }
    },
  );

  test('quota merge keeps unsigned peer fingerprints and every direction', () {
    final fingerprints = [
      '0' * 64,
      'f' * 64,
      '8${'0' * 63}',
      '7${'f' * 63}',
      List.generate(64, (i) => (i % 16).toRadixString(16)).join(),
    ];
    final a = quota(1, [
      for (final peer in fingerprints) [peer, 1, 2, 3, 4],
    ]);
    final b = quota(1, [
      for (final peer in fingerprints) [peer, 4, 3, 2, 1],
    ]);
    final merged = normalizeQuota(SyncQuota.reconcile(owner, a, b));
    expect(merged, {
      'day': 1,
      for (final peer in fingerprints) peer: [4, 3, 3, 4],
    });
  });

  test(
    'quota reconciliation is idempotent and symmetric for bounded samples',
    () {
      final random = Random(73331);
      final peers = List.generate(
        32,
        (i) => i.toRadixString(16).padLeft(64, 'f'),
      );
      for (var sample = 0; sample < 160; sample++) {
        Object make() => quota(100 + random.nextInt(3), [
          for (final peer in peers)
            if (random.nextBool())
              [peer, for (var j = 0; j < 4; j++) random.nextInt(1 << 20)],
        ]);
        final a = make();
        final b = make();
        final ab = SyncQuota.reconcile(owner, a, b);
        final ba = SyncQuota.reconcile(owner, b, a);
        expect(
          normalizeQuota(ab),
          normalizeQuota(ba),
          reason: 'sample $sample',
        );
        expect(
          normalizeQuota(SyncQuota.reconcile(owner, ab, ab)),
          normalizeQuota(ab),
        );
        expect(
          normalizeQuota(SyncQuota.reconcile(owner, a, a)),
          normalizeQuota(a),
        );
        expect(SyncQuota(owner, ab).locked, isFalse);
        final day = ((a as List)[2] as int).compareTo((b as List)[2] as int);
        if (day != 0) {
          expect(normalizeQuota(ab), normalizeQuota(day > 0 ? a : b));
        }
      }
    },
  );

  test(
    'service reconciliation preserves Unicode identities and boundary stamps',
    () {
      final peers = ['simple', '😀' * 85, 'я' * 170];
      const maxStamp = 8640000000000000000;
      final a = journal({
        for (final peer in peers) peer: [0, 0, maxStamp],
      });
      final b = journal({
        for (final peer in peers) peer: [0, 1, 1, maxStamp],
      });
      expect((HistoryService.reconcile(owner, a, b) as List)[2], {
        for (final peer in peers) peer: [0, 0, 1, 1, maxStamp],
      });
    },
  );

  test(
    'service union is idempotent and symmetric including repeated charges',
    () {
      final random = Random(73332);
      final peers = List.generate(32, (i) => 'peer-$i');
      for (var sample = 0; sample < 100; sample++) {
        Object make() => journal({
          for (final peer in peers)
            if (random.nextBool())
              peer: List.generate(random.nextInt(15), (_) => random.nextInt(20))
                ..sort(),
        });
        final a = make();
        final b = make();
        final ab = HistoryService.reconcile(owner, a, b) as List;
        final ba = HistoryService.reconcile(owner, b, a) as List;
        expect(ab[2], ba[2], reason: 'sample $sample');
        expect(HistoryService.reconcile(owner, ab, ab), ab);
        expect(HistoryService.reconcile(owner, a, a), a);
      }
    },
  );

  test(
    'malformed bounds and foreign ownership close instead of freshening',
    () {
      final peer = 'a' * 64;
      final valid = quota(1, [
        [peer, 1, 2, 3, 4],
      ]);
      for (final bad in [
        false,
        [1, 'foreign', 1, []],
        [1, owner, -1, []],
        [1, owner, 100000001, []],
        [1, owner, 1.0, []],
        quota(1, [
          [peer, -1, 0, 0, 0],
        ]),
        quota(1, [
          [peer, 0, 0, 0, 0],
          [peer, 0, 0, 0, 0],
        ]),
        quota(1, [
          [peer, 257 << 20, 0, 0, 0],
        ]),
      ]) {
        expect(SyncQuota.reconcile(owner, valid, bad), isFalse);
        expect(SyncQuota.reconcile(owner, bad, null), isFalse);
      }
      final good = journal({
        'peer': [1, 1, 2],
      });
      for (final bad in [
        false,
        [1, 'foreign', {}],
        journal({
          '': [1],
        }),
        journal({
          'x' * 171: [1],
        }),
        journal({
          'peer': [2, 1],
        }),
        journal({
          'peer': [-1],
        }),
        journal({'peer': List.filled(301, 1)}),
        journal({
          for (var i = 0; i < 33; i++) '$i': [1],
        }),
      ]) {
        expect(HistoryService.reconcile(owner, good, bad), isFalse);
        expect(HistoryService.reconcile(owner, bad, null), isFalse);
      }
    },
  );
}
