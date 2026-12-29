import 'dart:io';
import 'package:conest/src/conversation_route_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('contact routing uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_CONTACT_ROUTE_NATIVE'];
    if (expected != null) expect(nativeContactRouteAvailable, expected == '1');
  });
  test('a heartbeat echo and a cable proof require the original request', () {
    for (var bits = 0; bits < 2048; bits++) {
      bool has(int mask) => bits & mask == mask;
      final plan = RouteObservation.decide(
        current: has(1),
        request: has(2),
        tagged: has(4),
        pending: has(8),
        matched: has(16),
        cable: has(32),
        awaiting: has(64),
        proved: has(128),
        live: has(256),
        heartbeat: has(512),
        cablePending: has(1024),
      );
      final echo = !has(2) && has(4);
      final valid =
          has(1) &&
          (has(2) ||
              (bits & (1024 | 32) != 0
                  ? has(4 | 8 | 16 | 32 | 64 | 1024)
                  : !has(4 | 8) || has(16)));
      final proof = valid && echo && has(32 | 128);
      final roundTrip = valid && echo && has(8 | 16);
      expect(plan.accepted, valid);
      expect(plan.reply, valid && has(2));
      expect(plan.clock, valid && !echo && has(256));
      expect(plan.correlated, roundTrip);
      expect(plan.proveCable, proof);
      expect(plan.heartbeat, roundTrip && has(512));
      expect(plan.learnPorts, valid && (!has(32) || proof || has(2)));
    }
  });
  test('verified profiles keep newer features and preserve empty bio', () {
    for (final incoming in [0, 1, 2]) {
      for (var bits = 0; bits < 512; bits++) {
        bool has(int mask) => bits & mask == mask;
        final plan = ProfileMerge.decide(
          allowed: has(1),
          sameIdentity: has(2),
          pinned: has(4),
          signed: has(8),
          verified: has(16),
          advertised: has(32),
          changed: has(64),
          featuresChanged: has(128),
          bio: has(256),
          current: 1,
          incoming: incoming,
        );
        final features = has(32) && incoming >= 1;
        final verify = has(8) && !has(16);
        final action = switch (bits) {
          _ when !has(3) => ProfileAction.reject,
          _ when !has(4) => ProfileAction.reverify,
          _ when verify || has(64) || features && (incoming > 1 || has(128)) =>
            ProfileAction.merge,
          _ => ProfileAction.reuse,
        };
        expect(plan.action, action);
        expect(plan.bio, action == ProfileAction.merge && has(256));
        expect(plan.verify, action == ProfileAction.merge && verify);
        expect(plan.features, action == ProfileAction.merge && features);
      }
    }
  });
  test('probe leases avoid joined-key collisions, bound count and expire', () {
    final probes = PendingRouteProbes<Object>(capacity: 2);
    final start = DateTime.utc(2026, 1, 1);
    final next = start.add(const Duration(seconds: 1));
    const a = ('a|b', 'c'), b = ('a', 'b|c'), c = ('b', 'a');
    final first = Object(), second = Object(), third = Object();
    probes.add(a, first, next);
    probes.add(b, second, start);
    expect(probes.get(a, start), same(first));
    expect(probes.get(b, start), same(second));
    probes.add(a, third, next);
    probes.removeIfSame(a, first);
    expect(probes.get(a, start), same(third));
    probes.add(c, first, start);
    expect(probes.length, 2);
    expect(probes.get(b, start), isNull);
    probes.prune(next);
    expect(probes.get(c, next), isNull);
    expect(probes.length, 1);
    expect(probes.get(a, next), same(third));
    expect(probes.get(a, next.add(const Duration(microseconds: 1))), isNull);
    probes.add(a, first, next);
    probes.add(b, second, next);
    probes.retire({'a|b'});
    expect(probes.get(a, start), isNull);
    expect(probes.get(b, start), same(second));
    probes.clear();
    expect(probes.length, 0);
  });
}
