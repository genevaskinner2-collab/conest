import 'dart:io';

import 'package:conest/src/conversation_membership_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  MembershipAction plan({
    int? live = 3,
    int attempts = 1,
    int us = 5000000,
    bool force = false,
    bool active = true,
    bool departing = false,
    bool pinned = false,
    bool blocked = false,
  }) => planMembershipRetry(
    queued: 2,
    live: live,
    attempts: attempts,
    elapsed: Duration(microseconds: us),
    active: active,
    departing: departing,
    pinned: pinned,
    blocked: blocked,
    force: force,
  );

  test('only authorized current members can advance to newer rosters', () {
    final native = Platform.environment['CONEST_MEMBERSHIP_RETRY_NATIVE'];
    if (native != null) expect(nativeMembershipRetryAvailable, native == '1');
    expect(plan(), MembershipAction.current);
    expect(
      plan(active: false, departing: true, live: 2),
      MembershipAction.current,
    );
    expect(plan(active: false, departing: true), MembershipAction.retire);
    expect(
      plan(active: false, departing: true, pinned: true),
      MembershipAction.signedDeparture,
    );
    expect(plan(active: false, force: true), MembershipAction.retire);
    expect(plan(live: null), MembershipAction.retire);
    expect(plan(live: 1), MembershipAction.hold);
    expect(plan(active: true, departing: true), MembershipAction.hold);
  });

  test('a forced retry respects authorization, attempt caps and rollback', () {
    expect(plan(us: 4999999), MembershipAction.hold);
    expect(plan(us: -1, force: true), MembershipAction.current);
    expect(plan(attempts: 2, us: 14999999), MembershipAction.hold);
    expect(plan(attempts: 2, us: 15000000), MembershipAction.current);
    expect(plan(force: true, attempts: 50), MembershipAction.hold);
    expect(plan(force: true, blocked: true), MembershipAction.hold);
    expect(plan(force: true, live: 1), MembershipAction.hold);
  });

  test('a replaced membership ticket survives reordered acknowledgments', () {
    expect(changeMembershipTicket(previous: null, incoming: 1), isTrue);
    expect(changeMembershipTicket(previous: 3, incoming: 2), isFalse);
    expect(changeMembershipTicket(previous: 3, incoming: 3), isTrue);
    expect(
      changeMembershipTicket(previous: 3, incoming: 3, ack: true),
      isFalse,
    );
    expect(
      changeMembershipTicket(previous: 3, incoming: 1, ack: true, exact: true),
      isFalse,
    );
    expect(
      changeMembershipTicket(previous: 3, incoming: 3, ack: true, exact: true),
      isTrue,
    );
  });
}
