import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'models.dart';
import 'native_library.dart';
import 'route_health_tracker.dart';

typedef _ProbeRank = int Function(Pointer<Int64>, int, int, Pointer<Uint16>);
typedef _RelayRank = int Function(Pointer<Uint32>, int, Pointer<Uint16>);
typedef _RelayRefusal = int Function(int, int);

typedef _RankNative =
    Int32 Function(Pointer<Int64>, UintPtr, Int64, Uint8, Pointer<Uint16>);
typedef _Rank = int Function(Pointer<Int64>, int, int, int, Pointer<Uint16>);

/// Bounded scratch per isolate. The synchronous leaf call sees one clock
/// sample and no host, path, port or persistent identifier.
final class _DeliveryBuffer implements Finalizable {
  static const capacity = 256;
  static const stride = 5;
  static const absent = -0x8000000000000000;
  static final _release = NativeFinalizer(malloc.nativeFree);
  final Pointer<Int64> rows = malloc<Int64>(capacity * stride);
  final Pointer<Uint16> result = malloc<Uint16>(capacity);
  final _Rank rank;

  final _RelayRank? relayRank;
  final _RelayRefusal? refusal;

  final _ProbeRank? probe;
  final _ProbeRank? aliases;

  _DeliveryBuffer(
    this.rank,
    this.relayRank,
    this.refusal,
    this.probe,
    this.aliases,
  ) {
    _release.attach(this, rows.cast());
    _release.attach(this, result.cast());
  }

  static _DeliveryBuffer? load() {
    const symbol = 'conest_delivery_routes_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_RankNative, _Rank>(
        symbol,
        isLeaf: true,
      );
      const relay = 'conest_relay_preference_v1';
      const refusal = 'conest_relay_refusal_v1';
      const probe = 'conest_probe_order_v1';
      const aliases = 'conest_relay_aliases_v1';
      final buffer = _DeliveryBuffer(
        call,
        library.providesSymbol(relay)
            ? library.lookupFunction<
                Int32 Function(Pointer<Uint32>, UintPtr, Pointer<Uint16>),
                _RelayRank
              >(relay, isLeaf: true)
            : null,
        library.providesSymbol(refusal)
            ? library.lookupFunction<
                Uint32 Function(Uint32, Uint8),
                _RelayRefusal
              >(refusal, isLeaf: true)
            : null,
        library.providesSymbol(probe)
            ? library.lookupFunction<
                Int32 Function(Pointer<Int64>, UintPtr, Uint8, Pointer<Uint16>),
                _ProbeRank
              >(probe, isLeaf: true)
            : null,
        library.providesSymbol(aliases)
            ? library.lookupFunction<
                Int32 Function(
                  Pointer<Int64>,
                  UintPtr,
                  UintPtr,
                  Pointer<Uint16>,
                ),
                _ProbeRank
              >(aliases, isLeaf: true)
            : null,
      );
      for (var i = 0; i < 2 * stride; i++) {
        buffer.rows[i] = absent;
      }
      buffer.rows[0] = 2;
      buffer.rows[stride] = 0;
      if (call(buffer.rows, 2, 0, 0, buffer.result) != 1 ||
          buffer.result[0] != 1 ||
          call(buffer.rows, 2, 0, 1, buffer.result) != 2 ||
          buffer.result[0] != 0 ||
          buffer.result[1] != 1 ||
          call(buffer.rows, 2, 0, 2, buffer.result) != -1) {
        throw StateError('Delivery route ABI mismatch');
      }
      return buffer;
    }
    return null;
  }

  List<PeerEndpoint> order(
    List<PeerEndpoint> routes,
    RouteHealthTracker health,
    DateTime now,
    bool onlineFirst,
  ) {
    var offset = 0;
    for (final route in routes) {
      final key = route.routeKey;
      final state = health.runtimeMap[key];
      final record = health.healthMap[key];
      final fetch = state?.lastFetchSuccessAt?.microsecondsSinceEpoch ?? absent;
      final store = state?.lastStoreSuccessAt?.microsecondsSinceEpoch ?? absent;
      rows[offset++] = switch (route.kind) {
        PeerRouteKind.lan => 0,
        PeerRouteKind.directInternet => 1,
        PeerRouteKind.relay => 2,
      };
      rows[offset++] = state?.backoffUntil?.microsecondsSinceEpoch ?? absent;
      rows[offset++] = fetch > store ? fetch : store;
      rows[offset++] = record != null && record.available
          ? record.checkedAt.microsecondsSinceEpoch
          : absent;
      rows[offset++] = health.rankMicrosFor(route);
    }
    final count = rank(
      rows,
      routes.length,
      now.microsecondsSinceEpoch,
      onlineFirst ? 1 : 0,
      result,
    );
    if (count < 0 || count > routes.length) {
      throw StateError('Invalid delivery plan');
    }
    return List.generate(count, (i) => routes[result[i]], growable: false);
  }
}

