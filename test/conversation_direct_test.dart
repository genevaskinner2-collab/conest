import 'dart:io';

import 'package:conest/src/conversation_direct_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('direct copy admits only a live sender and a compatible row', () {
    final mode = Platform.environment['CONEST_CONVERSATION_DIRECT_NATIVE'];
    if (mode != null) {
      expect(nativeConversationDirectAvailable, mode == '1');
    }
    for (final stage in DirectStage.values) {
      for (var flags = 0; flags < 64; flags++) {
        bool has(int bit) => flags & bit != 0;
        final action = planDirectCopy(
          stage,
          current: has(1),
          sender: has(2),
          deleted: has(4),
          known: has(8),
          conflict: has(16),
          preview: has(32),
        );
        final expected = switch ((stage, flags)) {
          _ when !has(1) => DirectAction.retry,
          _ when has(4) || has(16) => DirectAction.discard,
          (DirectStage.previewed, _) when !has(2) => DirectAction.retry,
          _ when !has(2) => DirectAction.discard,
          (DirectStage.published, _) when has(8) => DirectAction.notify,
          (DirectStage.acknowledged, _) when has(8) => DirectAction.record,
          (DirectStage.published || DirectStage.acknowledged, _) =>
            DirectAction.retry,
          _ when has(8) => DirectAction.acknowledge,
          (DirectStage.decoded, _) when has(32) => DirectAction.preview,
          _ => DirectAction.append,
        };
        expect(action, expected, reason: '$stage flags=$flags');
      }
    }
  });
}
