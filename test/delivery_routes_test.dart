import 'dart:io';

import 'package:conest/src/delivery_routes.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/route_health_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
  test('relay alternatives require one stable identity and matching pins', () {
    final mode = Platform.environment['CONEST_RELAY_ALIASES_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativeAliases, mode == '1');
    final tracker = RouteHealthTracker(nowProvider: () => now);
    PeerRouteHealth sample(int port, String? id, int us, {bool ok = true}) =>
        PeerRouteHealth(
          route: PeerEndpoint(
            kind: PeerRouteKind.relay,
            host: 'alias.test',
            port: port,
          ),
          checkedAt: now,
          available: ok,
          latency: Duration(microseconds: us),
          relayInstanceId: id,
        );
    final source = sample(1, 'instance', 10, ok: false);
    final wrong = sample(2, 'instance', 1);
    final good = sample(3, 'instance', 9);
    final faster = sample(4, 'instance', 4);
    final unknown = sample(5, null, 2);
    final missing = sample(6, 'instance', 1);
    final down = sample(7, 'instance', 3, ok: false);
    final tied = sample(8, 'instance', 4);
    final other = sample(9, 'other', 2);
    String? pin(PeerEndpoint route) => switch (route.port) {
      2 => 'alternate',
      6 => null,
      _ => 'known',
    };
    final targets = [wrong, good, faster, unknown, missing, down, tied, other];
    List<PeerRouteHealth> choose(List<PeerRouteHealth> input) =>
        DeliveryRoutes.aliases(input, targets, tracker, pin);
    expect(choose([source]), [faster, tied, good]);
    expect(choose([source, wrong]), isEmpty);
    tracker.recordFailure(faster.route);
    expect(choose([source]), [tied, good]);
    expect(choose(List.filled(256, source)), [tied, good]);
    expect(choose([unknown]), isEmpty);
  });

  test('relay history keeps discovery ties and respects sample size', () {
    final mode = Platform.environment['CONEST_RELAY_PREFERENCE_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativeRelayPolicy, mode == '1');
    const history = [
      (10, 2),
      (4, 0),
      (0, 0),
      (50, 15),
      (10, 3),
      (5, 5),
      (100, 19),
    ];
    final endpoints = [
      for (var i = 0; i < history.length; i++)
        PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: 'relay.test',
          port: i + 1,
        ),
    ];
    final scores = <String, RelayHealthScore>{};
    for (var i = 0; i < history.length; i++) {
      final (attempts, successes) = history[i];
      if (attempts == 0) continue;
      final key = relayHealthEndpointKey(endpoints[i]);
      scores[key] = RelayHealthScore(
        endpointKey: key,
        recentSamples: [
          for (var j = 0; j < attempts; j++)
            RelayAttemptSample(at: now, succeeded: j < successes),
        ],
      );
    }
    expect(DeliveryRoutes.rankRelays(endpoints, scores), [
      for (final i in [2, 5, 3, 4, 1, 0, 6]) endpoints[i],
    ]);
    Duration? next(Duration? previous) =>
        DeliveryRoutes.refusal(previous, overlapping: false);
    final first = next(null);
    expect(first?.inSeconds, 30);
    expect(DeliveryRoutes.refusal(first, overlapping: true), isNull);
    expect(next(first)?.inSeconds, 60);
    expect(next(next(first))?.inSeconds, 120);
    expect(next(next(next(first)))?.inSeconds, 120);
  });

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

  test('probe order favors a live route and breaks same-tier ties stably', () {
    final mode = Platform.environment['CONEST_PROBE_ORDER_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativeProbeOrder, mode == '1');
    PeerRouteHealth sample(PeerEndpoint route, int? us) => PeerRouteHealth(
      route: route,
      available: us != null,
      latency: us == null ? null : Duration(microseconds: us),
      checkedAt: now,
    );
    final rows = [
      sample(store, null),
      sample(local, 10),
      sample(direct, 1),
      sample(cable, 10),
      sample(store, 2),
      sample(local, null),
    ];
    expect(DeliveryRoutes.rankedProbes(rows, tracker), [
      for (final i in [1, 3, 2, 4, 5, 0]) rows[i],
    ]);
  });

  test('invite slots exclude private paths and skip duplicate contacts', () {
    PeerEndpoint relay(String host, PeerRouteProtocol protocol) => PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: host,
      port: 7667,
      protocol: protocol,
    );
    final hidden = relay('hidden.test', PeerRouteProtocol.wss);
    final borrowed = relay('hidden.test', PeerRouteProtocol.borrowed);
    final web = relay('b.test', PeerRouteProtocol.http);
    final tls = relay('c.test', PeerRouteProtocol.https);
    final equal = relay('a.test', PeerRouteProtocol.https);
    final plan = InviteRelayPlan(
      [hidden, borrowed, store],
      [store, local, web, tls, equal],
    );
    healthy(store, 1, 0);
    healthy(web, 20, 0);
    healthy(tls, 20, 0);
    healthy(equal, 20, 0);
    expect(plan.select(tracker), [store, equal]);
    healthy(tls, 3, 0);
    expect(plan.select(tracker), [store, tls]);
    expect(InviteRelayPlan([hidden, borrowed], []).select(tracker), isEmpty);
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
