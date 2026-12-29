import 'dart:io';

import 'package:conest/src/conversation_receipts.dart';
import 'package:conest/src/conversation_retry_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recipient deadlines remain independent of other group recipients', () {
    final native = Platform.environment['CONEST_TEXT_RETRY_NATIVE'];
    if (native != null) expect(nativeTextRetryAvailable, native == '1');
    for (final (state, attempts, handedOff, seconds) in [
      (ReceiptState.pending, 0, true, 5),
      (ReceiptState.pending, 6, false, 60),
      (ReceiptState.local, 1, true, 8),
      (ReceiptState.relayed, 1, false, 15),
      (ReceiptState.relayed, 2, true, 30),
      (ReceiptState.relayed, 0x7fffffffffffffff, false, 300),
    ]) {
      TextRetry decide(int micros, {bool force = false}) => planTextRetry(
        state,
        attempts: attempts,
        handedOff: handedOff,
        elapsed: Duration(microseconds: micros),
        force: force,
      );
      expect(decide(seconds * 1000000 - 1), TextRetry.hold);
      expect(decide(seconds * 1000000), TextRetry.send);
      expect(decide(-1, force: true), TextRetry.send);
    }
  });

  test(
    'failed or canceled recipients cannot assist, even on a forced retry',
    () {
      for (final state in ReceiptState.values.skip(3)) {
        final ok =
            state == ReceiptState.delivered || state == ReceiptState.read;
        expect(
          planTextRetry(state, force: true),
          ok ? TextRetry.assist : TextRetry.hold,
        );
      }
      expect(
        planTextRetry(ReceiptState.pending, attempts: -1, force: true),
        TextRetry.hold,
      );
    },
  );

  test('new routes join one paced receipt until the timer limit', () {
    DuplicateReceipt replay({
      int timers = 0,
      bool pending = false,
      bool saver = false,
    }) => planDuplicateReceipt(
      sinceLast: Duration.zero,
      unreported: true,
      newCopy: true,
      pending: pending,
      saver: saver,
      timers: timers,
    );
    expect(planDuplicateReceipt(), DuplicateReceipt.send);
    expect(
      planDuplicateReceipt(sinceLast: const Duration(microseconds: 9999999)),
      DuplicateReceipt.hold,
    );
    expect(
      planDuplicateReceipt(sinceLast: const Duration(seconds: 10)),
      DuplicateReceipt.send,
    );
    expect(replay(), DuplicateReceipt.defer);
    expect(replay(saver: true), DuplicateReceipt.saver);
    expect(replay(timers: 256), DuplicateReceipt.send);
    expect(replay(timers: 256, pending: true), DuplicateReceipt.pending);
    expect(replay(timers: 257), DuplicateReceipt.hold);
    expect(planDuplicateReceipt(newCopy: true), DuplicateReceipt.hold);
  });
}
