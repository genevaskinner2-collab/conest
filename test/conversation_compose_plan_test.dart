import 'dart:io';

import 'package:conest/src/conversation_compose_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('compose selects the installed ABI when available', () {
    final expected = Platform.environment['CONEST_COMPOSE_NATIVE'];
    if (expected != null) expect(nativeComposeAvailable, expected == '1');
  });

  test('compose preserves both local staging and current ownership', () {
    for (final step in ComposeStep.values) {
      for (var bits = 0; bits < 512; bits++) {
        bool all(int mask) => bits & mask == mask;
        bool none(int mask) => bits & mask == 0;
        final policy = composeAction(
          step,
          owner: all(1),
          matching: all(2),
          saved: all(4),
          eligible: all(8),
          accepted: all(16),
          explicit: all(32),
          current: all(64),
          pending: all(128),
          file: all(256),
        );
        final expected = switch (step) {
          ComposeStep.stage when !all(3) || all(256) => ComposeAction.reject,
          ComposeStep.stage when all(4) => ComposeAction.save,
          ComposeStep.stage when all(24) => ComposeAction.send,
          ComposeStep.stage when all(8) && none(32) => ComposeAction.hold,
          ComposeStep.stage => ComposeAction.reject,
          ComposeStep.cancel when !all(67) => ComposeAction.reject,
          ComposeStep.cancel when none(128) => ComposeAction.notPending,
          ComposeStep.cancel when all(280) && none(4) =>
            ComposeAction.cancelFile,
          ComposeStep.cancel => ComposeAction.cancel,
          _ when !all(219) || !none(260) => ComposeAction.ignore,
          ComposeStep.dispatch => ComposeAction.send,
          ComposeStep.failed => ComposeAction.retry,
        };
        expect(policy, expected, reason: '$step on $bits');
      }
    }
  });
}
