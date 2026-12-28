import 'dart:io';

import 'package:conest/src/forwarding_core.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 27);
const _tick = Duration(microseconds: 1);
const _lifetime = Duration(days: 7);

PendingForward _row({
  String id = 'reused',
  Duration age = const Duration(hours: 1),
  int attempts = 0,
  Duration? elapsed,
}) => PendingForward(
  fromDeviceId: 'sender',
  toDeviceId: 'recipient',
  envelope: RelayEnvelope(
    kind: 'direct_message',
    messageId: id,
    conversationId: 'conversation',
    senderAccountId: 'account',
    senderDeviceId: 'sender',
    recipientDeviceId: 'recipient',
    createdAt: _now.subtract(age),
    nonceBase64: '',
    ciphertextBase64: '',
    macBase64: '',
  ),
  receivedAt: _now.subtract(age),
  hints: const {},
  attempts: attempts,
  lastAttemptAt: elapsed == null ? null : _now.subtract(elapsed),
);

void main() {
  test('M45 uses the requested native forwarding planner', () {
    final expected = Platform.environment['CONEST_FORWARD_NATIVE'];
    if (expected != null) {
      expect(ForwardingCore.isNative, expected == '1');
    }
    final plan = ForwardingCore.plan(const [], _now);
    expect(plan.due, isEmpty);
    expect(plan.expired, isEmpty);
  });

  test('M45 age and expiry preserve ownership of same-id rows', () {
    final old = _row(age: _lifetime + _tick);
    final boundary = _row(age: _lifetime);
    final held = _row(age: -_tick);
    final now = _row(age: Duration.zero);
    final result = ForwardingCore.plan([old, boundary, held, now], _now);
    expect(result.due, [same(boundary), same(now)]);
    expect(result.expired.single, same(old));
    final next = ForwardingCore.plan([held, boundary], _now.add(_tick));
    expect(next.due.single, same(held));
    expect(next.expired.single, same(boundary));
  });

  test('M45 exact retry delays on both sides of each cutoff', () {
    final queue = <PendingForward>[];
    final eligible = <PendingForward>[];
    const cutoffs = [15, 30, 60, 120, 240, 480];
    for (var attempt = 0; attempt < 40; attempt++) {
      final wait = Duration(seconds: attempt < 6 ? cutoffs[attempt] : 600);
      final due = _row(attempts: attempt, elapsed: wait);
      queue.addAll([
        _row(attempts: attempt, elapsed: wait - _tick),
        due,
        _row(attempts: attempt, elapsed: -_tick),
      ]);
      eligible.add(due);
    }
    final plan = ForwardingCore.plan(queue, _now);
    expect(plan.due, eligible);
    expect(plan.expired, isEmpty);
  });

  test('M45 malformed counters wait for expiry without invalid shifts', () {
    final invalid = [
      for (final n in [-1, 40, 10000000]) _row(attempts: n),
    ];
    expect(ForwardingCore.plan(invalid, _now).due, isEmpty);
    final next = ForwardingCore.plan(invalid, _now.add(_lifetime));
    expect(next.expired, unorderedEquals(invalid));
    expect(next.due, isEmpty);
  });

  test('M45 short batch tails do not reuse earlier queue decisions', () {
    final queue = List.generate(
      500,
      (i) => _row(
        id: 'm$i',
        age: i % 3 == 0 ? _lifetime + _tick : const Duration(hours: 1),
        elapsed: i % 3 == 1 ? const Duration(seconds: 1) : null,
      ),
    );
    for (final count in [1, 5, 7, 8, 9, 15, 16, 17, 499, 500]) {
      final result = ForwardingCore.plan(queue.sublist(0, count), _now);
      expect(result.due, [for (var i = 2; i < count; i += 3) queue[i]]);
      expect(
        result.expired,
        unorderedEquals([for (var i = 0; i < count; i += 3) queue[i]]),
      );
    }
  });

  test('M45 timed batches retain only due and expired references', () {
    final queue = List.generate(
      500,
      (i) => _row(
        id: 'm$i',
        attempts: i % 40,
        elapsed: const Duration(seconds: 120),
      ),
    );
    for (var i = 0; i < 50; i++) {
      ForwardingCore.plan(queue, _now);
    }
    const rounds = 500;
    var dispatched = 0;
    final timer = Stopwatch()..start();
    for (var i = 0; i < rounds; i++) {
      final result = ForwardingCore.plan(queue, _now);
      dispatched += result.due.length;
    }
    timer.stop();
    expect(dispatched, 52 * rounds);
    // ignore: avoid_print
    print(
      'M45_FORWARD_QUEUE native=${ForwardingCore.isNative} '
      'rows=${rounds * queue.length} us=${timer.elapsedMicroseconds}',
    );
  });
}
