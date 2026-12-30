import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('file cancellation selects only the live transfer direction', () {
    final mode =
        Platform.environment['CONEST_CONVERSATION_ATTACHMENT_CANCEL_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAttachmentCancelAvailable, mode == '1');
    }
    for (final outbound in [false, true]) {
      for (var row = 0; row < 256; row++) {
        bool bit(int mask) => row & mask != 0;
        final selection = canceledParent(
          [77],
          outbound: outbound,
          claim: (_) => canceledParentClaim(
            file: bit(1),
            author: bit(2),
            recipient: bit(4),
            outbound: bit(8),
            deleted: bit(16),
            caption: bit(32),
            settled: bit(64),
            canceled: bit(128),
          ),
        );
        final expected = !bit(1) || !bit(2) || !bit(4) || outbound != bit(8)
            ? CanceledParent.missing
            : bit(16) || bit(64) || bit(128)
            ? CanceledParent.preserve
            : outbound
            ? CanceledParent.cancelOutbound
            : bit(32)
            ? CanceledParent.caption
            : CanceledParent.remove;
        expect(selection.action, expected, reason: '$outbound $row');
        expect(selection.ordinal, expected == CanceledParent.missing ? -1 : 77);
        expect(selection.duplicate, isFalse);
      }
    }
  });

  test('file cancellation checks later duplicates before choosing a row', () {
    for (final count in [2, 7, 8, 14, 15, 91]) {
      final indices = List.generate(count, (i) => 100000 + 5 * i);
      for (final selected in indices) {
        final exact = canceledParent(
          indices,
          outbound: false,
          claim: (index) => index == selected ? 39 : 6,
        );
        expect(exact, (
          action: CanceledParent.caption,
          ordinal: selected,
          duplicate: true,
        ));
      }
      final conflict = canceledParent(
        indices,
        outbound: false,
        claim: (index) =>
            index == indices.first || index == indices.last ? 7 : 6,
      );
      expect(conflict, (
        action: CanceledParent.ambiguous,
        ordinal: -1,
        duplicate: true,
      ));
    }
  });
}