/// First pass before probing. Input is deduplicated and filtered by the
/// caller. Preserves discovery order for local routes and explicit online
/// preference, including current cable proofs and relay score ties.
abstract final class DeliveryRoutes {
  static final _native = _DeliveryBuffer.load();
  static bool get isNative => _native != null;
  static bool get nativeRelayPolicy =>
      _native?.relayRank != null && _native?.refusal != null;

  static bool get nativeProbeOrder => _native?.probe != null;
  static bool get nativeAliases => _native?.aliases != null;

  /// Sources are authenticated relay identities. A known source may be
  /// cooling down, but candidates must still be usable on this network.
  /// Candidates come from the user's current permitted routes only.
  static List<PeerRouteHealth> aliases(
    List<PeerRouteHealth> sources,
    List<PeerRouteHealth> candidates,
    RouteHealthTracker tracker,
    String? Function(PeerEndpoint) pin,
  ) {
    if (sources.isEmpty || candidates.isEmpty) return const [];
    final count = sources.length + candidates.length;
    bool ready(PeerRouteHealth check) =>
        check.available && tracker.isEligibleNow(check.route);
    final native = _native;
    final rank = native?.aliases;
    if (native != null && rank != null && count <= _DeliveryBuffer.capacity) {
      final keys = <String, int>{};
      final ids = <String, int>{};
      int token(String? value, Map<String, int> table) =>
          value == null || value.isEmpty
          ? 0
          : table[value] ??= table.length + 1;
      final rows = native.rows;
      var at = 0;
      void put(PeerRouteHealth check, bool source) {
        rows[at++] = token(check.relayInstanceId, ids);
        rows[at++] = token(pin(check.route), keys);
        rows[at++] = source ? 0 : tracker.probeMicros(check);
        rows[at++] = !source && ready(check) ? 1 : 0;
      }

      for (final check in sources) {
        put(check, true);
      }
      for (final check in candidates) {
        put(check, false);
      }
      final n = rank(rows, count, sources.length, native.result);
      if (n < 0 || n > candidates.length) {
        throw StateError('Invalid relay alternatives');
      }
      return [for (var i = 0; i < n; i++) candidates[native.result[i]]];
    }
    final keys = <String, String>{};
    for (final check in sources) {
      final id = check.relayInstanceId;
      final key = pin(check.route);
      if (id == null || id.isEmpty || key == null || key.isEmpty) continue;
      keys[id] = (keys[id] ?? key) == key ? key : '';
    }
    final indices = <int>[];
    for (var i = 0; i < candidates.length; i++) {
      final check = candidates[i];
      final key = keys[check.relayInstanceId];
      if (key != null &&
          key.isNotEmpty &&
          ready(check) &&
          key == pin(check.route)) {
        indices.add(i);
      }
    }
    indices.sort((a, b) {
      final cmp = tracker.compareHealth(candidates[a], candidates[b]);
      return cmp == 0 ? a.compareTo(b) : cmp;
    });
    return [for (final i in indices) candidates[i]];
  }

