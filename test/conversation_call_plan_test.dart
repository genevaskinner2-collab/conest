import 'dart:async';
import 'dart:io';
import 'package:conest/src/conversation_call_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  CallPlan check(String action, int mask, [int age = 0]) => planCall(
    action,
    outbound: mask & 1 != 0,
    authorized: mask & 2 != 0,
    active: mask & 4 != 0,
    enabled: mask & 8 != 0,
    media: mask & 16 != 0,
    capable: mask & 32 != 0,
    foregroundAllowed: mask & 64 != 0,
    originator: mask & 128 != 0,
    ringing: mask & 256 != 0,
    ageMicros: age,
  );

  test('only current outgoing invitations remain deliverable', () {
    final native = Platform.environment['CONEST_CONVERSATION_CALL_NATIVE'];
    if (native != null) expect(nativeConversationCallsAvailable, native == '1');
    for (var mask = 0; mask < 512; mask++) {
      final result = check('invite', mask);
      if (mask & 1 == 1) {
        expect(result == CallPlan.send, mask & 447 == 447);
      } else {
        expect(result == CallPlan.receive, mask & 122 == 122);
      }
    }
    expect(check('invite', 510 ^ 8), CallPlan.disabled);
    expect(check('invite', 510 ^ 16), CallPlan.noMedia);
    expect(check('invite', 510 ^ 32), CallPlan.refresh);
    expect(check('invite', 510 ^ 64), CallPlan.busy);
    for (final edge in [-5000000, 45000000]) {
      expect(check('invite', 510, edge), CallPlan.receive);
      expect(check('invite', 511, edge), CallPlan.send);
      expect(check('invite', 510, edge + edge.sign), CallPlan.acknowledge);
      expect(check('invite', 511, edge + edge.sign), CallPlan.ignore);
    }
  });

  test('a terminal reply may outlive local teardown', () {
    for (final action in ['busy', 'reject', 'cancel', 'hangup']) {
      expect(check(action, 3), CallPlan.send);
      expect(check(action, 6), CallPlan.finish);
      expect(check(action, 1), CallPlan.ignore);
      expect(check(action, 2), CallPlan.ignore);
    }
    for (final action in ['mute', 'unmute', 'accept']) {
      expect(check(action, 3), CallPlan.ignore);
      expect(check(action, 7), CallPlan.send);
    }
    expect(check('accept', 7 | 128), CallPlan.ignore);
    expect(check('accept', 6), CallPlan.answer);
    expect(check('unknown', 511), CallPlan.ignore);
  });

  test(
    'retired reply workers cannot spend the next profile allowance',
    () async {
      final retired = ConversationReplies();
      final live = ConversationReplies();
      final old = Completer<void>();
      final fresh = Completer<void>();
      final errors = <Object>[];
      for (var i = 0; i < 64; i++) {
        expect(retired.start(() => old.future, errors.add), isTrue);
      }
      expect(retired.start(() => old.future, errors.add), isFalse);
      retired.retire();
      for (var i = 0; i < 64; i++) {
        expect(live.start(() => fresh.future, errors.add), isTrue);
      }
      old.completeError(StateError('retired'));
      await Future<void>.delayed(Duration.zero);
      expect(errors, isEmpty);
      expect(retired.start(() => fresh.future, errors.add), isFalse);
      expect(live.start(() => fresh.future, errors.add), isFalse);
      fresh.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        live.start(() async {
          throw StateError('current');
        }, errors.add),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(errors, hasLength(1));
    },
  );
}
