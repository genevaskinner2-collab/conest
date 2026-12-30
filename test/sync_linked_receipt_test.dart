import 'dart:io';

import 'package:conest/src/models.dart' show DeliveryState;
import 'package:conest/src/sync/linked_receipt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('linked receipts preserve every delivery state and proof combination', () {
    final mode = Platform.environment['CONEST_SYNC_LINKED_RECEIPT_NATIVE'];
    if (mode != null) expect(LinkedReceiptPolicy.isNative, mode == '1');
    var count = 0;
    for (final event in LinkedReceipt.values) {
      for (final state in DeliveryState.values) {
        for (var fields = 0; fields < 512; fields++) {
          final outbound = fields & 1 != 0;
          final deleted = fields & 2 != 0;
          final exact = fields & 4 != 0;
          final completion = fields & 8 != 0;
          final local = fields & 16 != 0;
          final sibling = fields & 32 != 0;
          final recipient = fields & 64 != 0;
          final shared = fields & 128 != 0;
          final transferring = fields & 256 != 0;
          final update = LinkedReceiptPolicy.decide(
            event,
            state.index,
            outbound: outbound,
            deleted: deleted,
            exact: exact,
            completion: completion,
            localOrigin: local,
            siblingOrigin: sibling,
            recipient: recipient,
            shared: shared,
            transferring: transferring,
          );
          // Oracle from the deployed controller, using named model states
          // to detect accidental drift in the native wire order.
          final valid = outbound && !deleted && exact;
          final confirmed =
              state == DeliveryState.delivered || state == DeliveryState.read;
          final route = recipient && !transferring;
          final source =
              route &&
              sibling &&
              !local &&
              shared &&
              state != DeliveryState.canceled &&
              state != DeliveryState.failed;
          final expected = switch (event) {
            LinkedReceipt.announce
                when valid && completion && local && route && confirmed =>
              ReceiptUpdate.announce,
            LinkedReceipt.delivered
                when valid &&
                    (!completion || source) &&
                    state.awaitsRecipientAck =>
              ReceiptUpdate.deliver,
            LinkedReceipt.read
                when valid &&
                    completion &&
                    source &&
                    state.awaitsRecipientAck =>
              ReceiptUpdate.deliverAndRead,
            LinkedReceipt.read when valid && (!completion || source) =>
              ReceiptUpdate.read,
            _ => ReceiptUpdate.ignore,
          };
          if (update != expected) {
            fail(
              'Unexpected action $update for $event $state flags $fields (expected $expected)',
            );
          }
          count++;
        }
      }
    }
    expect(count, 10752);
  });
}
