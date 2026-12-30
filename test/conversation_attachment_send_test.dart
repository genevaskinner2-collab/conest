import 'dart:io';

import 'package:conest/src/conversation_attachment_cancel_plan.dart';
import 'package:conest/src/conversation_attachment_send_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('outgoing file scope survives source, recipient and pause changes', () {
    final mode =
        Platform.environment['CONEST_CONVERSATION_ATTACHMENT_SEND_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAttachmentSendAvailable, mode == '1');
    }
    var checked = 0;
    for (final parent in CanceledParent.values) {
      for (var mask = 0; mask < 4096; mask++) {
        bool bit(int flag) => mask & flag != 0;
        final matching =
            parent == CanceledParent.cancelOutbound && !bit(8) && !bit(16);
        final queued = bit(128) ? SendFileAction.pause : SendFileAction.queue;
        final observe = !bit(1)
            ? SendFileAction.stop
            : bit(32)
            ? SendFileAction.keep
            : bit(16)
            ? SendFileAction.linked
            : !matching || !bit(2)
            ? SendFileAction.hold
            : !bit(4)
            ? SendFileAction.retire
            : !bit(2048)
            ? SendFileAction.hold
            : null;
        for (final step in SendFileStep.values) {
          final actual = sendFileAction(
            step,
            parent: parent,
            live: bit(1),
            source: bit(2),
            recipient: bit(4),
            duplicate: bit(8),
            linked: bit(16),
            completed: bit(32),
            legacy: bit(64),
            paused: bit(128),
            failed: bit(256),
            relay: bit(512),
            send: bit(1024),
            compose: bit(2048),
          );
          final expected = switch (step) {
            SendFileStep.cancel ||
            SendFileStep.cancelPreparation when !bit(1) => SendFileAction.stop,
            SendFileStep.cancel || SendFileStep.cancelPreparation
                when !matching || bit(32) =>
              SendFileAction.cancelLocal,
            SendFileStep.cancelPreparation => SendFileAction.cancelQuiet,
            SendFileStep.cancel when !bit(2) => SendFileAction.cancelLocal,
            SendFileStep.cancel when bit(4) && bit(1024) =>
              SendFileAction.cancelPeer,
            SendFileStep.cancel => SendFileAction.cancelQuiet,
            SendFileStep.journal =>
              observe ??
                  (bit(64) ? SendFileAction.pin : SendFileAction.inspect),
            SendFileStep.missing =>
              observe ??
                  (bit(512)
                      ? SendFileAction.recoverRelay
                      : SendFileAction.missing),
            SendFileStep.changed => observe ?? SendFileAction.changed,
            SendFileStep.present => observe ?? queued,
            SendFileStep.promoted when !bit(256) => observe ?? queued,
            SendFileStep.promoted =>
              observe ??
                  (bit(128)
                      ? SendFileAction.restorePause
                      : SendFileAction.reconnect),
          };
          if (actual != expected) {
            fail('$parent $step $mask expected $expected, got $actual');
          }
          checked++;
        }
      }
    }
    expect(checked, 172032);
  });
}
