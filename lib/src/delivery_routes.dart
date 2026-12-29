import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'models.dart';
import 'native_library.dart';
import 'route_health_tracker.dart';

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

  _DeliveryBuffer(this.rank) {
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
      final buffer = _DeliveryBuffer(call);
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
