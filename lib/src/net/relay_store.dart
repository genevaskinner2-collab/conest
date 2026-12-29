part of '../messenger_controller.dart';

// A proof belongs to the exact route, relay and recipient that were asked.
typedef _MailboxKey = (String, String?, String, String, String);
typedef _MailboxAnswer = ({bool ok, DateTime at, Duration keep});

final class _MailboxRefused extends StateError {
  _MailboxRefused(super.message);
}

extension _RelayStore on MessengerController {
  Future<PeerEndpoint> _deliverAcrossRoutes({
    required List<PeerEndpoint> routes,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration? lanTimeout,
    Duration? directInternetTimeout,
    Duration? relayTimeout,
    void Function()? beforeHandoff,
    bool Function(PeerEndpoint)? routeAllowed,
    void Function(PeerEndpoint, String)? onPinnedStore,
  }) async {
    final owner = _relayOwner;
    final network = _routeHealthTracker.generation;
    bool active() =>
        !_disposed &&
        identical(owner, _relayOwner) &&
        identical(network, _routeHealthTracker.generation);
    Object? lastError;
    for (final route in routes) {
      if (!active()) throw const TransportSendCancelled('Network changed.');
      if (_receiptCameFor(recipientDeviceId, envelope)) {
        throw const TransportSendCancelled('Its receipt already came.');
      }
      bool reachable() =>
          _cableRouteCurrent(route, recipientDeviceId) &&
          (routeAllowed == null || routeAllowed(route));
      if (!reachable()) continue;
      String? pin;
      String? signingKey;
      bool bound() =>
          active() &&
          reachable() &&
          (pin == null ||
              (_pinnedIdentityKeyForRoute(route) == pin &&
                  _signingKeyKnownFor(recipientDeviceId) == signingKey));
      void requireBinding() {
        if (!bound()) {
          throw const TransportSendCancelled('Relay or recipient changed.');
        }
      }

      try {
        final expectedRelayKey = await _requireOperationalRelayPin(route);
        pin = expectedRelayKey;
        if (pin != null) {
          signingKey = _signingKeyKnownFor(recipientDeviceId);
          requireBinding();
          await _checkMailboxVouched(
            route,
            recipientDeviceId,
            pin,
            signingKey,
            bound,
          );
          requireBinding();
        }
        final stopwatch = Stopwatch()..start();
        // Sealed here, right before the store: the checks above and the
        // earlier routes are behind it (see [RelayEnvelope.lazy]).
        final onTheWire = await envelope.sealed();
        // Expiry after selection retires only this address. An unrelated
        // Wi-Fi or relay route can still take this exact sealed envelope.
        if (!reachable()) continue;
        requireBinding();
        beforeHandoff?.call();
        if (!reachable()) continue;
        _storeCallCount++;
        final stored = await _relayClient.storeEnvelope(
          host: route.host,
          port: route.port,
          protocol: route.protocol,
          recipientDeviceId: recipientDeviceId,
          envelope: onTheWire,
          expectedIdentityPublicKeyBase64: expectedRelayKey,
          timeout: route.kind == PeerRouteKind.lan
              ? lanTimeout ?? const Duration(milliseconds: 900)
              : route.kind == PeerRouteKind.directInternet
              ? directInternetTimeout ?? const Duration(seconds: 2)
              : relayTimeout ?? const Duration(seconds: 4),
        );
        stopwatch.stop();
        // An already accepted frame is never repeated, even if the
        // network retired while waiting. Do not update replacement stats.
        if (stored && !bound()) return route;
        if (!reachable()) continue;
        requireBinding();
        if (stored) {
          _routeHealthTracker.recordSuccess(
            route,
            fetch: false,
            latency: stopwatch.elapsed,
          );
          if (expectedRelayKey != null) {
            onPinnedStore?.call(route, expectedRelayKey);
          }
          return route;
        }
        _routeHealthTracker.recordFailure(
          route,
          error: 'Route did not accept store.',
        );
      } on TransportSendCancelled {
        rethrow;
      } on _MailboxRefused catch (error) {
        // This answer concerns one recipient. Keep it in the mailbox
        // cache without suspending the endpoint for every other contact.
        lastError = error;
      } catch (error) {
        if (!reachable()) continue;
        requireBinding();
        _routeHealthTracker.recordFailure(route, error: error.toString());
        lastError = error;
      }
    }
    throw lastError ?? StateError('No reachable route for recipient.');
  }

