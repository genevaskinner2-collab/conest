import 'dart:io';
import 'package:conest/src/sync/outbox.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('received queue admits within both limits or leaves all rows alone', () {
    final mode = Platform.environment['CONEST_SYNC_RECEIVED_NATIVE'];
    if (mode != null) expect(SyncOutbox.nativeReceived, mode == '1');
    const sizes = [1, 1, 4, 2];
    int? keep({
      int slots = 5,
      int limit = 9,
      int incoming = 1,
      bool replay = false,
    }) => SyncOutbox.keepReceived(
      count: sizes.length,
      incoming: incoming,
      capacity: slots,
      characters: limit,
      lengthAt: (i) => sizes[i],
      replay: replay,
    );
    expect(keep(), 4);
    expect(keep(slots: 2), 1);
    expect(keep(slots: 1), 0);
    expect(keep(slots: 0), isNull);
    expect(keep(limit: 0), isNull);
    expect(keep(incoming: 0), isNull);
    expect(keep(incoming: 10), isNull);
    expect(keep(incoming: 9), 0);
    expect(keep(limit: 7), 2);
    expect(keep(limit: 6), 1);
    expect(keep(limit: 3), 1);
    expect(keep(replay: true), 4);
    expect(keep(slots: 4, replay: true), isNull);
    expect(keep(limit: 8, replay: true), isNull);
  });

  test('received queue only reads a bounded suffix of a restored backlog', () {
    const count = 10000000;
    const limit = 4 * 1024 * 1024;
    int? keep(int size) => SyncOutbox.keepReceived(
      count: count,
      incoming: size,
      capacity: 200,
      characters: limit,
      lengthAt: (i) {
        expect(i, inInclusiveRange(count - 200, count - 1));
        return size;
      },
    );
    expect(keep(1), 199);
    expect(keep(64 * 1024), 63);
    expect(keep(64 * 1024 + 1), 62);
    expect(keep(limit), 0);
    expect(keep(limit + 1), isNull);
    expect(
      SyncOutbox.keepReceived(
        count: 0,
        incoming: limit,
        capacity: 200,
        characters: limit,
        lengthAt: (_) => fail('empty queue'),
      ),
      0,
    );
  });

  test('retirement reserves one slot without ranking another peer', () {
    final mode = Platform.environment['CONEST_SYNC_RETIRE_NATIVE'];
    if (mode != null) expect(SyncOutbox.nativeRetire, mode == '1');
    final priorities = {1: 2, 3: 0, 5: 1, 7: 0, 9: 0};
    final times = {1: 0, 3: 10, 5: 2, 7: 5, 9: 5};
    final positions = priorities.keys.toList();
    List<int> remove(int capacity) => SyncOutbox.retire(
      positions,
      capacity,
      priority: (i) => priorities[i]!,
      createdAt: (i) => times[i]!,
    );
    expect(remove(6), isEmpty);
    expect(remove(5), [7]);
    expect(remove(4), unorderedEquals([7, 9]));
    expect(remove(2), unorderedEquals([3, 5, 7, 9]));
    expect(remove(1), unorderedEquals(positions));
    expect(positions, [1, 3, 5, 7, 9]);
    expect(() => remove(0), throwsRangeError);
    expect(
      SyncOutbox.retire(
        [1000],
        500,
        priority: (_) => fail('unnecessary decoding'),
        createdAt: (_) => fail('unnecessary timestamp read'),
      ),
      isEmpty,
    );
  });

  test('queue age handles opposite DateTime extremes without overflow', () {
    const extreme = 8640000000000000000;
    const times = [extreme, 0, -extreme, extreme - 1, -extreme + 1];
    expect(
      SyncOutbox.retire(
        [0, 1, 2, 3, 4],
        3,
        priority: (_) => 2,
        createdAt: (i) => times[i],
      ),
      unorderedEquals([2, 4, 1]),
    );
  });

  test('oversized restored queues preserve exact priority and ties', () {
    int rank(int i) => (i * 13 + 19) % 3;
    int time(int i) => (i * 193) % 53 - 23;
    for (final n in [499, 500, 501, 1024, 1025, 1549, 10003]) {
      final positions = List.generate(n, (k) => 4 * k + 1);
      final expected = positions.toList()
        ..sort((a, b) {
          final order = rank(a).compareTo(rank(b));
          if (order != 0) return order;
          final age = time(a).compareTo(time(b));
          return age == 0 ? a.compareTo(b) : age;
        });
      final victims = SyncOutbox.retire(
        positions,
        500,
        priority: rank,
        createdAt: time,
      );
      expect(victims.length, n - 499);
      expect(victims.toSet(), expected.take(n - 499).toSet());
    }
  });

  test('a queue key only supersedes a matching singleton on that peer', () {
    final mode = Platform.environment['CONEST_SYNC_SLOT_NATIVE'];
    if (mode != null) expect(SyncOutbox.nativeSlot, mode == '1');
    SyncQueueSlot row(String type, {String? chat, String? id, String? to}) =>
        SyncOutbox.slot({'type': type, 'chat': ?chat, 'id': ?id, 'to': ?to});
    for (final type in ['have', 'have_q']) {
      final a = row(type, id: 'a');
      expect(a.priority, 0);
      expect(a.key, isNotNull);
      expect(a.key, isNot(row(type, id: 'b').key));
      expect(a.key, row(type, id: 'a').key);
      expect(row(type).key, isNull);
      expect(row(type, id: '').key, isNull);
    }
    expect(row('have', id: 'a').key, isNot(row('have_q', id: 'a').key));
    for (final type in ['state', 'group_message']) {
      final a = row(type, chat: '1', id: 'a').key;
      expect(a, isNotNull);
      expect(a, isNot(row(type, chat: '2', id: 'a').key));
      expect(a, isNot(row(type, chat: '1', id: 'b').key));
      expect(row(type, id: 'a').key, isNull);
    }
    for (final type in ['contact_pull_v1', 'contact_page_v1']) {
      expect(row(type).key, isNull);
      expect(row(type, to: 'a').key, isNot(row(type, to: 'b').key));
    }
    for (final type in ['sent', 'rx', 'seen', 'history_req', 'unknown']) {
      expect(row(type, chat: '1', id: 'a').key, isNull);
    }
    expect(SyncOutbox.slot(null), row('sent'));
    expect(row('seen').priority, lessThan(row('settings').priority));
    expect(row('read', chat: '1').priority, lessThan(row('rx').priority));
  });

  test('queued traffic keeps its category across pause and confirmation', () {
    final mode = Platform.environment['CONEST_SYNC_QUEUE_NATIVE'];
    if (mode != null) expect(SyncOutbox.isNative, mode == '1');
    for (final (kind, traffic, dropPaused, dropUnconfirmed) in [
      (null, SyncTraffic.bulk, false, false),
      ('state', SyncTraffic.live, false, false),
      ('history_req', SyncTraffic.bulk, false, false),
      ('digest', SyncTraffic.bulk, false, false),
      ('history_page', SyncTraffic.bulk, true, true),
      ('history_wait', SyncTraffic.live, false, false),
      ('have', SyncTraffic.files, true, true),
      ('have_q', SyncTraffic.files, true, true),
      ('group_message', SyncTraffic.live, false, true),
      ('tgx', SyncTraffic.live, false, true),
    ]) {
      final item = SyncOutbox.plan(kind);
      expect(item.traffic, traffic);
      expect(item.dropPaused, dropPaused);
      expect(item.dropUnconfirmed, dropUnconfirmed);
      expect(SyncOutbox.plan(kind), same(item));
    }
  });

  test('resume never renews relative waits and honours exact bounds', () {
    const hour = Duration(hours: 1);
    const lifetime = Duration(days: 14);
    const tick = Duration(microseconds: 1);
    for (final age in [-tick, hour, hour + tick, lifetime, lifetime + tick]) {
      final request = SyncOutbox.plan('history_req', age: age);
      expect(request.resume, age > hour ? SyncResume.renew : SyncResume.keep);
      expect(request.expired, age > lifetime);
      expect(
        SyncOutbox.plan('history_wait', age: age).resume,
        SyncResume.discard,
      );
    }
    for (final (attempts, seconds) in [
      (-1, 5),
      (0, 5),
      (1, 5),
      (2, 15),
      (30, 15),
      (31, 30),
      (148, 1785),
      (149, 1800),
      (1 << 60, 1800),
    ]) {
      expect(
        SyncOutbox.plan('sent', attempts: attempts).retryDelay,
        Duration(seconds: seconds),
      );
    }
  });
}
