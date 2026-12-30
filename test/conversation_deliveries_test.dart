import 'dart:io';

import 'package:conest/src/conversation_admission.dart';
import 'package:conest/src/conversation_receipts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('delivery batch binding matches the requested native image', () {
    final mode = Platform.environment['CONEST_CONVERSATION_DELIVERIES_NATIVE'];
    if (mode != null) {
      expect(nativeConversationDeliveriesAvailable, mode == '1');
    }
  });

  test(
    'all per-recipient facts preserve scalar admission and state transitions',
    () {
      for (final group in [false, true]) {
        for (final bound in [false, true]) {
          for (var code = 0; code < 128; code++) {
            final i = code & 7;
            final state = i == 7 ? null : ReceiptState.values[i];
            final fact = (
              state: state,
              known: code & 8 != 0,
              outbound: code & 16 != 0,
              file: code & 32 != 0,
              covered: code & 64 != 0,
            );
            final decisions = deliveredBatch(
              [fact, fact],
              group: group,
              bound: bound,
            );
            for (final (index, decision) in decisions.indexed) {
              final action = admitReceipt(
                group: group,
                primary: index == 0,
                read: false,
                bound: bound,
                known: fact.known,
                outbound: fact.outbound,
                file: fact.file,
                state: state,
              );
              final why =
                  'group=$group bound=$bound input=$code position=$index';
              if (action == ReceiptAction.reject) {
                expect(decision, ReceiptDelivery.reject, reason: why);
                continue;
              }
              if (action == ReceiptAction.control) {
                expect(decision, ReceiptDelivery.control, reason: why);
                continue;
              }
              expect(decision.records, isTrue, reason: why);
              final through = !group && fact.covered;
              final expected = conversationTransition(
                state!,
                through ? ReceiptState.read : ReceiptState.delivered,
                group: group,
                through: through,
                file: group && fact.file,
                covered: group && fact.covered,
              );
              expect(decision.state, expected, reason: why);
              expect(
                decision.clearsAttempt,
                expected != null || (!group && !fact.covered),
                reason: why,
              );
            }
          }
        }
      }
    },
  );

  test('one primary plus 64 unique additional targets retains wire bounds', () {
    const fact = (
      state: ReceiptState.pending,
      known: true,
      outbound: true,
      file: false,
      covered: false,
    );
    List<ReceiptDelivery> plan(int n) =>
        deliveredBatch(List.filled(n, fact), group: false, bound: true);
    expect(plan(65), hasLength(65));
    expect(plan(65), everyElement(ReceiptDelivery.delivered));
    for (final count in [0, 66]) {
      expect(() => plan(count), throwsRangeError);
    }
  });
}
