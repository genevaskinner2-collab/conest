import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/models.dart';
import 'package:conest/src/route_health_tracker.dart';

void main() {
  group('RouteHealthTracker', () {
    late DateTime now;
    late RouteHealthTracker tracker;
    final lanRoute = PeerEndpoint(
      kind: PeerRouteKind.lan,
      host: '10.0.0.1',
      port: 7117,
      protocol: PeerRouteProtocol.tcp,
    );
    final relayRoute = PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'relay.example',
      port: 7117,
      protocol: PeerRouteProtocol.tcp,
    );

    setUp(() {
      now = DateTime.utc(2026, 5, 17, 12);
      tracker = RouteHealthTracker(nowProvider: () => now);
    });

    test('learning a failed store identity never rewinds newer results', () {
      tracker.recordFailure(relayRoute, error: 'store refused');
      final failed = tracker.healthFor(relayRoute)!;
      final until = tracker.runtimeFor(relayRoute)!.backoffUntil;
      now = now.add(const Duration(seconds: 1));
      tracker.identifyFailure(failed, 'relay');
      final identified = tracker.healthFor(relayRoute)!;
      expect(identified.available, isFalse);
      expect(identified.relayInstanceId, 'relay');
      expect(identified.checkedAt, failed.checkedAt);
      expect(identified.error, failed.error);
      expect(tracker.runtimeFor(relayRoute)!.backoffUntil, until);
      tracker.recordFailure(relayRoute, error: 'second attempt');
      final second = tracker.healthFor(relayRoute);
      tracker.identifyFailure(failed, 'late');
      expect(tracker.healthFor(relayRoute), same(second));
      tracker.recordSuccess(relayRoute, fetch: false);
      final current = tracker.healthFor(relayRoute);
      tracker.identifyFailure(failed, 'late');
      expect(tracker.healthFor(relayRoute), same(current));
      expect(tracker.runtimeFor(relayRoute)!.backoffUntil, isNull);
    });

    test('a fresh route is eligible and has no health entry', () {
      expect(tracker.isEligibleNow(lanRoute), isTrue);
      expect(tracker.healthFor(lanRoute), isNull);
    });

    test('only interface or profile invalidation retires probes', () {
      final before = tracker.generation;
      tracker.recordSuccess(lanRoute);
      tracker.recordFailure(relayRoute);
      expect(tracker.generation, same(before));
      tracker.clearBackoffWindows();
      final switched = tracker.generation;
      expect(switched, isNot(same(before)));
      tracker.forgetLanRoutes();
      final relisted = tracker.generation;
      expect(relisted, isNot(same(switched)));
      expect(tracker.healthFor(lanRoute), isNull);
      expect(tracker.healthFor(relayRoute), isNotNull);
      tracker.clear();
      expect(tracker.generation, isNot(same(relisted)));
    });

    test(
      'recordFailure marks the route backed off with an escalating window',
      () {
        tracker.recordFailure(lanRoute, error: 'boom');
        expect(tracker.isBackedOff(lanRoute), isTrue);
        // First-failure backoff for LAN is 5s — advancing past clears it.
        now = now.add(const Duration(seconds: 6));
        expect(tracker.isBackedOff(lanRoute), isFalse);

        // Second failure escalates to 15s.
        tracker.recordFailure(lanRoute);
        expect(
          tracker.backoffDurationFor(lanRoute, failureStreak: 2),
          const Duration(seconds: 15),
        );
        // Third escalates to 30s, fourth+ caps at 60s.
        expect(
          tracker.backoffDurationFor(lanRoute, failureStreak: 3),
          const Duration(seconds: 30),
        );
        expect(
          tracker.backoffDurationFor(lanRoute, failureStreak: 4),
          const Duration(seconds: 60),
        );
      },
    );

    test('a relay waiting out its rate limit backs off just that long, '
        'and its failure streak does not grow', () {
      final pausedUntil = now.add(const Duration(seconds: 30));
      tracker.rateLimitedUntil = (route) =>
          route.routeKey == relayRoute.routeKey ? pausedUntil : null;
      for (var i = 0; i < 4; i++) {
        tracker.recordFailure(relayRoute, error: 'waits out its rate limit');
      }
      expect(tracker.runtimeFor(relayRoute)!.failureStreak, 0);
      expect(tracker.runtimeFor(relayRoute)!.backoffUntil, pausedUntil);
      now = pausedUntil.add(const Duration(seconds: 1));
      expect(tracker.isEligibleNow(relayRoute), isTrue);
      // Once the pause is over, failures count again.
      tracker.rateLimitedUntil = (_) => null;
      tracker.recordFailure(relayRoute, error: 'boom');
      expect(tracker.runtimeFor(relayRoute)!.failureStreak, 1);
    });

    test('recordSuccess clears the backoff and seeds a healthy cache', () {
      tracker.recordFailure(lanRoute);
      expect(tracker.isBackedOff(lanRoute), isTrue);

      tracker.recordSuccess(lanRoute, fetch: true);
      expect(tracker.isBackedOff(lanRoute), isFalse);
      expect(tracker.hasFreshHealthyCache(lanRoute), isTrue);
      expect(tracker.hasRecentRouteSuccess(lanRoute), isTrue);
    });

    test('clock correction excludes future probes until their exact time', () {
      const step = Duration(microseconds: 1);
      for (final route in [lanRoute, relayRoute]) {
        final observed = now;
        tracker.recordSuccess(route, fetch: true);
        now = observed.subtract(step);
        expect(tracker.hasFreshHealthyCache(route), isFalse);
        expect(tracker.hasRecentRouteSuccess(route), isFalse);
        now = observed;
        expect(tracker.hasFreshHealthyCache(route), isTrue);
        expect(tracker.hasRecentRouteSuccess(route), isTrue);
        now = observed.add(tracker.healthCacheTtlFor(route));
        expect(tracker.hasFreshHealthyCache(route), isTrue);
        now = now.add(step);
        expect(tracker.hasFreshHealthyCache(route), isFalse);
        now = observed.add(tracker.recentRouteSuccessTtlFor(route));
        expect(tracker.hasRecentRouteSuccess(route), isTrue);
        now = now.add(step);
        expect(tracker.hasRecentRouteSuccess(route), isFalse);
      }
    });

    test('clock correction retains an independent success and rate limit', () {
      final future = now.add(const Duration(hours: 1));
      for (final fetch in [true, false]) {
        tracker.recordSuccess(relayRoute, fetch: fetch, at: future);
        tracker.recordSuccess(relayRoute, fetch: !fetch);
        expect(tracker.lastSuccessAt(relayRoute), now);
        expect(tracker.hasRecentRouteSuccess(relayRoute), isTrue);
        tracker.rateLimitedUntil = (_) => future;
        tracker.recordFailure(relayRoute);
        expect(tracker.isEligibleNow(relayRoute), isFalse);
        expect(tracker.runtimeFor(relayRoute)!.backoffUntil, future);
      }
    });

    test('recordFailure preserves a verified relay instance binding', () {
      tracker.recordSuccess(relayRoute, relayInstanceId: 'relay-instance-1');

      tracker.recordFailure(relayRoute, error: 'temporarily unavailable');

      final health = tracker.healthFor(relayRoute);
      expect(health?.available, isFalse);
      expect(health?.relayInstanceId, 'relay-instance-1');
    });

    test('health cache expires after the kind-specific TTL', () {
      tracker.recordSuccess(lanRoute);
      // LAN cache TTL = 15s.
      now = now.add(kLanHealthCacheTtl + const Duration(seconds: 1));
      expect(tracker.hasFreshHealthyCache(lanRoute), isFalse);
    });

    test('kindDeliveryPriority puts LAN before direct before relay', () {
      expect(
        tracker.kindDeliveryPriority(lanRoute),
        lessThan(tracker.kindDeliveryPriority(relayRoute)),
      );
    });

    test('clear drops both maps', () {
      tracker.recordSuccess(lanRoute);
      tracker.recordFailure(relayRoute);
      tracker.clear();
      expect(tracker.healthMap, isEmpty);
      expect(tracker.runtimeMap, isEmpty);
    });

    test('interface change discards LAN state but preserves relay history', () {
      tracker.recordSuccess(lanRoute, fetch: true);
      tracker.recordSuccess(relayRoute, fetch: true);
      tracker.recordFailure(lanRoute);
      tracker.recordFailure(relayRoute);
      tracker.clearBackoffWindows();
      tracker.forgetLanRoutes();
      expect(tracker.healthFor(lanRoute), isNull);
      expect(tracker.runtimeFor(lanRoute), isNull);
      expect(tracker.isEligibleNow(lanRoute), isTrue);
      expect(tracker.healthFor(relayRoute), isNotNull);
      expect(tracker.runtimeFor(relayRoute)?.lastFetchSuccessAt, isNotNull);
      expect(tracker.isEligibleNow(relayRoute), isTrue);
    });

    test('connectivity reset clears backoff without discarding history', () {
      tracker.recordSuccess(lanRoute, fetch: true);
      tracker.recordFailure(lanRoute);
      expect(tracker.isBackedOff(lanRoute), isTrue);

      tracker.clearBackoffWindows();

      expect(tracker.isEligibleNow(lanRoute), isTrue);
      expect(tracker.healthFor(lanRoute), isNotNull);
      expect(tracker.runtimeFor(lanRoute)?.failureStreak, 0);
      expect(tracker.runtimeFor(lanRoute)?.lastFetchSuccessAt, isNotNull);
    });
  });
}
