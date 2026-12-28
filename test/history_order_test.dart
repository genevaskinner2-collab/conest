import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/history_order.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Row = ({int? stamp, String id, int original});

HistoryOrder<_Row> _index({bool enabled = true}) => HistoryOrder(
  timestamp: (row) => row.stamp,
  id: (row) => row.id,
  enabled: enabled,
);

List<_Row> _scan(
  List<_Row> rows, {
  int? oldest,
  int? before,
  String beforeId = '',
  required int limit,
}) {
  final tree = SplayTreeSet<_Row>((a, b) {
    final time = b.stamp!.compareTo(a.stamp!);
    return time != 0 ? time : b.id.compareTo(a.id);
  });
  for (final row in rows) {
    final stamp = row.stamp;
    if (stamp == null ||
        (oldest != null && stamp <= oldest) ||
        (before != null &&
            (stamp > before ||
                (stamp == before && row.id.compareTo(beforeId) >= 0)))) {
      continue;
    }
    tree.add(row);
    if (tree.length > limit) tree.remove(tree.last);
  }
  return tree.toList();
}

void main() {
  final available = HistoryOrder.isNative;
  test('M61 history enforces the requested image and rollback boundaries', () {
    final expected = Platform.environment['CONEST_HISTORY_ORDER_NATIVE'];
    if (expected != null) expect(available, expected == '1');
    final index = _index();
    const item = (stamp: 1, id: 'm', original: 0);
    final rows = List<_Row>.filled(512, item);
    expect(
      index.select(rows, immutable: true, limit: 1, distinct: true),
      available ? [item] : isNull,
    );
    expect(
      _index(
        enabled: false,
      ).select(rows, immutable: true, limit: 1, distinct: true),
      isNull,
    );
    expect(
      index.select(rows, immutable: false, limit: 1, distinct: true),
      isNull,
    );
    for (final length in [0, 511, 100001]) {
      expect(
        index.select(
          List.filled(length, item),
          immutable: true,
          limit: 1,
          distinct: true,
        ),
        isNull,
      );
    }
  });

  if (!available) return;

  test(
    'digest overflow keeps duplicate ids up to the exact 200-row cutoff',
    () {
      final rows = List<_Row>.generate(4096, (i) {
        final rank = (i * 7919) % 4096;
        return (
          stamp: rank == 201
              ? null
              : rank <= 200
              ? 99
              : 98,
          id: rank <= 200 ? 'm-${rank ~/ 2}' : 'expired',
          original: i,
        );
      });
      final recent = rows.where((row) => row.stamp == 99).toList()
        ..sort((a, b) {
          final byId = b.id.compareTo(a.id);
          return byId != 0 ? byId : a.original.compareTo(b.original);
        });
      expect(recent, hasLength(201));
      final index = _index();
      final digest = index.select(
        rows,
        immutable: true,
        limit: 200,
        oldest: 98,
        distinct: false,
      )!;
      expect(digest, recent.take(200));
      expect(digest.map((r) => r.id).toSet().length, lessThan(200));
      expect(
        index.select(
          rows,
          immutable: true,
          limit: 51,
          distinct: true,
          oldest: 98,
        ),
        _scan(rows, oldest: 98, limit: 51),
      );
    },
  );

  test(
    'UTF-16 ties keep the first duplicate for pages and both before digest truncation',
    () {
      final ids = ['é', 'a', '😀', '🙂', '\ue000', 'A', 'я', 'a', '\ud800'];
      final rows = List<_Row>.generate(
        512,
        (i) => (
          stamp: i < ids.length ? 7 : null,
          id: i < ids.length ? ids[i] : 'excluded',
          original: i,
        ),
      );
      final index = _index();
      final expected = _scan(rows, limit: 200);
      final page = index.select(
        rows,
        immutable: true,
        limit: 200,
        distinct: true,
      )!;
      expect(page, expected);
      expect(page.singleWhere((r) => r.id == 'a').original, 1);
      final digest = index.select(
        rows,
        immutable: true,
        limit: 200,
        distinct: false,
      )!;
      expect(digest.map((r) => r.id), [...ids]..sort((a, b) => b.compareTo(a)));
      for (final cursor in ['', ...ids]) {
        expect(
          index.select(
            rows,
            immutable: true,
            limit: 3,
            distinct: true,
            before: 7,
            beforeId: cursor,
          ),
          _scan(rows, limit: 3, before: 7, beforeId: cursor),
        );
      }
      expect(
        index.select(
          rows,
          immutable: true,
          limit: 1,
          distinct: true,
          oldest: 7,
        ),
        isEmpty,
      );
      final empty = List<_Row>.filled(512, (id: '', original: 0, stamp: null));
      expect(
        index.select(empty, immutable: true, limit: 1, distinct: true),
        isEmpty,
      );
    },
  );

  test(
    'a sparse digest cannot truncate a later wider page or a rewound clock',
    () {
      final rows = List<_Row>.generate(
        4096,
        (i) => (stamp: i ~/ 4, id: ['a', 'я', '😀', '🙂'][i % 4], original: i),
      );
      var names = 0;
      final index = HistoryOrder<_Row>(
        timestamp: (row) => row.stamp,
        id: (row) {
          names++;
          return row.id;
        },
        enabled: true,
      );
      final recent = index.select(
        rows,
        immutable: true,
        limit: 200,
        distinct: false,
        oldest: 1015,
      );
      expect(recent, _scan(rows, oldest: 1015, limit: 200));
      expect(recent, hasLength(32));
      expect(
        index.select(
          rows,
          immutable: true,
          limit: 51,
          distinct: true,
          oldest: 1000,
        ),
        _scan(rows, oldest: 1000, limit: 51),
      );
      names = 0;
      // A cold seek into a distant tie must leave unrelated ids untouched.
      final page = index.select(
        rows,
        immutable: true,
        limit: 3,
        distinct: true,
        before: 133,
        beforeId: '😀',
      );
      expect(page, _scan(rows, before: 133, beforeId: '😀', limit: 3));
      expect(names, lessThan(64));
      expect(
        index.select(
          rows,
          immutable: true,
          limit: 51,
          distinct: true,
          oldest: 1022,
        ),
        _scan(rows, oldest: 1022, limit: 51),
      );
    },
  );

  test('paged cursor and time windows agree with the original tree', () {
    final random = Random(61228);
    final rows = List<_Row>.generate(
      4096,
      (i) => (
        stamp: i % 17 == 0 ? null : random.nextInt(257) - 128,
        id: 'row-${i % 81}',
        original: i,
      ),
    );
    final index = _index();
    int? before;
    var beforeId = '';
    for (var i = 0; i < 80; i++) {
      final oldest = i.isEven ? -120 : null;
      final limit = 1 + random.nextInt(100);
      final expected = _scan(
        rows,
        oldest: oldest,
        before: before,
        beforeId: beforeId,
        limit: limit,
      );
      final result = index.select(
        rows,
        immutable: true,
        distinct: true,
        oldest: oldest,
        before: before,
        beforeId: beforeId,
        limit: limit,
      )!;
      expect(result, expected);
      before = result.lastOrNull?.stamp;
      beforeId = result.lastOrNull?.id ?? '';
    }
  });

  test('lookahead is a verified hint and long duplicate runs are skipped', () {
    const repeats = 8192;
    final rows = List<_Row>.generate(
      repeats + 256,
      (i) => (stamp: i < repeats ? 300 : i - repeats, id: 'm', original: i),
    );
    var reads = 0;
    final index = HistoryOrder<_Row>(
      timestamp: (row) {
        reads++;
        return row.stamp;
      },
      id: (row) => row.id,
      enabled: true,
    );
    List<_Row> read({int? before, String key = ''}) => index.select(
      rows,
      immutable: true,
      limit: 51,
      distinct: true,
      before: before,
      beforeId: key,
    )!;
    final first = read();
    expect(first, _scan(rows, limit: 51));
    expect(first.first.original, 0);
    reads = 0;
    expect(read(), first);
    expect(reads, lessThan(72));

    final cursor = first[49];
    reads = 0;
    final next = read(before: cursor.stamp, key: cursor.id);
    expect(reads, 52);
    expect(next.first, first.last);
    expect(
      next,
      _scan(rows, limit: 51, before: cursor.stamp, beforeId: cursor.id),
    );
    // Another reader or a byte-limited page can move the cursor back.
    expect(read(before: cursor.stamp, key: 'z').first, cursor);
    expect(read(before: first[3].stamp, key: 'm').first, first[4]);
    expect(read(before: cursor.stamp, key: cursor.id), next);
  });

  test(
    'warm selection probes only the cursor and live slice, edits reindex',
    () {
      final rows = List<_Row>.generate(
        100000,
        (i) => (stamp: i, id: 'm', original: i),
      );
      var reads = 0;
      final index = HistoryOrder<_Row>(
        timestamp: (row) {
          reads++;
          return row.stamp;
        },
        id: (row) => row.id,
        enabled: true,
      );
      List<_Row> select(List<_Row> list) => index.select(
        list,
        immutable: true,
        before: 90,
        oldest: 80,
        limit: 51,
        distinct: true,
      )!;
      expect(select(rows).map((r) => r.stamp), [
        89,
        88,
        87,
        86,
        85,
        84,
        83,
        82,
        81,
      ]);
      reads = 0;
      expect(select(rows), hasLength(9));
      expect(reads, lessThan(32));
      final replaced = [...rows];
      replaced[89] = (stamp: null, id: 'deleted', original: 89);
      expect(select(replaced).first.stamp, 88);
      expect(reads, greaterThan(100000));
      reads = 0;
      expect(select(rows).first.stamp, 89);
      expect(reads, lessThan(32));
      index.clear();
      select(rows);
      expect(reads, greaterThan(100000));
    },
  );
}
