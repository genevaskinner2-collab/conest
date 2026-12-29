part of '../messenger_controller.dart';

extension _RelayProbes on MessengerController {
  List<PeerEndpoint> _knownHealthyRelayAliasesFor(
    List<PeerEndpoint> advertised,
  ) {
    final me = identity;
    if (me == null) return const [];
    final sources = <PeerRouteHealth>[];
    for (final route in advertised) {
      if (route.kind != PeerRouteKind.relay) continue;
      final prior = _routeHealthTracker.healthFor(route);
      if (prior != null && prior.relayInstanceId != null) sources.add(prior);
    }
    if (sources.isEmpty) return const [];
    final keys = advertised.map((route) => route.routeKey).toSet();
    final known = <PeerRouteHealth>[];
    for (final route in _mailboxRoutes(me).routes) {
      if (route.kind != PeerRouteKind.relay || keys.contains(route.routeKey)) {
        continue;
      }
      final prior = _routeHealthTracker.healthFor(route);
      if (prior != null) known.add(prior);
    }
    return DeliveryRoutes.aliases(
      sources,
      known,
      _routeHealthTracker,
      _pinnedIdentityKeyForRoute,
    ).map((check) => check.route).toList(growable: false);
  }

  Future<List<PeerRouteHealth>> _rankRouteHealthForDelivery(
    List<PeerEndpoint> routes, {
    Duration? lanTimeout,
    Duration? directInternetTimeout,
    Duration? relayTimeout,
    bool includeAliasRoutes = true,
    Set<String> failedStores = const {},
  }) async {
    final unique = dedupePeerEndpoints(routes);
    if (unique.isEmpty) return const [];
    final owner = _relayOwner;
    final network = _routeHealthTracker.generation;
    bool retired() =>
        _disposed ||
        !identical(owner, _relayOwner) ||
        !identical(network, _routeHealthTracker.generation);
    Future<PeerRouteHealth> probe(PeerEndpoint route) => _checkRouteHealth(
      route,
      lanTimeout: lanTimeout,
      directInternetTimeout: directInternetTimeout,
      relayTimeout: relayTimeout,
      identityOnly:
          route.kind == PeerRouteKind.relay &&
          failedStores.contains(route.routeKey),
    );
    final checks = await Future.wait(unique.map(probe));
    if (retired()) return const [];
    final me = identity;
    if (includeAliasRoutes && me != null) {
      final sources = [
        for (final check in checks)
          if (check.route.kind == PeerRouteKind.relay &&
              check.available &&
              check.relayInstanceId != null)
            check,
      ];
      if (sources.isNotEmpty) {
        final excluded = unique.map((route) => route.routeKey).toSet();
        final candidates = _mailboxRoutes(me).routes.where(
          (route) =>
              route.kind == PeerRouteKind.relay &&
              !excluded.contains(route.routeKey) &&
              !failedStores.contains(route.routeKey) &&
              _routeHealthTracker.isEligibleNow(route),
        );
        // Each candidate is inspected just once. The result belongs to
        // this delivery only if it is still authorized after the await.
        final observed = await Future.wait(candidates.map(probe));
        final current = identity;
        if (retired() || current == null) return const [];
        final admitted = _mailboxRoutes(current);
        checks.addAll(
          DeliveryRoutes.aliases(
            sources,
            [
              for (final check in observed)
                if (admitted.contains(check.route)) check,
            ],
            _routeHealthTracker,
            _pinnedIdentityKeyForRoute,
          ),
        );
      }
    }
    return DeliveryRoutes.rankedProbes(checks, _routeHealthTracker);
  }

  Future<List<PeerRouteHealth>> _rankRouteHealthForDebug(
    List<PeerEndpoint> routes,
  ) {
    return _rankRouteHealthForDelivery(
      routes,
      lanTimeout: _debugLanRouteTimeout,
      directInternetTimeout: _debugInternetRouteTimeout,
      relayTimeout: _debugInternetRouteTimeout,
      includeAliasRoutes: false,
    );
  }

