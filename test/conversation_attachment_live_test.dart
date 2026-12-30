import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:conest/src/conversation_attachment_live_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('live offer policy requires a matching attempt at each handoff', () {
    final mode =
        Platform.environment['CONEST_CONVERSATION_ATTACHMENT_LIVE_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAttachmentLiveAvailable, mode == '1');
    }
    var checked = 0;
    for (final parent in CanceledParent.values) {
      for (var flags = 0; flags < 1024; flags++) {
        bool has(int bit) => flags & bit == bit;
        final exact = parent == CanceledParent.cancelOutbound && !has(64);
        for (final step in LiveFileStep.values) {
          final actual = liveFileAction(
            step,
            parent: parent,
            live: has(1),
            session: has(2),
            recipient: has(4),
            accepted: has(8),
            active: has(16),
            paused: has(32),
            duplicate: has(64),
            changed: has(128),
            edited: has(256),
            preparing: has(512),
          );
          final expected = switch (step) {
            _ when !has(1) => LiveFileAction.stop,
            LiveFileStep.copy when has(518) && exact => LiveFileAction.prepare,
            LiveFileStep.copy => LiveFileAction.stop,
            LiveFileStep.discard when !has(514) => LiveFileAction.stop,
            LiveFileStep.discard =>
              exact ? LiveFileAction.dropRow : LiveFileAction.dropJournal,
            _ when has(512) || !has(2) => LiveFileAction.detach,
            _ when !exact => LiveFileAction.release,
            _ when !has(4) => LiveFileAction.retire,
            _ when has(32) => LiveFileAction.stop,
            LiveFileStep.enqueue || LiveFileStep.retry => LiveFileAction.queue,
            _ when !has(24) => LiveFileAction.stop,
            LiveFileStep.accepted when has(384) => LiveFileAction.correct,
            LiveFileStep.accepted => LiveFileAction.confirm,
            _ when has(128) => LiveFileAction.rebuild,
            LiveFileStep.offer => LiveFileAction.send,
            LiveFileStep.failed => LiveFileAction.backoff,
          };
          if (actual != expected) {
            fail('$parent $step $flags expected $expected, got $actual');
          }
          checked++;
        }
      }
    }
    expect(checked, 43008);
  });
}
