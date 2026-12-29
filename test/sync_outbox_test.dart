import 'dart:io';
import 'package:conest/src/sync/outbox.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
