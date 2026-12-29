import 'package:conest/src/history_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('receipt header binding and batch limits preserve wire order', () {
    Iterable<String> targets(Object? header, Object? receipt, Object? id) =>
        receiptTargets(
          header: header,
          receipt: receipt,
          primary: id,
          named: [
            'b',
            'a',
            9,
            '',
            null,
            'b',
            'x' * 161,
            'c',
            ...List.filled(56, 'a'),
            'outside',
          ],
        );
    expect(targets('a', 'delivered', 'a'), ['a', 'b', 'c']);
    expect(targets('a', 'read', 'a'), ['a']);
    expect(targets('b', 'delivered', 'a'), isEmpty);
    expect(targets(null, 'read', null), isEmpty);
    expect(targets(123, 'delivered', 123), isEmpty);
    expect(targets('a', 'unknown', 'a'), isEmpty);
  });

  ReceiptAction action({
    bool group = false,
    bool primary = true,
    bool read = false,
    bool bound = true,
    bool known = true,
    bool outbound = true,
    bool file = false,
    ReceiptState? state = ReceiptState.pending,
  }) => admitReceipt(
    group: group,
    primary: primary,
    read: read,
    bound: bound,
    known: known,
    outbound: outbound,
    file: file,
    state: state,
  );

  test(
    'wrong-chat, inbound and unassigned receipts cannot confirm a route',
    () {
      expect(action(bound: false), ReceiptAction.reject);
      expect(action(group: true, bound: false), ReceiptAction.reject);
      expect(action(group: true, state: null), ReceiptAction.reject);
      expect(action(outbound: false), ReceiptAction.reject);
      expect(action(primary: false, read: true), ReceiptAction.reject);
      expect(action(primary: false), ReceiptAction.record);
      expect(action(group: true, primary: false), ReceiptAction.record);
      for (final group in [true, false]) {
        for (final primary in [true, false]) {
          for (final bound in [true, false]) {
            for (final read in [true, false]) {
              final result = action(
                group: group,
                primary: primary,
                bound: bound,
                read: read,
                known: false,
                outbound: false,
                state: null,
              );
              expect(
                result,
                !group && primary && bound && !read
                    ? ReceiptAction.control
                    : ReceiptAction.reject,
              );
            }
          }
        }
      }
    },
  );

  test('reading a caption preserves the independent download protocol', () {
    for (final group in [true, false]) {
      expect(
        action(group: group, file: true),
        group ? ReceiptAction.record : ReceiptAction.reject,
      );
      for (final state in ReceiptState.values) {
        final complete =
            state == ReceiptState.delivered ||
            state == ReceiptState.read ||
            (group &&
                (state == ReceiptState.canceled ||
                    state == ReceiptState.failed));
        expect(
          action(group: group, read: true, state: state, file: true),
          complete ? ReceiptAction.record : ReceiptAction.priorOnly,
        );
      }
    }
  });
}
