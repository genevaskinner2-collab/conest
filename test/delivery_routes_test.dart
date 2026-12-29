import 'dart:io';

import 'package:conest/src/delivery_routes.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/route_health_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
  late RouteHealthTracker tracker;
  const cable = PeerEndpoint(
    kind: PeerRouteKind.lan,
    host: 'wired.test',
    port: 1,
  );
  const local = PeerEndpoint(
    kind: PeerRouteKind.lan,
    host: 'local.test',
    port: 2,
  );
  const direct = PeerEndpoint(
    kind: PeerRouteKind.directInternet,
    host: 'direct.test',
    port: 3,
  );
  const store = PeerEndpoint(
    kind: PeerRouteKind.relay,
    host: 'store.test',
    port: 4,
  );
  List<PeerEndpoint> order(
    List<PeerEndpoint> rows, {
    bool online = false,
    int after = 0,
  }) => DeliveryRoutes.preferred(
    rows,
    tracker,
    now: now.add(Duration(microseconds: after)),
    onlineFirst: online,
  );
  void healthy(PeerEndpoint route, int delay, int age) => tracker.replaceHealth(
    PeerRouteHealth(
      route: route,
      available: true,
      latency: Duration(microseconds: delay),
      checkedAt: now.subtract(Duration(seconds: age)),
    ),
  );
  setUp(() {
    tracker = RouteHealthTracker(nowProvider: () => now);
  });

  test('selected delivery route implementation is loaded', () {
    final required = Platform.environment['CONEST_DELIVERY_ROUTES_NATIVE'];
    if (required != null) expect(DeliveryRoutes.isNative, required == '1');
  });
  test('wired order remains stable and online override honors backoff', () {
    final routes = [store, cable, direct, local];
    tracker.ensureRuntime(store.routeKey).lastStoreSuccessAt = now;
    expect(order(routes), [cable, local]);
    tracker.ensureRuntime(direct.routeKey).backoffUntil = now.add(
      const Duration(microseconds: 1),
    );
    expect(order(routes, online: true), [store, cable, local]);
    expect(order(routes, online: true, after: 1), [
      store,
      direct,
      cable,
      local,
    ]);
    expect(order([store, direct]), [store]);
    expect(order([store, direct], after: 1), isEmpty);
  });
  test('cached store waits for direct probes and exact expiry', () {
    healthy(store, 10, 0);
    healthy(direct, 20, 45);
    expect(order([store, direct, cable]), [cable, direct]);
    healthy(cable, 30, 15);
    expect(order([store, direct, cable]), [cable, direct, store]);
    expect(order([store, direct, cable], after: 1), [cable]);
    expect(order([store], after: 45000000), [store]);
    expect(order([store], after: 45000001), isEmpty);
  });
  test(
    'unknown latency sorts last and a fresh fetch precedes a cached hit',
    () {
      const other = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'other.test',
        port: 5,
      );
      healthy(store, 9, 0);
      tracker.replaceHealth(
        PeerRouteHealth(
          route: other,
          available: true,
          latency: null,
          checkedAt: now,
        ),
      );
      expect(order([other, store]), [store, other]);
      tracker.ensureRuntime(other.routeKey).lastFetchSuccessAt = now.subtract(
        const Duration(minutes: 2),
      );
      expect(order([store, other]), [other, store]);
      expect(order([other, store], after: 1), [store, other]);
    },
  );
  test(
    'legacy lists exceeding the native bound retain every eligible endpoint',
    () {
      final routes = List.generate(
        257,
        (i) => PeerEndpoint(
          kind: PeerRouteKind.lan,
          host: 'large.test',
          port: i + 1,
        ),
      );
      expect(order(routes), routes);
    },
  );
}
