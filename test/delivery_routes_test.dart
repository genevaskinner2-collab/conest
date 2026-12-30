import 'dart:io';

import 'package:conest/src/delivery_routes.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/route_health_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
  test('connectivity and send exclusions preserve independent ingress', () {
    final mode = Platform.environment['CONEST_DELIVERY_PATHS_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativePaths, mode == '1');
    expect(PeerRouteKind.values, [
      PeerRouteKind.lan,
      PeerRouteKind.directInternet,
      PeerRouteKind.relay,
    ]);
    for (var flags = 0; flags < 16384; flags++) {
      bool has(int bit) => flags & bit != 0;
      final device = GlobalConnectivityPreferences(
        lanEnabled: has(1),
        onlineEnabled: has(4),
        irohRelayEnabled: has(4096),
      );
      final peer = ContactRoutingPreferences(
        lanEnabled: has(2),
        onlineEnabled: has(8),
        irohRelayEnabled: has(8192),
      );
      final lan = TransportPolicy.values[(flags >> 4) & 3];
      final net = TransportPolicy.values[(flags >> 6) & 3];
      final paths = DeliveryRoutes.paths(
        device,
        peer,
        policies: {TransportKind.lan: lan, TransportKind.conestRelay: net},
        allowRelay: has(2048),
        skip: {
          for (final k in PeerRouteKind.values)
            if (has(256 << k.index)) k,
        },
      );
      var matches =
          paths.allowIrohRelay ==
          (has(4) && has(8) && has(2048) && has(4096) && has(8192));
      for (final kind in PeerRouteKind.values) {
        final local = kind == PeerRouteKind.lan;
        final up = local ? has(1) && has(2) : has(4) && has(8);
        final rule = local ? lan : net;
        final send =
            up &&
            !has(256 << kind.index) &&
            (kind != PeerRouteKind.relay || has(2048)) &&
            (rule == TransportPolicy.automatic ||
                rule == TransportPolicy.preferred);
        matches &= paths.receives(kind) == up && paths.sends(kind) == send;
      }
      if (!matches) fail('wrong path permissions for $flags');
    }
  });

  test('background dial pauses require a permitted alternative', () {
    final mode = Platform.environment['CONEST_ADAPTER_PASS_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativeAdapterPass, mode == '1');
    const dial = TransportKind.iroh;
    const store = TransportKind.conestRelay;
    const other = TransportKind.xmpp;
    expect([TransportKind.lan.index, dial.index, store.index], [0, 1, 2]);
    for (var flags = 0; flags < 8192; flags++) {
      bool has(int bit) => flags & bit != 0;
      final plan = DeliveryRoutes.adapters(
        policies: const {
          dial: TransportPolicy.automatic,
          store: TransportPolicy.automatic,
          other: TransportPolicy.automatic,
        },
        allowed: has(256) ? {dial} : null,
        live: (1 << dial.index) | (1 << other.index),
        background: has(1),
        probe: has(2),
        paused: has(4),
        extra: has(8),
        hasAlternative: has(16),
        initialText: has(32),
        deferred: has(64),
        adaptersFirst: has(128),
        cold: has(512),
        automaticPower: has(1024),
        unmetered: has(2048),
        sleepingPeer: has(4096),
      );
      final mustDial =
          !has(1) || has(2) || !has(4) || (has(256) && !has(8) && !has(16));
      if (plan.permits(dial) != mustDial ||
          plan.permits(other) == has(256) ||
          plan.permits(store) ||
          plan.rescue ||
          plan.overlap != (mustDial && has(256) && has(32) && !has(64))) {
        fail('Incorrect admission for flags $flags');
      }
    }
  });

  test('a delivery pass spends each tier once and defers suspects', () {
    final mode = Platform.environment['CONEST_DELIVERY_PASS_NATIVE'];
    if (mode != null) expect(DeliveryRoutes.nativeDeliveryPass, mode == '1');
    for (var flags = 0; flags < 512; flags++) {
      bool has(int bit) => flags & bit != 0;
      var pass = DeliveryRoutes.schedule(
        registry: has(1),
        adaptersFirst: has(2),
        legacy: has(4),
        lan: has(8),
        direct: has(16),
        relay: has(32),
        advertisedRelay: has(64),
        force: has(128),
        deferred: has(256),
      );
      final steps = <DeliveryStep>[];
      while (!pass.isEmpty) {
        steps.add(pass.first);
        pass = pass.rest;
      }
      expect(steps, [
        if (has(1) && has(2)) DeliveryStep.adapters,
        if (has(4) && has(8)) DeliveryStep.lan,
        if (has(1) && !has(2)) ...[
          if (has(4) && has(32) && !has(16)) DeliveryStep.rescue,
          DeliveryStep.adapters,
        ],
        if (has(4)) ...[
          if (has(16)) DeliveryStep.direct,
          if (has(32)) DeliveryStep.relay,
          if (has(64)) DeliveryStep.aliases,
          DeliveryStep.probes,
          if (has(128)) DeliveryStep.forced,
          if (has(256)) DeliveryStep.deferredLegacy,
        ],
        if (has(1) && has(256)) DeliveryStep.deferredAdapters,
      ], reason: 'schedule $flags');
    }
  });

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
  test('clock correction keeps future evidence out of first attempts', () {
    tracker.recordSuccess(store, fetch: false);
    expect(order([store], after: -1), isEmpty);
    expect(order([store]), [store]);
    healthy(direct, 1, 0);
    expect(order([direct], after: -1), isEmpty);
    expect(order([direct]), [direct]);
    expect(order([store, direct], online: true, after: -1), [store, direct]);
    tracker.ensureRuntime(store.routeKey).backoffUntil = now;
    expect(order([store, direct], online: true, after: -1), [direct]);
  });
  test('clock correction keeps untested LAN ahead of cached relay', () {
    healthy(store, 10, 1);
    healthy(cable, 1, 0);
    expect(order([store, cable], after: -1), [cable]);
    expect(order([store, cable]), [cable, store]);
  });
  test('clock correction ranks by the remaining valid direction', () {
    const other = PeerEndpoint(
      kind: PeerRouteKind.relay,
      host: 'second.test',
      port: 12,
    );
    final past = now.subtract(const Duration(minutes: 2));
    final future = now.add(const Duration(hours: 1));
    tracker.recordSuccess(other, fetch: true);
    for (final fetch in [true, false]) {
      tracker.recordSuccess(store, fetch: fetch, at: past);
      tracker.recordSuccess(store, fetch: !fetch, at: future);
      expect(order([store, other]), [other, store]);
      expect(order([store, other], after: 1), [other]);
    }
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
      tracker.recordSuccess(direct, fetch: true);
      expect(order([direct, ...routes], after: -1), routes);
      expect(order([direct, ...routes]), [...routes, direct]);
    },
  );
}