  static List<int>? _probes(
    int count, {
    required bool invite,
    required PeerEndpoint Function(int) routeAt,
    required bool Function(int) available,
    required int Function(int) micros,
    required bool Function(int) configured,
  }) {
    final buffer = _native;
    final rank = buffer?.probe;
    if (rank == null || buffer == null || count > _DeliveryBuffer.capacity) {
      return null;
    }
    final rows = buffer.rows;
    var at = 0;
    for (var i = 0; i < count; i++) {
      final route = routeAt(i);
      rows[at++] = route.kind.index;
      rows[at++] = available(i) ? 1 : 0;
      rows[at++] = micros(i);
      rows[at++] = route.protocol.index;
      rows[at++] = configured(i) ? 1 : 0;
    }
    final n = rank(buffer.rows, count, invite ? 1 : 0, buffer.result);
    if (n < 0 || n > count || (invite ? n > 2 : n != count)) {
      throw StateError('Invalid probe ordering');
    }
    return buffer.result.asTypedList(n);
  }

  /// A completed probe is authoritative for this pass even when another
  /// task has since produced a different health observation.
  static List<PeerRouteHealth> rankedProbes(
    List<PeerRouteHealth> checks,
    RouteHealthTracker tracker,
  ) {
    if (checks.length < 2) return checks;
    final order = _probes(
      checks.length,
      invite: false,
      routeAt: (i) => checks[i].route,
      available: (i) => checks[i].available,
      micros: (i) => tracker.probeMicros(checks[i]),
      configured: (_) => false,
    );
    if (order != null) return [for (final i in order) checks[i]];
    final indices = List.generate(checks.length, (i) => i);
    indices.sort((a, b) {
      final left = checks[a];
      final right = checks[b];
      if (left.available != right.available) return left.available ? -1 : 1;
      final kind = left.route.kind.index.compareTo(right.route.kind.index);
      if (kind != 0) return kind;
      final rank = tracker.compareHealth(left, right);
      return rank == 0 ? a.compareTo(b) : rank;
    });
    return [for (final i in indices) checks[i]];
  }

  static Duration? refusal(Duration? previous, {required bool overlapping}) {
    final prior = previous?.inSeconds ?? 0;
    final seconds =
        _native?.refusal?.call(prior, overlapping ? 1 : 0) ??
        (overlapping
            ? 0
            : prior == 0
            ? 30
            : prior == 30
            ? 60
            : 120);
    return seconds == 0 ? null : Duration(seconds: seconds);
  }

  /// Only the relay tier participates. Each immutable history is examined
  /// at most once and earlier discovery wins an exact tie.
  static List<PeerEndpoint> rankRelays(
    List<PeerEndpoint> routes,
    Map<String, RelayHealthScore> scores,
  ) {
    if (routes.length < 2 || scores.isEmpty) return routes;
    RelayHealthScore? score(int i) => scores[relayHealthEndpointKey(routes[i])];
    final native = _native;
    final rank = native?.relayRank;
    if (native != null &&
        rank != null &&
        routes.length <= _DeliveryBuffer.capacity) {
      final rows = native.rows.cast<Uint32>();
      for (var i = 0; i < routes.length; i++) {
        final history = score(i);
        rows[i * 2] = history?.recentAttempts ?? 0;
        rows[i * 2 + 1] = history?.recentSuccesses ?? 0;
      }
      if (rank(rows, routes.length, native.result) != routes.length) {
        throw StateError('Invalid relay ranking');
      }
      return List.generate(
        routes.length,
        (i) => routes[native.result[i]],
        growable: false,
      );
    }
    final rows = List.generate(routes.length, (index) {
      final history = score(index);
      final count = history?.recentAttempts ?? 0;
      final rate = count == 0 ? 1.0 : history!.successRate;
      return (index: index, rate: rate, poor: count >= 5 && rate < 0.3);
    }, growable: false);
    rows.sort((a, b) {
      if (a.poor != b.poor) return a.poor ? 1 : -1;
      final order = b.rate.compareTo(a.rate);
      return order == 0 ? a.index.compareTo(b.index) : order;
    });
    return [for (final row in rows) routes[row.index]];
  }

