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

  test('group gateway grants and explicit rejoins respect local removal', () {
    final native = Platform.environment['CONEST_MEMBERSHIP_RETRY_NATIVE'];
    if (native != null) expect(nativeGroupAccessAvailable, native == '1');
    for (var flags = 0; flags < 256; flags++) {
      bool has(int bit) => flags & bit != 0;
      final access = groupAccess(
        hidden: has(1),
        dissolved: has(2),
        removed: has(4),
        active: has(8),
        account: has(16),
        gatewayMember: has(32),
        gatewayLinked: has(64),
        newerMembership: has(128),
      );
      final allowed = !has(2) && !has(4);
      final member = allowed && has(8);
      final visible = !has(1) || (member && has(128));
      expect(access != GroupAccess.hidden, visible, reason: 'flags $flags');
      expect(
        access == GroupAccess.member,
        visible && member,
        reason: 'flags $flags',
      );
      expect(
        access == GroupAccess.gateway,
        visible && allowed && !member && !has(16) && has(32) && has(64),
        reason: 'flags $flags',
      );
    }
  });

  test('a leave cannot advance a roster or withdraw a newer admission', () {
    final native = Platform.environment['CONEST_MEMBERSHIP_RETRY_NATIVE'];
    if (native != null) {
      expect(nativeGroupDepartureAvailable, native == '1');
    }
    GroupDeparture plan({
      bool active = true,
      bool account = false,
      bool owner = true,
      bool fromOwner = false,
      bool bound = false,
      bool matches = false,
      bool retry = false,
      bool departed = false,
      int? claimed = 4,
    }) => groupDeparture(
      version: 3,
      current: active,
      fromOwner: fromOwner,
      account: account,
      owner: owner,
      bound: bound,
      matches: matches,
      retry: retry,
      departed: departed,
      claimed: claimed,
    );
    expect(plan(), GroupDeparture.legacy);
    expect(plan(claimed: null), GroupDeparture.legacy);
    expect(plan(claimed: -1), GroupDeparture.reject);
    expect(plan(claimed: 3), GroupDeparture.reject);
    expect(plan(claimed: 1 << 52), GroupDeparture.reject);
    expect(plan(active: false), GroupDeparture.reject);
    expect(plan(fromOwner: true), GroupDeparture.reject);
    expect(plan(bound: true), GroupDeparture.reject);
    expect(plan(bound: true, matches: true, claimed: 2), GroupDeparture.legacy);
    expect(plan(account: true, owner: false), GroupDeparture.reject);
    expect(plan(account: true, claimed: 1 << 52), GroupDeparture.signed);
    for (final departed in [true, false]) {
      for (final matches in [true, false]) {
        for (final claim in [2, 3, 4]) {
          final result = plan(
            retry: true,
            bound: true,
            matches: matches,
            departed: departed,
            claimed: claim,
          );
          expect(
            result == GroupDeparture.retry,
            departed && matches && claim == 3,
          );
        }
      }
    }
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
