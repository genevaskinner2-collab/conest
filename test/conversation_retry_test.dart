import 'dart:io';

import 'package:conest/src/conversation_retry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const delay = Duration(seconds: 5);
  RetryAction plan(
    RetryKind kind, {
    int attempts = 1,
    Duration waited = delay,
    bool force = false,
    bool expired = false,
    bool held = false,
    bool resting = false,
  }) => planRetry(
    kind,
    attempts: attempts,
    waited: waited,
    delay: delay,
    force: force,
    expired: expired,
    held: held,
    resting: resting,
  );

  test('retry timer includes the deadline and holds future-dated attempts', () {
    final native = Platform.environment['CONEST_RECEIPT_RETRY_NATIVE'];
    if (native != null) expect(nativeRetryAvailable, native == '1');
    const due = {
      RetryKind.receipt: RetryAction.schedule,
      RetryKind.control: RetryAction.send,
      RetryKind.completion: RetryAction.dispatchCompletion,
      RetryKind.sync: RetryAction.send,
    };
    for (final entry in due.entries) {
      expect(plan(entry.key), entry.value);
      expect(
        plan(entry.key, waited: delay - const Duration(microseconds: 1)),
        RetryAction.wait,
      );
      expect(plan(entry.key, waited: -delay), RetryAction.wait);
      expect(plan(entry.key, waited: -delay, force: true), entry.value);
      expect(plan(entry.key, attempts: -1), RetryAction.hold);
    }
  });

  test(
    'force respects limits, route rest, and expiry while a category is off',
    () {
      for (final force in [true, false]) {
        expect(
          plan(RetryKind.receipt, attempts: 29, force: force, resting: true),
          RetryAction.rest,
        );
        expect(
          plan(RetryKind.receipt, attempts: 30, force: force, resting: true),
          RetryAction.discard,
        );
        for (final kind in [RetryKind.control, RetryKind.completion]) {
          expect(plan(kind, attempts: 30, force: force), RetryAction.hold);
        }
        expect(
          plan(RetryKind.sync, attempts: 300, force: force),
          RetryAction.send,
        );
        expect(
          plan(RetryKind.sync, held: true, force: force),
          RetryAction.hold,
        );
        expect(
          plan(RetryKind.sync, held: true, expired: true, force: force),
          RetryAction.discard,
        );
      }
    },
  );
}
