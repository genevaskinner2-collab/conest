import 'dart:io';
import 'dart:math';

import 'package:conest/src/models.dart';
import 'package:conest/src/receipt_core.dart';
import 'package:flutter_test/flutter_test.dart';

final _epoch = DateTime.utc(2026, 12, 30);

PendingAckDelivery _entry(
  int id, {
  bool read = false,
  int attempts = 1,
  bool incompatible = false,
}) => PendingAckDelivery(
  targetDeviceId: 'peer|a',
  conversationId: 'chat|one',
  acknowledgedMessageId: 'row|$id',
  kind: read ? PendingAckKind.read : PendingAckKind.delivered,
  attempts: attempts,
  lastAttemptedAt: _epoch,
  requiresPeerUpdate: incompatible,
);

void main() {
  test('outgoing receipt selector loads the requested image', () {
    final mode = Platform.environment['CONEST_CONVERSATION_OUTBOX_NATIVE'];
    if (mode != null) expect(ReceiptCore.nativeOutboxAvailable, mode == '1');
  });

  test('a held read cannot displace urgent duplicate deliveries', () {
    final rows = [
      for (var i = 0; i < 80; i++) _entry(63),
      _entry(63, read: true),
      _entry(10),
    ];
    final keys = {for (var i = 0; i < 64; i++) 'peer|a|row|$i'};
    List<PendingAckDelivery> next(bool busy) => ReceiptCore.next(
      rows,
      urgentKeys: keys,
      batched: true,
      batchLimit: 32,
      pass: (
        resting: false,
        all: false,
        status: (row) => (
          due: false,
          recovery: false,
          held: busy && identical(row, rows[80]),
        ),
        onRest: (_, _) => fail('peer is active'),
      ),
    );
    expect(next(true), orderedEquals(rows.take(32)));
    expect(next(false), [rows.last]);
  });

  test('rest, retry permits and queue ownership preserve wire order', () {
    final random = Random(122730);
    for (var sample = 0; sample < 1000; sample++) {
      final resting = random.nextBool();
      final all = sample % 7 == 0;
      final batched = random.nextBool();
      final limit = random.nextInt(64) + 1;
      final rows = List.generate(
        random.nextInt(180),
        (_) => _entry(
          random.nextInt(75),
          read: random.nextInt(5) == 0,
          attempts: random.nextInt(5),
          incompatible: random.nextInt(7) == 0,
        ),
      );
      final keys = {
        for (var i = 0; i < 64; i++)
          if (random.nextBool()) 'peer|a|row|$i',
      };
      final due = {
        for (final row in rows)
          if (random.nextInt(5) == 0) row,
      };
      final busy = {
        for (final row in rows)
          if (random.nextInt(4) == 0) row,
      };
      final recovery = resting && rows.isNotEmpty
          ? rows[random.nextInt(rows.length)]
          : null;
      final observed = <(PendingAckDelivery, bool)>[];
      final actual = ReceiptCore.next(
        List.unmodifiable(rows),
        urgentKeys: keys,
        batched: batched,
        batchLimit: limit,
        pass: (
          resting: resting,
          all: all,
          status: (row) => (
            due: due.contains(row),
            recovery: identical(row, recovery),
            held: busy.contains(row),
          ),
          onRest: (row, defer) => observed.add((row, defer)),
        ),
      );

      // The deployed worker filters before considering read coverage.
      final expectedRest = <(PendingAckDelivery, bool)>[];
      final eligible = <PendingAckDelivery>[];
      for (final row in rows) {
        final fresh = row.attempts <= 1;
        if (resting && !due.contains(row) && row != recovery) {
          expectedRest.add((row, fresh && !row.requiresPeerUpdate));
          continue;
        }
        if (row.requiresPeerUpdate || busy.contains(row)) continue;
        if (!due.contains(row) && row != recovery && !fresh) continue;
        eligible.add(row);
      }
      final reads = eligible.where((e) => e.kind == PendingAckKind.read);
      final covered = reads.map((r) => r.acknowledgedMessageId).toSet();
      final urgent = eligible.where(
        (e) =>
            !covered.contains(e.acknowledgedMessageId) &&
            keys.contains('peer|a|${e.acknowledgedMessageId}'),
      );
      final capacity = batched ? limit : 1;
      final expected = all
          ? eligible
          : urgent.isNotEmpty
          ? urgent.take(capacity)
          : reads.isNotEmpty
          ? reads.take(1)
          : eligible.take(capacity);
      expect(observed, orderedEquals(expectedRest), reason: 'rest $sample');
      expect(actual, orderedEquals(expected), reason: 'unit $sample');
    }
  });
}
