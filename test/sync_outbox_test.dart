import 'dart:io';
import 'package:conest/src/sync/outbox.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
