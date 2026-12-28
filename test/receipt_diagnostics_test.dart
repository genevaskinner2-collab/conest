import 'dart:async';
import 'dart:convert';

import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/receipt_diagnostics.dart';
import 'package:conest/src/receipt_sender.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('file completions and retries share a queue with distinct workers', () {
    final trace = ReceiptDiagnostics();
    trace.registerQueue('ordinary', 'peer', 'group');
    trace.registerQueue('files', 'peer', 'group');
    trace.registerQueue('other', 'second', 'group');
    trace.registerQueue('private', 'peer', 'chat');
    trace.enqueue('a', 'ordinary', ReceiptDiagnosticKind.delivered);
    final ordinary = trace.worker('ordinary')!;
    final files = trace.worker('files')!;
    trace.attempt('files', ['a'])!.finish();
    files.finish();
    trace.attempt('ordinary', ['a'])!.finish();
    ordinary.finish();
    final data = trace.toJson();
    expect(data['queues'], hasLength(3));
    final workers = data['workers'] as List;
    expect(workers[0]['lane'], isNot(workers[1]['lane']));
    final id = (data['receipts'] as List).single['queue'];
    final attempts = data['attempts'] as List;
    expect(attempts[0]['worker'], workers[1]['id']);
    expect(attempts[1]['worker'], workers[0]['id']);
    for (final row in [...workers, ...attempts]) {
      expect(row['queue'], id);
    }
    trace.close();
  });

  test('receipt diagnostic mode matrix defaults off and rejects release', () {
    for (final requested in [false, true]) {
      for (final channel in [false, true]) {
        for (final release in [false, true]) {
          expect(
            receiptDiagnosticsAllowed(
              requested: requested,
              debugChannel: channel,
              releaseMode: release,
            ),
            requested && channel && !release,
          );
        }
      }
    }
  });

  test(
    'receipt rows redact all lookup keys and error text and stay bounded',
    () {
      var us = 0;
      final trace = ReceiptDiagnostics(micros: () => us);
      const secret = 'private://account@host/content-secret';
      trace.registerQueue(secret, secret, secret);
      for (var i = 0; i < ReceiptDiagnostics.maxReceipts + 5; i++) {
        trace.enqueue('$secret-$i', secret, ReceiptDiagnosticKind.delivered);
      }
      ReceiptDiagnosticAttempt? oldest;
      for (var i = 0; i < ReceiptDiagnostics.maxAttempts + 5; i++) {
        us++;
        final attempt = trace.attempt(secret, [
          for (var j = 0; j < 33; j++) '$secret-$j',
        ]);
        oldest ??= attempt;
        attempt?.encrypted();
        attempt?.transport();
        attempt?.finish(StateError(secret));
      }
      for (var i = 0; i < ReceiptDiagnostics.maxWorkers + 5; i++) {
        trace.worker(secret)?.finish();
      }
      for (var i = 0; i < ReceiptDiagnostics.maxRests + 5; i++) {
        trace.rest('$secret-0', Object(), const Duration(seconds: 60));
      }
      for (var i = 0; i < ReceiptDiagnostics.maxPeers + 5; i++) {
        trace.registerQueue('$secret-q$i', '$secret-p$i', secret);
      }
      final data = trace.toJson();
      expect(jsonEncode(data), isNot(contains(secret)));
      expect((data['receipts'] as List).length, ReceiptDiagnostics.maxReceipts);
      expect((data['attempts'] as List).length, ReceiptDiagnostics.maxAttempts);
      expect((data['workers'] as List).length, ReceiptDiagnostics.maxWorkers);
      expect((data['rests'] as List).length, ReceiptDiagnostics.maxRests);
      expect((data['dropped'] as Map).values, everyElement(greaterThan(0)));
      expect(
        (data['dropped'] as Map).keys,
        containsAll([
          'receipts',
          'attempts',
          'workers',
          'rests',
          'peers',
          'batchMembers',
        ]),
      );
      expect(oldest, isNotNull);
      expect((data['attempts'] as List).first['batchTruncated'], isTrue);
      trace.close();
      final closed = jsonEncode(trace.toJson());
      oldest!.finish();
      trace.registerQueue('later', 'later', 'later');
      trace.enqueue('later', secret, ReceiptDiagnosticKind.read);
      expect(jsonEncode(trace.toJson()), closed);
    },
  );

  test('timer lateness and policy clock shifts use separate durations', () {
    var us = 0;
    var wall = DateTime.utc(2026);
    final trace = ReceiptDiagnostics(micros: () => us, policyClock: () => wall);
    trace.registerQueue('q', 'p', 'c');
    final worker = trace.worker('q')!;
    us = 7000000;
    wall = wall.add(const Duration(seconds: 30));
    worker.stalled(const Duration(seconds: 5));
    final data = trace.toJson();
    expect((data['workers'] as List).first['timerLateUs'], 2000000);
    expect((data['clockShiftUs'] as Map)['max'], 23000000);
    worker.finish();
  });

  test(
    'diagnostic queue observation preserves slots and same-key order',
    () async {
      final trace = ReceiptDiagnostics();
      trace.registerQueue('held', 'one', 'direct');
      trace.registerQueue('other', 'two', 'direct');
      trace.enqueue('first', 'held', ReceiptDiagnosticKind.delivered);
      final queue = ReceiptSendQueue(
        maxConcurrent: 1,
        stallAfter: Duration.zero,
      )..diagnostics = trace;
      final release = Completer<void>();
      final otherStarted = Completer<void>();
      var heldRuns = 0;
      queue.schedule('held', () async {
        heldRuns++;
        if (heldRuns == 1) await release.future;
      });
      trace.enqueue('second', 'held', ReceiptDiagnosticKind.delivered);
      queue.schedule('held', () async {});
      queue.schedule('other', () async => otherStarted.complete());
      await otherStarted.future;
      expect(heldRuns, 1);
      expect((trace.toJson()['receipts'] as List)[1]['queuedDuringWorker'], 1);
      expect((trace.toJson()['queues'] as List).first['alreadyRunning'], 1);
      release.complete();
      await queue.whenIdle();
      expect(heldRuns, 2);
      expect(queue.isIdle, isTrue);
    },
  );

  test(
    'three devices retain 36 text samples plus conservative history load',
    () {
      var textSamples = 0;
      for (var device = 0; device < 3; device++) {
        var us = 0;
        final trace = ReceiptDiagnostics(micros: () => us);
        // Twelve received text copies per device = 36 across the lab.
        // 69 extra obligations are conservative capacity headroom: history
        // handling samples themselves do not each create a receipt.
        for (var i = 0; i < 81; i++) {
          final peer = 'p${i % 2}';
          final conversation = i % 4 < 2 ? 'direct-$peer' : 'group';
          final q = '$peer|$conversation';
          final r = 'receipt-$i';
          trace.registerQueue(q, peer, conversation);
          trace.enqueue(r, q, ReceiptDiagnosticKind.delivered);
          final tries = i < 12 ? 3 : 1;
          if (i < 12) textSamples++;
          for (var attempt = 0; attempt < tries; attempt++) {
            final worker = trace.worker(q)!;
            final send = trace.attempt(q, [r])!;
            send.encrypted();
            send.transport();
            us++;
            send.finish(attempt + 1 == tries ? null : TimeoutException('test'));
            worker.finish();
          }
          trace.clear(r);
        }
        final data = trace.toJson();
        expect(data['dropped'], isEmpty);
        expect(data['receipts'], hasLength(81));
        expect(data['attempts'], hasLength(105));
        expect(data['workers'], hasLength(105));
        for (final receipt in data['receipts'] as List) {
          expect(receipt['firstDispatchUs'], isA<int>());
          expect(receipt['clearedUs'], isA<int>());
        }
      }
      expect(textSamples, 36);
    },
  );

  test(
    'fixed outcomes distinguish refusal from ambiguous timeout without text',
    () {
      final trace = ReceiptDiagnostics();
      trace.registerQueue('q', 'p', 'c');
      trace.enqueue('r', 'q', ReceiptDiagnosticKind.read);
      trace
          .attempt('q', ['r'])!
          .finish(
            const LimiterRefused(
              LimiterRefusal.wouldWait,
              retryIn: Duration(seconds: 2),
              sendAttempted: false,
            ),
          );
      trace.attempt('q', ['r'])!.finish(TimeoutException('sensitive hostname'));
      final attempts = trace.toJson()['attempts'] as List;
      expect(attempts[0]['outcome'], 'limiterRefused');
      expect(attempts[0]['sendAttempted'], isFalse);
      expect(attempts[0]['retryInMs'], 2000);
      expect(attempts[1]['outcome'], 'timeout');
      expect(jsonEncode(attempts), isNot(contains('sensitive')));
    },
  );
}
