import 'dart:io';
import 'package:conest/src/conversation_invite_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('invitation policy selects the installed ABI when available', () {
    final expected = Platform.environment['CONEST_INVITATION_NATIVE'];
    if (expected != null) expect(nativeInviteAvailable, expected == '1');
  });
  test('only verified pending requests can accept an identity', () {
    for (final source in InviteSource.values) {
      for (var bits = 0; bits < 1024; bits++) {
        bool has(int mask) => bits & mask == mask;
        final action = inviteAction(
          source,
          current: has(1),
          own: has(2),
          known: has(4),
          pinned: has(8),
          reconnect: has(16),
          waiting: has(32),
          blocked: has(64),
          predecessor: has(128),
          member: has(256),
          requested: has(512),
        );
        final expected = switch (source) {
          _ when !has(1) => InviteAction.stale,
          InviteSource.cancel when has(36) && !has(2) => InviteAction.cancel,
          InviteSource.cancel => InviteAction.ignore,
          InviteSource.decline when has(512) && !has(2) => InviteAction.decline,
          InviteSource.decline => InviteAction.ignore,
          InviteSource.request when !has(512) => InviteAction.stale,
          InviteSource.group when has(2) || !has(256) =>
            InviteAction.outsideGroup,
          _ when has(2) => InviteAction.selfInvite,
          InviteSource.manual || InviteSource.request
              when has(28) && !has(64) =>
            InviteAction.reconnect,
          InviteSource.request when has(44) && !has(64) => InviteAction.crossed,
          _ when has(4) => InviteAction.duplicate,
          InviteSource.request when has(128) => InviteAction.acceptForReview,
          InviteSource.request => InviteAction.accept,
          _ when has(128) => InviteAction.queueForReview,
          _ => InviteAction.queue,
        };
        expect(action, expected, reason: '$source/$bits');
      }
    }
  });
}
