import 'package:conest/src/conversation_contacts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a retry cannot grant trust or override an archived pairing', () {
    ContactLifecycle plan(
      PairingPhase phase, {
      bool removed = false,
      bool own = false,
      bool blocked = false,
      bool pinned = true,
      bool current = true,
      bool retired = false,
      bool force = false,
      bool fresh = true,
      int elapsed = 30000000,
    }) => ContactLifecycle.decide(
      phase,
      removed: removed,
      own: own,
      blocked: blocked,
      pinned: pinned,
      current: current,
      retiredId: retired,
      force: force,
      afterRevival: fresh,
      sinceAttempt: Duration(microseconds: elapsed),
    );
    const waiting = PairingPhase.waiting;
    const closed = PairingPhase.closed;
    const active = PairingPhase.active;
    expect(plan(waiting).retry, isTrue);
    expect(plan(waiting, elapsed: 29999999).retry, isFalse);
    expect(plan(waiting, elapsed: -1).retry, isFalse);
    expect(plan(waiting, elapsed: -1, force: true).retry, isTrue);
    expect(plan(waiting, force: true, blocked: true).retry, isFalse);
    expect(plan(waiting, force: true, removed: true).retry, isFalse);
    expect(plan(waiting, fresh: false).acceptTraffic, isFalse);
    expect(plan(waiting, current: false).acceptTraffic, isFalse);
    expect(plan(waiting).acceptTraffic, isTrue);
    expect(plan(active, force: true).retry, isFalse);
    expect(plan(closed).restart, isTrue);
    expect(plan(closed, removed: true).restart, isFalse);
    expect(plan(closed, pinned: false).revive, isFalse);
    expect(plan(active, removed: true).revive, isTrue);
    expect(plan(active, blocked: true, removed: true).revive, isFalse);
    expect(plan(active, own: true, removed: true).revive, isFalse);
    expect(plan(active, own: true).archive, isFalse);
    expect(plan(active, retired: true).archive, isFalse);
    expect(plan(active, current: false).archive, isFalse);
    expect(plan(active).archive, isTrue);
  });

  test(
    'lost notices apply only to direct traffic within the reminder window',
    () {
      const window = Duration(days: 30);
      const cooldown = Duration(minutes: 10);
      const tick = Duration(microseconds: 1);
      RemovalNotice notice({
        bool retained = true,
        bool bound = true,
        bool shared = false,
        bool group = false,
        Duration age = window,
        Duration? since,
      }) => ContactLifecycle.notice(
        retained: retained,
        bound: bound,
        sharedControl: shared,
        groupTraffic: group,
        window: window,
        age: age,
        sinceReply: since,
      );
      expect(notice(), RemovalNotice.repeat);
      expect(notice(group: true), RemovalNotice.skip);
      expect(notice(shared: true), RemovalNotice.skip);
      expect(notice(bound: false), RemovalNotice.skip);
      expect(notice(since: cooldown - tick), RemovalNotice.skip);
      expect(notice(since: cooldown), RemovalNotice.repeat);
      expect(notice(age: window + tick), RemovalNotice.prune);
      expect(notice(retained: false, age: window + tick), RemovalNotice.skip);
    },
  );
}
