import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/sync/history_service.dart';
import 'package:conest/src/models.dart' show VaultSnapshot;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 12, 27, 23, 45);
  test('service selects the requested implementation', () {
    final mode = Platform.environment['CONEST_SERVICE_NATIVE'];
    if (mode != null) expect(HistoryService.isNative, mode == '1');
  });
  test('vault serialization cannot change a captured page debit', () {
    final meter = HistoryService('owner', null);
    expect(meter.offer('a', start, 1, 1)!.take(), isTrue);
    final captured = meter.snapshot;
    final vault = VaultSnapshot.empty().copyWith(historyService: captured);
    final record = vault.toJson()['historyServiceV1'] as List;
    final rows = record[2] as Map;
    expect(() => (rows['a'] as List).clear(), throwsUnsupportedError);
    expect(() => rows.clear(), throwsUnsupportedError);
    expect(() => record[1] = 'other', throwsUnsupportedError);
    expect(meter.snapshot, same(captured));
    final saved = VaultSnapshot.fromJson(jsonDecode(jsonEncode(vault.toJson())));
    final reopened = HistoryService('owner', saved.historyService);
    expect(reopened.offer('a', start, 1, 1)!.take(), isFalse);
  });

  test('a page offered inside a write waits for its own revision', () async {
    final meter = HistoryService('owner', null);
    final offer = meter.offer('a', start, 300, 3)!;
    expect(offer.take(), isTrue);
    var overlapped = false;
    var writes = 0;
    late Future<bool> queued;
    final first = meter.ensure(() async {
      final revision = meter.version;
      var inCallback = true;
      expect(offer.take(), isTrue);
      queued = meter.ensure(() async {
        writes++;
        overlapped = inCallback;
        meter.saved(meter.version);
      });
      inCallback = false;
      meter.saved(revision);
    });
    expect(await first, isTrue);
    expect(await queued, isTrue);
    expect(overlapped, isFalse);
    expect(writes, 1);
    expect(meter.dirty, isFalse);
    expect(meter.count('a'), 2);
  });

  test('partial bursts, independent siblings and exact sliding expiry', () {
    final meter = HistoryService('owner', null);
    final first = meter.offer('a', start, 3, 32)!;
    expect(first.take(), isTrue);
    expect(first.take(), isTrue);
    final next = meter.offer(
      'a',
      start.add(const Duration(minutes: 20)),
      3,
      2,
    )!;
    expect(first.take(), isFalse);
    expect(next.take(), isTrue);
    expect(next.take(), isFalse);
    expect(next.retrySeconds, 2400);
    expect(meter.offer('a', start, 3, 1)!.take(), isFalse);
    expect(meter.offer('b', start, 3, 1)!.take(), isTrue);
    final snapshot = VaultSnapshot.empty().copyWith(
      historyService: meter.snapshot,
    );
    final reopened = VaultSnapshot.fromJson(
      jsonDecode(jsonEncode(snapshot.toJson())),
    );
    final replay = HistoryService('owner', reopened.historyService);
    final last = start.add(const Duration(hours: 1));
    expect(
      replay
          .offer('a', last.subtract(const Duration(microseconds: 1)), 3, 1)!
          .take(),
      isFalse,
    );
    final due = replay.offer('a', last, 3, 3)!;
    expect(due.retrySeconds, 1200);
    expect(due.take(), isTrue);
    expect(due.take(), isTrue);
    expect(due.take(), isFalse);
    expect(replay.count('a'), 3);
    expect(replay.count('b'), 1);
    expect(reopened.copyWith(clearIdentity: true).historyService, isNull);
  });
  for (final peers in [1, 32]) {
    for (final limit in [0, 1]) {
      test('unspent future offer preserves $peers journal rows at limit $limit', () {
        final meter = HistoryService('owner', null);
        for (var i = 0; i < peers; i++) {
          expect(meter.offer('p$i', start, 1, 1)!.take(), isTrue);
        }
        final saved = meter.snapshot;
        meter.saved(meter.version);
        final forward = start.add(const Duration(hours: 2));
        final later = meter.offer(peers == 1 ? 'p0' : 'other', forward, limit, 1)!;
        expect(later.available, limit == 1);
        expect(meter.snapshot, same(saved));
        expect(meter.dirty, isFalse);
        final reopened = HistoryService('owner', meter.snapshot);
        for (final store in [meter, reopened]) {
          for (var i = 0; i < peers; i++) {
            expect(store.count('p$i'), 1);
            expect(store.offer('p$i', start, 1, 1)!.take(), isFalse);
          }
        }
      });
    }
  }

  test('a new history peer retires just one expired row on first use', () {
    final meter = HistoryService('owner', null);
    for (var i = 0; i < 32; i++) {
      expect(meter.offer('p$i', start, 1, 1)!.take(), isTrue);
    }
    final later = start.add(const Duration(hours: 1));
    final waiting = meter.offer('other', later, 2, 2)!;
    final renewed = meter.offer('p0', later, 1, 1)!;
    expect(renewed.take(), isTrue);
    expect(waiting.take(), isTrue);
    expect(waiting.take(), isTrue);
    expect(meter.count('other'), 2);
    expect(meter.count('p0'), 1);
    expect(meter.count('p1'), 0);
    expect(meter.count('p2'), 1);
    expect((meter.snapshot![2] as Map), hasLength(32));
    expect(meter.offer('p2', start, 1, 1)!.take(), isFalse);
  });

  test('rollback never shortens a debit and snapshots own their lists', () {
    final meter = HistoryService('owner', null);
    expect(meter.offer('a', start, 2, 1)!.take(), isTrue);
    final record = meter.snapshot;
    final back = start.subtract(const Duration(minutes: 30));
    expect(meter.offer('a', back, 2, 1)!.take(), isTrue);
    expect(HistoryService('owner', record).count('a'), 1);
    final reopened = HistoryService('owner', meter.snapshot);
    final held = reopened.offer(
      'a',
      start.add(const Duration(minutes: 30)),
      2,
      1,
    )!;
    expect(held.take(), isFalse);
    expect(held.retrySeconds, 1800);
  });
  test(
    'zero and malformed limits, corrupt journals and cross-owner restores',
    () {
      final meter = HistoryService('o', null);
      expect(meter.offer('a', start, 0, 1)!.take(), isFalse);
      expect(meter.offer('a', start, 301, 1), isNull);
      expect(meter.offer('a', start, 300, 33), isNull);
      for (final damaged in [
        false,
        [1.0, 'o', {}],
        [1, 'other', {}],
        [
          1,
          'o',
          {
            'a': [12, 11],
          },
        ],
        [
          1,
          'o',
          {'a': List.filled(301, 2)},
        ],
        [
          1,
          'o',
          {
            'a': [-1],
          },
        ],
      ]) {
        expect(HistoryService('o', damaged).offer('a', start, 300, 1), isNull);
      }
      for (var i = 0; i < 32; i++) {
        expect(meter.offer('p$i', start, 300, 1)!.take(), isTrue);
      }
      expect(meter.offer('overflow', start, 300, 1), isNull);
      expect(
        meter
            .offer('overflow', start.add(const Duration(hours: 1)), 300, 1)!
            .take(),
        isTrue,
      );
    },
  );
  test('a covering commit never acknowledges a later reservation', () async {
    final meter = HistoryService('owner', null);
    final offer = meter.offer('a', start, 10, 4)!;
    final writes = <Completer<void>>[];
    final secondStarted = Completer<void>();
    Future<void> persist() async {
      final revision = meter.version;
      final done = Completer<void>();
      writes.add(done);
      if (writes.length == 2) secondStarted.complete();
      await done.future;
      meter.saved(revision);
    }

    expect(offer.take(), isTrue);
    final first = meter.ensure(persist);
    expect(offer.take(), isTrue);
    final second = meter.ensure(persist);
    expect(writes, hasLength(1));
    writes.first.complete();
    expect(await first, isTrue);
    expect(meter.dirty, isTrue);
    // Independent waiters on the first write can resume in either order.
    await secondStarted.future;
    expect(writes, hasLength(2));
    writes.last.completeError(StateError('disk full'));
    expect(await second, isFalse);
    expect(meter.dirty, isTrue);
    final retry = meter.ensure(persist);
    expect(writes, hasLength(3));
    writes.last.complete();
    expect(await retry, isTrue);
    expect(meter.dirty, isFalse);
    expect(offer.take(), isTrue);
    final late = meter.ensure(persist);
    meter.close();
    writes.last.complete();
    expect(await late, isFalse);
    expect(offer.take(), isFalse);
  });
}
