import 'package:conest/src/conversation_retry.dart';
import 'package:flutter_test/flutter_test.dart';

// Two obligations may reuse all their public values. A late completion
// still must not settle or modify a replacement.
final class _Row {
  _Row(this.key, this.attempts);
  final String key;
  final int attempts;
  _Row attempt() => _Row(key, attempts + 1);

  @override
  bool operator ==(Object other) => other is _Row && key == other.key;

  @override
  int get hashCode => key.hashCode;
}

void main() {
  test('a completed read settles only the exact rows it started with', () {
    final read = _Row('read', 1);
    final delivered = _Row('delivered', 1);
    final replacement = _Row('delivered', 1);
    final other = _Row('other', 1);
    final batch = ReceiptBatch<_Row>();
    final claimed = batch.begin(
      [read, delivered, other],
      [read],
      attempt: (row) => row.attempt(),
      covered: (row) => identical(row, delivered),
    )!;
    expect(claimed.last.attempts, 2);
    expect(batch.finish(claimed, sent: true), [other]);
    final after = batch.finish([replacement, other, claimed.last], sent: true)!;
    expect(after.length, 2);
    expect(identical(after.first, replacement), isTrue);
    expect(identical(after.last, other), isTrue);
    expect(batch.finish([_Row('read', 2)], sent: true), isNull);
  });

  test('an admission refund keeps pacing and never refunds a replacement', () {
    final one = _Row('a', 1);
    final two = _Row('b', 5);
    final fresh = _Row('b', 6);
    final batch = ReceiptBatch<_Row>();
    final claimed = batch.begin(
      [one, two],
      [one, two],
      attempt: (row) => row.attempt(),
    )!;
    final after = batch.finish(
      [claimed.first, fresh],
      sent: false,
      refund: (old, attempted) => _Row(attempted.key, old.attempts),
    )!;
    expect(after.first.attempts, 1);
    expect(identical(after.last, fresh), isTrue);
    expect(batch.finish(claimed, sent: false), isNull);
    expect(
      ReceiptBatch<_Row>().begin(
        [one, fresh],
        [one, two],
        attempt: (row) => row.attempt(),
      ),
      isNull,
    );
  });

  test(
    'refusal durations and recovery deadlines stay with their own worker',
    () {
      ReceiptFinish finish(
        ReceiptOutcome outcome, {
        bool current = true,
        bool probe = false,
        Duration? retry,
      }) => finishReceipt(
        outcome,
        sameFailure: current,
        recovery: probe,
        maximum: const Duration(minutes: 1),
        retryIn: retry,
      );
      final one = finish(ReceiptOutcome.refused, retry: Duration.zero);
      final two = finish(
        ReceiptOutcome.attemptedRefusal,
        retry: const Duration(seconds: 21),
      );
      expect(one.rest, const Duration(seconds: 1));
      expect(one.restore, isTrue);
      expect(two.rest, const Duration(seconds: 21));
      expect(two.restore, isFalse);
      expect(finish(ReceiptOutcome.refused).rest, const Duration(seconds: 5));
      expect(finish(ReceiptOutcome.failed).rest, const Duration(minutes: 1));
      expect(finish(ReceiptOutcome.failed, probe: true).rest, Duration.zero);
      expect(finish(ReceiptOutcome.accepted, probe: true).wake, isTrue);
      expect(finish(ReceiptOutcome.accepted, current: false).recover, isFalse);
      expect(
        finish(ReceiptOutcome.refused, current: false).rest,
        Duration.zero,
      );
    },
  );
}