  Future<PeerRouteHealth> _checkRouteHealth(
    PeerEndpoint route, {
    Duration? lanTimeout,
    Duration? directInternetTimeout,
    Duration? relayTimeout,
    bool identityOnly = false,
  }) async {
    final owner = _relayOwner;
    final network = _routeHealthTracker.generation;
    final prior = _routeHealthTracker.healthFor(route);
    bool retired() =>
        _disposed ||
        !identical(owner, _relayOwner) ||
        !identical(network, _routeHealthTracker.generation);
    PeerRouteHealth failed([Object? error]) => PeerRouteHealth(
      route: route,
      available: false,
      latency: null,
      checkedAt: _now().toUtc(),
      error: error?.toString(),
    );
    _healthCallCount++;
    _registerHiddenRoute(route);
    final relay = route.kind == PeerRouteKind.relay;
    final timeout = switch (route.kind) {
      PeerRouteKind.lan => lanTimeout ?? const Duration(milliseconds: 800),
      PeerRouteKind.directInternet =>
        directInternetTimeout ?? const Duration(seconds: 2),
      PeerRouteKind.relay => relayTimeout ?? const Duration(seconds: 3),
    };
    final staged = <void Function()>[];
    var pending = true;
    try {
      final stopwatch = Stopwatch()..start();
      final expected = _pinnedIdentityKeyForRoute(route);
      bool accepted(RelayHealthInfo result) {
        final key = result.identityPublicKeyBase64;
        final id = result.relayInstanceId;
        if (!result.ok ||
            !result.signatureVerified ||
            result.pinnedKeyMismatch ||
            id == null ||
            id.isEmpty ||
            key == null ||
            key.isEmpty) {
          return false;
        }
        final current = _pinnedIdentityKeyForRoute(route);
        return (expected == null || expected == key) &&
            (current == null || current == key) &&
            (_snapshot.pinnedRelayIdentityKeys[id] ?? key) == key;
      }

      final info = await (_relayClient as _ScoringRelayClient).inspectHealth(
        accepted: relay && !identityOnly ? accepted : null,
        host: route.host,
        port: route.port,
        protocol: route.protocol,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expected,
        stageHealth: relay
            ? (publish) {
                if (!pending) return;
                if (staged.length >= 2) {
                  throw StateError('Unexpected relay health data.');
                }
                staged.add(publish);
              }
            : null,
      );
      stopwatch.stop();
      pending = false;
      if (retired()) return failed();
      final latest = _routeHealthTracker.healthFor(route);
      if (!identical(prior, latest)) return latest ?? failed();
      if (!info.ok) throw StateError('Route health check failed.');
      if (relay) {
        final id = info.relayInstanceId;
        final key = info.identityPublicKeyBase64;
        if (!info.signatureVerified ||
            id == null ||
            id.isEmpty ||
            key == null ||
            key.isEmpty) {
          throw StateError(
            'Unknown relay did not complete signed TOFU health.',
          );
        }
        final pins = _snapshot.pinnedRelayIdentityKeys;
        final existing = pins[id];
        final current = _pinnedIdentityKeyForRoute(route);
        if (expected != null && current != expected) return failed();
        if (info.pinnedKeyMismatch ||
            (current != null && current != key) ||
            (existing != null && existing != key)) {
          if (existing != null && existing != key) {
            _announcedRelayIdentityKeys[id] = key;
          }
          throw RelayIdentityMismatchException('Relay identity changed.');
        }
        _announcedRelayIdentityKeys.remove(id);
        if (existing == null || pins[route.routeKey] != key) {
          _snapshot = _snapshot.copyWith(
            pinnedRelayIdentityKeys: {...pins, id: key, route.routeKey: key},
          );
          unawaited(_saveSnapshotSilently(notify: false, debounce: true));
        }
        for (final publish in staged) {
          publish();
        }
        _adoptHiddenRelayAddress(route);
        _adoptBorrowedRelayAddress(route);
        if (identityOnly) {
          // A health response proves identity, not acceptance of a store.
          _routeHealthTracker.identifyFailure(prior, id);
        }
      }
      final health = PeerRouteHealth(
        route: route,
        available: true,
        latency: stopwatch.elapsed,
        checkedAt: _now().toUtc(),
        relayInstanceId: relay ? info.relayInstanceId : null,
      );
      if (!identityOnly) {
        _routeHealthTracker.recordSuccess(
          route,
          latency: stopwatch.elapsed,
          relayInstanceId: health.relayInstanceId,
          at: health.checkedAt,
        );
      }
      return health;
    } catch (error) {
      if (retired()) return failed();
      final latest = _routeHealthTracker.healthFor(route);
      if (!identical(prior, latest)) return latest ?? failed();
      if (error is RelayIdentityMismatchException) {
        _setTransientStatus(
          'Relay ${route.host}:${route.port} identity mismatch — verify with the operator.',
          notify: false,
        );
      }
      if (identityOnly) return failed(error);
      _routeHealthTracker.recordFailure(route, error: error.toString());
      return _routeHealthTracker.healthFor(route) ?? failed(error);
    } finally {
      pending = false;
    }
  }

  String? _pinnedIdentityKeyForRoute(PeerEndpoint route) {
    final pins = _snapshot.pinnedRelayIdentityKeys;
    final direct = pins[route.routeKey];
    if (direct != null) return direct;
    final id = _routeHealthTracker.healthFor(route)?.relayInstanceId;
    return id == null ? null : pins[id];
  }
}
