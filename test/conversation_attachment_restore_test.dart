import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:conest/src/conversation_attachment_restore_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('partial recovery checks the owner before and after the disk probe', () {
    final mode =
        Platform.environment['CONEST_CONVERSATION_ATTACHMENT_RESTORE_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAttachmentRestoreAvailable, mode == '1');
    }
    for (final parent in CanceledParent.values) {
      for (var mask = 0; mask < 64; mask++) {
        bool bit(int flag) => mask & flag != 0;
        PartialAction project(PartialObservation seen) => partialAction(
          seen,
          parent: parent,
          live: bit(1),
          authorized: bit(2),
          own: bit(4),
          duplicate: bit(8),
          paused: bit(16),
          waiting: bit(32),
        );
        if (!bit(1)) {
          expect(
            PartialObservation.values.map(project),
            everyElement(PartialAction.stop),
          );
          continue;
        }
        final direct =
            parent == CanceledParent.caption || parent == CanceledParent.remove;
        final allowed = bit(2) && (bit(4) || direct);
        final owned = allowed && !bit(8);
        expect(project(PartialObservation.noPartial), PartialAction.prompt);
        expect(project(PartialObservation.unbound), PartialAction.reset);
        expect(project(PartialObservation.finalBitmap), PartialAction.verify);
        expect(
          project(PartialObservation.invalidBitmap),
          PartialAction.restart,
        );
        expect(
          project(PartialObservation.canonical),
          owned ? PartialAction.inspect : PartialAction.hold,
        );
        expect(
          project(PartialObservation.missing),
          owned ? PartialAction.reset : PartialAction.hold,
        );
        expect(
          project(PartialObservation.wrongLength),
          owned ? PartialAction.retireInvalid : PartialAction.hold,
        );
        expect(
          project(PartialObservation.ready),
          !owned || bit(32)
              ? PartialAction.hold
              : bit(16)
              ? PartialAction.pause
              : PartialAction.resume,
        );
        expect(
          project(PartialObservation.cancel),
          !allowed
              ? PartialAction.cancelLocal
              : bit(4)
              ? PartialAction.cancelOwn
              : PartialAction.cancelDirect,
        );
      }
    }
  });
}
