import 'dart:async';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'limits/network_limiter.dart';
import 'native_library.dart';
import 'path_stats.dart';
import 'transport_models.dart';

part 'own_mesh/holder_instances.dart';
part 'transport_order.dart';

/// Existing per-kind configurations retain a stable local identity.
typedef TransportInstanceKey = (TransportKind, String);

final List<TransportInstanceKey> _defaultInstances = List.unmodifiable([
  for (final kind in TransportKind.values) (kind, 'legacy:${kind.name}'),
]);

TransportInstanceKey defaultTransportInstance(TransportKind kind) =>
    _defaultInstances[kind.index];

class TransportCapabilities {
  const TransportCapabilities({
    required this.requiresPeerOnline,
    required this.supportsStoreForward,
    required this.duplex,
    required this.requiresUserAction,
    required this.supportsAttachmentStreaming,
    required this.reportsPath,
    this.maximumPayloadBytes,
    this.sendAttemptTimeout,
  });

  final bool requiresPeerOnline;
  final bool supportsStoreForward;
  final bool duplex;
  final bool requiresUserAction;
  final bool supportsAttachmentStreaming;
  final bool reportsPath;
  final int? maximumPayloadBytes;

  /// How long one send may take before the registry tries the next route.
  /// Carriers that send several frames in sequence need longer than a
  /// single socket write.
  final Duration? sendAttemptTimeout;
}

class TransportPeer {
  const TransportPeer({
    required this.deviceId,
    this.transportIdentity,
    this.identityPinned = false,
    this.allowRelay = true,
    this.directAddresses = const <String>[],
    this.transportAddresses = const <TransportKind, String>{},
  });

  final String deviceId;

  /// Per-transport peer addresses, for example the Matrix device a carrier
  /// route sends to.
  final Map<TransportKind, String> transportAddresses;
  final String? transportIdentity;
  final bool identityPinned;
  final bool allowRelay;
  final List<String> directAddresses;
}

class RouteCandidate {
  const RouteCandidate({
    required this.transport,
    required this.path,
    required this.routeId,
    required this.label,
    required this.trust,
    this.healthy = true,
    this.maximumPayloadBytes,
    this.detail,
  });

  final TransportKind transport;
  final TransportPathKind path;
  final String routeId;
  final String label;
  final TransportTrustState trust;
  final bool healthy;
  final int? maximumPayloadBytes;
  final String? detail;

  TransportInstanceKey get instance => defaultTransportInstance(transport);

  bool permitsPayload(int byteLength) =>
      maximumPayloadBytes == null || byteLength <= maximumPayloadBytes!;
}

final Expando<Future<Uint8List>> _sealedOnce = Expando('sealed bytes');

Future<Uint8List> _sealOnce(TransportEnvelope envelope) {
  final done = _sealedOnce[envelope];
  if (done != null && !(envelope.sealIsStale?.call() ?? false)) return done;
  final running = envelope.seal!();
  _sealedOnce[envelope] = running;
  // A failed seal lets the next route try again.
  running.catchError((Object _) {
    if (identical(_sealedOnce[envelope], running)) _sealedOnce[envelope] = null;
    return Uint8List(0);
  });
  return running;
}

class TransportEnvelope {
  const TransportEnvelope({
    required this.id,
    required this.recipientDeviceId,
    required this.bytes,
    required this.createdAt,
    this.expiresAt,
    this.seal,
    this.sealIsStale,
    this.beforeHandoff,
  }) : _original = null;

  // Each adapter can outlive its timeout. Bind permission to the exact
  // attempt, never to the most recently selected route. All attempts
  // still share the original seal and payload.
  TransportEnvelope._attempt(
    TransportEnvelope source,
    TransportKind kind,
    bool Function(TransportKind) permitted,
  ) : _original = source._original ?? source,
      id = source.id,
      recipientDeviceId = source.recipientDeviceId,
      bytes = source.bytes,
      createdAt = source.createdAt,
      expiresAt = source.expiresAt,
      seal = source.seal,
      sealIsStale = source.sealIsStale,
      beforeHandoff = (() {
        if (!permitted(kind)) {
          throw const TransportSendCancelled('Route permission changed.');
        }
        source.beforeHandoff?.call();
      });

