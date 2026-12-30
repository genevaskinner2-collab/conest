import 'dart:io';

import 'package:conest/src/conversation_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Row {
  _Row(this.stamp, {this.order, this.hidden = false, this.outbound = false});

  final int stamp;
  final int? order;
  final bool hidden;
  final bool outbound;
}

NotificationFact _facts(_Row row) => (
  created: row.stamp,
  lamport: row.order,
  visible: !row.hidden,
  outbound: row.outbound,
);

void main() {
  group('notification window', () {
    test('a proven append and a receipt reuse the exact immutable prefix', () {
      final expected =
          Platform.environment['CONEST_NOTIFICATION_WINDOW_NATIVE'];
      if (expected != null) {
        expect(nativeNotificationWindowAvailable, expected == '1');
      }
      final index = NotificationTailIndex();
      final initial = List<_Row>.unmodifiable([
        for (var i = 0; i < 2048; i++) _Row(i),
        _Row(5000, hidden: true),
        _Row(9000, outbound: true),
      ]);
      var visits = 0;
      NotificationFact collect(_Row row) {
        visits++;
        return _facts(row);
      }

      final preview = notificationTail(initial, collect, index: index);
      final available = Platform.environment['CONEST_NOTIFICATION_NATIVE'];
      if (available != null) expect(preview != null, available == '1');
      if (preview == null) {
        expect(visits, 0);
        return;
      }
      expect(visits, initial.length);
      expect(preview.through, same(initial[2048]));
      expect(preview.rows, initial.sublist(2043, 2048));
      final next = List<_Row>.unmodifiable([...initial, _Row(3000)]);
      index.appended(initial, next);
      final silent = List<_Row>.unmodifiable([...next, _Row(4000)]);
      index.appended(next, silent);
      final result = notificationTail(silent, collect, index: index)!;
      expect(visits, initial.length + 2);
      expect(result.through, same(initial[2048]));
      expect(result.rows, [
        ...initial.sublist(2045, 2048),
        next.last,
        silent.last,
      ]);
      final updated = List.of(silent);
      updated[2048] = _Row(5000, hidden: true);
      updated.last = _Row(4000);
      final receipt = List<_Row>.unmodifiable(updated);
      index.receipted(silent, receipt);
      final fresh = notificationTail(receipt, collect, index: index)!;
      expect(fresh.through, same(receipt[2048]));
      expect(fresh.rows.last, same(receipt.last));
      expect(result.rows.last, same(silent.last));
      expect(notificationTail(initial, collect, index: index), isNotNull);
      expect(visits, initial.length + 2);
    });

    test('an unresolved tie can retire after a later page or a branch', () {
      final index = NotificationTailIndex();
      final tied = List<_Row>.unmodifiable([
        for (var i = 0; i < 512; i++) _Row(800 - i, order: 0),
        for (var i = 1; i <= 4; i++) _Row(40 - i, order: i),
      ]);
      expect(notificationTail(tied, _facts, index: index, group: true), isNull);
      final branch = List<_Row>.unmodifiable([...tied, _Row(901, order: 2)]);
      index.appended(tied, branch);
      expect(
        notificationTail(branch, _facts, index: index, group: true),
        isNull,
      );
      final next = List<_Row>.unmodifiable([...tied, _Row(22, order: 5)]);
      index.appended(tied, next);
      var visits = 0;
      final preview = notificationTail(
        next,
        (row) {
          visits++;
          return _facts(row);
        },
        index: index,
        group: true,
      );
      if (!nativeNotificationWindowAvailable) {
        expect(preview, isNull);
        return;
      }
      expect(visits, 1);
      expect(preview!.through, same(tied.first));
      expect(preview.rows, next.sublist(512));
      expect(notificationTail(next, _facts, group: true)!.rows, preview.rows);
      expect(notificationTail(tied, _facts, index: index, group: true), isNull);
    });

    test('a mixed journal remains with the complete timeline comparator', () {
      final index = NotificationTailIndex();
      var rows = List<_Row>.unmodifiable([
        for (var i = 1; i < 128; i++) _Row(-i, hidden: true),
        _Row(0, order: 7),
        _Row(40, outbound: true),
      ]);
      expect(notificationTail(rows, _facts, index: index, group: true), isNull);
      for (var i = 0; i < 10; i++) {
        final next = List<_Row>.unmodifiable([
          ...rows,
          _Row(10 + i, order: 20 + i),
        ]);
        index.appended(rows, next);
        rows = next;
      }
      expect(
        notificationTail(
          rows,
          (_) => fail('a mixed journal cannot become a strict journal'),
          index: index,
          group: true,
        ),
        isNull,
      );
    });

    test(
      'a fresh owner, changed row, or different order rebuilds the summary',
      () {
        final index = NotificationTailIndex();
        final rows = List<_Row>.unmodifiable([
          _Row(1, order: 2),
          for (var i = 0; i < 128; i++) _Row(0, hidden: true),
          _Row(2, order: 1),
        ]);
        var visits = 0;
        NotificationFact read(_Row row) {
          visits++;
          return _facts(row);
        }

        final original = notificationTail(
          rows,
          read,
          group: true,
          index: index,
        );
        if (original == null) {
          expect(visits, 0);
          return;
        }
        expect(original.rows, [rows.last, rows.first]);
        expect(
          notificationTail(rows, read, group: true, index: index)!.rows,
          original.rows,
        );
        expect(visits, rows.length);
        final changed = List<_Row>.unmodifiable([
          ...rows.take(rows.length - 1),
          _Row(2, order: 3),
        ]);
        expect(
          notificationTail(changed, read, group: true, index: index)!.rows,
          [changed.first, changed.last],
        );
        final restarted = NotificationTailIndex();
        expect(
          notificationTail(rows, read, group: true, index: restarted)!.rows,
          original.rows,
        );
        final direct = notificationTail(rows, (row) {
          visits++;
          return (
            created: row.stamp,
            lamport: null,
            outbound: false,
            visible: !row.hidden,
          );
        }, index: index);
        expect(direct!.rows, [rows.first, rows.last]);
        expect(visits, 4 * rows.length);
        final mutable = rows.toList();
        expect(notificationTail(mutable, read)!.rows, original.rows);
        mutable[0] = _Row(1, order: 2, hidden: true);
        expect(notificationTail(mutable, read)!.rows, [mutable.last]);
      },
    );
  });
}
