import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:conest/src/conversation_attachment_manual_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('manual attachment decisions require the current offer and phase', () {
    final mode =
        Platform.environment['CONEST_CONVERSATION_ATTACHMENT_MANUAL_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAttachmentManualAvailable, mode == '1');
    }
    for (final step in ManualFileStep.values) {
      for (final parent in CanceledParent.values) {
        for (var mask = 0; mask <= 255; mask++) {
          bool bit(int flag) => mask & flag != 0;
          final action = manualFileAction(
            step,
            parent: parent,
            live: bit(1),
            waiting: bit(2),
            authorized: bit(4),
            own: bit(8),
            duplicate: bit(16),
            partial: bit(32),
            large: bit(64),
            direct: bit(128),
          );
          final prompt = bit(1) && bit(2);
          final matching =
              bit(4) &&
              (bit(8) ||
                  parent == CanceledParent.caption ||
                  parent == CanceledParent.remove);
          final canStart = matching && !bit(16);
          final route = !bit(64) || bit(128);
          final expected = switch (step) {
            ManualFileStep.reject when prompt && !matching =>
              ManualFileAction.forget,
            ManualFileStep.reject when prompt && bit(8) =>
              ManualFileAction.declineOwn,
            ManualFileStep.reject when prompt => ManualFileAction.decline,
            ManualFileStep.approve when prompt && canStart && bit(32) =>
              ManualFileAction.resume,
            ManualFileStep.approve when prompt && canStart =>
              ManualFileAction.allocate,
            ManualFileStep.prepared when prompt && canStart && !bit(32) =>
              ManualFileAction.waitForStorage,
            ManualFileStep.prepared when prompt && canStart && route =>
              ManualFileAction.save,
            ManualFileStep.prepared when prompt && canStart =>
              ManualFileAction.saveForDirect,
            ManualFileStep.saved
                when bit(1) && !bit(2) && bit(32) && canStart && route =>
              ManualFileAction.request,
            _ => ManualFileAction.stop,
          };
          expect(action, expected, reason: '$step $parent $mask');
        }
      }
    }
  });
}
