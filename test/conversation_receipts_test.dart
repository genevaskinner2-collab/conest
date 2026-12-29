import 'dart:io';

import 'package:conest/src/history_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'direct, group, file, and read-through receipts preserve retry policy',
    () {
      for (final previous in ReceiptState.values) {
        for (final update in ReceiptState.values) {
          final allowed =
              previous != ReceiptState.read &&
              (previous != ReceiptState.delivered ||
                  update == ReceiptState.read ||
                  update == ReceiptState.delivered);
          expect(
            conversationTransition(previous, update),
            allowed ? update : null,
          );
          for (final file in [true, false]) {
            for (final other in [true, false]) {
              if (update == ReceiptState.read) {
                final read =
                    previous == ReceiptState.delivered ||
                    (!file &&
                        !other &&
                        previous != ReceiptState.read &&
                        previous != ReceiptState.canceled &&
                        previous != ReceiptState.failed);
                expect(
                  conversationTransition(
                    previous,
                    update,
                    through: true,
                    file: file,
                    other: other,
                  ),
                  read ? ReceiptState.read : null,
                );
              }
              if (other && update != ReceiptState.read) continue;
              final needsAck = other || (file && update == ReceiptState.read);
              final accepted =
                  allowed && (!needsAck || previous == ReceiptState.delivered);
              for (final covered in [true, false]) {
                final value = covered && update == ReceiptState.delivered
                    ? ReceiptState.read
                    : update;
                expect(
                  conversationTransition(
                    previous,
                    update,
                    group: true,
                    file: file,
                    other: other,
                    covered: covered,
                  ),
                  accepted ? value : null,
                );
              }
            }
          }
        }
      }
    },
  );

  test(
    'every recipient mix matches account aggregation after cancellation',
    () {
      for (var mask = 0; mask < 128; mask++) {
        final given = ReceiptState.values.where(
          (state) => mask & (1 << state.index) != 0,
        );
        final active = given.where((state) => state != ReceiptState.canceled);
        final expected = switch (active) {
          _ when given.isEmpty => ReceiptState.delivered,
          _ when active.isEmpty => ReceiptState.failed,
          _ when active.every((s) => s == ReceiptState.read) =>
            ReceiptState.read,
          _
              when active.every(
                (s) => s == ReceiptState.read || s == ReceiptState.delivered,
              ) =>
            ReceiptState.delivered,
          _ when active.contains(ReceiptState.pending) => ReceiptState.pending,
          _ when active.contains(ReceiptState.relayed) => ReceiptState.relayed,
          _ when active.contains(ReceiptState.local) => ReceiptState.local,
          _ => ReceiptState.pending,
        };
        expect(aggregateConversation(given.followedBy(given)), expected);
      }
    },
  );

  test(
    'delivery batches and cached deltas keep restored histories independent',
    () {
      var reads = 0;
      var nativeFacts = 0;
      final counts = HistoryDeliveryCounts<int>(
        pending: (fact) {
          reads++;
          return fact == 8 || fact == 24;
        },
        awaiting: (fact) => fact >= 8 && fact <= 10,
        encode: (fact) {
          nativeFacts++;
          reads++;
          return fact;
        },
      );
      final rows = List<int>.unmodifiable([
        ...List.filled(512, 8),
        ...List.filled(512, 24),
        9,
        10,
        11,
        12,
        0,
      ]);
      expect(counts.forRows(rows, immutable: true), (
        pending: 1024,
        awaiting: 514,
      ));
      expect(reads, rows.length);
      final native =
          Platform.environment['CONEST_CONVERSATION_DELIVERY_NATIVE'];
      if (native != null) expect(nativeFacts, native == '1' ? rows.length : 0);

      final appended = List<int>.unmodifiable([...rows, 9]);
      counts.upserted(rows, appended, -1);
      expect(counts.forRows(appended, immutable: true).awaiting, 515);
      final moved = List<int>.unmodifiable([...appended.skip(1), 12]);
      counts.upserted(appended, moved, 0);
      expect(counts.forRows(moved, immutable: true), (
        pending: 1023,
        awaiting: 514,
      ));
      final updated = List<int>.unmodifiable([...moved]..[511] = 9);
      counts.replaced(moved, updated, 511);
      expect(counts.forRows(updated, immutable: true), (
        pending: 1022,
        awaiting: 515,
      ));
      expect(counts.forRows(rows, immutable: true), (
        pending: 1024,
        awaiting: 514,
      ));
      expect(reads, rows.length + 5);
      // Duplicate cleanup may drop two or more rows and must invalidate counts.
      final collapsed = List<int>.unmodifiable([8, 24]);
      counts.upserted(updated, collapsed, 0);
      expect(counts.forRows(collapsed, immutable: true), (
        pending: 2,
        awaiting: 1,
      ));
      expect(reads, rows.length + 7);
    },
  );
}