  /// "Contacts vouch" (M26): on a relay that keeps mailbox owners, the
  /// recipient's mailbox must be vouched for by the signing key this device
  /// knows for them (a contact's, or a group member's). The relay answers
  /// `matches`, `unclaimed` or `other` and never tells a key; `other` means
  /// a stranger claimed the mailbox first, and the relay is not used for
  /// this recipient (mail left there would be the squatter's to drop).
  /// Relays without owners or sessions, recipients whose key is unknown,
  /// and unanswered questions pass. `matches` is remembered for an hour,
  /// `unclaimed` for five minutes (a squatter may come later).
  Future<void> _checkMailboxVouched(
    PeerEndpoint route,
    String recipientDeviceId,
    String relayKey,
    String? expected,
    bool Function() current,
  ) async {
    if (expected == null) return;
    if (RelayClient.sessionInfoFor(route.host, route.port)?.mailboxAuth !=
        true) {
      return;
    }
    final cacheKey = (
      route.routeKey,
      route.path,
      recipientDeviceId,
      relayKey,
      expected,
    );
    final now = _now();
    final seen = _mailboxVouched[cacheKey];
    if (seen != null &&
        !now.isBefore(seen.at) &&
        now.difference(seen.at) < seen.keep) {
      if (!seen.ok) throw _MailboxRefused(_squattedMessage(route));
      return;
    }
    String? word;
    try {
      word = await _relayClient.mailboxVouch(
        host: route.host,
        port: route.port,
        recipientDeviceId: recipientDeviceId,
        expectedSigningKeyBase64: expected,
        expectedIdentityPublicKeyBase64: relayKey,
      );
    } on Object {
      // Preserve the unavailable-response policy, but never override a
      // refusal from another request that completed while this one waited.
    }
    if (!current()) throw const TransportSendCancelled('Mailbox changed.');
    // A concurrent answer can supersede an earlier request. A refusal
    // always wins over a concurrent unclaimed or matching response.
    final latest = _mailboxVouched[cacheKey];
    if (latest != null && latest != seen && !latest.ok) {
      throw _MailboxRefused(_squattedMessage(route));
    }
    if (word == null) return;
    // A claim nobody vouched for ('unvouched') is as untrustworthy as one
    // vouched for by another key.
    final ok = word == 'matches' || word == 'unclaimed';
    if (ok && latest != seen) return;
    if (latest == null && _mailboxVouched.length >= 256) {
      _mailboxVouched.remove(_mailboxVouched.keys.first);
    }
    _mailboxVouched[cacheKey] = (
      ok: ok,
      at: now,
      keep: word == 'unclaimed'
          ? const Duration(minutes: 5)
          : const Duration(hours: 1),
    );
    if (!ok) throw _MailboxRefused(_squattedMessage(route));
  }

  /// The signing key known for [deviceId]: a contact's, else a group
  /// member's who is not a contact.
  String? _signingKeyKnownFor(String deviceId) {
    final contactKey = _contactByDeviceId(deviceId)?.signingPublicKeyBase64;
    if (contactKey != null && contactKey.isNotEmpty) return contactKey;
    for (final group in _snapshot.groups) {
      for (final member in group.memberProfiles) {
        if (member.deviceId == deviceId &&
            member.signingPublicKeyBase64?.isNotEmpty == true) {
          return member.signingPublicKeyBase64;
        }
      }
    }
    return null;
  }

  String _squattedMessage(PeerEndpoint route) =>
      'The recipient\'s mailbox on ${route.label} is vouched for by another '
      'key; not using this relay for them.';
}