  final TransportEnvelope? _original;

  /// Local validity and accounting check immediately before a send. May
  /// throw [TransportSendCancelled] after a limiter wait or a route change.
  /// Never serialized. Applies to every frame, including adapter retries.
  final void Function()? beforeHandoff;

  /// True when the bytes sealed earlier should not be sent again.
  final bool Function()? sealIsStale;

  final String id;
  final String recipientDeviceId;

  /// What goes on the wire; for an envelope with [seal] only its placeholder
  /// (as big as the sealed bytes can be), good for sizes and admission.
  final Uint8List bytes;

  /// Makes the sealed bytes (an Olm message) when the adapter's turn has
  /// come. Routes tried for one send share one result.
  final Future<Uint8List> Function()? seal;

  /// The bytes to send: [bytes], or the sealed ones (made once, shared).
  Future<Uint8List> sealedBytes() =>
      seal == null ? Future.value(bytes) : _sealOnce(_original ?? this);

  final DateTime createdAt;
  final DateTime? expiresAt;
}

class TransportInboundEnvelope {
  const TransportInboundEnvelope({
    required this.transport,
    required this.path,
    required this.senderTransportIdentity,
    required this.bytes,
    required this.receivedAt,
  });

  final TransportKind transport;
  final TransportPathKind path;
  final String senderTransportIdentity;
  final Uint8List bytes;
  final DateTime receivedAt;
}

class AttachmentRange {
  const AttachmentRange({
    required this.attachmentId,
    required this.offset,
    required this.bytes,
    required this.sha256Base64,
    this.mayRetry,
    this.beforeHandoff,
  });

  final String attachmentId;
  final int offset;
  final Uint8List bytes;
  final String sha256Base64;

  /// Local cancellation check before an adapter retries the same range.
  /// It is never included in the encoded block.
  final bool Function()? mayRetry;

  /// Runs after frame preparation, at the same boundary as an envelope.
  final void Function()? beforeHandoff;
}

class DeliveryReceipt {
  const DeliveryReceipt({
    required this.state,
    required this.route,
    required this.at,
    this.detail,
  });

  final DeliveryReceiptState state;
  final RouteCandidate route;
  final DateTime at;
  final String? detail;

  bool get accepted => state != DeliveryReceiptState.failed;
}

class DeliveryAttempt {
  const DeliveryAttempt({
    required this.route,
    required this.startedAt,
    required this.completedAt,
    this.error,
  });

  final RouteCandidate route;
  final DateTime startedAt;
  final DateTime completedAt;
  final Object? error;
}

class TransportDeliveryResult {
  const TransportDeliveryResult({
    required this.receipt,
    required this.attempts,
  });

  final DeliveryReceipt receipt;
  final List<DeliveryAttempt> attempts;
}

/// What [TransportAdapter.cancel] takes: one envelope to one device.
String transportOperationId(String deviceId, String envelopeId) =>
    '$deviceId|$envelopeId';

abstract interface class TransportAdapter {
  TransportKind get kind;
  TransportCapabilities get capabilities;

  Future<void> start();
  Future<void> stop();
  Stream<RouteCandidate> get pathChanges;
  Stream<TransportInboundEnvelope> get inboundEnvelopes;
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer);
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  });
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  });
  Future<void> cancel(String operationId);
}

/// This account stopped or was replaced before the next frame. The
/// attempt failed locally, but the route itself has not failed.
class TransportRegistrationRetired extends StateError {
  TransportRegistrationRetired(TransportKind kind)
    : super('${kind.label} stopped while sending.');
}