  static List<PeerEndpoint> preferred(
    List<PeerEndpoint> routes,
    RouteHealthTracker tracker, {
    required DateTime now,
    required bool onlineFirst,
  }) {
    if (routes.isEmpty) return const [];
    final native = _native;
    if (native != null && routes.length <= _DeliveryBuffer.capacity) {
      return native.order(routes, tracker, now, onlineFirst);
    }
    // Older libraries and unusually large legacy address books.
    final local = <PeerEndpoint>[];
    final online = <PeerEndpoint>[];
    final recent = <(PeerEndpoint, DateTime, int)>[];
    final cached = <(PeerEndpoint, int, int)>[];
    var hasDirect = false;
    var untested = false;
    for (var i = 0; i < routes.length; i++) {
      final route = routes[i];
      if (tracker.runtimeFor(route)?.backoffUntil?.isAfter(now) ?? false) {
        continue;
      }
      final lan = route.kind == PeerRouteKind.lan;
      if (lan) local.add(route);
      if (onlineFirst) {
        if (!lan) online.add(route);
        continue;
      }
      final direct = route.kind != PeerRouteKind.relay;
      hasDirect |= direct;
      final success = tracker.lastSuccessAt(route);
      if (success != null &&
          now.difference(success) <= tracker.recentRouteSuccessTtlFor(route)) {
        if (!lan) recent.add((route, success, i));
        continue;
      }
      final record = tracker.healthFor(route);
      if (record != null &&
          record.available &&
          now.difference(record.checkedAt) <=
              tracker.healthCacheTtlFor(route)) {
        if (!lan) cached.add((route, tracker.rankMicrosFor(route), i));
      } else {
        untested |= direct;
      }
    }
    if (onlineFirst) return [...online, ...local];
    recent.sort((a, b) {
      final order = b.$2.compareTo(a.$2);
      return order != 0 ? order : a.$3.compareTo(b.$3);
    });
    cached.sort((a, b) {
      final kind = tracker
          .kindDeliveryPriority(a.$1)
          .compareTo(tracker.kindDeliveryPriority(b.$1));
      if (kind != 0) return kind;
      final order = a.$2.compareTo(b.$2);
      return order != 0 ? order : a.$3.compareTo(b.$3);
    });
    return [
      ...local,
      for (final (route, _, _) in recent)
        if (!hasDirect || route.kind != PeerRouteKind.relay) route,
      for (final (route, _, _) in cached)
        if (!untested || route.kind != PeerRouteKind.relay) route,
    ];
  }
}

/// Keep label ordering across repeated invitations for an unchanged
/// address book. No host, port or path crosses the ranking boundary.
final class InviteRelayPlan {
  InviteRelayPlan(List<PeerEndpoint> configured, List<PeerEndpoint> routes) {
    final explicit = {for (final r in configured) r.routeKey};
    final candidates = dedupePeerEndpoints(
      configured
          .followedBy(routes)
          .where(
            (r) =>
                r.kind == PeerRouteKind.relay &&
                !isHiddenRouteProtocol(r.protocol),
          ),
    );
    candidates.sort((a, b) => a.label.compareTo(b.label));
    for (final route in candidates) {
      _routes.add(route);
      _explicit.add(explicit.contains(route.routeKey));
    }
  }

  final _routes = <PeerEndpoint>[];
  final _explicit = <bool>[];

  List<PeerEndpoint> select(RouteHealthTracker tracker) {
    if (_routes.isEmpty) return const [];
    bool up(int i) => tracker.healthMap[_routes[i].routeKey]?.available == true;
    int micros(int i) => tracker.rankMicrosFor(_routes[i]);
    final order = DeliveryRoutes._probes(
      _routes.length,
      invite: true,
      routeAt: (i) => _routes[i],
      available: up,
      micros: micros,
      configured: (i) => _explicit[i],
    );
    if (order != null) return [for (final i in order) _routes[i]];
    const protocols = [0, 1, 3, 2, 4, 5];
    int priority(int i) => protocols[_routes[i].protocol.index];
    final indices = List.generate(_routes.length, (i) => i);
    indices.sort((a, b) {
      if (_explicit[a] != _explicit[b]) return _explicit[a] ? -1 : 1;
      if (up(a) != up(b)) return up(a) ? -1 : 1;
      final latency = micros(a).compareTo(micros(b));
      if (latency != 0) return latency;
      final protocol = priority(a).compareTo(priority(b));
      return protocol != 0 ? protocol : a.compareTo(b);
    });
    return [for (final i in indices.take(2)) _routes[i]];
  }
}
