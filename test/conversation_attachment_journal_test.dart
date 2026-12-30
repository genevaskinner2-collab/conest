import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:conest/src/conversation_attachment_journal_plan.dart';
import 'package:conest/src/models.dart' show TransferState;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'transfer journal pages keep terminal and interrupted entries separate',
    () {
      final mode =
          Platform.environment['CONEST_CONVERSATION_ATTACHMENT_JOURNAL_NATIVE'];
      if (mode != null) {
        expect(mode, anyOf('0', '1'));
        expect(nativeConversationAttachmentJournalAvailable, mode == '1');
      }
      final claims = <int>[];
      final expected = <JournalAction>[];
      for (final state in TransferState.values) {
        for (var flags = 0; flags < 16; flags++) {
          final legacy = flags & 1 != 0;
          final original = flags & 2 != 0;
          final outgoing = flags & 4 != 0;
          final ready = flags & 8 != 0;
          claims.add(
            journalClaim(
              state: state.index,
              legacy: legacy,
              original: original,
              outbound: outgoing,
              routable: ready,
            ),
          );
          expected.add(switch (state) {
            TransferState.canceled => JournalAction.keep,
            TransferState.completed when original => JournalAction.original,
            _ when legacy && state != TransferState.completed =>
              JournalAction.migrate,
            TransferState.preparing => JournalAction.interrupted,
            _ when !ready => JournalAction.drop,
            _ when outgoing => JournalAction.outgoing,
            _ => JournalAction.incoming,
          });
        }
      }
      expect(claims, hasLength(176));
      for (var offset = 0; offset < 7; offset++) {
        final length = claims.length - offset;
        var visits = 0;
        final page = JournalPlan(length, (i) {
          expect(i, visits++);
          return claims[i + offset];
        });
        expect(visits, length);
        expect(page.hasLegacy, isTrue);
        expect([
          for (var i = 0; i < length; i++) page[i],
        ], expected.skip(offset));
      }
      expect(JournalPlan(0, (_) => fail('empty')).hasLegacy, isFalse);
      expect(JournalPlan(10, (_) => 8).hasLegacy, isFalse);
      for (final invalid in [-1, 11, 127, 256]) {
        expect(() => JournalPlan(1, (_) => invalid), throwsStateError);
      }
    },
  );

  test('only an exact direct journal claim changes a pending message', () {
    var checked = 0;
    for (final parent in CanceledParent.values) {
      for (var flags = 0; flags < 32; flags++) {
        final outgoing = flags & 2 != 0;
        final legacy = flags & 16 != 0;
        final actual = settleJournal(
          parent: parent,
          duplicate: flags & 1 != 0,
          outbound: outgoing,
          unique: flags & 4 != 0,
          direct: flags & 8 != 0,
          legacy: legacy,
        );
        final expected = switch (parent) {
          _ when flags & 13 != 12 => JournalAction.drop,
          CanceledParent.cancelOutbound when outgoing =>
            legacy ? JournalAction.cancel : JournalAction.fail,
          CanceledParent.caption || CanceledParent.remove
              when !outgoing && legacy =>
            JournalAction.cancel,
          _ => JournalAction.drop,
        };
        expect(actual, expected, reason: '$parent $flags');
        checked++;
      }
    }
    expect(checked, 192);
  });
}
