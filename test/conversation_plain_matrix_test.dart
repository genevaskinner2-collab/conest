import 'package:conest/src/conversation_plain_matrix.dart';
import 'package:conest/src/conversation_receipts.dart' show ReceiptState;
import 'package:flutter_test/flutter_test.dart';

void main() {
  PlainMatrixAction action(
    PlainMatrixStage stage, {
    ReceiptState state = ReceiptState.pending,
    bool owned = true,
    bool text = true,
    bool linked = true,
    bool busy = true,
    bool plain = true,
    bool unchanged = true,
  }) => plainMatrixAction(
    stage,
    state,
    owned: owned,
    text: text,
    linked: linked,
    busy: busy,
    plain: plain,
    unchanged: unchanged,
  );

  test('a direct text is offered once and rechecked after the room opens', () {
    const offer = PlainMatrixStage.offer;
    const handoff = PlainMatrixStage.handoff;
    const refused = PlainMatrixAction.refuse;
    expect(action(offer, busy: false, plain: false), PlainMatrixAction.claim);
    expect(action(offer, busy: false), refused);
    expect(action(offer, plain: false), refused);
    expect(action(handoff), PlainMatrixAction.dispatch);
    expect(action(handoff, linked: false), refused);
    expect(action(handoff, owned: false), refused);
    expect(action(handoff, text: false), refused);
    expect(action(handoff, unchanged: false), refused);
    expect(action(handoff, state: ReceiptState.delivered), refused);
  });

  test(
    'an old Matrix result cannot revive, release or downgrade a message',
    () {
      const done = PlainMatrixStage.complete;
      const fail = PlainMatrixStage.failed;
      expect(action(done), PlainMatrixAction.relayed);
      expect(action(done, state: ReceiptState.read), PlainMatrixAction.retain);
      expect(
        action(done, state: ReceiptState.canceled),
        PlainMatrixAction.refuse,
      );
      expect(action(done, unchanged: false), PlainMatrixAction.refuse);
      expect(action(done, owned: false), PlainMatrixAction.refuse);
      expect(action(fail, linked: false), PlainMatrixAction.release);
      expect(action(fail, owned: false), PlainMatrixAction.refuse);
      expect(
        action(fail, state: ReceiptState.delivered),
        PlainMatrixAction.refuse,
      );
    },
  );
}
