import 'dart:collection';

import 'package:conest/src/history_index.dart';
import 'package:flutter_test/flutter_test.dart';

class _Rows extends ListBase<String> {
  _Rows(this._length, {this.overrides = const {}});
  final int _length;
  final Map<int, String> overrides;
  int reads = 0;

  @override
  int get length => _length;
  @override
  set length(int value) => throw UnsupportedError('immutable');
  @override
  String operator [](int index) {
    RangeError.checkValidIndex(index, this);
    reads++;
    return overrides[index] ?? 'id-$index';
  }

  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('immutable');
}

void main() {
  test('batch lookup uses one snapshot and never resolves ambiguous IDs', () {
    for (final length in [30, 4096, 131073]) {
      final ids = HistoryIndex<String>((row) => row);
      final rows = _Rows(length, overrides: {10: 'dup', 12: 'dup'});
      const wanted = ['id-20', 'id-2', 'missing'];
      final slots = ids.uniqueOrdinals(rows, wanted, immutable: true);
      expect(slots, {'id-20': 20, 'id-2': 2, 'missing': -1});
      expect(slots!.keys, wanted);
      expect(rows.reads, length);
      expect(ids.uniqueOrdinals(rows, ['dup'], immutable: true), isNull);
      expect(ids.uniqueOrdinals(rows, wanted, immutable: false), isNull);
    }
  });

  test(
    'batch delivery totals inspect only changes and reject stale patches',
    () {
      var probes = 0;
      final totals = HistoryDeliveryCounts<int>(
        pending: (flags) {
          probes++;
          return flags & 1 != 0;
        },
        awaiting: (flags) => flags & 2 != 0,
      );
      final before = List<int>.filled(10000, 3);
      final next = List<int>.of(before)
        ..[127] = 2
        ..[128] = 0
        ..[129] = 1;
      expect(totals.forRows(before, immutable: true).pending, 10000);
      probes = 0;
      totals.replacedMany(before, next, {127: 2, 128: 0, 129: 1});
      expect(totals.forRows(next, immutable: true), (
        pending: 9998,
        awaiting: 9998,
      ));
      expect(totals.forRows(before, immutable: true).awaiting, 10000);
      expect(probes, 6);
      final stale = List<int>.of(next)..[127] = 0;
      totals.replacedMany(before, stale, {127: 2});
      expect(totals.forRows(stale, immutable: true).awaiting, 9997);
      expect(probes, 10006);
    },
  );

  test(
    'large histories warm incrementally and preserve the first duplicate',
    () {
      final index = HistoryIndex<String>((row) => row);
      final rows = _Rows(100000, overrides: {700: 'узел', 99000: 'узел'});
      int find(String id) => index.indexOf(rows, id, immutable: true);
      expect(find('id-1'), 1);
      expect(rows.reads, 2);
      expect(find('узел'), 700);
      expect(rows.reads, 701);
      expect(find('id-99999'), 99999);
      final cold = rows.reads;
      for (var i = 0; i < 100; i++) {
        expect(find('id-99999'), 99999);
        expect(find('узел'), 700);
      }
      expect(rows.reads, cold);
      expect(find('missing'), -1);
      expect(find('узел'), 700);
      index.clear();
      final before = rows.reads;
      expect(find('узел'), 700);
      expect(rows.reads - before, 701);
    },
  );

  test(
    'pure append transfers the prefix once and rollback owns a new table',
    () {
      final index = HistoryIndex<String>((row) => row);
      final before = _Rows(1000);
      final after = _Rows(1001);
      for (var i = 0; i < 2; i++) {
        expect(index.indexOf(before, 'id-1000', immutable: true), -1);
      }
      final warm = before.reads;
      expect(index.indexOf(before, 'not-present', immutable: true), -1);
      expect(before.reads, warm);
      index.appended(before, after);
      expect(index.indexOf(after, 'id-999', immutable: true), 999);
      expect(index.indexOf(after, 'id-1000', immutable: true), 1000);
      expect(after.reads, 1);
      expect(index.indexOf(before, 'id-1000', immutable: true), -1);
      expect(before.reads, greaterThan(warm));
      final edited = _Rows(1001, overrides: {999: 'changed'});
      expect(index.indexOf(edited, 'id-999', immutable: true), -1);
      expect(index.indexOf(edited, 'changed', immutable: true), 999);
    },
  );

  test('a view over caller data always sees replacements and deletions', () {
    final original = List.generate(128, (i) => 'm$i');
    final view = UnmodifiableListView(original);
    final index = HistoryIndex<String>((row) => row);
    int find(String id) => index.indexOf(view, id, immutable: false);
    expect(find('m99'), 99);
    original[1] = 'm99';
    expect(find('m99'), 1);
    original.removeWhere((value) => value == 'm99');
    expect(find('m99'), -1);
    original.add('m99');
    expect(find('m99'), original.length - 1);
  });

  test('distinct misses warm a large source without rescanning the prefix', () {
    final rows = _Rows(100000);
    final index = HistoryIndex<String>((row) => row);
    for (var i = 0; i < 17; i++) {
      expect(index.indexOf(rows, 'absent-$i', immutable: true), -1);
    }
    final reads = rows.reads;
    expect(index.indexOf(rows, 'absent', immutable: true), -1);
    expect(index.indexOf(rows, 'id-75000', immutable: true), 75000);
    expect(rows.reads, reads);
  });

  test(
    'receipt lookup rejects duplicate IDs and transfers immutable ordinals',
    () {
      final ids = HistoryIndex<String>((row) => row);
      final old = _Rows(4096, overrides: {700: 'dup', 4001: 'dup'});
      expect(ids.indexOf(old, 'id-4000', immutable: true), 4000);
      expect(ids.uniqueOrdinal(old, 'id-4000', immutable: true), 4000);
      expect(ids.uniqueOrdinal(old, 'dup', immutable: true), isNull);
      expect(ids.indexOf(old, 'dup', immutable: true), 700);
      final next = _Rows(4096, overrides: old.overrides);
      ids.receipted(old, next);
      expect(ids.uniqueOrdinal(next, 'dup', immutable: true), isNull);
      expect(ids.uniqueOrdinal(next, 'id-3999', immutable: true), 3999);
      expect(ids.uniqueOrdinal(next, 'missing', immutable: true), -1);
      expect(next.reads, 0);
      final appended = _Rows(
        4097,
        overrides: {...old.overrides, 4096: 'id-3999'},
      );
      ids.appended(next, appended);
      expect(ids.uniqueOrdinal(appended, 'id-3999', immutable: true), isNull);
      expect(appended.reads, 1);
      expect(ids.uniqueOrdinal(next, 'id-3999', immutable: true), 3999);
      expect(ids.uniqueOrdinal(next, 'id-3999', immutable: false), isNull);
      expect(
        ids.uniqueOrdinal(_Rows(131073), 'missing', immutable: true),
        isNull,
      );
    },
  );

  test('bounded active histories evict the oldest table', () {
    final index = HistoryIndex<String>((row) => row);
    final histories = List.generate(9, (_) => _Rows(128));
    for (final rows in histories) {
      expect(index.indexOf(rows, 'id-99', immutable: true), 99);
    }
    final afterFirst = histories.first.reads;
    expect(index.indexOf(histories.first, 'id-99', immutable: true), 99);
    expect(histories.first.reads, greaterThan(afterFirst));
  });

  test('refinement requires the same source and all previous terms', () {
    final search = HistoryRefinement();
    final rows = ['a', 'b', 'c'];
    final terms = ['та', '🍉'];
    final hits = [2, 0];
    search.remember(rows, terms, hits);
    terms.clear();
    hits.clear();
    expect(search.candidates(rows, ['🍉', 'карта']), [2, 0]);
    expect(search.candidates(rows, ['карта']), isNull);
    expect(search.candidates([...rows], ['🍉', 'карта']), isNull);
    expect(search.candidates(null, ['🍉', 'карта']), isNull);
    search.remember(rows, ['a'], []);
    expect(search.candidates(rows, ['aa']), isEmpty);
    search.remember(rows, ['a'], List.filled(4097, 0));
    expect(search.candidates(rows, ['aa']), isNull);
  });

  test('delivery totals follow the precise list across edits and resets', () {
    var probes = 0;
    final totals = HistoryDeliveryCounts<int>(
      pending: (flags) {
        probes++;
        return flags & 1 != 0;
      },
      awaiting: (flags) => flags & 2 != 0,
    );
    final original = List<int>.unmodifiable([0, 1, 2, 3, 3]);
    final delivered = List<int>.unmodifiable([0, 1, 2, 0, 0]);
    expect(totals.forRows(original, immutable: true), (
      pending: 3,
      awaiting: 3,
    ));
    for (var poll = 0; poll < 32; poll++) {
      expect(totals.forRows(original, immutable: true).awaiting, 3);
    }
    expect(probes, 5);
    expect(totals.forRows(delivered, immutable: true), (
      pending: 1,
      awaiting: 1,
    ));
    expect(totals.forRows(original, immutable: true).pending, 3);
    expect(probes, 10);
    totals.clear();
    expect(totals.forRows(original, immutable: true).awaiting, 3);
    expect(probes, 15);
    final raw = [3];
    final view = UnmodifiableListView(raw);
    expect(totals.forRows(view, immutable: false).awaiting, 1);
    raw[0] = 0;
    expect(totals.forRows(view, immutable: false).awaiting, 0);
    expect(probes, 17);
  });
}
