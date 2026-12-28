import 'dart:io';
import 'dart:math';

import 'package:conest/src/models.dart';
import 'package:conest/src/receipt_core.dart';
import 'package:flutter_test/flutter_test.dart';

final _epoch = DateTime.utc(2026, 12, 27);

PendingAckDelivery _row(
  int id, {
  PendingAckKind kind = PendingAckKind.delivered,
  String peer = 'peer',
  String chat = 'chat',
  int attempts = 0,
}) => PendingAckDelivery(
  targetDeviceId: peer,
  conversationId: chat,
  acknowledgedMessageId: 'message-$id',
  kind: kind,
  attempts: attempts,
  lastAttemptedAt: _epoch,
);

// The original controller rule on eligible entries. Keep this independent
// of the native representation and the compatibility implementation.
List<PendingAckDelivery> _reference(
  List<PendingAckDelivery> entries,
  Set<String> keys,
  bool batched,
  int limit,
) {
  final reads = entries.where((e) => e.kind == PendingAckKind.read).toList();
  final covered = reads.map((e) => e.acknowledgedMessageId).toSet();
  final delivered = entries
      .where(
        (e) =>
            e.kind == PendingAckKind.delivered &&
            !covered.contains(e.acknowledgedMessageId),
      )
      .toList();
  final urgent = delivered.where(
    (e) => keys.contains('${e.targetDeviceId}|${e.acknowledgedMessageId}'),
  );
  if (urgent.isNotEmpty) return urgent.take(batched ? limit : 1).toList();
  if (reads.isNotEmpty) return [reads.first];
  return delivered.take(batched ? limit : 1).toList();
}

void main() {
  test('receipt selector supports the requested library and older peers', () {
    final expected = Platform.environment['CONEST_RECEIPT_NATIVE'];
    if (expected != null) expect(ReceiptCore.isNative, expected == '1');
    final fresh = List.generate(80, (i) => _row(i));
    for (final (batch, limit, count) in [
      (false, 100, 1),
      (true, 32, 32),
      (true, 1, 1),
      (true, 100, 80),
    ]) {
      expect(
        ReceiptCore.next(
          fresh,
          urgentKeys: {},
          batched: batch,
          batchLimit: limit,
        ),
        orderedEquals(fresh.take(count)),
      );
    }
    expect(
      ReceiptCore.next([], urgentKeys: {}, batched: true, batchLimit: 32),
      isEmpty,
    );
  });

  test('the last urgent bit wins until a matching read supersedes it', () {
    final fresh = [
      for (var i = 0; i < 80; i++) _row(i),
      for (var i = 16; i < 79; i++) _row(i, kind: PendingAckKind.read),
    ];
    final keys = {for (var i = 16; i < 80; i++) 'peer|message-$i'};
    List<PendingAckDelivery> next() => ReceiptCore.next(
      fresh,
      urgentKeys: keys,
      batched: true,
      batchLimit: 32,
    );
    expect(next(), [fresh[79]]);
    fresh.add(_row(79, kind: PendingAckKind.read));
    expect(next(), [fresh[80]]);
    expect(fresh, hasLength(144));
    expect(keys, hasLength(64));
  });

  test('a restored queue with duplicate urgent rows keeps its order', () {
    final fresh = [
      for (var i = 0; i < 65; i++) _row(1, attempts: i),
      _row(1, kind: PendingAckKind.read),
      _row(2),
    ];
    expect(
      ReceiptCore.next(
        fresh,
        urgentKeys: {'peer|message-1', 'peer|message-2'},
        batched: true,
        batchLimit: 32,
      ),
      [fresh.last],
    );
  });

  test('mixed peers, chats and payload controls never share an ACK', () {
    for (final row in [
      _row(1, peer: 'other'),
      _row(1, chat: 'other'),
      _row(1, kind: PendingAckKind.accountSync),
    ]) {
      expect(
        () => ReceiptCore.next(
          [_row(1), row],
          urgentKeys: {},
          batched: true,
          batchLimit: 32,
        ),
        throwsArgumentError,
      );
    }
  });

  test('seeded queues preserve receipt identity, priority and batch order', () {
    final random = Random(122712);
    for (var sample = 0; sample < 1000; sample++) {
      final n = random.nextInt(160);
      final entries = <PendingAckDelivery>[];
      final keys = <String>{};
      for (var i = 0; i < n; i++) {
        final read = sample % 4 != 0 && random.nextInt(5) == 0;
        if (!read || random.nextBool()) {
          entries.add(_row(i, attempts: random.nextInt(30)));
        }
        if (read) entries.add(_row(i, kind: PendingAckKind.read));
        if (sample % 3 != 0 && keys.length < 64 && random.nextBool()) {
          keys.add('peer|message-$i');
        }
      }
      keys.add('other|message-0');
      entries.shuffle(random);
      final source = List<PendingAckDelivery>.unmodifiable(entries);
      final batch = random.nextBool();
      final limit = 1 + random.nextInt(100);
      expect(
        ReceiptCore.next(
          source,
          urgentKeys: keys,
          batched: batch,
          batchLimit: limit,
        ),
        orderedEquals(_reference(entries, keys, batch, limit)),
        reason: 'sample $sample, size $n, batch $batch, limit $limit',
      );
    }
  });
}