/// What the registry has seen of one transport to one contact: how fast
/// sends complete and whether it has been failing.
/// A send stopped on purpose (its message arrived another way): not a
/// failure of the route, and no other route should take over.
class TransportSendCancelled implements Exception {
  const TransportSendCancelled(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A short-lived registration observation; it grants no access after retirement.
class TransportRegistration {
  TransportRegistration._(this.instance, [Object? binding]) : _binding = binding ?? Object();
  final TransportInstanceKey instance;
  final Object _binding;
  final _pending = Set<LimiterWaitProbe>.identity();
  bool _inactive = false;
  bool get _retired => _inactive;
  set _retired(bool value) {
    if (!value || _inactive) return;
    _inactive = true;
    _withdraw();
  }

  /// Cancelling a probe synchronously removes its queued frames. Iterate
  /// a snapshot so a second account on the same transport is unaffected.
  void _withdraw([bool Function(HolderTurn)? matching]) {
    if (_pending.isEmpty) return;
    for (final probe in _pending.toList(growable: false)) {
      final holder = switch (probe) {
        _HolderWait(:final turn) => turn,
        TransportAttempt() => probe._holder,
        _ => null,
      };
      if (matching != null && (holder == null || !matching(holder))) continue;
      holder?.cancel();
      probe.abandoned = true;
    }
  }
}

/// One registry send. Queued carrier calls also see retirement through
/// the same wait probe. Only private carrier sends pin a holder grant.
final class TransportAttempt extends LimiterWaitProbe {
  TransportAttempt._(this._registration, this._holder)
    : super(ownerWaits: _registration._pending);

  final TransportRegistration _registration;
  final HolderTurn? _holder;
  bool _watched = false;

  @override
  bool get abandoned =>
      _registration._retired ||
      super.abandoned ||
      (_holder != null && !_holder.current);

  @override
  Object? get queueCancellation => _watched && abandoned
      ? TransportRegistrationRetired(_registration.instance.$1)
      : null;

  /// Call before the first wait and check [abandoned] before each handoff.
  /// This takes over timeout cancellation for this attempt only. Cancelling
  /// by envelope ID could also stop a retry already using the same account.
  static TransportAttempt? watch(TransportKind kind) {
    final attempt = Zone.current[LimiterWaitProbe.zoneKey];
    if (attempt is! TransportAttempt ||
        attempt._registration.instance.$1 != kind) {
      return null;
    }
    attempt._watched = true;
    attempt._holder?._wait = attempt;
    return attempt;
  }
}

class TransportRegistry {
  static bool get nativeOrdering => _TransportOrder.instance != null;

  TransportRegistry(
    Iterable<TransportAdapter> adapters, {
    DateTime Function()? now,
  }) : _adapters = {for (final adapter in adapters) adapter.kind: adapter},
       _now = now ?? DateTime.now {
    for (final kind in _adapters.keys) {
      _registrations[kind] = TransportRegistration._(defaultTransportInstance(kind));
    }
  }

  final Map<TransportKind, TransportAdapter> _adapters;
  final Map<TransportKind, TransportRegistration> _registrations = {};
  Map<TransportInstanceKey, _HeldAccount>? _heldAccounts;
  int _holderTurn = 0;
  Object _holderScope = Object();

  // Discovery and ordered fallback can span account replacement. Even the
  // same adapter object may be registered again with another account.
  int _generation = 0;
  final Map<TransportKind, int> _registeredAt = {};

  bool _current(TransportKind kind, int discovery) =>
      _adapters.containsKey(kind) && (_registeredAt[kind] ?? 0) <= discovery;

  /// Told of every send's outcome (for the network history).
  void Function(TransportKind kind, bool ok, Object? error, String deviceId)?
  onOutcome;
  final DateTime Function() _now;

  /// Statistics by `deviceId|transport`, least recently used first. The one
  /// set of numbers per path ([PathStats]) that ranking and the wait before
  /// another copy read.
  final PathStatsBook<String> _stats = PathStatsBook<String>();

  /// Envelopes up to this size time the route rather than the payload.
  static const int _latencySampleBytes = 64 * 1024;

  PathStats? statsFor(String deviceId, TransportKind kind) =>
      _stats.peek('$deviceId|${kind.name}');

  PathStats _statsEntry(String deviceId, TransportKind kind) =>
      _stats.touch('$deviceId|${kind.name}');

  /// Whether every transport that sent to [deviceId] within [within] failed
  /// the last time (none worked since): the connection map shows such a
  /// link as failing. False when nothing has been tried.
  bool failingToReach(
    String deviceId, {
    Duration within = const Duration(minutes: 30),
  }) {
    final now = _now();
    var tried = false;
    for (final kind in _adapters.keys) {
      final stats = statsFor(deviceId, kind);
      if (stats == null) continue;
      final failedAt = stats.lastFailureAt;
      final workedAt = stats.lastSuccessAt;
      final recent = [
        failedAt,
        workedAt,
      ].whereType<DateTime>().any((at) => now.difference(at) <= within);
      if (!recent) continue;
      if (stats.failureStreak == 0) return false;
      tried = true;
    }
    return tried;
  }

  Iterable<TransportAdapter> get adapters => _adapters.values;
  TransportAdapter? adapterFor(TransportKind kind) => _adapters[kind];

  /// Private instance bindings require an exact key. Legacy discovery,
  /// startup and public route selection continue to see only the defaults.
  TransportAdapter? adapterForInstance(TransportInstanceKey instance) =>
      instance == defaultTransportInstance(instance.$1)
      ? _adapters[instance.$1]
      : _heldAccounts?[instance]?.adapter;

  TransportRegistration? registrationFor(TransportInstanceKey instance) {
    if (instance != defaultTransportInstance(instance.$1)) {
      return _heldAccounts?[instance]?.registration;
    }
    return _registrations[instance.$1];
  }

  /// Valid only for this registry and the exact still-current registration.
  TransportAdapter? adapterForRegistration(TransportRegistration registration) {
    if (!identical(registrationFor(registration.instance), registration)) {
      return null;
    }
    return adapterForInstance(registration.instance);
  }

  /// Remove only the observed adapter binding, even across a registry stop.
  bool unregisterBinding(TransportRegistration registration, TransportAdapter expected) {
    final current = registrationFor(registration.instance);
    if (current == null || !identical(current._binding, registration._binding) ||
        !identical(adapterForInstance(registration.instance), expected)) {
      return false;
    }
    final instance = registration.instance;
    if (instance == defaultTransportInstance(instance.$1)) {
      unregister(registration.instance.$1);
    } else {
      _holderTurn++;
      _heldAccounts!.remove(registration.instance)!.registration._retired = true;
    }
    return true;
  }

  /// Adds an adapter that becomes available after startup (for example
  /// Matrix after sign-in). The caller starts it.
  void register(TransportAdapter adapter) {
    final kind = adapter.kind;
    _retireHeldAccounts(kind);
    _registrations[kind]?._retired = true;
    _adapters[kind] = adapter;
    _registrations[kind] = TransportRegistration._(defaultTransportInstance(kind));
    _registeredAt[kind] = ++_generation;
  }

  TransportAdapter? unregister(TransportKind kind) {
    _retireHeldAccounts(kind);
    _registrations.remove(kind)?._retired = true;
    return _adapters.remove(kind);
  }

  Future<void> start() => Future.wait(_adapters.values.map((a) => a.start()));
  Future<void> stop() {
    _retireHeldAccounts();
    final stopped = ++_generation;
    for (final kind in _adapters.keys) {
      _registeredAt[kind] = stopped;
      final previous = _registrations[kind]!.._retired = true;
      _registrations[kind] = TransportRegistration._(
        defaultTransportInstance(kind),
        previous._binding,
      );
    }
    return Future.wait(
      _adapters.values.toList(growable: false).map((a) => a.stop()),
    );
  }

  Future<List<RouteCandidate>> routesFor(
    TransportPeer peer, {
    required Map<TransportKind, TransportPolicy> policies,
    bool includeManual = false,
  }) async {
    final discovery = _generation;
    final batches = await Future.wait(
      _adapters.values.toList(growable: false).map((adapter) async {
        final kind = adapter.kind;
        final policy = policies[kind] ?? TransportPolicy.automatic;
        if (policy == TransportPolicy.disabled ||
            (!includeManual && policy == TransportPolicy.askBeforeUse) ||
            (!includeManual && adapter.capabilities.requiresUserAction) ||
            !_current(kind, discovery) ||
            !identical(adapter, _adapters[kind])) {
          return const <RouteCandidate>[];
        }
        try {
          final routes = await adapter.discoverRoutes(peer);
          return routes.where((route) => route.transport == kind);
        } catch (_) {
          return const <RouteCandidate>[];
        }
      }),
    );
    final discovered = [
      for (final batch in batches)
        for (final route in batch)
          if (route.instance == defaultTransportInstance(route.transport) &&
              _current(route.transport, discovery))
            route,
    ];
    if (discovered.isEmpty) return discovered;
    final now = _now();
    final order = _TransportOrder.instance;
    if (order != null && discovered.length <= _TransportOrder.capacity) {
      return order.select(this, discovered, peer, policies, includeManual, now);
    }
    // Older native libraries and unusually large discovery results.
    final routes = discovered.where((route) {
      final adapter = _adapters[route.transport];
      final policy = policies[route.transport] ?? TransportPolicy.automatic;
      return adapter != null &&
          route.healthy &&
          policy != TransportPolicy.disabled &&
          (includeManual ||
              (policy != TransportPolicy.askBeforeUse &&
                  !adapter.capabilities.requiresUserAction)) &&
          (peer.allowRelay || route.path != TransportPathKind.relayed);
    }).toList(growable: false);
    // The user's policy first; then routes that have not just failed; then
    // the kind of path (local, direct, relayed, stored); then, within a
    // kind, the measured (or expected) speed for this contact.
    bool cooling(RouteCandidate route) =>
        statsFor(peer.deviceId, route.transport)?.coolingAt(now) ?? false;
    // A route whose account is near its rate limit goes behind routes that
    // are not: better another route now than a queue (or a ban) there.
    bool throttled(RouteCandidate route) {
      final Object? adapter = _adapters[route.transport];
      return adapter is RateLimited && (adapter.limiter?.nearLimit ?? false);
    }

    double speed(RouteCandidate route) =>
        statsFor(peer.deviceId, route.transport)?.rttMs ??
        _expectedLatencyMs(route);
    routes.sort((left, right) {
      final leftPolicy = policies[left.transport] ?? TransportPolicy.automatic;
      final rightPolicy =
          policies[right.transport] ?? TransportPolicy.automatic;
      final policyOrder = _policyPriority(
        leftPolicy,
      ).compareTo(_policyPriority(rightPolicy));
      if (policyOrder != 0) return policyOrder;
      final coolingOrder = (cooling(left) ? 1 : 0).compareTo(
        cooling(right) ? 1 : 0,
      );
      if (coolingOrder != 0) return coolingOrder;
      final throttledOrder = (throttled(left) ? 1 : 0).compareTo(
        throttled(right) ? 1 : 0,
      );
      if (throttledOrder != 0) return throttledOrder;
      final pathOrder = _routePriority(left).compareTo(_routePriority(right));
      if (pathOrder != 0) return pathOrder;
      final speedOrder = speed(left).compareTo(speed(right));
      if (speedOrder != 0) return speedOrder;
      return left.transport.routeRank.compareTo(right.transport.routeRank);
    });
    return routes;
  }

  Future<TransportDeliveryResult> deliverEnvelope({
    required TransportPeer peer,
    required TransportEnvelope envelope,
    required Map<TransportKind, TransportPolicy> policies,
    // For an already sealed private request only. An absent carrier in a
    // supplied map is ineligible, even if a new account has just appeared.
    Map<TransportKind, HolderTurn>? holderCarriers,
    // A fresh Iroh connection includes discovery/NAT traversal (the native
    // dial alone permits ten seconds). The adapter may first discard a stale
    // direct hint and retry endpoint-only, so thirty seconds can cut off the
    // recovery path while the native send is still healthy.
    Duration? attemptTimeout,
    // Routes not to use this time (they took earlier messages no receipt
    // confirmed); the caller tries them last.
    Set<String> skipRouteIds = const {},
    // A final pass can admit the deferred candidates without dialing
    // every route that already failed in the ordinary pass.
    Set<String>? onlyRouteIds,
    // False once the envelope is no longer needed (its receipt came while
    // a slow route was still trying): no further route is tried.
    bool Function()? stillWanted,
    // Side-effect-free permission check, including every adapter retry.
    bool Function(TransportKind)? routeAllowed,
  }) async {
    final discovery = _generation;
    if (holderCarriers != null) {
      holderCarriers = Map.unmodifiable(holderCarriers);
      policies = {
        ...policies,
        for (final kind in TransportKind.values)
          if (kind.isCarrier &&
              (!identical(
                    holderCarriers[kind]?.registration,
                    _registrations[kind],
                  ) ||
                  !(holderCarriers[kind]?.current ?? false)))
            kind: TransportPolicy.disabled,
      };
    }
    final routes = [
      for (final route in await routesFor(peer, policies: policies))
        if (!skipRouteIds.contains(route.routeId) &&
            (onlyRouteIds == null || onlyRouteIds.contains(route.routeId)))
          route,
    ];
    final attempts = <DeliveryAttempt>[];
    Object? lastError;
    for (final route in routes) {
      if (!route.permitsPayload(envelope.bytes.length)) continue;
      final instance = route.instance;
      if (instance != defaultTransportInstance(route.transport)) continue;
      final registration = registrationFor(instance);
      if (registration == null) continue;
      final holder = holderCarriers == null || !route.transport.isCarrier
          ? null
          : holderCarriers[route.transport];
      if (holderCarriers != null &&
          route.transport.isCarrier &&
          (holder == null ||
              !identical(holder.registration, registration) ||
              !holder.current)) {
        continue;
      }
      final adapter = adapterForRegistration(registration);
      if (adapter == null || !_current(route.transport, discovery)) continue;
      if (stillWanted != null && !stillWanted()) {
        throw const TransportSendCancelled('Its receipt already came.');
      }
      if (routeAllowed != null && !routeAllowed(route.transport)) continue;
      final startedAt = DateTime.now().toUtc();
      // A send that waits for its turn behind the account's limiter would
      // measure the queue, not the route: no sample from it.
      final NetworkLimiter? turns = switch (adapter) {
        RateLimited(:final limiter) => limiter,
        _ => null,
      };
      final queued = turns != null && turns.projectedWait > Duration.zero;
      // Raised by the limiter while THIS send waits for its turn.
      final waiting = TransportAttempt._(registration, holder);
      // The caller's stillWanted hook can synchronously retire this route.
      final livePolicy = policies[route.transport] ?? TransportPolicy.automatic;
      if (livePolicy == TransportPolicy.disabled ||
          livePolicy == TransportPolicy.askBeforeUse ||
          adapter.capabilities.requiresUserAction ||
          !_current(route.transport, discovery) ||
          (holder != null && !holder._claimCarrier()) ||
          !identical(adapterForRegistration(registration), adapter)) {
        continue;
      }
      try {
        final receipt =
            await runZoned(
              () => adapter.sendEnvelope(
                peer: peer,
                route: route,
                envelope: routeAllowed == null
                    ? envelope
                    : TransportEnvelope._attempt(
                        envelope,
                        route.transport,
                        routeAllowed,
                      ),
              ),
              zoneValues: {LimiterWaitProbe.zoneKey: waiting},
            ).timeout(
              attemptTimeout ??
                  adapter.capabilities.sendAttemptTimeout ??
                  (route.transport == TransportKind.iroh
                      ? const Duration(seconds: 60)
                      : const Duration(seconds: 4)),
            );
        final completedAt = DateTime.now().toUtc();
        attempts.add(
          DeliveryAttempt(
            route: route,
            startedAt: startedAt,
            completedAt: completedAt,
          ),
        );
        if (receipt.accepted) {
          final took = completedAt.difference(startedAt);
          final small = envelope.bytes.length <= _latencySampleBytes;
          // Keep the result of a frame already issued, but never credit
          // it to a new registration of the same kind.
          if (!registration._retired) {
            _recordSuccess(
              peer.deviceId,
              route.transport,
              small && !queued ? took : null,
              bytes: small || queued ? null : envelope.bytes.length,
              transferTook: small || queued ? null : took,
            );
          }
          return TransportDeliveryResult(
            receipt: receipt,
            attempts: List.unmodifiable(attempts),
          );
        }
        lastError = receipt.detail ?? 'Transport rejected the envelope.';
        if (!registration._retired) {
          _recordFailure(peer.deviceId, route.transport, lastError);
        }
      } on TransportSendCancelled {
        rethrow;
      } catch (error) {
        lastError = error;
        // A server's "slow down" (429, "450 Too much mail") is the account
        // being held back too: it says nothing about the route.
        var limiterHeld =
            error is LimiterRefused || serverSlowDownOf(error) != null;
        if (error is TimeoutException) {
          waiting.abandoned = true;
          if (!waiting._watched && !registration._retired) {
            unawaited(
              adapter
                  .cancel(transportOperationId(peer.deviceId, envelope.id))
                  .catchError((Object _) {}),
            );
          }
          // Only this send still waiting for its turn behind the account's
          // limiter says nothing about the route; other chats queued there
          // do not excuse a network call that hung.
          limiterHeld = waiting.excusesTimeout;
        }
        // The account's own limiter holding a send back says nothing about
        // the route: the next route goes, and this one is not marked failed.
        if (!registration._retired &&
            !limiterHeld &&
            error is! TransportRegistrationRetired) {
          _recordFailure(peer.deviceId, route.transport, error);
        }
        attempts.add(
          DeliveryAttempt(
            route: route,
            startedAt: startedAt,
            completedAt: DateTime.now().toUtc(),
            error: error,
          ),
        );
      }
    }
    // Every route said "not now" (an account's limiter): that is a wait, not
    // a failed delivery, and the caller must be able to tell.
    final failures = attempts.map((attempt) => attempt.error).nonNulls.toList();
    if (routes.isNotEmpty &&
        failures.isNotEmpty &&
        failures.every(
          (error) => error is LimiterRefused || serverSlowDownOf(error) != null,
        )) {
      Duration? soonest;
      for (final error in failures) {
        final wait = error is LimiterRefused
            ? error.retryIn
            : serverSlowDownOf(error);
        if (wait != null &&
            wait > Duration.zero &&
            (soonest == null || wait < soonest)) {
          soonest = wait;
        }
      }
      throw LimiterRefused(
        LimiterRefusal.wouldWait,
        retryIn: soonest,
        sendAttempted: failures.any(
          (error) => error is! LimiterRefused || error.sendAttempted,
        ),
      );
    }
    throw StateError(
      routes.isEmpty
          ? 'No eligible transport route.'
          : 'All transport routes failed: ${lastError ?? 'unknown error'}',
    );
  }

  /// A round trip measured outside a delivery (a route test).
  void noteRoundTrip(String deviceId, TransportKind kind, Duration took) =>
      _recordSuccess(deviceId, kind, took);

  void _recordSuccess(
    String deviceId,
    TransportKind kind,
    Duration? took, {
    int? bytes,
    Duration? transferTook,
  }) {
    onOutcome?.call(kind, true, null, deviceId);
    _statsEntry(
      deviceId,
      kind,
    ).recordSuccess(_now(), rtt: took, bytes: bytes, took: transferTook);
  }

  void _recordFailure(String deviceId, TransportKind kind, [Object? error]) {
    onOutcome?.call(kind, false, error, deviceId);
    _statsEntry(deviceId, kind).recordFailure(_now());
  }

  /// Rough send time before anything is measured: the path kind, and how
  /// slow the network behind the transport usually is.
  static double _expectedLatencyMs(RouteCandidate route) =>
      switch (route.path) {
        TransportPathKind.local => 30.0,
        TransportPathKind.direct => 250.0,
        TransportPathKind.relayed => 700.0,
        TransportPathKind.storeForward => 1500.0,
        TransportPathKind.manual => 60000.0,
      } +
      switch (route.transport) {
        TransportKind.tor => 2500.0,
        TransportKind.deltaChat => 3000.0,
        TransportKind.bitchat => 2000.0,
        TransportKind.reticulum ||
        TransportKind.meshtastic ||
        TransportKind.meshCore => 20000.0,
        _ => 0.0,
      };

  static int _policyPriority(TransportPolicy policy) => switch (policy) {
    TransportPolicy.preferred => 0,
    TransportPolicy.automatic => 1,
    TransportPolicy.askBeforeUse => 2,
    TransportPolicy.disabled => 3,
  };

  /// Tor reaches the contact directly but through three relays each way,
  /// so it ranks with relayed routes rather than ahead of them.
  static int _routePriority(RouteCandidate route) =>
      route.transport == TransportKind.tor
      ? max(_pathPriority(route.path), _pathPriority(TransportPathKind.relayed))
      : _pathPriority(route.path);

  static int _pathPriority(TransportPathKind path) => switch (path) {
    TransportPathKind.local => 0,
    TransportPathKind.direct => 1,
    TransportPathKind.relayed => 2,
    TransportPathKind.storeForward => 3,
    TransportPathKind.manual => 4,
  };
}
