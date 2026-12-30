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
    final ties = Platform.environment['CONEST_HISTORY_TIES_NATIVE'];
    if (ties != null) expect(HistoryOrder.hasNativeTies, ties == '1');
    final expected = Platform.environment['CONEST_HISTORY_ORDER_NATIVE'];
    if (expected != null) expect(available, expected == '1');
    final index = _index();
    const item = (stamp: 1, id: 'm', original: 0);
    final rows = List<_Row>.filled(512, item);
    expect(
      index.select(
        rows,
        immutable: true,
        limit: 200,
        distinct: false,
        cachedOnly: true,
      ),
      isNull,
    );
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

  test(
    'short pages use the native order only for a complete eligible page',
    () {
      final active = available && HistoryOrder.hasNativeTies;
      final index = _index();
      List<_Row>? page(List<_Row> rows, {int? before, int? oldest}) =>
          index.select(
            rows,
            immutable: true,
            limit: 51,
            distinct: true,
            before: before,
            oldest: oldest,
          );
      for (final n in [51, 52, 200, 511]) {
        final rows = List<_Row>.unmodifiable(
          List.generate(n, (i) => (stamp: i, id: 'm$i', original: i)),
        );
        expect(page(rows, before: 12), isNull);
        expect(
          index.select(rows, immutable: false, limit: 51, distinct: true),
          isNull,
        );
        expect(
          index.select(rows, immutable: true, limit: 200, distinct: false),
          isNull,
        );
        expect(
          _index(
            enabled: false,
          ).select(rows, immutable: true, limit: 51, distinct: true),
          isNull,
        );
        expect(page(rows), active && n > 51 ? _scan(rows, limit: 51) : isNull);
        if (!active || n <= 51) continue;
        expect(page(rows, before: 12), _scan(rows, limit: 51, before: 12));
        final copy = List<_Row>.unmodifiable(rows);
        expect(page(copy, before: 12), isNull);
        index.receipted(rows, copy);
        expect(page(copy, before: 12), _scan(copy, limit: 51, before: 12));
        expect(
          index.select(
            copy,
            immutable: true,
            limit: 51,
            distinct: true,
            cachedOnly: true,
          ),
          isNull,
        );
        index.clear();
        expect(page(copy, before: 12), isNull);
      }
      final interior = List<_Row>.unmodifiable(
        List.generate(
          128,
          (i) => (
            stamp: i == 0
                ? null
                : i == 127
                ? 3
                : i,
            id: 'm$i',
            original: i,
          ),
        ),
      );
      // Neither endpoint qualifies. The caller must scan for interior rows.
      expect(page(interior, oldest: 10), isNull);
      expect(_scan(interior, oldest: 10, limit: 51), hasLength(51));
    },
  );

  if (HistoryOrder.hasNativeTies) {
    test(
      'short pages retain exact UTF-16 ties, first duplicates and exclusive windows',
      () {
        final index = _index();
        const names = ['é', 'a', '😀', '🙂', '\ue000', 'A', 'я', 'a', '\ud800'];
        final rows = List<_Row>.unmodifiable(
          List.generate(
            477,
            (i) => (
              stamp: i == 0 || i == 476 || i % 17 != 0
                  ? i ~/ names.length
                  : null,
              id: names[i % names.length],
              original: i,
            ),
          ),
        );
        List<_Row>? page(int? floor, [_Row? cursor]) => index.select(
          rows,
          immutable: true,
          limit: 51,
          distinct: true,
          oldest: floor,
          before: cursor?.stamp,
          beforeId: cursor?.id ?? '',
        );
        for (final floor in [21, 31, 1, null]) {
          _Row? cursor;
          for (var pass = 0; pass < 12; pass++) {
            final actual = page(floor, cursor);
            final expected = _scan(
              rows,
              limit: 51,
              oldest: floor,
              before: cursor?.stamp,
              beforeId: cursor?.id ?? '',
            );
            expect(actual, expected);
            if (expected.length < 51) break;
            cursor = expected[49];
          }
        }
        index.clear();
        expect(page(10), _scan(rows, oldest: 10, limit: 51));
        expect(page(0, rows[100]), isNull);
      },
    );

    test('short pages never evict a large history or reuse another source', () {
      final index = _index();
      List<_Row> make(int n) => List<_Row>.unmodifiable(
        List.generate(n, (i) => (stamp: i, id: 'm$i', original: i)),
      );
      List<_Row>? page(List<_Row> rows, {int? before, bool cached = false}) =>
          index.select(
            rows,
            immutable: true,
            limit: 51,
            distinct: true,
            before: before,
            cachedOnly: cached,
          );
      final large = List.generate(8, (i) => make(512 + i));
      for (final rows in large) {
        expect(page(rows), _scan(rows, limit: 51));
      }
      final first = make(98);
      expect(page(first), _scan(first, limit: 51));
      for (var n = 101; n < 135; n++) {
        final rows = make(n);
        expect(page(rows), _scan(rows, limit: 51));
      }
      expect(page(first, before: 21), isNull);
      for (final rows in large) {
        expect(page(rows, cached: true), _scan(rows, limit: 51));
      }
    });
  }

  if (!available) return;

  test(
    'a resolved run reuses duplicate flags across digest and page calls',
    () {
      var reads = 0;
      final rows = List<_Row>.generate(
        512,
        (i) => (
          stamp: i < 6 ? 42 : null,
          id: ['', 'a', 'a', 'b', 'b', 'b'][i % 6],
          original: i,
        ),
      );
      final index = HistoryOrder<_Row>(
        timestamp: (row) => row.stamp,
        id: (row) {
          reads++;
          return row.id;
        },
        enabled: true,
      );
      List<int> read(bool distinct) => index
          .select(rows, immutable: true, limit: 6, distinct: distinct)!
          .map((row) => row.original)
          .toList();
      expect(read(false), [3, 4, 5, 1, 2, 0]);
      if (HistoryOrder.hasNativeTies) expect(reads, 6);
      reads = 0;
      expect(read(false), [3, 4, 5, 1, 2, 0]);
      expect(reads, 0);
      expect(read(true), [3, 1, 0]);
      expect(read(false), [3, 4, 5, 1, 2, 0]);
    },
  );

  test('pure appends carry pages, cursors and unresolved UTF-16 ties', () {
    const ids = ['é', 'a', '😀', '🙂', '\ue000', 'A', 'я', 'z'];
    var rows = List<_Row>.unmodifiable(
      List.generate(
        512,
        (i) => (stamp: i ~/ ids.length, id: ids[i % ids.length], original: i),
      ),
    );
    var reads = 0;
    var names = 0;
    final index = HistoryOrder<_Row>(
      timestamp: (row) {
        reads++;
        return row.stamp;
      },
      id: (row) {
        names++;
        return row.id;
      },
      enabled: true,
    );
    List<_Row>? read({
      List<_Row>? source,
      int? oldest = 16,
      _Row? cursor,
      bool cached = true,
      bool distinct = true,
    }) => index.select(
      source ?? rows,
      immutable: true,
      limit: distinct ? 51 : 200,
      distinct: distinct,
      oldest: oldest,
      before: cursor?.stamp,
      beforeId: cursor?.id ?? '',
      cachedOnly: cached,
    );
    void append(int? at) {
      final next = List<_Row>.unmodifiable([
        ...rows,
        (stamp: at, id: 'm', original: rows.length),
      ]);
      index.appended(rows, next);
      rows = next;
    }

    final initial = rows;
    final first = read(cached: false)!;
    expect(first, _scan(rows, oldest: 16, limit: 51));
    reads = names = 0;
    for (final at in [null, 16, 64, 65]) {
      append(at);
    }
    expect(read(source: initial), isNull);
    expect(read(oldest: 15), isNull);
    expect(read(oldest: null), isNull);
    expect(reads, 0);
    expect(names, 0);
    expect(read(oldest: 64), [rows.last]);
    expect(reads, lessThan(10));
    expect(names, 0);
    // A narrower first selection must not discard the earlier window.
    expect(read(), _scan(rows, oldest: 16, limit: 51));
    expect(read(cursor: first[49])!.first, first.last);
    for (var i = 0; i < 110; i++) {
      append(66 + i);
      reads = 0;
      expect(read()!.first, rows.last);
      expect(reads, lessThan(60));
    }
    const cursor = (stamp: 30, id: '😀', original: 0);
    expect(
      read(cursor: cursor),
      _scan(rows, oldest: 16, limit: 51, before: 30, beforeId: cursor.id),
    );
    expect(
      read(distinct: false),
      _index().select(
        rows,
        immutable: true,
        limit: 200,
        distinct: false,
        oldest: 16,
      ),
    );
    expect(read(oldest: null, cached: false), _scan(rows, limit: 51));
    expect(read(source: initial, cached: false), first);
  });

  test(
    'append promotion misses on new ties, mixed order and bounded overflow',
    () {
      var rows = List<_Row>.unmodifiable(
        List.generate(512, (i) => (stamp: i, id: 'm', original: i)),
      );
      final index = _index();
      List<_Row>? page({bool cached = true}) => index.select(
        rows,
        immutable: true,
        limit: 51,
        distinct: true,
        oldest: 511,
        cachedOnly: cached,
      );
      void append(int? at) {
        final next = List<_Row>.unmodifiable([
          ...rows,
          (stamp: at, id: 'm', original: rows.length),
        ]);
        index.appended(rows, next);
        rows = next;
      }

      void rebuild() {
        expect(page(), isNull);
        expect(page(cached: false), _scan(rows, oldest: 511, limit: 51));
      }

      rebuild();
      append(null);
      append(511);
      expect(page(), isEmpty);
      append(512);
      final first = rows.last;
      expect(page(), [first]);
      append(512);
      rebuild();
      expect(page(), [first]);
      expect(
        index.select(
          rows,
          immutable: true,
          limit: 2,
          distinct: false,
          oldest: 511,
          cachedOnly: true,
        ),
        [first, rows.last],
      );
      append(520);
      append(515);
      rebuild();
      for (var i = 0; i < 51; i++) {
        append(521 + i);
      }
      expect(page(), _scan(rows, oldest: 511, limit: 51));
      for (var i = 0; i < 52; i++) {
        append(572 + i);
      }
      rebuild();
      // List identity matters even when all preceding values compare equal.
      rows = List<_Row>.unmodifiable([...rows]);
      append(624);
      rebuild();
      index.clear();
      append(625);
      rebuild();
    },
  );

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
          limit: 200,
          oldest: 98,
          distinct: false,
          cachedOnly: true,
        ),
        digest,
      );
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
    'cached digests skip the expired prefix and preserve page lookahead',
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
      List<_Row>? digest(
        List<_Row> source,
        int? oldest, {
        bool immutable = true,
      }) => index.select(
        source,
        immutable: immutable,
        oldest: oldest,
        limit: 200,
        distinct: false,
        cachedOnly: true,
      );
      List<_Row> page([_Row? cursor]) => index.select(
        rows,
        immutable: true,
        oldest: 99000,
        before: cursor?.stamp,
        beforeId: cursor?.id ?? '',
        limit: 51,
        distinct: true,
      )!;

      expect(digest(rows, 99798), isNull);
      expect(reads, 0);
      final first = page();
      reads = 0;
      expect(digest(rows, 99798), rows.reversed.take(200));
      expect(reads, 200);
      reads = 0;
      expect(digest(rows, 99997), rows.reversed.take(2));
      expect(reads, 3);
      reads = 0;
      expect(digest(rows, 99999), isEmpty);
      expect(reads, 1);

      // An earlier clock, mutable source or replacement must still scan.
      reads = 0;
      expect(digest(rows, 98999), isNull);
      expect(digest(rows, null), isNull);
      expect(digest(rows, 99798, immutable: false), isNull);
      expect(digest([...rows], 99798), isNull);
      expect(reads, 0);
      expect(page(first[49]).first, first.last);
      expect(reads, 52);
      index.clear();
      reads = 0;
      expect(digest(rows, 99798), isNull);
      expect(reads, 0);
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
