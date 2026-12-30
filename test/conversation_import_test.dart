import 'dart:io';

import 'package:conest/src/conversation_import.dart';
import 'package:conest/src/conversation_mutation.dart';
import 'package:flutter_test/flutter_test.dart';

DateTime _at(int stamp) =>
    DateTime.fromMicrosecondsSinceEpoch(stamp, isUtc: true);

final class _Row {
  _Row(
    this.id,
    int stamp, {
    this.outbound = false,
    this.visible = true,
    bool local = false,
  }) : arrival = local ? _at(stamp).toLocal() : _at(stamp);
  final String id;
  final DateTime arrival;
  final bool outbound;
  final bool visible;
}

DateTime? _mark(
  List<_Row> rows,
  List<_Row> page,
  Object owner, {
  HistoryImport<_Row>? batch,
  DateTime? read,
  void Function(_Row)? visit,
}) => HistoryImport.mark<_Row>(
  rows,
  page,
  owner: owner,
  appended: batch,
  read: read,
  arrival: (r) => r.arrival,
  id: (r) => r.id,
  visible: (r) => r.visible,
  outbound: (r) {
    visit?.call(r);
    return r.outbound;
  },
);

void main() {
  group('linked history import', () {
    test(
      'a later page preserves the first unread timestamp beyond the first page',
      () {
        final expected =
            Platform.environment['CONEST_CONVERSATION_IMPORT_NATIVE'];
        if (expected != null) {
          expect(nativeHistoryImportAvailable, expected == '1');
        }
        final owner = Object();
        final initial = List<_Row>.unmodifiable([
          for (var i = 0; i < 2048; i++) _Row('prior-$i', 25, outbound: true),
          _Row('deleted', 12, visible: false),
          _Row('local arrival', 100, local: true),
          _Row('tied arrival', 100),
        ]);
        final first = [_Row('a', 20), _Row('b', 40)];
        final append = HistoryImport(
          initial,
          first,
          immutable: true,
          owner: owner,
        );
        final read = _mark(append.rows, first, owner, batch: append);
        expect(read, same(first.last.arrival));
        final later = [_Row('c', 130), _Row('d', 80)];
        final next = HistoryImport(
          append.rows,
          later,
          immutable: true,
          owner: owner,
          previous: append,
        );
        final mark = _mark(
          next.rows,
          later,
          owner,
          batch: next,
          read: read,
          visit: (_) => fail('walked the same immutable prefix twice'),
        );
        expect(mark?.microsecondsSinceEpoch, 99);
        expect(mark?.isUtc, isFalse);
        final finalPage = [_Row('e', 200), _Row('f', 150)];
        final last = HistoryImport(
          next.rows,
          finalPage,
          immutable: true,
          owner: owner,
          previous: next,
        );
        expect(
          _mark(
            last.rows,
            finalPage,
            owner,
            batch: last,
            read: mark,
            visit: (_) => fail('scanned a completed boundary'),
          ),
          isNull,
        );
        expect(initial.length, 2051);
        expect(append.rows.last, same(first.last));
      },
    );

    test(
      'no cached boundary survives a changed mark, page, owner or history',
      () {
        final owner = Object();
        final initial = [_Row('oldest', 10), _Row('unread', 40)];
        final first = [_Row('first', 20)];
        final append = HistoryImport(
          initial,
          first,
          immutable: true,
          owner: owner,
        );
        expect(
          _mark(append.rows, first, owner, batch: append, read: _at(15)),
          _at(20),
        );
        final page = [_Row('next', 80)];
        final next = HistoryImport(
          append.rows,
          page,
          immutable: true,
          owner: owner,
          previous: append,
        );
        for (final change in ['read', 'page', 'owner', 'history', 'item']) {
          var visits = 0;
          final rows = change == 'history'
              ? [_Row('inserted', 23), ...next.rows]
              : next.rows;
          final incoming = change == 'page' ? List.of(page) : page;
          if (change == 'item') incoming[0] = _Row('substitution', 81);
          final mark = _mark(
            rows,
            incoming,
            change == 'owner' ? Object() : owner,
            batch: next,
            read: _at(change == 'read' ? 8 : 20),
            visit: (_) => visits++,
          );
          expect(visits, greaterThan(0), reason: change);
          expect(
            mark,
            _at(
              change == 'read'
                  ? 9
                  : change == 'history'
                  ? 22
                  : 39,
            ),
            reason: change,
          );
        }
      },
    );

    test('an absent cold scan cannot certify an empty unread prefix', () {
      final owner = Object();
      final page = [_Row('earlier', 1)];
      final append = HistoryImport(
        [_Row('local', 40)],
        page,
        immutable: true,
        owner: owner,
      );
      expect(
        _mark(append.rows, page, owner, batch: append, read: _at(20)),
        isNull,
      );
      final incoming = [_Row('later', 70)];
      final next = HistoryImport(
        append.rows,
        incoming,
        immutable: true,
        owner: owner,
        previous: append,
      );
      expect(
        _mark(next.rows, incoming, owner, batch: next, read: _at(20)),
        _at(39),
      );
    });

    test('mixed rows exclude every imported ID and preserve edge ties', () {
      final owner = Object();
      final page = [
        for (var i = 0; i < 513; i++) _Row('import-$i', i),
        _Row('duplicate', 900, local: true),
        _Row('new', 900),
      ];
      final rows = [
        _Row('duplicate', 1),
        _Row('duplicate', 2),
        _Row('hidden', 3, visible: false),
        _Row('sent', 4, outbound: true),
        ...page,
      ];
      expect(_mark(rows, page, owner), same(page[513].arrival));
      expect(_mark([...rows, _Row('incoming', 55)], page, owner), _at(54));
      const end = 8640000000000000000;
      expect(_mark([_Row('first', -end)], page, owner), isNull);
      expect(_mark(rows, [_Row('last', end)], owner, read: _at(900)), _at(end));
      expect(_mark(rows, [], owner), isNull);
    });

    test(
      'appending pages detaches transferred buffers and preserves siblings',
      () {
        for (final n in [0, 1, 63, 64, 128, 130, 512]) {
          final initial = List.generate(n, (i) => i);
          var rows = List<int>.unmodifiable(initial);
          final expected = List<int>.of(initial);
          for (final count in [1, 2, 125, 128, 129, 257, 511, 512, 1025]) {
            final held = rows;
            final incoming = List.generate(count, (i) => i + expected.length);
            rows = HistoryChange.appendBatch(held, incoming, immutable: true);
            final branch = HistoryChange.appendBatch(held, [
              -1,
            ], immutable: true);
            expect(branch, [...expected, -1]);
            expect(held, expected);
            expected.addAll(incoming);
            incoming.fillRange(0, count, -1);
            expect(rows, expected);
            expect(() => rows[0] = -1, throwsUnsupportedError);
            expect(
              HistoryChange.replaceOrdinal(rows, rows.length - 1, -1).last,
              -1,
            );
            expect(rows.last, expected.last);
          }
          final mutable = HistoryChange.appendBatch(initial, [
            n,
          ], immutable: false);
          initial.clear();
          expect(mutable, List.generate(n + 1, (i) => i));
        }
      },
    );
  });
}
