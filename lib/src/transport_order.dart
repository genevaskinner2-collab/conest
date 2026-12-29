part of 'transport.dart';

typedef _OrderNative =
    Int32 Function(Pointer<Uint64>, UintPtr, Uint8, Pointer<Uint16>);
typedef _OrderDart = int Function(Pointer<Uint64>, int, int, Pointer<Uint16>);

/// Discovery and ownership remain with the live adapters. A whole batch
/// crosses the native boundary at once without identifiers or payloads.
final class _TransportOrder implements Finalizable {
  static const capacity = 256;
  static final _release = NativeFinalizer(malloc.nativeFree);
  static final instance = _load();
  final Pointer<Uint64> rows = malloc<Uint64>(capacity * 2);
  final Pointer<Uint16> output = malloc<Uint16>(capacity);
  final _OrderDart call;

  _TransportOrder(this.call) {
    _release.attach(this, rows.cast());
    _release.attach(this, output.cast());
  }

  static _TransportOrder? _load() {
    const symbol = 'conest_transport_order_v1';
    if (TransportKind.values.length != 16 ||
        TransportPathKind.values.length != 5 ||
        TransportPolicy.values.length != 4) {
      return null;
    }
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final rank = library.lookupFunction<_OrderNative, _OrderDart>(
        symbol,
        isLeaf: true,
      );
      final order = _TransportOrder(rank);
      order.rows[0] = 2048 | TransportKind.lan.index;
      order.rows[1] = 0;
      order.rows[2] =
          2048 |
          TransportKind.matrix.index |
          (TransportPathKind.relayed.index << 4) |
          (TransportPolicy.preferred.index << 7);
      order.rows[3] = 0;
      if (rank(order.rows, 2, 0, order.output) != 1 ||
          order.output[0] != 0 ||
          rank(order.rows, 2, 2, order.output) != 2 ||
          order.output[0] != 1 ||
          order.output[1] != 0 ||
          rank(order.rows, 2, 4, order.output) != -1) {
        throw StateError('Transport ordering ABI mismatch');
      }
      return order;
    }
    return null;
  }

  List<RouteCandidate> select(
    TransportRegistry registry,
    List<RouteCandidate> routes,
    TransportPeer peer,
    Map<TransportKind, TransportPolicy> policies,
    bool manual,
    DateTime now,
  ) {
    final latency = rows.cast<Double>();
    for (var i = 0; i < routes.length; i++) {
      final route = routes[i];
      final kind = route.transport;
      final policy = policies[kind] ?? TransportPolicy.automatic;
      final Object? adapter = registry._adapters[kind];
      final busy =
          adapter is RateLimited && (adapter.limiter?.nearLimit ?? false);
      final stats = registry.statsFor(peer.deviceId, kind);
      final measured = stats?.rttMs;
      rows[2 * i] =
          kind.index |
          (route.path.index << 4) |
          (policy.index << 7) |
          ((stats?.coolingAt(now) ?? false) ? 512 : 0) |
          (busy ? 1024 : 0) |
          (route.healthy && adapter is TransportAdapter ? 2048 : 0) |
          (adapter is TransportAdapter &&
                  adapter.capabilities.requiresUserAction
              ? 4096
              : 0);
      latency[2 * i +
          1] = measured != null && measured.isFinite && measured >= 0
          ? measured
          : -1;
    }
    final count = call(
      rows,
      routes.length,
      (manual ? 1 : 0) | (peer.allowRelay ? 2 : 0),
      output,
    );
    if (count < 0 || count > routes.length) {
      throw StateError('Invalid transport order');
    }
    return List.generate(count, (i) => routes[output[i]], growable: false);
  }
}
